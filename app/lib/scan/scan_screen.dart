import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart' show ShareParams, SharePlus;

import '../cloud.dart';
import '../files.dart';
import '../models.dart';
import 'crop_screen.dart';
import 'edge_detect.dart';
import 'live_outline.dart';
import 'scan_pdf.dart';

Future<void> scanToCloud(BuildContext context, String? parent) async {
  try {
    final directory = await (await getTemporaryDirectory()).createTemp('scan-');
    if (!context.mounted) {
      await directory.delete();
      return;
    }
    final item = await Navigator.of(context).push<Item>(
      MaterialPageRoute(
        builder: (_) => _ScanScreen(directory: directory, parent: parent),
      ),
    );
    if (item != null && context.mounted) {
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text('Сохранено в Облако: ${item.title}'),
          action: SnackBarAction(
            label: 'Поделиться',
            onPressed: () async {
              try {
                await CloudActions.share(item);
              } catch (_) {
                if (messenger.mounted) {
                  messenger.showSnackBar(
                    const SnackBar(content: Text('Не удалось поделиться PDF')),
                  );
                }
              }
            },
          ),
        ),
      );
    }
  } on FileSystemException {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Не удалось открыть хранилище сканера')),
      );
    }
  }
}

class _Page {
  _Page(this.source, String output, this.photo)
    : corners = photo.corners,
      previews = {ScanFilter.enhanced: output};
  final String source;
  final Map<ScanFilter, String> previews;
  String get output => previews[filter]!;
  final ScanPhoto photo;
  List<math.Point<double>> corners;
  var filter = ScanFilter.enhanced;
  var turns = 0;
}

enum _PageAction { crop, rotate, retake, delete }

const _filterLabels = {
  ScanFilter.enhanced: 'Улучшенный',
  ScanFilter.color: 'Цвет',
  ScanFilter.original: 'Оригинал',
  ScanFilter.blackAndWhite: 'Ч/Б документ',
  ScanFilter.grayscale: 'Оттенки серого',
};

const _reviewRowHeight = 124.0;

class _ScanScreen extends StatefulWidget {
  const _ScanScreen({required this.directory, required this.parent});
  final Directory directory;
  final String? parent;

  @override
  State<_ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<_ScanScreen> with WidgetsBindingObserver {
  final _pages = <_Page>[];
  final _live = LiveOutline();
  final _batchScroll = ScrollController();
  final _reviewScroll = ScrollController(keepScrollOffset: false);
  CameraController? _camera;
  Future<void>? _closingCamera;
  Future<void>? _work;
  String? _cameraError;
  String? _progress;
  _Page? _retaking;
  _Page? _selected;
  var _nextFile = 0;
  var _takingPhotos = true;
  var _foreground = true;
  var _openingCamera = false;

  bool get _canOpenCamera =>
      mounted && _takingPhotos && _foreground && _progress == null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_openCamera());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      unawaited(_openCamera());
    } else if (_camera != null) {
      setState(() => unawaited(_closeCamera()));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_closeCamera());
    _live.dispose();
    _batchScroll.dispose();
    _reviewScroll.dispose();
    final directory = widget.directory;
    unawaited(
      (_work ?? Future<void>.value()).whenComplete(
        () => _discard(directory, recursive: true),
      ),
    );
    super.dispose();
  }

  Future<void> _openCamera() async {
    if (!_canOpenCamera ||
        _openingCamera ||
        _camera != null ||
        _cameraError != null) {
      return;
    }
    _openingCamera = true;
    CameraController? candidate;
    try {
      await _closingCamera;
      if (!_canOpenCamera) return;
      final cameras = await availableCameras();
      if (!_canOpenCamera) return;
      if (cameras.isEmpty) {
        _cameraError =
            'Камера не найдена. Можно импортировать фото из галереи.';
        return;
      }
      final back = cameras.firstWhere(
        (camera) => camera.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      candidate = CameraController(
        back,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      await candidate.initialize();
      if (!_canOpenCamera) return;
      await _live.start(candidate);
      if (_canOpenCamera) _camera = candidate;
    } on CameraException catch (e) {
      _cameraError = switch (e.code) {
        'CameraAccessDenied' ||
        'CameraAccessDeniedWithoutPrompt' ||
        'CameraAccessRestricted' => 'Нет доступа к камере. Разреши доступ в настройках Planner или импортируй фото из галереи.',
        _ => 'Не удалось открыть камеру. Попробуй ещё раз или импортируй фото из галереи.',
      };
    } catch (e) {
      debugPrint('scan camera start: ${e.runtimeType}');
      _cameraError = 'Не удалось запустить предпросмотр. Попробуй ещё раз или импортируй фото из галереи.';
    } finally {
      if (candidate != null && !identical(candidate, _camera)) {
        await _disposeCamera(candidate);
      }
      _openingCamera = false;
      if (mounted && _takingPhotos) setState(() {});
      if (candidate != null &&
          _camera == null &&
          _cameraError == null &&
          _canOpenCamera) {
        unawaited(_openCamera());
      }
    }
  }

  Future<void> _disposeCamera(CameraController camera) async {
    _live.detach(camera);
    try {
      if (camera.value.isStreamingImages) await camera.stopImageStream();
    } on CameraException catch (e) {
      debugPrint('scan camera stop stream: ${e.code}');
    }
    try {
      await camera.dispose();
    } on CameraException catch (e) {
      debugPrint('scan camera dispose: ${e.code}');
    }
  }

  Future<void> _closeCamera() async {
    final camera = _camera;
    _camera = null;
    if (camera != null) _closingCamera = _disposeCamera(camera);
    await _closingCamera;
  }

  void _review([_Page? page]) {
    setState(() {
      _takingPhotos = false;
      _retaking = null;
      _selected = page;
      unawaited(_closeCamera());
    });
    if (page != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final index = _pages.indexOf(page);
        if (!mounted || !_reviewScroll.hasClients || index < 0) return;
        _reviewScroll.jumpTo(
          math.min(
            index * _reviewRowHeight,
            _reviewScroll.position.maxScrollExtent,
          ),
        );
      });
    }
  }

  void _showLatestThumbnail() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _batchScroll.hasClients) {
        _batchScroll.jumpTo(_batchScroll.position.maxScrollExtent);
      }
    });
  }

  void _takeMore([_Page? page]) {
    setState(() {
      _retaking = page;
      _takingPhotos = true;
      _cameraError = null;
    });
    unawaited(_openCamera());
  }

  void _toast(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  void _run(String progress, String error, Future<void> Function() work) {
    if (_progress != null) return;
    _live.pause(true);
    setState(() => _progress = progress);
    _work = _perform(error, work);
  }

  Future<void> _perform(String error, Future<void> Function() work) async {
    try {
      await work();
    } on FileException catch (e) {
      if (mounted) _toast(e.message);
    } catch (e) {
      debugPrint('scan operation failed: ${e.runtimeType}');
      if (mounted) _toast(error);
    } finally {
      if (mounted) {
        _live.pause(false);
        setState(() => _progress = null);
        unawaited(_openCamera());
      }
    }
  }

  String _newPath(String extension) =>
      p.join(widget.directory.path, '${_nextFile++}.$extension');

  Future<_Page> _prepare(
    String input, {
    bool allowPlatformDecoder = false,
    PreviewDetection? hint,
  }) async {
    final source = _newPath('jpg');
    final output = _newPath('jpg');
    try {
      try {
        final photo = await compute(prepareScanPhoto, (
          input,
          source,
          output,
          hint,
        ));
        return _Page(source, output, photo);
      } on UnreadableScanPhoto {
        if (!allowPlatformDecoder) rethrow;
        final decoded = _newPath('png');
        try {
          await _decodeImport(input, decoded);
          final photo = await compute(prepareScanPhoto, (
            decoded,
            source,
            output,
            null,
          ));
          return _Page(source, output, photo);
        } finally {
          await _discard(File(decoded));
        }
      }
    } catch (_) {
      await _discard(File(source));
      await _discard(File(output));
      rethrow;
    }
  }

  void _capture() {
    final camera = _camera;
    if (camera == null) return;
    final hint = _live.captureHint;
    _run(
      'Обрабатываю снимок…',
      'Не удалось обработать снимок. Попробуй снять страницу ещё раз.',
      () async {
        final shot = await camera.takePicture();
        try {
          final page = await _prepare(shot.path, hint: hint);
          if (!mounted) return;
          final old = _retaking;
          setState(() {
            if (old == null) {
              _pages.add(page);
            } else {
              _pages[_pages.indexOf(old)] = page;
              _retaking = null;
            }
          });
          if (old != null) {
            await _dropPage(old);
          } else {
            _showLatestThumbnail();
          }
        } finally {
          await _discard(File(shot.path));
        }
      },
    );
  }

  void _import() =>
      _run('Импортирую фото…', 'Не удалось импортировать фото.', () async {
        await _closeCamera();
        if (!mounted) return;
        final files = await FilePicker.pickFiles(type: FileType.image);
        var failed = 0;
        for (final item in files) {
          final path = item.path;
          if (path == null) {
            failed++;
            continue;
          }
          try {
            if (mounted) {
              final page = await _prepare(path, allowPlatformDecoder: true);
              if (mounted) setState(() => _pages.add(page));
            }
          } catch (_) {
            failed++;
          } finally {
            final cache = p.join(widget.directory.parent.path, 'file_picker');
            if (p.isWithin(cache, path)) {
              await _discard(File(path));
              if (p.equals(p.dirname(p.dirname(path)), cache)) {
                await _discard(Directory(p.dirname(path)));
              }
            }
          }
        }
        if (!mounted) return;
        if (_takingPhotos && files.length > failed) _showLatestThumbnail();
        if (failed > 0) _toast('Не удалось открыть фото: $failed');
      });

  Future<void> _crop(_Page page) async {
    final corners = await Navigator.of(context).push<List<math.Point<double>>>(
      MaterialPageRoute(
        builder: (_) => CropScreen(
          source: page.source,
          photo: page.photo,
          corners: page.corners,
        ),
      ),
    );
    if (mounted && corners != null) _edit(page, corners: corners);
  }

  void _edit(
    _Page page, {
    List<math.Point<double>>? corners,
    int? turns,
    ScanFilter? filter,
  }) {
    final nextFilter = filter ?? page.filter;
    final geometryChanged = corners != null || turns != null;
    if (!geometryChanged && page.previews.containsKey(nextFilter)) {
      setState(() => page.filter = nextFilter);
      return;
    }
    final edit = (
      source: page.source,
      output: _newPath('jpg'),
      corners: corners ?? page.corners,
      turns: turns ?? page.turns,
      filter: nextFilter,
    );
    _run('Обрабатываю страницу…', 'Не удалось обработать страницу.', () async {
      try {
        await compute(renderScanPhoto, edit);
      } catch (_) {
        await _discard(File(edit.output));
        rethrow;
      }
      if (!mounted) return;
      final stale = geometryChanged
          ? page.previews.values.toList()
          : const <String>[];
      setState(() {
        if (geometryChanged) page.previews.clear();
        page.previews[edit.filter] = edit.output;
        page.corners = edit.corners;
        page.turns = edit.turns;
        page.filter = edit.filter;
      });
      for (final path in stale) {
        await _discard(File(path));
      }
    });
  }

  Future<void> _dropPage(_Page page) async {
    await _discard(File(page.source));
    for (final path in page.previews.values) {
      await _discard(File(path));
    }
  }

  void _pageAction(_Page page, _PageAction action) {
    switch (action) {
      case _PageAction.crop:
        unawaited(_crop(page));
      case _PageAction.rotate:
        _edit(page, turns: (page.turns + 1) % 4);
      case _PageAction.retake:
        _takeMore(page);
      case _PageAction.delete:
        setState(() => _pages.remove(page));
        unawaited(_dropPage(page));
    }
  }

  String _defaultName() =>
      'Скан ${DateFormat('dd.MM.yyyy HH-mm').format(DateTime.now())}';

  Future<Uint8List> _buildPdf() =>
      compute(buildScanPdf, [for (final page in _pages) page.output]);

  void _share() => _run('Готовлю PDF…', 'Не удалось поделиться PDF.', () async {
    final file = File(p.join(widget.directory.path, '${_defaultName()}.pdf'));
    try {
      await file.writeAsBytes(await _buildPdf());
      if (!mounted) return;
      await SharePlus.instance.share(
        ShareParams(files: [XFile(file.path, mimeType: 'application/pdf')]),
      );
    } finally {
      await _discard(file);
    }
  });

  Future<void> _save() async {
    final initial = _defaultName();
    var input = initial;
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Сохранить PDF'),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Имя файла'),
          onChanged: (value) => input = value,
          onFieldSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, input),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (!mounted || name == null) return;
    final base = name
        .trim()
        .replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '')
        .trim();
    final title = '${base.isEmpty ? initial : base}.pdf';
    _run('Сохраняю PDF…', 'Не удалось сохранить PDF.', () async {
      final pdf = await _buildPdf();
      final item = await FileService.instance.addBytes(
        pdf,
        title,
        widget.parent,
      );
      if (mounted) Navigator.pop(context, item);
    });
  }

  @override
  Widget build(BuildContext context) {
    final busy = _progress != null;
    final camera = _camera;
    return PopScope(
      canPop: !busy && (!_takingPhotos || _pages.isEmpty),
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !busy && _takingPhotos) _review();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_takingPhotos ? 'Сканирование' : 'Страницы'),
          actions: [
            if (!_takingPhotos)
              TextButton(
                onPressed: busy || _pages.isEmpty ? null : _share,
                child: const Text('Поделиться'),
              ),
            if (!_takingPhotos)
              TextButton(
                onPressed: busy || _pages.isEmpty ? null : _save,
                child: const Text('Сохранить'),
              ),
          ],
        ),
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_takingPhotos)
                Column(
                  children: [
                    Expanded(
                      child: switch ((camera, _cameraError)) {
                        (final CameraController ready, _) => SizedBox.expand(
                          child: ScanViewfinder(camera: ready, outline: _live),
                        ),
                        (_, final String error) => Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(error, textAlign: TextAlign.center),
                                TextButton(
                                  onPressed: () => _takeMore(_retaking),
                                  child: const Text('Повторить'),
                                ),
                              ],
                            ),
                          ),
                        ),
                        _ => const Center(child: CircularProgressIndicator()),
                      },
                    ),
                    if (_pages.isNotEmpty) _batchStrip(busy),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          FilledButton.icon(
                            onPressed: busy || camera == null ? null : _capture,
                            icon: const Icon(Icons.camera_alt_outlined),
                            label: Text(
                              _retaking == null
                                  ? 'Снять страницу'
                                  : 'Переснять',
                            ),
                          ),
                          OutlinedButton(
                            onPressed: busy || _pages.isEmpty ? null : _review,
                            child: Text('Готово (${_pages.length})'),
                          ),
                          _galleryButton(busy),
                        ],
                      ),
                    ),
                  ],
                )
              else
                Column(
                  children: [
                    Expanded(
                      child: _pages.isEmpty
                          ? const Center(
                              child: Text('Добавь страницы для сканирования'),
                            )
                          : ReorderableListView.builder(
                              scrollController: _reviewScroll,
                              itemExtent: _reviewRowHeight,
                              padding: const EdgeInsets.all(12),
                              buildDefaultDragHandles: false,
                              itemCount: _pages.length,
                              onReorderItem: (from, to) => setState(
                                () => _pages.insert(to, _pages.removeAt(from)),
                              ),
                              itemBuilder: (_, i) =>
                                  _pageTile(_pages[i], i, busy),
                            ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          OutlinedButton.icon(
                            onPressed: busy ? null : () => _takeMore(),
                            icon: const Icon(Icons.add_a_photo_outlined),
                            label: const Text('Добавить страницу'),
                          ),
                          _galleryButton(busy),
                        ],
                      ),
                    ),
                  ],
                ),
              if (busy) ...[
                const ModalBarrier(dismissible: false, color: Colors.black54),
                Center(
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 14),
                          Text(_progress!),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _galleryButton(bool busy) => TextButton.icon(
    onPressed: busy ? null : _import,
    icon: const Icon(Icons.photo_library_outlined),
    label: const Text('Импорт из галереи'),
  );

  Widget _batchStrip(bool busy) => SizedBox(
    height: 74,
    child: ListView.builder(
      controller: _batchScroll,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      itemExtent: 60,
      itemCount: _pages.length,
      itemBuilder: (context, index) {
        final page = _pages[index];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Tooltip(
            message: 'Страница ${index + 1}',
            child: InkWell(
              onTap: busy ? null : () => _review(page),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.file(
                    File(page.output),
                    fit: BoxFit.contain,
                    cacheWidth: 180,
                  ),
                  Positioned(
                    left: 2,
                    bottom: 1,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          '${index + 1}',
                          style: const TextStyle(color: Colors.white),
                        ),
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
  );

  Widget _pageTile(_Page page, int index, bool busy) => Card(
    key: ValueKey(page.source),
    color: identical(_selected, page)
        ? Theme.of(context).colorScheme.secondaryContainer
        : null,
    child: Padding(
      padding: const EdgeInsets.all(8),
      child: Row(
        children: [
          SizedBox(
            width: 76,
            height: 100,
            child: Image.file(
              File(page.output),
              fit: BoxFit.contain,
              cacheWidth: 300,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Страница ${index + 1}'),
                DropdownButton<ScanFilter>(
                  isExpanded: true,
                  value: page.filter,
                  onChanged: busy
                      ? null
                      : (filter) {
                          if (filter != null && filter != page.filter) {
                            _edit(page, filter: filter);
                          }
                        },
                  items: [
                    for (final option in _filterLabels.entries)
                      DropdownMenuItem(
                        value: option.key,
                        child: Text(option.value),
                      ),
                  ],
                ),
              ],
            ),
          ),
          PopupMenuButton<_PageAction>(
            enabled: !busy,
            tooltip: 'Действия со страницей',
            onSelected: (action) => _pageAction(page, action),
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: _PageAction.crop,
                child: Text('Изменить границы'),
              ),
              PopupMenuItem(
                value: _PageAction.rotate,
                child: Text('Повернуть на 90°'),
              ),
              PopupMenuItem(
                value: _PageAction.retake,
                child: Text('Переснять'),
              ),
              PopupMenuItem(value: _PageAction.delete, child: Text('Удалить')),
            ],
          ),
          ReorderableDragStartListener(
            index: index,
            enabled: !busy,
            child: const Tooltip(
              message: 'Перетащить страницу',
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 14, horizontal: 4),
                child: Icon(Icons.drag_handle),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Android can decode additional gallery formats, including HEIF on supported devices.
Future<void> _decodeImport(String input, String output) async {
  final buffer = await ui.ImmutableBuffer.fromFilePath(input);
  final ui.ImageDescriptor descriptor;
  try {
    descriptor = await ui.ImageDescriptor.encoded(buffer);
  } finally {
    buffer.dispose();
  }
  try {
    final scale = math.min(
      1.0,
      3000 / math.max(descriptor.width, descriptor.height),
    );
    final codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    try {
      final image = (await codec.getNextFrame()).image;
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) throw const UnreadableScanPhoto();
        await File(output).writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        );
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  } finally {
    descriptor.dispose();
  }
}

Future<void> _discard(FileSystemEntity entity, {bool recursive = false}) async {
  try {
    if (await entity.exists()) await entity.delete(recursive: recursive);
  } on FileSystemException {
    debugPrint('scan cache cleanup failed');
  }
}
