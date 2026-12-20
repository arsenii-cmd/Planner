import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../cloud.dart';
import '../db.dart';
import '../files.dart';
import '../models.dart';
import '../scan/scan_screen.dart';
import '../theme.dart';
import 'attachments.dart';
import 'note_editor.dart';
import 'trash_screen.dart';

/// «Облако»: folders, files and notes (shown as `<title>.md`) of one folder.
class CloudScreen extends StatefulWidget {
  /// [folder] = the folder being viewed; null = the Cloud root (the tab itself).
  const CloudScreen({super.key, this.folder});
  final Item? folder;

  @override
  State<CloudScreen> createState() => _CloudScreenState();
}

class _CloudScreenState extends State<CloudScreen> {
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
    if (mounted) setState(() => _items = sortEntries(items));
  }

  Future<void> _newFolder() async {
    final name = await _askName(context, 'Новая папка', '');
    if (name == null) return;
    await LocalDb.instance.save(Item(kind: ItemKind.folder, title: name, parent: widget.folder?.id));
  }

  void _newNote() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => NoteEditor(
          note: Item(kind: ItemKind.note, parent: widget.folder?.id),
          isNew: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final folder = widget.folder;
    final body = LayoutBuilder(
      builder: (context, box) {
        final cols = box.maxWidth >= 640 ? 2 : 1;
        const gap = 8.0;
        final w = (box.maxWidth - 24 - gap * (cols - 1)) / cols;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 40),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _HeaderAction(icon: Icons.create_new_folder_outlined, label: 'Новая папка', onTap: _newFolder),
                  _HeaderAction(icon: Icons.note_add_outlined, label: 'Новый .md', onTap: _newNote),
                  _HeaderAction(
                    icon: Icons.upload_file_rounded,
                    label: 'Загрузить файл',
                    onTap: () => pickAndAttach(context, folder?.id),
                  ),
                  _HeaderAction(
                    icon: Icons.document_scanner_outlined,
                    label: 'Сканировать',
                    onTap: () => scanToCloud(context, folder?.id),
                  ),
                  if (folder == null)
                    _HeaderAction(
                      icon: Icons.delete_outline_rounded,
                      label: 'Корзина',
                      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => const TrashScreen(),
                      )),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              if (items == null)
                const SizedBox.shrink()
              else if (items.isEmpty)
                EnterAnimation(child: _EmptyCloud(inFolder: folder != null))
              else
                Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    for (var i = 0; i < items.length; i++)
                      SizedBox(
                        width: w,
                        child: EnterAnimation(
                          key: ValueKey(items[i].id),
                          index: i,
                          child: items[i].kind == ItemKind.folder
                              ? _FolderTile(folder: items[i])
                              : _EntryTile(item: items[i]),
                        ),
                      ),
                  ],
                ),
            ],
          ),
        );
      },
    );
    if (folder == null) return Scaffold(backgroundColor: Colors.transparent, body: body);
    return Scaffold(
      appBar: AppBar(title: Text(entryName(folder))),
      body: body,
    );
  }
}

class _HeaderAction extends StatelessWidget {
  const _HeaderAction({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: Icon(icon, size: 18, color: P.accent),
      label: Text(label, style: const TextStyle(fontSize: 13)),
      backgroundColor: P.mantle,
      side: BorderSide.none,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kRadius)),
      onPressed: onTap,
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

Future<bool?> _confirm(BuildContext context, String title, [String? text]) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: text == null ? null : Text(text),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
      FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Удалить')),
    ],
  ),
);

class _FolderTile extends StatelessWidget {
  const _FolderTile({required this.folder});
  final Item folder;

  bool get _fixed => folder.id == kInboxId;

  Future<void> _menu(BuildContext context) async {
    if (_fixed) return; // «Входящие» is shared by all devices: no rename/delete
    final act = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const _MenuTile(Icons.drive_file_rename_outline_rounded, 'Переименовать', 'rename'),
            const _MenuTile(Icons.delete_outline_rounded, 'Удалить папку', 'del', color: P.red),
          ],
        ),
      ),
    );
    if (!context.mounted || act == null) return;
    if (act == 'rename') {
      final name = await _askName(context, 'Переименовать папку', folder.title);
      if (name != null) await LocalDb.instance.save(folder..title = name);
      return;
    }
    final ok = await _confirm(
      context,
      'Удалить папку «${folder.title}»?',
      'Папка и всё её содержимое переместятся в корзину.',
    );
    if (ok == true && context.mounted) {
      await moveToTrash(ScaffoldMessenger.of(context), [folder.id]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: P.mantle,
      borderRadius: BorderRadius.circular(kRadius),
      child: InkWell(
        borderRadius: BorderRadius.circular(kRadius),
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => CloudScreen(folder: folder))),
        onLongPress: () => _menu(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          child: Row(
            children: [
              Icon(_fixed ? Icons.inbox_rounded : Icons.folder_rounded, color: P.sand, size: 26),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  entryName(folder),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ),
              if (!_fixed)
                IconButton(
                  icon: const Icon(Icons.more_vert_rounded, size: 20, color: P.subtext0),
                  onPressed: () => _menu(context),
                  tooltip: 'Действия',
                )
              else
                const SizedBox(height: 48),
            ],
          ),
        ),
      ),
    );
  }
}

/// A file or a `.md` note.
class _EntryTile extends StatelessWidget {
  const _EntryTile({required this.item});
  final Item item;

  bool get _isNote => item.kind == ItemKind.note;

  Future<void> _open(BuildContext context) async {
    if (_isNote) {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NoteEditor(note: item)));
    } else {
      await openFileItem(context, item);
    }
  }

  Future<void> _menu(BuildContext context) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _MenuTile(Icons.open_in_new_rounded, 'Открыть', 'open'),
              const _MenuTile(Icons.download_rounded, 'Сохранить в Загрузки', 'save'),
              const _MenuTile(Icons.share_rounded, 'Поделиться', 'share'),
              const _MenuTile(Icons.drive_file_rename_outline_rounded, 'Переименовать', 'rename'),
              if (!_isNote && canConvertToPdf(item)) const _MenuTile(Icons.picture_as_pdf_rounded, 'PDF', 'pdf'),
              const _MenuTile(Icons.delete_outline_rounded, 'Удалить', 'del', color: P.red),
            ],
          ),
        ),
      ),
    );
    if (!context.mounted || act == null) return;
    switch (act) {
      case 'open':
        await _open(context);
      case 'save':
        await _run(context, 'Сохраняю…', () => CloudActions.saveToDownloads(item));
      case 'share':
        await _run(context, null, () async {
          await CloudActions.share(item);
          return null;
        });
      case 'pdf':
        await convertFileItem(context, item);
      case 'rename':
        final name = await _askName(context, 'Переименовать', entryName(item));
        if (name == null) return;
        if (_isNote) {
          item.title = stripMd(name);
        } else {
          item.title = name;
          item.meta = {...?item.meta, 'mime': mimeFor(name)};
        }
        await LocalDb.instance.save(item);
      case 'del':
        if (await _confirm(context, 'Удалить «${entryName(item)}»?') == true && context.mounted) {
          await moveToTrash(ScaffoldMessenger.of(context), [item.id]);
        }
    }
  }

  /// Runs [job]; shows its returned text (or the error) in a SnackBar.
  Future<void> _run(BuildContext context, String? busy, Future<String?> Function() job) async {
    final messenger = ScaffoldMessenger.of(context);
    void say(String t) => messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(t)));
    if (busy != null) say(busy);
    try {
      final done = await job();
      if (done != null) say(done);
    } on FileException catch (e) {
      say(e.message);
    } catch (e) {
      say('Не получилось: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = entryName(item);
    final when = DateFormat('d MMM, HH:mm', 'ru_RU').format(DateTime.fromMillisecondsSinceEpoch(item.updatedAt));
    return Material(
      color: P.mantle,
      borderRadius: BorderRadius.circular(kRadius),
      child: InkWell(
        borderRadius: BorderRadius.circular(kRadius),
        onTap: () => _open(context),
        onLongPress: () => _menu(context),
        child: Padding(
          padding: const EdgeInsets.only(left: 14, top: 4, bottom: 4),
          child: Row(
            children: [
              Icon(_isNote ? Icons.article_rounded : fileIcon(name), color: P.accent, size: 24),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            '${formatSize(entrySize(item))} · $when',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11, color: P.subtext1),
                          ),
                        ),
                        if (!_isNote && !item.uploaded) ...[
                          const SizedBox(width: 8),
                          const Icon(Icons.cloud_upload_outlined, size: 12, color: P.subtext1),
                          const Text(' не загружен', style: TextStyle(fontSize: 11, color: P.subtext1)),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.more_vert_rounded, size: 20, color: P.subtext0),
                onPressed: () => _menu(context),
                tooltip: 'Действия',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MenuTile extends StatelessWidget {
  const _MenuTile(this.icon, this.label, this.value, {this.color});
  final IconData icon;
  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: Icon(icon, color: color),
    title: Text(label),
    onTap: () => Navigator.pop(context, value),
  );
}

class _EmptyCloud extends StatelessWidget {
  const _EmptyCloud({this.inFolder = false});
  final bool inFolder;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 80),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.cloud_queue_rounded, size: 56, color: P.surface2),
            const SizedBox(height: 10),
            Text(
              inFolder ? 'В папке пусто' : 'В облаке пока пусто',
              style: const TextStyle(color: P.subtext1, fontSize: 16),
            ),
            const SizedBox(height: 2),
            if (!inFolder)
              const Text('Файлы и заметки появятся и на ноуте', style: TextStyle(color: P.subtext1, fontSize: 12)),
          ],
        ),
      ),
    );
  }
}
