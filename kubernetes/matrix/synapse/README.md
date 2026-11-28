# Synapse — compte bot `@alertmanager` : cycle de vie du token & SOP de ré-émission

## Contexte (2026-11-28)

Le serveur Synapse est passé **SSO-only** : la config déclare `password_config: {enabled:false}` (commit `71c7aef`, clé validée pour v1.158.0) et `enable_registration:false` — la porte publique de registration renvoie **403** (mesuré), et toute tentative de login par mot de passe renvoie **400 « Password login has been disabled. »**.

Dans ce contexte, le job `matrix-token-setup` (et son RBAC `alertmanager-token-writer`) a été **retiré du git** (commit `d8200ea`) : son unique chemin de ré-émission, `m.login.password`, est mort par construction. Le token actuel du bot — `Secret kube-prometheus/alertmanager-matrix-token`, clé `matrix-access-token` — est donc **à vie** : la validation d'un token se réduit à une lecture DB de la valeur opaque, sans re-check du type de login (`synapse/api/auth/internal.py` L197-222 @ v1.158.0), et les access tokens opaques n'ont pas d'expiration.

> ⚠️ **Historique** : le manifeste retiré portait le mot de passe du bot **en clair** (`bot-password-alertmanager`) dans un dépôt public, pendant ~2 mois. Le hash de ce mot de passe vit toujours en DB. Le login par mot de passe étant désactivé, il est inerte — mais il reste **À ROTATER** si l'authentification par mot de passe est un jour réactivée.

## Ré-émission : ce qui marche / ne marche pas (preuves au tag v1.158.0)

**Ce qui marche — `POST /_synapse/admin/v1/register` (admin registration, shared secret).**
Route confirmée : `synapse/rest/admin/users.py` L536, L544 (+ `_base.py` L31/L41). Le gate unique est la présence de `registration_shared_secret` en config — notre ConfigMap l'a, valeur servie via Vault `secret/data/matrix/synapse` → ExternalSecret → `Secret synapse-homeserver-secrets`. Mécanisme : le secret ne s'envoie **pas** en header ; c'est une **signature HMAC-SHA1 dans le champ `mac` du body** (L644-659), avec `mac = HMAC(secret, nonce\x00username\x00password\x00"notadmin")`. Le `nonce` se récupère en `GET` sur la même route (TTL 60 s, one-shot). La réponse 200 porte l'`access_token` (L703-716 → `client/register.py` L813-866). **Limite dure : des users neufs uniquement** — sur un localpart existant → 400 `M_USER_IN_USE` (`handlers/register.py` L205-210, L308-309). Autrement dit, on ne peut pas « re-régistrer » le bot existant par cette voie.

**Ce qui ne marche pas :**

- `m.login.token` avec le token courant pour se ré-émettre : **réfuté** — ce type consomme un login token one-shot du flux SSO (`client/login.py` L512-535) ; ce n'est pas un moyen de ré-émission.
- `PUT /_synapse/admin/v1/users/<id>` : ne renvoie jamais de token (probable, d'après la structure des servlets de `users.py`).
- Deactivate du bot : le localpart reste occupé → impasse pour ré-émettre.

## Si le token du bot est perdu (par ordre de préférence)

### (a) Data-level one-off — voie privilégiée

Opération de la **classe sanctuarisée** d'AGENTS.md (même catégorie que Plane migrator-Job / CNPG `ALTER ROLE` / Harbor DB update) : INSERT direct via psql sur `matrix-db-1` (ns `synapse`) :

```sql
INSERT INTO access_tokens (id, user_id, token, device_id, valid_until_ms, last_validated, used)
VALUES (nextval('access_tokens_id_seq'), '@alertmanager:matrix.ebruno.fr', 'syt_<aléatoire>', '<device>', NULL, <now_ms>, false);
```

Faits vérifiés au tag v1.158.0 :

- la table s'appelle **`access_tokens`** (pas `users_access_tokens`) ;
- la colonne `token` est stockée **en CLAIR** et le lookup s'effectue `WHERE token = ?`, sans hachage (`storage/databases/main/registration.py` L766-783) ;
- le jeu de colonnes d'un INSERT complet est `{id, user_id, token, device_id, valid_until_ms, puppets_user_id, last_validated, refresh_token_id, used}` (L2749-2763) ;
- l'`id` est généré par `IdGenerator(db_conn, "access_tokens", "id")` (L2713) → utiliser `nextval`, **jamais** `max+1` en dur ;
- vérifier le nom exact de la séquence au moment d'exécuter (`\ds` dans psql) ;
- insérer aussi une ligne dans `devices` si elle est absente (`store_device`, `devices.py` L309-345 : `user_id`, `device_id`, `display_name`, `hidden`) — propre, mais non requis par le lookup d'auth (JOIN `users` ↔ `access_tokens` seulement) ;
- le token n'est **jamais imprimé** : le passer par une variable psql (`\set`) ou une variable d'environnement du type `PGPASSWORD`, jamais en ligne de commande.

### (b) Destructif — delete + admin-register

`DELETE /_synapse/admin/v2/users/@alertmanager:...` puis ré-émission via admin-register (cf. recette HMAC ci-dessus). Effet : le bot **perd rooms et médias** ; re-join requis.

### (c) Nouveau bot

Créer un nouveau bot via admin-register (fonctionne), avec une nouvelle identité, puis le faire re-joiner la room.

## Filet qui reste après la bascule password-off

- **Flows survivants** : `m.login.sso` (Keycloak), `m.login.token`, `m.login.application_service` (`client/login.py` L139-185). Effet collatéral : `can_change_password()` → false (`auth.py` L1092-1103) — normal en mode SSO-only.
- **Fenêtre macaroon planifiée** : changer `macaroon_secret_key` **invalide toutes les sessions** — le token du bot mourra avec elles. Prévoir la voie (a) **dans la même fenêtre**, et vérifier que le webhook Matrix redémarre ensuite (il consomme le Secret au boot).
