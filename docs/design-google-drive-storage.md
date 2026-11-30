# Stockage des données sur Google Drive

Statut : proposition, phase 1 en cours d'implémentation. La synchro
(phase 2) attend une validation de ce document.

## Contexte

Aujourd'hui, chaque appareil garde ses données dans SQLite et les échange
directement avec un autre appareil : mDNS + TCP sur le même Wi-Fi, ou
WebRTC appairé par QR code (voir le [README](../README.md)). Ce modèle a
deux limites :

- deux appareils doivent être allumés au même moment, sur le même réseau ;
- la version web hébergée sur GitHub Pages ne peut faire ni mDNS ni TCP, et
  l'appairage par QR code est laborieux.

Ce document propose de stocker les données dans le Google Drive de
l'utilisateur, sous forme de Google Sheets lisibles, et de faire du Drive le
point de rendez-vous de tous ses appareils.

## Objectifs

- Se connecter avec un compte Google, y compris dans la version web
  hébergée sur GitHub Pages, sans serveur à nous.
- Retrouver ses collections sur tous ses appareils connectés au même compte.
- Avoir une copie lisible de ses données : un dossier Drive, un Google Sheet
  par collection, les photos en fichiers à côté.
- Garder l'app utilisable hors ligne.

## Hors périmètre

- Modifier les Sheets à la main. Les Sheets sont écrits et relus uniquement
  par l'app. Une modification manuelle peut être écrasée au prochain
  enregistrement.
- Le partage d'un Univers avec un autre compte Google. Le format le permet
  (un dossier par Univers), mais ce sera traité plus tard.
- Le temps réel.

## Choix techniques

### Google Sheets plutôt qu'Excel

Un fichier `.xlsx` sur Drive doit être téléchargé, modifié puis renvoyé en
entier à chaque changement. L'API Google Sheets écrit directement dans les
cellules. L'utilisateur peut toujours exporter un Sheet en Excel depuis
Drive.

### Authentification

- Package `google_sign_in`, qui passe par Google Identity Services sur le
  web et par les SDK natifs sur iOS et Android.
- Scope unique : `https://www.googleapis.com/auth/drive.file`. L'app ne voit
  que les fichiers qu'elle a créés elle-même. Ce scope ne demande pas de
  vérification de l'app par Google.
- Un client OAuth par plateforme, créé dans Google Cloud Console. Le client
  ID web est passé au build par `--dart-define=GOOGLE_CLIENT_ID=...`. Il
  n'est pas secret. Voir [Configuration](#configuration).
- Sur le web, le jeton d'accès expire au bout d'une heure environ et il n'y a
  pas de jeton de rafraîchissement sans serveur. L'app redemande
  l'autorisation quand le jeton a expiré.

### Appels aux API

Appels REST directs avec le package `http`, déjà utilisé par le projet,
plutôt que le package `googleapis`. On n'utilise qu'une dizaine d'appels :

| Besoin | Appel |
|---|---|
| Chercher un fichier de l'app | `GET drive/v3/files?q=appProperties has {...}` |
| Créer un dossier ou un Sheet | `POST drive/v3/files` (types `folder` et `spreadsheet`) |
| Renommer | `PATCH drive/v3/files/{id}` |
| Envoyer une photo | `POST upload/drive/v3/files?uploadType=multipart` |
| Télécharger une photo | `GET drive/v3/files/{id}?alt=media` |
| Lire un onglet | `GET sheets/v4/spreadsheets/{id}/values/{onglet}` |
| Réécrire un onglet | `POST .../values/{onglet}:clear` puis `PUT .../values/{onglet}` |
| Créer un onglet | `POST sheets/v4/spreadsheets/{id}:batchUpdate` (`addSheet`) |

## Organisation dans Drive

```
Mon Drive/
  CollectionSync/                  dossier racine
    CollectionSync (index)         Sheet : onglets « Univers » et « Collections »
    Figurines/                     un dossier par Univers
      Star Wars                    un Sheet par Collection : onglet « Objets »
      Marvel
      Photos/                      photos et fichiers joints de l'Univers
        3f2a9c….jpg
```

Les noms affichés dans Drive ne servent qu'à la lecture humaine. L'app
retrouve chaque fichier par ses `appProperties`, des métadonnées invisibles
posées à la création. Un renommage dans l'app renomme le fichier Drive, et
un renommage à la main dans Drive ne casse rien.

| Fichier | `appProperties` |
|---|---|
| Dossier racine | `csRole=root`, `csOwnerId`, `csOwnerName` |
| Sheet index | `csRole=index` |
| Dossier d'Univers | `csRole=universe`, `csId=<universeId>` |
| Sheet de Collection | `csRole=collection`, `csId=<collectionId>` |
| Dossier Photos | `csRole=photos`, `csUniverseId=<universeId>` |
| Photo ou fichier joint | `csRole=blob`, `csHash=<sha1 du contenu>` |

## Format des Sheets

La ligne 1 contient les en-têtes. L'app repère les colonnes par leur
en-tête, pas par leur position.

### Index, onglet « Univers »

`id`, `Nom`, `ownerId`, puis les colonnes de version communes :
`versionId`, `parentVersionId`, `parentVersionId2`, `updatedByDevice`,
`updatedAt`, `deleted`.

### Index, onglet « Collections »

`id`, `universeId`, `Nom`, `ownerId`, `schemaJson`, puis les colonnes de
version communes.

`schemaJson` est le schéma de la collection tel qu'il est stocké en local
(voir `lib/models/field_schema.dart`).

### Collection, onglet « Objets »

Une ligne par objet, y compris les objets supprimés (`deleted` vaut `TRUE`).
Sans ces lignes, un autre appareil ne saurait pas qu'un objet a été
supprimé et le recréerait.

1. Champs de base, relus par l'app : `Nom`, `Catégorie`, `Quantité`,
   `Valeur estimée`, `État`, `Notes`, `Possédé`.
2. Colonnes d'affichage, jamais relues : `Photos` (nombre de photos), puis
   une colonne par champ personnalisé, avec son libellé en en-tête.
3. Colonnes techniques : `id`, `ownerId`, `photoRefs`, `customValuesJson`,
   puis les colonnes de version communes.

`photoRefs` est une liste JSON de références de photos (voir ci-dessous).
`customValuesJson` contient les valeurs des champs personnalisés. Les champs
de type Photo et Fichier y sont remplacés par des références, pour ne pas
dépasser la limite de 50 000 caractères par cellule.

### Photos et fichiers joints

Aujourd'hui, les photos et fichiers joints sont stockés en base64 dans
SQLite. Sur Drive, chacun devient un fichier dans le dossier `Photos/` de
son Univers, nommé par l'empreinte SHA-1 de son contenu.

- Une référence vaut `{"hash": "<sha1>", "fileId": "<id Drive>"}`. Pour un
  fichier joint, on ajoute son nom : `{"hash", "fileId", "name"}`.
- Un contenu identique n'est envoyé qu'une fois. Avant d'envoyer, l'app liste
  le dossier `Photos/` et saute les empreintes déjà présentes.
- Un fichier ne change jamais après envoi. Il ne peut donc pas créer de
  conflit.
- À la lecture, l'app télécharge les fichiers qu'elle n'a pas encore et les
  remet en base64 dans SQLite. Stocker les photos en fichiers en local plutôt
  qu'en base64 est une amélioration séparée.

Les fichiers que plus aucun objet ne référence ne sont pas supprimés en
phase 1.

## Données locales

SQLite (drift) reste la base de l'app : l'interface la lit et l'écrit sans
attendre le réseau, et l'app marche hors ligne. Drive est une copie
distante.

Une colonne `driveVersionId` est ajoutée aux tables `Universes`,
`Collections` et `Items`. Elle contient la dernière version de l'entité que
cet appareil a lue sur Drive ou écrite sur Drive. Elle sert de point de
référence commun à la synchro (voir [Phase 2](#phase-2--synchro-par-drive)).

## Phase 1 : enregistrer et charger

C'est la phase implémentée maintenant. L'utilisateur déclenche chaque
opération à la main, depuis l'écran « Google Drive ».

**Se connecter** : connexion Google, puis autorisation du scope
`drive.file`.

**Enregistrer sur Drive** : envoie tout le contenu du profil actif.

1. Retrouver ou créer le dossier racine et le Sheet index.
2. Pour chaque Univers : retrouver ou créer son dossier, le renommer si
   besoin, puis retrouver ou créer son dossier `Photos/`.
3. Envoyer les photos et fichiers joints absents de `Photos/`.
4. Réécrire les onglets « Univers » et « Collections » de l'index.
5. Pour chaque Collection : retrouver ou créer son Sheet, le renommer si
   besoin, puis réécrire l'onglet « Objets ».
6. Mettre `driveVersionId = versionId` sur chaque entité envoyée.

Chaque onglet est réécrit en entier. C'est simple, et ça reste dans les
quotas tant que l'app est la seule à écrire.

**Propriétaire du Drive** : le dossier racine retient le profil local qui
l'a créé (`csOwnerId`, `csOwnerName`). Seul ce profil peut enregistrer. Au
chargement sur un autre appareil, ce profil y est créé s'il n'existe pas, et
l'app propose de l'activer. C'est une solution provisoire en attendant de
trancher la question ouverte n° 1.

**Charger depuis Drive** : lit l'index et tous les Sheets de Collection,
puis compare chaque entité distante à sa version locale :

- entité absente en local : on l'ajoute ;
- version locale identique ou inchangée depuis le dernier passage par Drive
  (`versionId == driveVersionId`) : on applique la version distante ;
- version distante inchangée depuis le dernier passage
  (`distante == driveVersionId`) : on garde la version locale ;
- les deux ont changé : conflit. En phase 1, on garde la version locale et
  on affiche le nombre de conflits. La résolution arrive en phase 2.

Les photos manquantes en local sont téléchargées.

**Synchro existante** : la synchro Wi-Fi et QR code est désactivée et ses
boutons sont grisés en attendant la phase 2. Son code reste en place.

## Phase 2 : synchro par Drive

À valider avant implémentation.

Le Drive joue le rôle d'un appareil distant. Un cycle de synchro enchaîne
« charger » puis « enregistrer », mais seulement pour ce qui a changé :

1. **Détecter les changements** : lire le `modifiedTime` de l'index et des
   Sheets de Collection. Ne relire que les Sheets modifiés depuis le
   dernier cycle.
2. **Récupérer et fusionner** : même règle qu'en phase 1, avec
   `driveVersionId` comme référence commune. Les conflits passent par
   l'écran de résolution existant (`ConflictResolutionScreen`). La version
   choisie a pour parents les deux versions en conflit.
3. **Envoyer** : écrire les entités dont `versionId != driveVersionId`. Le
   fait de réécrire seulement les lignes modifiées plutôt que l'onglet entier
   reste à décider (voir [Questions ouvertes](#questions-ouvertes)).

**Déclenchement** : au lancement, au retour au premier plan, quelques
secondes après une modification locale, et avec un bouton « Synchroniser ».

**Écritures simultanées** : l'API Sheets n'a pas d'écriture conditionnelle.
Si deux appareils écrivent la même ligne en même temps, le second écrase le
premier. Le premier garde sa version en local : au cycle suivant, il voit
une version distante qui n'est pas celle qu'il attendait, et le conflit
apparaît normalement. Rien n'est perdu.

**Ce qui disparaît** : `lib/sync/lan/`, `socket_channel.dart`,
`webrtc_pairing.dart`, `webrtc_signal.dart`, `sync_protocol.dart`, les écrans
`peers_screen.dart` et `qr_sync_screen.dart`, et les dépendances `bonsoir`,
`flutter_webrtc` et `qr_flutter`.

## Questions ouvertes

1. **Profils et comptes Google.** Un appareil peut héberger plusieurs
   profils locaux. Proposition : chaque profil est lié à un compte Google, et
   l'`ownerId` des contenus créés devient l'identifiant du compte. Il faut
   alors migrer les `ownerId` existants à la première connexion.
2. **Le flux de revue des changements** (`review_changes_screen.dart`)
   n'a plus de sens pour son propre Drive. À supprimer, ou à garder pour les
   Univers partagés plus tard ?
3. **Écriture par ligne ou par onglet en phase 2.** Réécrire l'onglet entier
   est simple, mais élargit la fenêtre où deux appareils s'écrasent.
   Écrire par ligne demande de connaître le numéro de ligne de chaque `id`.
4. **Nettoyage des photos orphelines** sur Drive.
5. **Mobile** : faut-il garder SQLite en base64 pour les photos, ou passer à
   des fichiers locaux en même temps ?

## Configuration

Une seule fois, dans [Google Cloud Console](https://console.cloud.google.com/) :

1. Créer un projet et activer les API **Google Drive** et **Google Sheets**.
2. Configurer l'écran de consentement OAuth : type « Externe », scope
   `.../auth/drive.file`. Tant que l'app est en mode « Test », seuls les
   comptes ajoutés comme testeurs peuvent se connecter.
3. Créer un **ID client OAuth de type « Application Web »** avec les
   origines JavaScript autorisées :
   - `https://<compte>.github.io` pour la version hébergée ;
   - `http://localhost:<port>` pour le développement local.
4. Pour iOS et Android, créer un ID client par plateforme (voir la
   documentation du package `google_sign_in`).

Le client ID web est passé au build :

```bash
flutter run -d chrome --web-port 5000 --dart-define=GOOGLE_CLIENT_ID=<id>.apps.googleusercontent.com
```

Pour GitHub Pages, ajouter un secret de dépôt `GOOGLE_CLIENT_ID`. Le
workflow `deploy-web.yml` le transmet à `flutter build web`.

Sans client ID, l'écran « Google Drive » indique que la connexion n'est pas
configurée, et le reste de l'app fonctionne normalement.
