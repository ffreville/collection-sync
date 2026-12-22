import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../drive/drive_api.dart';
import '../drive/friends_service.dart';

/// Invite, accept and remove friends — see [FriendsService].
class FriendsScreen extends StatefulWidget {
  const FriendsScreen({super.key});

  @override
  State<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends State<FriendsScreen> {
  final _email = TextEditingController();
  String? _emailError;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final service = context.watch<FriendsService>();
    final theme = Theme.of(context);
    final busy = service.busy;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Amis'),
        actions: [
          IconButton(
            tooltip: 'Actualiser',
            icon: const Icon(Icons.refresh),
            onPressed: busy ? null : service.refresh,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Entre amis, chacun voit toutes les collections et photos de '
            'l’autre, sans pouvoir les modifier.',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _email,
            enabled: !busy,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: 'Adresse du compte Google de votre ami',
              hintText: 'prenom@gmail.com',
              errorText: _emailError,
            ),
            onSubmitted: (_) => _invite(service),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: busy ? null : () => _invite(service),
            icon: const Icon(Icons.person_add_alt_1_outlined),
            label: const Text('Partager mes collections'),
          ),
          if (busy) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
          if (service.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(service.error!, style: TextStyle(color: theme.colorScheme.error)),
            ),
          if (service.invitations.isNotEmpty) ...[
            const _Heading('Partagent avec vous'),
            for (final user in service.invitations)
              _UserTile(
                user: user,
                subtitle: 'Partagez en retour pour devenir amis',
                action: FilledButton.tonal(
                  onPressed: busy ? null : () => _accept(service, user),
                  child: const Text('Accepter'),
                ),
              ),
          ],
          if (service.friends.isNotEmpty) ...[
            const _Heading('Vos amis'),
            for (final user in service.friends)
              _UserTile(
                user: user,
                action: IconButton(
                  tooltip: 'Retirer cet ami',
                  icon: const Icon(Icons.person_remove_outlined),
                  onPressed: busy ? null : () => _remove(service, user, friend: true),
                ),
              ),
          ],
          if (service.pending.isNotEmpty) ...[
            const _Heading('En attente'),
            for (final user in service.pending)
              _UserTile(
                user: user,
                subtitle: 'Voit vos collections, n’a pas encore partagé les siennes',
                action: IconButton(
                  tooltip: 'Arrêter le partage',
                  icon: const Icon(Icons.close),
                  onPressed: busy ? null : () => _remove(service, user, friend: false),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Future<void> _invite(FriendsService service) async {
    final email = _email.text.trim();
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
      setState(() => _emailError = 'Adresse e-mail invalide');
      return;
    }
    setState(() => _emailError = null);
    if (!await service.share(email) || !mounted) return;
    _email.clear();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Collections partagées avec $email, qui reçoit un e-mail.')),
    );
  }

  Future<void> _accept(FriendsService service, DriveUser user) async {
    if (await _confirm(
      title: 'Devenir amis ?',
      text: '${user.label} (${user.email}) verra toutes vos collections et photos.',
      action: 'Accepter',
    )) {
      await service.share(user.email);
    }
  }

  Future<void> _remove(FriendsService service, DriveUser user, {required bool friend}) async {
    if (await _confirm(
      title: friend ? 'Retirer cet ami ?' : 'Arrêter le partage ?',
      text: friend
          ? '${user.label} ne verra plus vos collections, et les siennes '
              'disparaîtront de votre app.'
          : '${user.label} ne verra plus vos collections.',
      action: friend ? 'Retirer' : 'Arrêter',
    )) {
      await service.remove(user);
    }
  }

  Future<bool> _confirm({
    required String title,
    required String text,
    required String action,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Annuler'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(action),
          ),
        ],
      ),
    );
    return confirmed == true;
  }
}

class _Heading extends StatelessWidget {
  final String text;
  const _Heading(this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 24, bottom: 4),
        child: Text(text, style: Theme.of(context).textTheme.titleSmall),
      );
}

class _UserTile extends StatelessWidget {
  final DriveUser user;
  final String? subtitle;
  final Widget action;
  const _UserTile({required this.user, this.subtitle, required this.action});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(
        child: Text(user.label.isEmpty ? '?' : user.label[0].toUpperCase()),
      ),
      title: Text(user.label),
      subtitle: Text([
        if (user.name.isNotEmpty) user.email,
        ?subtitle,
      ].join('\n')),
      trailing: action,
    );
  }
}
