// Review screen shown after the Google scanner: reorder, rotate, delete, add pages,
// then save to the Cloud or send the PDF straight to Telegram / any app.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../files.dart';
import '../models.dart';
import 'mlkit_scan.dart';
import 'pdf_builder.dart';

const _channel = MethodChannel('dev.arco.planner/files');
const _telegramPkg = 'org.telegram.messenger';
const _tejarPkg = 'com.tejar.messenger.web';

class _Page {
  _Page(this.path);
  final String path;
  int turns = 0;
  final key = UniqueKey();
}

class ScanReviewScreen extends StatefulWidget {
  const ScanReviewScreen({super.key, required this.imagePaths, required this.parent});
  final List<String> imagePaths;
  final String? parent;

  @override
  State<ScanReviewScreen> createState() => _ScanReviewScreenState();
}

class _ScanReviewScreenState extends State<ScanReviewScreen> {
  late final List<_Page> _pages = widget.imagePaths.map(_Page.new).toList();
  final _pageCtl = PageController();
  final _thumbCtl = ScrollController();
  final _name = TextEditingController(text: 'Скан ${DateFormat('dd.MM.yyyy HH-mm').format(DateTime.now())}');
  final _tempFiles = <String>[];
  int _index = 0;
  bool _busy = false;
  bool _done = false;
  bool _tg = false, _tejar = false;

  @override
  void initState() {
    super.initState();
    _probe();
  }

  Future<void> _probe() async {
    Future<bool> has(String pkg) async {
      try {
        return await _channel.invokeMethod<bool>('isInstalled', {'package': pkg}) ?? false;
      } catch (_) {
        return false;
      }
    }

    final tg = await has(_telegramPkg), tj = await has(_tejarPkg);
    if (!mounted) return;
    setState(() {
      _tg = tg;
      _tejar = tj;
    });
  }

  @override
  void dispose() {
    _pageCtl.dispose();
    _thumbCtl.dispose();
    _name.dispose();
    for (final f in [..._tempFiles, ..._pages.map((e) => e.path)]) {
      File(f).delete().catchError((_) => File(f));
    }
    super.dispose();
  }

  void _toast(String text, {SnackBarAction? action}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), action: action));
  }

  String get _title {
    final base = _name.text.trim().replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '').trim();
    final safe = base.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return '${safe.isEmpty ? 'Скан' : safe}.pdf';
  }

  Future<File> _makePdf() async {
    final specs = <PdfPageSpec>[];
    for (final pg in _pages) {
      specs.add(PdfPageSpec(await File(pg.path).readAsBytes(), pg.turns));
    }
    final bytes = await buildScanPdf(specs);
    final dir = await getTemporaryDirectory();
    final f = File(p.join(dir.path, 'scan_${DateTime.now().microsecondsSinceEpoch}.pdf'));
    await f.writeAsBytes(bytes, flush: true);
    _tempFiles.add(f.path);
    return f;
  }

  Future<void> _run(Future<void> Function() job, String error) async {
    if (_busy || _pages.isEmpty) return;
    setState(() => _busy = true);
    try {
      await job();
    } catch (_) {
      if (mounted) _toast(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveToCloud() => _run(() async {
        final f = await _makePdf();
        final item = await FileService.instance.addBytes(await f.readAsBytes(), _title, widget.parent);
        _done = true;
        if (mounted) Navigator.of(context).pop<Item>(item);
      }, 'Не удалось сохранить PDF');

  Future<void> _sendTo(String pkg) => _run(() async {
        final f = await _makePdf();
        await _channel.invokeMethod<void>('shareToPackage', {
          'path': f.path,
          'name': _title,
          'mime': 'application/pdf',
          'package': pkg,
        });
      }, 'Не удалось отправить PDF');

  Future<void> _more() => _run(() async {
        final f = await _makePdf();
        await SharePlus.instance.share(ShareParams(
          files: [XFile(f.path, mimeType: 'application/pdf')],
          fileNameOverrides: [_title],
        ));
      }, 'Не удалось поделиться PDF');

  Future<void> _addPages() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final paths = await scanImages(context);
      if (paths != null && paths.isNotEmpty && mounted) {
        setState(() => _pages.addAll(paths.map(_Page.new)));
        _jumpTo(_pages.length - 1);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _jumpTo(int i) {
    setState(() => _index = i);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_pageCtl.hasClients) _pageCtl.animateToPage(i, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      if (_thumbCtl.hasClients) {
        final target = (i * 72.0 - 120).clamp(0.0, _thumbCtl.position.maxScrollExtent);
        _thumbCtl.animateTo(target, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  void _rotate() {
    if (_pages.isEmpty) return;
    setState(() => _pages[_index].turns = (_pages[_index].turns + 1) % 4);
  }

  void _delete(int i) {
    final removed = _pages[i];
    final wasIndex = _index;
    setState(() {
      _pages.removeAt(i);
      if (_index >= _pages.length) _index = (_pages.length - 1).clamp(0, 1 << 30);
    });
    if (_pageCtl.hasClients && _pages.isNotEmpty) _pageCtl.jumpToPage(_index);
    _toast(
      'Страница удалена',
      action: SnackBarAction(
        label: 'Отменить',
        onPressed: () {
          if (!mounted) return;
          setState(() => _pages.insert(i.clamp(0, _pages.length), removed));
          _jumpTo(wasIndex.clamp(0, _pages.length - 1));
        },
      ),
    );
  }

  Future<void> _confirmExit() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Выйти без сохранения?'),
        content: const Text('Отсканированные страницы будут потеряны.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Остаться')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Выйти')),
        ],
      ),
    );
    if (leave == true && mounted) {
      setState(() => _done = true);
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canAct = !_busy && _pages.isNotEmpty;
    return PopScope(
      canPop: _done || _pages.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) _confirmExit();
      },
      child: Scaffold(
        appBar: AppBar(
          title: TextField(
            controller: _name,
            enabled: !_busy,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              border: InputBorder.none,
              hintText: 'Имя файла',
              suffixText: '.pdf',
              prefixIcon: Icon(Icons.edit_outlined, size: 18),
            ),
          ),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: Text(
                  _pages.isEmpty ? 'Нет страниц' : '${_index + 1} / ${_pages.length}',
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
            ),
          ],
          bottom: _busy ? const PreferredSize(preferredSize: Size.fromHeight(3), child: LinearProgressIndicator(minHeight: 3)) : null,
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(child: _pages.isEmpty ? _empty() : _viewer()),
              if (_pages.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      TextButton.icon(onPressed: canAct ? _rotate : null, icon: const Icon(Icons.rotate_right_rounded), label: const Text('Повернуть')),
                      const SizedBox(width: 8),
                      TextButton.icon(onPressed: canAct ? () => _delete(_index) : null, icon: const Icon(Icons.delete_outline_rounded), label: const Text('Удалить')),
                    ],
                  ),
                ),
              _thumbs(cs),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                child: Text(
                  'Обрезать страницу можно в сканере Google до нажатия «Готово»',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              _actions(canAct),
            ],
          ),
        ),
      ),
    );
  }

  Widget _empty() => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Страниц не осталось'),
            const SizedBox(height: 12),
            FilledButton.icon(onPressed: _busy ? null : _addPages, icon: const Icon(Icons.add_a_photo_outlined), label: const Text('Сканировать')),
          ],
        ),
      );

  Widget _viewer() => PageView.builder(
        controller: _pageCtl,
        itemCount: _pages.length,
        onPageChanged: (i) => setState(() => _index = i),
        itemBuilder: (_, i) {
          final pg = _pages[i];
          return Padding(
            key: pg.key,
            padding: const EdgeInsets.all(12),
            child: InteractiveViewer(
              maxScale: 5,
              child: Center(
                child: RotatedBox(
                  quarterTurns: pg.turns,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.file(File(pg.path), fit: BoxFit.contain),
                  ),
                ),
              ),
            ),
          );
        },
      );

  Widget _thumbs(ColorScheme cs) {
    return SizedBox(
      height: 92,
      child: Row(
        children: [
          Expanded(
            child: ReorderableListView.builder(
              scrollController: _thumbCtl,
              scrollDirection: Axis.horizontal,
              buildDefaultDragHandles: false,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              itemCount: _pages.length,
              proxyDecorator: (child, _, _) => Material(color: Colors.transparent, elevation: 6, child: child),
              onReorderItem: (from, to) {
                if (from == to) return;
                setState(() {
                  final current = _pages[_index];
                  _pages.insert(to, _pages.removeAt(from));
                  _index = _pages.indexOf(current);
                });
                if (_pageCtl.hasClients) _pageCtl.jumpToPage(_index);
              },
              itemBuilder: (_, i) {
                final pg = _pages[i];
                final selected = i == _index;
                return ReorderableDelayedDragStartListener(
                  key: pg.key,
                  index: i,
                  child: GestureDetector(
                    onTap: () => _jumpTo(i),
                    child: Container(
                      width: 60,
                      margin: const EdgeInsets.only(right: 12),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: selected ? cs.primary : cs.outlineVariant, width: selected ? 2 : 1),
                        color: cs.surfaceContainerHigh,
                      ),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: RotatedBox(
                                quarterTurns: pg.turns,
                                child: Image.file(File(pg.path), fit: BoxFit.cover, cacheWidth: 160),
                              ),
                            ),
                          ),
                          Positioned(
                            left: 3,
                            bottom: 3,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(4)),
                              child: Text('${i + 1}', style: const TextStyle(fontSize: 11, color: Colors.white)),
                            ),
                          ),
                          Positioned(
                            right: -6,
                            top: -6,
                            child: GestureDetector(
                              onTap: _busy ? null : () => _delete(i),
                              child: Container(
                                width: 22,
                                height: 22,
                                decoration: BoxDecoration(color: cs.surfaceContainerHighest, shape: BoxShape.circle, border: Border.all(color: cs.outlineVariant)),
                                child: Icon(Icons.close_rounded, size: 14, color: cs.onSurface),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: InkWell(
              onTap: _busy ? null : _addPages,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                width: 60,
                height: 80,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: cs.primary.withValues(alpha: 0.6)),
                ),
                child: Icon(Icons.add_rounded, color: cs.primary, size: 28),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _actions(bool canAct) {
    Widget direct(String label, IconData icon, String pkg) => Expanded(
          child: OutlinedButton.icon(
            onPressed: canAct ? () => _sendTo(pkg) : null,
            icon: Icon(icon),
            label: Text(label),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          ),
        );
    final gap = const SizedBox(width: 8);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: canAct ? _saveToCloud : null,
                  icon: const Icon(Icons.cloud_upload_outlined),
                  label: const Text('В Облако'),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              if (_tg) ...[direct('Telegram', Icons.send_rounded, _telegramPkg), gap],
              if (_tejar) ...[direct('Tejar', Icons.send_rounded, _tejarPkg), gap],
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: canAct ? _more : null,
                  icon: const Icon(Icons.share_outlined),
                  label: const Text('Ещё…'),
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
