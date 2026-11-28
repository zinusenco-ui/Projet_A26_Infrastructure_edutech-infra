# EduTech Campus — Infrastructure Linux & DevSecOps

Plateforme d'hébergement sécurisée et observabilité haute disponibilité.
Projet de session — **Administration des réseaux (420-3R4-VL)**, Cégep de Valleyfield.

| Rôle | Responsabilités |
|---|---|
| Administrateur Réseau & Identité | Piliers 1–2 : routage, pare-feu, SSH/bastion, DNS/DHCP, OpenLDAP, SSSD/PAM, Samba, CUPS |
| Ingénieur DevSecOps & Cloud | Piliers 3–5 : Docker Compose, Nginx TLS, scripts Bash, sauvegardes, Prometheus/Grafana |

## Architecture

| Machine | Zone | Adresse | Services |
|---|---|---|---|
| `gw-fw` | Passerelle | `10.10.10.1` / `10.10.20.1` / `10.10.99.1` | Routage inter-zones, nftables, NAT |
| `srv-web` | DMZ `10.10.10.0/24` | `10.10.10.10` | Docker : Nginx, portail, API, PostgreSQL |
| `srv-infra` | LAN `10.10.20.0/24` | `10.10.20.10` | BIND9, DHCP, OpenLDAP, Samba, CUPS |
| `bastion` | Gestion `10.10.99.0/24` | `10.10.99.10` | Bastion SSH, Prometheus, Grafana |
| `client01` | LAN | DHCP | Poste de démonstration |

## Arborescence

```
.
├── docker/                 Pilier 3 — pile applicative conteneurisée
│   ├── docker-compose.yml  Orchestration nginx / portal / api / db
│   ├── daemon.json         Configuration durcie du démon Docker
│   ├── nginx/              Reverse proxy : nginx.conf, hôtes virtuels, TLS, en-têtes
│   ├── portal/             Portail web statique (Dockerfile + HTML/CSS/JS)
│   ├── api/                API FastAPI (Dockerfile multi-étapes)
│   └── db/init/            Schéma, données de démo, rôle lecture seule
├── scripts/                Installation, certificats, secrets (+ sauvegardes au Pilier 4)
└── tests/                  Scripts de validation automatique
```

---

## Pilier 3 — Conteneurisation et reverse proxy

### Flux et cloisonnement

```
 client ──HTTPS 443──► nginx ─┬─ front_net ──────────► portal  (statique)
         (HTTP 80 → 301)      └─ app_net (internal) ──► api ── db_net (internal) ──► db
```

| Réseau Docker | Type | Membres | Rôle |
|---|---|---|---|
| `front_net` (172.20.1.0/24) | bridge | nginx, portal | Seul réseau avec ports publiés |
| `app_net` (172.20.2.0/24) | bridge **internal** | nginx, api | Pas de sortie Internet |
| `db_net` (172.20.3.0/24) | bridge **internal** | api, db | nginx n'atteint **pas** la BD |

### Mesures de sécurité

- **TLS** : TLS 1.2/1.3 seulement, suites ECDHE/AEAD, certificat ECDSA signé par une CA interne, HSTS 2 ans, noms d'hôte inconnus rejetés (`ssl_reject_handshake`).
- **HTTP/2**, keepalive vers l'amont, gzip.
- **Rate limiting** : 20 req/s par IP sur le portail, 5 req/s sur l'API (réponse `429`), connexions simultanées limitées.
- **En-têtes** : CSP stricte, HSTS, X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, COOP/CORP ; version de nginx masquée.
- **Conteneurs** : utilisateurs non-root, `cap_drop: ALL`, `no-new-privileges`, système de fichiers en lecture seule, limites CPU/mémoire, healthchecks.
- **Secrets** : mots de passe aléatoires montés via Docker secrets (jamais en variable d'environnement ni dans Git).
- **Base de données** : authentification SCRAM-SHA-256, l'API utilise un rôle **lecture seule**, port 5432 non publié.

### Déploiement sur `srv-web`

```bash
git clone <url-du-depot> ~/edutech-infra && cd ~/edutech-infra
chmod +x scripts/*.sh tests/*.sh

sudo ./scripts/install-docker.sh "$USER"   # puis se déconnecter/reconnecter
./scripts/init-secrets.sh                  # mots de passe BD + docker/.env
sudo ./scripts/gen-certs.sh                # CA interne + certificat serveur

cd docker && docker compose up -d --build
docker compose ps                          # les 4 services doivent être "healthy"
cd .. && ./tests/test-pilier3.sh           # validation automatique
```

### Prérequis côté équipe Réseau

- **DNS (BIND9)** : enregistrements `portail.edutech.local` et `api.edutech.local` → `10.10.10.10`.
- **Pare-feu** : autoriser TCP 80/443 vers `10.10.10.10` ; TCP 9100 (Node Exporter) et 8080 (cAdvisor) depuis `10.10.99.10` uniquement (Pilier 5).
- **Postes clients** : importer `docker/nginx/certs/ca.crt` comme autorité de confiance
  (Ubuntu : copier dans `/usr/local/share/ca-certificates/edutech-ca.crt` puis `sudo update-ca-certificates`).

> ⚠️ Docker insère ses propres règles iptables et **contourne UFW** pour les ports publiés.
> Le filtrage des ports 80/443 de `srv-web` doit donc se faire sur `gw-fw` (ou via la chaîne `DOCKER-USER`).
