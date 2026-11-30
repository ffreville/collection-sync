import 'package:flutter/foundation.dart';

import '../db/database.dart';
import '../sync/device_identity.dart';
import 'drive_api.dart';
import 'drive_store.dart';
import 'google_auth.dart';

/// UI-facing state for the Google Drive screen: connection, a running save
/// or load, and the last result.
class DriveService extends ChangeNotifier {
  final AppDatabase db;
  final DeviceIdentity identity;
  final GoogleAuthService auth;
  late final DriveBackend _backend;
  late final DriveStore _store;

  bool busy = false;
  String? statusMessage;
  bool lastFailed = false;

  /// Set after a load that created the Drive owner's profile on this device,
  /// so the screen can offer to switch to it.
  String? loadedOwnerId;

  DriveService({
    required this.db,
    required this.identity,
    GoogleAuthService? auth,
    DriveBackend? backend,
  }) : auth = auth ?? GoogleAuthService() {
    _backend = backend ?? RestDriveBackend(this.auth);
    _store = DriveStore(db: db, drive: _backend);
    this.auth.addListener(notifyListeners);
  }

  Future<void> connect() => _run('Connexion à Google...', () async {
        await auth.connect();
        auth.accountLabel = await _backend.accountLabel();
        return 'Connecté.';
      });

  Future<void> disconnect() async {
    await auth.disconnect();
    statusMessage = null;
    notifyListeners();
  }

  Future<void> save() => _run('Enregistrement sur Drive...', () async {
        final report = await _store.save(ownerId: identity.id, ownerName: identity.name);
        return _describe(report, saving: true);
      });

  Future<void> load() => _run('Chargement depuis Drive...', () async {
        final result = await _store.load();
        loadedOwnerId = result.ownerId;
        final parts = [
          if (result.report.profileCreated) 'Profil « ${result.ownerName} » ajouté',
          _describe(result.report, saving: false),
        ];
        return parts.join('. ');
      });

  Future<void> _run(String progress, Future<String> Function() action) async {
    if (busy) return;
    busy = true;
    lastFailed = false;
    statusMessage = progress;
    notifyListeners();
    try {
      statusMessage = await action();
    } on DriveAuthRequired {
      lastFailed = true;
      statusMessage = 'La connexion Google a expiré. Reconnectez-vous puis réessayez.';
    } catch (e) {
      lastFailed = true;
      statusMessage = '$e';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static String _describe(DriveReport report, {required bool saving}) {
    final parts = <String>[
      saving
          ? '${report.changed} élément(s) enregistré(s)'
          : '${report.changed} élément(s) chargé(s)',
      if (report.filesUploaded > 0) '${report.filesUploaded} fichier(s) envoyé(s)',
      if (report.filesDownloaded > 0) '${report.filesDownloaded} fichier(s) téléchargé(s)',
      if (report.newerOnOtherSide > 0)
        saving
            ? '${report.newerOnOtherSide} plus récent(s) sur Drive, chargez d’abord'
            : '${report.newerOnOtherSide} modifié(s) ici, à enregistrer',
      if (report.conflicts > 0) '${report.conflicts} conflit(s) laissé(s) de côté',
    ];
    return '${parts.join(', ')}.';
  }

  @override
  void dispose() {
    auth.removeListener(notifyListeners);
    super.dispose();
  }
}
