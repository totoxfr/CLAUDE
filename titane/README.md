# TITANE

Optimiseur Windows 10 (2004+) et 11, en un seul script lisible. Chaque réglage est réversible.

## Démarrer

1. Télécharge le dossier `titane`, puis lis `TITANE.ps1` si tu veux vérifier ce qu'il fait.
2. Double-clique sur `Lancer-TITANE.cmd` et accepte la demande administrateur.
3. Choisis **1. Diagnostic** (ne modifie rien), puis **2. Optimisation rapide**.
4. Pour alléger Windows : **4. Débloat maximum**. Tout est listé, tu tapes les numéros à garder.
   Sur un PC tout neuf, relance-le le lendemain : Windows ajoute encore des applis après l'installation.
5. Redémarre, puis Boîte à outils > Sauvegarde > **Vérifier que les réglages tiennent**.
6. Un souci ? **6. Annuler une session**, puis redémarre.

## Ligne de commande

Dans PowerShell **en administrateur**, depuis le dossier :

```powershell
powershell -ExecutionPolicy Bypass -File .\TITANE.ps1 -Quick -DryRun
```

| Option | Effet |
|---|---|
| `-ProbeOnly` | Diagnostic, sans droits administrateur |
| `-List` | Tous les réglages et outils |
| `-Quick` | Réglages recommandés |
| `-Debloat` | Débloat maximum : applis, tâches, télémétrie, publicités |
| `-Advanced` | 13 étapes, tu choisis chaque réglage |
| `-Only id1,id2` | Seulement ces réglages |
| `-Toolbox`, `-Tool <id>` | Boîte à outils, ou un outil précis |
| `-Undo` (`-Session <id>`) | Annuler une session |
| `-DryRun` | Montrer sans modifier |
| `-Yes` | Répondre oui partout |
| `-NoRestorePoint` | Se contenter du journal d'annulation |

## Les protections

- **Journal** : l'ancienne valeur est enregistrée avant chaque modification, dans `C:\ProgramData\TITANE`.
- **Relecture** : si une valeur ne tient pas, le réglage entier est annulé.
- **Contrôle avant/après** : réseau, services, Store, Capture, Edge, NVIDIA. Si l'un disparaît, TITANE propose de tout annuler.
- **Liste protégée** : le moteur refuse de toucher à Windows Update, Defender, au réseau, au Store, à Edge, à NVIDIA, au Bluetooth ou à l'impression. Aucun service n'est jamais désactivé.
- **Aucun téléchargement** de code.

Non annulables par `-Undo` : les outils marqués `*`, et certaines applications désinstallées (à reprendre dans le Store).

## Volontairement absent

- `NetworkThrottlingIndex`, réglages TCP/DNS/carte réseau : gain non démontré, risque réel de dégrader la connexion.
- `SystemResponsiveness = 0` : Windows le ramène à 20, la valeur par défaut. TITANE utilise 10.
- `useplatformclock`, `disabledynamictick` : peuvent augmenter la latence. Un outil sert à les retirer.
- Désactivation de SysMain, de la recherche, du fichier d'échange, de Defender, de l'isolation du noyau.
- Désinstaller Edge, WebView2, le Store, OneDrive, Xbox, Photos, Bloc-notes : d'autres applis en dépendent, ou tes fichiers.
- Retirer les applis pour tous les comptes : l'annulation deviendrait impossible.
- Couper les Widgets : Windows 11 l'interdit aux scripts. `-Tool widgets` ouvre la page des Paramètres.

## Tests

`tests/Logique.Tests.ps1` simule Windows. `tests/Windows.Tests.ps1` modifie réellement le système puis annule : **machine jetable uniquement**. GitHub Actions les lance sur Windows 11, Server 2025 et Server 2022.
