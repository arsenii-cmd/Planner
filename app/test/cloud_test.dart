import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:planner/arrivals.dart';
import 'package:planner/cloud.dart';
import 'package:planner/db.dart';
import 'package:planner/models.dart';
import 'package:planner/wait_loop.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(Directory.systemTemp.createTempSync('plannercloud').path);
  });

  group('note <-> .md', () {
    test('name and size', () {
      expect(noteFileName(Item(kind: ItemKind.note, title: 'План')), 'План.md');
      expect(noteFileName(Item(kind: ItemKind.note)), 'Без названия.md');
      expect(noteSize(Item(kind: ItemKind.note, body: 'ab')), 2);
      expect(noteSize(Item(kind: ItemKind.note, body: 'дом')), 6); // UTF-8 bytes, not characters
      expect(stripMd('a.MD'), 'a');
    });

    test('markdown text is "# title\\n\\nbody"', () {
      expect(noteToMarkdown(Item(kind: ItemKind.note, title: 'T', body: 'B')), '# T\n\nB');
      expect(noteToMarkdown(Item(kind: ItemKind.note, body: 'B')), 'B');
    });

    test('parsing title and body', () {
      expect(parseMarkdown('# T\n\nB\nC'), ('T', 'B\nC'));
      expect(parseMarkdown('# T'), ('T', ''));
      expect(parseMarkdown('# T\r\n\r\nB'), ('T', 'B'));
      expect(parseMarkdown('no heading\nx', fallbackTitle: 'old'), ('old', 'no heading\nx'));
      expect(parseMarkdown('## sub\nx'), ('', '## sub\nx'));
      final n = Item(kind: ItemKind.note, title: 'Заметка', body: 'один\n\nдва');
      expect(parseMarkdown(noteToMarkdown(n)), ('Заметка', 'один\n\nдва'));
    });

    test('shared text: title = first 40 chars', () {
      final n = noteFromSharedText('  ${'я' * 100}\nхвост ', 'inbox');
      expect(n.title.runes.length, 40);
      expect(n.parent, 'inbox');
      expect(n.kind, ItemKind.note);
      expect(noteFromSharedText('короткий\nтекст', 'inbox').title, 'короткий текст');
    });

    test('sorting: inbox first among folders, then files and notes by name', () {
      final out = sortEntries([
        Item(id: 'n', kind: ItemKind.note, title: 'beta'),
        Item(id: 'f', kind: ItemKind.file, title: 'Alpha.pdf'),
        Item(id: 'b', kind: ItemKind.folder, title: 'Архив'),
        Item(id: 'inbox', kind: ItemKind.folder, title: 'Входящие'),
        Item(id: 'z', kind: ItemKind.note, title: 'a'),
      ]);
      expect([for (final i in out) i.id], ['inbox', 'b', 'z', 'f', 'n']);
    });
  });

  test('ensureInbox is idempotent and revives a deleted inbox', () async {
    final db = LocalDb.instance;
    final a = await ensureInbox(db);
    final b = await ensureInbox(db);
    expect(a.id, 'inbox');
    expect(b.id, 'inbox');
    expect(a.kind, ItemKind.folder);
    expect(a.title, 'Входящие');
    expect(a.parent, isNull);
    await Future.wait([ensureInbox(db), ensureInbox(db)]);
    expect((await db.folderContents(null)).where((i) => i.id == 'inbox').length, 1);
    await db.save(a..deleted = true);
    expect((await db.get('inbox'))!.deleted, isTrue);
    await ensureInbox(db);
    expect((await db.get('inbox'))!.deleted, isFalse);
  });

  test('selectNewFiles: other device, new, cloud parents only', () async {
    final db = LocalDb.instance;
    await db.save(Item(id: 'fold', kind: ItemKind.folder, title: 'x'));
    await db.save(Item(id: 'task1', kind: ItemKind.task, title: 't', date: '2026-11-27'));
    await db.save(Item(id: 'known', kind: ItemKind.file, title: 'k.txt'));
    Item file(String id, {String? parent, String device = 'laptop', bool deleted = false}) =>
        Item(id: id, kind: ItemKind.file, title: '$id.txt', parent: parent, device: device, deleted: deleted);
    final got = await selectNewFiles([
      file('a', parent: 'inbox'),
      file('b'),
      file('c', parent: 'fold'),
      file('d', parent: 'task1'),
      file('e', device: 'phone'),
      file('f', deleted: true),
      file('known'),
      file('g', parent: 'unknown-parent'),
    ], device: 'phone', lookup: db.get);
    expect([for (final i in got) i.id], ['a', 'b', 'c']);
  });

  test('device tag: created once, persisted, own = exact match only', () async {
    SharedPreferences.setMockInitialValues({});
    final a = await loadDeviceTag();
    expect(a, matches(RegExp(r'^android-[0-9a-f]{8}$')));
    kDevice = 'phone'; // simulate a restart
    expect(await loadDeviceTag(), a);
    expect(isOwnDevice(a), isTrue);
    expect(isOwnDevice('phone'), isFalse); // old stamp = another device
    expect(isOwnDevice('android-00000000'), isFalse);
    expect(Item(kind: ItemKind.note).device, a);
  });

  group('WaitLoop', () {
    http.Response json(Map<String, Object?> m, [int code = 200]) => http.Response(jsonEncode(m), code);

    test('404 (old server) stops silently without syncing', () async {
      var calls = 0, synced = 0;
      final loop = WaitLoop(
        fetch: (since) async {
          calls++;
          return http.Response('', 404);
        },
        onChanged: () async => synced++,
        getSeq: () => 0,
        sleep: (_) async {},
      );
      loop.start();
      await loop.task;
      expect(calls, 1);
      expect(synced, 0);
      expect(loop.unsupported, isTrue);
      expect(loop.active, isFalse);
    });

    test('changed -> sync, with the current seq as "since"; stop ends the loop', () async {
      var seq = 5;
      final sinces = <int>[];
      late WaitLoop loop;
      var synced = 0;
      loop = WaitLoop(
        fetch: (since) async {
          sinces.add(since);
          await Future<void>.delayed(const Duration(milliseconds: 1)); // a real poll yields to the event loop
          return sinces.length == 1 ? json({'seq': 6, 'changed': true}) : json({'seq': 6, 'changed': false});
        },
        onChanged: () async {
          synced++;
          seq = 6;
        },
        getSeq: () => seq,
        sleep: (_) async {},
      );
      loop.start();
      while (sinces.length < 3) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      loop.stop();
      await loop.task;
      expect(synced, 1);
      expect(sinces.take(3), [5, 6, 6]);
      expect(loop.unsupported, isFalse);
    });

    test('errors back off 5 -> 10 -> 20 s and recover', () async {
      final sleeps = <Duration>[];
      var calls = 0;
      late WaitLoop loop;
      loop = WaitLoop(
        fetch: (since) async {
          calls++;
          if (calls <= 3) throw const SocketException('down');
          loop.stop();
          return json({'seq': 1, 'changed': false});
        },
        onChanged: () async {},
        getSeq: () => 0,
        sleep: (d) async => sleeps.add(d),
      );
      loop.start();
      await loop.task;
      expect(sleeps, [const Duration(seconds: 5), const Duration(seconds: 10), const Duration(seconds: 20)]);
    });
  });
}
