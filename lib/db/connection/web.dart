import 'package:drift/drift.dart';
import 'package:drift/wasm.dart';
import 'package:sqlite3/wasm.dart';

/// In memory only: Google Drive holds the data (see lib/drive/drive_store.dart).
/// web/sqlite3.wasm comes from the sqlite3.dart GitHub release matching the
/// `sqlite3` package version. Relative URI, so the app also works when
/// served from a sub-path (e.g. GitHub Pages' /collection-sync/).
QueryExecutor openConnection() {
  return LazyDatabase(() async {
    final sqlite3 = await WasmSqlite3.loadFromUrl(Uri.parse('sqlite3.wasm'));
    // Unlike native sqlite, the WebAssembly build comes with no file system
    // at all: without this, even an in-memory database fails to open
    // ("no such vfs").
    sqlite3.registerVirtualFileSystem(InMemoryFileSystem(), makeDefault: true);
    return WasmDatabase.inMemory(sqlite3);
  });
}
