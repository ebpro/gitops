#!/usr/bin/env python3
"""Générateur du receveur OPS-12 — receiver-configmap.yaml + annotation checksum/config.

Ce script POSSEDE deux fichiers (relatifs au dépôt, jamais de chemin absolu gravé) :
  - ../receiver-configmap.yaml   : ré-émis intégralement depuis app.py (ci-à-côté,
    source du code monté en /app/app.py) + la table ROUTES gravée ci-dessous.
  - ../receiver-deployment.yaml  : SEULE la ligne `checksum/config:` du bloc
    spec.template.metadata.annotations est écrite/actualisée ici. L'annotation vit
    sur le TEMPLATE du pod : c'est la seule position qui déclenche un rollout
    quand app.py ou routes.json change (git-push -> ArgoCD -> rollout).

Hash (contrat OPS-12) : sha256 des octets BRUTS réellement montés, 16 premiers
caractères hex par fichier, ordre FIGÉ par noms triés -> app.py puis routes.json.
Valeur : "sha256-<16hex app>.<16hex routes>". La clé d'annotation `checksum/config`
suit le précédent de la maison : kubernetes/llm-gateway/deployment.yaml L19.

--check est le garde à brancher sur la CI : il recalcule et compare SANS écrire,
exit 1 sur toute dérive (précédent maison : gen-helm-apps-full.sh régénère
helm/apps/ ; le branchement ci-gate est une décision du lead, hors périmètre ici).

Usage :
  python3 gen.py           # régénérer après edit de app.py ou de ROUTES
  python3 gen.py --check   # vérifier la cohérence sans rien écrire
"""

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
BASE = HERE.parent  # kubernetes/opencode/
APP_PY = HERE / "app.py"
CONFIGMAP = BASE / "receiver-configmap.yaml"
DEPLOYMENT = BASE / "receiver-deployment.yaml"

# Ordre figé : noms de fichiers triés -> app.py puis routes.json.
MOUNTED_FILES = ("app.py", "routes.json")

ANNOTATION_KEY = "checksum/config"

# Table de routage projet -> machine (OPS-12, durci OPS-39). La clef est
# STRICTEMENT un project_uuid (ce que lit resolve_route dans app.py) : les
# payloads webhook Plane réels ne portent AUCUN project_identifier (mesuré
# 109/109) — les clefs d'identifier (« OPS », « GPU ») sont supprimées.
# JAMAIS un nom de repo. OPS-101 : "_default" n'est PLUS null — il porte une
# machine (staging lsis-2), le receiver dérive alors un dossier par-projet
# `<directory>/<identifier-lower>` (identifier lu via l API Plane) et ne
# dispatche qu apres la gate de provisioning (URL de depot dans la description
# du projet) ; les routes explicites ci-dessus restent prioritaires. "agent"
# (OPS-39 DoD #7) : agent OpenCode du dispatch, mesuré identique sur les deux
# serveurs (« orchestration/lead »).
# L'ordre d'insertion est gravé octet pour octet dans le ConfigMap et entre dans
# le hash : trier les clefs changerait le hash sans changer la sémantique.
ROUTES = {
    "b27288a2-b5d5-4f03-9577-bd62e1add584": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/gitops",
        "agent": "orchestration/lead",
    },
    # Projet Plane de test « GPU dispatch test » (disposable, DoD #3) -> laptop
    # pc-bruno-gpu via le relais 10.2.248.31:14096 ; dossier DISTANT.
    "5ca06972-3abf-475f-93d4-b225afb70c1f": {
        "machine": "pcgpu",
        "directory": "/home/bruno/gitops",
        "agent": "orchestration/lead",
    },
    # Projet Plane « DOT » (dotfiles) -> clone DÉDIÉ sur lsis-2 (jamais le
    # .dotfiles vivant de la session hôte).
    "39fe9910-9922-4ee2-880e-8a62e35bd93c": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/Documents/GitHub/dotfiles",
        "agent": "orchestration/lead",
    },
    # Projet Plane « QMS » (quarkus-microservices-starter) -> clone lsis-2.
    "c649f1d0-9da8-48e2-9040-79dc8c2a1dbc": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/Documents/GitHub/starter-quarkus-microservices",
        "agent": "orchestration/lead",
    },
    # Projet Plane « QMP » (quarkus-ms-platform, libs amont de QMS) -> clone lsis-2.
    "58669bc8-4d80-4b7e-b0d1-a893f90989e5": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/Documents/GitHub/quarkus-ms-platform",
        "agent": "orchestration/lead",
    },
    # Projet Plane « TCH » (teaching, gouvernance du corpus) -> lsis-1 ; agent
    # enseignement (seule exception au lead par défaut).
    "f4c2fbf3-2fe6-4cef-93b2-2462240b5f16": {
        "machine": "lsis-1",
        "directory": "/Users/bruno/Documents/Teaching",
        "agent": "teaching/lead",
    },
    # Projet Plane « CDE » (Coder Spike — évaluation Coder v2/devcontainer) ->
    # repo dédié lsis-2 (scaffold aa52520, remote à créer) ; agent lead par défaut.
    "005e7df2-0072-41e2-91c5-fb9598afa3ee": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/coder-spike",
        "agent": "orchestration/lead",
    },
    # Projet Plane « OCP » (opencode config — docs, agents, opencode.json) ->
    # clone lsis-2 de la config (dépôt ebpro/opencode-config).
    "32a162eb-04b2-473a-be87-b9d6f8a7a5cf": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/.config/opencode",
        "agent": "orchestration/lead",
    },
    # Projet Plane « CPS » (CompuScope — pipeline vidéo HITL bpy/rendu headless)
    # -> machine pcgpu (pc-bruno-gpu, RTX A2000 ; clone /home/bruno/compuscope, 2026-12-25).
    "a31aa0fa-ce51-4c83-922c-9d54574f0cf6": {
        "machine": "pcgpu",
        "directory": "/home/bruno/compuscope",
        "agent": "orchestration/lead",
    },
    # Projet Plane « REIA » (reia — board produit, PO Priscille / tech lead
    # Emmanuel) -> clone lsis-2. Workspace Plane DÉDIÉ « immobilier » (hors
    # ebpro) : le champ `workspace` de la route porte le workspace des appels
    # Plane (commentaires/carte/claim/preuve) ; absent -> PLANE_WORKSPACE.
    "915b83b8-f5ae-4e0a-967d-67ca51b42601": {
        "machine": "lsis-2",
        "directory": "/mnt/hdd/home/bruno/reia",
        "agent": "orchestration/lead",
        "workspace": "immobilier",
    },
    # Projet Plane « NMS » (notebook-microservices-101 — brique microservices
    # enseignement) -> clone DÉDIÉ sur lsis-1 ; agent enseignement (2e route
    # teaching/lead après TCH). Précondition HORS périmètre OPS-100 : le repo
    # doit être cloné sur lsis-1 dans le dossier ci-dessous avant dispatch.
    # OPS-104 : dépôt develop-only (PAS de main) — mesuré 2027-01-01 sur
    # lsis-1 : create_worktree sur origin/main rend HTTP 400 `fatal: invalid
    # reference: origin/main` -> champ optionnel `branch` = origin/develop.
    "57fc4ba7-d215-48c7-bb17-0933b9466750": {
        "machine": "lsis-1",
        "directory": "/Users/bruno/Documents/teaching-repos/notebook-microservices-101",
        "agent": "teaching/lead",
        "branch": "origin/develop",
    },
    # OPS-101 : defaut pour les projets NON listes — staging lsis-2. Le
    # receiver derive un dossier par-projet `<directory>/<identifier-lower>`
    # (identifier lu via l API Plane) et ne dispatche qu apres la gate de
    # provisioning (URL de depot dans la description du projet). Les routes
    # explicites ci-dessus restent prioritaires.
    "_default": {
        "machine": "lsis-2",
        "directory": "/home/bruno/dispatch",
        "agent": "orchestration/lead",
    },
}

HEADER = """\
# GÉNÉRÉ PAR kubernetes/opencode/receiver/gen.py — ne pas éditer à la main.
# Receveur OPS-12 : Plane (ns plane) poste ses evènements webhook sur le Service
# opencode-receiver ; le receveur verifie la signature HMAC, rout vers la machine
# cible (table routes.json ci-dessous) et ouvre une session headless sur le
# `opencode serve` de cette machine. AUCUNE route publique.
#
# DEUX cles. routes.json = table de routage projet->machine (+ _default =
# staging lsis-2 + gate de provisioning, OPS-101) ; cle = project_uuid STRICT (OPS-39 : les payloads reelles ne
# portent pas project_identifier), JAMAIS un nom de repo. app.py = LE code : image =
# python:3.12-slim SANS build -> le ConfigMap est le SEUL vehicule git-manage
# pour poser /app/app.py. Regenerer apres toute modif :
#   python3 kubernetes/opencode/receiver/gen.py
# L'annotation checksum/config du Deployment (possédée par le même script) change
# alors -> rollout garanti ; sans régénération, --check (garde CI) est rouge.
apiVersion: v1
kind: ConfigMap
metadata:
  name: opencode-receiver
  namespace: opencode
  labels:
    app.kubernetes.io/name: opencode-receiver
    app.kubernetes.io/component: dispatcher
"""


def routes_bytes() -> bytes:
    """Octets exacts de la valeur montée en /etc/opencode-routes/routes.json."""
    return (json.dumps(ROUTES, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def app_bytes() -> bytes:
    """Octets exacts de la valeur montée en /app/app.py (source verbatim)."""
    return APP_PY.read_bytes()


def literal_block(data: bytes, indent: str) -> str:
    """Chaîne YAML en bloc littéral `|` (clip) : contenu verbatim, une newline
    finale. Les lignes vides restent vides (jamais d'indentation parasite) ; le
    premier caractère non-espace de la première ligne garantit l'indentation du
    bloc par le scanner YAML."""
    text = data.decode("utf-8")
    if not text.endswith("\n") or text.endswith("\n\n"):
        # `|` clip exige exactement une newline finale ; sinon il faudrait `|-`/`|+`.
        raise SystemExit(f"contenu inattendu (newline finale): {text[-2:]!r}")
    lines = text[:-1].split("\n")
    return "\n".join((indent + ln if ln else "") for ln in lines) + "\n"


def configmap_text() -> str:
    return (
        HEADER
        + "data:\n"
        + "  app.py: |\n"
        + literal_block(app_bytes(), "    ")
        + "  routes.json: |\n"
        + literal_block(routes_bytes(), "    ")
    )


def checksum_value() -> str:
    """`sha256-<16hex>.<16hex>` sur les octets MONTÉS, ordre noms triés
    (app.py puis routes.json — figé par MOUNTED_FILES)."""
    payload = dict(zip(MOUNTED_FILES, (app_bytes(), routes_bytes())))
    parts = [hashlib.sha256(payload[name]).hexdigest()[:16] for name in MOUNTED_FILES]
    return "sha256-" + ".".join(parts)


def annotation_regex() -> re.Pattern:
    key = re.escape(ANNOTATION_KEY)
    # Accepte la clé brute ou entre guillemets ("clé":) ; groupe 1 = indentation,
    # groupe "val" = valeur de l'annotation.
    return re.compile(rf'^([ \t]*)"?{key}"?: "(?P<val>[^"]*)"[ \t]*$', re.MULTILINE)


# Ancrage d'insertion : unique dans le Deployment (un seul `template:`).
TEMPLATE_ANCHOR = "  template:\n    metadata:\n      labels:\n"


def apply_deployment(text: str, value: str) -> str:
    """Remplace la valeur de l'annotation existante, ou insère le bloc
    `annotations:` sous spec.template.metadata si absente. Toute autre ligne du
    Deployment reste intacte octet pour octet."""
    pat = annotation_regex()
    hits = pat.findall(text)
    if hits:
        if len(hits) != 1:
            raise SystemExit(
                f"{len(hits)} lignes {ANNOTATION_KEY} trouvées — attendait 1"
            )
        return pat.sub(lambda m: f'{m.group(1)}{ANNOTATION_KEY}: "{value}"', text)
    if text.count(TEMPLATE_ANCHOR) != 1:
        raise SystemExit(
            "annotation absente et ancrage spec.template.metadata non unique — "
            "insérer le bloc annotations: à la main puis relancer"
        )
    inserted = TEMPLATE_ANCHOR.replace(
        "      labels:\n",
        f"      annotations:\n        {ANNOTATION_KEY}: \"{value}\"\n      labels:\n",
    )
    return text.replace(TEMPLATE_ANCHOR, inserted)


def deployment_value(text: str) -> str | None:
    m = annotation_regex().search(text)
    return m.group("val") if m else None


class MountedReadError(Exception):
    pass


def mounted_hashes(text: str) -> dict:
    """Hash des valeurs RÉELLEMENT montées, relu depuis le YAML du ConfigMap
    (contrainte : l'annotation doit décrire le contenu monté, pas la source)."""
    # Import paresseux (finding OPS-51) : gen.py doit rester importable
    # stdlib-only — RoutesTableTests lit ROUTES en CI sans PyYAML.
    import yaml

    try:
        data = yaml.safe_load(text)["data"]
        return {
            name: hashlib.sha256(data[name].encode("utf-8")).hexdigest()[:16]
            for name in MOUNTED_FILES
        }
    except Exception as exc:
        raise MountedReadError(f"ConfigMap illisible ou clef absente: {exc}") from exc


def regen() -> int:
    cm_new = configmap_text()
    dep_old = DEPLOYMENT.read_text()
    dep_new = apply_deployment(dep_old, checksum_value())
    wrote = []
    if CONFIGMAP.read_text() != cm_new:
        CONFIGMAP.write_text(cm_new)
        wrote.append(str(CONFIGMAP.relative_to(BASE.parent.parent)))
    if dep_old != dep_new:
        DEPLOYMENT.write_text(dep_new)
        wrote.append(str(DEPLOYMENT.relative_to(BASE.parent.parent)))
    if wrote:
        print("écrit:\n  " + "\n  ".join(wrote))
    else:
        print("déjà à jour (aucun octet changé)")
    return 0


def check() -> int:
    errors = []
    value = checksum_value()

    cm_disk = CONFIGMAP.read_text()
    if cm_disk != configmap_text():
        errors.append(
            f"{CONFIGMAP.name} périmé vs app.py/ROUTES — relancer gen.py"
        )

    dep_disk = DEPLOYMENT.read_text()
    current = deployment_value(dep_disk)
    if current is None:
        errors.append(
            f"annotation {ANNOTATION_KEY} absente du Deployment — relancer gen.py"
        )
    elif current != value:
        errors.append(
            f"annotation {ANNOTATION_KEY} = {current!r}, attendu {value!r} — relancer gen.py"
        )

    # Autorité : l'annotation doit décrire les octets réellement montés.
    try:
        mounted = "sha256-" + ".".join(
            mounted_hashes(cm_disk)[name] for name in MOUNTED_FILES
        )
    except MountedReadError as exc:
        errors.append(f"{CONFIGMAP.name}: {exc}")
    else:
        if current is not None and mounted != current:
            errors.append(
                f"annotation {current!r} ne correspond pas au contenu monté "
                f"({mounted!r}) — ConfigMap édité à la main ?"
            )

    if errors:
        for e in errors:
            print(f"DÉRIVE: {e}", file=sys.stderr)
        return 1
    print(f"OK — checksum/config = {value} cohérent avec le contenu monté")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument(
        "--check",
        action="store_true",
        help="recalcule et compare sans écrire ; exit 1 si dérive (garde CI)",
    )
    args = ap.parse_args()
    for f in (APP_PY, CONFIGMAP, DEPLOYMENT):
        if not f.is_file():
            print(f"fichier manquant: {f}", file=sys.stderr)
            return 2
    return check() if args.check else regen()


if __name__ == "__main__":
    sys.exit(main())
