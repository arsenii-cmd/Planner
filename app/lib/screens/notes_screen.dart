import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../db.dart';
import '../models.dart';
import '../theme.dart';
import 'attachments.dart';
import 'edit_screen.dart';

class NotesScreen extends StatefulWidget {
  /// [folder] = the folder being viewed; null = the notes root (the tab itself).
  const NotesScreen({super.key, this.folder});
  final Item? folder;

  @override
  State<NotesScreen> createState() => _NotesScreenState();
}

class _NotesScreenState extends State<NotesScreen> {
  List<Item>? _items;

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
    final items = await LocalDb.instance.folderContents(widget.folder?.id);
    if (mounted) setState(() => _items = items);
  }

  Future<void> _newFolder() async {
    final name = await _askName(context, 'Новая папка', '');
    if (name == null) return;
    await LocalDb.instance.save(Item(kind: ItemKind.folder, title: name, parent: widget.folder?.id));
  }

  Future<void> _addMenu() async {
    final act = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.create_new_folder_rounded),
            title: const Text('Новая папка'),
            onTap: () => Navigator.pop(context, 'folder'),
          ),
          ListTile(
            leading: const Icon(Icons.attach_file_rounded),
            title: const Text('Прикрепить файл'),
            onTap: () => Navigator.pop(context, 'file'),
          ),
        ]),
      ),
    );
    if (!mounted) return;
    if (act == 'folder') await _newFolder();
    if (act == 'file') {
      // ignore: use_build_context_synchronously
      await pickAndAttach(context, widget.folder?.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final folder = widget.folder;
    final body = Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
        FloatingActionButton.small(
          heroTag: 'notes-add-more-${folder?.id}',
          onPressed: _addMenu,
          tooltip: 'Папка или файл',
          backgroundColor: P.surface1,
          foregroundColor: P.accent,
          child: const Icon(Icons.create_new_folder_outlined),
        ),
        const SizedBox(height: 12),
        OpenContainer(
          transitionDuration: const Duration(milliseconds: 420),
          openColor: P.base,
          closedColor: P.accent,
          middleColor: P.mantle,
          closedElevation: 2,
          closedShape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          closedBuilder: (context, open) => SizedBox(
            width: 56,
            height: 56,
            child: InkWell(onTap: open, child: const Icon(Icons.add_rounded, size: 30, color: P.base)),
          ),
          openBuilder: (context, _) =>
              EditScreen(item: Item(kind: ItemKind.note, parent: folder?.id), isNew: true),
        ),
      ]),
      body: items == null
          ? const SizedBox.shrink()
          : items.isEmpty
              ? EnterAnimation(child: _EmptyNotes(inFolder: folder != null))
              : _NotesList(items: items),
    );
    if (folder == null) return body;
    return Scaffold(
      appBar: AppBar(title: Text(folder.title.isEmpty ? 'Папка' : folder.title)),
      body: body,
    );
  }
}

Future<String?> _askName(BuildContext context, String title, String initial) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: const InputDecoration(hintText: 'Название'),
        onSubmitted: (v) => Navigator.pop(context, v.trim().isEmpty ? null : v.trim()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(
          onPressed: () => Navigator.pop(context, c.text.trim().isEmpty ? null : c.text.trim()),
          child: const Text('Готово'),
        ),
      ],
    ),
  );
}

/// Folders and files as rows on top, then the notes in the staggered grid.
class _NotesList extends StatelessWidget {
  const _NotesList({required this.items});
  final List<Item> items;

  @override
  Widget build(BuildContext context) {
    final folders = items.where((i) => i.kind == ItemKind.folder).toList();
    final files = items.where((i) => i.kind == ItemKind.file).toList();
    final notes = items.where((i) => i.kind == ItemKind.note).toList();
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 160),
      child: Column(children: [
        for (final f in folders)
          Padding(padding: const EdgeInsets.only(bottom: 8), child: _FolderTile(folder: f)),
        for (final f in files) Padding(padding: const EdgeInsets.only(bottom: 8), child: FileTile(file: f, card: true)),
        if (notes.isNotEmpty) _NotesGrid(notes: notes, padded: false),
      ]),
    );
  }
}

class _FolderTile extends StatelessWidget {
  const _FolderTile({required this.folder});
  final Item folder;

  Future<void> _menu(BuildContext context) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.drive_file_rename_outline_rounded),
            title: const Text('Переименовать'),
            onTap: () => Navigator.pop(context, 'rename'),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline_rounded, color: P.red),
            title: const Text('Удалить папку'),
            onTap: () => Navigator.pop(context, 'del'),
          ),
        ]),
      ),
    );
    if (!context.mounted || act == null) return;
    if (act == 'rename') {
      final name = await _askName(context, 'Переименовать папку', folder.title);
      if (name != null) await LocalDb.instance.save(folder..title = name);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Удалить папку «${folder.title}»?'),
        content: const Text('Вместе с ней удалятся все заметки, файлы и папки внутри.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok == true) await LocalDb.instance.remove(folder); // cascades to children
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: P.mantle,
      borderRadius: BorderRadius.circular(kRadius),
      child: InkWell(
        borderRadius: BorderRadius.circular(kRadius),
        onTap: () => Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (_) => NotesScreen(folder: folder))),
        onLongPress: () => _menu(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          child: Row(children: [
            const Icon(Icons.folder_rounded, color: P.sand, size: 26),
            const SizedBox(width: 12),
            Expanded(
              child: Text(folder.title.isEmpty ? 'Папка' : folder.title,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ),
            IconButton(
              icon: const Icon(Icons.more_vert_rounded, size: 20, color: P.subtext0),
              onPressed: () => _menu(context),
              tooltip: 'Действия',
            ),
          ]),
        ),
      ),
    );
  }
}

/// Two-column staggered layout: each note goes into the currently shorter column.
class _NotesGrid extends StatelessWidget {
  const _NotesGrid({required this.notes, this.padded = true});
  final List<Item> notes;
  final bool padded;

  @override
  Widget build(BuildContext context) {
    final columns = [<Widget>[], <Widget>[]];
    final heights = [0.0, 0.0];
    for (var i = 0; i < notes.length; i++) {
      final n = notes[i];
      // Rough height estimate is enough to keep the columns balanced.
      final h = 70.0 + (n.body.length.clamp(0, 220) / 2.2) + (n.title.isEmpty ? 0 : 22);
      final c = heights[0] <= heights[1] ? 0 : 1;
      heights[c] += h;
      columns[c].add(EnterAnimation(key: ValueKey(n.id), index: i, child: _NoteCard(note: n)));
    }
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(child: Column(children: columns[0])),
      const SizedBox(width: 10),
      Expanded(child: Column(children: columns[1])),
    ]);
  }
}

class _NoteCard extends StatelessWidget {
  const _NoteCard({required this.note});
  final Item note;

  @override
  Widget build(BuildContext context) {
    final fromLaptop = note.device == 'laptop';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: OpenContainer(
        transitionDuration: const Duration(milliseconds: 420),
        closedColor: P.mantle,
        openColor: P.base,
        middleColor: P.mantle,
        closedElevation: 0,
        closedShape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kRadius)),
        closedBuilder: (context, open) => InkWell(
          onTap: open,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (note.title.isNotEmpty)
                Text(note.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, height: 1.25)),
              if (note.body.isNotEmpty) ...[
                if (note.title.isNotEmpty) const SizedBox(height: 6),
                Text(
                  note.body,
                  maxLines: 8,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: P.subtext0, fontSize: 13, height: 1.35),
                ),
              ],
              const SizedBox(height: 10),
              Row(children: [
                Icon(fromLaptop ? Icons.laptop_rounded : Icons.smartphone_rounded, size: 13, color: P.subtext1),
                const SizedBox(width: 5),
                Text(
                  DateFormat('d MMM, HH:mm', 'ru_RU').format(DateTime.fromMillisecondsSinceEpoch(note.updatedAt)),
                  style: const TextStyle(fontSize: 11, color: P.subtext1),
                ),
              ]),
            ]),
          ),
        ),
        openBuilder: (context, _) => EditScreen(item: note),
      ),
    );
  }
}

class _EmptyNotes extends StatelessWidget {
  const _EmptyNotes({this.inFolder = false});
  final bool inFolder;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.edit_note_rounded, size: 56, color: P.surface2),
        const SizedBox(height: 10),
        Text(inFolder ? 'В папке пусто' : 'Заметок пока нет',
            style: const TextStyle(color: P.subtext1, fontSize: 16)),
        const SizedBox(height: 2),
        if (!inFolder) const Text('Они появятся и на ноуте', style: TextStyle(color: P.subtext1, fontSize: 12)),
      ]),
    );
  }
}
