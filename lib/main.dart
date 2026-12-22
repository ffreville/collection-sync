import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'db/database.dart';
import 'drive/drive_api.dart';
import 'drive/drive_service.dart';
import 'drive/friends_service.dart';
import 'sync/device_identity.dart';
import 'sync/sync_service.dart';
import 'theme.dart';
import 'ui/app_gate.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CollectionSyncApp());
}

class CollectionSyncApp extends StatelessWidget {
  const CollectionSyncApp({super.key});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_AppServices>(
      future: _AppServices.init(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return MaterialApp(
            home: Scaffold(
              body: Center(child: Text('Erreur de démarrage : ${snapshot.error}')),
            ),
          );
        }
        final services = snapshot.data;
        if (services == null) {
          return const MaterialApp(
            home: Scaffold(body: Center(child: CircularProgressIndicator())),
          );
        }
        return MultiProvider(
          providers: [
            Provider<AppDatabase>.value(value: services.db),
            ChangeNotifierProvider<SyncService>.value(value: services.sync),
            ChangeNotifierProvider<DriveService>.value(value: services.drive),
            ChangeNotifierProvider<FriendsService>.value(value: services.friends),
          ],
          child: MaterialApp(
            title: 'CollectionSync',
            theme: AppTheme.light(),
            darkTheme: AppTheme.dark(),
            themeMode: ThemeMode.system,
            home: const AppGate(),
          ),
        );
      },
    );
  }
}

class _AppServices {
  final AppDatabase db;
  final SyncService sync;
  final DriveService drive;
  final FriendsService friends;

  _AppServices(this.db, this.sync, this.drive, this.friends);

  /// The database starts empty, in memory: [DriveService] fills it from
  /// Google Drive once signed in, and resolves the active profile then.
  static Future<_AppServices> init() async {
    final db = AppDatabase();
    final identity = await DeviceIdentity.load();
    final sync = SyncService(db: db, identity: identity);
    await sync.start();
    final drive = DriveService(db: db, sync: sync);
    final friends =
        FriendsService(db: db, drive: drive, backend: RestDriveBackend(drive.auth));
    // Not awaited: the gate shows the sign-in or loading screen meanwhile.
    drive.start();
    return _AppServices(db, sync, drive, friends);
  }
}
