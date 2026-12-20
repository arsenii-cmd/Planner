import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../cloud.dart';
import '../db.dart';
import '../files.dart';
import '../models.dart';
import '../theme.dart';

Future<void> moveToTrash(ScaffoldMessengerState messenger, Iterable<String> ids, {List<Item> save = const []}) async {
  final entries = ids.toSet();
  final stamp = await LocalDb.instance.saveAll(save, trashIds: entries);
  if (entries.isEmpty || !messenger.mounted) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: const Text('Перемещено в корзину'),
      action: SnackBarAction(label: 'Отменить', onPressed: () => LocalDb.instance.restore(entries, stamp: stamp)),
    ));
}

class TrashScreen extends StatefulWidget {
  const TrashScreen({super.key});

  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends State<TrashScreen> {
  List<(Item, int)>? _items;

  @override
  void initState() {
    super.initState();
    LocalDb.instance.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    LocalDb.instance.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final items = await LocalDb.instance.trashContents();
    if (mounted) setState(() => _items = items);
  }

  String _name(Item item) {
    if (!calendarKinds.contains(item.kind)) return entryName(item);
    final date = item.date;
    if (date == null) return item.displayTitle;
    final day = DateFormat('d MMM yyyy', 'ru_RU').format(parseDateKey(date));
    final time = item.startTime;
    return '${item.displayTitle} · $day${time == null ? '' : ' $time'}';
  }

  Future<void> _purge([Item? item]) async {
    final action = item == null ? 'Очистить корзину' : 'Удалить навсегда';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(item == null ? '$action?' : 'Удалить «${_name(item)}» навсегда?'),
        content: const Text('Восстановить удалённое будет невозможно.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
        ],
      ),
    );
    if (confirmed == true) {
      await FileService.instance.dropLocal(await LocalDb.instance.purgeTrash(id: item?.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Корзина'),
        actions: [
          IconButton(
            tooltip: 'Очистить корзину',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: items != null && items.isNotEmpty ? () => _purge() : null,
          ),
        ],
      ),
      body: items == null
          ? const Center(child: CircularProgressIndicator())
          : items.isEmpty
              ? const Center(child: Text('Корзина пуста'))
              : ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (context, index) {
                    final (item, depth) = items[index];
                    final icon = switch (item.kind) {
                      ItemKind.event => Icons.event_outlined,
                      ItemKind.task => Icons.task_alt_rounded,
                      ItemKind.note => Icons.article_rounded,
                      ItemKind.file => Icons.insert_drive_file_outlined,
                      ItemKind.folder => Icons.folder_rounded,
                    };
                    final when = item.trashed == 0 ? null : DateFormat('d MMM, HH:mm', 'ru_RU')
                        .format(DateTime.fromMillisecondsSinceEpoch(item.trashed));
                    return Padding(
                      padding: EdgeInsets.only(left: 14.0 * depth.clamp(0, 5)),
                      child: ListTile(
                        leading: Icon(icon, color: P.accent),
                        title: Text(_name(item)),
                        subtitle: when == null ? null : Text(when),
                        trailing: item.trashed == 0 ? null : PopupMenuButton<String>(
                          tooltip: 'Действия',
                          onSelected: (action) async {
                            if (action == 'restore') {
                              await LocalDb.instance.restore([item.id]);
                            } else {
                              await _purge(item);
                            }
                          },
                          itemBuilder: (context) => const [
                            PopupMenuItem(value: 'restore', child: Text('Восстановить')),
                            PopupMenuItem(value: 'purge', child: Text('Удалить навсегда')),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}
