import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mediaspeler/models.dart';
import 'package:mediaspeler/services/app_state.dart';
import 'package:mediaspeler/services/download_manager.dart';
import 'package:mediaspeler/services/rss_service.dart';
import 'package:mediaspeler/services/rumble_service.dart';
import 'package:mediaspeler/services/storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';
import 'odysee_rumble_fixtures.dart';

const _item = MediaItem(
    id: 'e1', title: 'Aflevering', uri: 'https://pod.example/1.mp3', kind: MediaKind.audio);

typedef _Reply = Future<http.StreamedResponse> Function(http.BaseRequest);

http.StreamedResponse _res(List<int> body, int code, {int? length, String type = 'audio/mpeg'}) =>
    http.StreamedResponse(Stream.value(body), code,
        contentLength: length ?? body.length, headers: {'content-type': type});

void main() {
  late Directory dir;
  late Storage storage;
  final requests = <http.BaseRequest>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    storage = await Storage.open();
    dir = await Directory.systemTemp.createTemp('mediaspeler_test');
    requests.clear();
  });
  tearDown(() => dir.delete(recursive: true));

  DownloadManager manager(_Reply reply) {
    final client = MockClient.streaming((req, _) {
      requests.add(req);
      return reply(req);
    });
    return DownloadManager(storage,
        client: client,
        rumble: RumbleService(MockClient(rumbleReply)),
        baseDir: () async => dir);
  }

  Future<void> until(DownloadManager m, bool Function() ok) async {
    for (var i = 0; i < 500 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'status: ${m.all.map((d) => '${d.status} ${d.error}')}');
  }

  List<File> files() => Directory('${dir.path}/downloads').listSync().whereType<File>().toList();

  test('downloaden, bewaren, na herstart nog aanwezig, verwijderen', () async {
    final m = manager((_) async => _res([1, 2, 3], 200));
    await m.start(_item);
    await until(m, () => m['e1']!.isDone);
    expect(await File((await m.localPath(_item))!).readAsBytes(), [1, 2, 3]);
    expect(m['e1']!.fileName, endsWith('.mp3'));
    await Future<void>.delayed(Duration.zero);

    final again = manager((_) => throw StateError('geen netwerk nodig'));
    expect(again['e1']!.isDone, isTrue);
    expect(await again.localPath(_item), isNotNull);
    await again.remove('e1');
    expect(files(), isEmpty);
    expect(storage.loadDownloads(), isEmpty);
  });

  test('afgebroken verbinding: mislukt, daarna verder met de rest', () async {
    var first = true;
    final m = manager((req) async {
      if (first) {
        first = false;
        return _res([1, 2], 200, length: 4);
      }
      return _res([3, 4], 206);
    });
    await m.start(_item);
    await until(m, () => m['e1']!.status == DownloadStatus.failed);
    expect(await m.localPath(_item), isNull);
    await m.start(_item);
    await until(m, () => m['e1']!.isDone);
    expect(requests.last.headers['Range'], 'bytes=2-');
    expect(files().single.readAsBytesSync(), [1, 2, 3, 4]);
  });

  test('server negeert Range (200) of weigert hem (416): opnieuw vanaf het begin', () async {
    for (final refuse in [false, true]) {
      var n = 0;
      final m = manager((req) async {
        if (n++ == 0) return _res([1, 2], 200, length: 4);
        if (refuse && req.headers.containsKey('Range')) return _res([], 416);
        return _res([5, 6, 7], 200);
      });
      await m.start(_item);
      await until(m, () => m['e1']!.status == DownloadStatus.failed);
      await m.start(_item);
      await until(m, () => m['e1']!.isDone);
      expect(files().single.readAsBytesSync(), [5, 6, 7]);
      await m.remove('e1');
    }
  });

  test('foutpagina of HTTP-fout wordt niet als media bewaard', () async {
    for (final r in [() => _res([1], 200, type: 'text/html'), () => _res([1], 404)]) {
      final m = manager((_) async => r());
      await m.start(_item);
      await until(m, () => m['e1']!.status == DownloadStatus.failed);
      expect(files(), isEmpty);
      await m.remove('e1');
    }
  });

  test('stoppen tijdens het downloaden ruimt het bestand op', () async {
    final body = StreamController<List<int>>();
    final m = manager((_) async => http.StreamedResponse(body.stream, 200, contentLength: 9));
    await m.start(_item);
    body.add([1, 2, 3]);
    await until(m, () => m['e1']!.received == 3);
    final removed = m.remove('e1');
    body.add([4]);
    await removed;
    expect(files(), isEmpty);
    expect(m.all, isEmpty);
    await body.close();
  });

  test('hooguit twee tegelijk; de rest wacht', () async {
    final gates = <Completer<void>>[];
    final m = manager((_) async {
      final c = Completer<void>();
      gates.add(c);
      await c.future;
      return _res([1], 200);
    });
    for (var i = 0; i < 3; i++) {
      await m.start(MediaItem(
          id: '$i', title: '$i', uri: 'https://pod.example/$i.mp3', kind: MediaKind.audio));
    }
    await until(m, () => gates.length == 2);
    expect(m['2']!.status, DownloadStatus.queued);
    gates[0].complete();
    await until(m, () => gates.length == 3);
    gates[1].complete();
    gates[2].complete();
    await until(m, () => m.all.every((d) => d.isDone));
  });

  test('Rumble: klein bestand voor luisteren, en dat telt niet als video', () async {
    final m = manager((_) async => _res([1], 200, type: 'video/mp4'));
    const audio = MediaItem(
        id: 'r', title: 'R', uri: 'https://rumble.com/embed/v23hhlu/', kind: MediaKind.audio);
    const video = MediaItem(
        id: 'r', title: 'R', uri: 'https://rumble.com/embed/v23hhlu/', kind: MediaKind.video);
    await m.start(audio);
    await until(m, () => m['r']!.isDone);
    expect(requests.single.url.path, '/240.mp4');
    expect(await m.localPath(audio), isNotNull);
    expect(await m.localPath(video), isNull);
  });

  test('YouTube, HLS en lokale bestanden zijn niet te downloaden', () {
    bool can(String uri, [String? yt]) => DownloadManager.canDownload(
        MediaItem(id: 'x', title: 'x', uri: uri, kind: MediaKind.video, youtubeId: yt));
    expect(can('https://www.youtube.com/watch?v=dQw4w9WgXcQ', 'dQw4w9WgXcQ'), isFalse);
    expect(can('https://a.example/live.m3u8'), isFalse);
    expect(can('content://media/1'), isFalse);
    expect(can('C:/film.mp4'), isFalse);
    expect(can('https://a.example/film.mp4'), isTrue);
  });

  test('opruimen verwijdert alleen bestanden zonder download', () async {
    final m = manager((_) async => _res([1], 200));
    await m.start(_item);
    await until(m, () => m['e1']!.isDone);
    File('${dir.path}/downloads/oud.mp4').writeAsBytesSync([1]);
    await m.cleanUp();
    expect(files().length, 1);
    expect(await m.localPath(_item), isNotNull);
  });

  testWidgets('afspelen gebruikt het bestand; zonder download de stream', (tester) async {
    await tester.runAsync(() async {
      final m = manager((_) async => _res([1], 200));
      final engine = FakeEngine();
      final state = AppState(storage,
          rss: RssService(MockClient(rumbleReply)),
          youtube: FakeYouTube(),
          podcasts: FakePodcasts(),
          downloads: m,
          engine: () => engine);
      await m.start(_item);
      await until(m, () => m['e1']!.isDone);
      await state.play(_item);
      expect(engine.opened.last.$1, await m.localPath(_item));

      await state.play(const MediaItem(
          id: 'r', title: 'R', uri: 'https://rumble.com/embed/v23hhlu/', kind: MediaKind.video));
      expect(engine.opened.last.$1, 'https://cdn.example/720.mp4');
      state.dispose();
    });
  });
}
