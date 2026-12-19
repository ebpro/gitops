# Dossier de preuves — VLAN utilisateurs → VLAN serveur : filtrage L4 par port sur 80/443 (`pc-bruno-gpu` → `10.2.248.31`)

Date : 2026-12-19 · Contexte : clôture de la lane litellm laptop (OpenCode V2.5.1 in-cluster,
provider `ouranos1` via `https://litellm.ebruno.fr/v1`). Symptôme initial : `curl` laptop →
`000` (aucune connexion établie) alors que la route publique répond 401 depuis le cluster.

## 0. Verdict

**Filtrage L4 amont du nœud (infrastructure réseau campus), spécifique aux ports TCP 80/443,
dans le sens VLAN utilisateurs (`10.2.251.0/24`) → VLAN serveur (`10.2.248.0/24`).** Le serveur
`compute-lsis-2` est innocent (preuve triple-source ci-dessous) ; les ports 22, 6443 et 4000 traversent
depuis le même laptop, même route, même instant. Le dispositif filtrant exact (firewall campus ou
ACL du routeur inter-VLAN `10.2.251.1`) n'est pas identifié — pas d'accès à sa configuration.
Workaround déployé le jour même : tunnel SSH laptop → nœud :22 → :4000 (litellm, pod hostNetwork).

## 1. Contexte et symptôme

- Laptop `pc-bruno-gpu` : IP `10.2.251.152/24` (VLAN utilisateurs, filaire `enp0s31f6`),
  aucune interface VPN active (`nmcli` : ethernet + bridges docker uniquement).
- Cible : `litellm.ebruno.fr` → `10.2.248.31:443` (DNS campus OK, `getent hosts` résout).
- Route : `10.2.248.31 via 10.2.251.1 dev enp0s31f6 src 10.2.251.152` (passerelle VLAN présente).
- Symptôme : `curl -H "Authorization: Bearer <clé>" https://litellm.ebruno.fr/v1/models` →
  `000` ; `nc -zv -w 3 10.2.248.31 443` → **timeout** (SYN perdu, pas de RST → filtrage,
  pas de refus applicatif ; un IPAllowList Traefik aurait donné 403).

## 2. Preuves côté serveur (le serveur est sain)

### 2.1 Test triple-source sur `10.2.248.31:443` (mesuré 2026-12-19)

| Source | Résultat |
|---|---|
| `compute-lsis-2` elle-même (hôte) | `GET https://litellm.ebruno.fr/v1/models` → **401** |
| Pod `opencode` (même nœud, `10.42.0.31`) | → **401** |
| Pod `open-webui` sur `lima-k3s-agent` (**source distante**, `10.42.1.78`, via VXLAN) | **TCP connecté en 0.0 s + HTTP/1.1 401** |

Le DNAT svclb → Traefik fonctionne donc pour une source distante au nœud (le pod lima).
La réponse 401 = route + TLS + middleware `litellm-lan-only` (IPAllowList 10.2/16, 10.42/16,
10.43/16) tous fonctionnels.

### 2.2 Pare-feu hôte

`systemctl is-active ufw nftables firewalld` → **inactive / inactive / inactive** sur
`compute-lsis-2`. Le timeout du laptop ne peut donc pas venir d'un filtrage local du nœud.

### 2.3 Particularité du port 443 : DNAT noyau, pas de socket userland

`ss -tln` sur le nœud ne montre **aucun listener :80/:443** (seuls :22 et :6443 en socket direct),
pourtant :443 répond — le trafic est porté par les règles DNAT noyau de `svclb-traefik`
(DaemonSet 2/2 : `compute-lsis-2` + `lima-k3s-agent`). Conséquence méthodologique : sonder
« est-ce que le port écoute ? » avec `ss` sur ce nœud rend un **faux negatif** pour :443 ;
le test valide est la connexion TCP réelle.

### 2.4 Écoutes litellm (utile au workaround)

Le pod `litellm` est **hostNetwork** (IP pod = `10.2.248.31`) et écoute `0.0.0.0:4000` sur le
nœud (`ss -tln` : `LISTEN 0 2048 0.0.0.0:4000`). Le port 4000 n'est donc pas derrière Traefik —
d'où l'option tunnel SSH §5.

## 3. Mesures côté laptop

### 3.1 DNS et routage : sains

- `getent hosts litellm.ebruno.fr` → `10.2.248.31 litellm.ebruno.fr` (résolution OK).
- `ip route get 10.2.248.31` → `via 10.2.251.1 dev enp0s31f6 src 10.2.251.152` (route OK).

### 3.2 Matrice de ports `10.2.251.152` → `10.2.248.31` (mesurée 2026-12-19)

| Port | Nature côté nœud | Résultat |
|---|---|---|
| 22 (sshd hôte) | socket direct | **OUVERT** |
| 6443 (kube-apiserver hôte) | socket direct | **OUVERT** |
| 4000 (litellm hostNetwork) | socket direct | **OUVERT** (mesuré fin de session 2026-12-19, `nc` succeeded) |
| 80 (svclb → Traefik) | DNAT noyau | **timeout** |
| 443 (svclb → Traefik) | DNAT noyau | **timeout** |

Pattern **par port** : même laptop, même passerelle, même instant — 22/6443/4000 passent, 80/443 non.
Cela élimine : panne de routage inter-VLAN (22/6443 prouvent le sens aller-retour), filtrage
hôte (pare-feu inactif), panne svclb/DNAT (pod lima → 401).

## 4. Conclusion et limites

**Constat** : filtrage L4 par port, en amont du nœud, ports web 80/443 du VLAN utilisateurs vers
le VLAN serveur. Cohérent avec le join-test de novembre 2026 (laptop → API `:6443` joignable —
documenté dans `runner-node-vlan-isolation-20261112.md` : ce n'était jamais le port web qui
servait, mais 6443).

**Limites honnêtes** :
1. Le chemin du pod lima traverse le VXLAN (décapsulé puis livraison locale), pas eth0 en clair.
   La combination non testée est « hôte physique du VLAN serveur → eth0 :443 » (le ssh vers
   `compute-lsis-1` a timed-out — hôte injoignable pour test, sans rapport avec le filtrage).
2. Le dispositif filtrant exact (FW campus vs ACL routeur `10.2.251.1`) n'est pas identifié.
3. Le filtrage est-il nouveau ou old-school ? Inconnu — les accès grafana/prometheus/plaque
   depuis ce laptop n'ont pas été testés (question ouverte ; s'ils sont aussi inaccessibles,
   le filtre est antérieur à 2026-12-19).

Ces limites ne changent pas l'actionnable : côté serveur tout est prouvé sain, le remède
(tunnel par un port passant) est vérifié bout-en-bout.

## 5. Workaround déployé : tunnel SSH (2026-12-19)

Port 22 ouvert + litellm sur :4000 du nœud ⇒ tunnel local, validé **200** :

```bash
# Unité systemd utilisateur ~/.config/systemd/user/litellm-tunnel.service
# (ExecStart : ssh -N -o ServerAliveInterval=30 -o ServerAliveCountMax=3
#  -o ExitOnForwardFailure=yes -L 14000:127.0.0.1:4000 bruno@10.2.248.31)
systemctl --user enable --now litellm-tunnel.service
loginctl enable-linger bruno
# Vérification : ss -tln | grep 14000 ; curl avec clé virtuelle → 200
```

Côte opencode : `options.baseURL = "http://127.0.0.1:14000/v1"` (provider `ouranos1`),
clé virtuelle via `$OURANOS_API_KEY` (gopass `litellm/laptop`). La clé ne circule en clair que
sur la loopback du nœud ; le transport inter-VLAN est chiffré par SSH. `Restart=always` (10 s)
+ keepalive : le tunnel se relève seul après coupure réseau ou reboot du nœud.

**Alternative écartée malgré sa disponibilité** : l'exposition directe `http://10.2.248.31:4000/v1`
est **ouverte** depuis le VLAN utilisateurs (mesuré `nc -zv` succeeded, fin de session 2026-12-19) —
mais elle **bypass le middleware `litellm-lan-only`** (API en clair, sans restriction de source,
pour tout le VLAN utilisateurs) et crée un second point d'entrée hors du modèle « un entrypoint,
auth uniforme ». Le tunnel la préserve : tout rentre par :22 chiffré. Bonus opérationnel : si le
filtrage campus s'étendait un jour à :4000, la lane (tunnel) survivrait alors que la voie directe
mourrait sans diagnostic.

## 6. Conséquences et questions ouvertes

1. **Tout service `*.ebruno.fr` sur :443 est injoignable depuis le VLAN utilisateurs** — pas
   seulement litellm. Un accès laptop à grafana/plane/etc. depuis ce réseau hit le même mur.
2. Si d'autres clients laptop ont besoin des services LAN : soit tunnel SSH par service (patron
   ci-dessus — :4000 mesuré non filtré, ce qui en fait le modèle pour tout service hors :80/:443),
   soit exemption réseau côté campus (demande admin réseau).
3. Question ouverte à l'admin réseau : le filtrage 80/443 VLAN utilisateurs → serveur est-il
   une policy volontaire (et depuis quand) ?
