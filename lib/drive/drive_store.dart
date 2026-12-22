import 'package:drift/drift.dart';

import '../db/database.dart';
import '../models/field_schema.dart';
import '../sync/collection_payload.dart';
import '../sync/conflicts.dart';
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

/// What a save or load did.
class DriveReport {
  /// Entities written to Drive (save) or applied locally (load).
  int changed = 0;

  /// Save only: entities Drive has a newer version of. Their Drive version
  /// is kept; a load brings it here.
  int newerOnDrive = 0;

  /// Changed on both sides since they last agreed. A save leaves Drive's
  /// version alone; a load returns them in [conflicts] for the user to pick.
  int conflictCount = 0;

  int filesUploaded = 0;
  int filesDownloaded = 0;

  final universeConflicts = <UniverseConflict>[];
  final collectionConflicts = <CollectionConflict>[];
  final itemConflicts = <ItemConflict>[];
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

typedef _Local<T> = Map<String, ({T payload, String? driveVersionId})>;

List<_Pair<T>> _pair<T extends SyncEntity>(_Local<T> local, List<T> remote) {
  final remoteById = {for (final r in remote) r.id: r};
  final ids = {...local.keys, ...remoteById.keys};
  return [
    for (final id in ids)
      _Pair(local[id]?.payload, local[id]?.driveVersionId, remoteById[id]),
  ];
}

/// Google Drive is where the data lives; the local database is an in-memory
/// copy, filled by [load] at launch and written back by [save] after each
/// change — see docs/design-google-drive-storage.md. Neither operation
/// overwrites a newer version on the other side.
class DriveStore {
  final AppDatabase db;
  final DriveBackend drive;

  DriveStore({required this.db, required this.drive});

  /// Whether anything local isn't on Drive yet — checked before each
  /// automatic save, so an idle app makes no Drive call.
  Future<bool> hasLocalChanges() async {
    final profile = await (db.select(db.profiles)
          ..where((t) => t.savedToDrive.equals(false))
          ..limit(1))
        .getSingleOrNull();
    if (profile != null) return true;
    final universe = await (db.select(db.universes)
          ..where((t) =>
              _mine(t.ownerId) &
              (t.driveVersionId.isNull() | t.driveVersionId.equalsExp(t.versionId).not()))
          ..limit(1))
        .getSingleOrNull();
    if (universe != null) return true;
    final collection = await (db.select(db.collections)
          ..where((t) =>
              _mine(t.ownerId) &
              (t.driveVersionId.isNull() | t.driveVersionId.equalsExp(t.versionId).not()))
          ..limit(1))
        .getSingleOrNull();
    if (collection != null) return true;
    final item = await (db.select(db.items)
          ..where((t) =>
              _mine(t.ownerId) &
              (t.driveVersionId.isNull() | t.driveVersionId.equalsExp(t.versionId).not()))
          ..limit(1))
        .getSingleOrNull();
    return item != null;
  }

  /// Friends' content sits in the same tables, read-only (see
  /// friends_store.dart). It must never be written to the user's own Drive.
  Expression<bool> _mine(GeneratedColumn<String> ownerId) =>
      ownerId.isNotInQuery(db.selectOnly(db.knownUsers)..addColumns([db.knownUsers.id]));

  Future<_Local<UniversePayload>> _localUniverses() async => {
        for (final row in await (db.select(db.universes)..where((t) => _mine(t.ownerId))).get())
          row.id: (payload: UniversePayload.fromRow(row), driveVersionId: row.driveVersionId),
      };

  Future<_Local<CollectionPayload>> _localCollections() async => {
        for (final row in await (db.select(db.collections)..where((t) => _mine(t.ownerId))).get())
          row.id: (payload: CollectionPayload.fromRow(row), driveVersionId: row.driveVersionId),
      };

  Future<_Local<ItemPayload>> _localItems(String collectionId) async => {
        for (final row
            in await (db.select(db.items)
                  ..where((t) => t.collectionId.equals(collectionId) & _mine(t.ownerId)))
                .get())
          row.id: (payload: ItemPayload.fromRow(row), driveVersionId: row.driveVersionId),
      };

  // ------------------------------------------------------------------ Save

  Future<DriveReport> save() async {
    final report = DriveReport();
    final inv = _Inventory(await drive.listFiles());

    final root = inv.root ??
        await drive.createFolder(name: kRootFolderName, appProperties: const {_role: 'root'});

    final indexExisted = inv.index != null;
    final index = inv.index ??
        await drive.createSpreadsheet(
          name: kIndexName,
          parentId: root.id,
          tabs: const [kProfilesTab, kUniversesTab, kCollectionsTab],
          appProperties: const {_role: 'index'},
        );
    Future<List<List<Object?>>> readIndex(String tab) async =>
        indexExisted ? drive.readTab(index.id, tab) : const [];
    final remoteProfiles = decodeProfiles(await readIndex(kProfilesTab));
    final remoteUniverses = decodeUniverses(await readIndex(kUniversesTab));
    final remoteCollections = decodeCollections(await readIndex(kCollectionsTab));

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
          // A deletion of something never seen here isn't worth a load.
          if (pair.local != null || !_isDeleted(pair.remote!)) report.newerOnDrive++;
          return pair.remote!;
        case DriveMerge.conflict:
          report.conflictCount++;
          return pair.remote!;
      }
    }

    // Profiles: only ever created or deleted, so the union, deletion winning.
    final localProfiles = await db.select(db.profiles).get();
    final profilesChanged = localProfiles.any((p) => !p.savedToDrive);
    final outProfiles = {for (final p in remoteProfiles) p.id: p};
    for (final local in localProfiles) {
      final remote = outProfiles[local.id];
      outProfiles[local.id] =
          local.copyWith(deleted: local.deleted || (remote?.deleted ?? false));
    }

    // Universes.
    final universePairs = _pair(await _localUniverses(), remoteUniverses);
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

    // Uploads a blob into its universe's Photos folder, once per content.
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
    final collectionPairs = _pair(await _localCollections(), remoteCollections);
    final outCollections = <CollectionPayload>[];
    final collectionChanged = <String>{};
    for (final pair in collectionPairs) {
      if (pair.merge == DriveMerge.keepLocal) collectionChanged.add(pair.id);
      outCollections.add(resolve(pair, confirmedCollections));
    }

    // Items, one Sheet per collection.
    var anySheetWritten = false;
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
      final itemPairs = _pair(await _localItems(collection.id), remoteItems);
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
      anySheetWritten = true;
    }

    // The index last, once every Sheet it points to is written.
    final indexChanged = !indexExisted ||
        profilesChanged ||
        universePairs.any((p) => p.merge == DriveMerge.keepLocal) ||
        collectionChanged.isNotEmpty ||
        anySheetWritten;
    if (indexChanged) {
      outUniverses.sort(_byName);
      outCollections.sort(_byName);
      final profiles = outProfiles.values.toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      await drive.writeTabs(index.id, {
        kProfilesTab: encodeProfiles(profiles),
        kUniversesTab: encodeUniverses(outUniverses),
        kCollectionsTab: encodeCollections(outCollections),
      });
    }

    await db.transaction(() async {
      for (final p in localProfiles.where((p) => !p.savedToDrive)) {
        await (db.update(db.profiles)
              ..where((t) => t.id.equals(p.id) & t.deleted.equals(p.deleted)))
            .write(const ProfilesCompanion(savedToDrive: Value(true)));
      }
      await _confirm(confirmedUniverses, confirmedCollections, confirmedItems);
    });
    return report;
  }

  // ------------------------------------------------------------------ Load

  /// Brings Drive's newer versions into the local database. Entities changed
  /// on both sides come back in the report's conflict lists, with the Drive
  /// version in local form, ready for ConflictResolutionScreen.
  Future<DriveReport> load() async {
    final report = DriveReport();
    final inv = _Inventory(await drive.listFiles());
    final index = inv.index;
    if (index == null) return report; // a brand new Drive

    final remoteProfiles = decodeProfiles(await drive.readTab(index.id, kProfilesTab));
    final remoteUniverses = decodeUniverses(await drive.readTab(index.id, kUniversesTab));
    final remoteCollections = decodeCollections(await drive.readTab(index.id, kCollectionsTab));

    final confirmedUniverses = <String, String>{};
    final confirmedCollections = <String, String>{};
    final confirmedItems = <String, String>{};

    for (final remote in remoteProfiles) {
      final local = await (db.select(db.profiles)..where((t) => t.id.equals(remote.id)))
          .getSingleOrNull();
      if (local == null) {
        if (remote.deleted) continue;
        await db.into(db.profiles).insert(remote);
        report.changed++;
      } else if (remote.deleted && !local.deleted) {
        await db.update(db.profiles).replace(local.copyWith(deleted: true, savedToDrive: true));
        report.changed++;
      }
    }

    /// Whether [pair]'s Drive version should be written locally. Records
    /// what's already in agreement in [confirmed].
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
          return false; // the next save sends it
        case DriveMerge.conflict:
          report.conflictCount++;
          return false;
      }
    }

    for (final pair in _pair(await _localUniverses(), remoteUniverses)) {
      if (pair.remote == null) continue;
      if (pair.merge == DriveMerge.conflict) {
        report.universeConflicts.add(UniverseConflict(local: pair.local!, remote: pair.remote!));
      }
      if (!shouldApply(pair, confirmedUniverses)) continue;
      final remote = pair.remote!;
      await db.into(db.universes).insertOnConflictUpdate(
            remote.toCompanion().copyWith(driveVersionId: Value(remote.versionId)),
          );
    }

    for (final pair in _pair(await _localCollections(), remoteCollections)) {
      if (pair.remote == null) continue;
      if (pair.merge == DriveMerge.conflict) {
        report.collectionConflicts
            .add(CollectionConflict(local: pair.local!, remote: pair.remote!));
      }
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

    // A tombstone doesn't need its photos back.
    Future<ItemPayload> localForm(ItemPayload remote) =>
        toLocalForm(remote.deleted ? _withoutMedia(remote) : remote, download);

    for (final collection in remoteCollections) {
      final sheet = inv.collectionSheets[collection.id];
      if (sheet == null) continue;
      final remoteItems =
          decodeItems(await drive.readTab(sheet.id, kItemsTab), collectionId: collection.id);
      for (final pair in _pair(await _localItems(collection.id), remoteItems)) {
        if (pair.remote == null) continue;
        if (pair.merge == DriveMerge.conflict) {
          report.itemConflicts
              .add(ItemConflict(local: pair.local!, remote: await localForm(pair.remote!)));
        }
        if (!shouldApply(pair, confirmedItems)) continue;
        final remote = pair.remote!;
        await db.into(db.items).insertOnConflictUpdate(
              (await localForm(remote))
                  .toCompanion()
                  .copyWith(driveVersionId: Value(remote.versionId)),
            );
      }
    }

    await db.transaction(
      () => _confirm(confirmedUniverses, confirmedCollections, confirmedItems),
    );
    return report;
  }

  // --------------------------------------------------------------- Helpers

  /// Records that these versions are now known to Drive — only where the
  /// local version hasn't moved on in the meantime, and only rows that
  /// actually change: an update touching rows wakes up the automatic save
  /// (see DriveService), which must stay quiet once everything is saved.
  Future<void> _confirm(
    Map<String, String> universes,
    Map<String, String> collections,
    Map<String, String> items,
  ) async {
    for (final MapEntry(key: id, value: version) in universes.entries) {
      await (db.update(db.universes)..where((t) => _unconfirmed(t.id, t.versionId, t.driveVersionId, id, version)))
          .write(UniversesCompanion(driveVersionId: Value(version)));
    }
    for (final MapEntry(key: id, value: version) in collections.entries) {
      await (db.update(db.collections)..where((t) => _unconfirmed(t.id, t.versionId, t.driveVersionId, id, version)))
          .write(CollectionsCompanion(driveVersionId: Value(version)));
    }
    for (final MapEntry(key: id, value: version) in items.entries) {
      await (db.update(db.items)..where((t) => _unconfirmed(t.id, t.versionId, t.driveVersionId, id, version)))
          .write(ItemsCompanion(driveVersionId: Value(version)));
    }
  }

  static Expression<bool> _unconfirmed(
    GeneratedColumn<String> idColumn,
    GeneratedColumn<String> versionColumn,
    GeneratedColumn<String> driveVersionColumn,
    String id,
    String version,
  ) =>
      idColumn.equals(id) &
      versionColumn.equals(version) &
      (driveVersionColumn.isNull() | driveVersionColumn.equals(version).not());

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
