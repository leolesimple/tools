# ssh-notify

Envoie un message sur Discord à chaque connexion et déconnexion SSH réussie : serveur, utilisateur, IP, port, localisation et heure. Pour Debian et Ubuntu.

## Installer ou mettre à jour

1. Dans Discord : paramètres du salon, Intégrations, Webhooks, Nouveau webhook, Copier l'URL.
2. Sur le serveur :

```bash
curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/ssh-notify/install.sh | sudo bash
```

3. Coller l'URL quand le script la demande. La saisie est masquée, rien ne s'affiche.

Un message de test arrive sur Discord. Garder la session ouverte et se connecter depuis un second terminal pour vérifier en vrai.

## Désinstaller

```bash
curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/ssh-notify/install.sh | sudo bash -s -- --uninstall
```

## Ce que le script modifie

| Fichier | Contenu |
|---|---|
| `/usr/local/sbin/ssh-discord-notify.sh` | Le script de notification |
| `/etc/ssh-discord-webhook` | L'URL du webhook, lisible par root seulement |
| `/etc/pam.d/sshd` | Une ligne `pam_exec` en `optional` : un échec ne bloque pas la connexion |

Les fichiers remplacés sont sauvegardés dans `/root/ssh-notify-backup/`. `curl` et `jq` sont installés s'ils manquent.

Pour les adresses publiques, l'IP du client est envoyée à ip-api.com, en HTTP, afin d'obtenir la localisation.
