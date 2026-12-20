import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../cloud.dart';
import '../db.dart';
import '../models.dart';
import '../theme.dart';
import 'trash_screen.dart';

/// Markdown editor for a note shown in the Cloud as `<title>.md`.
/// The text is `# title\n\nbody`; it is saved on leaving the screen, on app pause and with the button.
class NoteEditor extends StatefulWidget {
  const NoteEditor({super.key, required this.note, this.isNew = false});
  final Item note;
  final bool isNew;

  @override
  State<NoteEditor> createState() => _NoteEditorState();
}

class _NoteEditorState extends State<NoteEditor> with WidgetsBindingObserver {
  late final TextEditingController _c;
  late String _saved; // text as last stored
  // Existing notes open as rendered Markdown; «Изменить» switches to the text editor.
  late bool _preview = !widget.isNew;
  late final bool _cameFromPreview = _preview;

  Item get _note => widget.note;
  late bool _stored = !widget.isNew; // false until a new note has been written to the database

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _saved = noteToMarkdown(_note);
    _c = TextEditingController(text: _saved);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _save();
    _c.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) _save();
  }

  Future<void> _save() async {
    final text = _c.text;
    if (text == _saved) return;
    _saved = text;
    final (title, body) = parseMarkdown(text, fallbackTitle: _note.title);
    // A brand-new note stays unsaved while it is empty.
    if (text.trim().isEmpty && !_stored) return;
    _note
      ..title = title
      ..body = body;
    _stored = true;
    await LocalDb.instance.save(_note);
  }

  Future<void> _delete() async {
    final nav = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    await _save();
    await moveToTrash(messenger, [_note.id]);
    if (mounted) nav.pop();
  }

  @override
  Widget build(BuildContext context) {
    final name = noteFileName(
      Item(
        kind: ItemKind.note,
        title: parseMarkdown(_c.text, fallbackTitle: _note.title).$1,
      ),
    );
    return PopScope(
      // Back from the editor goes to the preview first (when the note was opened in it).
      canPop: !(_cameFromPreview && !_preview),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        FocusScope.of(context).unfocus();
        _save();
        setState(() => _preview = true);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            if (_stored)
              IconButton(
                tooltip: 'Удалить',
                icon: const Icon(Icons.delete_outline_rounded),
                onPressed: _delete,
              ),
            if (_preview)
              TextButton.icon(
                onPressed: () => setState(() => _preview = false),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: const Text('Изменить'),
              ),
            IconButton(
              tooltip: 'Сохранить',
              icon: const Icon(Icons.check_rounded),
              onPressed: () async {
                final nav = Navigator.of(context);
                await _save();
                nav.maybePop();
              },
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, label: Text('Текст'), icon: Icon(Icons.edit_outlined, size: 18)),
                  ButtonSegment(value: true, label: Text('Просмотр'), icon: Icon(Icons.visibility_outlined, size: 18)),
                ],
                selected: {_preview},
                onSelectionChanged: (s) {
                  FocusScope.of(context).unfocus();
                  setState(() => _preview = s.first);
                },
              ),
            ),
            Expanded(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: _preview
                        ? Markdown(
                            key: const ValueKey('preview'),
                            data: _c.text,
                            selectable: true,
                            padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
                            styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
                              p: const TextStyle(fontSize: 15, height: 1.55),
                              listBullet: const TextStyle(fontSize: 15, color: P.accent),
                              a: const TextStyle(color: P.accent),
                              code: const TextStyle(fontFamily: kFont, backgroundColor: P.surface0, fontSize: 13),
                              codeblockDecoration: BoxDecoration(
                                color: P.mantle,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              blockquoteDecoration: BoxDecoration(
                                color: P.mantle,
                                borderRadius: BorderRadius.circular(6),
                                border: const Border(left: BorderSide(color: P.accent, width: 3)),
                              ),
                            ),
                          )
                        : Padding(
                            key: const ValueKey('edit'),
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
                            child: TextField(
                              controller: _c,
                              autofocus: _saved.isEmpty,
                              expands: true,
                              maxLines: null,
                              minLines: null,
                              textAlignVertical: TextAlignVertical.top,
                              keyboardType: TextInputType.multiline,
                              textCapitalization: TextCapitalization.sentences,
                              style: const TextStyle(fontSize: 14.5, height: 1.45),
                              onChanged: (_) => setState(() {}),
                              decoration: const InputDecoration(
                                hintText: '# Заголовок\n\nТекст в Markdown',
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
