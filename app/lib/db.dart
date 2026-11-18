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

  Future<Database> get _database async {
    return _db ??= await openDatabase(
      p.join(await getDatabasesPath(), 'planner.db'),
      version: 4,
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
      },
    );
  }

  Future<List<Item>> range(String from, String to) async {
    final db = await _database;
    final rows = await db.query(
      'items',
      where: "deleted = 0 AND kind IN ('event', 'task') AND date >= ? AND date <= ?",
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
      where: "deleted = 0 AND kind = 'event' AND remind IS NOT NULL AND start_time IS NOT NULL "
          'AND date >= ? AND date <= ?',
      whereArgs: [from, to],
      orderBy: 'date, start_time',
    );
    return rows.map(Item.fromRow).toList();
  }

  Future<List<Item>> notes() async {
    final db = await _database;
    final rows = await db.query(
      'items',
      where: "deleted = 0 AND kind = 'note'",
      orderBy: 'updated_at DESC',
    );
    return rows.map(Item.fromRow).toList();
  }

  /// Notes, files and folders inside folder [parent] (null = notes root), newest first.
  /// Files attached to tasks/events never show up here: their parent is not a folder.
  Future<List<Item>> folderContents(String? parent) async {
    final db = await _database;
    final rows = await db.query(
      'items',
      where: "deleted = 0 AND kind IN ('note', 'file', 'folder') AND "
          "${parent == null ? 'parent IS NULL' : 'parent = ?'}",
      whereArgs: parent == null ? null : [parent],
      orderBy: 'updated_at DESC',
    );
    return rows.map(Item.fromRow).toList();
  }

  /// Files attached to a task/event/folder.
  Future<List<Item>> files(String parent) async {
    final db = await _database;
    final rows = await db.query('items',
        where: "deleted = 0 AND kind = 'file' AND parent = ?", whereArgs: [parent], orderBy: 'updated_at');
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

  Future<void> setLocalPath(String id, String path) async {
    final db = await _database;
    await db.update('items', {'local_path': path}, where: 'id = ?', whereArgs: [id]);
  }

  /// All live descendants (notes, files, folders) of [ids], recursively.
  Future<List<Item>> _descendants(DatabaseExecutor db, Iterable<String> ids) async {
    final out = <Item>[];
    var level = ids.toList();
    final seen = {...level};
    while (level.isNotEmpty) {
      final rows = await db.query('items',
          where: 'deleted = 0 AND parent IN (${List.filled(level.length, '?').join(',')})', whereArgs: level);
      level = [];
      for (final r in rows) {
        final it = Item.fromRow(r);
        if (seen.add(it.id)) {
          out.add(it);
          level.add(it.id);
        }
      }
    }
    return out;
  }

  /// Local create/update/delete: bumps the timestamp and queues it for sync.
  Future<void> save(Item item) async {
    item.touch();
    final db = await _database;
    await db.insert('items', item.toRow(dirty: true),
        conflictAlgorithm: ConflictAlgorithm.replace);
    notifyListeners();
  }

  /// Saves several items in one transaction (series create/edit/delete) with one notification.
  Future<void> saveAll(List<Item> items) async {
    final db = await _database;
    await db.transaction((txn) async {
      final all = [...items];
      // Deleting a task/event/folder also deletes what hangs under it (the server can't see parents).
      final gone = [for (final it in items) if (it.deleted) it.id];
      if (gone.isNotEmpty) {
        final have = {for (final it in items) it.id};
        all.addAll((await _descendants(txn, gone)).where((d) => !have.contains(d.id)).map((d) => d..deleted = true));
      }
      for (final it in all) {
        it.touch();
        await txn.insert('items', it.toRow(dirty: true), conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    notifyListeners();
  }

  /// Events that would overlap the series formed by [items] (same day and title, other series).
  Future<List<Item>> findDuplicates(List<Item> items) async {
    final dates = [for (final o in items) if (!o.deleted && o.series != null && o.date != null) o.date!]..sort();
    if (dates.isEmpty) return [];
    return duplicatesOf(items, await range(dates.first, dates.last));
  }

  Future<Item?> get(String id) async {
    final db = await _database;
    final rows = await db.query('items', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Item.fromRow(rows.first);
  }

  /// Unfinished one-off tasks from past days move to [today] (same rule as plannerd).
  Future<int> carryOverTasks(String today) async {
    final db = await _database;
    final rows = await db.query('items',
        where: "kind = 'task' AND deleted = 0 AND done = 0 AND series IS NULL AND date < ?",
        whereArgs: [today]);
    if (rows.isEmpty) return 0;
    await saveAll([for (final r in rows) Item.fromRow(r)..date = today]);
    return rows.length;
  }

  Future<List<Item>> seriesItems(String series) async {
    final db = await _database;
    final rows = await db.query('items',
        where: 'deleted = 0 AND series = ?', whereArgs: [series], orderBy: 'date');
    return rows.map(Item.fromRow).toList();
  }

  /// Soft delete. With [cascade] false the children are left alone (see [cascadeDeleted]),
  /// which lets the UI offer an undo without their content being deleted on the server.
  Future<void> remove(Item item, {bool cascade = true}) async {
    item.deleted = true;
    if (cascade) {
      await saveAll([item]);
    } else {
      await save(item);
    }
  }

  /// Marks everything under [parentId] deleted (after an undo window has closed).
  Future<void> cascadeDeleted(String parentId) async {
    final db = await _database;
    final kids = await _descendants(db, [parentId]);
    if (kids.isNotEmpty) await saveAll([for (final k in kids) k..deleted = true]);
  }

  /// Startup cleanup: live children of deleted items (left when the app died during an undo window).
  Future<void> sweepOrphans() async {
    final db = await _database;
    final rows = await db.query('items', columns: ['id'], where: 'deleted = 1');
    final ids = [for (final r in rows) r['id'] as String];
    for (var i = 0; i < ids.length; i += 500) {
      final kids = await _descendants(db, ids.sublist(i, i + 500 > ids.length ? ids.length : i + 500));
      if (kids.isNotEmpty) await saveAll([for (final k in kids) k..deleted = true]);
    }
  }

  Future<List<Item>> dirty() async {
    final db = await _database;
    final rows = await db.query('items', where: 'dirty = 1');
    return rows.map(Item.fromRow).toList();
  }

  /// Apply changes from the laptop; a newer local edit is kept.
  Future<void> applyRemote(List<Item> remote) async {
    if (remote.isEmpty) return;
    final db = await _database;
    await db.transaction((txn) async {
      for (final r in remote) {
        final cur = await txn.query('items', where: 'id = ?', whereArgs: [r.id]);
        if (cur.isNotEmpty && !r.isNewerThan(Item.fromRow(cur.first))) continue;
        // File content state is local-only: keep our cached copy / upload flag.
        if (cur.isNotEmpty) {
          final old = Item.fromRow(cur.first);
          r.localPath = old.localPath;
          r.uploaded = old.uploaded;
        }
        await txn.insert('items', r.toRow(dirty: false),
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    notifyListeners();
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
