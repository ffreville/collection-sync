import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../db/database.dart';
import '../drive/drive_service.dart';
import '../sync/sync_service.dart';

/// Save to / load from Google Drive, by hand — phase 1 of
/// docs/design-google-drive-storage.md.
class DriveScreen extends StatelessWidget {
  const DriveScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final drive = context.watch<DriveService>();
    final sync = context.watch<SyncService>();
    final auth = drive.auth;
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(title: const Text('Google Drive')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Vos univers, collections et objets sont enregistrés dans un '
            'dossier « CollectionSync » de votre Google Drive : un Google '
            'Sheet par collection, les photos en fichiers à côté. L’app '
            'n’a accès qu’aux fichiers qu’elle a créés.',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 24),
          if (auth.unavailableReason != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.info_outline),
                title: Text(auth.unavailableReason!),
              ),
            )
          else if (!auth.isConnected)
            FilledButton.icon(
              onPressed: drive.busy ? null : drive.connect,
              icon: const Icon(Icons.login),
              label: const Text('Se connecter à Google'),
            )
          else ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.account_circle_outlined),
              title: Text(auth.accountLabel ?? 'Compte Google connecté'),
              subtitle: Text('Profil actif : ${sync.identity.name}'),
              trailing: TextButton(
                onPressed: drive.busy ? null : drive.disconnect,
                child: const Text('Se déconnecter'),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: drive.busy ? null : drive.save,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: const Text('Enregistrer sur Drive'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: drive.busy ? null : drive.load,
              icon: const Icon(Icons.cloud_download_outlined),
              label: const Text('Charger depuis Drive'),
            ),
          ],
          if (drive.statusMessage != null) ...[
            const SizedBox(height: 24),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 12, top: 2),
                  child: drive.busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          drive.lastFailed ? Icons.error_outline : Icons.check_circle_outline,
                          size: 18,
                          color: drive.lastFailed ? theme.colorScheme.error : null,
                        ),
                ),
                Expanded(child: Text(drive.statusMessage!)),
              ],
            ),
          ],
          if (!drive.busy &&
              drive.loadedOwnerId != null &&
              drive.loadedOwnerId != sync.identity.id)
            _SwitchToOwner(ownerId: drive.loadedOwnerId!),
          const SizedBox(height: 32),
          Text(
            'L’enregistrement ne remplace jamais une version plus récente '
            'sur Drive, et le chargement ne remplace jamais une version plus '
            'récente sur cet appareil. La synchronisation automatique et la '
            'résolution des conflits arriveront dans une prochaine étape.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
          ),
        ],
      ),
    );
  }
}

/// After loading another profile's Drive, offers to make it the active one
/// — only the active profile can edit its content and save it back.
class _SwitchToOwner extends StatelessWidget {
  final String ownerId;
  const _SwitchToOwner({required this.ownerId});

  @override
  Widget build(BuildContext context) {
    final db = context.read<AppDatabase>();
    return FutureBuilder<Profile?>(
      future: db.profileById(ownerId),
      builder: (context, snapshot) {
        final profile = snapshot.data;
        if (profile == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Card(
            child: ListTile(
              title: Text('Ces données appartiennent au profil « ${profile.name} ».'),
              subtitle: const Text('Activez-le pour les modifier et les enregistrer.'),
              trailing: TextButton(
                onPressed: () => context.read<SyncService>().switchActiveProfile(profile),
                child: const Text('Activer'),
              ),
            ),
          ),
        );
      },
    );
  }
}
