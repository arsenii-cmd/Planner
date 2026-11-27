import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'db.dart';
import 'files.dart';
import 'models.dart';

/// Fixed id of the shared "Входящие" folder: every device creates the same record, so no duplicates.
const kInboxId = 'inbox';
const kInboxTitle = 'Входящие';
const kUntitled = 'Без названия';

/// How a note looks in the Cloud: `<title>.md`.
String noteFileName(Item n) => '${n.title.trim().isEmpty ? kUntitled : n.title.trim()}.md';

/// Size of a note as a file: UTF-8 length of the body.
int noteSize(Item n) => utf8.encode(n.body).length;

/// Name shown for any Cloud entry.
String entryName(Item i) => switch (i.kind) {
  ItemKind.note => noteFileName(i),
  ItemKind.folder => i.title.isEmpty ? 'Папка' : i.title,
  _ => i.title,
};

int entrySize(Item i) => i.kind == ItemKind.note ? noteSize(i) : i.fileSize;

/// Text of a note as a Markdown file: `# title\n\nbody` (just the body when there is no title).
String noteToMarkdown(Item n) => n.title.isEmpty ? n.body : '# ${n.title}\n\n${n.body}';

String stripMd(String name) => name.toLowerCase().endsWith('.md') ? name.substring(0, name.length - 3) : name;

/// Splits Markdown text into (title, body): a first line `# Title` is the title and the rest
/// (minus leading blank lines) the body; without it the text is all body and [fallbackTitle] stays.
(String, String) parseMarkdown(String text, {String fallbackTitle = ''}) {
  final nl = text.indexOf('\n');
  final first = (nl < 0 ? text : text.substring(0, nl)).replaceAll('\r', '');
  final m = RegExp(r'^# +(.*\S)\s*$').firstMatch(first);
  if (m == null) return (fallbackTitle, text);
  final rest = nl < 0 ? '' : text.substring(nl + 1).replaceFirst(RegExp(r'^(\s*\r?\n)+'), '');
  return (m.group(1)!, rest);
}

/// New note from shared text: title = first 40 characters, body = the whole text.
Item noteFromSharedText(String text, String parent) {
  final flat = text.trim().replaceAll(RegExp(r'\s+'), ' ');
  final title = String.fromCharCodes(flat.runes.take(40)).trim();
  return Item(kind: ItemKind.note, title: title, body: text.trim(), parent: parent);
}

/// Folders first ("Входящие" at the top), then files and notes mixed, all by name.
List<Item> sortEntries(List<Item> items) {
  int byName(Item a, Item b) => entryName(a).toLowerCase().compareTo(entryName(b).toLowerCase());
  final folders = items.where((i) => i.kind == ItemKind.folder).toList()
    ..sort((a, b) {
      if (a.id == kInboxId) return -1;
      if (b.id == kInboxId) return 1;
      return byName(a, b);
    });
  final rest = items.where((i) => i.kind != ItemKind.folder).toList()..sort(byName);
  return [...folders, ...rest];
}

Future<Item>? _inboxBusy;

/// Makes sure the "Входящие" folder exists locally (and is not deleted).
Future<Item> ensureInbox([LocalDb? db]) {
  return _inboxBusy ??= _ensureInbox(db ?? LocalDb.instance).whenComplete(() => _inboxBusy = null);
}

Future<Item> _ensureInbox(LocalDb db) async {
  final cur = await db.get(kInboxId);
  if (cur != null && !cur.deleted) return cur;
  final it = cur ?? Item(id: kInboxId, kind: ItemKind.folder, title: kInboxTitle);
  it.deleted = false;
  await db.save(it);
  return it;
}

String _safe(String n) => n.replaceAll(RegExp(r'[\\/\x00]'), '_');

/// Save-to-Downloads, share and other Android-side actions on Cloud entries.
class CloudActions {
  CloudActions._();
  static const _channel = MethodChannel('dev.arco.planner/files');

  /// Writes a note out as a temp `<title>.md` file and returns its path.
  static Future<String> noteToTempFile(Item n) async {
    final dir = await getTemporaryDirectory();
    final f = File(p.join(dir.path, 'out-${n.id}', _safe(noteFileName(n))));
    await f.parent.create(recursive: true);
    await f.writeAsString(noteToMarkdown(n), flush: true);
    return f.path;
  }

  /// Copies an entry into the public Downloads folder (MediaStore, no storage permission).
  /// Returns the text for the SnackBar.
  static Future<String> saveToDownloads(Item it) async {
    final path = it.kind == ItemKind.note ? await noteToTempFile(it) : await FileService.instance.ensureLocal(it);
    final name = entryName(it);
    final mime = it.kind == ItemKind.note ? 'text/markdown' : mimeFor(name);
    final r = await _channel.invokeMapMethod<String, Object?>('saveToDownloads', {
      'path': path,
      'name': _safe(name),
      'mime': mime,
    });
    if (r?['where'] == 'downloads') return 'Сохранено в Загрузки: $name';
    return 'Android ниже 10: сохранено в папку приложения (${r?['path']}), не в общие Загрузки';
  }

  static Future<void> share(Item it) async {
    final path = it.kind == ItemKind.note ? await noteToTempFile(it) : await FileService.instance.ensureLocal(it);
    await SharePlus.instance.share(ShareParams(files: [XFile(path)], fileNameOverrides: [_safe(entryName(it))]));
  }
}
