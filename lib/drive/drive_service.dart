import 'dart:async';

import 'package:flutter/foundation.dart';

import '../db/database.dart';
import '../sync/sync_service.dart';
import 'drive_api.dart';
import 'drive_store.dart';
import 'google_auth.dart';

/// Where the app stands with Google Drive. The app is only usable once
/// [DriveState.ready]: Drive holds the data, the local database is an
/// in-memory copy of it.
enum DriveState {
  /// No OAuth client ID in this build: nothing can work.
  unconfigured,
  signedOut,
  connecting,
  loading,

  /// The first load failed (network, Google error).
  loadFailed,
  ready,
}

enum SaveState { saved, saving, failed, needsReconnect }

/// Signs in to Google, loads everything from Drive at startup, then saves
/// every local change back to Drive a moment after it happens — see
/// docs/design-google-drive-storage.md.
class DriveService extends ChangeNotifier {
  final AppDatabase db;
  final SyncService sync;
  final GoogleAuthService auth;
  late final DriveBackend _backend;
  late final DriveStore _store;

  /// Delay between a local change and its save, so a burst of edits makes
  /// one save.
  final Duration saveDelay;

  DriveState state = DriveState.signedOut;
  SaveState saveState = SaveState.saved;

  /// Details on the last failure, or on what the last save/load did.
  String? message;

  StreamSubscription<void>? _changes;
  Timer? _saveTimer;
  bool _saving = false;
  bool _saveAgain = false;

  DriveService({
    required this.db,
    required this.sync,
    GoogleAuthService? auth,
    DriveBackend? backend,
    this.saveDelay = const Duration(milliseconds: 1500),
  }) : auth = auth ?? GoogleAuthService() {
    _backend = backend ?? RestDriveBackend(this.auth);
    _store = DriveStore(db: db, drive: _backend);
    if (!this.auth.isConfigured) state = DriveState.unconfigured;
  }

  /// At launch: reconnects silently where the platform allows it (mobile),
  /// otherwise waits for [connect].
  Future<void> start() async {
    if (state == DriveState.unconfigured) return;
    if (await auth.trySilent()) await _afterConnect();
  }

  /// From the sign-in button (the web opens Google's popup).
  Future<void> connect() async {
    final reconnecting = state == DriveState.ready;
    if (!reconnecting) _setState(DriveState.connecting);
    try {
      await auth.connect();
    } catch (e) {
      message = 'Connexion impossible : $e';
      if (!reconnecting) _setState(DriveState.signedOut);
      notifyListeners();
      return;
    }
    if (reconnecting) {
      // The token had expired mid-session: send what's waiting.
      await saveNow();
    } else {
      await _afterConnect();
    }
  }

  Future<void> _afterConnect() async {
    _setState(DriveState.loading);
    try {
      auth.accountLabel = await _backend.accountLabel();
      await _load();
      await sync.restoreActiveProfile();
      _listenForChanges();
      message = null;
      _setState(DriveState.ready);
    } catch (e) {
      message = e is DriveAuthRequired ? 'La connexion Google a expiré.' : '$e';
      _setState(DriveState.loadFailed);
    }
  }

  /// After a failed first load.
  Future<void> retryLoad() => _afterConnect();

  Future<void> _load() async {
    final report = await _store.load();
    sync.replaceConflicts(
      universes: report.universeConflicts,
      collections: report.collectionConflicts,
      items: report.itemConflicts,
    );
  }

  /// Pulls the latest from Drive, e.g. after editing on another device.
  Future<void> refresh() async {
    if (state != DriveState.ready || _saving) return;
    await _guard(() async {
      await saveNow();
      await _load();
      message = 'À jour avec Google Drive.';
    });
  }

  void _listenForChanges() {
    _changes?.cancel();
    _changes = db.tableUpdates().listen((_) {
      _saveTimer?.cancel();
      _saveTimer = Timer(saveDelay, saveNow);
    });
  }

  /// Sends local changes to Drive now. Cheap when there are none: no Drive
  /// call at all.
  Future<void> saveNow() async {
    if (state != DriveState.ready && state != DriveState.loading) return;
    if (_saving) {
      _saveAgain = true;
      return;
    }
    _saving = true;
    try {
      do {
        _saveAgain = false;
        if (!await _store.hasLocalChanges()) {
          if (saveState != SaveState.saved) {
            message = null;
            _setSave(SaveState.saved);
          }
          continue;
        }
        _setSave(SaveState.saving);
        await _guard(() async {
          final report = await _store.save();
          // Drive had something newer: bring it here, conflicts included.
          if (report.newerOnDrive > 0 || report.conflictCount > 0) await _load();
          message = null;
          _setSave(SaveState.saved);
        });
      } while (_saveAgain);
    } finally {
      _saving = false;
    }
  }

  /// Another Drive call (friends, see friends_service.dart) found the
  /// Google session expired.
  void sessionExpired() {
    message = 'La connexion Google a expiré. Reconnectez-vous.';
    _setSave(SaveState.needsReconnect);
  }

  Future<void> _guard(Future<void> Function() action) async {
    try {
      await action();
    } on DriveAuthRequired {
      message = 'La connexion Google a expiré. Reconnectez-vous pour enregistrer '
          'vos modifications : elles sont gardées en attendant.';
      _setSave(SaveState.needsReconnect);
    } catch (e) {
      message = 'Échec de l’échange avec Google Drive : $e';
      _setSave(SaveState.failed);
    }
  }

  /// Signs out and forgets everything local: the next account starts from
  /// its own Drive only.
  Future<void> disconnect() async {
    await _changes?.cancel();
    _changes = null;
    _saveTimer?.cancel();
    await auth.disconnect();
    // First, so whatever is still running stops before the data is wiped.
    _setState(DriveState.signedOut);
    await db.wipe();
    sync.replaceConflicts(universes: const [], collections: const [], items: const []);
    message = null;
    saveState = SaveState.saved;
    _setState(DriveState.signedOut);
  }

  void _setState(DriveState value) {
    state = value;
    notifyListeners();
  }

  void _setSave(SaveState value) {
    saveState = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _changes?.cancel();
    _saveTimer?.cancel();
    super.dispose();
  }
}
