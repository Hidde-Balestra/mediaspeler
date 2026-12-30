import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mediaspeler/main.dart';
import 'package:mediaspeler/models.dart';
import 'package:mediaspeler/screens/rumble_browser_screen.dart';
import 'package:mediaspeler/services/app_state.dart';
import 'package:mediaspeler/services/podcast_directory.dart';
import 'package:mediaspeler/services/rss_service.dart';
import 'package:mediaspeler/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'odysee_rumble_fixtures.dart';

final _searches = <Uri>[];
bool _odyseeDown = false;

Future<http.Response> _net(http.Request req) async {
  if (req.url.host == 'rumble.com') return rumbleReply(req);
  if (req.url.host == 'itunes.apple.com') {
    return jsonResponse({
      'results': [
        {'collectionName': 'Gidspodcast', 'artistName': 'Maker', 'feedUrl': 'https://pod.example/f'}
      ]
    });
  }
  if (req.url.host == 'lighthouse.odysee.com') {
    if (_odyseeDown) return http.Response('', 500);
    _searches.add(req.url);
    if (req.url.queryParameters['claimType'] == 'channel') return jsonResponse([{'claimId': 'k1'}]);
    final from = int.parse(req.url.queryParameters['from']!);
    return jsonResponse([for (var i = from; i < (from == 0 ? 20 : 21); i++) {'claimId': 'c$i'}]);
  }
  if (req.url.host == 'api.na-backend.odysee.com') {
    final ids = (jsonDecode(req.body)['params']['claim_ids'] as List).cast<String>();
    return jsonResponse({
      'result': {
        'items': [
          for (final id in ids) id == 'k1' ? odyseeChannel : odyseeClaim(id, title: 'Odysee $id')
        ]
      }
    });
  }
  return http.Response(
      '<rss><channel><title>Mijn kanaal</title><item><title>Los</title>'
      '<enclosure url="https://o.example/1.mp4" type="video/mp4"/></item></channel></rss>',
      200);
}

Future<AppState> _open(WidgetTester tester) async {
  _searches.clear();
  _odyseeDown = false;
  tester.view.physicalSize = const Size(1000, 6000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final now = DateTime.now().toIso8601String();
  SharedPreferences.setMockInitialValues({
    'feeds': jsonEncode([{'url': 'https://a.example/rss', 'title': 'Eigen', 'lastFetched': now}]),
    'eps:https://a.example/rss': jsonEncode([
      {'id': '1', 'feedUrl': 'https://a.example/rss', 'title': 'Linux uitleg', 'mediaUrl': 'https://a.example/1.mp3'},
      {'id': '2', 'feedUrl': 'https://a.example/rss', 'title': 'Koken', 'mediaUrl': 'https://a.example/2.mp3'},
    ]),
  });
  final client = MockClient(_net);
  final state = AppState(await Storage.open(),
      rss: RssService(client),
      youtube: FakeYouTube(),
      podcasts: PodcastDirectory(client),
      engine: FakeEngine.new);
  await tester.pumpWidget(MediaspelerApp(state: state));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Ontdek'));
  await tester.pumpAndSettle();
  return state;
}

Future<void> _search(WidgetTester tester, String term) async {
  await tester.enterText(find.byType(TextField), term);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('zoekt in alle bronnen; filters op soort en bron', (tester) async {
    await _open(tester);
    await _search(tester, 'linux');
    expect(find.text('Linux uitleg'), findsOneWidget);
    expect(find.text('Koken'), findsNothing);
    expect(find.text('Gidspodcast'), findsOneWidget);
    expect(find.text('Odysee c0'), findsOneWidget);
    expect(find.text('Zoek "linux" op Rumble'), findsOneWidget);

    await tester.tap(find.text("Video's"));
    await tester.pumpAndSettle();
    expect(find.text('Linux uitleg'), findsNothing);
    expect(find.text('Gidspodcast'), findsNothing);
    expect(find.text('Zoek "linux" op Rumble'), findsOneWidget);
    expect(_searches.last.queryParameters['claimType'] == 'file' ||
        _searches.any((u) => u.queryParameters['mediaType'] == 'video'), isTrue);

    await tester.tap(find.text('Podcasts').first);
    await tester.pumpAndSettle();
    expect(find.text('Gidspodcast'), findsOneWidget);
    expect(find.text('Zoek "linux" op Rumble'), findsNothing);

    await tester.tap(find.text('Mijn feeds'));
    await tester.pumpAndSettle();
    expect(find.text('Linux uitleg'), findsOneWidget);
    expect(find.text('Gidspodcast'), findsNothing);
    expect(find.text('Odysee c0'), findsNothing);
  });

  testWidgets('meer laden en een kanaal volgen', (tester) async {
    final state = await _open(tester);
    await _search(tester, 'linux');
    expect(find.text('Odysee c20'), findsNothing);
    await tester.tap(find.text('Meer laden'));
    await tester.pumpAndSettle();
    expect(find.text('Odysee c20'), findsOneWidget);
    expect(find.text('Meer laden'), findsNothing);

    await tester.tap(find.text('Odysee c0'));
    await tester.pumpAndSettle();
    expect(find.text('Downloaden'), findsOneWidget);
    await tester.tap(find.text('Kanaal volgen'));
    await tester.pumpAndSettle();
    expect(state.feeds.last.url, r'https://odysee.com/$/rss/@Kanaal:k1');
    expect(find.text('Los'), findsOneWidget, reason: 'kanaal is geopend');
  });

  testWidgets('storing bij Odysee: melding, andere bronnen blijven staan', (tester) async {
    await _open(tester);
    _odyseeDown = true;
    await _search(tester, 'linux');
    expect(find.textContaining('Zoeken mislukt bij Odysee'), findsOneWidget);
    expect(find.text('Gidspodcast'), findsOneWidget);
    _odyseeDown = false;
    await tester.tap(find.text('Opnieuw'));
    await tester.pumpAndSettle();
    expect(find.text('Odysee c0'), findsOneWidget);
  });

  testWidgets('getikte Rumble-video: luisteren, kijken en downloaden', (tester) async {
    final state = await _open(tester);
    await tester.pumpWidget(AppScope(
        state: state,
        child: MaterialApp(
            home: Scaffold(
                body: RumbleVideoBar(
                    url: 'https://rumble.com/vabc1-titel.html', onClose: () {})))));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Luisteren (alleen audio)'), findsOneWidget);
    expect(find.text('Downloaden'), findsOneWidget);
    expect(find.text('Download om te luisteren'), findsOneWidget);
    await tester.tap(find.text('Luisteren (alleen audio)'));
    await tester.pumpAndSettle();
    expect((state.player as FakeEngine).opened.single.$1, 'https://cdn.example/240.mp4');
    expect(state.current!.kind, MediaKind.audio);
  });

  testWidgets('op apparaat: downloads met status en filter, verwijderen na bevestiging',
      (tester) async {
    Map<String, Object?> d(String id, String kind, bool done) => {
          'item': {'id': id, 'title': 'Titel $id', 'uri': 'https://x/$id', 'kind': kind},
          'fileName': id, 'done': done, 'received': 5 * 1024 * 1024,
        };
    SharedPreferences.setMockInitialValues({
      'downloads': jsonEncode([d('a', 'audio', true), d('v', 'video', false)]),
    });
    final state = AppState(await Storage.open(),
        rss: RssService(MockClient(_net)), youtube: FakeYouTube(), podcasts: FakePodcasts());
    await tester.pumpWidget(MediaspelerApp(state: state));
    await tester.tap(find.text('Op apparaat'));
    await tester.pumpAndSettle();
    expect(find.text('5.0 MB'), findsOneWidget);
    expect(find.textContaining('Onderbroken'), findsOneWidget);

    await tester.tap(find.text('Podcasts'));
    await tester.pumpAndSettle();
    expect(find.text('Titel a'), findsOneWidget);
    expect(find.text('Titel v'), findsNothing);

    await tester.tap(find.byTooltip('Download verwijderen'));
    await tester.pumpAndSettle();
    expect(find.text('Download verwijderen?'), findsOneWidget);
    await tester.tap(find.text('Annuleren'));
    await tester.pumpAndSettle();
    expect(state.downloads['a'], isNotNull);
  });
}
