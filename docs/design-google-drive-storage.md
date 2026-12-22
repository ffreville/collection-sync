# Stockage des données sur Google Drive

Statut : étape 1 implémentée (Drive obligatoire, enregistrement
automatique), ainsi que le [partage entre amis](#partage-entre-amis).
L'étape 2 attend une validation de ce document.

## Contexte

Jusqu'ici, chaque appareil gardait ses données dans SQLite et les échangeait
directement avec un autre appareil : mDNS + TCP sur le même Wi-Fi, ou
WebRTC appairé par QR code. Ce modèle a deux limites :

- deux appareils doivent être allumés au même moment, sur le même réseau ;
- la version web hébergée sur GitHub Pages ne peut faire ni mDNS ni TCP, et
  l'appairage par QR code est laborieux.

Les données vivent désormais dans le Google Drive de l'utilisateur, sous
forme de Google Sheets lisibles. Le Drive est le point de rendez-vous de
tous ses appareils.

## Objectifs

- Se connecter avec un compte Google, y compris dans la version web
  hébergée sur GitHub Pages, sans serveur à nous.
- Retrouver ses collections sur tous ses appareils connectés au même compte.
- Avoir une copie lisible de ses données : un dossier Drive, un Google Sheet
  par collection, les photos en fichiers à côté.

## Hors périmètre

- **L'usage hors ligne.** L'app est d'abord un site web : sans connexion à
  Google, elle ne s'ouvre pas.
- **La reprise des données existantes.** On repart de zéro : les données
  locales des versions précédentes ne sont ni migrées ni importées.
- **Modifier les Sheets à la main.** Les Sheets sont écrits et relus
  uniquement par l'app. Une modification manuelle peut être écrasée.
- **Le partage d'un seul Univers ou d'une seule Collection.** Entre amis, on
  partage tout.
- **Le temps réel.**

## Choix techniques

### Google Sheets plutôt qu'Excel

Un fichier `.xlsx` sur Drive doit être téléchargé, modifié puis renvoyé en
entier à chaque changement. L'API Google Sheets écrit directement dans les
cellules. L'utilisateur peut toujours exporter un Sheet en Excel depuis
Drive.

### Authentification

- Package `google_sign_in`, qui passe par Google Identity Services sur le
  web et par les SDK natifs sur iOS et Android.
- Deux scopes :
  - `https://www.googleapis.com/auth/drive.file` pour créer, modifier et
    partager les fichiers de l'app ;
  - `https://www.googleapis.com/auth/drive.readonly` pour lire les
    collections des amis. Il donne le droit de lire tout le Drive de
    l'utilisateur : Google n'a pas de scope plus étroit pour lire le dossier
    d'un autre. L'app ne cherche que les fichiers portant ses
    `appProperties`. Ce scope est « restreint » : publier l'app au-delà du
    mode « Test » (100 comptes) demanderait une vérification par Google.
- Un client OAuth par plateforme, créé dans Google Cloud Console. Le client
  ID web est passé au build par `--dart-define=GOOGLE_CLIENT_ID=...`. Il
  n'est pas secret. Voir [Configuration](#configuration).
- Sur le web, la connexion se fait toujours par un bouton (popup Google), y
  compris à chaque ouverture du site. Sur mobile, l'app se reconnecte seule
  si l'utilisateur s'est déjà connecté.
- Sur le web, le jeton d'accès expire au bout d'une heure environ et il n'y a
  pas de jeton de rafraîchissement sans serveur. L'app demande alors de se
  reconnecter, et garde les modifications en attente.

### Appels aux API

Appels REST directs avec le package `http` plutôt que le package
`googleapis`. L'app n'utilise que ces appels (`lib/drive/drive_api.dart`) :

| Besoin | Appel |
|---|---|
| Lister les fichiers de l'app | `GET drive/v3/files?q=...` (fichiers à moi, avec un `csRole`) |
| Créer un dossier | `POST drive/v3/files` |
| Créer un Sheet avec ses onglets | `POST sheets/v4/spreadsheets`, puis `PATCH drive/v3/files/{id}` pour le ranger et l'étiqueter |
| Renommer | `PATCH drive/v3/files/{id}` |
| Envoyer une photo | `POST upload/drive/v3/files?uploadType=multipart` |
| Télécharger une photo | `GET drive/v3/files/{id}?alt=media` |
| Lire un onglet | `GET sheets/v4/spreadsheets/{id}/values/{onglet}` |
| Réécrire des onglets | `POST .../values:batchClear` puis `POST .../values:batchUpdate` |
| Partager, voir et arrêter le partage | `POST`, `GET`, `DELETE drive/v3/files/{id}/permissions` |
| Nom du compte | `GET drive/v3/about?fields=user` |

La liste est filtrée sur `'me' in owners` et sur `csRole` : elle ne contient
que les fichiers de l'app dans le Drive de l'utilisateur, jamais ceux d'un
ami. Un seul appel paginé suffit donc à tout retrouver.

## Organisation dans Drive

```
Mon Drive/
  CollectionSync/                  dossier racine
    CollectionSync (index)         Sheet : onglets « Profils », « Univers », « Collections »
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
| Dossier racine | `csRole=root` |
| Sheet index | `csRole=index` |
| Dossier d'Univers | `csRole=universe`, `csId=<universeId>` |
| Sheet de Collection | `csRole=collection`, `csId=<collectionId>` |
| Dossier Photos | `csRole=photos`, `csUniverseId=<universeId>` |
| Photo ou fichier joint | `csRole=blob`, `csHash=<sha1 du contenu>` |

## Format des Sheets

La ligne 1 contient les en-têtes. L'app repère les colonnes par leur
en-tête, pas par leur position. Les valeurs sont écrites en mode `RAW` :
rien n'est interprété comme une formule ou une date.

### Index, onglet « Profils »

`id`, `Nom`, `createdAt`, `deleted`.

Un même compte Google peut contenir plusieurs profils, par exemple un par
membre de la famille sur une tablette partagée. Les profils ne sont jamais
modifiés : seulement créés, ou supprimés quand ils sont vides.

### Index, onglet « Univers »

`id`, `Nom`, `ownerId`, puis les colonnes de version communes :
`versionId`, `parentVersionId`, `parentVersionId2`, `updatedByDevice`,
`updatedAt`, `deleted`.

### Index, onglet « Collections »

`id`, `universeId`, `Nom`, `ownerId`, `schemaJson`, puis les colonnes de
version communes.

`schemaJson` est le schéma de la collection (voir
`lib/models/field_schema.dart`).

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

Chaque photo ou fichier joint devient un fichier dans le dossier `Photos/`
de son Univers, nommé par l'empreinte SHA-1 de son contenu.

- Une référence vaut `{"hash": "<sha1>", "fileId": "<id Drive>"}`. Dans un
  champ Fichier, le nom du fichier est gardé à côté de la référence.
- Un contenu identique n'est envoyé qu'une fois par Univers.
- Un fichier ne change jamais après envoi. Il ne peut donc pas créer de
  conflit.
- Au chargement, l'app télécharge les fichiers et les garde en base64 en
  mémoire.

Les fichiers que plus aucun objet ne référence ne sont pas supprimés pour
l'instant.

## Données locales

La base SQLite (drift) ne vit plus qu'**en mémoire**, sur le web comme sur
mobile. Elle sert de copie de travail : l'interface la lit et l'écrit sans
attendre le réseau. Elle est vide à chaque lancement et remplie depuis
Drive. Aucune migration de schéma n'est donc jamais nécessaire.

Colonnes ajoutées pour suivre ce qui est déjà sur Drive :

- `driveVersionId` sur `Universes`, `Collections` et `Items` : la dernière
  version de l'entité lue ou écrite sur Drive. C'est le point de référence
  commun pour comparer la copie locale et la copie Drive.
- `savedToDrive` et `deleted` sur `Profiles`.

## Fonctionnement (étape 1)

**Au lancement**, l'écran de connexion Google est le seul accessible. Une
fois connecté, l'app charge tout depuis Drive, puis :

- réactive le profil utilisé la dernière fois sur cet appareil, ou le
  premier profil trouvé ;
- sans aucun profil (Drive vide), propose d'en créer un.

**Enregistrement automatique** : chaque modification locale déclenche un
enregistrement 1,5 seconde plus tard. Une rafale de modifications donne un
seul enregistrement. S'il n'y a rien de nouveau, aucun appel à Drive n'est
fait. Une icône nuage dans la barre du haut montre l'état : enregistré, en
cours, échec, ou reconnexion requise.

Un enregistrement :

1. retrouve ou crée le dossier racine et le Sheet index ;
2. pour chaque Univers, retrouve ou crée son dossier (et son dossier
   `Photos/` si besoin), et le renomme si son nom a changé ;
3. pour chaque Collection modifiée ou contenant des objets modifiés,
   retrouve ou crée son Sheet, envoie les photos manquantes et réécrit
   l'onglet « Objets » ;
4. réécrit l'index s'il a changé ;
5. note `driveVersionId = versionId` sur ce qui a été envoyé.

**Règle de comparaison** (`lib/drive/drive_merge.dart`), pour chaque
entité :

- absente d'un côté : on prend celle qui existe ;
- même version des deux côtés : rien à faire ;
- version locale inchangée depuis le dernier passage par Drive
  (`versionId == driveVersionId`) : la version Drive est plus récente ;
- version Drive inchangée depuis le dernier passage : la version locale est
  plus récente ;
- sinon, si l'une descend directement de l'autre, c'est elle la plus
  récente ;
- sinon, les deux ont changé : **conflit**.

L'enregistrement n'écrase jamais une version plus récente sur Drive. S'il
en trouve une, ou un conflit, il enchaîne sur un chargement.

**Chargement** (au lancement et avec « Actualiser depuis Drive ») : applique
les versions Drive plus récentes et télécharge leurs photos. Les conflits
sont envoyés vers l'écran de résolution existant
(`ConflictResolutionScreen`). La version choisie a pour parents les deux
versions en conflit, et le prochain enregistrement l'envoie sur Drive.

**Écritures simultanées** : l'API Sheets n'a pas d'écriture conditionnelle.
Si deux appareils écrivent le même Sheet en même temps, le second écrase le
premier. Le premier garde sa version en mémoire : au chargement suivant, il
voit une version Drive inattendue, et le conflit apparaît normalement.

**Déconnexion** : vide la base en mémoire et revient à l'écran de
connexion. Si des modifications n'ont pas pu être enregistrées, l'app
prévient avant.

**Synchro entre appareils (Wi-Fi, QR code)** : désactivée
(`kLegacySyncEnabled` dans `lib/sync/sync_service.dart`) et ses boutons
grisés. Son code reste en place jusqu'à la validation de l'étape 2.

**Sauvegarde manuelle** : l'écran de sauvegarde et de restauration du
fichier SQLite a été supprimé. Drive joue ce rôle.

## Partage entre amis

Deux amis voient toutes les collections l'un de l'autre, en lecture seule
(`lib/drive/friends_service.dart`, `lib/drive/friends_store.dart`).

**Être amis, c'est le partage Drive lui-même.** Rien d'autre n'est
enregistré. L'app partage le dossier racine `CollectionSync` en lecture avec
l'adresse Google de l'ami, et Google lui envoie un e-mail :

| Je partage avec lui | Il partage avec moi | Affiché comme |
|---|---|---|
| oui | non | « En attente » |
| non | oui | « Partagent avec vous », avec un bouton « Accepter » |
| oui | oui | « Vos amis » |

Ses collections ne sont chargées que dans le dernier cas. Retirer un ami
supprime le partage de mon côté. Il ne voit plus mes collections, et je ne
vois plus les siennes. Son propre partage reste en place : il réapparaît
donc dans « Partagent avec vous », car seul lui peut le supprimer.

**Actualisation** : à la connexion, au retour sur l'app, et toutes les 2
minutes quand elle est à l'écran. Seuls l'index et les Sheets dont le
`modifiedTime` a changé sont relus.

**Photos** : téléchargées seulement à l'ouverture d'une collection.

**Séparation des données** : le contenu des amis est dans les mêmes tables
que le mien. Leurs profils sont dans `KnownUsers`, ce qui le distingue.
`DriveStore` ignore ce contenu et ne l'écrit donc jamais dans mon Drive. À
la lecture, l'app n'accepte d'un ami que ce qui appartient à ses propres
profils : son Drive ne peut pas écraser mes données.

**Pourquoi pas le sélecteur Google (Picker) ?** Il aurait évité
`drive.readonly`. Mais, d'après des retours de développeurs (la
documentation de Google ne le précise pas), choisir un dossier ne donne pas
accès aux fichiers qu'il contient.

## Étape 2 : à valider

- **Actualisation automatique de ses propres données** : relire Drive au retour sur l'app et à
  intervalles réguliers, en ne relisant que les Sheets dont le
  `modifiedTime` a changé.
- **Écriture par ligne plutôt que par onglet** : réécrire l'onglet entier
  est simple, mais élargit la fenêtre où deux appareils s'écrasent.
- **Supprimer la synchro entre appareils** : `lib/sync/lan/`,
  `socket_channel.dart`, `webrtc_pairing.dart`, `webrtc_signal.dart`,
  `sync_protocol.dart`, les écrans `peers_screen.dart`, `qr_sync_screen.dart`,
  `review_changes_screen.dart` et `sync_history_screen.dart`, et les
  dépendances `bonsoir`, `flutter_webrtc` et `qr_flutter`.

## Questions ouvertes

1. **Modifications perdues** : si l'enregistrement échoue (jeton expiré,
   réseau) et que l'onglet est fermé avant de se reconnecter, les
   modifications en attente sont perdues. Faut-il avertir à la fermeture de
   l'onglet ?
2. **Photos en mémoire** : tout est téléchargé au lancement. Pour de
   grosses collections avec beaucoup de photos, il faudra charger les photos
   à la demande.
3. **Nettoyage des photos orphelines** sur Drive.

## Configuration

Une seule fois, dans [Google Cloud Console](https://console.cloud.google.com/) :

1. Créer un projet et activer les API **Google Drive** et **Google Sheets**.
2. Configurer l'écran de consentement OAuth : type « Externe », scopes
   `.../auth/drive.file` et `.../auth/drive.readonly`. Tant que l'app est en mode « Test », seuls les
   comptes ajoutés comme testeurs peuvent se connecter, amis compris.
3. Créer un **ID client OAuth de type « Application Web »** avec les
   origines JavaScript autorisées :
   - `https://<compte>.github.io` pour la version hébergée ;
   - `http://localhost:7357` pour le développement local.
4. Pour iOS et Android, créer un ID client par plateforme (voir la
   documentation du package `google_sign_in`).

Le client ID web est passé au build :

```bash
flutter run -d chrome --web-port 7357 --dart-define=GOOGLE_CLIENT_ID=<id>.apps.googleusercontent.com
```

Pour GitHub Pages, ajouter un secret de dépôt `GOOGLE_CLIENT_ID`. Le
workflow `deploy-web.yml` le transmet à `flutter build web`.

Sans client ID, l'app affiche que la connexion Google n'est pas configurée
et ne va pas plus loin.
