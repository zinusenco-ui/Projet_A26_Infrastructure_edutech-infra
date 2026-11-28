# Plan de sauvegarde et de reprise d'activité (PRA)

## 1. Objectifs

| Indicateur | Cible | Justification |
|---|---|---|
| **RPO** (perte de données max.) | 24 h | Sauvegarde quotidienne ; contenu pédagogique peu volatil |
| **RTO** (durée d'interruption max.) | 30 min | Restauration scriptée, durée mesurée chaque semaine par `test-restore.sh` |
| Rétention | 7 quotidiennes + 4 hebdomadaires (serveurs), 35 jours (bastion) | ≈ 1 mois d'historique |

Règle **3-2-1** : données de production + archive chiffrée locale (`/var/backups/edutech`) + copie hors site sur `bastion` (autre zone réseau, autre machine).

## 2. Périmètre

| Hôte | Composant | Méthode | Pourquoi |
|---|---|---|---|
| srv-web | Base PostgreSQL | `pg_dump -Fc` + `pg_dumpall --globals-only` | Copie logique cohérente, même pendant l'activité |
| srv-web | Volume `edutech_db_data` | `tar` via conteneur jetable (lecture seule, sans réseau) | Restauration rapide de l'état brut |
| srv-web | Configuration | `.env`, secrets, certificats + commit Git déployé | Le code est dans Git ; seuls les éléments hors Git sont sauvegardés |
| srv-infra | Annuaire OpenLDAP | `slapcat -n 0` (cn=config) et `-n 1` (données) | Export LDIF standard, sûr à chaud avec MDB |

## 3. Chaîne de sauvegarde

```
02h15 srv-infra  backup.sh (ldap) ─┐
02h30 srv-web    backup.sh (db, volumes, config) ─┤  archive .tar.gz.gpg (AES-256) + .sha256
                                                  │  test de déchiffrement immédiat
03h30 bastion    pull-offsite.sh ◄────────────────┘  rsync en lecture seule (rrsync) + vérif. SHA-256
04h00 srv-web    maintenance.sh
Dim. 05h00       test-restore.sh  (restauration réelle dans un conteneur jetable)
```

**Sécurité de la chaîne**
- Chiffrement symétrique GPG **AES-256** (S2K SHA-512) ; phrase de passe dans `/etc/edutech/backup.passphrase` (`root`, `600`) et **copie hors ligne obligatoire**.
- Le bastion ne possède **pas** la phrase de passe : il stocke uniquement des archives chiffrées.
- Modèle **pull** : `srv-web` (DMZ) n'ouvre aucune connexion vers la zone de gestion ; le bastion se connecte avec une clé Ed25519 limitée par `authorized_keys` à son IP, sans shell, en **lecture seule** (`rrsync -ro`). Un serveur compromis ne peut pas effacer les copies hors site.
- Verrou `flock` (pas d'exécutions concurrentes), contrôle d'espace disque, gestion d'erreurs `set -Eeuo pipefail` + `trap`.
- Journal d'audit : `/var/log/edutech/*.log` (rotation hebdomadaire, 12 semaines) et syslog (`journalctl -t edutech-backup`).
- Supervision : chaque script publie ses métriques (`edutech_backup_last_status`, `edutech_restore_test_last_status`, `edutech_offsite_last_status`…) → alertes Grafana (Pilier 5).

## 4. Procédures de restauration

> Préalable : `sudo ./scripts/restore.sh --list` pour choisir l'archive. Si l'archive locale est perdue, la récupérer depuis le bastion : `scp bastion:/srv/backups/srv-web/daily/<archive>* /var/backups/edutech/daily/`.

### Scénario A — Données de la base corrompues ou supprimées
```bash
sudo ./scripts/restore.sh latest --only db
```
L'API est arrêtée, `pg_restore --clean --single-transaction` est appliqué (tout ou rien), puis la pile redémarre et le nombre de cours est affiché.

### Scénario B — Volume Docker détruit (`docker compose down -v`)
```bash
sudo ./scripts/restore.sh latest --only volumes
sudo ./scripts/restore.sh latest --only db      # remet la copie logique par-dessus
```

### Scénario C — Perte totale de srv-web
1. Réinstaller Ubuntu Server 24.04 (IP `10.10.10.10`), `git clone` du dépôt.
2. `sudo ./scripts/install-docker.sh <admin>` puis `sudo ./scripts/install-backup.sh web "<clé du bastion>"`.
3. Remettre la phrase de passe d'origine dans `/etc/edutech/backup.passphrase` (copie hors ligne).
4. Récupérer la dernière archive depuis le bastion, puis :
   ```bash
   sudo ./scripts/restore.sh <archive> --only config
   cd docker && docker compose up -d --build && cd ..
   sudo ./scripts/restore.sh <archive> --only db
   ./tests/test-pilier3.sh
   ```

### Scénario D — Annuaire LDAP corrompu (sur srv-infra)
```bash
sudo ./scripts/restore.sh latest --only ldap
```
`slapd` est arrêté, l'ancienne base est mise de côté (`/var/lib/ldap.avant-restauration.*`), `slapadd` recharge le LDIF ; en cas d'échec, retour automatique à l'état précédent.

## 5. Tests du plan

| Test | Fréquence | Preuve |
|---|---|---|
| Déchiffrement complet de chaque archive | À chaque sauvegarde | Journal `backup.log` |
| Restauration dans un PostgreSQL jetable | Hebdomadaire | `restore-test.log`, métrique `edutech_restore_test_last_status` |
| Restauration réelle (scénarios A à D) | Avant la démonstration | Durée affichée = RTO mesuré |

## 6. Mise en place côté srv-infra (équipe Réseau & Identité)

```bash
git clone <dépôt> ~/edutech-infra && cd ~/edutech-infra
sudo ./scripts/install-backup.sh ldap "<clé publique affichée par le bastion>"
sudo ./scripts/backup.sh && sudo ./scripts/test-restore.sh
```
Pare-feu : autoriser SSH (22/TCP) **de** `10.10.99.10` **vers** `10.10.10.10` et `10.10.20.10` (déjà nécessaire pour le bastion).
