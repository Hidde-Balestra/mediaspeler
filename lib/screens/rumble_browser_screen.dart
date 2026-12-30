import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../models.dart';
import '../services/app_state.dart';
import '../services/rumble_service.dart';
import '../widgets/episode_tile.dart';

/// Of Rumble in de app te doorzoeken is (webview: Android en iOS).
bool get canBrowseRumble => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// Rumble laat zijn zoekpagina alleen in een echte browser zien. Daarom zoekt de
/// gebruiker daar zelf: in een browservenster in de app, of in de eigen browser.
Future<void> openRumbleSearch(BuildContext context, String term) async {
  final url = Uri.https('rumble.com', '/search/video', {'q': term});
  if (canBrowseRumble) {
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => RumbleBrowserScreen(url: url)));
  } else {
    await launchUrl(url, mode: LaunchMode.externalApplication);
  }
}

/// Browservenster op Rumble. Tik je op een video, dan verschijnt die onderin om
/// in de app af te spelen of te downloaden.
class RumbleBrowserScreen extends StatefulWidget {
  final Uri url;
  const RumbleBrowserScreen({super.key, required this.url});

  @override
  State<RumbleBrowserScreen> createState() => _RumbleBrowserScreenState();
}

class _RumbleBrowserScreenState extends State<RumbleBrowserScreen> {
  late final WebViewController _web;
  int _progress = 0;
  String? _videoUrl;

  @override
  void initState() {
    super.initState();
    _web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onNavigationRequest: (request) {
          if (!request.isMainFrame || !RumbleService.isVideoUrl(request.url)) {
            return NavigationDecision.navigate;
          }
          // Video: hier tonen in plaats van op de site (die zou zelf gaan afspelen).
          _show(request.url);
          return NavigationDecision.prevent;
        },
      ))
      ..loadRequest(widget.url);
  }

  void _show(String url) {
    if (mounted) setState(() => _videoUrl = url);
  }

  Future<void> _back() async {
    final nav = Navigator.of(context);
    if (await _web.canGoBack()) {
      await _web.goBack();
    } else {
      nav.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final video = _videoUrl;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_back());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: 'Sluiten',
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.of(context).pop(),
          ),
          title: const Text('Rumble'),
          bottom: _progress < 100
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: LinearProgressIndicator(minHeight: 2, value: _progress / 100))
              : null,
        ),
        body: Column(
          children: [
            Expanded(child: WebViewWidget(controller: _web)),
            if (video != null)
              RumbleVideoBar(
                key: ValueKey(video),
                url: video,
                onClose: () => setState(() => _videoUrl = null),
              ),
          ],
        ),
      ),
    );
  }
}

/// Zoekt een Rumble-link op en toont de video met afspeelknop (tik voor meer).
class RumbleVideoBar extends StatefulWidget {
  final String url;
  final VoidCallback onClose;
  const RumbleVideoBar({super.key, required this.url, required this.onClose});

  @override
  State<RumbleVideoBar> createState() => _RumbleVideoBarState();
}

class _RumbleVideoBarState extends State<RumbleVideoBar> {
  late final Future<RumbleVideo> _video = AppScope.read(context).rumble.lookup(widget.url);

  @override
  Widget build(BuildContext context) => Material(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        child: SafeArea(
          top: false,
          child: Row(
            children: [
              Expanded(
                child: FutureBuilder<RumbleVideo>(
                  future: _video,
                  builder: (context, snap) {
                    if (snap.hasError) {
                      final e = snap.error;
                      return ListTile(
                          leading: const Icon(Icons.error_outline),
                          title: Text(e is RumbleException ? e.message : 'Geen verbinding.'));
                    }
                    final v = snap.data;
                    if (v == null) {
                      return const ListTile(
                          leading: CircularProgressIndicator(), title: Text('Video ophalen…'));
                    }
                    return EpisodeTile(
                      episode: v.toEpisode(),
                      feed: Feed(url: '', title: v.author ?? 'Rumble'),
                      showFeed: true,
                    );
                  },
                ),
              ),
              IconButton(
                  tooltip: 'Verbergen', icon: const Icon(Icons.close), onPressed: widget.onClose),
            ],
          ),
        ),
      );
}
