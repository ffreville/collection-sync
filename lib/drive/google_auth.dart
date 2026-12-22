import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';

/// What the app asks for — see docs/design-google-drive-storage.md:
///  - `drive.file`: create and edit its own files, and share them;
///  - `drive.readonly`: read the collections friends share. Google has no
///    narrower scope for reading a folder someone else shared, so this one
///    covers the whole Drive; the app only ever queries CollectionSync files.
const List<String> kDriveScopes = [
  'https://www.googleapis.com/auth/drive.file',
  'https://www.googleapis.com/auth/drive.readonly',
];

/// OAuth client ID, passed at build time:
/// `--dart-define=GOOGLE_CLIENT_ID=<id>.apps.googleusercontent.com`.
/// Required on the web. On iOS/Android the platform configuration files can
/// provide it instead (see the google_sign_in package docs).
const String kGoogleClientId = String.fromEnvironment('GOOGLE_CLIENT_ID');

/// Thrown when a Drive call needs the user to (re)authorize the app — no
/// token yet, or the web token expired after its hour.
class DriveAuthRequired implements Exception {
  @override
  String toString() => 'Connexion à Google requise.';
}

/// Holds the Google access token used for Drive and Sheets calls.
///
/// One flow on every platform: [connect], called from a button tap, asks
/// for the [kDriveScopes] authorization (on mobile, it signs the user in
/// first). The web never refreshes a token silently, so after about an hour
/// [accessToken] throws [DriveAuthRequired] and the UI offers [connect]
/// again.
class GoogleAuthService extends ChangeNotifier {
  GoogleAuthService();

  bool _initialized = false;
  String? _initError;
  GoogleSignInAccount? _account;
  String? _token;

  /// Name and email of the connected account, read from the Drive API by
  /// the caller once connected (the web flow doesn't give them directly).
  String? accountLabel;

  /// Whether a client ID is available. Without one the web can't sign in at
  /// all; mobile may still work from its platform configuration files.
  bool get isConfigured => !kIsWeb || kGoogleClientId.isNotEmpty;

  bool get isConnected => _token != null;

  /// Why sign-in can't be used, if it can't — shown on the Drive screen.
  String? get unavailableReason {
    if (!isConfigured) {
      return "La connexion Google n'est pas configurée pour cette version "
          "(GOOGLE_CLIENT_ID manquant au build).";
    }
    return _initError;
  }

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    _initialized = true;
    try {
      await GoogleSignIn.instance.initialize(
        clientId: kGoogleClientId.isEmpty ? null : kGoogleClientId,
      );
    } catch (e) {
      _initError = "Connexion Google indisponible : $e";
      notifyListeners();
      rethrow;
    }
  }

  /// Reconnects without any prompt when the platform allows it (mobile,
  /// after a previous sign-in). Returns whether a token is now available.
  /// The web always needs [connect] from a button.
  Future<bool> trySilent() async {
    if (!isConfigured) return false;
    try {
      await _ensureInitialized();
      final signIn = GoogleSignIn.instance;
      if (!signIn.supportsAuthenticate()) return false;
      _account = await signIn.attemptLightweightAuthentication();
      if (_account == null) return false;
      await accessToken();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Asks for the Drive authorization. Must be called from a user gesture:
  /// on the web it opens Google's popup.
  Future<void> connect() async {
    await _ensureInitialized();
    final signIn = GoogleSignIn.instance;
    GoogleSignInAuthorizationClient client;
    if (signIn.supportsAuthenticate()) {
      _account ??= await signIn.authenticate(scopeHint: kDriveScopes);
      client = _account!.authorizationClient;
    } else {
      client = signIn.authorizationClient;
    }
    final authorization = await client.authorizeScopes(kDriveScopes);
    _token = authorization.accessToken;
    notifyListeners();
  }

  /// The current access token, or [DriveAuthRequired] when the user must
  /// go through [connect] (again).
  Future<String> accessToken() async {
    final token = _token;
    if (token != null) return token;
    // On mobile a previous authorization can usually be renewed silently.
    if (_account != null) {
      final authorization =
          await _account!.authorizationClient.authorizationForScopes(kDriveScopes);
      if (authorization != null) {
        _token = authorization.accessToken;
        notifyListeners();
        return authorization.accessToken;
      }
    }
    throw DriveAuthRequired();
  }

  /// Drops a token Google rejected (expired or revoked), so the next call
  /// goes through [accessToken]'s renewal or asks for [connect].
  Future<void> invalidateToken() async {
    final token = _token;
    if (token == null) return;
    _token = null;
    notifyListeners();
    final client = _account?.authorizationClient ?? GoogleSignIn.instance.authorizationClient;
    try {
      await client.clearAuthorizationToken(accessToken: token);
    } catch (_) {
      // Best effort: the token is dropped locally either way.
    }
  }

  Future<void> disconnect() async {
    await invalidateToken();
    _account = null;
    accountLabel = null;
    if (_initialized) {
      try {
        await GoogleSignIn.instance.signOut();
      } catch (_) {}
    }
    notifyListeners();
  }
}
