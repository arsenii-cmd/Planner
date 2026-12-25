import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import 'db.dart';
import 'files.dart';
import 'models.dart';
import 'reminders.dart';

const kPrefetchMax = 20 * 1024 * 1024;

/// New live files from another device that belong to the Cloud (inbox or a folder / the root),
/// not to a task or event. [lookup] reads the local database.
Future<List<Item>> selectNewFiles(
  List<Item> changes, {
  required String device,
  required Future<Item?> Function(String id) lookup,
}) async {
  final byId = {for (final c in changes) c.id: c};
  final out = <Item>[];
  for (final c in changes) {
    if (c.kind != ItemKind.file || c.hidden || c.device == device) continue;
    if (await lookup(c.id) != null) continue; // already known: an update, not an arrival
    final parent = c.parent;
    if (parent != null && parent != 'inbox') {
      final pi = byId[parent] ?? await lookup(parent);
      if (pi == null || pi.hidden || pi.kind != ItemKind.folder) continue;
    }
    out.add(c);
  }
  return out;
}

Future<bool> onUnmetered() async {
  try {
    final r = await Connectivity().checkConnectivity();
    return r.contains(ConnectivityResult.wifi) || r.contains(ConnectivityResult.ethernet);
  } catch (_) {
    return false;
  }
}

/// Prefetch and one notification for files that arrived.
Future<void> handleArrivals(List<Item> fresh) async {
  final visible = [for (final f in fresh) if (await LocalDb.instance.getVisible(f.id) != null) f];
  if (visible.isEmpty) return;
  final names = [for (final f in visible) f.title];
  final parents = {for (final f in visible) f.parent ?? ''};
  unawaited(Reminders.notifyNewFiles(names, parents.length == 1 ? parents.first : ''));
  await prefetch(visible);
}

/// Downloads the content of [files] in advance (<= 20 MB each, unmetered network only).
Future<void> prefetch(List<Item> files) async {
  if (files.isEmpty || !await onUnmetered()) return;
  for (final f in files) {
    if (f.fileSize > kPrefetchMax) continue;
    // The other device uploads right after adding the record: retry a few times on "not uploaded yet".
    for (final wait in const [0, 5, 15]) {
      if (wait > 0) await Future<void>.delayed(Duration(seconds: wait));
      try {
        final cur = await LocalDb.instance.getVisible(f.id);
        if (cur == null) break;
        await FileService.instance.ensureLocal(cur);
        break;
      } catch (e) {
        debugPrint('prefetch ${f.id}: $e');
      }
    }
  }
}
