import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models.dart';
import 'rumble_service.dart';
import 'storage.dart';

enum DownloadStatus { queued, running, done, failed }

/// Een (gestarte of voltooide) download.
class Download {
  final MediaItem item;

  /// Alleen de naam: op iOS verandert het pad naar de app-map bij elke update.
  final String fileName;
  final DateTime added;
  DownloadStatus status;
  int received;
  int? total;
  String? error;

  Download({
    required this.item,
    required this.fileName,
    required this.added,
    this.status = DownloadStatus.queued,
    this.received = 0,
    this.total,
    this.error,
  });

  bool get isDone => status == DownloadStatus.done;
  bool get isBusy => status == DownloadStatus.queued || status == DownloadStatus.running;

  /// 0..1, of null als de grootte onbekend is.
  double? get progress {
    final t = total;
    return t == null || t <= 0 ? null : (received / t).clamp(0.0, 1.0);
  }

  Map<String, dynamic> toJson() => {
        'item': item.toJson(),
        'fileName': fileName,
        'added': added.toIso8601String(),
        'done': isDone,
        'received': received,
        'total': total,
      };

  factory Download.fromJson(Map<String, dynamic> j) {
    final done = j['done'] == true;
    return Download(
      item: MediaItem.fromJson(Map<String, dynamic>.from(j['item'] as Map)),
      fileName: j['fileName'] as String,
      added: DateTime.tryParse(j['added'] as String? ?? '') ?? DateTime.now(),
      status: done ? DownloadStatus.done : DownloadStatus.failed,
      received: j['received'] as int? ?? 0,
      total: j['total'] as int?,
      error: done ? null : 'Onderbroken. Tik om verder te gaan.',
    );
  }
}

class _Cancelled implements Exception {}

/// Downloadt afleveringen en video's naar de app-map, zodat ze zonder internet
/// afspelen. Een onderbroken download gaat verder waar hij was.
class DownloadManager extends ChangeNotifier {
  static const maxParallel = 2;

  final Storage storage;
  final RumbleService rumble;
  final http.Client _client;
  final Future<Directory> Function() _baseDir;

  DownloadManager(this.storage,
      {required this.rumble, http.Client? client, Future<Directory> Function()? baseDir})
      : _client = client ?? http.Client(),
        _baseDir = baseDir ?? getApplicationSupportDirectory {
    _entries = {for (final d in storage.loadDownloads()) d.item.id: d};
  }

  late final Map<String, Download> _entries;
  final Map<String, Future<void>> _running = {};
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  bool _disposed = false;

  /// Nieuwste eerst.
  List<Download> get all =>
      _entries.values.toList()..sort((a, b) => b.added.compareTo(a.added));
  Download? operator [](String id) => _entries[id];

  /// Of dit item te downloaden is: een los bestand op internet. Geen YouTube,
  /// livestreams (HLS) of bestanden die al op het apparaat staan.
  static bool canDownload(MediaItem item) {
    if (item.youtubeId != null) return false;
    final uri = Uri.tryParse(item.uri);
    return uri != null &&
        (uri.isScheme('https') || uri.isScheme('http')) &&
        !uri.path.toLowerCase().endsWith('.m3u8');
  }

  /// Start een download, of hervat een mislukte.
  Future<void> start(MediaItem item) async {
    if (!canDownload(item)) throw Exception('Dit item kan niet worden gedownload.');
    final existing = _entries[item.id];
    if (existing != null) {
      if (existing.isBusy) return;
      if (existing.isDone && await localPath(existing.item) != null) return;
      existing
        ..status = DownloadStatus.queued
        ..error = null;
    } else {
      _entries[item.id] =
          Download(item: item, fileName: _fileName(item), added: DateTime.now());
    }
    await _changed();
    _pump();
  }

  /// Stopt de download en verwijdert het bestand.
  Future<void> remove(String id) async {
    final d = _entries.remove(id);
    if (d == null) return;
    await _changed();
    // Een lopende download ziet dat hij weg is en stopt; pas daarna is het bestand vrij.
    await _running[id];
    for (final f in [await _file(d), await _part(d)]) {
      try {
        if (await f.exists()) await f.delete();
      } on FileSystemException {
        // Nog in gebruik door de speler (Windows): [cleanUp] ruimt het later op.
      }
    }
    _pump();
  }

  /// Pad van het gedownloade bestand, of null als het er niet is. Een download
  /// van alleen audio telt niet voor afspelen met beeld.
  Future<String?> localPath(MediaItem item) async {
    final d = _entries[item.id];
    if (d == null || !d.isDone) return null;
    if (item.kind == MediaKind.video && d.item.kind == MediaKind.audio) return null;
    final f = await _file(d);
    return await f.exists() ? f.path : null;
  }

  /// Verwijdert bestanden waar geen download meer bij hoort.
  Future<void> cleanUp() async {
    final dir = await _dir();
    await for (final f in dir.list()) {
      final name = f.uri.pathSegments.last.replaceFirst(RegExp(r'\.part$'), '');
      if (f is! File || _entries.values.any((d) => d.fileName == name)) continue;
      try {
        await f.delete();
      } on FileSystemException {
        // Volgende keer beter.
      }
    }
  }

  void _pump() {
    if (_disposed) return;
    final waiting = _entries.values
        .where((d) => d.status == DownloadStatus.queued && !_running.containsKey(d.item.id))
        .toList()
      ..sort((a, b) => a.added.compareTo(b.added));
    for (final d in waiting) {
      if (_running.length >= maxParallel) return;
      _running[d.item.id] = _run(d).whenComplete(() {
        _running.remove(d.item.id);
        _pump();
      });
    }
  }

  bool _isCancelled(Download d) => _disposed || !identical(_entries[d.item.id], d);

  Future<void> _run(Download d) async {
    d.status = DownloadStatus.running;
    _notify();
    try {
      await _fetch(d);
      if (_isCancelled(d)) return;
      d
        ..status = DownloadStatus.done
        ..total = d.received;
    } on _Cancelled {
      return;
    } catch (e) {
      if (_isCancelled(d)) return;
      d
        ..status = DownloadStatus.failed
        ..error = _message(e);
    }
    await _changed();
  }

  Future<void> _fetch(Download d) async {
    final item = d.item;
    final url = rumbleEmbedId(item.uri) != null
        ? await rumble.downloadUrl(item.uri, audioOnly: item.kind == MediaKind.audio)
        : Uri.parse(item.uri);
    if (_isCancelled(d)) throw _Cancelled();

    final part = await _part(d);
    var offset = await part.exists() ? await part.length() : 0;
    var res = await _get(url, offset);
    if (res.statusCode == 416) {
      // Het stuk dat we hebben past niet (meer) bij het bestand: opnieuw beginnen.
      await _discard(res);
      offset = 0;
      res = await _get(url, 0);
    }
    if (res.statusCode != 200 && res.statusCode != 206) {
      await _discard(res);
      throw HttpException('server gaf HTTP ${res.statusCode}');
    }
    final type = (res.headers['content-type'] ?? '').toLowerCase();
    if (type.startsWith('text/') || type.contains('mpegurl')) {
      await _discard(res);
      throw const HttpException('dit is geen los mediabestand');
    }
    // 200 op een verzoek om de rest: de server stuurt toch alles.
    if (res.statusCode == 200) offset = 0;
    final length = res.contentLength;
    d
      ..received = offset
      ..total = length == null ? null : offset + length;

    final out = await part.open(mode: offset > 0 ? FileMode.append : FileMode.write);
    try {
      await for (final chunk in res.stream.timeout(const Duration(seconds: 30))) {
        if (_isCancelled(d)) throw _Cancelled();
        await out.writeFrom(chunk);
        d.received += chunk.length;
        _notifyThrottled();
      }
    } finally {
      await out.close();
    }
    if (_isCancelled(d)) throw _Cancelled();
    if (d.total != null && d.received < d.total!) {
      throw const HttpException('verbinding verbroken');
    }
    if (d.received == 0) throw const HttpException('leeg bestand');
    await part.rename((await _file(d)).path);
  }

  Future<http.StreamedResponse> _get(Uri url, int offset) {
    final req = http.Request('GET', url);
    if (offset > 0) req.headers['Range'] = 'bytes=$offset-';
    return _client.send(req).timeout(const Duration(seconds: 30));
  }

  static Future<void> _discard(http.StreamedResponse res) =>
      res.stream.listen(null).cancel();

  static String _message(Object e) => switch (e) {
        RumbleException() => e.message,
        TimeoutException() => 'Geen reactie van de server.',
        FileSystemException() => 'Opslaan mislukt (is er nog ruimte vrij?).',
        SocketException() || http.ClientException() => 'Geen verbinding.',
        HttpException(:final message) => 'Mislukt: $message.',
        _ => 'Mislukt: $e',
      };

  // ---------------- Bestanden ----------------

  Future<Directory>? _dirFuture;
  Future<Directory> _dir() => _dirFuture ??= _baseDir()
      .then((d) => Directory('${d.path}/downloads').create(recursive: true));
  Future<File> _file(Download d) async => File('${(await _dir()).path}/${d.fileName}');
  Future<File> _part(Download d) async => File('${(await _dir()).path}/${d.fileName}.part');

  /// Unieke, veilige bestandsnaam (nooit iets uit de titel of link van de feed).
  static String _fileName(MediaItem item) {
    final path = Uri.parse(item.uri).path.toLowerCase();
    final ext = RegExp(r'\.(mp3|m4a|aac|ogg|opus|wav|flac|mpga|mp4|m4v|mov|webm|mkv)$')
        .firstMatch(path)
        ?.group(1);
    return '${DateTime.now().microsecondsSinceEpoch}_${_seq++}'
        '.${ext ?? (item.kind == MediaKind.video || rumbleEmbedId(item.uri) != null ? 'mp4' : 'mp3')}';
  }

  static int _seq = 0;

  // ---------------- Meldingen ----------------

  Future<void> _changed() async {
    _notify();
    await storage.saveDownloads(_entries.values.toList());
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Voortgang hooguit een paar keer per seconde tonen.
  void _notifyThrottled() {
    final now = DateTime.now();
    if (now.difference(_lastNotify) < const Duration(milliseconds: 400)) return;
    _lastNotify = now;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
