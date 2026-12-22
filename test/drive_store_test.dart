import 'dart:convert';

import 'package:collection_sync/db/database.dart';
import 'package:collection_sync/drive/blobs.dart';
import 'package:collection_sync/drive/drive_api.dart';
import 'package:collection_sync/drive/drive_merge.dart';
import 'package:collection_sync/drive/drive_service.dart';
import 'package:collection_sync/drive/google_auth.dart';
import 'package:collection_sync/drive/drive_store.dart';
import 'package:collection_sync/drive/sheet_codec.dart';
import 'package:collection_sync/models/field_schema.dart';
import 'package:collection_sync/sync/device_identity.dart';
import 'package:collection_sync/sync/item_payload.dart';
import 'package:collection_sync/sync/repositories.dart';
import 'package:collection_sync/sync/sync_service.dart';
import 'package:collection_sync/sync/universe_payload.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-memory stand-in for Google Drive + Sheets. Tab values go through a
/// JSON round trip and lose trailing empty cells, like the real API.
class FakeDrive implements DriveBackend {
  final files = <String, DriveFile>{};
  final tabs = <String, Map<String, List<List<Object?>>>>{};
  final contents = <String, Uint8List>{};
  /// Makes file ids unique when a test has several accounts.
  final String prefix;
  FakeDrive([this.prefix = 'f']);

  var _next = 0;
  var writes = 0;

  String _id() => '$prefix${_next++}';

  @override
  Future<List<DriveFile>> listFiles() async => files.values.toList();

  @override
  Future<DriveFile> createFolder({
    required String name,
    String? parentId,
    required Map<String, String> appProperties,
  }) async {
    final file = DriveFile(
      id: _id(),
      name: name,
      mimeType: kFolderMime,
      parents: [?parentId],
      appProperties: appProperties,
    );
    return files[file.id] = file;
  }

  @override
  Future<DriveFile> createSpreadsheet({
    required String name,
    required String parentId,
    required List<String> tabs,
    required Map<String, String> appProperties,
  }) async {
    final file = DriveFile(
      id: _id(),
      name: name,
      mimeType: kSpreadsheetMime,
      parents: [parentId],
      appProperties: appProperties,
    );
    this.tabs[file.id] = {for (final tab in tabs) tab: []};
    return files[file.id] = file;
  }

  @override
  Future<void> rename(String fileId, String name) async {
    final f = files[fileId]!;
    files[fileId] = DriveFile(
      id: f.id,
      name: name,
      mimeType: f.mimeType,
      parents: f.parents,
      appProperties: f.appProperties,
    );
  }

  @override
  Future<DriveFile> uploadFile({
    required String name,
    required String mimeType,
    required String parentId,
    required Uint8List bytes,
    required Map<String, String> appProperties,
  }) async {
    final file = DriveFile(
      id: _id(),
      name: name,
      mimeType: mimeType,
      parents: [parentId],
      appProperties: appProperties,
    );
    contents[file.id] = bytes;
    return files[file.id] = file;
  }

  @override
  Future<Uint8List> download(String fileId) async => contents[fileId]!;

  @override
  Future<List<List<Object?>>> readTab(String spreadsheetId, String tab) async =>
      tabs[spreadsheetId]![tab]!;

  @override
  Future<void> writeTabs(String spreadsheetId, Map<String, List<List<Object?>>> values) async {
    writes++;
    for (final MapEntry(key: tab, value: rows) in values.entries) {
      final roundTripped = (jsonDecode(jsonEncode(rows)) as List).map((row) {
        final cells = (row as List).cast<Object?>().toList();
        while (cells.isNotEmpty && (cells.last == '' || cells.last == null)) {
          cells.removeLast();
        }
        return cells;
      }).toList();
      tabs[spreadsheetId]![tab] = roundTripped;
    }
  }

  @override
  Future<String> accountLabel() async => 'Test <test@example.com>';
}

/// One simulated device: its own database and active profile.
class Device {
  final AppDatabase db = AppDatabase.forTesting(NativeDatabase.memory());
  late final DeviceIdentity identity;
  late final DriveStore store;

  static Future<Device> create(FakeDrive drive, {String? profileName}) async {
    final device = Device();
    SharedPreferences.setMockInitialValues({});
    device.identity = await DeviceIdentity.load();
    if (profileName != null) {
      final profile = await ProfileRepository(db: device.db).create(name: profileName);
      await device.identity.setActiveProfile(profile);
    }
    device.store = DriveStore(db: device.db, drive: drive);
    return device;
  }

  Future<void> activate(String profileId) async {
    await identity.setActiveProfile((await db.profileById(profileId))!);
  }

  Future<DriveReport> save() => store.save();
  Future<DriveReport> load() => store.load();

  UniverseRepository get universes => UniverseRepository(db: db, identity: identity);
  CollectionRepository get collections => CollectionRepository(db: db, identity: identity);
  ItemRepository get items => ItemRepository(db: db, identity: identity);

  Future<void> createUniverse(String name) =>
      universes.create(ownerId: identity.id, name: name);

  Future<void> close() => db.close();
}

final photoBytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2, 3, 4]);
final fileBytes = Uint8List.fromList(utf8.encode('%PDF-1.4 hello'));

const schema = CollectionSchema(
  categories: ['Figurine'],
  states: ['Neuf'],
  customFields: [
    FieldDefinition(key: 'year', label: 'Année', type: FieldType.integer),
    FieldDefinition(key: 'box', label: 'Boîte', type: FieldType.photo),
    FieldDefinition(key: 'invoice', label: 'Facture', type: FieldType.file),
  ],
);

Future<void> seed(Device device) async {
  await device.createUniverse('Star Wars');
  final universe = (await device.db.select(device.db.universes).get()).single;
  await device.collections.create(universe: universe, name: 'Figurines', schema: schema);
  final collection = (await device.db.select(device.db.collections).get()).single;
  await device.items.create(
    collection: collection,
    name: 'Dark Vador',
    category: 'Figurine',
    quantity: 2,
    estimatedValue: 49.9,
    state: 'Neuf',
    notes: '=1+1 must stay text',
    owned: true,
    photos: [base64Encode(photoBytes), base64Encode(photoBytes)],
    customValues: {
      'year': 1977,
      'box': base64Encode(photoBytes),
      'invoice': {'name': 'facture.pdf', 'base64': base64Encode(fileBytes)},
    },
  );
}

void main() {
  // Each simulated device opens its own in-memory database on purpose.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('compareWithDrive', () {
    UniversePayload v(String version, {String? parent}) => UniversePayload(
          id: 'u',
          ownerId: 'o',
          name: 'n',
          versionId: version,
          parentVersionId: parent,
          updatedByDevice: 'd',
          updatedAt: DateTime.utc(2026),
          deleted: false,
        );

    test('missing sides', () {
      expect(compareWithDrive(local: null, localDriveVersionId: null, remote: v('a')),
          DriveMerge.takeRemote);
      expect(compareWithDrive(local: v('a'), localDriveVersionId: null, remote: null),
          DriveMerge.keepLocal);
    });

    test('uses the last Drive version as common reference', () {
      // Two local edits since the last save: no direct parent link anymore.
      expect(
        compareWithDrive(local: v('c', parent: 'b'), localDriveVersionId: 'a', remote: v('a')),
        DriveMerge.keepLocal,
      );
      expect(
        compareWithDrive(local: v('a'), localDriveVersionId: 'a', remote: v('c', parent: 'b')),
        DriveMerge.takeRemote,
      );
      expect(
        compareWithDrive(local: v('b', parent: 'a'), localDriveVersionId: 'a', remote: v('c', parent: 'a')),
        DriveMerge.conflict,
      );
    });

    test('falls back to lineage without a reference', () {
      expect(
        compareWithDrive(local: v('a'), localDriveVersionId: null, remote: v('b', parent: 'a')),
        DriveMerge.takeRemote,
      );
      expect(
        compareWithDrive(local: v('b'), localDriveVersionId: null, remote: v('c')),
        DriveMerge.conflict,
      );
    });
  });

  test('blobs survive a Drive round trip', () async {
    final uploaded = <String, Uint8List>{};
    final item = ItemPayload(
      id: 'i',
      collectionId: 'c',
      ownerId: 'o',
      name: 'n',
      category: '',
      quantity: 1,
      state: '',
      notes: '',
      owned: true,
      photosJson: jsonEncode([base64Encode(photoBytes)]),
      customValuesJson: jsonEncode({
        'box': base64Encode(photoBytes),
        'invoice': {'name': 'f.pdf', 'base64': base64Encode(fileBytes)},
        'year': 2000,
      }),
      versionId: 'v',
      updatedByDevice: 'd',
      updatedAt: DateTime.utc(2026),
      deleted: false,
    );
    final driveForm = await toDriveForm(item, schema, (bytes, hash) async {
      uploaded[hash] = bytes;
      return 'id-$hash';
    });
    expect(driveForm.photosJson, isNot(contains(base64Encode(photoBytes))));
    expect(driveForm.customValuesJson, isNot(contains(base64Encode(fileBytes))));
    expect(uploaded, hasLength(2)); // same photo twice → one upload key

    final back = await toLocalForm(
      driveForm,
      (ref) async => uploaded[ref.fileId.substring(3)]!,
    );
    expect(back.photosJson, item.photosJson);
    expect(jsonDecode(back.customValuesJson), jsonDecode(item.customValuesJson));
  });

  group('DriveStore', () {
    late FakeDrive drive;
    late Device a;
    late Device b;

    setUp(() async {
      drive = FakeDrive();
      a = await Device.create(drive, profileName: 'Camille');
      b = await Device.create(drive);
    });

    tearDown(() async {
      await a.close();
      await b.close();
    });

    test('save then load on another device restores everything', () async {
      await seed(a);
      expect(await a.store.hasLocalChanges(), isTrue);
      final saved = await a.save();
      expect(saved.changed, 3);
      expect(saved.filesUploaded, 2); // photo (used 3 times) + invoice
      expect(saved.conflictCount, 0);
      expect(await a.store.hasLocalChanges(), isFalse);

      // Human-readable Sheet: one per collection, labels as headers.
      final sheet = drive.files.values.singleWhere((f) => f.appProperties['csRole'] == 'collection');
      expect(sheet.name, 'Figurines');
      final header = drive.tabs[sheet.id]![kItemsTab]!.first;
      expect(header, containsAll(['Nom', 'Année', 'Boîte', 'Facture', 'id']));

      final loaded = await b.load();
      expect(loaded.changed, 4); // profile, universe, collection, item
      expect((await b.db.profileById(a.identity.id))?.name, 'Camille');
      expect(await b.store.hasLocalChanges(), isFalse);

      final itemA = (await a.db.select(a.db.items).get()).single;
      final itemB = (await b.db.select(b.db.items).get()).single;
      expect(ItemPayload.fromRow(itemB).toJson(), ItemPayload.fromRow(itemA).toJson());

      // Nothing changed: a second save writes nothing.
      drive.writes = 0;
      expect((await a.save()).changed, 0);
      expect(drive.writes, 0);
    });

    test('an edit on one device reaches the other', () async {
      await seed(a);
      await a.save();
      await b.load();
      await b.activate(a.identity.id);

      final item = (await b.db.select(b.db.items).get()).single;
      await b.items.update(
        item,
        name: 'Dark Vador (1977)',
        category: item.category,
        quantity: 3,
        estimatedValue: item.estimatedValue,
        state: item.state,
        notes: item.notes,
        owned: item.owned,
        photos: item.photos,
        customValues: (jsonDecode(item.customValuesJson) as Map).cast(),
      );
      final savedB = await b.save();
      expect(savedB.changed, 1);
      expect(savedB.filesUploaded, 0); // blobs already on Drive

      final loadedA = await a.load();
      expect(loadedA.changed, 1);
      final itemA = (await a.db.select(a.db.items).get()).single;
      expect(itemA.name, 'Dark Vador (1977)');
      expect(itemA.quantity, 3);
    });

    test('concurrent edits become a conflict the user resolves', () async {
      await seed(a);
      await a.save();
      await b.load();
      await b.activate(a.identity.id);

      Future<void> rename(Device d, String name) async {
        final universe = (await d.db.select(d.db.universes).get()).single;
        await d.universes.rename(universe, name);
      }

      await rename(a, 'Star Wars (A)');
      await rename(b, 'Star Wars (B)');
      expect((await a.save()).changed, 1);

      // B's save doesn't overwrite A's version...
      final savedB = await b.save();
      expect(savedB.conflictCount, 1);
      final index = drive.files.values.singleWhere((f) => f.appProperties['csRole'] == 'index');
      expect(decodeUniverses(drive.tabs[index.id]![kUniversesTab]!).single.name, 'Star Wars (A)');

      // ...and B's load hands the conflict over for resolution.
      final loadedB = await b.load();
      expect(loadedB.universeConflicts, hasLength(1));
      final syncB = SyncService(db: b.db, identity: b.identity);
      await syncB.resolveUniverseConflict(loadedB.universeConflicts.single, keepLocal: true);

      expect((await b.save()).changed, 1);
      expect((await a.load()).changed, 1);
      expect((await a.db.select(a.db.universes).get()).single.name, 'Star Wars (B)');
    });

    test('a profile deletion reaches the other device', () async {
      final extra = await ProfileRepository(db: a.db).create(name: 'Alex');
      await a.save();
      await b.load();
      expect(await b.db.profileById(extra.id), isNotNull);

      await a.db.deleteEmptyProfile(extra.id);
      expect(await a.store.hasLocalChanges(), isTrue);
      await a.save();
      await b.load();
      expect(await b.db.profileById(extra.id), isNull);
    });

    test('renaming a collection renames its Sheet', () async {
      await seed(a);
      await a.save();
      final collection = (await a.db.select(a.db.collections).get()).single;
      await a.collections.update(collection, name: 'Figurines vintage', schema: schema);
      await a.save();
      final sheet = drive.files.values.singleWhere((f) => f.appProperties['csRole'] == 'collection');
      expect(drive.files[sheet.id]!.name, 'Figurines vintage');
    });
  });

  test('all of the user\'s profiles are editable, others\' content isn\'t', () async {
    final device = await Device.create(FakeDrive(), profileName: 'Camille');
    final db = device.db;
    final second = await ProfileRepository(db: db).create(name: 'Léo');

    // Created under Léo while Camille is the internal author.
    await device.universes.create(ownerId: second.id, name: 'Lego');
    final universe = (await db.select(db.universes).get()).single;
    await device.collections.create(universe: universe, name: 'Sets', schema: schema);
    final collection = (await db.select(db.collections).get()).single;
    await device.items.create(
      collection: collection,
      name: 'Château',
      category: '',
      quantity: 1,
      state: '',
      notes: '',
      owned: false,
      photos: const [],
      customValues: const {},
    );
    final item = (await db.select(db.items).get()).single;
    expect({universe.ownerId, collection.ownerId, item.ownerId}, {second.id});

    expect((await db.watchWishlist().first).single.item.name, 'Château');
    expect(await db.watchWishlist(ownerId: device.identity.id).first, isEmpty);
    await device.items.markOwned(item);
    await device.universes.rename(universe, 'LEGO');
    expect((await db.select(db.universes).get()).single.name, 'LEGO');

    await expectLater(
      device.universes.create(ownerId: 'a-friend', name: 'x'),
      throwsA(isA<NotOwnerException>()),
    );
    await expectLater(
      device.universes.rename(universe.copyWith(ownerId: 'a-friend'), 'x'),
      throwsA(isA<NotOwnerException>()),
    );
    await device.close();
  });

  group('DriveService', () {
    test('loads at sign-in, then saves each change on its own', () async {
      final drive = FakeDrive();
      // Another device already put a profile on Drive.
      final other = await Device.create(drive, profileName: 'Camille');
      await other.save();

      final device = await Device.create(drive);
      final sync = SyncService(db: device.db, identity: device.identity);
      final service = DriveService(
        db: device.db,
        sync: sync,
        auth: _FakeAuth(),
        backend: drive,
        saveDelay: Duration.zero,
      );
      await service.start();
      expect(service.state, DriveState.ready);
      expect(device.identity.isOnboarded, isTrue);
      expect(device.identity.name, 'Camille');

      drive.writes = 0;
      await device.createUniverse('Lego');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(service.saveState, SaveState.saved);
      final index = drive.files.values.singleWhere((f) => f.appProperties['csRole'] == 'index');
      expect(decodeUniverses(drive.tabs[index.id]![kUniversesTab]!).map((u) => u.name), ['Lego']);

      // Settles: confirming the save doesn't trigger another one.
      final writes = drive.writes;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(drive.writes, writes);

      await service.disconnect();
      expect(service.state, DriveState.signedOut);
      expect(await device.db.select(device.db.universes).get(), isEmpty);
      await other.close();
      await device.close();
    });
  });
}

/// Always connected, no Google involved.
class _FakeAuth extends GoogleAuthService {
  @override
  bool get isConfigured => true;
  @override
  bool get isConnected => true;
  @override
  Future<bool> trySilent() async => true;
  @override
  Future<void> connect() async {}
  @override
  Future<String> accessToken() async => 'token';
  @override
  Future<void> disconnect() async {}
}
