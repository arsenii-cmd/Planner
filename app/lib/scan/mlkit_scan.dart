// Document scanning through Google ML Kit (Play services UI, processed on-device).
// The scanner returns one PDF; we save it into the Cloud like any uploaded file.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'package:intl/intl.dart';

import '../cloud.dart';
import '../files.dart';

Future<void> scanToCloud(BuildContext context, String? parent) async {
  final messenger = ScaffoldMessenger.of(context);
  void toast(String text) => messenger.showSnackBar(SnackBar(content: Text(text)));

  final scanner = DocumentScanner(
    options: DocumentScannerOptions(
      documentFormats: const {DocumentFormat.pdf},
      mode: ScannerMode.full,
      pageLimit: 100,
      isGalleryImport: true,
    ),
  );
  File? pdf;
  try {
    final result = await scanner.scanDocument();
    final path = result.pdf?.uri;
    if (path == null) return;
    pdf = File(path);
  } on PlatformException catch (e) {
    if ((e.message ?? '').contains('cancelled')) return;
    toast('Сканер недоступен: ${e.message ?? e.code}');
    return;
  } finally {
    await scanner.close();
  }
  if (!context.mounted) return;

  final initial = 'Скан ${DateFormat('dd.MM.yyyy HH-mm').format(DateTime.now())}';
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
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: () => Navigator.pop(context, input), child: const Text('Сохранить')),
      ],
    ),
  );
  if (name == null) {
    await pdf.delete().catchError((_) => pdf!);
    return;
  }
  final base = name.trim().replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '').trim();
  final title = '${base.isEmpty ? initial : base}.pdf';
  try {
    final item = await FileService.instance.addBytes(await pdf.readAsBytes(), title, parent);
    await pdf.delete().catchError((_) => pdf!);
    messenger.showSnackBar(
      SnackBar(
        content: Text('Сохранено в Облако: ${item.title}'),
        action: SnackBarAction(
          label: 'Поделиться',
          onPressed: () async {
            try {
              await CloudActions.share(item);
            } catch (_) {
              if (messenger.mounted) toast('Не удалось поделиться PDF');
            }
          },
        ),
      ),
    );
  } catch (_) {
    toast('Не удалось сохранить PDF');
  }
}
