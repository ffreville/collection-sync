import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/field_schema.dart';
import '../sync/item_payload.dart';
import 'sheet_codec.dart';

/// Photos and attached files of an item. Locally they're base64 strings in
/// SQLite; on Drive each one is a file in its universe's `Photos/` folder,
/// named after the SHA-1 of its content, and the Sheet only holds a
/// reference to it — see docs/design-google-drive-storage.md.
class BlobRef {
  final String hash;
  final String fileId;

  const BlobRef({required this.hash, required this.fileId});

  factory BlobRef.fromJson(Map<String, dynamic> json) =>
      BlobRef(hash: json['hash'] as String, fileId: json['fileId'] as String);

  Map<String, dynamic> toJson() => {'hash': hash, 'fileId': fileId};
}

String sha1Hex(Uint8List bytes) => sha1.convert(bytes).toString();

/// Stores [bytes] on Drive if no file with this [hash] is there yet, and
/// returns its Drive file id.
typedef BlobUploader = Future<String> Function(Uint8List bytes, String hash);

typedef BlobDownloader = Future<Uint8List> Function(BlobRef ref);

/// The Drive form of [item]: every base64 photo or file replaced by a
/// [BlobRef], uploading what Drive doesn't have yet.
Future<ItemPayload> toDriveForm(
  ItemPayload item,
  CollectionSchema schema,
  BlobUploader upload,
) async {
  Future<Map<String, dynamic>> refFor(String base64) async {
    final bytes = base64Decode(base64);
    final hash = sha1Hex(bytes);
    final fileId = await upload(bytes, hash);
    return BlobRef(hash: hash, fileId: fileId).toJson();
  }

  final photos = (jsonDecode(item.photosJson) as List).cast<String>();
  final photoRefs = [for (final photo in photos) await refFor(photo)];

  final photoFields = {
    for (final field in schema.customFields)
      if (field.type == FieldType.photo) field.key,
  };
  final values = (jsonDecode(item.customValuesJson) as Map).cast<String, dynamic>();
  final driveValues = <String, dynamic>{};
  for (final MapEntry(:key, :value) in values.entries) {
    if (value is Map && value['base64'] is String) {
      // File field: {name, base64}.
      driveValues[key] = {
        'name': value['name'],
        kBlobKey: await refFor(value['base64'] as String),
      };
    } else if (value is String && value.isNotEmpty && photoFields.contains(key)) {
      driveValues[key] = {kBlobKey: await refFor(value)};
    } else {
      driveValues[key] = value;
    }
  }

  return _withMedia(
    item,
    photosJson: jsonEncode(photoRefs),
    customValuesJson: driveValues.isEmpty ? '{}' : jsonEncode(driveValues),
  );
}

/// The local form of an item read from Drive: every [BlobRef] downloaded
/// back into base64.
Future<ItemPayload> toLocalForm(ItemPayload item, BlobDownloader download) async {
  Future<String> base64For(Object? json) async {
    final ref = BlobRef.fromJson((json as Map).cast<String, dynamic>());
    return base64Encode(await download(ref));
  }

  final refs = jsonDecode(item.photosJson) as List;
  final photos = [for (final ref in refs) await base64For(ref)];

  final values = (jsonDecode(item.customValuesJson) as Map).cast<String, dynamic>();
  final localValues = <String, dynamic>{};
  for (final MapEntry(:key, :value) in values.entries) {
    if (value is Map && value.containsKey(kBlobKey)) {
      final base64 = await base64For(value[kBlobKey]);
      localValues[key] = value.containsKey('name')
          ? {'name': value['name'], 'base64': base64}
          : base64;
    } else {
      localValues[key] = value;
    }
  }

  return _withMedia(
    item,
    photosJson: photos.isEmpty ? '[]' : jsonEncode(photos),
    customValuesJson: localValues.isEmpty ? '{}' : jsonEncode(localValues),
  );
}

/// Whether an item in Drive form has photos or files to download.
bool hasMedia(ItemPayload item) =>
    (jsonDecode(item.photosJson) as List).isNotEmpty ||
    (jsonDecode(item.customValuesJson) as Map)
        .values
        .any((v) => v is Map && v.containsKey(kBlobKey));

/// An item in Drive form without its photos and files: a valid local item,
/// to show while (or until) they are downloaded.
ItemPayload withoutMedia(ItemPayload item) {
  final values = (jsonDecode(item.customValuesJson) as Map).cast<String, dynamic>()
    ..removeWhere((_, v) => v is Map && v.containsKey(kBlobKey));
  return _withMedia(item, photosJson: '[]', customValuesJson: jsonEncode(values));
}

ItemPayload _withMedia(
  ItemPayload item, {
  required String photosJson,
  required String customValuesJson,
}) =>
    ItemPayload(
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
      photosJson: photosJson,
      customValuesJson: customValuesJson,
      versionId: item.versionId,
      parentVersionId: item.parentVersionId,
      parentVersionId2: item.parentVersionId2,
      updatedByDevice: item.updatedByDevice,
      updatedAt: item.updatedAt,
      deleted: item.deleted,
    );

/// A reasonable MIME type and file extension from the first bytes.
({String mimeType, String extension}) sniffType(Uint8List bytes) {
  bool starts(List<int> magic) =>
      bytes.length >= magic.length &&
      Iterable.generate(magic.length).every((i) => bytes[i] == magic[i]);
  if (starts([0xFF, 0xD8, 0xFF])) return (mimeType: 'image/jpeg', extension: 'jpg');
  if (starts([0x89, 0x50, 0x4E, 0x47])) return (mimeType: 'image/png', extension: 'png');
  if (starts([0x47, 0x49, 0x46, 0x38])) return (mimeType: 'image/gif', extension: 'gif');
  if (starts([0x25, 0x50, 0x44, 0x46])) return (mimeType: 'application/pdf', extension: 'pdf');
  if (bytes.length >= 12 && starts([0x52, 0x49, 0x46, 0x46]) &&
      bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
    return (mimeType: 'image/webp', extension: 'webp');
  }
  return (mimeType: 'application/octet-stream', extension: 'bin');
}
