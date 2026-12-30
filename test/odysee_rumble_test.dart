import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mediaspeler/models.dart';
import 'package:mediaspeler/services/odysee_service.dart';
import 'package:mediaspeler/services/podcast_directory.dart';
import 'package:mediaspeler/services/rss_service.dart';
import 'package:mediaspeler/services/rumble_service.dart';
import 'package:mediaspeler/services/source_resolver.dart';
import 'package:xml/xml.dart';

import 'fakes.dart';
import 'odysee_rumble_fixtures.dart';

void main() {
  group('Odysee', () {
    test('zoeken: volgorde van de zoekmachine, betaald en documenten eruit', () async {
      final log = <Uri>[];
      final o = OdyseeService(MockClient((req) async {
        log.add(req.url);
        if (req.url.host == 'lighthouse.odysee.com') {
          return jsonResponse([
            for (final id in ['b', 'a', 'betaald', 'leden', 'doc', 'weg']) {'claimId': id}
          ]);
        }
        expect(jsonDecode(req.body)['method'], 'claim_search');
        return jsonResponse({
          'result': {
            'items': [
              odyseeClaim('a', title: 'Eerste'),
              odyseeClaim('b', title: 'Tweede', type: 'audio', mime: 'audio/mpeg'),
              odyseeClaim('betaald', fee: true),
              odyseeClaim('leden', tags: ['c:members-only']),
              odyseeClaim('doc', type: 'document', mime: 'text/markdown'),
            ]
          }
        });
      }));
      final page = await o.search('test', kind: MediaKind.video, from: 20);
      expect(page.items.map((i) => i.episode.title), ['Tweede', 'Eerste']);
      expect(page.hasMore, isFalse);
      expect(log.first.queryParameters, containsPair('mediaType', 'video'));
      expect(log.first.queryParameters, containsPair('from', '20'));

      final e = page.items.first.episode;
      expect(e.kind, MediaKind.audio);
      expect(e.mediaUrl, r'https://odysee.com/$/rss/media/video-b/b/abcdef.mp3');
      expect(isOdyseeMedia(e.mediaUrl), isTrue);
      expect(e.duration, const Duration(seconds: 90));
      expect(page.items.first.channel!.feedUrl, r'https://odysee.com/$/rss/@Kanaal:k1');
    });

    test('links omzetten', () {
      String? l(String u) => OdyseeService.lbryUrl(Uri.parse(u));
      expect(l('https://odysee.com/@K:8/video:e'), 'lbry://@K:8/video:e');
      expect(l('https://odysee.com/@K:8?view=content'), 'lbry://@K:8');
      expect(l(r'https://odysee.com/$/embed/@K:8/video:e'), 'lbry://@K:8/video:e');
      expect(l('https://odysee.com/\$/embed/video/${'a' * 40}'), 'lbry://video:${'a' * 40}');
      expect(l(r'https://odysee.com/$/rss/@K:8'), 'lbry://@K:8');
      expect(l(r'https://odysee.com/$/search?q=x'), isNull);
      expect(l('https://odysee.com/'), isNull);
    });

    SourceResolver resolver(Object? claim) => SourceResolver(
        client: MockClient((req) async => jsonResponse({
              'result': {(jsonDecode(req.body)['params']['urls'] as List).single: claim}
            })));

    test('kanaallink wordt een feed, videolink direct afspeelbaar', () async {
      final ch = await resolver(odyseeChannel).resolve('odysee.com/@Kanaal:k');
      expect((ch as FeedSource).feedUrl, r'https://odysee.com/$/rss/@Kanaal:k1');

      final v = await resolver(odyseeClaim('a', title: 'Film')).resolve('https://odysee.com/@Kanaal:k/film:a');
      final item = (v as PlayableSource).toItem();
      expect((item.title, item.subtitle, item.kind), ('Film', 'Mijn kanaal', MediaKind.video));
    });

    test('onbekende of betaalde link: melding', () async {
      final r = await resolver({'error': {'name': 'NOT_FOUND'}}).resolve('https://odysee.com/niks:1');
      expect((r as Unsupported).message, contains('Niet gevonden'));
      final p = await resolver(odyseeClaim('a', fee: true)).resolve('https://odysee.com/film:a');
      expect((p as Unsupported).message, contains('niet vrij'));
    });

    test('RSS-feed: blogposts worden overgeslagen', () {
      final r = RssService().parse('u', XmlDocument.parse('''<rss><channel><title>K</title>
        <item><title>Blog</title><enclosure url="https://o/x.md" type="text/markdown"/></item>
        <item><title>Video</title><enclosure url="https://o/x.mp4" type="video/mp4"/></item>
        </channel></rss>'''));
      expect(r.episodes.single.title, 'Video');
    });
  });

  group('Rumble', () {
    test('herkent videolinks', () {
      for (final u in [
        'https://rumble.com/v263mei-pink-joins.html?x=1',
        'https://rumble.com/v263mei',
        'https://rumble.com/embed/v23hhlu/',
      ]) {
        expect(RumbleService.isVideoUrl(u), isTrue, reason: u);
      }
      for (final u in [
        'https://rumble.com/videos',
        'https://rumble.com/c/Kanaal',
        'https://rumble.com/search/video?q=v1',
        'https://voorbeeld.nl/v263mei-x.html',
      ]) {
        expect(RumbleService.isVideoUrl(u), isFalse, reason: u);
      }
    });

    test('kijkpagina → embed → gegevens en bestand', () async {
      final r = RumbleService(MockClient(rumbleReply));
      final v = await r.lookup('https://rumble.com/vabc1-titel.html');
      expect(v.embedId, 'v23hhlu');
      expect(v.title, "Don't {Cancel}, \"Us\"");
      expect(v.author, "Maker's");
      expect(v.duration, const Duration(seconds: 3853));
      expect(v.published!.toUtc(), DateTime.utc(2023, 1, 18, 13));
      expect(v.files.map((f) => f.height), [240, 480, 720, 1080]);

      const embed = 'https://rumble.com/embed/v23hhlu/';
      expect((await r.streamUrl(embed, audioOnly: false)).path, '/720.mp4');
      expect((await r.streamUrl(embed, audioOnly: true)).path, '/240.mp4');
      expect((await r.downloadUrl(embed, audioOnly: false)).path, '/480.mp4');
    });

    test('livestream speelt via HLS, maar is niet te downloaden', () async {
      final r = RumbleService(MockClient((_) async => http.Response(
          'p.f["v9"]={"ua":{"hls":{"auto":{"url":"https:\\/\\/c.example\\/l.m3u8"}}},"title":"Live",loaded:v()}',
          200)));
      const embed = 'https://rumble.com/embed/v9/';
      expect((await r.streamUrl(embed, audioOnly: false)).path, '/l.m3u8');
      expect(r.downloadUrl(embed, audioOnly: false), throwsA(isA<RumbleException>()));
    });

    test('verwijderd, onbekend of onverwacht: duidelijke fout', () async {
      Matcher fout(String s) => throwsA(isA<RumbleException>().having((e) => e.message, 'm', contains(s)));
      RumbleService met(int code, [String body = '']) =>
          RumbleService(MockClient((_) async => http.Response(body, code)));
      expect(met(410).lookup('https://rumble.com/embed/v1/'), fout('niet (meer)'));
      expect(met(403).lookup('https://rumble.com/embed/v1/'), fout('403'));
      expect(met(200, 'x').lookup('https://rumble.com/embed/v1/'), fout('onverwacht'));
      expect(met(404).lookup('https://rumble.com/v1a-x.html'), fout('niet gevonden'));
    });

    test('links in "Toevoegen": video, kanaal met en zonder podcastversie', () async {
      const match = PodcastMatch(title: 'Show', author: 'Maker', feedUrl: 'https://p/f');
      SourceResolver r(PodcastMatch? m) =>
          SourceResolver(client: MockClient(rumbleReply), directory: FakePodcasts(m));
      final v = await r(null).resolve('https://rumble.com/vabc1-titel.html') as PlayableSource;
      expect(v.toItem().uri, 'https://rumble.com/embed/v23hhlu/');
      expect((await r(match).resolve('rumble.com/c/Show') as PodcastChoice).via, 'Rumble');
      expect(await r(null).resolve('rumble.com/c/Show'), isA<Unsupported>());
      expect(await r(match).resolve('rumble.com/c/c-2010567'), isA<Unsupported>());
    });
  });
}
