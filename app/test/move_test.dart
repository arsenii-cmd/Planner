import 'package:flutter_test/flutter_test.dart';
import 'package:planner/models.dart';
import 'package:planner/move.dart';

Item ev(String id, String date, {String? series, bool done = false}) =>
    Item(id: id, kind: ItemKind.event, title: 't', date: date, startTime: '10:00', series: series, done: done);

void main() {
  test('shiftDate day', () {
    expect(shiftDate('2026-10-30', RepeatUnit.day, 3), '2026-11-02');
    expect(shiftDate('2026-12-31', RepeatUnit.day, 1), '2027-01-01');
  });

  test('non-series move without repeat', () {
    final a = ev('a', '2026-10-01');
    final (r, trash) = moveItems(item: a, origDate: '2026-10-01', series: [], newDate: '2026-10-05', start: '12:00', end: '13:00');
    expect(trash, isEmpty);
    expect(r.length, 1);
    expect(r.first.date, '2026-10-05');
    expect(r.first.startTime, '12:00');
    expect(r.first.series, isNull);
  });

  test('non-series becomes repeating', () {
    var k = 0;
    final a = ev('a', '2026-10-01');
    final (r, _) = moveItems(
        item: a, origDate: '2026-10-01', series: [], newDate: '2026-10-05', unit: RepeatUnit.week, count: 3, newId: () => 'n${k++}');
    expect(r.map((e) => e.date), ['2026-10-05', '2026-10-12', '2026-10-19']);
    expect(r.first.id, 'a');
    expect(r.every((e) => e.series == 'n0'), isTrue);
  });

  test('only this keeps series', () {
    final s = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-08', series: 'S')];
    final (r, trash) = moveItems(item: s[1], origDate: '2026-10-08', series: s, newDate: '2026-10-09', onlyThis: true);
    expect(trash, isEmpty);
    expect(r.length, 1);
    expect(r.first.series, 'S');
    expect(r.first.date, '2026-10-09');
  });

  test('tail shrinks, extends and keeps done', () {
    var k = 0;
    final s = [
      ev('a', '2026-10-01', series: 'S'),
      ev('b', '2026-10-08', series: 'S', done: true),
      ev('c', '2026-10-15', series: 'S'),
      ev('d', '2026-10-22', series: 'S'),
    ];
    final (shrink, trash) = moveItems(
        item: s[1], origDate: '2026-10-08', series: s, newDate: '2026-10-09', unit: RepeatUnit.week, count: 2);
    expect(trash, ['d']);
    expect(shrink.first.done, isTrue);
    expect(shrink[1].id, 'c');
    expect(shrink[1].date, '2026-10-16');

    final s2 = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-08', series: 'S')];
    final (grow, _) = moveItems(
        item: s2[0], origDate: '2026-10-01', series: s2, newDate: '2026-10-01', unit: RepeatUnit.day, count: 4, newId: () => 'n${k++}');
    expect(grow.map((e) => e.date), ['2026-10-01', '2026-10-02', '2026-10-03', '2026-10-04']);
    expect(grow[2].done, isFalse);
    expect(grow[3].series, 'S');
  });

  test('single remaining occurrence loses series', () {
    final s = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-08', series: 'S')];
    final (r, trash) = moveItems(item: s[0], origDate: '2026-10-01', series: s, newDate: '2026-10-02');
    expect(r.first.series, isNull);
    expect(trash, ['b']);
    final s3 = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-08', series: 'S')];
    final (r3, _) = moveItems(item: s3[1], origDate: '2026-10-08', series: s3, newDate: '2026-10-09');
    expect(r3.first.series, 'S');
  });

  test('inferUnit and count', () {
    final s = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-02', series: 'S'), ev('c', '2026-10-03', series: 'S')];
    expect(inferUnit(s, s[0]), RepeatUnit.day);
    expect(inferUnit(s, s[2]), RepeatUnit.day);
    expect(occurrencesFrom(s, s[1]), 2);
    final m = [ev('a', '2026-10-01'), ev('b', '2026-11-01')];
    expect(inferUnit(m, m[0]), RepeatUnit.month);
  });

  test('duplicatesOf', () {
    final placed = [ev('a', '2026-10-01', series: 'S'), ev('b', '2026-10-08', series: 'S')]
      ..forEach((e) => e.title = 'ЕГЭ');
    Item c(String id, String date, {String title = '  егэ ', String? series, bool done = false, ItemKind kind = ItemKind.event}) =>
        Item(id: id, kind: kind, title: title, date: date, series: series, done: done);
    final dupe = c('x', '2026-10-01', series: 'T');
    final r = duplicatesOf(placed, [
      dupe,
      c('d', '2026-10-01', done: true),
      c('t', '2026-10-01', title: 'other'),
      c('s', '2026-10-08', series: 'S'),
      c('k', '2026-10-08', kind: ItemKind.task),
      c('o', '2026-10-02'),
    ]);
    expect(r.map((e) => e.id), ['x']);
  });
}
