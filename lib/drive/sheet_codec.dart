import 'dart:convert';

import '../db/database.dart';
import '../models/field_schema.dart';
import '../sync/collection_payload.dart';
import '../sync/item_payload.dart';
import '../sync/universe_payload.dart';
import 'drive_api.dart';

/// Converts entities to Google Sheets rows and back. The format is described
/// in docs/design-google-drive-storage.md: row 0 holds the headers, and
/// columns are found by header, never by position.
///
/// Items are handled in their *Drive form* (see blobs.dart): `photosJson`
/// holds blob references instead of base64, and so do photo/file custom
/// values in `customValuesJson`.

const String kProfilesTab = 'Profils';
const String kUniversesTab = 'Univers';
const String kCollectionsTab = 'Collections';
const String kItemsTab = 'Objets';

/// Google Sheets refuses longer cells.
const int kMaxCellLength = 50000;

const _id = 'id';
const _name = 'Nom';
const _ownerId = 'ownerId';
const _universeId = 'universeId';
const _schemaJson = 'schemaJson';
const _photoRefs = 'photoRefs';
const _customValuesJson = 'customValuesJson';

const _versionId = 'versionId';
const _parentVersionId = 'parentVersionId';
const _parentVersionId2 = 'parentVersionId2';
const _updatedByDevice = 'updatedByDevice';
const _updatedAt = 'updatedAt';
const _deleted = 'deleted';
const _versionHeaders = [
  _versionId,
  _parentVersionId,
  _parentVersionId2,
  _updatedByDevice,
  _updatedAt,
  _deleted,
];

// Human-readable item columns: written for whoever opens the Sheet, never
// read back.
const _category = 'Catégorie';
const _quantity = 'Quantité';
const _estimatedValue = 'Valeur estimée';
const _state = 'État';
const _notes = 'Notes';
const _owned = 'Possédé';
const _photoCount = 'Photos';

/// Key marking a blob reference inside custom values — see blobs.dart.
const String kBlobKey = r'$blob';

/// Reads one data row by header name.
class _Row {
  final Map<String, int> columns;
  final List<Object?> cells;
  _Row(this.columns, this.cells);

  Object? raw(String header) {
    final index = columns[header];
    if (index == null || index >= cells.length) return null;
    return cells[index];
  }

  String str(String header) {
    final value = raw(header);
    if (value == null) return '';
    if (value is double && value == value.truncateToDouble()) {
      return value.toInt().toString();
    }
    return value.toString();
  }

  String? nullableStr(String header) {
    final value = str(header);
    return value.isEmpty ? null : value;
  }

  bool boolean(String header, {required bool fallback}) {
    final value = raw(header);
    if (value is bool) return value;
    if (value is String && value.isNotEmpty) return value.toUpperCase() == 'TRUE';
    return fallback;
  }

  num? number(String header) {
    final value = raw(header);
    if (value is num) return value;
    if (value is String && value.isNotEmpty) return num.tryParse(value);
    return null;
  }

  DateTime dateTime(String header) =>
      DateTime.tryParse(str(header))?.toUtc() ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
}

/// Data rows of a tab (header excluded), skipping rows without an id.
List<_Row> _rows(List<List<Object?>> values) {
  if (values.isEmpty) return const [];
  final header = values.first;
  final columns = <String, int>{
    for (var i = 0; i < header.length; i++) header[i].toString(): i,
  };
  if (!columns.containsKey(_id)) return const [];
  return [
    for (final cells in values.skip(1))
      if (_Row(columns, cells).str(_id).isNotEmpty) _Row(columns, cells),
  ];
}

Object? _cell(Object? value, String context) {
  if (value is String && value.length > kMaxCellLength) {
    throw DriveException(
      '« $context » est trop volumineux pour une cellule Google Sheets '
      '(${value.length} caractères, maximum $kMaxCellLength).',
    );
  }
  return value;
}

List<Object?> _versionCells({
  required String versionId,
  required String? parentVersionId,
  required String? parentVersionId2,
  required String updatedByDevice,
  required DateTime updatedAt,
  required bool deleted,
}) =>
    [
      versionId,
      parentVersionId ?? '',
      parentVersionId2 ?? '',
      updatedByDevice,
      updatedAt.toUtc().toIso8601String(),
      deleted,
    ];

// ----------------------------------------------------------------- Profiles

const _createdAt = 'createdAt';

List<List<Object?>> encodeProfiles(List<Profile> profiles) => [
      [_id, _name, _createdAt, _deleted],
      for (final p in profiles)
        [p.id, _cell(p.name, p.name), p.createdAt.toUtc().toIso8601String(), p.deleted],
    ];

List<Profile> decodeProfiles(List<List<Object?>> values) => [
      for (final row in _rows(values))
        Profile(
          id: row.str(_id),
          name: row.str(_name),
          createdAt: row.dateTime(_createdAt),
          deleted: row.boolean(_deleted, fallback: false),
          savedToDrive: true,
        ),
    ];

// ---------------------------------------------------------------- Universes

List<List<Object?>> encodeUniverses(List<UniversePayload> universes) => [
      [_id, _name, _ownerId, ..._versionHeaders],
      for (final u in universes)
        [
          u.id,
          _cell(u.name, u.name),
          u.ownerId,
          ..._versionCells(
            versionId: u.versionId,
            parentVersionId: u.parentVersionId,
            parentVersionId2: u.parentVersionId2,
            updatedByDevice: u.updatedByDevice,
            updatedAt: u.updatedAt,
            deleted: u.deleted,
          ),
        ],
    ];

List<UniversePayload> decodeUniverses(List<List<Object?>> values) => [
      for (final row in _rows(values))
        UniversePayload(
          id: row.str(_id),
          ownerId: row.str(_ownerId),
          name: row.str(_name),
          versionId: row.str(_versionId),
          parentVersionId: row.nullableStr(_parentVersionId),
          parentVersionId2: row.nullableStr(_parentVersionId2),
          updatedByDevice: row.str(_updatedByDevice),
          updatedAt: row.dateTime(_updatedAt),
          deleted: row.boolean(_deleted, fallback: false),
        ),
    ];

// -------------------------------------------------------------- Collections

List<List<Object?>> encodeCollections(List<CollectionPayload> collections) => [
      [_id, _universeId, _name, _ownerId, _schemaJson, ..._versionHeaders],
      for (final c in collections)
        [
          c.id,
          c.universeId,
          _cell(c.name, c.name),
          c.ownerId,
          _cell(c.schemaJson, c.name),
          ..._versionCells(
            versionId: c.versionId,
            parentVersionId: c.parentVersionId,
            parentVersionId2: c.parentVersionId2,
            updatedByDevice: c.updatedByDevice,
            updatedAt: c.updatedAt,
            deleted: c.deleted,
          ),
        ],
    ];

List<CollectionPayload> decodeCollections(List<List<Object?>> values) => [
      for (final row in _rows(values))
        CollectionPayload(
          id: row.str(_id),
          universeId: row.str(_universeId),
          ownerId: row.str(_ownerId),
          name: row.str(_name),
          schemaJson: row.str(_schemaJson).isEmpty ? '{}' : row.str(_schemaJson),
          versionId: row.str(_versionId),
          parentVersionId: row.nullableStr(_parentVersionId),
          parentVersionId2: row.nullableStr(_parentVersionId2),
          updatedByDevice: row.str(_updatedByDevice),
          updatedAt: row.dateTime(_updatedAt),
          deleted: row.boolean(_deleted, fallback: false),
        ),
    ];

// -------------------------------------------------------------------- Items

/// How a custom value reads in its human-readable column.
Object? _displayValue(Object? value) {
  if (value == null) return '';
  if (value is Map) {
    final name = value['name'];
    if (value.containsKey(kBlobKey)) return name is String ? name : '(photo)';
    return jsonEncode(value);
  }
  if (value is String || value is num || value is bool) return value;
  return jsonEncode(value);
}

/// [items] must be in Drive form (see blobs.dart). [schema] only shapes the
/// human-readable custom field columns.
List<List<Object?>> encodeItems(List<ItemPayload> items, CollectionSchema schema) {
  final fields = schema.customFields;
  final usedHeaders = <String>{
    _name, _category, _quantity, _estimatedValue, _state, _notes, _owned, _photoCount,
    _id, _ownerId, _photoRefs, _customValuesJson, ..._versionHeaders,
  };
  final fieldHeaders = <String>[];
  for (final field in fields) {
    var header = field.label.isEmpty ? field.key : field.label;
    if (usedHeaders.contains(header)) header = '$header (${field.key})';
    usedHeaders.add(header);
    fieldHeaders.add(header);
  }

  return [
    [
      _name, _category, _quantity, _estimatedValue, _state, _notes, _owned, _photoCount,
      ...fieldHeaders,
      _id, _ownerId, _photoRefs, _customValuesJson, ..._versionHeaders,
    ],
    for (final item in items) _encodeItem(item, fields),
  ];
}

List<Object?> _encodeItem(ItemPayload item, List<FieldDefinition> fields) {
  final values = _decodeMap(item.customValuesJson);
  final photoCount = (jsonDecode(item.photosJson) as List).length;
  return [
    _cell(item.name, item.name),
    item.category,
    item.quantity,
    item.estimatedValue ?? '',
    item.state,
    _cell(item.notes, item.name),
    item.owned,
    photoCount,
    for (final field in fields) _cell(_displayValue(values[field.key]), item.name),
    item.id,
    item.ownerId,
    _cell(item.photosJson, item.name),
    _cell(item.customValuesJson, item.name),
    ..._versionCells(
      versionId: item.versionId,
      parentVersionId: item.parentVersionId,
      parentVersionId2: item.parentVersionId2,
      updatedByDevice: item.updatedByDevice,
      updatedAt: item.updatedAt,
      deleted: item.deleted,
    ),
  ];
}

/// Items in Drive form. [collectionId] comes from the Sheet itself: one
/// Sheet per collection, so rows don't repeat it.
List<ItemPayload> decodeItems(List<List<Object?>> values, {required String collectionId}) => [
      for (final row in _rows(values))
        ItemPayload(
          id: row.str(_id),
          collectionId: collectionId,
          ownerId: row.str(_ownerId),
          name: row.str(_name),
          category: row.str(_category),
          quantity: row.number(_quantity)?.toInt() ?? 1,
          estimatedValue: row.number(_estimatedValue)?.toDouble(),
          state: row.str(_state),
          notes: row.str(_notes),
          owned: row.boolean(_owned, fallback: true),
          photosJson: row.str(_photoRefs).isEmpty ? '[]' : row.str(_photoRefs),
          customValuesJson:
              row.str(_customValuesJson).isEmpty ? '{}' : row.str(_customValuesJson),
          versionId: row.str(_versionId),
          parentVersionId: row.nullableStr(_parentVersionId),
          parentVersionId2: row.nullableStr(_parentVersionId2),
          updatedByDevice: row.str(_updatedByDevice),
          updatedAt: row.dateTime(_updatedAt),
          deleted: row.boolean(_deleted, fallback: false),
        ),
    ];

Map<String, dynamic> _decodeMap(String json) {
  if (json.isEmpty) return {};
  try {
    return (jsonDecode(json) as Map).cast<String, dynamic>();
  } catch (_) {
    return {};
  }
}
