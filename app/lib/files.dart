import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'db.dart';
import 'models.dart';
import 'sync.dart';

const kMaxFile = 100 * 1024 * 1024;
const kFileTimeout = Duration(seconds: 120);
const kConvertExts = {'docx', 'doc', 'odt', 'rtf'};

class FileException implements Exception {
  FileException(this.message);
  final String message;
  @override
  String toString() => message;
}

String fileExt(String name) {
  final e = p.extension(name).toLowerCase();
  return e.isEmpty ? '' : e.substring(1);
}

bool canConvertToPdf(Item f) => kConvertExts.contains(fileExt(f.title));

String mimeFor(String name) => const {
      'pdf': 'application/pdf',
      'doc': 'application/msword',
      'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'odt': 'application/vnd.oasis.opendocument.text',
      'rtf': 'application/rtf',
      'txt': 'text/plain',
      'png': 'image/png',
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'gif': 'image/gif',
      'webp': 'image/webp',
      'xls': 'application/vnd.ms-excel',
      'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'zip': 'application/zip',
      'mp3': 'audio/mpeg',
      'mp4': 'video/mp4',
    }[fileExt(name)] ??
    'application/octet-stream';

String formatSize(int n) {
  if (n < 1024) return '$n Б';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(0)} КБ';
  return '${(n / 1024 / 1024).toStringAsFixed(1)} МБ';
}

String _safeName(String n) => n.replaceAll(RegExp(r'[\\/\x00]'), '_');

/// File attachments: local cache, upload/download against /api/files/`<id>`, docx -> PDF.
/// Cloud mode encrypts content with the pairing key; LAN mode sends it as is (pinned TLS).
class FileService {
  FileService._();
  static final FileService instance = FileService._();

  bool _uploading = false;
  bool _again = false;

  Future<Directory> _dirFor(String id) async {
    final base = await getApplicationSupportDirectory();
    final d = Directory(p.join(base.path, 'files', id));
    await d.create(recursive: true);
    return d;
  }

  /// Stores [bytes] as a new file item under [parent] and queues its upload.
  Future<Item> addBytes(Uint8List bytes, String name, String? parent) async {
    if (bytes.length > kMaxFile) throw FileException('Файл больше 100 МБ');
    final item = Item(
      kind: ItemKind.file,
      title: name,
      parent: parent,
      meta: {'mime': mimeFor(name), 'size': bytes.length},
      uploaded: false,
    );
    final f = File(p.join((await _dirFor(item.id)).path, _safeName(name)));
    await f.writeAsBytes(bytes, flush: true);
    item.localPath = f.path;
    await LocalDb.instance.save(item);
    unawaited(uploadPending()); // right away, not at the next sync
    return item;
  }

  Future<Item> addFromPath(String path, String name, String? parent) async {
    final f = File(path);
    if (await f.length() > kMaxFile) throw FileException('Файл больше 100 МБ — его нельзя прикрепить');
    return addBytes(await f.readAsBytes(), name, parent);
  }

  /// Uploads files that only exist locally so far. Failures are silent: retried on the next sync.
  Future<void> uploadPending() async {
    if (SyncService.instance.pair == null) return;
    if (_uploading) {
      _again = true; // something was added while uploading: go round once more
      return;
    }
    _uploading = true;
    try {
      for (final it in await LocalDb.instance.pendingUploads()) {
        try {
          await _upload(it);
          await LocalDb.instance.markUploaded(it.id);
        } catch (e) {
          debugPrint('file upload failed (${it.id}): $e');
          break; // server unreachable or rejected: try again next sync
        }
      }
    } finally {
      _uploading = false;
    }
    if (_again) {
      _again = false;
      await uploadPending();
    }
  }

  Future<void> _upload(Item it) async {
    final sync = SyncService.instance;
    final f = File(it.localPath!);
    if (!await f.exists()) throw FileException('Нет локального файла');
    var data = await f.readAsBytes();
    final crypto = sync.crypto;
    if (crypto != null) data = await crypto.encryptBytes(data);
    final url = await sync.endpoint('files/${it.id}');
    if (url == null) throw const SocketException('нет связи');
    final r = await sync.client
        .put(url, headers: {...sync.authHeader, 'Content-Type': 'application/octet-stream'}, body: data)
        .timeout(kFileTimeout);
    if (r.statusCode == 413) throw FileException('Файл больше 100 МБ');
    if (r.statusCode != 200) throw FileException('Ошибка загрузки (HTTP ${r.statusCode})');
  }

  /// Is the content on the server? null = could not ask.
  Future<bool?> isOnServer(String id) async {
    final sync = SyncService.instance;
    try {
      final url = await sync.endpoint('files/$id');
      if (url == null) return null;
      final r = await sync.client.head(url, headers: sync.authHeader).timeout(const Duration(seconds: 20));
      return r.statusCode == 200 ? true : (r.statusCode == 404 ? false : null);
    } catch (_) {
      return null;
    }
  }

  /// Path of the plain local copy, downloading + decrypting it first when needed.
  Future<String> ensureLocal(Item it) async {
    final lp = it.localPath;
    if (lp != null && await File(lp).exists()) return lp;
    final sync = SyncService.instance;
    if (sync.pair == null) throw FileException('Нет сопряжения с сервером');
    final Uint8List data;
    try {
      final url = await sync.endpoint('files/${it.id}');
      if (url == null) throw FileException('Сервер недоступен');
      final r = await sync.client.get(url, headers: sync.authHeader).timeout(kFileTimeout);
      if (r.statusCode == 404) {
        throw FileException('Файл ещё не загружен на сервер (его добавили на другом устройстве)');
      }
      if (r.statusCode != 200) throw FileException('Ошибка скачивания (HTTP ${r.statusCode})');
      final crypto = sync.crypto;
      data = crypto != null ? await crypto.decryptBytes(r.bodyBytes) : r.bodyBytes;
    } on FileException {
      rethrow;
    } on TimeoutException {
      throw FileException('Сервер не ответил вовремя');
    } on SocketException {
      throw FileException('Нет связи с сервером');
    } catch (e) {
      throw FileException('Не удалось получить файл: $e');
    }
    final f = File(p.join((await _dirFor(it.id)).path, _safeName(it.title)));
    await f.writeAsBytes(data, flush: true);
    it.localPath = f.path;
    if (!await LocalDb.instance.setLocalPath(it.id, f.path)) {
      await dropLocal([it]);
      throw FileException('Файл удалён');
    }
    return f.path;
  }

  Future<void> open(Item it) async {
    final path = await ensureLocal(it);
    final r = await OpenFilex.open(path);
    if (r.type != ResultType.done) {
      throw FileException(r.type == ResultType.noAppToOpen
          ? 'Нет приложения для открытия этого файла'
          : 'Не удалось открыть файл: ${r.message}');
    }
  }

  /// Plain bytes go to the server over TLS, which converts them in RAM and discards them
  /// (owner-approved exception). The PDF is stored as a new file next to the original.
  Future<Item> convertToPdf(Item src) async {
    final path = await ensureLocal(src);
    final bytes = await File(path).readAsBytes();
    if (bytes.length > 30 * 1024 * 1024) throw FileException('Для перевода файл должен быть меньше 30 МБ');
    final sync = SyncService.instance;
    final http = sync.client;
    final Uri? url;
    try {
      url = await sync.endpoint('convert?to=pdf');
      if (url == null) throw FileException('Сервер недоступен');
      final r = await http
          .post(url,
              headers: {
                ...sync.authHeader,
                'Content-Type': 'application/octet-stream',
                'X-Filename': Uri.encodeComponent(src.title),
              },
              body: bytes)
          .timeout(const Duration(seconds: 150));
      if (r.statusCode == 501) throw FileException('Перевод в PDF недоступен на сервере');
      if (r.statusCode == 503) throw FileException('Сервер занят переводом, попробуй позже');
      if (r.statusCode == 413) throw FileException('Файл слишком большой для перевода');
      if (r.statusCode != 200) throw FileException('Ошибка перевода (HTTP ${r.statusCode})');
      final pdf = await addBytes(Uint8List.fromList(r.bodyBytes), '${p.basenameWithoutExtension(src.title)}.pdf', src.parent);
      unawaited(uploadPending());
      return pdf;
    } on FileException {
      rethrow;
    } on TimeoutException {
      throw FileException('Перевод занял слишком много времени');
    } on SocketException {
      throw FileException('Нет связи с сервером');
    }
  }

  /// Removes cached copies of permanently deleted files.
  Future<void> dropLocal(Iterable<Item> items) async {
    for (final it in items) {
      if (it.kind != ItemKind.file || !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(it.id)) continue;
      try {
        final base = await getApplicationSupportDirectory();
        final d = Directory(p.join(base.path, 'files', it.id));
        if (await d.exists()) await d.delete(recursive: true);
      } catch (_) {}
    }
  }
}
