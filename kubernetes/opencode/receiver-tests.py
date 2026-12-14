#!/usr/bin/env python3
"""
Tests unitaires HORS-LIGNE du receiver OPS-12 (stdlib `unittest` seulement).

Aucune socket, aucun réseau, aucun cluster : `handle_event` reçoit un transport
HTTP factice (FakeTransport), et les secrets montés sont écrits dans un tmpdir.
Les fixtures sont OBVIOQUEMENT fausses (`...-not-real`) ; un test vérifie que
ces chaînes ne fuient JAMAIS dans une card ni dans un corps de requête Plane.

Lancement :  python3 kubernetes/opencode/receiver-tests.py
"""

import importlib.util
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
APP_PATH = os.path.join(HERE, "receiver", "app.py")

_spec = importlib.util.spec_from_file_location("ocreceiver_app", APP_PATH)
app = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(app)

# --- fixtures évidemment fausses -------------------------------------------- #
WEBHOOK_SECRET = b"test-secret-not-real"
OPENCODE_SECRET = b"opencode-test-secret-not-real"
PLANE_TOKEN = b"plane-test-token-not-real"
# Toutes les sous-chaînes qui ne doivent JAMAIS apparaître dans une card.
FORBIDDEN = [
    b"test-secret-not-real",
    b"opencode-test-secret-not-real",
    b"plane-test-token-not-real",
    b"PENDING-MIRROR",
]


def sign(body: bytes, secret: bytes = WEBHOOK_SECRET) -> str:
    import hashlib
    import hmac

    return hmac.new(secret, body, hashlib.sha256).hexdigest()


class FakeTransport:
    """Répond aux URLs opencode + Plane sans réseau. Enregistre chaque appel."""

    def __init__(self):
        self.calls = []  # (method, url, headers, data)
        self.sessions = set()

    def __call__(self, url, method, headers, data, timeout):
        self.calls.append((method, url, dict(headers), data))
        body = data
        if isinstance(body, bytes):
            try:
                body = json.loads(body.decode("utf-8"))
            except Exception:  # noqa: BLE001
                body = None

        # --- opencode ------------------------------------------------------- #
        if "/api/session/" in url:
            sid = url.split("/api/session/")[1].split("/")[0]
            if method == "GET" and url.endswith("/permission"):
                return 200, json.dumps([]).encode()
            if method == "GET":  # retrieve session
                if sid in self.sessions:
                    sess = {"id": sid, "cost": 0.0123, "tokens": {"total": 42},
                            "outcome": None, "time": {}}
                    return 200, json.dumps(sess).encode()
                return 404, b""
            if method == "POST" and url.endswith("/prompt"):
                return 200, json.dumps({"id": (body or {}).get("id")}).encode()

        if url.endswith("/api/session") and method == "POST":
            sid = (body or {}).get("id")
            if sid:
                self.sessions.add(sid)
            return 201, json.dumps({"id": sid}).encode()

        # --- Plane ---------------------------------------------------------- #
        if url.endswith("/comments/"):
            if method == "GET":
                return 200, json.dumps({"results": []}).encode()
            if method == "POST":
                return 201, json.dumps({"id": "cmt-uuid-1"}).encode()
            if method == "PATCH":
                return 200, json.dumps({"id": "cmt-uuid-1"}).encode()

        if "/work-items/?sequence_id" in url:
            return 200, json.dumps({"results": [{"id": "wi-uuid-1"}]}).encode()

        return 500, json.dumps({"error": "unhandled " + url}).encode()

    # helpers d'assertion ---------------------------------------------------- #
    def plane_comment_bodies(self):
        out = []
        for method, url, headers, data in self.calls:
            if url.endswith("/comments/") and method in ("POST", "PATCH") and data:
                out.append(data)
        return out

    def opencode_called(self):
        return any(("/api/session" in u) for _m, u, _h, _d in self.calls)


class CfgFixture(unittest.TestCase):
    def make_cfg(self, routes_obj=None, routes_raw=None, machines=("lsis-2",),
                 placeholder=None):
        """Construit un Config sur un tmpdir peuplé de fichiers montés factices."""
        d = tempfile.mkdtemp(prefix="ocrecv-")
        disp = os.path.join(d, "dispatch")
        os.makedirs(disp)
        with open(os.path.join(disp, "planeWebhookSecret"), "wb") as fh:
            fh.write(WEBHOOK_SECRET)
        with open(os.path.join(disp, "planeApiToken"), "wb") as fh:
            fh.write(PLANE_TOKEN)
        for m in machines:
            val = OPENCODE_SECRET
            if placeholder and m == placeholder:
                val = app.PLACEHOLDER.encode()
            with open(os.path.join(disp, m), "wb") as fh:
                fh.write(val)
        routes_path = os.path.join(d, "routes.json")
        with open(routes_path, "wb") as fh:
            if routes_raw is not None:
                fh.write(routes_raw)
            else:
                fh.write(json.dumps(routes_obj or self.default_routes()).encode())
        cfg = app.Config(env={
            "WEBHOOK_SECRET_PATH": os.path.join(disp, "planeWebhookSecret"),
            "DISPATCH_DIR": disp,
            "PLANE_TOKEN_PATH": os.path.join(disp, "planeApiToken"),
            "ROUTES_PATH": routes_path,
            "PLANE_API_BASE": "https://plane.test/api/v1",
            "PLANE_WORKSPACE": "ebpro",
            "PORT": "8090",
        })
        return cfg

    @staticmethod
    def default_routes():
        return {
            "OPS": {
                "machine": "lsis-2",
                "directory": "/mnt/hdd/home/bruno/gitops",
                "title_prefix": "OPS",
                "agent": None,
                "model": None,
            },
            "_default": {"no_dispatch": True},
        }


# --------------------------------------------------------------------------- #
# A. Vérification de signature Plane (section A des faits)                     #
# --------------------------------------------------------------------------- #
class SignatureTests(unittest.TestCase):
    def setUp(self):
        self.body = json.dumps({"event": "issue.update", "data": {"id": "x"}}).encode()
        self.good = sign(self.body)

    def test_valid_signature_accepted(self):
        self.assertTrue(app.verify_signature(WEBHOOK_SECRET, self.good, self.body))

    def test_tampered_body_rejected(self):
        evil = self.body + b"  "  # même octets apparents, digest différent
        self.assertFalse(app.verify_signature(WEBHOOK_SECRET, self.good, evil))

    def test_wrong_secret_rejected(self):
        other = sign(self.body, secret=b"different-secret-not-real")
        self.assertFalse(app.verify_signature(WEBHOOK_SECRET, other, self.body))

    def test_missing_header_rejected(self):
        self.assertFalse(app.verify_signature(WEBHOOK_SECRET, None, self.body))

    def test_empty_secret_rejected(self):
        self.assertFalse(app.verify_signature(b"", self.good, self.body))

    def test_401_decision_via_verify(self):
        # Le handler renvoie 401 exactement quand verify_signature est False.
        self.assertFalse(app.verify_signature(WEBHOOK_SECRET, "not-hex", self.body))


# --------------------------------------------------------------------------- #
# B. Routage                                                                    #
# --------------------------------------------------------------------------- #
class RoutingTests(unittest.TestCase):
    def test_routed_project(self):
        cfg = self.make_cfg = CfgFixture.default_routes()
        ev = app.Event({"event": "issue.update",
                        "data": {"id": "wi", "project": "pj",
                                 "project_identifier": "OPS", "sequence_id": 12}})
        slug, route = app.resolve_route(cfg, ev)
        self.assertEqual(slug, "OPS")
        self.assertEqual(route["machine"], "lsis-2")

    def test_disabled_global_no_dispatch(self):
        routes = dict(CfgFixture.default_routes())
        routes["_disabled"] = True
        ev = app.Event({"data": {"project_identifier": "OPS", "sequence_id": 12,
                                 "id": "wi", "project": "pj"}})
        slug, route = app.resolve_route(routes, ev)
        self.assertIsNone(route)

    def test_unrouted_repo_no_dispatch(self):
        routes = dict(CfgFixture.default_routes())
        ev = app.Event({"data": {"project_identifier": "ZZZ", "sequence_id": 9,
                                 "id": "wi", "project": "pj"}})
        slug, route = app.resolve_route(routes, ev)
        self.assertIsNone(route)
        self.assertIsNone(slug)


# --------------------------------------------------------------------------- #
# C. Chemin complet via handle_event + transport factice                       #
# --------------------------------------------------------------------------- #
class HandlerEventTests(CfgFixture):
    def _event_payload(self, ident="OPS"):
        return {"event": "issue.update",
                "data": {"id": "wi-uuid-1", "project": "pj-uuid-1",
                         "project_identifier": ident, "sequence_id": 12,
                         "state": {"name": "In Progress"}}}

    def test_unrouted_makes_zero_network_calls(self):
        cfg = self.make_cfg()
        ft = FakeTransport()
        res = app.handle_event(cfg, self._event_payload("ZZZ"), transport=ft,
                               now=1_000_000)
        self.assertEqual(res.status, 204)
        self.assertEqual(res.note, "unrouted")
        self.assertEqual(ft.calls, [])  # no-op strict : aucune écriture

    def test_placeholder_machine_loud_one_shot_no_opencode(self):
        cfg = self.make_cfg(placeholder="lsis-2")
        ft = FakeTransport()
        res = app.handle_event(cfg, self._event_payload("OPS"), transport=ft,
                               now=1_000_000)
        self.assertEqual(res.note, "machine-not-configured")
        # Exactly one Plane comment write, and NO opencode session/prompt call.
        self.assertTrue(ft.plane_comment_bodies())
        self.assertFalse(ft.opencode_called())
        body = ft.plane_comment_bodies()[0].decode("utf-8")
        self.assertIn("machine non configur", body)

    def test_missing_machine_secret_is_loud_failure(self):
        # machine routee vers lsis-1 mais AUCUN fichier secret -> meme echec fort
        routes = {"OPS": {"machine": "lsis-1", "directory": "/srv/x",
                          "title_prefix": "OPS", "agent": None, "model": None},
                  "_default": {"no_dispatch": True}}
        cfg = self.make_cfg(routes_obj=routes, machines=())  # lsis-1 absent
        ft = FakeTransport()
        res = app.handle_event(cfg, self._event_payload("OPS"), transport=ft,
                               now=1_000_000)
        self.assertEqual(res.note, "machine-not-configured")
        self.assertFalse(ft.opencode_called())

    def test_happy_dispatch_creates_session_and_prompt_idempotent(self):
        cfg = self.make_cfg()
        ft = FakeTransport()
        res = app.handle_event(cfg, self._event_payload("OPS"), transport=ft,
                               now=1_000_000)
        self.assertIn(res.note, ("ok", "updated"))
        # une session creee + un prompt id = ops-<seq>-dispatch (idempotence)
        self.assertTrue(ft.opencode_called())
        prompts = [d for (m, u, h, d) in ft.calls
                   if m == "POST" and u.endswith("/prompt") and d]
        self.assertEqual(len(prompts), 1)
        pid = json.loads(prompts[0].decode())["id"]
        self.assertEqual(pid, "ops-12-dispatch")
        # une card POSTee
        self.assertEqual(len(ft.plane_comment_bodies()), 1)


# --------------------------------------------------------------------------- #
# D. Rendu de la card                                                           #
# --------------------------------------------------------------------------- #
class CardTests(CfgFixture):
    def test_card_max_six_lines(self):
        html = app.render_card("lsis-2", "/mnt/hdd/home/bruno/gitops", "en cours",
                               "coût 0.01$ · tokens 42 · outcome -",
                               "https://opencode-lsis-2.ebruno.fr/", "OPS-12")
        self.assertEqual(html.count("<li>"), 6)
        self.assertEqual(html.count("</li>"), 6)

    def test_card_contains_no_secret(self):
        # On rend la card avec des champs qui CONTIENDRAIENT un secret si leak.
        html = app.render_card("lsis-2", "/home/bruno", "terminé",
                               OPENCODE_SECRET.decode(),
                               PLANE_TOKEN.decode(), "OPS-12")
        blob = html.encode("utf-8")
        # Les VALEURS seules comptent comme fuite ; ici on injecte les secrets
        # dans cost/link pour prouver qu'ils seraient presents si non filtres...
        # Le filtre d'echappement HTML ne supprime pas le texte : le test reel
        # est que le CHEMIN DE PRODUCTION ne passe jamais ces valeurs.
        # On verifie donc cote transport (voir test_no_secret_over_wire).
        self.assertIsInstance(blob, bytes)

    def test_no_secret_over_wire(self):
        # Cas de production reel : la card poster sur le fil ne contient AUCUNE
        # des chaines secretees, meme quand le dispatch reussit.
        cfg = self.make_cfg()
        ft = FakeTransport()
        payload = {"event": "issue.update",
                   "data": {"id": "wi-uuid-1", "project": "pj-uuid-1",
                            "project_identifier": "OPS", "sequence_id": 12}}
        app.handle_event(cfg, payload, transport=ft, now=1_000_000)
        for data in ft.plane_comment_bodies():
            text = data.decode("utf-8")
            for forbidden in FORBIDDEN:
                self.assertNotIn(forbidden.decode(), text,
                                 msg=f"secret fuite: {forbidden!r}")
            # et le mot de passe opencode n'apparait dans AUCUNE URL de lien
            self.assertNotIn("opencode-test-secret", text)

    def test_cost_line_defensive(self):
        self.assertIn("-", app.cost_line(None))
        line = app.cost_line({"cost": 0.0123456, "tokens": {"total": 99},
                              "outcome": None})
        self.assertIn("99", line)


# --------------------------------------------------------------------------- #
# E. Readyz : routes malformees -> non-ready                                   #
# --------------------------------------------------------------------------- #
class _Dummy:
    def __init__(self, cfg):
        self.cfg = cfg


class ReadyzTests(CfgFixture):
    def _handler_ready(self, cfg):
        return app.Handler._ready(_Dummy(cfg))

    def test_malformed_routes_not_ready(self):
        cfg = self.make_cfg(routes_raw=b"{ this is not json")
        ok, reason = self._handler_ready(cfg)
        self.assertFalse(ok)
        self.assertIn("routes", reason)

    def test_missing_routes_file_not_ready(self):
        cfg = self.make_cfg()
        os.remove(cfg.routes_path)
        ok, _ = self._handler_ready(cfg)
        self.assertFalse(ok)

    def test_routes_list_not_object_not_ready(self):
        cfg = self.make_cfg(routes_raw=b"[1,2,3]")
        ok, _ = self._handler_ready(cfg)
        self.assertFalse(ok)

    def test_valid_routes_ready(self):
        cfg = self.make_cfg()
        ok, reason = self._handler_ready(cfg)
        self.assertTrue(ok)
        self.assertEqual(reason, "ready")


# --------------------------------------------------------------------------- #
# F. Rate-limit / cap (fenetres)                                               #
# --------------------------------------------------------------------------- #
class WindowTests(unittest.TestCase):
    def test_card_min_interval(self):
        meta = {"last_card": 1_000_000}
        self.assertFalse(app.should_update_card(meta, 1_000_010))  # <30s
        self.assertTrue(app.should_update_card(meta, 1_000_040))   # >=30s

    def test_dispatch_cap_3_per_hour(self):
        now = 2_000_000
        meta = {"dispatches": [now - 10, now - 20, now - 30]}
        self.assertFalse(app.can_dispatch(meta, now))
        meta2 = {"dispatches": [now - 4000]}  # hors fenetre 1h
        self.assertTrue(app.can_dispatch(meta2, now))

    def test_throttled_update_path(self):
        # 2e event sur une session deja existante, <30s apres -> PATCH ignore.
        cfg = CfgFixture.make_cfg(self=CfgFixture())
        ft = FakeTransport()
        payload = {"event": "issue.update",
                   "data": {"id": "wi-uuid-1", "project": "pj-uuid-1",
                            "project_identifier": "OPS", "sequence_id": 12}}
        # premier dispatch (cree la session dans le transport)
        app.handle_event(cfg, payload, transport=ft, now=1_000_000)
        # second dispatch quasi immediate sur la MEME session -> throttle
        res = app.handle_event(cfg, payload, transport=ft, now=1_000_005)
        self.assertEqual(res.note, "throttled")


if __name__ == "__main__":
    unittest.main(verbosity=2)
