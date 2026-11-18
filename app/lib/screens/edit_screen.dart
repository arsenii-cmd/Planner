import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../db.dart';
import '../models.dart';
import '../move.dart';
import '../reminders.dart';
import '../theme.dart';
import 'attachments.dart';

Future<void> openEditor(BuildContext context, Item item, {bool isNew = false}) {
  return Navigator.of(context)
      .push(MaterialPageRoute<void>(builder: (_) => EditScreen(item: item, isNew: isNew)));
}

/// 1 неделя, 2 недели, 5 недель.
String plural(int n, String one, String few, String many) {
  final m10 = n % 10, m100 = n % 100;
  if (m10 == 1 && m100 != 11) return one;
  if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return few;
  return many;
}

Future<String?> pickTimeStr(BuildContext context, String? current) async {
  final parts = (current ?? '09:00').split(':');
  final t = await showTimePicker(
    context: context,
    initialTime: TimeOfDay(hour: int.parse(parts[0]), minute: int.parse(parts[1])),
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: true),
      child: child!,
    ),
  );
  if (t == null) return current;
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

enum _Scope { one, all }

class EditScreen extends StatefulWidget {
  const EditScreen({super.key, required this.item, this.isNew = false});
  final Item item;
  final bool isNew;

  @override
  State<EditScreen> createState() => _EditScreenState();
}

class _EditScreenState extends State<EditScreen> {
  late final _title = TextEditingController(text: widget.item.title);
  late final _body = TextEditingController(text: widget.item.body);
  late String? _date = widget.item.date;
  late String? _start = widget.item.startTime;
  late String? _end = widget.item.endTime;
  late int? _remind = widget.item.remind;
  RepeatUnit? _repeat;
  int _repeatCount = 2;

  List<Item> _series = const [];
  List<Item> _overlaps = const [];

  @override
  void initState() {
    super.initState();
    final sid = widget.item.series;
    if (!widget.isNew && sid != null) {
      LocalDb.instance.seriesItems(sid).then((l) {
        if (!mounted) return;
        setState(() => _series = l);
        _loadOverlaps();
      });
    }
  }

  ItemKind get _kind => widget.item.kind;

  bool _saved = false;

  @override
  void dispose() {
    // A new task/event closed without saving: drop the files attached to it meanwhile.
    if (widget.isNew && !_saved) {
      LocalDb.instance.files(widget.item.id).then((fs) async {
        for (final f in fs) {
          await deleteFileItem(f);
        }
      });
    }
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  String get _heading => switch (_kind) {
        ItemKind.event => 'Событие',
        ItemKind.task => 'Задача',
        ItemKind.note => 'Заметка',
        ItemKind.file => 'Файл',
        ItemKind.folder => 'Папка',
      };

  Future<void> _pickDate() async {
    final initial = _date == null ? DateTime.now() : parseDateKey(_date!);
    final d = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (d != null) setState(() => _date = dateKey(d));
  }

  Future<String?> _pickTime(String? current) => pickTimeStr(context, current);

  Future<_Scope?> _askScope(String action) {
    return showDialog<_Scope>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('$action повторяющееся событие'),
        content: const Text('Это событие — часть серии.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          TextButton(onPressed: () => Navigator.pop(context, _Scope.one), child: const Text('Только это')),
          FilledButton(onPressed: () => Navigator.pop(context, _Scope.all), child: const Text('Всю серию')),
        ],
      ),
    );
  }

  /// Title/body as saved: text typed only into the description gives its first line to the title.
  (String, String) _normalisedText() {
    var title = _title.text.trim();
    var body = _body.text.trim();
    if (title.isEmpty) {
      final lines = body.split('\n');
      title = lines.first.trim();
      body = lines.skip(1).join('\n').trim();
    }
    return (title, body);
  }

  Future<void> _openMove() async {
    final messenger = ScaffoldMessenger.of(context);
    final nav = Navigator.of(context);
    final item = widget.item;
    final series = item.series == null ? <Item>[] : await LocalDb.instance.seriesItems(item.series!);
    if (!mounted) return;
    final unit = item.series == null ? null : inferUnit(series, item);
    final n = item.series == null ? 2 : occurrencesFrom(series, item);
    final r = await showModalBottomSheet<_MoveResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: P.mantle,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => _MoveSheet(
        isEvent: _kind == ItemKind.event,
        inSeries: item.series != null,
        date: _date ?? item.date ?? dateKey(DateTime.now()),
        start: _start,
        end: _end,
        unit: n < 2 ? null : unit,
        count: n < 2 ? 2 : n.clamp(2, kMaxRepeat[unit ?? RepeatUnit.week]!),
      ),
    );
    if (r == null) return;
    final (title, body) = _normalisedText();
    final origDate = item.date ?? r.date;
    final (oT, oB, oD, oS, oE, oR, oSe) =
        (item.title, item.body, item.date, item.startTime, item.endTime, item.remind, item.series);
    void snap() => item
      ..title = oT
      ..body = oB
      ..date = oD
      ..startTime = oS
      ..endTime = oE
      ..remind = oR
      ..series = oSe;
    item
      ..title = title
      ..body = body
      ..remind = _kind == ItemKind.event && r.start != null ? _remind : null;
    final out = moveItems(
      item: item,
      origDate: origDate,
      series: series,
      newDate: r.date,
      start: _kind == ItemKind.event ? r.start : null,
      end: _kind == ItemKind.event ? r.end : null,
      onlyThis: r.onlyThis,
      unit: r.onlyThis ? null : r.unit,
      count: r.count,
    );
    final dupes = r.onlyThis ? <Item>[] : await LocalDb.instance.findDuplicates(out);
    final toRemove = dupes.isEmpty ? <Item>[] : await _confirmDupes(dupes);
    if (toRemove == null) {
      snap();
      return;
    }
    await LocalDb.instance.saveAll([...out, for (final d in toRemove) d..deleted = true]);
    _announce(messenger, toRemove.length);
    nav.pop();
  }

  void _announce(ScaffoldMessengerState m, int removed) {
    if (removed > 0) m.showSnackBar(SnackBar(content: Text('Убрано наложений: $removed')));
  }

  static String _dupeLine(Item d) =>
      '${DateFormat('E, d MMM', 'ru_RU').format(parseDateKey(d.date!))} · ${d.startTime ?? 'весь день'}';

  Widget _dupeBody(List<Item> dupes) {
    final sorted = [...dupes]..sort((a, b) => '${a.date}${a.startTime}'.compareTo('${b.date}${b.startTime}'));
    return SizedBox(
      width: double.maxFinite,
      child: SingleChildScrollView(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          const Text('В эти дни уже есть события с таким же названием:'),
          const SizedBox(height: 8),
          for (final d in sorted.take(8)) Text(_dupeLine(d), style: const TextStyle(fontWeight: FontWeight.w700)),
          if (sorted.length > 8) Text('и ещё ${sorted.length - 8}', style: const TextStyle(color: P.subtext1)),
        ]),
      ),
    );
  }

  /// Asks what to do with [dupes] before saving: the ones to delete, or null to abort.
  Future<List<Item>?> _confirmDupes(List<Item> dupes) async {
    final r = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Наложения: ${dupes.length}'),
        content: _dupeBody(dupes),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, 0), child: const Text('Отмена')),
          TextButton(onPressed: () => Navigator.pop(context, 1), child: const Text('Оставить')),
          FilledButton(onPressed: () => Navigator.pop(context, 2), child: const Text('Удалить наложения')),
        ],
      ),
    );
    return switch (r) {
      1 => <Item>[],
      2 => dupes,
      _ => null,
    };
  }

  Future<void> _loadOverlaps() async {
    final today = dateKey(DateTime.now());
    final tail = _series.where((o) => o.date != null && o.date!.compareTo(today) >= 0).toList();
    final d = tail.isEmpty ? <Item>[] : await LocalDb.instance.findDuplicates(tail);
    if (mounted) setState(() => _overlaps = d);
  }

  Future<void> _showOverlaps() async {
    final messenger = ScaffoldMessenger.of(context);
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Наложения: ${_overlaps.length}'),
        content: _dupeBody(_overlaps),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Закрыть')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Удалить наложения')),
        ],
      ),
    );
    if (remove != true) return;
    final n = _overlaps.length;
    await LocalDb.instance.saveAll([for (final d in _overlaps) d..deleted = true]);
    _announce(messenger, n);
    await _loadOverlaps();
  }

  String? get _seriesSummary {
    final item = widget.item;
    if (item.series == null || item.date == null || _series.isEmpty) return null;
    final unit = inferUnit(_series, item);
    final tail = _series.where((o) => o.date != null && o.date!.compareTo(item.date!) >= 0).toList();
    final every = switch (unit) {
      RepeatUnit.day => 'Каждый день',
      RepeatUnit.week => 'Каждую неделю',
      RepeatUnit.month => 'Каждый месяц',
      null => 'Повторяющееся событие',
    };
    if (tail.length < 2) return '$every · последнее';
    final last = DateFormat('d MMM', 'ru_RU').format(parseDateKey(tail.last.date!));
    return '$every · ещё ${tail.length - 1}, по $last';
  }

  Future<void> _save() async {
    final messenger = ScaffoldMessenger.of(context);
    if (_title.text.trim().isEmpty && _body.text.trim().isEmpty) {
      Navigator.pop(context);
      return;
    }
    final (title, body) = _normalisedText();
    final it = widget.item
      ..title = title
      ..body = body
      ..date = _kind == ItemKind.note ? null : _date
      ..startTime = _kind == ItemKind.event ? _start : null
      ..endTime = _kind == ItemKind.event && _start != null ? _end : null
      ..remind = _kind == ItemKind.event && _start != null ? _remind : null;

    if (widget.isNew && _repeat != null && _repeatCount > 1 && it.date != null) {
      // N occurrences in one series, the chosen day included.
      it.series = const Uuid().v4();
      final all = [
        for (var i = 0; i < _repeatCount; i++)
          i == 0 ? it : it.copyWith(id: const Uuid().v4(), date: shiftDate(it.date!, _repeat!, i)),
      ];
      final dupes = await LocalDb.instance.findDuplicates(all);
      final toRemove = dupes.isEmpty ? <Item>[] : await _confirmDupes(dupes);
      if (toRemove == null) {
        it.series = null;
        return;
      }
      await LocalDb.instance.saveAll([...all, for (final d in toRemove) d..deleted = true]);
      _announce(messenger, toRemove.length);
    } else if (!widget.isNew && it.series != null) {
      final scope = await _askScope('Изменить');
      if (scope == null) return;
      if (scope == _Scope.one) {
        await LocalDb.instance.save(it);
      } else {
        // Same text/time/reminder everywhere; each occurrence keeps its own date and done flag.
        final others = (await LocalDb.instance.seriesItems(it.series!)).where((o) => o.id != it.id);
        final all = [
          it,
          for (final o in others)
            o
              ..title = it.title
              ..body = it.body
              ..startTime = it.startTime
              ..endTime = it.endTime
              ..remind = it.remind,
        ];
        final dupes = await LocalDb.instance.findDuplicates(all);
        final toRemove = dupes.isEmpty ? <Item>[] : await _confirmDupes(dupes);
        if (toRemove == null) return;
        await LocalDb.instance.saveAll([...all, for (final d in toRemove) d..deleted = true]);
        _announce(messenger, toRemove.length);
      }
    } else {
      await LocalDb.instance.save(it);
    }
    _saved = true;
    if (mounted) Navigator.pop(context);
  }

  Future<void> _delete() async {
    if (widget.isNew) {
      Navigator.pop(context);
      return;
    }
    final series = widget.item.series;
    if (series != null) {
      final scope = await _askScope('Удалить');
      if (scope == null) return;
      if (scope == _Scope.one) {
        await LocalDb.instance.remove(widget.item);
      } else {
        final all = await LocalDb.instance.seriesItems(series);
        await LocalDb.instance.saveAll([for (final o in all) o..deleted = true]);
      }
      if (mounted) Navigator.pop(context);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Удалить ${_heading.toLowerCase()}?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok != true) return;
    await LocalDb.instance.remove(widget.item);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final dateLabel = _date == null
        ? 'Выбрать дату'
        : DateFormat('EEEE, d MMMM y', 'ru_RU').format(parseDateKey(_date!));
    final isEvent = _kind == ItemKind.event;
    return Scaffold(
      appBar: AppBar(
        title: Text(_heading),
        actions: [
          if (!widget.isNew)
            IconButton(icon: const Icon(Icons.delete_outline_rounded), onPressed: _delete, tooltip: 'Удалить'),
          Padding(
            padding: const EdgeInsets.only(right: 12, left: 4),
            child: FilledButton.icon(
              onPressed: _save,
              icon: const Icon(Icons.check_rounded, size: 20),
              label: const Text('Готово', style: TextStyle(fontFamily: kFont, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
        TextField(
          controller: _title,
          autofocus: widget.isNew,
          textCapitalization: TextCapitalization.sentences,
          style: const TextStyle(fontFamily: kFont, fontSize: 20, fontWeight: FontWeight.w700),
          decoration: InputDecoration(
            hintText: switch (_kind) {
              ItemKind.event => 'Название события',
              ItemKind.task => 'Что сделать',
              ItemKind.note => 'Заголовок',
              ItemKind.file || ItemKind.folder => 'Название',
            },
            prefixIcon: const Icon(Icons.edit_rounded, color: P.accent, size: 20),
            contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
          ),
        ),
        const SizedBox(height: 12),
        if (_kind != ItemKind.note)
          EnterAnimation(
            child: _Section(children: [
              _Tap(icon: Icons.calendar_today_rounded, text: dateLabel, onTap: _pickDate),
              if (isEvent) ...[
                const Divider(height: 20),
                Row(children: [
                  const Icon(Icons.schedule_rounded, color: P.subtext0, size: 22),
                  const SizedBox(width: 14),
                  _Chip(
                    text: _start ?? 'Весь день',
                    active: _start != null,
                    onTap: () async {
                      final t = await _pickTime(_start);
                      setState(() => _start = t);
                    },
                  ),
                  if (_start != null) ...[
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('→', style: TextStyle(color: P.subtext1)),
                    ),
                    _Chip(
                      text: _end ?? 'конец',
                      active: _end != null,
                      onTap: () async {
                        final t = await _pickTime(_end ?? _start);
                        setState(() => _end = t);
                      },
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: P.subtext1),
                      tooltip: 'Весь день',
                      onPressed: () => setState(() {
                        _start = null;
                        _end = null;
                      }),
                    ),
                  ],
                ]),
              ],
              if (_overlaps.isNotEmpty) ...[
                const Divider(height: 20),
                Pressable(
                  onTap: _showOverlaps,
                  child: Row(children: [
                    const Icon(Icons.warning_amber_rounded, color: P.sand, size: 22),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text('Наложения с другими событиями: ${_overlaps.length}',
                          style: const TextStyle(fontSize: 15, color: P.sand, fontWeight: FontWeight.w700)),
                    ),
                    const Icon(Icons.chevron_right_rounded, color: P.subtext1),
                  ]),
                ),
              ],
              if (widget.item.series != null && !widget.isNew) ...[
                const Divider(height: 20),
                Pressable(
                  onTap: _openMove,
                  child: Row(children: [
                    const Icon(Icons.repeat_rounded, color: P.subtext0, size: 22),
                    const SizedBox(width: 14),
                    Expanded(child: Text(_seriesSummary ?? 'Повторяющееся событие', style: const TextStyle(fontSize: 15))),
                    const Icon(Icons.chevron_right_rounded, color: P.subtext1),
                  ]),
                ),
              ],
              if (!widget.isNew) ...[
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _openMove,
                    icon: const Icon(Icons.event_repeat_rounded, size: 20),
                    label: const Text('Перенести', style: TextStyle(fontFamily: kFont, fontWeight: FontWeight.w700)),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: P.accent,
                      side: const BorderSide(color: P.surface1),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
            ]),
          ),
        if (isEvent)
          AnimatedSize(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            child: _start == null
                ? const SizedBox(width: double.infinity)
                : EnterAnimation(
                    index: 1,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: _Section(children: [
                        const _Label(icon: Icons.notifications_active_rounded, text: 'Напоминание'),
                        const SizedBox(height: 10),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(children: [
                            for (final e in reminderOptions.entries)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: _Chip(
                                  text: e.value.replaceFirst('Без напоминания', 'Нет').replaceFirst('За ', ''),
                                  active: _remind == e.key,
                                  onTap: () => setState(() => _remind = e.key),
                                ),
                              ),
                          ]),
                        ),
                      ]),
                    ),
                  ),
          ),
        if (isEvent && widget.isNew)
          EnterAnimation(
            index: 2,
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: _Section(children: [
                _RepeatPicker(
                  unit: _repeat,
                  count: _repeatCount,
                  date: _date,
                  onChanged: (u, c) => setState(() {
                    _repeat = u;
                    _repeatCount = c;
                  }),
                ),
              ]),
            ),
          ),
        const SizedBox(height: 12),
        EnterAnimation(
          index: 3,
          child: TextField(
            controller: _body,
            minLines: _kind == ItemKind.note ? 12 : 4,
            maxLines: null,
            textCapitalization: TextCapitalization.sentences,
            style: const TextStyle(fontFamily: kFont, fontSize: 15, height: 1.4),
            decoration: InputDecoration(
              hintText: _kind == ItemKind.note ? 'Текст заметки' : 'Описание',
              contentPadding: const EdgeInsets.all(16),
            ),
          ),
        ),
        if (_kind == ItemKind.event || _kind == ItemKind.task) ...[
          const SizedBox(height: 12),
          AttachmentsSection(parentId: widget.item.id),
        ],
      ]),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: P.mantle, borderRadius: BorderRadius.circular(kRadius)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
      );
}

class _Label extends StatelessWidget {
  const _Label({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(children: [
        Icon(icon, color: P.subtext0, size: 22),
        const SizedBox(width: 14),
        Text(text, style: const TextStyle(fontSize: 15)),
      ]);
}

class _Tap extends StatelessWidget {
  const _Tap({required this.icon, required this.text, required this.onTap});
  final IconData icon;
  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: Row(children: [
          Icon(icon, color: P.subtext0, size: 22),
          const SizedBox(width: 14),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
          const Icon(Icons.chevron_right_rounded, color: P.subtext1),
        ]),
      );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.text, required this.active, required this.onTap});
  final String text;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: active ? P.accent : P.surface0,
            borderRadius: BorderRadius.circular(12),
          ),
          child: AnimatedDefaultTextStyle(
            duration: const Duration(milliseconds: 220),
            style: TextStyle(
              fontFamily: kFont,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: active ? P.base : P.text,
            ),
            child: Text(text),
          ),
        ),
      );
}

class _StepButton extends StatelessWidget {
  const _StepButton({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 200),
          opacity: onTap == null ? 0.35 : 1,
          child: Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: P.surface0, borderRadius: BorderRadius.circular(12)),
            child: Icon(icon, color: P.accent),
          ),
        ),
      );
}


class _RepeatPicker extends StatelessWidget {
  const _RepeatPicker({required this.unit, required this.count, required this.date, required this.onChanged});
  final RepeatUnit? unit;
  final int count;
  final String? date;
  final void Function(RepeatUnit? unit, int count) onChanged;

  @override
  Widget build(BuildContext context) {
    final unit = this.unit;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const _Label(icon: Icons.repeat_rounded, text: 'Повтор'),
      const SizedBox(height: 8),
      SizedBox(
        width: double.infinity,
        child: SegmentedButton<RepeatUnit?>(
          showSelectedIcon: false,
          style: _segStyle,
          segments: const [
            ButtonSegment(value: null, label: Text('Нет')),
            ButtonSegment(value: RepeatUnit.day, label: Text('День')),
            ButtonSegment(value: RepeatUnit.week, label: Text('Неделя')),
            ButtonSegment(value: RepeatUnit.month, label: Text('Месяц')),
          ],
          selected: {unit},
          onSelectionChanged: (v) {
            final u = v.first;
            onChanged(u, u == null ? count : count.clamp(2, kMaxRepeat[u]!));
          },
        ),
      ),
      AnimatedSize(
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        child: unit == null || date == null
            ? const SizedBox(width: double.infinity)
            : Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Row(children: [
                  _StepButton(
                    icon: Icons.remove_rounded,
                    onTap: count > 2 ? () => onChanged(unit, count - 1) : null,
                  ),
                  SizedBox(
                    width: 110,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
                      child: Text(
                        switch (unit) {
                          RepeatUnit.day => '$count ${plural(count, 'день', 'дня', 'дней')}',
                          RepeatUnit.week => '$count ${plural(count, 'неделя', 'недели', 'недель')}',
                          RepeatUnit.month => '$count ${plural(count, 'месяц', 'месяца', 'месяцев')}',
                        },
                        key: ValueKey('$unit$count'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                  _StepButton(
                    icon: Icons.add_rounded,
                    onTap: count < kMaxRepeat[unit]! ? () => onChanged(unit, count + 1) : null,
                  ),
                  Expanded(
                    child: Text(
                      'по ${DateFormat('d MMM', 'ru_RU').format(parseDateKey(shiftDate(date!, unit, count - 1)))}',
                      textAlign: TextAlign.end,
                      style: const TextStyle(color: P.subtext1),
                    ),
                  ),
                ]),
              ),
      ),
    ]);
  }
}

final _segStyle = SegmentedButton.styleFrom(
  backgroundColor: P.surface0,
  selectedBackgroundColor: P.accent,
  selectedForegroundColor: P.base,
  foregroundColor: P.text,
  side: const BorderSide(color: P.surface1),
  textStyle: const TextStyle(fontFamily: kFont, fontWeight: FontWeight.w700),
);

class _MoveResult {
  const _MoveResult(this.date, this.start, this.end, this.onlyThis, this.unit, this.count);
  final String date;
  final String? start, end;
  final bool onlyThis;
  final RepeatUnit? unit;
  final int count;
}

class _MoveSheet extends StatefulWidget {
  const _MoveSheet({
    required this.isEvent,
    required this.inSeries,
    required this.date,
    required this.start,
    required this.end,
    required this.unit,
    required this.count,
  });
  final bool isEvent, inSeries;
  final String date;
  final String? start, end;
  final RepeatUnit? unit;
  final int count;

  @override
  State<_MoveSheet> createState() => _MoveSheetState();
}

class _MoveSheetState extends State<_MoveSheet> {
  late String _date = widget.date;
  late String? _start = widget.start;
  late String? _end = widget.end;
  late RepeatUnit? _unit = widget.unit;
  late int _count = widget.count;
  bool _onlyThis = false;

  Future<void> _pickDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: parseDateKey(_date),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (d != null) setState(() => _date = dateKey(d));
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final bottom = mq.viewInsets.bottom > 0 ? mq.viewInsets.bottom : mq.viewPadding.bottom;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16, 10, 16, 16 + bottom),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(color: P.surface1, borderRadius: BorderRadius.circular(2)),
          ),
        ),
        const SizedBox(height: 14),
        const Text('Перенести', style: TextStyle(fontFamily: kFont, fontSize: 20, fontWeight: FontWeight.w700)),
        const SizedBox(height: 14),
        _Section(children: [
          _Tap(
            icon: Icons.calendar_today_rounded,
            text: DateFormat('EEEE, d MMMM y', 'ru_RU').format(parseDateKey(_date)),
            onTap: _pickDate,
          ),
          if (widget.isEvent) ...[
            const Divider(height: 20),
            Row(children: [
              const Icon(Icons.schedule_rounded, color: P.subtext0, size: 22),
              const SizedBox(width: 14),
              _Chip(
                text: _start ?? 'Весь день',
                active: _start != null,
                onTap: () async {
                  final t = await pickTimeStr(context, _start);
                  setState(() => _start = t);
                },
              ),
              if (_start != null) ...[
                const Padding(padding: EdgeInsets.symmetric(horizontal: 8), child: Text('→', style: TextStyle(color: P.subtext1))),
                _Chip(
                  text: _end ?? 'конец',
                  active: _end != null,
                  onTap: () async {
                    final t = await pickTimeStr(context, _end ?? _start);
                    setState(() => _end = t);
                  },
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: P.subtext1),
                  tooltip: 'Весь день',
                  onPressed: () => setState(() {
                    _start = null;
                    _end = null;
                  }),
                ),
              ],
            ]),
          ],
        ]),
        if (widget.inSeries) ...[
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: SegmentedButton<bool>(
              showSelectedIcon: false,
              style: _segStyle,
              segments: const [
                ButtonSegment(value: true, label: Text('Только это')),
                ButtonSegment(value: false, label: Text('Это и следующие')),
              ],
              selected: {_onlyThis},
              onSelectionChanged: (v) => setState(() => _onlyThis = v.first),
            ),
          ),
        ],
        if (widget.isEvent)
          AnimatedSize(
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            child: _onlyThis
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: _Section(children: [
                      _RepeatPicker(
                        unit: _unit,
                        count: _count,
                        date: _date,
                        onChanged: (u, c) => setState(() {
                          _unit = u;
                          _count = c;
                        }),
                      ),
                    ]),
                  ),
          ),
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, _MoveResult(_date, _start, _end, _onlyThis, _unit, _count)),
            child: const Text('Перенести', style: TextStyle(fontFamily: kFont, fontWeight: FontWeight.w700)),
          ),
        ),
      ]),
    );
  }
}
