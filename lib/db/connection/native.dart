import 'package:drift/drift.dart';
import 'package:drift/native.dart';

/// In memory only: Google Drive holds the data (see lib/drive/drive_store.dart).
QueryExecutor openConnection() => NativeDatabase.memory();
