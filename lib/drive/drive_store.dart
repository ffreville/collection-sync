import 'package:drift/drift.dart';

import '../db/database.dart';
import '../models/field_schema.dart';
import '../sync/collection_payload.dart';
import '../sync/entities.dart';
import '../sync/item_payload.dart';
import '../sync/universe_payload.dart';
import 'blobs.dart';
import 'drive_api.dart';
import 'drive_merge.dart';
import 'sheet_codec.dart';

const String kRootFolderName = 'CollectionSync';
const String kIndexName = 'CollectionSync (index)';
const String kPhotosFolderName = 'Photos';

// appProperties keys and roles — see docs/design-google-drive-storage.md.
const _role = 'csRole';
const _idKey = 'csId';
const _universeIdKey = 'csUniverseId';
const _hashKey = 'csHash';
const _ownerIdKey = 'csOwnerId';
const _ownerNameKey = 'csOwnerName';

/// The Drive belongs to another local profile than the one saving.
class DriveOwnerMismatch implements Exception {
  final String ownerName;
  DriveOwnerMismatch(this.ownerName);
  @override
  String toString() =>
      'Ce Drive contient les données du profil « $ownerName ». '
      'Activez ce profil pour enregistrer.';
}

/// What a save or load did, for the status line.
class DriveReport {
  /// Entities written to Drive (save) or applied locally (load).
  int changed = 0;

  /// Save: entities left as they are on Drive because Drive has a newer
  /// version — load first. Load: local entities newer than Drive's — save
  /// to send them.
  int newerOnOtherSide = 0;

  /// Changed on both sides since they last agreed. Left untouched on both
  /// sides for now (resolution comes with the Drive sync, phase 2).
  int conflicts = 0;

  int filesUploaded = 0;
  int filesDownloaded = 0;

  /// Load only: the Drive's owner wasn't a profile on this device yet.
  bool profileCreated = false;
}

/// Where everything the app created on Drive is, found by appProperties.
class _Inventory {
  DriveFile? root;
  DriveFile? index;
  final universeFolders = <String, DriveFile>{};
  final photoFolders = <String, DriveFile>{};
  final collectionSheets = <String, DriveFile>{};

  /// Photos folder id → content hash → file.
  final blobs = <String, Map<String, DriveFile>>{};

  _Inventory(List<DriveFile> files) {
    final blobFiles = <DriveFile>[];
    for (final file in files) {
      final props = file.appProperties;
      switch (props[_role]) {
        case 'root':
          root ??= file;
        case 'index':
          index ??= file;
        case 'universe':
          if (props[_idKey] case final id?) universeFolders[id] ??= file;
        case 'photos':
          if (props[_universeIdKey] case final id?) photoFolders[id] ??= file;
        case 'collection':
          if (props[_idKey] case final id?) collectionSheets[id] ??= file;
        case 'blob':
          blobFiles.add(file);
      }
    }
    for (final file in blobFiles) {
      final hash = file.appProperties[_hashKey];
      if (hash == null) continue;
      for (final parent in file.parents) {
        (blobs[parent] ??= {})[hash] ??= file;
      }
    }
  }
}

/// One entity's local copy (with its last-known Drive version) next to its
/// Drive copy, and how they compare.
class _Pair<T extends SyncEntity> {
  final T? local;
  final String? localDriveVersionId;
  final T? remote;
  _Pair(this.local, this.localDriveVersionId, this.remote);

  DriveMerge get merge => compareWithDrive(
        local: local,
        localDriveVersionId: localDriveVersionId,
        remote: remote,
      );

  String get id => (local ?? remote)!.id;
}

List<_Pair<T>> _pair<T extends SyncEntity>(
  Map<String, ({T payload, String? driveVersionId})> local,
  List<T> remote,
) {
  final remoteById = {for (final r in remote) r.id: r};
  final ids = {...local.keys, ...remoteById.keys};
  return [
    for (final id in ids)
      _Pair(local[id]?.payload, local[id]?.driveVersionId, remoteById[id]),
  ];
}

/// Saves a profile's content to Google Drive and loads it back — phase 1 of
/// docs/design-google-drive-storage.md. Neither operation ever overwrites a
/// newer version on the other side: entities changed on both sides are
/// counted as conflicts and left alone.
class DriveStore {
  final AppDatabase db;
  final DriveBackend drive;

  DriveStore({required this.db, required this.drive});

  // ------------------------------------------------------------------ Save

  Future<DriveReport> save({required String ownerId, required String ownerName}) async {
    final report = DriveReport();
    final inv = _Inventory(await drive.listFiles());

    final root = inv.root ??
        await drive.createFolder(
          name: kRootFolderName,
          appProperties: {
            _role: 'root',
            _ownerIdKey: ownerId,
            _ownerNameKey: ownerName,
          },
        );
    final rootOwner = root.appProperties[_ownerIdKey];
    if (rootOwner != null && rootOwner != ownerId) {
      throw DriveOwnerMismatch(root.appProperties[_ownerNameKey] ?? rootOwner);
    }

    final indexExisted = inv.index != null;
    final index = inv.index ??
        await drive.createSpreadsheet(
          name: kIndexName,
          parentId: root.id,
          tabs: const [kUniversesTab, kCollectionsTab],
          appProperties: const {_role: 'index'},
        );
    final remoteUniverses =
        indexExisted ? decodeUniverses(await drive.readTab(index.id, kUniversesTab)) : <UniversePayload>[];
    final remoteCollections = indexExisted
        ? decodeCollections(await drive.readTab(index.id, kCollectionsTab))
        : <CollectionPayload>[];

    final confirmedUniverses = <String, String>{};
    final confirmedCollections = <String, String>{};
    final confirmedItems = <String, String>{};

    // What goes to Drive for one entity: the local version when it's the
    // newer one, Drive's own version otherwise.
    T resolve<T extends SyncEntity>(_Pair<T> pair, Map<String, String> confirmed) {
      switch (pair.merge) {
        case DriveMerge.keepLocal:
          report.changed++;
          confirmed[pair.id] = pair.local!.versionId;
          return pair.local!;
        case DriveMerge.same:
          confirmed[pair.id] = pair.local!.versionId;
          return pair.local!;
        case DriveMerge.takeRemote:
          report.newerOnOtherSide++;
          return pair.remote!;
        case DriveMerge.conflict:
          report.conflicts++;
          return pair.remote!;
      }
    }

    // Universes.
    final localUniverses = {
      for (final row in await (db.select(db.universes)..where((t) => t.ownerId.equals(ownerId))).get())
        row.id: (payload: UniversePayload.fromRow(row), driveVersionId: row.driveVersionId),
    };
    final universePairs = _pair(localUniverses, remoteUniverses);
    final outUniverses = [for (final pair in universePairs) resolve(pair, confirmedUniverses)];
    final universeById = {for (final u in outUniverses) u.id: u};

    Future<DriveFile> universeFolder(String universeId) async {
      final name = universeById[universeId]?.name ?? 'Univers';
      final existing = inv.universeFolders[universeId];
      if (existing != null) {
        if (existing.name != name) await drive.rename(existing.id, name);
        return existing;
      }
      final created = await drive.createFolder(
        name: name,
        parentId: root.id,
        appProperties: {_role: 'universe', _idKey: universeId},
      );
      return inv.universeFolders[universeId] = created;
    }

    for (final universe in outUniverses) {
      if (!universe.deleted) await universeFolder(universe.id);
    }

    // Uploads a blob into its universe's Photos folder, once per content.
    Future<DriveFile> photosFolder(String universeId) async {
      final existing = inv.photoFolders[universeId];
      if (existing != null) return existing;
      final parent = await universeFolder(universeId);
      final created = await drive.createFolder(
        name: kPhotosFolderName,
        parentId: parent.id,
        appProperties: {_role: 'photos', _universeIdKey: universeId},
      );
      return inv.photoFolders[universeId] = created;
    }

    BlobUploader uploaderFor(String universeId) => (Uint8List bytes, String hash) async {
          final folder = await photosFolder(universeId);
          final known = inv.blobs[folder.id]?[hash];
          if (known != null) return known.id;
          final type = sniffType(bytes);
          final file = await drive.uploadFile(
            name: '$hash.${type.extension}',
            mimeType: type.mimeType,
            parentId: folder.id,
            bytes: bytes,
            appProperties: {_role: 'blob', _hashKey: hash},
          );
          (inv.blobs[folder.id] ??= {})[hash] = file;
          report.filesUploaded++;
          return file.id;
        };

    // Collections.
    final localCollections = {
      for (final row in await (db.select(db.collections)..where((t) => t.ownerId.equals(ownerId))).get())
        row.id: (payload: CollectionPayload.fromRow(row), driveVersionId: row.driveVersionId),
    };
    final collectionPairs = _pair(localCollections, remoteCollections);
    final outCollections = <CollectionPayload>[];
    final collectionChanged = <String>{};
    for (final pair in collectionPairs) {
      if (pair.merge == DriveMerge.keepLocal) collectionChanged.add(pair.id);
      outCollections.add(resolve(pair, confirmedCollections));
    }

    // Items, one Sheet per collection.
    for (final collection in outCollections) {
      var sheet = inv.collectionSheets[collection.id];
      final sheetExisted = sheet != null;
      if (sheet == null) {
        if (collection.deleted) continue;
        final folder = await universeFolder(collection.universeId);
        sheet = await drive.createSpreadsheet(
          name: collection.name,
          parentId: folder.id,
          tabs: const [kItemsTab],
          appProperties: {_role: 'collection', _idKey: collection.id},
        );
        inv.collectionSheets[collection.id] = sheet;
      } else if (sheet.name != collection.name && !collection.deleted) {
        await drive.rename(sheet.id, collection.name);
      }

      final remoteItems = sheetExisted
          ? decodeItems(await drive.readTab(sheet.id, kItemsTab), collectionId: collection.id)
          : <ItemPayload>[];
      final localItems = {
        for (final row in await (db.select(db.items)
                  ..where((t) => t.collectionId.equals(collection.id) & t.ownerId.equals(ownerId)))
                .get())
          row.id: (payload: ItemPayload.fromRow(row), driveVersionId: row.driveVersionId),
      };
      final itemPairs = _pair(localItems, remoteItems);
      final schema = _schemaOf(collection);
      final outItems = <ItemPayload>[];
      var anyItemChanged = false;
      for (final pair in itemPairs) {
        final merge = pair.merge;
        final chosen = resolve(pair, confirmedItems);
        if (merge == DriveMerge.keepLocal) {
          anyItemChanged = true;
          outItems.add(await toDriveForm(chosen, schema, uploaderFor(collection.universeId)));
        } else if (merge == DriveMerge.same) {
          // Already on Drive as is: reuse Drive's row and its blob refs.
          outItems.add(pair.remote!);
        } else {
          outItems.add(chosen);
        }
      }
      // Nothing new for this Sheet: spare a write.
      if (sheetExisted && !anyItemChanged && !collectionChanged.contains(collection.id)) {
        continue;
      }
      outItems.sort(_byName);
      await drive.writeTabs(sheet.id, {kItemsTab: encodeItems(outItems, schema)});
    }

    // The index last, once every Sheet it points to is written.
    outUniverses.sort(_byName);
    outCollections.sort(_byName);
    await drive.writeTabs(index.id, {
      kUniversesTab: encodeUniverses(outUniverses),
      kCollectionsTab: encodeCollections(outCollections),
    });

    await _confirm(confirmedUniverses, confirmedCollections, confirmedItems);
    return report;
  }

  // ------------------------------------------------------------------ Load

  /// Returns the Drive owner's profile id along with the report, so the UI
  /// can offer to switch to it when it was just created.
  Future<({DriveReport report, String ownerId, String ownerName})> load() async {
    final report = DriveReport();
    final inv = _Inventory(await drive.listFiles());
    final root = inv.root;
    final ownerId = root?.appProperties[_ownerIdKey];
    if (root == null || ownerId == null) {
      throw DriveException('Aucune donnée CollectionSync sur ce Drive pour le moment.');
    }
    final ownerName = root.appProperties[_ownerNameKey] ?? 'Profil Drive';

    if (await db.profileById(ownerId) == null) {
      await db.into(db.profiles).insert(ProfilesCompanion.insert(
            id: ownerId,
            name: ownerName,
            createdAt: DateTime.now().toUtc(),
          ));
      report.profileCreated = true;
    }

    final index = inv.index;
    if (index == null) return (report: report, ownerId: ownerId, ownerName: ownerName);

    final remoteUniverses = decodeUniverses(await drive.readTab(index.id, kUniversesTab));
    final remoteCollections = decodeCollections(await drive.readTab(index.id, kCollectionsTab));

    final confirmedUniverses = <String, String>{};
    final confirmedCollections = <String, String>{};
    final confirmedItems = <String, String>{};

    /// Whether [pair]'s Drive version should be written locally.
    bool shouldApply<T extends SyncEntity>(_Pair<T> pair, Map<String, String> confirmed) {
      switch (pair.merge) {
        case DriveMerge.takeRemote:
          // A deletion of something this device never had: nothing to show.
          if (pair.local == null && _isDeleted(pair.remote!)) return false;
          report.changed++;
          return true;
        case DriveMerge.same:
          confirmed[pair.id] = pair.local!.versionId;
          return false;
        case DriveMerge.keepLocal:
          // Content of another profile isn't involved here (only the Drive
          // owner's rows are paired), so this is always ours to save.
          if (pair.remote != null) report.newerOnOtherSide++;
          return false;
        case DriveMerge.conflict:
          report.conflicts++;
          return false;
      }
    }

    final localUniverses = {
      for (final row in await (db.select(db.universes)..where((t) => t.ownerId.equals(ownerId))).get())
        row.id: (payload: UniversePayload.fromRow(row), driveVersionId: row.driveVersionId),
    };
    for (final pair in _pair(localUniverses, remoteUniverses)) {
      if (pair.remote == null) continue; // local-only: nothing to load
      if (!shouldApply(pair, confirmedUniverses)) continue;
      final remote = pair.remote!;
      await db.into(db.universes).insertOnConflictUpdate(
            remote.toCompanion().copyWith(driveVersionId: Value(remote.versionId)),
          );
    }

    final localCollections = {
      for (final row in await (db.select(db.collections)..where((t) => t.ownerId.equals(ownerId))).get())
        row.id: (payload: CollectionPayload.fromRow(row), driveVersionId: row.driveVersionId),
    };
    for (final pair in _pair(localCollections, remoteCollections)) {
      if (pair.remote == null) continue;
      if (!shouldApply(pair, confirmedCollections)) continue;
      final remote = pair.remote!;
      await db.into(db.collections).insertOnConflictUpdate(
            remote.toCompanion().copyWith(driveVersionId: Value(remote.versionId)),
          );
    }

    final downloaded = <String, Uint8List>{};
    Future<Uint8List> download(BlobRef ref) async {
      final cached = downloaded[ref.fileId];
      if (cached != null) return cached;
      final bytes = await drive.download(ref.fileId);
      report.filesDownloaded++;
      return downloaded[ref.fileId] = bytes;
    }

    for (final collection in remoteCollections) {
      final sheet = inv.collectionSheets[collection.id];
      if (sheet == null) continue;
      final remoteItems =
          decodeItems(await drive.readTab(sheet.id, kItemsTab), collectionId: collection.id)
              .where((item) => item.ownerId == ownerId)
              .toList();
      final localItems = {
        for (final row in await (db.select(db.items)
                  ..where((t) => t.collectionId.equals(collection.id) & t.ownerId.equals(ownerId)))
                .get())
          row.id: (payload: ItemPayload.fromRow(row), driveVersionId: row.driveVersionId),
      };
      for (final pair in _pair(localItems, remoteItems)) {
        if (pair.remote == null) continue;
        if (!shouldApply(pair, confirmedItems)) continue;
        final remote = pair.remote!;
        // A tombstone doesn't need its photos back.
        final local = remote.deleted
            ? await toLocalForm(_withoutMedia(remote), download)
            : await toLocalForm(remote, download);
        await db.into(db.items).insertOnConflictUpdate(
              local.toCompanion().copyWith(driveVersionId: Value(remote.versionId)),
            );
      }
    }

    await _confirm(confirmedUniverses, confirmedCollections, confirmedItems);
    return (report: report, ownerId: ownerId, ownerName: ownerName);
  }

  // --------------------------------------------------------------- Helpers

  /// Records that these versions are now known to Drive — only where the
  /// local version hasn't moved on in the meantime.
  Future<void> _confirm(
    Map<String, String> universes,
    Map<String, String> collections,
    Map<String, String> items,
  ) {
    return db.transaction(() async {
      for (final MapEntry(key: id, value: version) in universes.entries) {
        await (db.update(db.universes)
              ..where((t) => t.id.equals(id) & t.versionId.equals(version)))
            .write(UniversesCompanion(driveVersionId: Value(version)));
      }
      for (final MapEntry(key: id, value: version) in collections.entries) {
        await (db.update(db.collections)
              ..where((t) => t.id.equals(id) & t.versionId.equals(version)))
            .write(CollectionsCompanion(driveVersionId: Value(version)));
      }
      for (final MapEntry(key: id, value: version) in items.entries) {
        await (db.update(db.items)..where((t) => t.id.equals(id) & t.versionId.equals(version)))
            .write(ItemsCompanion(driveVersionId: Value(version)));
      }
    });
  }

  static CollectionSchema _schemaOf(CollectionPayload collection) {
    try {
      return CollectionSchema.decode(collection.schemaJson);
    } catch (_) {
      return const CollectionSchema();
    }
  }

  static bool _isDeleted(SyncEntity entity) => switch (entity) {
        UniversePayload(:final deleted) => deleted,
        CollectionPayload(:final deleted) => deleted,
        ItemPayload(:final deleted) => deleted,
        _ => false,
      };

  static ItemPayload _withoutMedia(ItemPayload item) => ItemPayload(
        id: item.id,
        collectionId: item.collectionId,
        ownerId: item.ownerId,
        name: item.name,
        category: item.category,
        quantity: item.quantity,
        estimatedValue: item.estimatedValue,
        state: item.state,
        notes: item.notes,
        owned: item.owned,
        photosJson: '[]',
        customValuesJson: '{}',
        versionId: item.versionId,
        parentVersionId: item.parentVersionId,
        parentVersionId2: item.parentVersionId2,
        updatedByDevice: item.updatedByDevice,
        updatedAt: item.updatedAt,
        deleted: item.deleted,
      );

  static int _byName(SyncEntity a, SyncEntity b) {
    String name(SyncEntity e) => switch (e) {
          UniversePayload(:final name) => name,
          CollectionPayload(:final name) => name,
          ItemPayload(:final name) => name,
          _ => '',
        };
    final byName = name(a).toLowerCase().compareTo(name(b).toLowerCase());
    return byName != 0 ? byName : a.id.compareTo(b.id);
  }
}
