import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';

/// Een kanaal op Odysee, te volgen via de RSS-feed die Odysee zelf aanbiedt.
class OdyseeChannel {
  final String title;
  final String name;
  final String feedUrl;
  final String? imageUrl;
  const OdyseeChannel(
      {required this.title, required this.name, required this.feedUrl, this.imageUrl});
}

/// Een video of audiobestand op Odysee, met het kanaal waar het bij hoort.
class OdyseeItem {
  final Episode episode;

  /// Null bij anonieme uploads.
  final OdyseeChannel? channel;
  const OdyseeItem(this.episode, this.channel);
}

/// Eén pagina zoekresultaten. [hasMore] gaat over de zoekmachine, niet over
/// [items]: betaalde of verwijderde items zijn er dan al uit gefilterd.
class OdyseePage {
  final List<OdyseeItem> items;
  final bool hasMore;
  const OdyseePage(this.items, {required this.hasMore});
}

class OdyseeException implements Exception {
  final String message;
  const OdyseeException(this.message);
  @override
  String toString() => message;
}

/// Odysee: zoeken en links herkennen via de openbare API. Afspelen en
/// downloaden gaat via de media-links uit Odysee's eigen podcastfeeds.
class OdyseeService {
  static const _api = 'https://api.na-backend.odysee.com/api/v1/proxy';
  static const pageSize = 20;

  final http.Client _client;
  OdyseeService([http.Client? client]) : _client = client ?? http.Client();

  static bool isOdyseeUrl(String url) {
    final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
    return host == 'odysee.com' || host == 'www.odysee.com';
  }

  /// Zoekt audio en/of video. Zonder [kind] allebei.
  Future<OdyseePage> search(String term, {MediaKind? kind, int from = 0}) async {
    final ids = await _searchIds(term, {
      'claimType': 'file',
      'mediaType': kind?.name ?? 'audio,video',
      'free_only': 'true',
    }, from: from, size: pageSize);
    final claims = await _claims(ids);
    return OdyseePage(
      [for (final c in claims) ?parseItem(c)],
      hasMore: ids.length >= pageSize,
    );
  }

  Future<List<OdyseeChannel>> searchChannels(String term, {int size = 5}) async {
    final ids = await _searchIds(term, {'claimType': 'channel'}, size: size);
    return [for (final c in await _claims(ids)) ?parseChannel(c)];
  }

  /// Zoekt op wat er achter een odysee.com-link zit: een [OdyseeChannel],
  /// een [OdyseeItem], of null als het geen van beide is.
  Future<Object?> lookup(Uri uri) async {
    final lbry = lbryUrl(uri);
    if (lbry == null) return null;
    final result = await _call('resolve', {
      'urls': [lbry]
    });
    var claim = result[lbry];
    if (claim is! Map || claim['error'] != null) {
      throw const OdyseeException('Niet gevonden op Odysee. Controleer de link.');
    }
    // Een "repost" verwijst naar het origineel.
    if (claim['reposted_claim'] is Map) claim = claim['reposted_claim'];
    final c = Map<String, dynamic>.from(claim as Map);
    if (c['value_type'] == 'channel') return parseChannel(c);
    final item = parseItem(c);
    if (item == null) {
      throw const OdyseeException(
          'Dit item op Odysee is niet vrij af te spelen (betaald, alleen voor leden, live of geen audio/video).');
    }
    return item;
  }

  /// `odysee.com/@kanaal:8/video:e` → `lbry://@kanaal:8/video:e`.
  static String? lbryUrl(Uri uri) {
    var seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (seg.isNotEmpty && seg.first == r'$') {
      // `/$/embed/…`, `/$/download/…` en `/$/rss/@…`; andere $-pagina's zijn geen media.
      if (seg.length < 3 || !const ['embed', 'download', 'rss'].contains(seg[1])) return null;
      seg = seg.sublist(2);
      // Oude vorm: `/$/embed/naam/claimid`.
      if (seg.length == 2 && RegExp(r'^[0-9a-f]{40}$').hasMatch(seg[1])) {
        return 'lbry://${seg[0]}:${seg[1]}';
      }
    }
    return seg.isEmpty || seg.length > 2 ? null : 'lbry://${seg.join('/')}';
  }

  static OdyseeChannel? parseChannel(Map<String, dynamic> c) {
    final name = c['name'], id = c['claim_id'];
    if (name is! String || id is! String) return null;
    final v = c['value'] as Map? ?? const {};
    final title = (v['title'] as String?)?.trim() ?? '';
    return OdyseeChannel(
      title: title.isEmpty ? name : title,
      name: name,
      feedUrl: 'https://odysee.com/\$/rss/@${Uri.encodeComponent(name.replaceFirst('@', ''))}:$id',
      imageUrl: _thumb(v),
    );
  }

  /// Null voor alles wat niet gratis en openbaar af te spelen is.
  static OdyseeItem? parseItem(Map<String, dynamic> c) {
    final name = c['name'], id = c['claim_id'];
    final v = c['value'] as Map? ?? const {};
    final type = v['stream_type'];
    final source = v['source'] as Map? ?? const {};
    final sdHash = source['sd_hash'];
    if (name is! String || id is! String || (type != 'audio' && type != 'video')) return null;
    if (sdHash is! String || sdHash.length < 6) return null; // Livestream: geen bestand.
    if (v['fee'] != null) return null;
    final tags = (v['tags'] as List? ?? const []).whereType<String>();
    if (tags.any((t) =>
        t == 'c:members-only' || t.startsWith('c:purchase') || t.startsWith('c:rental'))) {
      return null;
    }

    final mime = source['media_type'] as String? ?? '$type/*';
    final enc = Uri.encodeComponent(name);
    final channelClaim = c['signing_channel'];
    final channel = channelClaim is Map
        ? parseChannel(Map<String, dynamic>.from(channelClaim))
        : null;
    final seconds = (v[type] as Map?)?['duration'];
    final released = int.tryParse('${v['release_time'] ?? c['timestamp'] ?? ''}');
    return OdyseeItem(
      Episode(
        // Zelfde vorm als de guid in de RSS-feed: zo deelt een zoekresultaat zijn
        // afspeelpositie met dezelfde aflevering in een gevolgd kanaal.
        id: 'https://odysee.com/$enc:$id',
        feedUrl: channel?.feedUrl ?? '',
        title: (v['title'] as String?)?.trim().isNotEmpty == true ? v['title'] as String : name,
        description: v['description'] as String?,
        mediaUrl: 'https://odysee.com/\$/rss/media/$enc/$id/${sdHash.substring(0, 6)}'
            '.${_extension(mime, type as String)}',
        mimeType: mime,
        published: released == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(released * 1000),
        duration: seconds is int ? Duration(seconds: seconds) : null,
        imageUrl: _thumb(v) ?? channel?.imageUrl,
      ),
      channel,
    );
  }

  static String? _thumb(Map v) {
    final url = (v['thumbnail'] as Map?)?['url'];
    return url is String && url.startsWith('http') ? url : null;
  }

  static String _extension(String mime, String type) => switch (mime) {
        'audio/mpeg' => 'mp3',
        'audio/mp4' || 'audio/x-m4a' => 'm4a',
        'audio/ogg' => 'ogg',
        'audio/flac' || 'audio/x-flac' => 'flac',
        'audio/wav' || 'audio/x-wav' => 'wav',
        'video/webm' => 'webm',
        'video/quicktime' => 'mov',
        'video/x-matroska' => 'mkv',
        _ => type == 'audio' ? 'mp3' : 'mp4',
      };

  // ---------------- API ----------------

  Future<List<String>> _searchIds(String term, Map<String, String> filter,
      {int from = 0, required int size}) async {
    final res = await _client.get(Uri.https('lighthouse.odysee.com', '/search', {
      's': term,
      'size': '$size',
      'from': '$from',
      'nsfw': 'false',
      ...filter,
    })).timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw OdyseeException('Zoeken op Odysee mislukt (HTTP ${res.statusCode}).');
    }
    final body = jsonDecode(utf8.decode(res.bodyBytes));
    if (body is! List) return const [];
    return [for (final r in body.whereType<Map>()) if (r['claimId'] is String) r['claimId'] as String];
  }

  /// Details bij de zoekresultaten, in dezelfde volgorde (beste eerst).
  Future<List<Map<String, dynamic>>> _claims(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final result = await _call(
        'claim_search', {'claim_ids': ids, 'page_size': ids.length, 'no_totals': true});
    final byId = {
      for (final c in (result['items'] as List? ?? const []).whereType<Map>())
        c['claim_id']: Map<String, dynamic>.from(c),
    };
    return [for (final id in ids) ?byId[id]];
  }

  Future<Map<String, dynamic>> _call(String method, Map<String, dynamic> params) async {
    final res = await _client
        .post(Uri.parse(_api),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'jsonrpc': '2.0', 'method': method, 'params': params, 'id': 1}))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) throw OdyseeException('Odysee gaf HTTP ${res.statusCode}.');
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    final result = body['result'];
    if (result is! Map) throw const OdyseeException('Odysee gaf een onverwacht antwoord.');
    return Map<String, dynamic>.from(result);
  }
}
