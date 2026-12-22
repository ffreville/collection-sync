import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../db/database.dart';
import '../sync/repositories.dart';
import '../sync/sync_service.dart';
import '../utils/format.dart';

/// Everything your profiles want but don't have yet, across every
/// universe/collection, for all of them or just one — with a one-tap "je l'ai reçu" and a share action
/// so the list can be sent to family for gift ideas.
class WishlistScreen extends StatefulWidget {
  const WishlistScreen({super.key});

  @override
  State<WishlistScreen> createState() => _WishlistScreenState();
}

class _WishlistScreenState extends State<WishlistScreen> {
  /// Null for all profiles.
  Profile? _profile;

  @override
  Widget build(BuildContext context) {
    final db = context.watch<AppDatabase>();
    final sync = context.watch<SyncService>();
    final repo = ItemRepository(db: db, identity: sync.identity);

    return StreamBuilder<List<Profile>>(
      stream: db.watchProfiles(),
      builder: (context, snapshot) => _build(context, db, repo, snapshot.data ?? const []),
    );
  }

  Widget _build(
    BuildContext context,
    AppDatabase db,
    ItemRepository repo,
    List<Profile> profiles,
  ) {
    final names = {for (final p in profiles) p.id: p.name};
    final showOwner = profiles.length > 1 && _profile == null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Liste de souhaits'),
        actions: [
          StreamBuilder<List<ItemSearchResult>>(
            stream: db.watchWishlist(ownerId: _profile?.id),
            builder: (context, snapshot) {
              final results = snapshot.data ?? const [];
              return IconButton(
                tooltip: 'Partager',
                icon: const Icon(Icons.ios_share),
                onPressed: results.isEmpty
                    ? null
                    : () => _share(results, showOwner ? names : const {}),
              );
            },
          ),
        ],
        bottom: profiles.length < 2
            ? null
            : PreferredSize(
                preferredSize: const Size.fromHeight(52),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    children: [
                      for (final profile in [null, ...profiles])
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(profile?.name ?? 'Tous'),
                            selected: _profile?.id == profile?.id,
                            onSelected: (_) => setState(() => _profile = profile),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
      ),
      body: StreamBuilder<List<ItemSearchResult>>(
        stream: db.watchWishlist(ownerId: _profile?.id),
        builder: (context, snapshot) {
          final results = snapshot.data ?? const [];
          if (results.isEmpty) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  "Aucun souhait pour l'instant.\nMarquez un objet comme "
                  '« Souhaité » depuis une collection pour le voir ici.',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          return ListView.separated(
            itemCount: results.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final result = results[index];
              return ListTile(
                leading: _Thumb(item: result.item),
                title: Text(result.item.name),
                subtitle: Text([
                  if (showOwner) ?names[result.item.ownerId],
                  '${result.universeName} / ${result.collection.name}',
                  if (result.item.estimatedValue != null)
                    formatCurrency(result.item.estimatedValue!),
                ].join(' · ')),
                trailing: OutlinedButton.icon(
                  onPressed: () => repo.markOwned(result.item),
                  icon: const Icon(Icons.check, size: 18),
                  label: const Text('Reçu'),
                ),
              );
            },
          );
        },
      ),
    );
  }

  /// [ownerNames] is empty when the list is one person's.
  Future<void> _share(List<ItemSearchResult> results, Map<String, String> ownerNames) async {
    final title = _profile == null
        ? 'Ma liste de souhaits'
        : 'Liste de souhaits de ${_profile!.name}';
    final byGroup = <String, List<ItemSearchResult>>{};
    for (final result in results) {
      final owner = ownerNames[result.item.ownerId];
      final key = '${owner == null ? '' : '$owner : '}'
          '${result.universeName} / ${result.collection.name}';
      byGroup.putIfAbsent(key, () => []).add(result);
    }

    final buffer = StringBuffer('$title\n');
    for (final entry in byGroup.entries) {
      buffer.writeln('\n${entry.key}');
      for (final result in entry.value) {
        final value = result.item.estimatedValue != null
            ? ' (${formatCurrency(result.item.estimatedValue!)})'
            : '';
        buffer.writeln('- ${result.item.name}$value');
      }
    }

    await SharePlus.instance.share(
      ShareParams(text: buffer.toString(), subject: title),
    );
  }
}

class _Thumb extends StatelessWidget {
  final Item item;
  const _Thumb({required this.item});

  @override
  Widget build(BuildContext context) {
    if (item.photos.isNotEmpty) {
      return CircleAvatar(backgroundImage: MemoryImage(base64Decode(item.photos.first)));
    }
    return const CircleAvatar(child: Icon(Icons.star_border));
  }
}
