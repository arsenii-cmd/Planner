import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../db.dart';
import '../files.dart';
import '../models.dart';
import '../theme.dart';

void _toast(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

IconData fileIcon(String name) => switch (fileExt(name)) {
      'pdf' => Icons.picture_as_pdf_rounded,
      'doc' || 'docx' || 'odt' || 'rtf' || 'txt' => Icons.description_rounded,
      'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' => Icons.image_rounded,
      'xls' || 'xlsx' => Icons.table_chart_rounded,
      'mp3' || 'wav' || 'ogg' => Icons.audiotrack_rounded,
      'mp4' || 'mkv' || 'webm' => Icons.movie_rounded,
      'zip' || 'rar' || '7z' => Icons.folder_zip_rounded,
      _ => Icons.insert_drive_file_rounded,
    };

/// Lets the user pick a file and stores it under [parent]. Shows errors itself.
Future<void> pickAndAttach(BuildContext context, String? parent) async {
  try {
    final picked = await FilePicker.pickFile();
    if (picked == null || picked.path == null) return;
    await FileService.instance.addFromPath(picked.path!, picked.name, parent);
  } on FileException catch (e) {
    if (context.mounted) _toast(context, e.message);
  } catch (e) {
    if (context.mounted) _toast(context, 'Не удалось прикрепить файл: $e');
  }
}

Future<void> openFileItem(BuildContext context, Item f) async {
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(content: Text('Открываю…'), duration: Duration(seconds: 2)));
  try {
    await FileService.instance.open(f);
  } on FileException catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(e.message)));
  } catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Не удалось открыть: $e')));
  }
}

Future<void> _convert(BuildContext context, Item f) async {
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(
      duration: Duration(minutes: 3),
      content: Row(children: [
        SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
        SizedBox(width: 14),
        Text('Перевожу в PDF…'),
      ]),
    ));
  try {
    final pdf = await FileService.instance.convertToPdf(f);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Готово: ${pdf.title}')));
  } on FileException catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(e.message)));
  } catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Не удалось перевести: $e')));
  }
}

/// «PDF» action for the Cloud menu.
Future<void> convertFileItem(BuildContext context, Item f) => _convert(context, f);

Future<void> deleteFileItem(Item f) async {
  await LocalDb.instance.remove(f);
  await FileService.instance.dropLocal(f);
}

/// One file row: icon by type, name, size. Tap opens, long-press / menu = actions.
class FileTile extends StatelessWidget {
  const FileTile({super.key, required this.file, this.card = false});
  final Item file;
  final bool card; // standalone (notes screen) vs inside a section

  Future<void> _menu(BuildContext context) async {
    final act = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.open_in_new_rounded),
            title: const Text('Открыть'),
            onTap: () => Navigator.pop(context, 'open'),
          ),
          if (canConvertToPdf(file))
            ListTile(
              leading: const Icon(Icons.picture_as_pdf_rounded),
              title: const Text('Сделать PDF'),
              onTap: () => Navigator.pop(context, 'pdf'),
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline_rounded, color: P.red),
            title: const Text('Удалить'),
            onTap: () => Navigator.pop(context, 'del'),
          ),
        ]),
      ),
    );
    if (!context.mounted || act == null) return;
    switch (act) {
      case 'open':
        await openFileItem(context, file);
      case 'pdf':
        await _convert(context, file);
      case 'del':
        final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Удалить «${file.title}»?'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Удалить')),
            ],
          ),
        );
        if (ok == true) await deleteFileItem(file);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tile = InkWell(
      borderRadius: BorderRadius.circular(kRadius),
      onTap: () => openFileItem(context, file),
      onLongPress: () => _menu(context),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: card ? 14 : 4, vertical: 10),
        child: Row(children: [
          Icon(fileIcon(file.title), color: P.accent, size: 24),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(file.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
              Row(children: [
                Text(formatSize(file.fileSize), style: const TextStyle(fontSize: 11, color: P.subtext1)),
                if (!file.uploaded) ...[
                  const SizedBox(width: 8),
                  const Icon(Icons.cloud_upload_outlined, size: 12, color: P.subtext1),
                  const Text(' не загружен', style: TextStyle(fontSize: 11, color: P.subtext1)),
                ],
              ]),
            ]),
          ),
          IconButton(
            icon: const Icon(Icons.more_vert_rounded, size: 20, color: P.subtext0),
            onPressed: () => _menu(context),
            tooltip: 'Действия',
          ),
        ]),
      ),
    );
    if (!card) return tile;
    return Material(color: P.mantle, borderRadius: BorderRadius.circular(kRadius), child: tile);
  }
}

/// "Вложения" block of the task/event editor.
class AttachmentsSection extends StatefulWidget {
  const AttachmentsSection({super.key, required this.parentId});
  final String parentId;

  @override
  State<AttachmentsSection> createState() => _AttachmentsSectionState();
}

class _AttachmentsSectionState extends State<AttachmentsSection> {
  List<Item> _files = const [];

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
    final l = await LocalDb.instance.files(widget.parentId);
    if (mounted) setState(() => _files = l);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
      decoration: BoxDecoration(color: P.mantle, borderRadius: BorderRadius.circular(kRadius)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.attach_file_rounded, color: P.subtext0, size: 22),
          SizedBox(width: 14),
          Text('Вложения', style: TextStyle(fontSize: 15)),
        ]),
        for (final f in _files) FileTile(file: f),
        TextButton.icon(
          onPressed: () => pickAndAttach(context, widget.parentId),
          icon: const Icon(Icons.add_rounded, size: 20),
          label: const Text('Прикрепить файл'),
        ),
      ]),
    );
  }
}
