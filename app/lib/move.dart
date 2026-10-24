import 'package:uuid/uuid.dart';

import 'models.dart';

const kMaxRepeat = {RepeatUnit.day: 366, RepeatUnit.week: 52, RepeatUnit.month: 24};

/// Repeat unit guessed from the gap between [item] and its neighbour in [series]
/// (ordered by date): 1 day -> day, 7 -> week, else month. Null when there is no neighbour.
RepeatUnit? inferUnit(List<Item> series, Item item) {
  final i = series.indexWhere((o) => o.id == item.id);
  if (i < 0 || series.length < 2 || item.date == null) return null;
  final other = i + 1 < series.length ? series[i + 1] : series[i - 1];
  if (other.date == null) return null;
  final gap = parseDateKey(other.date!).difference(parseDateKey(item.date!)).inDays.abs();
  return gap == 1
      ? RepeatUnit.day
      : gap == 7
          ? RepeatUnit.week
          : RepeatUnit.month;
}

/// Occurrences of [series] on or after [item]'s date (including it).
int occurrencesFrom(List<Item> series, Item item) =>
    series.where((o) => o.date != null && o.date!.compareTo(item.date!) >= 0).length;

/// Rebuilds the series from [item] onward (or just moves [item] when [onlyThis]).
/// [item] carries the edited title/body/remind and its ORIGINAL date in [origDate];
/// [series] is the stored series (non-deleted, ordered by date; empty for a one-off).
/// Returns every item that has to be saved (moved, created and soft-deleted ones).
List<Item> moveItems({
  required Item item,
  required String origDate,
  required List<Item> series,
  required String newDate,
  String? start,
  String? end,
  bool onlyThis = false,
  RepeatUnit? unit,
  int count = 1,
  String Function()? newId,
}) {
  final genId = newId ?? () => const Uuid().v4();
  void place(Item o, String date) {
    o
      ..date = date
      ..startTime = start
      ..endTime = start != null ? end : null;
  }

  if (onlyThis && item.series != null) {
    place(item, newDate);
    return [item];
  }

  final n = unit == null ? 1 : count < 1 ? 1 : count;
  final tail = [
    item,
    ...series.where((o) => o.id != item.id && o.date != null && o.date!.compareTo(origDate) >= 0),
  ];
  final earlier = series.where((o) => o.id != item.id && o.date != null && o.date!.compareTo(origDate) < 0).length;
  var seriesId = item.series ?? (n > 1 ? genId() : null);
  if (earlier == 0 && n == 1) seriesId = null;

  final out = <Item>[];
  for (var i = 0; i < n; i++) {
    final date = unit == null ? newDate : shiftDate(newDate, unit, i);
    final Item o;
    if (i < tail.length) {
      o = tail[i];
      if (o.id != item.id) {
        o
          ..title = item.title
          ..body = item.body
          ..remind = item.remind;
      }
    } else {
      o = item.copyWith(id: genId())..done = false;
    }
    place(o, date);
    o.series = seriesId;
    out.add(o);
  }
  for (var i = n; i < tail.length; i++) {
    out.add(tail[i]..deleted = true);
  }
  return out;
}

String _norm(String t) => t.trim().toLowerCase().split(RegExp(r'\s+')).join(' ');

/// Events from [candidates] that duplicate [placed] series occurrences: same date and
/// normalised title, not done, not deleted, and not part of the same series.
List<Item> duplicatesOf(List<Item> placed, List<Item> candidates) {
  final live = placed.where((o) => !o.deleted && o.series != null && o.date != null).toList();
  final seriesIds = {for (final o in live) o.series};
  final keys = {for (final o in live) '${o.date}|${_norm(o.title)}'};
  return [
    for (final c in candidates)
      if (c.kind == ItemKind.event &&
          !c.deleted &&
          !c.done &&
          c.date != null &&
          !seriesIds.contains(c.series) &&
          keys.contains('${c.date}|${_norm(c.title)}'))
        c
  ];
}
