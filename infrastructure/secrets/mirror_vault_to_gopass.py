#!/usr/bin/env python3
"""
Vault -> gopass client-secret mirror (apicurio + microcks-ci + renovate github-app key).

READS  : Vault leaf paths via `kubectl exec vault-0` (root token through a pipe,
         never argv, never printed) and existing gopass entries (piped to hash only).
WRITES : only the configured destination gopass entries (`gopass insert -f <path>` by stdin).
OUTPUT : paths, sha256[:12] fingerprints, lengths, booleans. NEVER a value.

Usage (on the k3s admin host, gopass store unlocked):
    python3 mirror_vault_to_gopass.py            # dry-run: convention + current state
    python3 mirror_vault_to_gopass.py --yes      # apply writes, then re-verify
"""
import hashlib
import json
import re
import subprocess
import sys

APPLY = "--yes" in sys.argv

KUBECTL_TIMEOUT = 20  # seconds, --request-timeout
SUB_TIMEOUT = 60      # wall-clock guard per subprocess

SOURCES = {  # logical client -> (vault leaf path, key). Closed, hardcoded constants.
    "apicurio": ("secret/keycloak", "clientSecretApicurio"),
    "microcks-ci": ("secret/oidc/microcks-ci", "clientSecret"),
    "renovate": ("secret/github-apps/renovate", "privateKey"),
}
DEST_MAP = {  # gopass destinations, per-app dirs (human decision 2026-12-10 option B)
    "apicurio": "apicurio/oidc",
    "microcks-ci": "microcks/oidc-ci",
    "renovate": "renovate/github-app",
}
FALLBACK_PREFIX = "gitops/oidc"
CONVENTION_HINT = re.compile(r"oidc|client|apicurio|microcks|argocd|openwebui|gitea|keycloak", re.I)


def sha12(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()[:12]


def run(argv, stdin_bytes=None, timeout=SUB_TIMEOUT):
    return subprocess.run(argv, input=stdin_bytes, capture_output=True, timeout=timeout)


def fail(msg, err=b""):
    # truncated error; gopass/kubectl stderr carries diagnostics, never the secret value
    print(f"FATAL: {msg}: {err[:300].decode(errors='replace')}", file=sys.stderr)
    sys.exit(1)


def preflight():
    r = run(["gopass", "ls", "--flat"])
    if r.returncode != 0:
        fail("gopass not usable (uninitialized/locked?)", r.stderr)
    entries = set(l.strip() for l in r.stdout.decode().splitlines() if l.strip())
    k = run(["kubectl", "--request-timeout=5s", "get", "pod", "vault-0",
             "-n", "vault", "-o", "jsonpath={.status.phase}"])
    if k.returncode != 0:
        fail("cluster API unreachable", k.stderr)
    if k.stdout.decode().strip() != "Running":
        fail("vault-0 not Running", k.stdout)
    return entries


def derive_destinations(entries):
    """Mirror the REAL convention: if same-class clientSecret mirrors exist
    (argocd / open-webui / gitea style), reuse their exact parent dir; else fallback."""
    mirrors = sorted(n for n in entries if CONVENTION_HINT.search(n))
    print("Existing gopass entries matching the client-secret convention (names only):")
    for m in mirrors:
        print(f"  {m}")
    prefix = FALLBACK_PREFIX
    for m in mirrors:  # first entry that is clearly a client-secret mirror wins
        if re.search(r"(argocd|openwebui|open-webui|gitea)", m, re.I) and "/" in m:
            prefix = m.rsplit("/", 1)[0]
            break
    dests = {c: DEST_MAP.get(c, f"{prefix}/{c}") for c in SOURCES}
    print("\nDestinations (per-app, human decision 2026-12-10):")
    for c, d in dests.items():
        print(f"  {c} -> {d}")
    return dests


def vault_read(vault_path, key):
    """root token: local get -> piped to remote `sh -c 'read T; ...'` stdin (never argv)."""
    import base64
    tok = run(["kubectl", f"--request-timeout={KUBECTL_TIMEOUT}s", "get", "secret",
               "vault-init", "-n", "vault", "-o", "jsonpath={.data.root_token}"])
    if tok.returncode != 0:
        fail("cannot read secret/vault-init", tok.stderr)
    token = base64.b64decode(tok.stdout.strip())  # in memory only
    remote = ('read T; [ -n "$T" ] || { echo "FATAL: empty token read from stdin" >&2; exit 3; }; '
              'VAULT_TOKEN="$T" '
              "VAULT_ADDR=http://vault-active.vault.svc.cluster.local:8200 "
              f"vault kv get -format=json {vault_path}")
    r = run(["kubectl", f"--request-timeout={KUBECTL_TIMEOUT}s", "exec", "-i", "vault-0",
             "-n", "vault", "-c", "vault", "--", "sh", "-c", remote],
            stdin_bytes=token + b"\n")
    del token
    if r.returncode != 0:
        fail(f"vault kv get {vault_path} failed", r.stderr)
    try:
        data = json.loads(r.stdout)["data"]["data"][key]
    except (KeyError, ValueError):
        fail(f"{key} absent from {vault_path}")
    return data.encode()


def gopass_read(path):
    """Value goes straight into our pipe for hashing; never printed, never in argv.
    ``gopass cat`` returns the raw value; ``gopass show -o`` (--password) parses it
    and returns only the first line of a multiline secret — never use it for proofs."""
    r = run(["gopass", "cat", path])
    if r.returncode != 0:
        return None
    v = r.stdout
    return v[:-1] if v.endswith(b"\n") else v  # gopass show appends one newline


def probe(vbytes, gbytes):
    g = None if gbytes is None else sha12(gbytes)
    return {"v_sha": sha12(vbytes), "v_len": len(vbytes),
            "g_sha": g, "g_len": None if gbytes is None else len(gbytes),
            "match": gbytes is not None and sha12(vbytes) == sha12(gbytes)}


def main():
    entries = preflight()
    dests = derive_destinations(entries)
    report = {}
    for client, (vpath, key) in SOURCES.items():
        dest = dests[client]
        print(f"\n=== {client}: vault {vpath}#{key}  ->  2gopass {dest} ===".replace("2gopass", "gopass"))
        v = vault_read(vpath, key)
        g = gopass_read(dest) if dest in entries else None
        p = probe(v, g)
        print(f"vault: sha12={p['v_sha']} len={p['v_len']}")
        if g is None:
            print("gopass: entry ABSENT")
            status = "created"
        elif p["match"]:
            print(f"gopass: sha12={p['g_sha']} len={p['g_len']} -> ALREADY CONFORMANT, nothing written")
            status = "existant-conforme"
        else:
            print(f"gopass: sha12={p['g_sha']} len={p['g_len']} -> DRIFT, would overwrite (old fingerprint above)")
            status = "corrected"
        if APPLY and status in ("created", "corrected"):
            ins = run(["gopass", "insert", "-f", dest], stdin_bytes=v)
            if ins.returncode != 0:
                fail(f"gopass insert {dest}", ins.stderr)
        report[client] = (dest, status, p)

    print("\n================ PROOF (independent re-read) ================")
    ok_all = True
    for client, (dest, status, _) in report.items():
        vpath, key = SOURCES[client]
        p = probe(vault_read(vpath, key), gopass_read(dest))
        if not APPLY and status in ("created", "corrected"):
            print(f"{dest}: [dry-run] would end {p}")
            continue
        ok_all &= p["match"]
        print(f"{dest}: sha12_gopass={p['g_sha']}  sha12_vault={p['v_sha']}  equal={p['match']}  len={p['v_len']}  ({status})")
    print(f"\nFINAL: {'ALL CONFORMANT' if ok_all else 'NOT CONFORMANT'}   apply={'yes' if APPLY else 'dry-run'}")
    sys.exit(0 if ok_all else 1)


if __name__ == "__main__":
    main()
