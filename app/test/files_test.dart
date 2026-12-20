import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:planner/crypto.dart';
import 'package:planner/models.dart';

void main() {
  final crypto = CloudCrypto(List<int>.generate(32, (i) => i));

  test('encryptBytes/decryptBytes round trip, raw nonce||ct||tag', () async {
    final plain = Uint8List.fromList(List.generate(1000, (i) => i % 256));
    final enc = await crypto.encryptBytes(plain);
    expect(enc.length, 12 + plain.length + 16);
    expect(await crypto.decryptBytes(enc), plain);
    expect(await crypto.encryptBytes(plain), isNot(enc)); // fresh nonce
    enc[20] ^= 1;
    expect(() => crypto.decryptBytes(enc), throwsA(anything));
  });

  test('wire round trip keeps parent, meta and trash timestamp (cloud + LAN)', () async {
    final it = Item(id: 'f1', kind: ItemKind.file, title: 'a.docx', parent: 'p1',
        trashed: 123, meta: {'mime': 'x', 'size': 5});
    for (final c in [crypto, null]) {
      final wire = await it.toWire(c);
      if (c != null) {
        expect(wire.containsKey('parent'), isFalse);
        expect(wire.containsKey('trashed'), isFalse);
        final payload = await c.decryptField(wire['blob'] as String);
        expect(payload['trashed'], 123);
        payload.remove('trashed');
        final legacy = {...wire, 'blob': await c.encryptField(payload)};
        expect((await Item.fromWire(legacy, c)).trashed, 0);
      }
      final back = await Item.fromWire(wire, c);
      expect(back.kind, ItemKind.file);
      expect(back.parent, 'p1');
      expect(back.meta, {'mime': 'x', 'size': 5});
      expect(back.fileSize, 5);
      expect(back.trashed, 123);
    }
    final row = Item.fromRow(it.toRow(dirty: true));
    expect(row.meta, {'mime': 'x', 'size': 5});
    expect(Item.fromJson({...it.toJson(), 'meta': {'size': 1}, 'parent': null}).meta, {'size': 1});
  });
}
