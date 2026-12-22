import 'package:drift/drift.dart';

import '../db/database.dart';
import '../sync/collection_payload.dart';
import '../sync/item_payload.dart';
import '../sync/universe_payload.dart';
import 'blobs.dart';
import 'drive_api.dart';
import 'sheet_codec.dart';

/// What was last read from one friend's Drive, to only re-read what changed.
class _FriendCache {
  String? indexModified;
  List<Profile> profiles = const [];
  List<UniversePayload> universes = const [];
  List<CollectionPayload> collections = const [];
  final sheetModified = <String, String?>{}; // collection id → modifiedTime
  Set<String> profileIds = {};
}

/// Mirrors friends' collections into the local database, read-only. Their
/// profiles go to `KnownUsers`, which is what marks their content as not
/// ours: [DriveStore] never saves it, and the UI never lets it be edited.
class FriendsStore {
  final AppDatabase db;
  final FriendsBackend drive;
  FriendsStore({required this.db, required this.drive});

  final _friends = <String, _FriendCache>{}; // by root folder id

  /// Friends' items in Drive form, for those with photos or files.
  final _media = <String, Map<String, ItemPayload>>{}; // collection → item
  final _mediaVersion = <String, String>{}; // item → version downloaded
  final _opened = <String>{}; // collections whose photos are wanted
  final _downloads = <String, Future<void>>{};

  void clear() {
    _friends.clear();
    _media.clear();
    _mediaVersion.clear();
    _opened.clear();
  }

  /// Brings one friend's collections up to date from their [root] folder.
  /// [stillWanted] is checked right before writing, as the user may have
  /// signed out or removed the friend while Drive was answering.
  Future<void> refresh(DriveFile root, {required bool Function() stillWanted}) async {
    final cache = _friends[root.id] ?? _FriendCache();
    final top = await drive.childrenOf([root.id]);
    final index = _withRole(top, 'index').firstOrNull;
    if (index == null) return;

    var profiles = cache.profiles;
    var universes = cache.universes;
    var collections = cache.collections;
    final indexChanged =
        index.modifiedTime == null || index.modifiedTime != cache.indexModified;
    if (indexChanged) {
      final profileRows = await drive.readTab(index.id, kProfilesTab);
      final universeRows = await drive.readTab(index.id, kUniversesTab);
      final collectionRows = await drive.readTab(index.id, kCollectionsTab);
      // A tab without even its header is being rewritten right now: keep
      // what we have, the next refresh will see the result.
      if (profileRows.isEmpty || universeRows.isEmpty || collectionRows.isEmpty) return;
      profiles = decodeProfiles(profileRows).where((p) => !p.deleted).toList();
      universes = decodeUniverses(universeRows).where((u) => !u.deleted).toList();
      final live = {for (final u in universes) u.id};
      collections = decodeCollections(collectionRows)
          .where((c) => !c.deleted && live.contains(c.universeId))
          .toList();
    }

    final folders = [for (final f in _withRole(top, 'universe')) f.id];
    final sheets = {
      for (final f in _withRole(await drive.childrenOf(folders), 'collection'))
        f.appProperties['csId']: f,
    };
    final changed = <String, List<ItemPayload>>{};
    final modified = <String, String?>{};
    for (final collection in collections) {
      final sheet = sheets[collection.id];
      if (sheet == null) continue;
      if (sheet.modifiedTime != null &&
          sheet.modifiedTime == cache.sheetModified[collection.id]) {
        continue;
      }
      final rows = await drive.readTab(sheet.id, kItemsTab);
      if (rows.isEmpty) continue; // being rewritten, see above
      changed[collection.id] = decodeItems(rows, collectionId: collection.id)
          .where((i) => !i.deleted)
          .toList();
      modified[collection.id] = sheet.modifiedTime;
    }
    if (!indexChanged && changed.isEmpty) return;

    final applied = await db.transaction(() async {
      if (!stillWanted()) return false;
      await _apply(root.id, cache, profiles, universes, collections, changed);
      return true;
    });
    if (!applied) return;

    cache
      ..indexModified = index.modifiedTime
      ..profiles = profiles
      ..universes = universes
      ..collections = collections
      ..sheetModified.addAll(modified);
    _friends[root.id] = cache;
    for (final id in changed.keys) {
      if (_opened.contains(id)) await loadMedia(id);
    }
  }

  static Iterable<DriveFile> _withRole(List<DriveFile> files, String role) =>
      files.where((f) => f.appProperties['csRole'] == role);

  Future<void> _apply(
    String rootId,
    _FriendCache cache,
    List<Profile> profiles,
    List<UniversePayload> universes,
    List<CollectionPayload> collections,
    Map<String, List<ItemPayload>> changed,
  ) async {
    // A friend's Drive is outside our control: only accept content owned by
    // their own profiles, and never let it replace a row of someone else's.
    final taken = {
      for (final p in await db.select(db.profiles).get()) p.id,
      for (final MapEntry(:key, :value) in _friends.entries)
        if (key != rootId) ...value.profileIds,
    };
    final known = {for (final u in await db.select(db.knownUsers).get()) u.id: u.name};
    final owners = <String>{};
    for (final p in profiles) {
      if (taken.contains(p.id)) continue;
      owners.add(p.id);
      if (known[p.id] == p.name) continue;
      await db.into(db.knownUsers).insertOnConflictUpdate(KnownUsersCompanion.insert(
            id: p.id,
            name: p.name,
            lastSyncedAt: DateTime.now().toUtc(),
          ));
    }
    for (final gone in cache.profileIds.difference(owners)) {
      await db.forgetKnownUser(gone);
    }
    cache.profileIds = owners;

    bool accept(({String owner, String version})? local, String owner, String version) =>
        owners.contains(owner) &&
        (local == null || (owners.contains(local.owner) && local.version != version));

    final localUniverses = {
      for (final u in await db.select(db.universes).get())
        u.id: (owner: u.ownerId, version: u.versionId),
    };
    for (final u in universes) {
      if (!accept(localUniverses[u.id], u.ownerId, u.versionId)) continue;
      await db.into(db.universes).insertOnConflictUpdate(
          u.toCompanion().copyWith(driveVersionId: Value(u.versionId)));
    }
    await (db.delete(db.universes)
          ..where((t) => t.ownerId.isIn(owners) & t.id.isNotIn(universes.map((u) => u.id))))
        .go();

    final localCollections = {
      for (final c in await db.select(db.collections).get())
        c.id: (owner: c.ownerId, version: c.versionId),
    };
    for (final c in collections) {
      if (!accept(localCollections[c.id], c.ownerId, c.versionId)) continue;
      await db.into(db.collections).insertOnConflictUpdate(
          c.toCompanion().copyWith(driveVersionId: Value(c.versionId)));
    }
    final liveCollections = collections.map((c) => c.id).toSet();
    await (db.delete(db.collections)
          ..where((t) => t.ownerId.isIn(owners) & t.id.isNotIn(liveCollections)))
        .go();
    await (db.delete(db.items)
          ..where((t) => t.ownerId.isIn(owners) & t.collectionId.isNotIn(liveCollections)))
        .go();

    if (changed.isEmpty) return;
    // Without the photos: they can weigh a lot.
    final columns = db.selectOnly(db.items)
      ..addColumns([db.items.id, db.items.ownerId, db.items.versionId]);
    final localItems = {
      for (final row in await columns.get())
        row.read(db.items.id)!: (
          owner: row.read(db.items.ownerId)!,
          version: row.read(db.items.versionId)!,
        ),
    };
    for (final MapEntry(key: collectionId, value: items) in changed.entries) {
      final ids = {for (final i in items) i.id};
      for (final id in localItems.keys.toList()) {
        if (ids.contains(id) || !owners.contains(localItems[id]!.owner)) continue;
        await (db.delete(db.items)
              ..where((t) => t.id.equals(id) & t.collectionId.equals(collectionId)))
            .go();
      }
      for (final item in items) {
        if (!accept(localItems[item.id], item.ownerId, item.versionId)) continue;
        _mediaVersion.remove(item.id); // written without its photos below
        await db.into(db.items).insertOnConflictUpdate(withoutMedia(item)
            .toCompanion()
            .copyWith(driveVersionId: Value(item.versionId)));
      }
      _media[collectionId] = {
        for (final item in items)
          if (owners.contains(item.ownerId) && hasMedia(item)) item.id: item,
      };
    }
  }

  /// Removes everything from friends whose root folder isn't in [rootIds].
  Future<void> keepOnly(Set<String> rootIds) async {
    for (final id in _friends.keys.toList()) {
      if (rootIds.contains(id)) continue;
      final cache = _friends.remove(id)!;
      for (final c in cache.collections) {
        _media.remove(c.id);
        _opened.remove(c.id);
      }
      for (final profileId in cache.profileIds) {
        await db.forgetKnownUser(profileId);
      }
    }
  }

  /// Downloads a friend's photos and files for one collection — only once
  /// it's opened, so having friends doesn't slow the app down. Does nothing
  /// for the user's own collections.
  Future<void> loadMedia(String collectionId) {
    _opened.add(collectionId);
    return _downloads[collectionId] ??= _loadMedia(collectionId).whenComplete(() {
      // Not `=>`: whenComplete would wait for the removed future, i.e. itself.
      _downloads.remove(collectionId);
    });
  }

  Future<void> _loadMedia(String collectionId) async {
    // A refresh may replace the list meanwhile: then go through the new one.
    Map<String, ItemPayload>? done;
    while (!identical(done, _media[collectionId])) {
      final items = done = _media[collectionId];
      if (items != null) await _downloadAll(items.values.toList());
    }
  }

  Future<void> _downloadAll(List<ItemPayload> items) async {
    for (final item in items) {
      if (_mediaVersion[item.id] == item.versionId) continue;
      final ItemPayload full;
      try {
        full = await toLocalForm(item, (ref) => drive.download(ref.fileId));
      } on DriveException {
        continue; // one missing photo mustn't hide the others
      }
      final written = await (db.update(db.items)
            ..where((t) =>
                t.id.equals(item.id) &
                t.ownerId.equals(item.ownerId) &
                t.versionId.equals(item.versionId)))
          .write(ItemsCompanion(
        photosJson: Value(full.photosJson),
        customValuesJson: Value(full.customValuesJson),
      ));
      if (written > 0) _mediaVersion[item.id] = item.versionId;
    }
  }
}
