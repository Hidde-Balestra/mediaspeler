import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';

class RumbleException implements Exception {
  final String message;
  const RumbleException(this.message);
  @override
  String toString() => message;
}

/// Eén bestand van een Rumble-video.
class RumbleFile {
  final Uri url;
  final int height;
  final int bitrate;
  const RumbleFile(this.url, {required this.height, required this.bitrate});
}

class RumbleVideo {
  final String embedId;
  final String title;
  final String? author;
  final String? imageUrl;
  final Duration? duration;
  final DateTime? published;

  /// Mp4-bestanden, kleinste eerst.
  final List<RumbleFile> files;

  /// Voor livestreams (HLS); die kunnen niet gedownload worden.
  final Uri? live;
  const RumbleVideo({
    required this.embedId,
    required this.title,
    this.author,
    this.imageUrl,
    this.duration,
    this.published,
    this.files = const [],
    this.live,
  });

  Episode toEpisode() => Episode(
        id: 'rumble:$embedId',
        feedUrl: '',
        title: title,
        // De embed-link; het bestand wordt pas bij afspelen opgezocht.
        mediaUrl: 'https://rumble.com/embed/$embedId/',
        mimeType: 'video/rumble',
        published: published,
        duration: duration,
        imageUrl: imageUrl,
      );
}

/// Rumble: video's afspelen via hun openbare embed-pagina. Zoek- en
/// kanaalpagina's zitten achter een controle voor gewone browsers; die vraagt de
/// app dus niet zelf op, maar toont ze in een browservenster (RumbleBrowserScreen).
class RumbleService {
  /// Hoogste beeldkwaliteit bij afspelen en downloaden (720p is ~900 MB per uur).
  static const maxPlayHeight = 720;
  static const maxDownloadHeight = 480;

  final http.Client _client;
  RumbleService([http.Client? client]) : _client = client ?? http.Client();

  static bool isRumbleUrl(String url) {
    final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
    return host == 'rumble.com' || host == 'www.rumble.com';
  }

  /// Of [url] naar één video wijst (kijkpagina of embed), niet naar een kanaal of lijst.
  static bool isVideoUrl(String url) {
    if (!isRumbleUrl(url)) return false;
    final path = Uri.parse(url.trim()).path;
    return rumbleEmbedId(url) != null ||
        // Zonder .html moet er een cijfer in het id staan (anders is het bijv. /videos).
        RegExp(r'^/v[0-9a-z]+(-[^/]*)?\.html$|^/v(?=[a-z]*\d)[0-9a-z]+(-[^/]*)?$').hasMatch(path);
  }

  /// Kanaalnaam uit `/c/Naam` of `/user/Naam`; null als er alleen een nummer staat.
  static String? channelName(Uri uri) {
    final seg = uri.pathSegments;
    if (seg.length < 2 || (seg[0] != 'c' && seg[0] != 'user')) return null;
    return RegExp(r'^c-\d+$').hasMatch(seg[1]) ? null : seg[1];
  }

  Future<RumbleVideo> lookup(String url) async {
    final id = rumbleEmbedId(url) ?? await _embedIdFor(url);
    final res = await _client
        .get(Uri.parse('https://rumble.com/embed/$id/'))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 404 || res.statusCode == 410) {
      throw const RumbleException('Deze video staat niet (meer) op Rumble.');
    }
    if (res.statusCode != 200) {
      throw RumbleException('Rumble gaf HTTP ${res.statusCode}.');
    }
    return parseEmbed(id, utf8.decode(res.bodyBytes, allowMalformed: true));
  }

  /// Het af te spelen bestand; bij [audioOnly] het kleinste (scheelt veel data).
  Future<Uri> streamUrl(String url, {required bool audioOnly}) async {
    final video = await lookup(url);
    final file = pick(video.files, audioOnly: audioOnly, maxHeight: maxPlayHeight);
    final uri = file?.url ?? video.live;
    if (uri == null) throw const RumbleException('Rumble geeft deze video niet vrij om af te spelen.');
    return uri;
  }

  Future<Uri> downloadUrl(String url, {required bool audioOnly}) async {
    final file = pick((await lookup(url)).files,
        audioOnly: audioOnly, maxHeight: maxDownloadHeight);
    if (file == null) {
      throw const RumbleException('Deze Rumble-video kan niet worden gedownload (bijv. een livestream).');
    }
    return file.url;
  }

  static RumbleFile? pick(List<RumbleFile> files,
      {required bool audioOnly, required int maxHeight}) {
    if (files.isEmpty) return null;
    if (audioOnly) return files.reduce((a, b) => b.bitrate < a.bitrate ? b : a);
    final fits = files.where((f) => f.height <= maxHeight);
    return fits.isEmpty ? files.first : fits.last;
  }

  /// Kijkpagina → embed-id (die verschillen), via Rumble's oEmbed-dienst.
  Future<String> _embedIdFor(String url) async {
    final page = Uri.parse(url.trim());
    final res = await _client
        .get(Uri.https('rumble.com', '/api/Media/oembed.json',
            {'url': 'https://rumble.com${page.path}'}))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 200) {
      try {
        final html = (jsonDecode(utf8.decode(res.bodyBytes)) as Map)['html'] as String;
        final id = RegExp(r'rumble\.com/embed/([\w.]+)').firstMatch(html)?.group(1);
        if (id != null) return id;
      } catch (_) {
        // Onverwacht antwoord: zelfde melding als niet gevonden.
      }
    }
    throw const RumbleException('Rumble-video niet gevonden. Controleer de link.');
  }

  static RumbleVideo parseEmbed(String id, String html) {
    // `p.f["v123"]={…}` bevat alle gegevens, maar is geen geldige JSON
    // (er staat een functieaanroep in): losse velden eruit halen.
    final start = html.indexOf('.f["$id"]=');
    if (start < 0) throw const RumbleException('Rumble gaf een onverwacht antwoord.');
    final data = html.substring(start);

    final files = <RumbleFile>[];
    final ua = _field(data, 'ua');
    if (ua is Map && ua['mp4'] is Map) {
      (ua['mp4'] as Map).forEach((height, f) {
        final file = _file(f, int.tryParse('$height') ?? 0);
        if (file != null) files.add(file);
      });
    }
    final u = _field(data, 'u');
    if (files.isEmpty && u is Map) {
      final file = _file(u['mp4'], 0);
      if (file != null) files.add(file);
    }
    files.sort((a, b) => a.height.compareTo(b.height));

    Uri? live;
    for (final m in [ua, u]) {
      final hls = m is Map ? m['hls'] : null;
      if (hls is! Map) continue;
      final url = hls['url'] ?? (hls['auto'] is Map ? (hls['auto'] as Map)['url'] : null);
      if (url is String) live ??= Uri.tryParse(url);
    }

    final author = _field(data, 'author');
    final seconds = _field(data, 'duration');
    final image = _field(data, 'i');
    return RumbleVideo(
      embedId: id,
      title: _unescape(_field(data, 'title') as String? ?? 'Rumble-video'),
      author: author is Map && author['name'] is String ? _unescape(author['name'] as String) : null,
      imageUrl: image is String ? image : null,
      duration: seconds is num && seconds > 0 ? Duration(seconds: seconds.round()) : null,
      published: DateTime.tryParse('${_field(data, 'pubDate')}')?.toLocal(),
      files: files,
      live: live,
    );
  }

  static RumbleFile? _file(Object? f, int height) {
    if (f is! Map || f['url'] is! String) return null;
    final url = Uri.tryParse(f['url'] as String);
    final meta = f['meta'] is Map ? f['meta'] as Map : const {};
    if (url == null || !url.isScheme('https')) return null;
    return RumbleFile(url,
        height: height > 0 ? height : (meta['h'] as num?)?.toInt() ?? 0,
        bitrate: (meta['bitrate'] as num?)?.toInt() ?? 0);
  }

  /// De waarde van het veld [key] op het bovenste niveau van het object in [data].
  static Object? _field(String data, String key) {
    final open = data.indexOf('{');
    if (open < 0) return null;
    var i = open + 1;
    while (i < data.length) {
      final m = RegExp(r'\s*,?\s*"?([\w$]+)"?\s*:\s*').matchAsPrefix(data, i);
      if (m == null) return null;
      final end = _valueEnd(data, m.end);
      if (m.group(1) == key) {
        try {
          return jsonDecode(data.substring(m.end, end));
        } catch (_) {
          return null;
        }
      }
      i = end;
    }
    return null;
  }

  /// Waar de waarde die op [i] begint ophoudt (komma of sluitaccolade op hetzelfde niveau).
  static int _valueEnd(String s, int i) {
    var depth = 0;
    var inString = false;
    for (; i < s.length; i++) {
      final c = s[i];
      if (inString) {
        if (c == r'\') {
          i++;
        } else if (c == '"') {
          inString = false;
        }
      } else if (c == '"') {
        inString = true;
      } else if (c == '{' || c == '[' || c == '(') {
        depth++;
      } else if (c == '}' || c == ']' || c == ')') {
        if (depth == 0) return i;
        depth--;
      } else if (c == ',' && depth == 0) {
        return i;
      }
    }
    return i;
  }

  static String _unescape(String s) => s
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .replaceAll('&quot;', '"')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');
}
