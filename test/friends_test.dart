import 'dart:convert';

import 'package:collection_sync/db/database.dart';
import 'package:collection_sync/drive/drive_api.dart';
import 'package:collection_sync/drive/drive_service.dart';
import 'package:collection_sync/drive/friends_service.dart';
import 'package:collection_sync/drive/google_auth.dart';
import 'package:collection_sync/sync/sync_service.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import 'drive_store_test.dart' show Device, FakeDrive, photoBytes, seed;

/// Several Google accounts and who shares their root folder with whom.
class World {
  final drives = <String, FakeDrive>{};
  final shares = <String, Set<String>>{}; // owner → people

  DriveUser user(String name) => DriveUser(id: 'id-$name', email: '$name@example.com', name: name);
}

class FakeFriends implements FriendsBackend {
  final World world;
  final String me;
  FakeFriends(this.world, this.me);

  var sheetReads = 0;
  var downloads = 0;
  bool expired = false;

  /// Whoever owns [fileId]; fails like Google when it isn't shared with me.
  String _owner(String fileId) {
    if (expired) throw DriveAuthRequired();
    final owner = world.drives.keys.singleWhere((n) => world.drives[n]!.files.containsKey(fileId));
    if (owner != me && !(world.shares[owner]?.contains(me) ?? false)) {
      throw DriveException('404');
    }
    return owner;
  }

  DriveFile _view(String owner, DriveFile f) => DriveFile(
        id: f.id,
        name: f.name,
        mimeType: f.mimeType,
        parents: f.parents,
        appProperties: f.appProperties,
        modifiedTime: jsonEncode(world.drives[owner]!.tabs[f.id]),
        owner: world.user(owner),
      );

  DriveFile? _root(String owner) {
    final root = world.drives[owner]!.files.values
        .where((f) => f.appProperties['csRole'] == 'root')
        .firstOrNull;
    return root == null ? null : _view(owner, root);
  }

  @override
  Future<DriveFile?> ownRoot() async {
    if (expired) throw DriveAuthRequired();
    return _root(me);
  }

  @override
  Future<List<DriveFile>> sharedRoots() async => [
        for (final MapEntry(key: owner, value: people) in world.shares.entries)
          if (people.contains(me)) _root(owner)!,
      ];

  @override
  Future<List<DriveFile>> childrenOf(List<String> folderIds) async => [
        for (final id in folderIds)
          for (final f in world.drives[_owner(id)]!.files.values)
            if (f.parents.contains(id)) _view(_owner(id), f),
      ];

  @override
  Future<List<DriveUser>> sharedWith(String fileId) async =>
      [for (final name in world.shares[me] ?? const <String>{}) world.user(name)];

  @override
  Future<void> share(String fileId, String email) async =>
      (world.shares[me] ??= {}).add(email.split('@').first);

  @override
  Future<void> unshare(String fileId, String userId) async =>
      world.shares[me]!.remove(userId.substring(3));

  @override
  Future<List<List<Object?>>> readTab(String spreadsheetId, String tab) {
    sheetReads++;
    return world.drives[_owner(spreadsheetId)]!.readTab(spreadsheetId, tab);
  }

  @override
  Future<Uint8List> download(String fileId) {
    downloads++;
    return world.drives[_owner(fileId)]!.download(fileId);
  }
}

class _Auth extends GoogleAuthService {
  @override
  bool get isConfigured => true;
  @override
  bool get isConnected => true;
  @override
  Future<bool> trySilent() async => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> disconnect() async {}
}

/// One person: their Google account, and the app running on it.
class Person {
  final Device device;
  final FakeFriends backend;
  final DriveService drive;
  final FriendsService friends;
  Person._(this.device, this.backend, this.drive, this.friends);

  AppDatabase get db => device.db;

  static Future<Person> create(World world, String name) async {
    final fake = world.drives[name] = FakeDrive('$name-');
    final device = await Device.create(fake, profileName: name);
    final drive = DriveService(
      db: device.db,
      sync: SyncService(db: device.db, identity: device.identity),
      auth: _Auth(),
      backend: fake,
      saveDelay: Duration.zero,
    );
    final backend = FakeFriends(world, name);
    final friends = FriendsService(db: device.db, drive: drive, backend: backend);
    await device.save();
    await drive.start();
    await friends.refresh();
    return Person._(device, backend, drive, friends);
  }

  /// Items of everyone else, as this person's app shows them.
  Future<List<Item>> friendItems() async => [
        for (final i in await db.select(db.items).get())
          if (i.ownerId != device.identity.id) i,
      ];

  Future<void> close() async {
    friends.dispose();
    drive.dispose();
    await device.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late World world;
  late Person ana, bob;

  setUp(() async {
    world = World();
    ana = await Person.create(world, 'ana');
    bob = await Person.create(world, 'bob');
    await seed(ana.device);
    await ana.device.save();
  });

  tearDown(() async {
    await ana.close();
    await bob.close();
  });

  Future<void> befriend() async {
    expect(await ana.friends.share('bob@example.com'), isTrue);
    await bob.friends.refresh();
    expect(await bob.friends.share('ana@example.com'), isTrue);
    await ana.friends.refresh();
  }

  test('sharing one way is an invitation, both ways a friendship', () async {
    await ana.friends.share('bob@example.com');
    expect(ana.friends.pending.single.name, 'bob');

    await bob.friends.refresh();
    expect(bob.friends.invitations.single.name, 'ana');
    expect(bob.friends.friends, isEmpty);
    expect(await bob.friendItems(), isEmpty, reason: 'nothing shown before accepting');

    await bob.friends.share('ana@example.com');
    expect(bob.friends.friends.single.name, 'ana');
    expect((await bob.friendItems()).single.name, 'Dark Vador');
    expect((await bob.db.select(bob.db.knownUsers).get()).single.name, 'ana');

    await ana.friends.refresh();
    expect(ana.friends.friends.single.name, 'bob');
    expect(ana.friends.pending, isEmpty);
  });

  test('photos are only downloaded once the collection is opened', () async {
    await befriend();
    expect(bob.backend.downloads, 0);
    final item = (await bob.friendItems()).single;
    expect(item.photos, isEmpty);

    await bob.friends.loadMedia(item.collectionId);
    final full = (await bob.friendItems()).single;
    expect(full.photos, hasLength(2));
    expect(base64Decode(full.photos.first), photoBytes);
    expect((jsonDecode(full.customValuesJson) as Map)['year'], 1977);

    final downloads = bob.backend.downloads;
    await bob.friends.loadMedia(item.collectionId);
    expect(bob.backend.downloads, downloads);
  });

  test('a friend\'s changes show up, and only those are read again', () async {
    await befriend();
    final collectionId = (await bob.friendItems()).single.collectionId;
    await bob.friends.loadMedia(collectionId);
    bob.backend.sheetReads = 0;
    await bob.friends.refresh();
    expect(bob.backend.sheetReads, 0);

    final item = (await ana.db.select(ana.db.items).get()).single;
    await ana.device.items.update(
      item,
      name: 'Dark Vador v2',
      category: item.category,
      quantity: 3,
      estimatedValue: item.estimatedValue,
      state: item.state,
      notes: item.notes,
      owned: item.owned,
      photos: item.photos,
      customValues: jsonDecode(item.customValuesJson) as Map<String, dynamic>,
    );
    await ana.device.save();
    await bob.friends.refresh();
    final updated = (await bob.friendItems()).single;
    expect(updated.name, 'Dark Vador v2');
    expect(updated.quantity, 3);
    expect(updated.photos, hasLength(2), reason: 'the collection is open');

    await ana.device.items.delete((await ana.db.select(ana.db.items).get()).single);
    await ana.device.save();
    await bob.friends.refresh();
    expect(await bob.friendItems(), isEmpty);
  });

  test('friends\' content is never saved to the user\'s own Drive', () async {
    await befriend();
    expect(await bob.device.store.hasLocalChanges(), isFalse);
    await bob.device.universes.create(name: 'À Bob');
    await bob.device.save();
    await bob.device.load();
    final names = world.drives['bob']!.files.values.map((f) => f.name);
    expect(names, contains('À Bob'));
    expect(names, isNot(contains('Star Wars')));
    expect(await bob.friendItems(), hasLength(1));
  });

  test('a friend\'s Drive can\'t overwrite the user\'s own content', () async {
    await befriend();
    // Bob forges Ana's profile and item in his own Drive.
    final stolen = world.drives['ana']!;
    final forged = world.drives['bob']!;
    String index(FakeDrive d) =>
        d.files.values.singleWhere((f) => f.appProperties['csRole'] == 'index').id;
    final tabs = jsonDecode(jsonEncode(stolen.tabs[index(stolen)])) as Map<String, dynamic>;
    forged.tabs[index(forged)] = {
      for (final MapEntry(:key, :value) in tabs.entries)
        key: [
          for (final row in value as List)
            [for (final cell in row as List) cell == 'Star Wars' ? 'Piraté' : cell],
        ],
    };
    await ana.friends.refresh();
    expect((await ana.db.select(ana.db.universes).get()).single.name, 'Star Wars');
    expect((await ana.db.select(ana.db.items).get()).single.name, 'Dark Vador');
  });

  test('removing a friend hides their collections; adding back restores photos', () async {
    await befriend();
    final collectionId = (await bob.friendItems()).single.collectionId;
    await bob.friends.loadMedia(collectionId);

    await bob.friends.remove(bob.friends.friends.single);
    expect(bob.friends.friends, isEmpty);
    expect(await bob.friendItems(), isEmpty);
    expect(await bob.db.select(bob.db.knownUsers).get(), isEmpty);

    await bob.friends.share('ana@example.com');
    await bob.friends.loadMedia(collectionId);
    expect((await bob.friendItems()).single.photos, hasLength(2));

    // Ana stops sharing: her collections go away on their own.
    await ana.friends.remove(ana.friends.friends.single);
    await bob.friends.refresh();
    expect(await bob.friendItems(), isEmpty);
  });

  test('an expired session asks to reconnect and keeps what is shown', () async {
    await befriend();
    bob.backend.expired = true;
    await bob.friends.refresh();
    expect(bob.drive.saveState, SaveState.needsReconnect);
    expect(await bob.friendItems(), hasLength(1));
  });

  test('signing out forgets the friends', () async {
    await befriend();
    await bob.drive.disconnect();
    expect(bob.friends.friends, isEmpty);
    expect(await bob.db.select(bob.db.items).get(), isEmpty);
    expect(await bob.db.select(bob.db.knownUsers).get(), isEmpty);
  });
}
