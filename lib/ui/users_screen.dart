import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../db/database.dart';
import '../drive/drive_service.dart';
import '../sync/repositories.dart';
import '../sync/sync_service.dart';
import 'conflict_resolution_screen.dart';
import 'drive_screen.dart';
import 'global_search_screen.dart';
import 'peers_screen.dart';
import 'review_changes_screen.dart';
import 'universes_screen.dart';
import 'wishlist_screen.dart';

class UsersScreen extends StatelessWidget {
  const UsersScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final db = context.watch<AppDatabase>();
    final sync = context.watch<SyncService>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Utilisateurs'),
        actions: [
          IconButton(
            tooltip: 'Liste de souhaits',
            icon: const Icon(Icons.star_border),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const WishlistScreen()),
            ),
          ),
          IconButton(
            tooltip: 'Rechercher un objet',
            icon: const Icon(Icons.search),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const GlobalSearchScreen()),
            ),
          ),
          if (sync.pendingChanges.isNotEmpty)
            IconButton(
              tooltip: '${sync.pendingChanges.length} modification(s) proposée(s)',
              icon: Badge(
                label: Text('${sync.pendingChanges.length}'),
                child: const Icon(Icons.playlist_add_check_outlined),
              ),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ReviewChangesScreen()),
              ),
            ),
          if (sync.totalConflicts > 0)
            IconButton(
              tooltip: '${sync.totalConflicts} conflit(s) à résoudre',
              icon: Badge(
                label: Text('${sync.totalConflicts}'),
                child: const Icon(Icons.warning_amber_rounded),
              ),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ConflictResolutionScreen()),
              ),
            ),
          const _DriveStatusButton(),
          IconButton(
            tooltip: kLegacySyncEnabled
                ? 'Synchroniser'
                : 'Synchronisation désactivée pendant sa refonte',
            icon: const Icon(Icons.sync),
            onPressed: kLegacySyncEnabled
                ? () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const PeersScreen()),
                    )
                : null,
          ),
        ],
      ),
      body: StreamBuilder<List<KnownUser>>(
        stream: db.watchKnownUsers(),
        builder: (context, knownSnapshot) {
          final knownUsers = knownSnapshot.data ?? const [];
          return StreamBuilder<List<Profile>>(
            stream: db.watchProfiles(),
            builder: (context, profileSnapshot) {
              final profiles = profileSnapshot.data ?? const [];
              return ListView(
                children: [
                  const _SectionLabel('Vos profils'),
                  for (final profile in profiles)
                    _ProfileTile(profile: profile, sync: sync),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: OutlinedButton.icon(
                      onPressed: () => _addProfile(context, db),
                      icon: const Icon(Icons.person_add_alt_1_outlined),
                      label: const Text('Ajouter un profil'),
                    ),
                  ),
                  if (knownUsers.isNotEmpty) const _SectionLabel('Synchronisé avec vous'),
                  for (final user in knownUsers)
                    ListTile(
                      leading: CircleAvatar(
                        child: Text(user.name.isEmpty ? '?' : user.name[0].toUpperCase()),
                      ),
                      title: Text(user.name),
                      subtitle: kLegacySyncEnabled
                          ? Text(sync.isOnline(user.id) ? 'En ligne' : 'Hors ligne')
                          : null,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Chip(label: Text('Lecture seule')),
                          IconButton(
                            tooltip: 'Oublier ce profil',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => _forgetUser(context, db, user),
                          ),
                        ],
                      ),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => UniversesScreen(
                            ownerId: user.id,
                            ownerName: user.name,
                            isMine: false,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: OutlinedButton.icon(
                      onPressed: kLegacySyncEnabled
                          ? () => Navigator.of(context).push(
                                MaterialPageRoute(builder: (_) => const PeersScreen()),
                              )
                          : null,
                      icon: const Icon(Icons.sync),
                      label: const Text('Synchroniser un nouvel appareil'),
                    ),
                  ),
                  if (!kLegacySyncEnabled)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: Text(
                        'La synchronisation entre appareils est désactivée '
                        'pendant sa refonte autour de Google Drive.',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context).colorScheme.outline,
                            ),
                      ),
                    ),
                  const SizedBox(height: 24),
                ],
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _forgetUser(BuildContext context, AppDatabase db, KnownUser user) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Oublier ce profil ?'),
        content: Text(
          "${user.name} et tout ce qu'il vous a partagé (univers, collections, "
          "objets) seront retirés de cet appareil. Vous pourrez de nouveau "
          'synchroniser avec lui plus tard si besoin.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Annuler'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Oublier'),
          ),
        ],
      ),
    );
    if (confirmed == true) await db.forgetKnownUser(user.id);
  }

  Future<void> _addProfile(BuildContext context, AppDatabase db) async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Nouveau profil'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Ex. Camille'),
          onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Créer'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    await ProfileRepository(db: db).create(name: name);
  }
}

class _ProfileTile extends StatelessWidget {
  final Profile profile;
  final SyncService sync;
  const _ProfileTile({required this.profile, required this.sync});

  @override
  Widget build(BuildContext context) {
    final isActive = profile.id == sync.identity.id;
    return ListTile(
      leading: CircleAvatar(
        backgroundColor:
            isActive ? Theme.of(context).colorScheme.primary : null,
        child: Text(
          profile.name.isEmpty ? '?' : profile.name[0].toUpperCase(),
          style: isActive
              ? TextStyle(color: Theme.of(context).colorScheme.onPrimary)
              : null,
        ),
      ),
      title: Text(profile.name),
      subtitle: Text(isActive ? 'Actif sur cet appareil' : 'Accès complet'),
      trailing: isActive
          ? const Chip(label: Text('Actif'))
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: () => sync.switchActiveProfile(profile),
                  child: const Text('Activer'),
                ),
                IconButton(
                  tooltip: 'Supprimer ce profil',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _deleteProfile(context),
                ),
              ],
            ),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => UniversesScreen(
            ownerId: profile.id,
            ownerName: profile.name,
            isMine: isActive,
          ),
        ),
      ),
    );
  }

  /// Only empty, inactive profiles — see [AppDatabase.deleteEmptyProfile].
  Future<void> _deleteProfile(BuildContext context) async {
    final db = context.read<AppDatabase>();
    if (await db.profileHasContent(profile.id)) {
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Profil non vide'),
          content: Text(
            '${profile.name} possède encore des univers, collections ou objets. '
            'Supprimez-les d’abord pour pouvoir supprimer ce profil.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Supprimer ce profil ?'),
        content: Text('Le profil ${profile.name}, vide, sera retiré de cet appareil.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Annuler'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Supprimer'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await db.deleteEmptyProfile(profile.id);
    // Stop advertising it to other devices.
    await sync.refreshBroadcast();
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        text.toUpperCase(),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.outline,
              fontWeight: FontWeight.bold,
              letterSpacing: 0.5,
            ),
      ),
    );
  }
}

/// Google Drive save status at a glance; opens the Drive screen.
class _DriveStatusButton extends StatelessWidget {
  const _DriveStatusButton();

  @override
  Widget build(BuildContext context) {
    final drive = context.watch<DriveService>();
    final error = Theme.of(context).colorScheme.error;
    final (icon, tooltip, color) = switch (drive.saveState) {
      SaveState.saved => (Icons.cloud_done_outlined, 'Enregistré sur Google Drive', null),
      SaveState.saving => (Icons.cloud_upload_outlined, 'Enregistrement...', null),
      SaveState.failed => (Icons.cloud_off_outlined, 'Échec de l’enregistrement', error),
      SaveState.needsReconnect => (Icons.cloud_off_outlined, 'Reconnexion à Google requise', error),
    };
    return IconButton(
      tooltip: tooltip,
      icon: Icon(icon, color: color),
      onPressed: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const DriveScreen()),
      ),
    );
  }
}
