import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Long-poll loop on `GET /api/wait?since=<seq>`: calls [onChanged] when the server says
/// something changed. A 404 (old server without /api/wait) stops it silently; the plain
/// 30-second sync timer keeps working either way.
class WaitLoop {
  WaitLoop({
    required this.fetch,
    required this.onChanged,
    required this.getSeq,
    this.minDelay = const Duration(seconds: 5),
    this.maxDelay = const Duration(seconds: 60),
    this.sleep = _sleep,
  });

  /// Does the request; null = no address/pairing right now.
  final Future<http.Response?> Function(int since) fetch;
  final Future<void> Function() onChanged;
  final int Function() getSeq;
  final Duration minDelay;
  final Duration maxDelay;
  final Future<void> Function(Duration) sleep;

  bool unsupported = false;
  bool _active = false;
  int _gen = 0;
  Future<void>? _task;

  static Future<void> _sleep(Duration d) => Future<void>.delayed(d);

  bool get active => _active;

  /// The currently running loop (for tests).
  Future<void>? get task => _task;

  void start() {
    if (_active) return;
    _active = true;
    unsupported = false; // retry once per foreground session: the server may have been updated
    _task = _run(++_gen);
  }

  void stop() {
    _active = false;
    _gen++;
  }

  bool _alive(int g) => _active && g == _gen;

  Future<void> _run(int g) async {
    var delay = minDelay;
    while (_alive(g)) {
      final before = getSeq();
      try {
        final r = await fetch(before);
        if (!_alive(g)) return;
        if (r == null) throw StateError('no endpoint');
        if (r.statusCode == 404) {
          unsupported = true;
          _active = false;
          return;
        }
        if (r.statusCode != 200) throw StateError('HTTP ${r.statusCode}');
        final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
        if (j['changed'] == true) {
          await onChanged();
          if (!_alive(g)) return;
          // The sync did not move our counter (offline / failed): don't spin.
          if (getSeq() == before) {
            await sleep(delay);
            delay = _grow(delay);
            continue;
          }
        }
        delay = minDelay;
      } catch (_) {
        if (!_alive(g)) return;
        await sleep(delay);
        delay = _grow(delay);
      }
    }
  }

  Duration _grow(Duration d) {
    final n = d * 2;
    return n > maxDelay ? maxDelay : n;
  }
}
