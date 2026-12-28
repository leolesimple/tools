![server-baseline : un serveur neuf, verrouillé en une commande](./assets/cover.png)

# server-baseline

Socle de sécurité pour un serveur Debian ou Ubuntu : SSH par clé, pare-feu, mises à jour automatiques et CrowdSec. Si la nouvelle configuration coupe l'accès, l'ancienne revient toute seule.

## Avant de commencer

Il faut un compte autre que root, avec `sudo`, un mot de passe et une clé SSH. Sur un serveur livré avec un accès root :

```bash
adduser NOM
usermod -aG sudo NOM
```

Puis, depuis sa machine : `ssh-copy-id NOM@SERVEUR`.

Le script vérifie ces points et s'arrête sans rien modifier s'il en manque un.

## Installer

1. Sur le serveur, connecté avec ce compte :

```bash
curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/server-baseline/install.sh | sudo bash
```

2. Choisir le port SSH, lire le résumé, valider.
3. **Garder la session ouverte.** Dans les 10 minutes, depuis un second terminal :

```bash
ssh -p PORT NOM@SERVEUR
sudo server-baseline confirm
```

Sans confirmation, SSH et UFW reprennent leur ancienne configuration.

Si l'hébergeur a son propre pare-feu, y ouvrir le nouveau port avant de lancer le script.

### Options

| Option | Effet |
|---|---|
| `--user NOM` | Compte autorisé en SSH (par défaut : celui qui lance `sudo`) |
| `--port PORT` | Port SSH (par défaut : le port actuel) |
| `--allow 443/tcp` | Ouvre un port de plus dans UFW, répétable |
| `--skip-crowdsec` | N'installe pas CrowdSec |
| `--yes` | N'attend pas de validation avant d'appliquer |

Avec `curl`, les options se placent après `-s --` :

```bash
curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/server-baseline/install.sh | sudo bash -s -- --port 2222 --allow 443/tcp
```

## Comment ça marche

```text
Vérifications > paquets > CrowdSec > sauvegarde + minuteur > UFW > SSH > confirmation
```

1. Tout ce qui ne touche pas à l'accès passe en premier. Si une installation échoue, SSH n'a pas bougé.
2. Le script sauvegarde SSH et UFW, puis arme un minuteur systemd de 10 minutes. Il survit à un redémarrage.
3. Il applique UFW, puis SSH, et contrôle la configuration réellement lue par `sshd`. Si un autre fichier la contredit, il annule aussitôt.
4. `confirm` n'accepte qu'une connexion SSH ouverte après le changement, sur le bon port : c'est la preuve que l'accès fonctionne. L'ancien port est alors fermé dans UFW.

## Commandes

| Commande | Effet |
|---|---|
| `sudo server-baseline status` | État de SSH, UFW, mises à jour et CrowdSec |
| `sudo server-baseline confirm` | Valide la configuration |
| `sudo server-baseline confirm --force` | Valide depuis une console (KVM), sans connexion SSH |
| `sudo server-baseline rollback` | Annule tout de suite, tant que rien n'est confirmé |

## Ce que le script modifie

| Élément | Contenu |
|---|---|
| `/etc/ssh/sshd_config.d/00-server-baseline.conf` | Port, clé obligatoire, root refusé, un seul compte autorisé |
| Autres fichiers `sshd` | Les lignes `Port` sont commentées |
| UFW | Entrées bloquées sauf SSH et `--allow` ; les règles existantes sont gardées |
| `/etc/apt/apt.conf.d/20auto-upgrades` | Mises à jour de sécurité automatiques, sans redémarrage |
| CrowdSec | Dépôt officiel, moteur, bouncer nftables, collection `sshd` |
| `/etc/systemd/resolved.conf.d/server-baseline.conf` | LLMNR (Link-Local Multicast Name Resolution) coupé |
| `/usr/local/sbin/server-baseline` | La commande de confirmation et de retour en arrière |

La sauvegarde est dans `/var/lib/server-baseline/`, le journal d'installation dans `/var/log/server-baseline.log`.

## À savoir

- **Docker contourne UFW.** Un port publié reste joignable de l'extérieur : le lier à `127.0.0.1` pour le garder privé.
- **CrowdSec peut bannir ton IP** après plusieurs échecs SSH rapprochés. Depuis une console : `sudo cscli decisions delete --ip ADRESSE`.
- Le retour en arrière concerne SSH et UFW. Les paquets installés restent en place.
- Testé sur Debian 13 et Ubuntu 24.04.

## Licence

Script et documentation sous [AGPL-3.0](../LICENSE). La bannière est exclue : voir [VISUELS.md](../VISUELS.md).
