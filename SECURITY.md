# Sécurité

## Signaler une faille

Ne pas ouvrir d'issue publique. Utiliser le [signalement privé GitHub](https://github.com/leolesimple/tools/security/advisories/new), en indiquant :

- l'outil et la version (hash du commit) ;
- le système concerné ;
- les étapes pour reproduire.

## Versions suivies

Seule la dernière version de `main` reçoit des correctifs.

## Avant de lancer un script

Ces scripts s'exécutent en root. Pour lire le contenu avant de l'exécuter :

```bash
curl -fsSL https://raw.githubusercontent.com/leolesimple/tools/main/ssh-notify/install.sh -o install.sh
less install.sh
sudo bash install.sh
```

Pour figer une version, remplacer `main` par le hash d'un commit dans l'URL.
