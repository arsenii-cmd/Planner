// Document scanning through Google ML Kit (Play services UI, processed on-device).
// The scanner returns JPEG pages; ScanReviewScreen lets the user tidy them and builds the PDF.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';

import '../models.dart';
import 'scan_review_screen.dart';

/// Opens the Google scanner. Returns JPEG paths, null when cancelled; errors are toasted.
Future<List<String>?> scanImages(BuildContext context) async {
  final messenger = ScaffoldMessenger.of(context);
  final scanner = DocumentScanner(
    options: DocumentScannerOptions(
      documentFormats: const {DocumentFormat.jpeg},
      mode: ScannerMode.full,
      pageLimit: 100,
      isGalleryImport: true,
    ),
  );
  try {
    final result = await scanner.scanDocument();
    return result.images;
  } on PlatformException catch (e) {
    if (!(e.message ?? '').contains('cancelled')) {
      messenger.showSnackBar(SnackBar(content: Text('Сканер недоступен: ${e.message ?? e.code}')));
    }
    return null;
  } finally {
    await scanner.close();
  }
}

Future<void> scanToCloud(BuildContext context, String? parent) async {
  final messenger = ScaffoldMessenger.of(context);
  final paths = await scanImages(context);
  if (paths == null || paths.isEmpty || !context.mounted) return;
  final item = await Navigator.of(context).push<Item>(
    MaterialPageRoute<Item>(builder: (_) => ScanReviewScreen(imagePaths: paths, parent: parent)),
  );
  if (item != null) {
    messenger.showSnackBar(SnackBar(content: Text('Сохранено в Облако: ${item.title}')));
  }
}
