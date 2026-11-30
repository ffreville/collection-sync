import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'db/database.dart';
import 'drive/drive_service.dart';
import 'sync/device_identity.dart';
import 'sync/sync_service.dart';
import 'theme.dart';
import 'ui/onboarding_screen.dart';
import 'ui/users_screen.dart';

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
          ],
          child: MaterialApp(
            title: 'CollectionSync',
            theme: AppTheme.light(),
            darkTheme: AppTheme.dark(),
            themeMode: ThemeMode.system,
            home: services.sync.identity.isOnboarded
                ? const UsersScreen()
                : const OnboardingScreen(),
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

  _AppServices(this.db, this.sync, this.drive);

  static Future<_AppServices> init() async {
    final db = AppDatabase();
    final identity = await DeviceIdentity.load();
    if (identity.id.isNotEmpty) {
      final profile = await db.profileById(identity.id);
      if (profile != null) {
        await identity.setActiveProfile(profile);
      }
    }
    final sync = SyncService(db: db, identity: identity);
    await sync.start();
    final drive = DriveService(db: db, identity: identity);
    return _AppServices(db, sync, drive);
  }
}
