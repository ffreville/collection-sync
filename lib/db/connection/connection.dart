// Opens the [AppDatabase] for the current platform, in memory in both cases:
// sqlite on iOS/Android (see native.dart), sqlite compiled to WebAssembly on
// the web build (see web.dart). Google Drive holds the data.
export 'native.dart' if (dart.library.js_interop) 'web.dart';
