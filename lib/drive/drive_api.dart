import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'google_auth.dart';

const String kFolderMime = 'application/vnd.google-apps.folder';
const String kSpreadsheetMime = 'application/vnd.google-apps.spreadsheet';

/// Where friends open the app, linked from the sharing e-mail.
const String kSiteUrl = 'https://ffreville.github.io/collection-sync/';

/// A Drive file as the app sees it. [appProperties] are the invisible
/// metadata the app sets at creation to find its files again whatever their
/// name — see docs/design-google-drive-storage.md.
class DriveFile {
  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final Map<String, String> appProperties;

  /// As Google gives it; only ever compared for equality.
  final String? modifiedTime;
  final DriveUser? owner;

  const DriveFile({
    required this.id,
    required this.name,
    required this.mimeType,
    this.parents = const [],
    this.appProperties = const {},
    this.modifiedTime,
    this.owner,
  });

  factory DriveFile.fromJson(Map<String, dynamic> json) => DriveFile(
        id: json['id'] as String,
        name: json['name'] as String? ?? '',
        mimeType: json['mimeType'] as String? ?? '',
        parents: (json['parents'] as List?)?.cast<String>() ?? const [],
        appProperties:
            (json['appProperties'] as Map?)?.cast<String, String>() ?? const {},
        modifiedTime: json['modifiedTime'] as String?,
        owner: switch (json['owners']) {
          [final Map<String, dynamic> owner, ...] => DriveUser(
              id: owner['permissionId'] as String? ?? '',
              email: owner['emailAddress'] as String? ?? '',
              name: owner['displayName'] as String? ?? '',
            ),
          _ => null,
        },
      );
}

/// A Google account seen through Drive: a file's owner, or someone a file is
/// shared with. [id] is the same in both cases.
class DriveUser {
  final String id;
  final String email;
  final String name;
  const DriveUser({required this.id, required this.email, required this.name});

  String get label => name.isNotEmpty ? name : email;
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
  /// Every non-trashed file the app created in the user's *own* Drive —
  /// never a friend's shared files.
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

/// Sharing with friends — see lib/drive/friends_service.dart.
abstract class FriendsBackend {
  /// The user's own CollectionSync folder, if it exists yet.
  Future<DriveFile?> ownRoot();

  /// CollectionSync folders other people share with the user.
  Future<List<DriveFile>> sharedRoots();

  Future<List<DriveFile>> childrenOf(List<String> folderIds);

  /// People [fileId] is shared with, its owner excluded.
  Future<List<DriveUser>> sharedWith(String fileId);

  /// Gives [email] read access; Google sends them an e-mail.
  Future<void> share(String fileId, String email);

  Future<void> unshare(String fileId, String userId);

  Future<List<List<Object?>>> readTab(String spreadsheetId, String tab);
  Future<Uint8List> download(String fileId);
}

/// [DriveBackend] over the Drive v3 and Sheets v4 REST APIs, with the token
/// from [GoogleAuthService].
class RestDriveBackend implements DriveBackend, FriendsBackend {
  final GoogleAuthService auth;
  final http.Client _client;

  RestDriveBackend(this.auth, {http.Client? client}) : _client = client ?? http.Client();

  static const _drive = 'https://www.googleapis.com/drive/v3';
  static const _upload = 'https://www.googleapis.com/upload/drive/v3';
  static const _sheets = 'https://sheets.googleapis.com/v4/spreadsheets';
  static const _fileFields = 'id,name,mimeType,parents,appProperties,modifiedTime,'
      'owners(permissionId,emailAddress,displayName)';
  static const _roles = ['root', 'index', 'universe', 'photos', 'collection', 'blob'];

  static String _hasRole(String role) =>
      "appProperties has { key='csRole' and value='$role' }";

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
  Future<List<DriveFile>> listFiles() =>
      _query("'me' in owners and (${_roles.map(_hasRole).join(' or ')})");

  @override
  Future<DriveFile?> ownRoot() async =>
      (await _query("'me' in owners and ${_hasRole('root')}")).firstOrNull;

  @override
  Future<List<DriveFile>> sharedRoots() =>
      _query("sharedWithMe and not 'me' in owners and ${_hasRole('root')}");

  @override
  Future<List<DriveFile>> childrenOf(List<String> folderIds) async {
    final files = <DriveFile>[];
    const batch = 20; // keeps the query well under Google's length limit
    for (var i = 0; i < folderIds.length; i += batch) {
      final ids = folderIds.skip(i).take(batch);
      files.addAll(await _query("(${ids.map((id) => "'$id' in parents").join(' or ')})"));
    }
    return files;
  }

  @override
  Future<List<DriveUser>> sharedWith(String fileId) async {
    final users = <DriveUser>[];
    String? pageToken;
    do {
      final uri = Uri.parse('$_drive/files/$fileId/permissions').replace(queryParameters: {
        'pageSize': '100',
        'fields': 'nextPageToken,permissions(id,type,role,emailAddress,displayName)',
        'pageToken': ?pageToken,
      });
      final body = _json(await _send('GET', uri));
      for (final p in (body['permissions'] as List? ?? const []).cast<Map<String, dynamic>>()) {
        if (p['type'] != 'user' || p['role'] == 'owner') continue;
        users.add(DriveUser(
          id: p['id'] as String,
          email: p['emailAddress'] as String? ?? '',
          name: p['displayName'] as String? ?? '',
        ));
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null);
    return users;
  }

  @override
  Future<void> share(String fileId, String email) async {
    final uri = Uri.parse('$_drive/files/$fileId/permissions').replace(queryParameters: {
      'sendNotificationEmail': 'true',
      'emailMessage': 'Je partage mes collections avec toi. Pour les voir et partager '
          'les tiennes en retour, ouvre CollectionSync : $kSiteUrl',
    });
    await _send('POST', uri, json: {'type': 'user', 'role': 'reader', 'emailAddress': email});
  }

  @override
  Future<void> unshare(String fileId, String userId) async {
    await _send('DELETE', Uri.parse('$_drive/files/$fileId/permissions/$userId'));
  }

  Future<List<DriveFile>> _query(String query) async {
    final files = <DriveFile>[];
    String? pageToken;
    do {
      final uri = Uri.parse('$_drive/files').replace(queryParameters: {
        'q': 'trashed = false and $query',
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
