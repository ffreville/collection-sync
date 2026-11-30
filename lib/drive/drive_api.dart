import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'google_auth.dart';

const String kFolderMime = 'application/vnd.google-apps.folder';
const String kSpreadsheetMime = 'application/vnd.google-apps.spreadsheet';

/// A Drive file as the app sees it. [appProperties] are the invisible
/// metadata the app sets at creation to find its files again whatever their
/// name — see docs/design-google-drive-storage.md.
class DriveFile {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final Map<String, String> appProperties;

  const DriveFile({
    required this.id,
    required this.name,
    required this.mimeType,
    this.parents = const [],
    this.appProperties = const {},
  });

  factory DriveFile.fromJson(Map<String, dynamic> json) => DriveFile(
        id: json['id'] as String,
        name: json['name'] as String? ?? '',
        mimeType: json['mimeType'] as String? ?? '',
        parents: (json['parents'] as List?)?.cast<String>() ?? const [],
        appProperties:
            (json['appProperties'] as Map?)?.cast<String, String>() ?? const {},
      );
}

/// A failed Drive or Sheets call, with Google's own message when it gave one.
class DriveException implements Exception {
  final String message;
  DriveException(this.message);
  @override
  String toString() => message;
}

/// The handful of Drive and Sheets operations the app needs. Kept as an
/// interface so the storage logic (drive_store.dart) can be tested against
/// an in-memory fake instead of Google.
abstract class DriveBackend {
  /// Every non-trashed file the app can see. With the `drive.file` scope,
  /// that's exactly the files the app created.
  Future<List<DriveFile>> listFiles();

  Future<DriveFile> createFolder({
    required String name,
    String? parentId,
    required Map<String, String> appProperties,
  });

  /// Creates a spreadsheet with the given tabs, inside [parentId].
  Future<DriveFile> createSpreadsheet({
    required String name,
    required String parentId,
    required List<String> tabs,
    required Map<String, String> appProperties,
  });

  Future<void> rename(String fileId, String name);

  Future<DriveFile> uploadFile({
    required String name,
    required String mimeType,
    required String parentId,
    required Uint8List bytes,
    required Map<String, String> appProperties,
  });

  Future<Uint8List> download(String fileId);

  /// All values of one tab, row by row (row 0 is the header). Trailing
  /// empty cells and rows are not returned, as with the Sheets API.
  Future<List<List<Object?>>> readTab(String spreadsheetId, String tab);

  /// Replaces the whole content of each given tab.
  Future<void> writeTabs(String spreadsheetId, Map<String, List<List<Object?>>> tabs);

  /// Name and email of the connected Google account.
  Future<String> accountLabel();
}

/// [DriveBackend] over the Drive v3 and Sheets v4 REST APIs, with the token
/// from [GoogleAuthService].
class RestDriveBackend implements DriveBackend {
  final GoogleAuthService auth;
  final http.Client _client;

  RestDriveBackend(this.auth, {http.Client? client}) : _client = client ?? http.Client();

  static const _drive = 'https://www.googleapis.com/drive/v3';
  static const _upload = 'https://www.googleapis.com/upload/drive/v3';
  static const _sheets = 'https://sheets.googleapis.com/v4/spreadsheets';
  static const _fileFields = 'id,name,mimeType,parents,appProperties';

  Future<http.Response> _send(
    String method,
    Uri uri, {
    Object? json,
    Uint8List? bytes,
    String? contentType,
  }) async {
    final token = await auth.accessToken();
    final request = http.Request(method, uri)
      ..headers['Authorization'] = 'Bearer $token';
    if (json != null) {
      request.headers['Content-Type'] = 'application/json; charset=utf-8';
      request.body = jsonEncode(json);
    } else if (bytes != null) {
      request.headers['Content-Type'] = contentType ?? 'application/octet-stream';
      request.bodyBytes = bytes;
    }
    final response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 401) {
      await auth.invalidateToken();
      throw DriveAuthRequired();
    }
    if (response.statusCode >= 400) {
      throw DriveException(_errorMessage(response));
    }
    return response;
  }

  static String _errorMessage(http.Response response) {
    try {
      final error = (jsonDecode(response.body) as Map)['error'];
      if (error is Map && error['message'] is String) {
        return 'Erreur Google (${response.statusCode}) : ${error['message']}';
      }
    } catch (_) {}
    return 'Erreur Google (${response.statusCode})';
  }

  Map<String, dynamic> _json(http.Response response) =>
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;

  @override
  Future<List<DriveFile>> listFiles() async {
    final files = <DriveFile>[];
    String? pageToken;
    do {
      final uri = Uri.parse('$_drive/files').replace(queryParameters: {
        'q': 'trashed = false',
        'spaces': 'drive',
        'pageSize': '1000',
        'fields': 'nextPageToken,files($_fileFields)',
        'pageToken': ?pageToken,
      });
      final body = _json(await _send('GET', uri));
      files.addAll((body['files'] as List)
          .map((f) => DriveFile.fromJson(f as Map<String, dynamic>)));
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return files;
  }

  @override
  Future<DriveFile> createFolder({
    required String name,
    String? parentId,
    required Map<String, String> appProperties,
  }) async {
    final uri = Uri.parse('$_drive/files?fields=$_fileFields');
    final body = _json(await _send('POST', uri, json: {
      'name': name,
      'mimeType': kFolderMime,
      'parents': ?(parentId == null ? null : [parentId]),
      'appProperties': appProperties,
    }));
    return DriveFile.fromJson(body);
  }

  @override
  Future<DriveFile> createSpreadsheet({
    required String name,
    required String parentId,
    required List<String> tabs,
    required Map<String, String> appProperties,
  }) async {
    // Created through the Sheets API to name its tabs; it lands at the root
    // of the Drive, then gets moved into its folder and tagged.
    final created = _json(await _send('POST', Uri.parse(_sheets), json: {
      'properties': {'title': name},
      'sheets': [
        for (final tab in tabs) {'properties': {'title': tab}},
      ],
    }));
    final id = created['spreadsheetId'] as String;
    final current = _json(await _send('GET', Uri.parse('$_drive/files/$id?fields=parents')));
    final oldParents = (current['parents'] as List?)?.cast<String>() ?? const [];
    final uri = Uri.parse('$_drive/files/$id').replace(queryParameters: {
      'addParents': parentId,
      if (oldParents.isNotEmpty) 'removeParents': oldParents.join(','),
      'fields': _fileFields,
    });
    final body = _json(await _send('PATCH', uri, json: {'appProperties': appProperties}));
    return DriveFile.fromJson(body);
  }

  @override
  Future<void> rename(String fileId, String name) async {
    await _send('PATCH', Uri.parse('$_drive/files/$fileId'), json: {'name': name});
  }

  @override
  Future<DriveFile> uploadFile({
    required String name,
    required String mimeType,
    required String parentId,
    required Uint8List bytes,
    required Map<String, String> appProperties,
  }) async {
    const boundary = 'collectionsync-upload-boundary';
    final metadata = jsonEncode({
      'name': name,
      'parents': [parentId],
      'appProperties': appProperties,
    });
    final builder = BytesBuilder(copy: false)
      ..add(utf8.encode('--$boundary\r\n'
          'Content-Type: application/json; charset=UTF-8\r\n\r\n'
          '$metadata\r\n'
          '--$boundary\r\n'
          'Content-Type: $mimeType\r\n\r\n'))
      ..add(bytes)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    final uri = Uri.parse('$_upload/files?uploadType=multipart&fields=$_fileFields');
    final response = await _send(
      'POST',
      uri,
      bytes: builder.takeBytes(),
      contentType: 'multipart/related; boundary=$boundary',
    );
    return DriveFile.fromJson(_json(response));
  }

  @override
  Future<Uint8List> download(String fileId) async {
    final response = await _send('GET', Uri.parse('$_drive/files/$fileId?alt=media'));
    return response.bodyBytes;
  }

  static String _range(String tab) => "'${tab.replaceAll("'", "''")}'";

  @override
  Future<List<List<Object?>>> readTab(String spreadsheetId, String tab) async {
    final uri = Uri.parse(
      '$_sheets/$spreadsheetId/values/${Uri.encodeComponent(_range(tab))}',
    ).replace(queryParameters: {'valueRenderOption': 'UNFORMATTED_VALUE'});
    final body = _json(await _send('GET', uri));
    final values = body['values'] as List?;
    if (values == null) return [];
    return [for (final row in values) (row as List).cast<Object?>()];
  }

  @override
  Future<void> writeTabs(
    String spreadsheetId,
    Map<String, List<List<Object?>>> tabs,
  ) async {
    await _send('POST', Uri.parse('$_sheets/$spreadsheetId/values:batchClear'), json: {
      'ranges': [for (final tab in tabs.keys) _range(tab)],
    });
    await _send('POST', Uri.parse('$_sheets/$spreadsheetId/values:batchUpdate'), json: {
      // RAW: nothing the app writes is interpreted (no formulas, no dates).
      'valueInputOption': 'RAW',
      'data': [
        for (final entry in tabs.entries)
          {'range': _range(entry.key), 'values': entry.value},
      ],
    });
  }

  @override
  Future<String> accountLabel() async {
    final body = _json(await _send(
      'GET',
      Uri.parse('$_drive/about?fields=user(displayName,emailAddress)'),
    ));
    final user = body['user'] as Map?;
    final name = user?['displayName'] as String?;
    final email = user?['emailAddress'] as String?;
    return [?name, if (email != null) '<$email>'].join(' ');
  }
}
