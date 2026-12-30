import 'dart:convert';

import 'package:http/http.dart' as http;

http.Response jsonResponse(Object? body) => http.Response.bytes(utf8.encode(jsonEncode(body)), 200,
    headers: {'content-type': 'application/json'});

const odyseeChannel = {
  'name': '@Kanaal',
  'claim_id': 'k1',
  'value_type': 'channel',
  'value': {'title': 'Mijn kanaal'},
};

/// Zoals Odysee een upload teruggeeft (alleen de gebruikte velden).
Map<String, dynamic> odyseeClaim(String id,
        {String title = 'Titel',
        String type = 'video',
        String mime = 'video/mp4',
        bool fee = false,
        List<String> tags = const []}) =>
    {
      'name': 'video-$id',
      'claim_id': id,
      'value_type': 'stream',
      'signing_channel': odyseeChannel,
      'value': {
        'title': title,
        'stream_type': type,
        'release_time': '1700000000',
        type: {'duration': 90},
        'source': {'sd_hash': 'abcdef0123', 'media_type': mime},
        'tags': tags,
        if (fee) 'fee': {'amount': '1.0', 'currency': 'LBC'},
      },
    };

String _f(int h, int bitrate) =>
    '"$h":{"url":"https:\\/\\/cdn.example\\/$h.mp4","meta":{"bitrate":$bitrate,"w":1,"h":$h}}';

/// Ingekorte embed-pagina van Rumble (zelfde opbouw, inclusief de ongeldige JSON).
final rumbleEmbed = '<html><script>p.b={};p.f["v23hhlu"]={"fps":25,"w":1920,'
    '"u":{"mp4":{"url":"https:\\/\\/cdn.example\\/480.mp4","meta":{"h":480}}},'
    '"ua":{"mp4":{${_f(480, 812)},${_f(720, 1964)},${_f(1080, 2695)},${_f(240, 203)}}},'
    '"i":"https:\\/\\/cdn.example\\/t.jpg","t":[{"i":"x"}],'
    '"title":"Don&apos;t {Cancel}, \\"Us\\"","author":{"name":"Maker&apos;s","url":"x"},'
    '"duration":3853,"pubDate":"2023-01-18T13:00:00+00:00",loaded:v()};if(!p.k){}</script>';

/// Nep-Rumble: oEmbed en de embed-pagina; de rest geeft 403, zoals in het echt.
Future<http.Response> rumbleReply(http.Request req) async => switch (req.url.path) {
      '/api/Media/oembed.json' =>
        jsonResponse({'html': '<iframe src="https://rumble.com/embed/v23hhlu/"></iframe>'}),
      '/embed/v23hhlu/' => http.Response(rumbleEmbed, 200),
      _ => http.Response('', 403),
    };
