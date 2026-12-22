import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../db/database.dart';
import '../drive/friends_service.dart';
import '../models/field_schema.dart';
import 'item_edit_screen.dart';

/// Someone else's item. A friend's photos are only downloaded on demand, so
/// this follows the item and shows them as they arrive.
class ReadOnlyItemScreen extends StatefulWidget {
  final Collection collection;
  final Item item;
  const ReadOnlyItemScreen({super.key, required this.collection, required this.item});

  @override
  State<ReadOnlyItemScreen> createState() => _ReadOnlyItemScreenState();
}

class _ReadOnlyItemScreenState extends State<ReadOnlyItemScreen> {
  late final Stream<Item?> _item;
  late Item _latest = widget.item;

  @override
  void initState() {
    super.initState();
    final db = context.read<AppDatabase>();
    _item = (db.select(db.items)..where((t) => t.id.equals(widget.item.id))).watchSingleOrNull();
    context.read<FriendsService>().loadMedia(widget.collection.id);
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Item?>(
      stream: _item,
      builder: (context, snapshot) {
        // Keep showing an item its owner just deleted.
        final item = _latest = snapshot.data ?? _latest;
        return ItemEditScreen(
          // The form reads its item once: rebuild it when the item changes.
          key: ValueKey((item.versionId, item.photosJson.length, item.customValuesJson.length)),
          collection: widget.collection,
          schema: CollectionSchema.decode(widget.collection.schemaJson),
          existing: item,
          readOnly: true,
        );
      },
    );
  }
}
