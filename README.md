# CollectionSync

Application Flutter (version web, et iOS/Android) pour gérer des
collections d'objets. Les données sont enregistrées dans le **Google Drive**
de l'utilisateur : un Google Sheet par collection, les photos en fichiers à
côté. Il faut se connecter avec un compte Google pour utiliser l'app.

Le concept complet (Utilisateurs → Univers → Collections à schéma libre →
Objets) est détaillé dans [docs/spec-universes-collections.md](docs/spec-universes-collections.md).
Des maquettes visuelles existent aussi dans [design/collectionsync/](design/collectionsync/), et
l'icône/écran de lancement dans [design/collectionsync-icon/](design/collectionsync-icon/).

## Stockage Google Drive

- **Connexion obligatoire** : l'app ne s'ouvre qu'une fois connectée à
  Google. Elle demande le droit de gérer ses propres fichiers (`drive.file`)
  et de lire le Drive (`drive.readonly`, pour les collections des amis).
- **Drive est la source** : la base SQLite (drift) ne vit qu'en mémoire.
  Elle est remplie depuis Drive à chaque lancement, et chaque modification
  est enregistrée sur Drive 1,5 seconde après (`lib/drive/`). Pas d'usage
  hors ligne, et pas de migration de schéma.
- **Plusieurs appareils** : « Actualiser depuis Drive » récupère ce qui a
  été modifié ailleurs. Un élément modifié des deux côtés passe par l'écran
  de résolution des conflits.
- **Amis** : deux amis voient toutes les collections l'un de l'autre, en
  lecture seule. On partage avec l'adresse Google de l'ami, qui accepte en
  partageant en retour. Ses modifications apparaissent en 2 minutes environ.

Conception, format des Sheets et configuration du client OAuth Google :
[docs/design-google-drive-storage.md](docs/design-google-drive-storage.md).

La synchro directe entre appareils décrite ci-dessous (Wi-Fi, QR code) est
**désactivée** pendant sa refonte (`kLegacySyncEnabled` dans
`lib/sync/sync_service.dart`). Son code est encore là.

## Synchro entre appareils (désactivée)

- **Base locale** : `lib/db/database.dart`, via [drift](https://drift.simonbinder.eu/) :
  `Universes`, `Collections` (avec un schéma de champs en JSON) et `Items`.
- **Découverte** : les appareils s'annoncent et se trouvent sur le réseau
  local via mDNS/Bonjour (`lib/sync/sync_service.dart`, via le package
  [`bonsoir`](https://pub.dev/packages/bonsoir)).
- **Transfert** : une fois deux appareils découverts, la synchro se fait par
  simple socket TCP direct entre les deux téléphones
  (`lib/sync/socket_channel.dart`). Une session synchronise
  dans l'ordre les Univers, puis les Collections, puis les Objets (voir le
  protocole documenté dans `SyncService._runSyncSession` /
  `SyncService._syncKind`).
- **Appairage par QR code (WebRTC)** : un navigateur ne peut faire ni mDNS
  ni socket TCP. La version web (et l'app, en secours) se connecte donc par un
  canal de données WebRTC direct (`lib/sync/webrtc_pairing.dart`). Sans
  serveur de signalisation, les deux appareils échangent leur description de
  connexion par QR code : l'un « démarre » et affiche un code, l'autre le
  scanne et affiche sa réponse, que le premier scanne à son tour. Aucun
  serveur STUN/TURN n'est configuré, donc même Wi-Fi obligatoire. Le
  protocole de synchro qui passe ensuite dans ce canal est exactement le même
  qu'en TCP (`MessageChannel`, `lib/sync/sync_protocol.dart`).
- **Conflits** : pas de fusion automatique (CRDT). Chaque entité synchronisée
  porte un `versionId` et un (ou deux, en cas de résolution de conflit)
  pointeur de version parente (`lib/sync/entities.dart`). Si deux appareils
  ont modifié la même entité indépendamment depuis leur dernier point commun,
  l'appli la considère "divergente" et demande à l'utilisateur de choisir
  quelle version garder (`lib/ui/conflict_resolution_screen.dart`).
- **Qui reçoit quoi automatiquement** : l'appareil qui *accepte* une connexion
  entrante applique tout ce que l'autre envoie, comme avant. L'appareil qui
  *lance* la synchro, lui, ne récupère pas automatiquement le contenu de
  l'autre (qu'il ne possède pas) : ces changements atterrissent dans
  `SyncService.pendingChanges`, groupés par Univers/Collection, et l'utilisateur
  choisit lesquels accepter sur `lib/ui/review_changes_screen.dart`. Son propre
  contenu (celui qu'il possède) continue de partir automatiquement vers l'autre
  appareil — voir `SyncService._runSyncSession`.
- **Droits** : chaque Univers (et par héritage ses Collections/Objets)
  appartient à un `ownerId`. On édite librement ce qu'on possède ; le contenu
  reçu d'un autre utilisateur via la synchro s'affiche en lecture seule, et
  les dépôts (`lib/sync/repositories.dart`) refusent l'écriture dessus même
  en cas de bug d'UI.

## Structure

```
lib/
  db/database.dart              Schéma SQLite : KnownUsers, Universes, Collections, Items
  models/field_schema.dart      Types de champs personnalisés + CollectionSchema
  sync/
    device_identity.dart        Identité (nom choisi à l'onboarding) de cet appareil
    entities.dart                Interface commune + logique de fusion (decideMerge)
    universe_payload.dart       Format d'échange réseau d'un Univers
    collection_payload.dart     Format d'échange réseau d'une Collection
    item_payload.dart           Format d'échange réseau d'un Objet
    conflicts.dart              Types de conflit (Univers/Collection/Objet)
    repositories.dart           Création/édition/suppression (gère versionnage + droits RW)
    sync_protocol.dart          Messages + interface de transport (MessageChannel)
    socket_channel.dart         Transport TCP (natif)
    lan/                        Découverte mDNS + connexion TCP (natif ; absent sur le web)
    webrtc_pairing.dart         Appairage par QR code + transport WebRTC
    webrtc_signal.dart          Encodage des QR codes, découpage des messages en trames
    sync_service.dart           Sessions de synchro + fusion
  drive/
    google_auth.dart            Connexion Google, jeton d'accès (scopes Drive)
    drive_api.dart              Appels REST Drive v3 / Sheets v4 (DriveBackend)
    sheet_codec.dart            Entités ↔ lignes de Google Sheets
    blobs.dart                  Photos et fichiers joints ↔ fichiers Drive
    drive_merge.dart            Comparaison version locale / version Drive
    drive_store.dart            Enregistrer sur Drive, charger depuis Drive
    drive_service.dart          Connexion, chargement, enregistrement automatique
    friends_service.dart        Amis : partage, invitations, actualisation
    friends_store.dart          Copie locale, en lecture seule, des collections des amis
  ui/
    drive_screen.dart           Connexion Google, enregistrer, charger
    friends_screen.dart         Inviter, accepter, retirer un ami
    read_only_item_screen.dart  Fiche d'un objet qu'on ne possède pas
    onboarding_screen.dart      Choix du nom au premier lancement
    users_screen.dart           Vos profils + ceux de vos amis
    universes_screen.dart       Univers d'un utilisateur
    collections_screen.dart     Collections d'un Univers
    collection_editor_screen.dart  Constructeur de schéma (champs, catégories, états)
    items_screen.dart           Liste/grille d'objets + recherche/filtres
    item_edit_screen.dart       Fiche objet, formulaire généré depuis le schéma
    peers_screen.dart           Appareils détectés sur le réseau + bouton "Synchroniser"
    qr_sync_screen.dart         Synchro par QR code (démarrer / rejoindre)
    conflict_resolution_screen.dart  Résolution manuelle des conflits (3 types)
```

## Lancer le projet

Pré-requis :

- Flutter (`brew install --cask flutter`)
- Pour iOS : Xcode complet installé depuis l'App Store (pas seulement les
  Command Line Tools), + CocoaPods (`brew install cocoapods` ou `sudo gem
  install cocoapods`)
- Pour Android : Android Studio ou le SDK en ligne de commande
  (`brew install --cask android-commandlinetools`), puis accepter les
  licences (`flutter doctor --android-licenses`) ; un JDK 21 est recommandé
  (`brew install openjdk@21` + `flutter config --jdk-dir=...`), les JDK trop
  récents cassent le build Gradle actuel.

Vérifier l'état de l'installation :

```bash
flutter doctor
```

Lancer sur un appareil/simulateur connecté :

```bash
flutter run
```

Régénérer le code de la base de données après une modification du schéma
(`lib/db/database.dart`) :

```bash
dart run build_runner build
```

Régénérer l'icône d'app / l'écran de lancement après une modification des
images source (`assets/icon/*.png`, régénérées elles-mêmes par
`design/collectionsync-icon/generate_assets.py` à partir du design) :

```bash
dart run flutter_launcher_icons
dart run flutter_native_splash:create
```

## Version web (pour les iPhone sans compte développeur)

La même application tourne dans un navigateur : `flutter build web`. La base
SQLite y est compilée en WebAssembly et gardée en mémoire
(`lib/db/connection/web.dart`). Elle a besoin de `web/sqlite3.wasm`, récupéré
depuis la [release GitHub de sqlite3.dart](https://github.com/simolus3/sqlite3.dart/releases)
correspondant à la version du package `sqlite3` dans `pubspec.lock`. À mettre
à jour en même temps que ce package.

**Hébergement** : le workflow `.github/workflows/deploy-web.yml` publie le
site sur GitHub Pages à chaque push sur `main`. Pour l'activer, aller dans
Settings → Pages → Source : « GitHub Actions ». Pages sur un dépôt privé
demande un compte GitHub payant. Le HTTPS de Pages est indispensable : la
caméra et la connexion Google ne marchent pas en HTTP. Le secret de dépôt
`GOOGLE_CLIENT_ID` doit contenir le client OAuth Google.

**Sur iPhone** : ouvrir le site dans Safari, puis Partager → « Sur l'écran
d'accueil ».

Limites de la version web :

- il faut cliquer sur « Se connecter avec Google » à chaque ouverture, et
  se reconnecter au bout d'une heure environ (le jeton Google expire) ;
- la recherche de code-barres peut échouer si l'API interrogée refuse les
  requêtes venant d'un navigateur (CORS).

## Limites connues (MVP)

- Pas d'usage hors ligne : sans connexion à Google, l'app ne s'ouvre pas.
- Toutes vos données, photos comprises, sont chargées en mémoire au
  lancement. Les photos des amis le sont à l'ouverture d'une collection.
- Pas de suppression physique des tombstones (entités supprimées) : elles
  restent sur Drive, marquées `deleted`, pour que la suppression atteigne
  les autres appareils.
- Si l'enregistrement échoue et que l'app est fermée avant de se
  reconnecter, les modifications en attente sont perdues.
