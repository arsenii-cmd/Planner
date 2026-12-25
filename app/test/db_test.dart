import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:planner/db.dart';
import 'package:planner/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final db = LocalDb.instance;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('plannerdb').path);
    final old = await databaseFactory.openDatabase('planner.db', options: OpenDatabaseOptions(
      version: 4,
      onCreate: (db, _) => db.execute('''
        CREATE TABLE items (
          id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL DEFAULT '',
          body TEXT NOT NULL DEFAULT '', date TEXT, start_time TEXT, end_time TEXT,
          done INTEGER NOT NULL DEFAULT 0, color TEXT, remind INTEGER, series TEXT,
          parent TEXT, meta TEXT, local_path TEXT, uploaded INTEGER NOT NULL DEFAULT 1,
          updated_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0,
          device TEXT NOT NULL DEFAULT '', dirty INTEGER NOT NULL DEFAULT 0
        )
      '''),
    ));
    await old.insert('items', {'id': 'legacy', 'kind': 'note', 'title': 'До обновления', 'updated_at': 1});
    await old.close();
  });

  test('migration from v4 preserves rows outside the trash', () async {
    final legacy = (await db.get('legacy'))!;
    expect(legacy.trashed, 0);
    expect(legacy.title, 'До обновления');
    expect(await db.dirty(), isEmpty);
  });

  test('trash hides folder tree and attachments, then undo restores them', () async {
    final folder = Item(id: 'd1', kind: ItemKind.folder);
    final sub = Item(id: 'd2', kind: ItemKind.folder, parent: folder.id);
    final note = Item(id: 'n1', kind: ItemKind.note, parent: sub.id);
    final task = Item(id: 't1', kind: ItemKind.task, date: '2026-11-18');
    final file = Item(id: 'f1', kind: ItemKind.file, parent: task.id, localPath: '/cached');
    final items = [folder, sub, note, task, file];
    await db.saveAll(items);
    await db.markClean(items);
    final stamp = await db.saveAll([], trashIds: [folder.id, task.id]);
    expect((await db.dirty()).map((it) => it.id), unorderedEquals([folder.id, task.id]));
    expect((await db.folderContents(null)).map((it) => it.id), isNot(contains(folder.id)));
    expect(await db.folderContents(sub.id), isEmpty);
    expect((await db.notes()).map((it) => it.id), isNot(contains(note.id)));
    expect(await db.files(task.id), isEmpty);
    expect((await db.get(file.id))!.localPath, '/cached');
    expect((await db.trashContents()).map((r) => (r.$1.id, r.$2)), containsAll([
      (folder.id, 0), (sub.id, 1), (note.id, 2), (task.id, 0), (file.id, 1),
    ]));
    await db.restore([folder.id, task.id], stamp: stamp);
    expect((await db.folderContents(sub.id)).single.id, note.id);
    expect((await db.files(task.id)).single.id, file.id);
    expect(await db.trashContents(), isEmpty);
  });

  test('restoring a trashed child moves it to the root when the parent is hidden or gone', () async {
    final folder = Item(id: 'hidden-folder', kind: ItemKind.folder);
    final note = Item(id: 'nested-note', kind: ItemKind.note, parent: folder.id);
    final file = Item(id: 'orphan-file', kind: ItemKind.file, parent: 'missing-folder');
    await db.saveAll([folder, note, file], trashIds: [folder.id, note.id, file.id]);
    await db.restore([note.id, file.id]);
    expect((await db.get(note.id))!.parent, isNull);
    expect((await db.get(file.id))!.parent, isNull);
    await db.restore([folder.id]);
  });

  test('calendar, reminders and series skip trashed occurrences', () async {
    final a = Item(id: 'event-1', kind: ItemKind.event, series: 'S', date: '2026-12-01', startTime: '10:00', remind: 5);
    final b = Item(id: 'event-2', kind: ItemKind.event, series: 'S', date: '2026-12-02', startTime: '10:00', remind: 5);
    await db.saveAll([a, b], trashIds: [a.id]);
    expect((await db.range('2026-12-01', '2026-12-02')).single.id, b.id);
    expect((await db.remindable('2026-12-01', '2026-12-02')).single.id, b.id);
    expect((await db.seriesItems('S')).single.id, b.id);
    final stamp = await db.saveAll([], trashIds: [a.id, b.id]);
    await db.restore([a.id, b.id], stamp: stamp);
    expect((await db.seriesItems('S')).single.id, b.id); // previously trashed occurrence stays there
    await db.restore([a.id]);
  });

  test('expiry and manual purge tombstone whole subtrees, and empty is idempotent', () async {
    final before = DateTime.now().subtract(const Duration(days: 30)).millisecondsSinceEpoch;
    final old = Item(id: 'old', kind: ItemKind.folder, trashed: before - 1);
    final sub = Item(id: 'sub', kind: ItemKind.folder, parent: old.id);
    final file = Item(id: 'file', kind: ItemKind.file, parent: sub.id, trashed: before);
    final boundary = Item(id: 'boundary', kind: ItemKind.note, trashed: before);
    final fresh = Item(id: 'fresh', kind: ItemKind.note, trashed: before + 1);
    await db.applyRemote([old, sub, file, boundary, fresh]);
    expect((await db.purgeTrash(before: before)).map((it) => it.id), unorderedEquals(['old', 'sub', 'file']));
    expect((await db.get(file.id))!.deleted, isTrue);
    expect(await db.purgeTrash(before: before), isEmpty);
    expect((await db.trashContents()).map((r) => r.$1.id), ['fresh', 'boundary']);
    expect((await db.purgeTrash(id: fresh.id)).single.id, fresh.id);
    expect((await db.purgeTrash()).single.id, boundary.id);
    expect(await db.purgeTrash(), isEmpty);
  });

  test('a file edited on another device loses its cached copy, a renamed one keeps it', () async {
    Item file(int at, String title, String? sha) => Item(id: 'edited', kind: ItemKind.file, title: title,
        meta: {'size': 1, 'sha': ?sha}, updatedAt: at, device: 'laptop');
    await db.applyRemote([file(1, 'a.md', null)]);
    await db.setLocalPath('edited', '/cache/a.md');
    expect(await db.applyRemote([file(2, 'b.md', null)]), isEmpty);
    expect((await db.get('edited'))!.localPath, '/cache/a.md');
    expect((await db.applyRemote([file(3, 'b.md', 'x')])).single.id, 'edited');
    expect((await db.get('edited'))!.localPath, isNull);
    await db.setLocalPath('edited', '/cache/b.md');
    expect(await db.applyRemote([file(4, 'c.md', 'x')]), isEmpty);
    expect((await db.get('edited'))!.localPath, '/cache/b.md');
  });
}
