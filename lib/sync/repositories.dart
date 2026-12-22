import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../db/database.dart';
import '../models/field_schema.dart';
import 'device_identity.dart';
import 'universe_payload.dart';
import 'collection_payload.dart';
import 'item_payload.dart';

/// Thrown when a write is attempted on content owned by another user. The
/// UI should never offer editing on such content, but every repository
/// checks anyway — see docs/spec-universes-collections.md §4.
class NotOwnerException implements Exception {
  @override
  String toString() => "Cannot modify content you don't own.";
}

/// All of the user's own profiles can be written to; friends' can't.
Future<void> _assertOwned(String ownerId, AppDatabase db) async {
  if (await db.profileById(ownerId) == null) throw NotOwnerException();
}

/// Local profiles hosted on this device — see docs/spec-universes-collections.md.
/// Unlike the other repositories, there's no ownership check: any of your
/// own profiles can create another one.
class ProfileRepository {
  final AppDatabase db;
  ProfileRepository({required this.db});

  Future<Profile> create({required String name}) async {
    final id = const Uuid().v4();
    await db.into(db.profiles).insert(
          ProfilesCompanion.insert(id: id, name: name, createdAt: DateTime.now().toUtc()),
        );
    return (await db.profileById(id))!;
  }
}

class UniverseRepository {
  final AppDatabase db;
  final DeviceIdentity identity;
  UniverseRepository({required this.db, required this.identity});

  Future<void> create({required String ownerId, required String name}) async {
    await _assertOwned(ownerId, db);
    final payload = UniversePayload(
      id: const Uuid().v4(),
      ownerId: ownerId,
      name: name,
      versionId: const Uuid().v4(),
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.universes).insert(payload.toCompanion());
  }

  Future<void> rename(Universe existing, String name) async {
    await _assertOwned(existing.ownerId, db);
    final payload = UniversePayload(
      id: existing.id,
      ownerId: existing.ownerId,
      name: name,
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.universes).insertOnConflictUpdate(payload.toCompanion());
  }

  Future<void> delete(Universe existing) async {
    await _assertOwned(existing.ownerId, db);
    final payload = UniversePayload(
      id: existing.id,
      ownerId: existing.ownerId,
      name: existing.name,
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: true,
    );
    await db.into(db.universes).insertOnConflictUpdate(payload.toCompanion());
  }
}

class CollectionRepository {
  final AppDatabase db;
  final DeviceIdentity identity;
  CollectionRepository({required this.db, required this.identity});

  Future<void> create({
    required Universe universe,
    required String name,
    required CollectionSchema schema,
  }) async {
    await _assertOwned(universe.ownerId, db);
    final payload = CollectionPayload(
      id: const Uuid().v4(),
      universeId: universe.id,
      ownerId: universe.ownerId,
      name: name,
      schemaJson: schema.encode(),
      versionId: const Uuid().v4(),
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.collections).insert(payload.toCompanion());
  }

  Future<void> update(
    Collection existing, {
    required String name,
    required CollectionSchema schema,
  }) async {
    await _assertOwned(existing.ownerId, db);
    final payload = CollectionPayload(
      id: existing.id,
      universeId: existing.universeId,
      ownerId: existing.ownerId,
      name: name,
      schemaJson: schema.encode(),
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.collections).insertOnConflictUpdate(payload.toCompanion());
  }

  Future<void> delete(Collection existing) async {
    await _assertOwned(existing.ownerId, db);
    final payload = CollectionPayload(
      id: existing.id,
      universeId: existing.universeId,
      ownerId: existing.ownerId,
      name: existing.name,
      schemaJson: existing.schemaJson,
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: true,
    );
    await db.into(db.collections).insertOnConflictUpdate(payload.toCompanion());
  }
}

class ItemRepository {
  final AppDatabase db;
  final DeviceIdentity identity;
  ItemRepository({required this.db, required this.identity});

  Future<void> create({
    required Collection collection,
    required String name,
    required String category,
    required int quantity,
    double? estimatedValue,
    required String state,
    required String notes,
    required bool owned,
    required List<String> photos,
    required Map<String, dynamic> customValues,
  }) async {
    await _assertOwned(collection.ownerId, db);
    final payload = ItemPayload(
      id: const Uuid().v4(),
      collectionId: collection.id,
      ownerId: collection.ownerId,
      name: name,
      category: category,
      quantity: quantity,
      estimatedValue: estimatedValue,
      state: state,
      notes: notes,
      owned: owned,
      photosJson: _encodePhotos(photos),
      customValuesJson: _encodeValues(customValues),
      versionId: const Uuid().v4(),
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.items).insert(payload.toCompanion());
  }

  Future<void> update(
    Item existing, {
    required String name,
    required String category,
    required int quantity,
    double? estimatedValue,
    required String state,
    required String notes,
    required bool owned,
    required List<String> photos,
    required Map<String, dynamic> customValues,
  }) async {
    await _assertOwned(existing.ownerId, db);
    final payload = ItemPayload(
      id: existing.id,
      collectionId: existing.collectionId,
      ownerId: existing.ownerId,
      name: name,
      category: category,
      quantity: quantity,
      estimatedValue: estimatedValue,
      state: state,
      notes: notes,
      owned: owned,
      photosJson: _encodePhotos(photos),
      customValuesJson: _encodeValues(customValues),
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.items).insertOnConflictUpdate(payload.toCompanion());
  }

  /// "Je l'ai reçu" — flips a wanted item over to owned without touching
  /// anything else about it.
  Future<void> markOwned(Item existing) async {
    await _assertOwned(existing.ownerId, db);
    final payload = ItemPayload(
      id: existing.id,
      collectionId: existing.collectionId,
      ownerId: existing.ownerId,
      name: existing.name,
      category: existing.category,
      quantity: existing.quantity,
      estimatedValue: existing.estimatedValue,
      state: existing.state,
      notes: existing.notes,
      owned: true,
      photosJson: existing.photosJson,
      customValuesJson: existing.customValuesJson,
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: false,
    );
    await db.into(db.items).insertOnConflictUpdate(payload.toCompanion());
  }

  Future<void> delete(Item existing) async {
    await _assertOwned(existing.ownerId, db);
    final payload = ItemPayload(
      id: existing.id,
      collectionId: existing.collectionId,
      ownerId: existing.ownerId,
      name: existing.name,
      category: existing.category,
      quantity: existing.quantity,
      estimatedValue: existing.estimatedValue,
      state: existing.state,
      notes: existing.notes,
      owned: existing.owned,
      photosJson: existing.photosJson,
      customValuesJson: existing.customValuesJson,
      versionId: const Uuid().v4(),
      parentVersionId: existing.versionId,
      updatedByDevice: identity.id,
      updatedAt: DateTime.now().toUtc(),
      deleted: true,
    );
    await db.into(db.items).insertOnConflictUpdate(payload.toCompanion());
  }

  // Kept as a tiny helper so create/update/delete all encode the same way.
  static String _encodeValues(Map<String, dynamic> values) =>
      values.isEmpty ? '{}' : jsonEncode(values);

  static String _encodePhotos(List<String> photos) =>
      photos.isEmpty ? '[]' : jsonEncode(photos);
}
