import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:planner/db.dart';
import 'package:planner/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('plannerdb').path);
  });

  test('cascade delete, deferred cascade + undo, orphan sweep', () async {
    final db = LocalDb.instance;
    final task = Item(id: 't1', kind: ItemKind.task, title: 'x', date: '2026-11-18');
    final f1 = Item(id: 'f1', kind: ItemKind.file, title: 'a.pdf', parent: 't1');
    final folder = Item(id: 'd1', kind: ItemKind.folder, title: 'd');
    final sub = Item(id: 'd2', kind: ItemKind.folder, title: 's', parent: 'd1');
    final f2 = Item(id: 'f2', kind: ItemKind.file, title: 'b.pdf', parent: 'd2');
    await db.saveAll([task, f1, folder, sub, f2]);

    // Undo path: parent removed without cascade, children stay live and untouched.
    await db.remove(task, cascade: false);
    expect((await db.get('f1'))!.deleted, isFalse);
    task.deleted = false;
    await db.save(task);
    expect((await db.files('t1')).length, 1);

    // Window closed: children go.
    await db.remove(task, cascade: false);
    await db.cascadeDeleted('t1');
    expect((await db.get('f1'))!.deleted, isTrue);

    // Folder delete is recursive.
    await db.remove(folder);
    expect((await db.get('d2'))!.deleted, isTrue);
    expect((await db.get('f2'))!.deleted, isTrue);

    // Orphan sweep after a crash inside the undo window.
    final t2 = Item(id: 't2', kind: ItemKind.task, title: 'y', date: '2026-11-18');
    final f3 = Item(id: 'f3', kind: ItemKind.file, title: 'c', parent: 't2');
    await db.saveAll([t2, f3]);
    await db.remove(t2, cascade: false);
    await db.sweepOrphans();
    expect((await db.get('f3'))!.deleted, isTrue);
  });
}
