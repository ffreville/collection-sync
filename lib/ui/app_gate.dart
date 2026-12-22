import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../drive/drive_service.dart';
import '../sync/sync_service.dart';
import 'onboarding_screen.dart';
import 'users_screen.dart';

/// The app's root: nothing is usable before signing in to Google and loading
/// the data from Drive — see docs/design-google-drive-storage.md.
class AppGate extends StatelessWidget {
  const AppGate({super.key});

  @override
  Widget build(BuildContext context) {
    final drive = context.watch<DriveService>();
    final sync = context.watch<SyncService>();
    return switch (drive.state) {
      DriveState.unconfigured => _Message(
          text: drive.auth.unavailableReason ?? 'Connexion Google indisponible.',
        ),
      DriveState.signedOut || DriveState.connecting => const _SignIn(),
      DriveState.loading => const _Message(
          text: 'Chargement de vos collections depuis Google Drive...',
          busy: true,
        ),
      DriveState.loadFailed => _Message(
          text: 'Impossible de charger vos données depuis Google Drive.\n'
              '${drive.message ?? ''}',
          actions: [
            FilledButton(onPressed: drive.retryLoad, child: const Text('Réessayer')),
            TextButton(onPressed: drive.disconnect, child: const Text('Changer de compte')),
          ],
        ),
      DriveState.ready =>
        sync.identity.isOnboarded ? const UsersScreen() : const OnboardingScreen(),
    };
  }
}

class _SignIn extends StatelessWidget {
  const _SignIn();

  @override
  Widget build(BuildContext context) {
    final drive = context.watch<DriveService>();
    final theme = Theme.of(context);
    final connecting = drive.state == DriveState.connecting;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const _Logo(),
              const SizedBox(height: 20),
              Text('CollectionSync', style: theme.textTheme.headlineMedium),
              const SizedBox(height: 10),
              Text(
                'Gérez vos collections. Elles sont enregistrées dans votre Google '
                'Drive, dans un dossier « CollectionSync », et vous les retrouvez '
                'sur tous vos appareils.',
                style: theme.textTheme.bodyMedium,
              ),
              const Spacer(),
              if (drive.message != null) ...[
                Text(drive.message!, style: TextStyle(color: theme.colorScheme.error)),
                const SizedBox(height: 12),
              ],
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: connecting ? null : drive.connect,
                  icon: connecting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.login),
                  label: const Text('Se connecter avec Google'),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'L’app ne modifie que les fichiers qu’elle crée. Elle demande aussi '
                'à lire votre Drive, pour afficher les collections de vos amis.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Message extends StatelessWidget {
  final String text;
  final bool busy;
  final List<Widget> actions;
  const _Message({required this.text, this.busy = false, this.actions = const []});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _Logo(),
              const SizedBox(height: 24),
              if (busy) ...[
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
              ],
              Text(text, textAlign: TextAlign.center),
              if (actions.isNotEmpty) ...[
                const SizedBox(height: 16),
                Wrap(spacing: 8, children: actions),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 64,
      height: 64,
      decoration: BoxDecoration(
        color: scheme.primary,
        borderRadius: BorderRadius.circular(20),
      ),
      alignment: Alignment.center,
      child: Text(
        'CS',
        style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: scheme.onPrimary,
              fontWeight: FontWeight.w800,
            ),
      ),
    );
  }
}
