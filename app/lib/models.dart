import 'dart:convert';
import 'dart:math';

import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'crypto.dart';

/// Fields folded into the encrypted "blob" for cloud sync - kept in exact sync with
/// BLOB_FIELDS in server/plannerd.py.
const _kBlobFields = ['title', 'body', 'date', 'start_time', 'end_time', 'done', 'color', 'remind', 'series', 'parent', 'meta', 'trashed'];

/// Device id sent to the laptop. Conflicts are resolved by (updatedAt, device),
/// so it must match what the server compares against.
String kDevice = 'phone';

/// Loads (or creates once) this install's device tag, "android-" + 8 hex chars, kept in
/// SharedPreferences across updates. Only exact equality with it means "own". Items stamped
/// with the old constant 'phone' therefore count as coming from another device.
Future<String> loadDeviceTag([SharedPreferences? prefs]) async {
  prefs ??= await SharedPreferences.getInstance();
  var tag = prefs.getString('deviceTag');
  if (tag == null || !RegExp(r'^android-[0-9a-f]{8}$').hasMatch(tag)) {
    final r = Random.secure();
    tag = 'android-${List.generate(8, (_) => r.nextInt(16).toRadixString(16)).join()}';
    await prefs.setString('deviceTag', tag);
  }
  return kDevice = tag;
}

/// True when [device] is this install's own tag.
bool isOwnDevice(String device) => device == kDevice;

enum ItemKind { event, task, note, file, folder }

/// Kinds that live in the calendar (day lists, widget, reminders).
const calendarKinds = [ItemKind.event, ItemKind.task];

final _dateFmt = DateFormat('yyyy-MM-dd');

String dateKey(DateTime d) => _dateFmt.format(d);
DateTime parseDateKey(String s) => DateTime.parse(s);

class Item {
  Item({
    String? id,
    required this.kind,
    this.title = '',
    this.body = '',
    this.date,
    this.startTime,
    this.endTime,
    this.done = false,
    this.color,
    this.remind,
    this.series,
    this.parent,
    this.meta,
    this.localPath,
    this.uploaded = true,
    int? updatedAt,
    this.deleted = false,
    this.trashed = 0,
    String? device,
  })  : id = id ?? const Uuid().v4(),
        updatedAt = updatedAt ?? DateTime.now().millisecondsSinceEpoch,
        device = device ?? kDevice;

  final String id;
  final ItemKind kind;
  String title;
  String body;
  String? date; // yyyy-MM-dd, null for notes
  String? startTime; // HH:mm
  String? endTime; // HH:mm
  bool done;
  String? color;
  int? remind; // minutes before startTime, null = no reminder
  String? series; // shared id of a repeating event's occurrences
  String? parent; // id of the folder/task/event this note or file belongs to, null = notes root
  Map<String, dynamic>? meta; // file: {"mime": ..., "size": ...}
  String? localPath; // local-only: cached plain copy of a file's content
  bool uploaded; // local-only: file content is on the server
  int updatedAt;
  bool deleted;
  int trashed; // epoch milliseconds, or 0 when outside the trash
  bool get hidden => deleted || trashed > 0;
  String device;

  /// What lists show: the title, or the first line of the body when the title is empty.
  String get displayTitle {
    if (title.isNotEmpty) return title;
    final first = body.split('\n').first.trim();
    return first.isEmpty ? 'Без названия' : first;
  }

  /// Body text left after [displayTitle] took its first line.
  String get displaySubtitle => title.isNotEmpty ? body : body.split('\n').skip(1).join(' ').trim();

  /// True when this version should win over [other] (same rule as plannerd).
  bool isNewerThan(Item other) {
    if (updatedAt != other.updatedAt) return updatedAt > other.updatedAt;
    return device.compareTo(other.device) > 0;
  }

  int get fileSize => (meta?['size'] as num?)?.toInt() ?? 0;

  void touch() {
    updatedAt = max(DateTime.now().millisecondsSinceEpoch, updatedAt + 1);
    device = kDevice;
  }

  factory Item.fromJson(Map<String, dynamic> j) => Item(
        id: j['id'] as String,
        kind: ItemKind.values.byName(j['kind'] as String),
        title: (j['title'] ?? '') as String,
        body: (j['body'] ?? '') as String,
        date: j['date'] as String?,
        startTime: j['start_time'] as String?,
        endTime: j['end_time'] as String?,
        done: j['done'] == true || j['done'] == 1,
        color: j['color'] as String?,
        remind: (j['remind'] as num?)?.toInt(),
        series: j['series'] as String?,
        parent: j['parent'] as String?,
        meta: _parseMeta(j['meta']),
        localPath: j['local_path'] as String?,
        uploaded: j['uploaded'] == null || j['uploaded'] == true || j['uploaded'] == 1,
        updatedAt: (j['updated_at'] as num).toInt(),
        deleted: j['deleted'] == true || j['deleted'] == 1,
        trashed: (j['trashed'] as num?)?.toInt() ?? 0,
        device: (j['device'] ?? '') as String,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'body': body,
        'date': date,
        'start_time': startTime,
        'end_time': endTime,
        'done': done,
        'color': color,
        'remind': remind,
        'series': series,
        'parent': parent,
        'meta': meta == null ? null : jsonEncode(meta),
        'updated_at': updatedAt,
        'deleted': deleted,
        'trashed': trashed,
        'device': device,
      };

  /// Cloud-sync wire shape: with [crypto] (cloud pairing), only id/kind/updated_at/
  /// deleted/device stay in the clear and everything else is folded into an encrypted
  /// "blob" the server never decrypts. Without it (LAN pairing), same as [toJson].
  Future<Map<String, dynamic>> toWire(CloudCrypto? crypto) async {
    final json = toJson();
    if (crypto == null) return json;
    return {
      'id': id,
      'kind': kind.name,
      'updated_at': updatedAt,
      'deleted': deleted,
      'device': device,
      'blob': await crypto.encryptField({for (final f in _kBlobFields) f: json[f]}),
    };
  }

  static Future<Item> fromWire(Map<String, dynamic> j, CloudCrypto? crypto) async {
    if (crypto == null || j['blob'] == null) return Item.fromJson(j);
    final payload = await crypto.decryptField(j['blob'] as String);
    return Item.fromJson({
      ...payload,
      'id': j['id'],
      'kind': j['kind'],
      'updated_at': j['updated_at'],
      'deleted': j['deleted'],
      'device': j['device'],
    });
  }

  Map<String, Object?> toRow({required bool dirty}) => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'body': body,
        'date': date,
        'start_time': startTime,
        'end_time': endTime,
        'done': done ? 1 : 0,
        'color': color,
        'remind': remind,
        'series': series,
        'parent': parent,
        'meta': meta == null ? null : jsonEncode(meta),
        'local_path': localPath,
        'uploaded': uploaded ? 1 : 0,
        'updated_at': updatedAt,
        'deleted': deleted ? 1 : 0,
        'trashed': trashed,
        'device': device,
        'dirty': dirty ? 1 : 0,
      };

  Item copyWith({String? id, String? date, String? series}) => Item(
        parent: parent,
        meta: meta,
        localPath: localPath,
        uploaded: uploaded,
        id: id ?? this.id,
        kind: kind,
        title: title,
        body: body,
        date: date ?? this.date,
        startTime: startTime,
        endTime: endTime,
        done: done,
        color: color,
        remind: remind,
        series: series ?? this.series,
        updatedAt: updatedAt,
        deleted: deleted,
        trashed: trashed,
        device: device,
      );

  factory Item.fromRow(Map<String, Object?> r) => Item.fromJson(r.cast<String, dynamic>());
}

Map<String, dynamic>? _parseMeta(Object? v) {
  if (v == null) return null;
  if (v is Map) return v.cast<String, dynamic>();
  if (v is String && v.isNotEmpty) {
    try {
      final d = jsonDecode(v);
      if (d is Map) return d.cast<String, dynamic>();
    } catch (_) {}
  }
  return null;
}

enum RepeatUnit { day, week, month }

/// [date] shifted by [steps] days, weeks or months; months clamp to the month's last day
/// (31 Jan + 1 month = 28/29 Feb). Same rule as plannerd.
String shiftDate(String date, RepeatUnit unit, int steps) {
  final d = parseDateKey(date);
  if (unit == RepeatUnit.day) {
    return dateKey(DateTime(d.year, d.month, d.day + steps));
  }
  if (unit == RepeatUnit.week) {
    return dateKey(DateTime(d.year, d.month, d.day + 7 * steps));
  }
  final firstOfTarget = DateTime(d.year, d.month + steps, 1);
  final lastDay = DateTime(firstOfTarget.year, firstOfTarget.month + 1, 0).day;
  return dateKey(DateTime(firstOfTarget.year, firstOfTarget.month, d.day > lastDay ? lastDay : d.day));
}
