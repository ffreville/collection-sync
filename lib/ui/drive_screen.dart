import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../drive/drive_service.dart';

/// The connected Google account and the state of the automatic save — see
/// docs/design-google-drive-storage.md.
class DriveScreen extends StatelessWidget {
  const DriveScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final drive = context.watch<DriveService>();
    final theme = Theme.of(context);
    final busy = drive.saveState == SaveState.saving;

    final (icon, status) = switch (drive.saveState) {
      SaveState.saved => (Icons.cloud_done_outlined, 'Tout est enregistré sur Google Drive.'),
      SaveState.saving => (Icons.cloud_upload_outlined, 'Enregistrement en cours...'),
      SaveState.failed => (Icons.cloud_off_outlined, 'Le dernier enregistrement a échoué.'),
      SaveState.needsReconnect => (Icons.cloud_off_outlined, 'Reconnexion à Google requise.'),
    };
    final failing =
        drive.saveState == SaveState.failed || drive.saveState == SaveState.needsReconnect;

    return Scaffold(
      appBar: AppBar(title: const Text('Google Drive')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.account_circle_outlined),
            title: Text(drive.auth.accountLabel ?? 'Compte Google connecté'),
            subtitle: const Text('Dossier « CollectionSync » de votre Drive'),
          ),
          const Divider(),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(icon, color: failing ? theme.colorScheme.error : null),
            title: Text(status),
            subtitle: drive.message == null ? null : Text(drive.message!),
          ),
          const SizedBox(height: 8),
          if (drive.saveState == SaveState.needsReconnect)
            FilledButton.icon(
              onPressed: drive.connect,
              icon: const Icon(Icons.login),
              label: const Text('Se reconnecter à Google'),
            )
          else if (drive.saveState == SaveState.failed)
            FilledButton.icon(
              onPressed: drive.saveNow,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: const Text('Réessayer'),
            ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: busy || failing ? null : drive.refresh,
            icon: const Icon(Icons.refresh),
            label: const Text('Actualiser depuis Drive'),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: busy ? null : () => _disconnect(context, drive),
            icon: const Icon(Icons.logout),
            label: const Text('Se déconnecter'),
          ),
          const SizedBox(height: 24),
          Text(
            'Chaque modification est enregistrée sur Drive quelques instants '
            'après. « Actualiser » récupère les modifications faites sur un '
            'autre appareil. Si un élément a été modifié des deux côtés, '
            'l’app vous demande quelle version garder.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
          ),
        ],
      ),
    );
  }

  Future<void> _disconnect(BuildContext context, DriveService drive) async {
    final pending = drive.saveState != SaveState.saved;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Se déconnecter ?'),
        content: Text(pending
            ? 'Des modifications ne sont pas encore enregistrées sur Drive : '
                'elles seront perdues.'
            : 'Vos données restent dans votre Google Drive.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Annuler'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Se déconnecter'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await drive.disconnect();
  }
}
