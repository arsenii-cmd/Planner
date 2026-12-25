import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'models.dart';
import 'move.dart';

/// Local copy of all items. Every local edit is marked dirty until the
/// laptop has accepted it, so the app works fully offline.
class LocalDb extends ChangeNotifier {
  LocalDb._();
  static final LocalDb instance = LocalDb._();

  Database? _db;

  static const _hidden = '''
    WITH RECURSIVE hidden(id) AS (
      SELECT id FROM items WHERE deleted = 1 OR trashed > 0
      UNION
      SELECT items.id FROM items JOIN hidden ON items.parent = hidden.id
    )
  ''';

  Future<Database> get _database async {
    return _db ??= await openDatabase(
      p.join(await getDatabasesPath(), 'planner.db'),
      version: 5,
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE items (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            body TEXT NOT NULL DEFAULT '',
            date TEXT,
            start_time TEXT,
            end_time TEXT,
            done INTEGER NOT NULL DEFAULT 0,
            color TEXT,
            remind INTEGER,
            series TEXT,
            parent TEXT,
            meta TEXT,
            local_path TEXT,
            uploaded INTEGER NOT NULL DEFAULT 1,
            updated_at INTEGER NOT NULL,
            deleted INTEGER NOT NULL DEFAULT 0,
            trashed INTEGER NOT NULL DEFAULT 0,
            device TEXT NOT NULL DEFAULT '',
            dirty INTEGER NOT NULL DEFAULT 0
          )''');
        await db.execute('CREATE INDEX items_date ON items(date)');
      },
      onUpgrade: (db, from, _) async {
        if (from < 2) await db.execute('ALTER TABLE items ADD COLUMN remind INTEGER');
        if (from < 3) await db.execute('ALTER TABLE items ADD COLUMN series TEXT');
        if (from < 4) {
          await db.execute('ALTER TABLE items ADD COLUMN parent TEXT');
          await db.execute('ALTER TABLE items ADD COLUMN meta TEXT');
          await db.execute('ALTER TABLE items ADD COLUMN local_path TEXT');
          await db.execute('ALTER TABLE items ADD COLUMN uploaded INTEGER NOT NULL DEFAULT 1');
        }
        if (from < 5) await db.execute('ALTER TABLE items ADD COLUMN trashed INTEGER NOT NULL DEFAULT 0');
      },
    );
  }

  Future<List<Item>> range(String from, String to) async {
    final db = await _database;
    final rows = await db.query(
      'items',
      where: "deleted = 0 AND trashed = 0 AND kind IN ('event', 'task') AND date >= ? AND date <= ?",
      whereArgs: [from, to],
      orderBy: "date, COALESCE(start_time, '99:99'), updated_at",
    );
    return rows.map(Item.fromRow).toList();
  }

  /// Timed events with a reminder in [from, to] (used to schedule notifications).
  Future<List<Item>> remindable(String from, String to) async {
    final db = await _database;
    final rows = await db.query(
      'items',
      where: "deleted = 0 AND trashed = 0 AND kind = 'event' AND remind IS NOT NULL AND start_time IS NOT NULL "
          'AND date >= ? AND date <= ?',
      whereArgs: [from, to],
      orderBy: 'date, start_time',
    );
    return rows.map(Item.fromRow).toList();
  }

  Future<List<Item>> notes() async {
    final db = await _database;
    final rows = await db.rawQuery("$_hidden SELECT * FROM items WHERE kind = 'note' "
        'AND id NOT IN hidden ORDER BY updated_at DESC');
    return rows.map(Item.fromRow).toList();
  }

  /// Notes, files and folders inside folder [parent] (null = notes root), newest first.
  /// Files attached to tasks/events never show up here: their parent is not a folder.
  Future<List<Item>> folderContents(String? parent) async {
    final db = await _database;
    final rows = await db.rawQuery(
      "$_hidden SELECT * FROM items WHERE kind IN ('note', 'file', 'folder') "
      'AND parent IS ? AND id NOT IN hidden ORDER BY updated_at DESC', [parent],
    );
    return rows.map(Item.fromRow).toList();
  }

  /// Files attached to a task/event/folder.
  Future<List<Item>> files(String parent) async {
    final db = await _database;
    final rows = await db.rawQuery("$_hidden SELECT * FROM items WHERE kind = 'file' "
        'AND parent = ? AND id NOT IN hidden ORDER BY updated_at', [parent]);
    return rows.map(Item.fromRow).toList();
  }

  /// Files created here whose content has not reached the server yet.
  Future<List<Item>> pendingUploads() async {
    final db = await _database;
    final rows = await db.query('items',
        where: "kind = 'file' AND deleted = 0 AND uploaded = 0 AND local_path IS NOT NULL");
    return rows.map(Item.fromRow).toList();
  }

  Future<void> markUploaded(String id) async {
    final db = await _database;
    await db.update('items', {'uploaded': 1}, where: 'id = ?', whereArgs: [id]);
  }

  Future<bool> setLocalPath(String id, String path) async {
    final db = await _database;
    return await db.update('items', {'local_path': path}, where: 'id = ? AND deleted = 0', whereArgs: [id]) != 0;
  }

  /// All live descendants (notes, files, folders) of [ids], recursively.
  Future<List<Item>> _descendants(DatabaseExecutor db, Iterable<String> ids, {bool keepTrash = false}) async {
    final out = <Item>[];
    var level = ids.toList();
    final seen = {...level};
    while (level.isNotEmpty) {
      final rows = <Map<String, Object?>>[];
      for (var i = 0; i < level.length; i += 500) {
        final ids = level.skip(i).take(500).toList();
        rows.addAll(await db.query('items',
            where: 'parent IN (${List.filled(ids.length, '?').join(',')})', whereArgs: ids));
      }
      level = [];
      for (final r in rows) {
        final it = Item.fromRow(r);
        if (keepTrash && it.trashed > 0) continue;
        if (seen.add(it.id)) {
          if (!it.deleted) out.add(it);
          level.add(it.id);
        }
      }
    }
    return out;
  }

  /// Local create/update: bumps the timestamp and queues it for sync.
  Future<void> save(Item item) async {
    final db = await _database;
    await db.transaction((txn) => _saveEdit(txn, item));
    notifyListeners();
  }

  Future<void> _write(DatabaseExecutor db, Item item) async {
    item.touch();
    await db.insert('items', item.toRow(dirty: true), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> _saveEdit(DatabaseExecutor db, Item item) async {
    final current = await _get(db, item.id);
    if (current != null) {
      // An editor can still hold an older snapshot after a delete from another screen/device.
      if (current.hidden && current.isNewerThan(item)) return;
      if (current.isNewerThan(item)) {
        item.updatedAt = current.updatedAt;
        item.trashed = current.trashed;
      }
    }
    await _write(db, item);
  }

  /// Saves a series edit and any removals prompted by it in one transaction.
  Future<int> saveAll(List<Item> items, {Iterable<String> trashIds = const []}) async {
    final db = await _database;
    final stamp = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      for (final it in items) {
        await _saveEdit(txn, it);
      }
      for (final id in trashIds.toSet()) {
        final it = await _get(txn, id);
        if (it != null && !it.hidden) await _write(txn, it..trashed = stamp);
      }
    });
    notifyListeners();
    return stamp;
  }

  /// Events that would overlap the series formed by [items] (same day and title, other series).
  Future<List<Item>> findDuplicates(List<Item> items) async {
    final dates = [for (final o in items) if (!o.hidden && o.series != null && o.date != null) o.date!]..sort();
    if (dates.isEmpty) return [];
    return duplicatesOf(items, await range(dates.first, dates.last));
  }

  Future<Item?> get(String id) async => _get(await _database, id);

  Future<Item?> _get(DatabaseExecutor db, String id) async {
    final rows = await db.query('items', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Item.fromRow(rows.first);
  }

  Future<Item?> getVisible(String id) async => _getVisible(await _database, id);

  Future<Item?> _getVisible(DatabaseExecutor db, String id) async {
    final rows = await db.rawQuery('$_hidden SELECT * FROM items WHERE id = ? AND id NOT IN hidden', [id]);
    return rows.isEmpty ? null : Item.fromRow(rows.first);
  }

  /// Unfinished one-off tasks from past days move to [today] (same rule as plannerd).
  Future<int> carryOverTasks(String today) async {
    final db = await _database;
    final rows = await db.query('items',
        where: "kind = 'task' AND deleted = 0 AND trashed = 0 AND done = 0 AND series IS NULL AND date < ?",
        whereArgs: [today]);
    if (rows.isEmpty) return 0;
    await saveAll([for (final r in rows) Item.fromRow(r)..date = today]);
    return rows.length;
  }

  Future<List<Item>> seriesItems(String series) async {
    final db = await _database;
    final rows = await db.query('items',
        where: 'deleted = 0 AND trashed = 0 AND series = ?', whereArgs: [series], orderBy: 'date');
    return rows.map(Item.fromRow).toList();
  }

  /// Newest trashed items first, with their contents indented immediately below them.
  Future<List<(Item, int)>> trashContents() async {
    final db = await _database;
    final rows = await db.rawQuery('''
      WITH RECURSIVE contents(id) AS (
        SELECT id FROM items WHERE deleted = 0 AND trashed > 0
        UNION
        SELECT i.id FROM items i JOIN contents c ON i.parent = c.id WHERE i.deleted = 0
      )
      SELECT items.* FROM items JOIN contents USING (id) ORDER BY trashed DESC, updated_at DESC
    ''');
    final items = rows.map(Item.fromRow).toList();
    final ids = {for (final item in items) item.id};
    final children = <String?, List<Item>>{};
    for (final item in items) {
      (children[item.parent] ??= []).add(item);
    }
    final pending = [for (final item in items.reversed) if (!ids.contains(item.parent)) (item, 0)];
    final out = <(Item, int)>[];
    while (pending.isNotEmpty) {
      final (item, depth) = pending.removeLast();
      out.add((item, depth));
      pending.addAll([for (final child in (children[item.id] ?? const <Item>[]).reversed) (child, depth + 1)]);
    }
    return out;
  }

  Future<void> restore(Iterable<String> ids, {int? stamp}) async {
    final db = await _database;
    await db.transaction((txn) async {
      for (final id in ids) {
        final it = await _get(txn, id);
        if (it == null || it.deleted || it.trashed == 0 || (stamp != null && it.trashed != stamp)) continue;
        final parent = it.parent;
        if (parent != null && !calendarKinds.contains(it.kind)) {
          final container = await _getVisible(txn, parent);
          if (container?.kind != ItemKind.folder &&
              !(it.kind == ItemKind.file && calendarKinds.contains(container?.kind))) {
            it.parent = null;
          }
        }
        await _write(txn, it..trashed = 0);
      }
    });
    notifyListeners();
  }

  /// Purges one trashed item, everything in the trash, or only expired entries.
  Future<List<Item>> purgeTrash({String? id, int? before}) async {
    final db = await _database;
    final removed = await db.transaction((txn) async {
      final rows = await txn.query('items',
          where: 'deleted = 0 AND trashed > 0'
              '${id != null ? ' AND id = ?' : ''}${before != null ? ' AND trashed < ?' : ''}',
          whereArgs: [?id, ?before]);
      return _deleteTree(txn, rows.map(Item.fromRow).toList());
    });
    if (removed.isNotEmpty) notifyListeners();
    return removed;
  }

  Future<List<Item>> _deleteTree(DatabaseExecutor db, List<Item> roots) async {
    final all = [...roots, ...await _descendants(db, roots.map((it) => it.id))];
    for (final it in all) {
      await _write(db, it..deleted = true);
    }
    return all;
  }

  /// Clean up files attached to an abandoned draft, or left under old tombstones.
  Future<List<Item>> sweepOrphans([String? draftId]) async {
    final db = await _database;
    final removed = await db.transaction((txn) async {
      final ids = draftId != null
          ? [draftId]
          : [for (final r in await txn.query('items', columns: ['id'], where: 'deleted = 1')) r['id'] as String];
      final children = await _descendants(txn, ids, keepTrash: draftId == null);
      for (final it in children) {
        await _write(txn, it..deleted = true);
      }
      return children;
    });
    if (removed.isNotEmpty) notifyListeners();
    return removed;
  }

  Future<List<Item>> dirty() async {
    final db = await _database;
    final rows = await db.query('items', where: 'dirty = 1');
    return rows.map(Item.fromRow).toList();
  }

  /// Apply changes from the laptop; a newer local edit is kept. Returns the files whose
  /// cached content must go: deleted ones and ones edited on another device ("sha" changed).
  Future<List<Item>> applyRemote(List<Item> remote) async {
    if (remote.isEmpty) return [];
    final db = await _database;
    final removed = <Item>[];
    await db.transaction((txn) async {
      for (final r in remote) {
        final cur = await txn.query('items', where: 'id = ?', whereArgs: [r.id]);
        if (cur.isNotEmpty && !r.isNewerThan(Item.fromRow(cur.first))) continue;
        // File content state is local-only: keep our cached copy / upload flag.
        if (cur.isNotEmpty) {
          final old = Item.fromRow(cur.first);
          final sha = r.meta?['sha'];
          if (r.kind == ItemKind.file && old.uploaded && sha != null && sha != old.meta?['sha']) {
            if (old.localPath != null) removed.add(r);
          } else {
            r.localPath = old.localPath;
          }
          r.uploaded = old.uploaded;
        }
        await txn.insert('items', r.toRow(dirty: false),
            conflictAlgorithm: ConflictAlgorithm.replace);
        if (r.deleted && r.kind == ItemKind.file) removed.add(r);
      }
    });
    notifyListeners();
    return removed;
  }

  /// Clear the dirty flag only if the item was not edited again meanwhile.
  Future<void> markClean(List<Item> sent) async {
    final db = await _database;
    final batch = db.batch();
    for (final s in sent) {
      batch.update('items', {'dirty': 0},
          where: 'id = ? AND updated_at = ?', whereArgs: [s.id, s.updatedAt]);
    }
    await batch.commit(noResult: true);
  }
}
