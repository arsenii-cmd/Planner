import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:nsd/nsd.dart' as nsd;
import 'package:shared_preferences/shared_preferences.dart';

import 'arrivals.dart';
import 'crypto.dart';
import 'db.dart';
import 'files.dart';
import 'models.dart';
import 'reminders.dart';
import 'wait_loop.dart';

class PairInfo {
  PairInfo({
    required this.name,
    this.hosts = const [],
    this.port,
    required this.token,
    this.fp,
    this.url,
    this.key,
  });

  final String name;

  // LAN mode (paired via `plannerd pair`, no `url`): candidate addresses + port on the
  // home network, plus the pinned certificate fingerprint.
  final List<String> hosts;
  final int? port;
  final String? fp;

  final String token;

  // Cloud mode (paired via `plannerd cloud-pair`): one fixed HTTPS address, CA-signed
  // certificate (not pinned), and the AES-256 key (base64) that encrypts everything
  // synced through it - the server itself never sees this key.
  final String? url;
  final String? key;

  bool get isCloud => url != null;

  /// Payload of the QR code printed by `plannerd pair` (LAN or --url) or `plannerd cloud-pair`.
  static PairInfo? fromQr(String raw) {
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['planner'] == null || j['token'] == null) return null;
      if (j['url'] != null) {
        return PairInfo(
          name: (j['name'] ?? 'сервер') as String,
          token: j['token'] as String,
          url: j['url'] as String,
          key: j['key'] as String?,
        );
      }
      if (j['hosts'] == null || j['port'] == null) return null;
      return PairInfo(
        name: (j['name'] ?? 'laptop') as String,
        hosts: (j['hosts'] as List).cast<String>(),
        port: (j['port'] as num).toInt(),
        token: j['token'] as String,
        fp: j['fp'] as String?,
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toJson() => isCloud
      ? {'planner': 3, 'name': name, 'url': url, 'token': token, 'key': key}
      : {'planner': 2, 'name': name, 'hosts': hosts, 'port': port, 'token': token, 'fp': fp};
}

enum SyncState { unpaired, idle, syncing, ok, offline, error }

class SyncService extends ChangeNotifier {
  SyncService._();
  static final SyncService instance = SyncService._();

  PairInfo? pair;
  String? host; // last address that answered (LAN mode only)
  int seq = 0;
  DateTime? lastSync;
  SyncState state = SyncState.unpaired;
  String? error;

  Timer? _timer;
  http.Client? _client;
  CloudCrypto? _cryptoCache;
  bool _listening = false;
  Timer? _debounce;
  Future<void>? _running;

  /// Long-poll on /api/wait while the app is on screen: a change on the server syncs at once.
  late final WaitLoop _waitLoop = WaitLoop(
    fetch: (since) async {
      final url = await endpoint('wait?since=$since&timeout=25');
      if (url == null) return null;
      return client.get(url, headers: authHeader).timeout(const Duration(seconds: 40));
    },
    onChanged: syncNow,
    getSeq: () => seq,
  );

  bool get isCloud => pair?.isCloud ?? false;

  /// Non-null only for a cloud pairing - the key that decrypts/encrypts everything
  /// that goes over `/api/sync`. Null for LAN mode, where nothing is encrypted here
  /// (the wire is already TLS with a pinned certificate inside the home network).
  CloudCrypto? get _crypto {
    final key = pair?.key;
    if (key == null) return null;
    return _cryptoCache ??= CloudCrypto(base64.decode(key));
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    await loadDeviceTag(prefs);
    final raw = prefs.getString('pair');
    pair = raw == null ? null : PairInfo.fromQr(raw);
    _cryptoCache = null;
    host = prefs.getString('host');
    seq = prefs.getInt('seq') ?? 0;
    final last = prefs.getInt('lastSync');
    lastSync = last == null ? null : DateTime.fromMillisecondsSinceEpoch(last);
    state = pair == null ? SyncState.unpaired : SyncState.idle;
    if (!_listening) {
      LocalDb.instance.addListener(_onLocalChange);
      _listening = true;
    }
    notifyListeners();
  }

  Future<void> setPair(PairInfo info) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pair', jsonEncode(info.toJson()));
    await prefs.remove('host');
    // A new laptop/server (or reset database) — pull everything again.
    await prefs.setInt('seq', 0);
    pair = info;
    _client = null;
    _cryptoCache = null;
    host = null;
    seq = 0;
    state = SyncState.idle;
    notifyListeners();
    if (_timer != null) _waitLoop.start();
    await syncNow();
  }

  Future<void> unpair() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('pair');
    await prefs.remove('host');
    pair = null;
    _waitLoop.stop();
    _client = null;
    _cryptoCache = null;
    host = null;
    state = SyncState.unpaired;
    notifyListeners();
  }

  /// Sync every 30 s while the app is in the foreground.
  void startPeriodic() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => syncNow());
    syncNow();
    if (pair != null) _waitLoop.start();
  }

  void stopPeriodic() {
    _timer?.cancel();
    _timer = null;
    _waitLoop.stop();
  }

  void _onLocalChange() {
    Reminders.reschedule();
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 800), syncNow);
  }

  Future<void> syncNow() {
    return _running ??= _sync().whenComplete(() => _running = null);
  }

  /// HTTPS client. LAN mode trusts only the certificate pinned at pairing time (there is
  /// no CA behind a self-signed cert); cloud mode uses ordinary CA validation against the
  /// server's Let's Encrypt certificate and must NOT skip it.
  http.Client get _http {
    if (_client != null) return _client!;
    if (isCloud) {
      return _client = IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 10));
    }
    return _client = IOClient(
      HttpClient()
        ..connectionTimeout = const Duration(seconds: 3)
        ..badCertificateCallback = (cert, host, port) =>
            pair?.fp != null && sha256.convert(cert.der).toString() == pair!.fp,
    );
  }

  Uri _url(String h, String path) =>
      isCloud ? Uri.parse('${pair!.url}/api/$path') : Uri.parse('https://$h:${pair!.port}/api/$path');

  Map<String, String> get _headers => {
        'Authorization': 'Bearer ${pair!.token}',
        'Content-Type': 'application/json; charset=utf-8',
      };

  // --- used by FileService (lib/files.dart) ---
  CloudCrypto? get crypto => _crypto;
  http.Client get client => _http;
  Map<String, String> get authHeader => {'Authorization': 'Bearer ${pair!.token}'};

  /// Full URL of `/api/<path>` on the paired server, or null when unpaired / the laptop is not found.
  Future<Uri?> endpoint(String path) async {
    if (pair == null) return null;
    if (isCloud) return _url(pair!.url!, path);
    final h = host ?? await _findHost();
    return h == null ? null : _url(h, path);
  }

  Future<bool> _ping(String h) async {
    try {
      final r = await _http
          .get(_url(h, 'ping'))
          .timeout(const Duration(seconds: 2));
      return r.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<String?> _discover() async {
    nsd.Discovery? discovery;
    try {
      discovery = await nsd.startDiscovery('_planner._tcp', ipLookupType: nsd.IpLookupType.v4);
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        for (final s in discovery.services) {
          for (final a in s.addresses ?? const []) {
            if (await _ping(a.address)) return a.address;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    } catch (e) {
      debugPrint('mDNS discovery failed: $e');
    } finally {
      if (discovery != null) await nsd.stopDiscovery(discovery);
    }
    return null;
  }

  /// LAN-mode host lookup only; cloud mode has one fixed address and skips this entirely.
  Future<String?> _findHost() async {
    final candidates = <String>{?host, ...pair!.hosts};
    for (final h in candidates) {
      if (await _ping(h)) return h;
    }
    return _discover();
  }

  Future<void> _sync() async {
    try {
      final db = LocalDb.instance;
      final cutoff = DateTime.now().subtract(const Duration(days: 30)).millisecondsSinceEpoch;
      await FileService.instance.dropLocal(await db.purgeTrash(before: cutoff));
      if (pair == null) return;
      if (!isCloud && pair!.fp == null) {
        state = SyncState.error;
        error = 'Связь теперь зашифрована — сопряги заново (plannerd pair)';
        return;
      }
      state = SyncState.syncing;
      notifyListeners();
      String h;
      if (isCloud) {
        h = pair!.url!;
      } else {
        final found = await _findHost();
        if (found == null) {
          state = SyncState.offline;
          return;
        }
        h = found;
        if (h != host) {
          host = h;
          (await SharedPreferences.getInstance()).setString('host', h);
        }
      }

      final dirty = await LocalDb.instance.dirty();
      var since = seq;
      var body = await _post(h, since, dirty);
      // Server database was recreated: its counter is behind ours, pull everything.
      if ((body['seq'] as num).toInt() < seq) {
        since = 0;
        body = await _post(h, 0, const []);
      }
      final changes = await Future.wait(
        (body['changes'] as List).map((e) => Item.fromWire(e as Map<String, dynamic>, _crypto)),
      );
      await LocalDb.instance.markClean(dirty);
      // Files that arrived from another device (never for the very first full pull after pairing).
      final fresh = since == 0
          ? const <Item>[]
          : await selectNewFiles(changes, device: kDevice, lookup: LocalDb.instance.get);
      // Applying remote changes notifies listeners; don't let that trigger another sync.
      db.removeListener(_onLocalChange);
      var edited = const <Item>[];
      try {
        final stale = await db.applyRemote(changes);
        await FileService.instance.dropLocal(stale);
        edited = [for (final f in stale) if (!f.deleted) f];
      } finally {
        db.addListener(_onLocalChange);
      }
      await FileService.instance.dropLocal(await db.purgeTrash(before: cutoff));

      seq = (body['seq'] as num).toInt();
      lastSync = DateTime.now();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('seq', seq);
      await prefs.setInt('lastSync', lastSync!.millisecondsSinceEpoch);
      state = SyncState.ok;
      error = null;
      unawaited(handleArrivals(fresh));
      unawaited(prefetch(edited)); // was available offline before the edit: keep it so
      await Reminders.reschedule();
      unawaited(FileService.instance.uploadPending());
    } on _AuthError {
      state = SyncState.error;
      error = isCloud ? 'Сервер не принял ключ — сопряги заново' : 'Ноут не принял ключ — сопряги заново';
    } on SocketException {
      state = SyncState.offline;
    } on TimeoutException {
      state = SyncState.offline;
    } catch (e) {
      state = SyncState.error;
      error = e.toString();
    } finally {
      notifyListeners();
    }
  }

  Future<Map<String, dynamic>> _post(String h, int since, List<Item> changes) async {
    final wire = await Future.wait(changes.map((c) => c.toWire(_crypto)));
    final r = await _http
        .post(
          _url(h, 'sync'),
          headers: _headers,
          body: jsonEncode({'since': since, 'changes': wire}),
        )
        .timeout(Duration(seconds: isCloud ? 20 : 10));
    if (r.statusCode == 401) throw _AuthError();
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}: ${utf8.decode(r.bodyBytes)}');
    return jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
  }
}

class _AuthError implements Exception {}
