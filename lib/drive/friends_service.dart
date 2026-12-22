import 'dart:async';

import 'package:flutter/widgets.dart';

import '../db/database.dart';
import 'drive_api.dart';
import 'drive_service.dart';
import 'friends_store.dart';
import 'google_auth.dart';

/// Friends see all of each other's collections, read-only.
///
/// Being friends isn't recorded anywhere: it *is* the Drive sharing. Someone
/// is a friend when the user's CollectionSync folder is shared with them and
/// theirs is shared back. One direction only is an invitation, received or
/// still waiting for an answer.
class FriendsService extends ChangeNotifier with WidgetsBindingObserver {
  final AppDatabase db;
  final DriveService drive;
  final FriendsBackend backend;
  final FriendsStore _store;

  /// How often friends' Drives are checked while the app is on screen.
  final Duration interval;

  List<DriveUser> friends = const [];
  List<DriveUser> invitations = const []; // they share, we don't yet
  List<DriveUser> pending = const []; // we share, they don't yet
  String? error;
  bool busy = false;

  Timer? _timer;
  bool _connected = false;
  int _session = 0; // changes at each sign-in and sign-out
  Future<void>? _running;
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  FriendsService({
    required this.db,
    required this.drive,
    required this.backend,
    this.interval = const Duration(minutes: 2),
  }) : _store = FriendsStore(db: db, drive: backend) {
    drive.addListener(_onDriveChanged);
    WidgetsBinding.instance.addObserver(this);
    _onDriveChanged();
  }

  bool get _ready => drive.state == DriveState.ready;

  void _onDriveChanged() {
    final connected = _ready && drive.auth.isConnected;
    if (connected && !_connected) {
      _connected = true;
      _timer ??= Timer.periodic(interval, (_) => _poll());
      refresh();
    } else if (!connected && _connected) {
      _connected = false;
    }
    if (drive.state == DriveState.signedOut && _timer != null) {
      _timer!.cancel();
      _timer = null;
      _session++;
      _running = null;
      _store.clear();
      friends = invitations = pending = const [];
      error = null;
      notifyListeners();
    }
  }

  void _poll() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == null || lifecycle == AppLifecycleState.resumed) refresh();
  }

  /// Back on the app: check right away, unless we just did.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        DateTime.now().difference(_lastRefresh) > const Duration(seconds: 15)) {
      refresh();
    }
  }

  /// Re-reads who the friends are, then what changed in their collections.
  Future<void> refresh() {
    if (!_connected) return Future.value();
    final running = _running;
    if (running != null) return running;
    late final Future<void> run;
    run = _refresh(_session).whenComplete(() {
      if (identical(_running, run)) _running = null;
    });
    return _running = run;
  }

  Future<void> _refresh(int session) async {
    bool current() => session == _session && _ready;
    _lastRefresh = DateTime.now();
    try {
      final own = await backend.ownRoot();
      final sharedWith = own == null ? const <DriveUser>[] : await backend.sharedWith(own.id);
      final roots = [
        for (final root in await backend.sharedRoots())
          if (root.owner != null) root,
      ];
      if (!current()) return;

      final weShare = {for (final u in sharedWith) u.id};
      final theyShare = {for (final r in roots) r.owner!.id: r.owner!};
      friends = [for (final u in sharedWith) if (theyShare.containsKey(u.id)) theyShare[u.id]!];
      pending = [for (final u in sharedWith) if (!theyShare.containsKey(u.id)) u];
      invitations = [for (final u in theyShare.values) if (!weShare.contains(u.id)) u];
      error = null;
      notifyListeners();

      final friendRoots = [for (final r in roots) if (weShare.contains(r.owner!.id)) r];
      await _store.keepOnly({for (final r in friendRoots) r.id});
      for (final root in friendRoots) {
        try {
          await _store.refresh(root, stillWanted: current);
        } on DriveAuthRequired {
          rethrow;
        } catch (e) {
          // One friend's problem mustn't hide the others.
          if (current()) error = 'Collections de ${root.owner!.label} : $e';
        }
        if (!current()) return;
      }
    } on DriveAuthRequired {
      if (current()) drive.sessionExpired();
    } catch (e) {
      if (current()) error = '$e';
    }
    if (current()) notifyListeners();
  }

  /// Shares everything with [email]. They become a friend once they share
  /// back; accepting an invitation is the very same action.
  Future<bool> share(String email) => _act(() async {
        var root = await backend.ownRoot();
        if (root == null) {
          await drive.saveNow();
          root = await backend.ownRoot();
        }
        if (root == null) {
          throw DriveException('Vos collections ne sont pas encore enregistrées sur Drive.');
        }
        await backend.share(root.id, email.trim());
      });

  /// Stops sharing with [user]: neither sees the other's collections here
  /// anymore.
  Future<bool> remove(DriveUser user) => _act(() async {
        final root = await backend.ownRoot();
        if (root != null) await backend.unshare(root.id, user.id);
      });

  Future<bool> _act(Future<void> Function() action) async {
    if (busy) return false;
    busy = true;
    error = null;
    notifyListeners();
    var done = false;
    try {
      await action();
      done = true;
      await _running; // it may have read the sharing before this change
      await refresh();
    } on DriveAuthRequired {
      drive.sessionExpired();
      error = 'La connexion Google a expiré. Reconnectez-vous puis réessayez.';
    } catch (e) {
      error = '$e';
    } finally {
      busy = false;
      notifyListeners();
    }
    return done;
  }

  /// See [FriendsStore.loadMedia].
  Future<void> loadMedia(String collectionId) async {
    try {
      await _store.loadMedia(collectionId);
    } on DriveAuthRequired {
      drive.sessionExpired();
    } catch (e) {
      debugPrint('Friend photos: $e');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    drive.removeListener(_onDriveChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
