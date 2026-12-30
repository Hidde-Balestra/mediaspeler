import 'package:flutter/material.dart';

import '../models.dart';
import '../services/app_state.dart';
import '../services/odysee_service.dart';
import '../services/podcast_directory.dart';
import '../services/source_resolver.dart';
import '../widgets/common.dart';
import '../widgets/episode_tile.dart';
import 'feed_detail_screen.dart';
import 'rumble_browser_screen.dart';

/// Zoeken in je eigen feeds, de podcastgids, Odysee en Rumble, met filters op
/// soort (podcasts/video's) en bron.
class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen({super.key});

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

enum _Source {
  all('Alle bronnen'),
  mine('Mijn feeds'),
  directory('Podcastgids'),
  odysee('Odysee'),
  rumble('Rumble');

  final String label;
  const _Source(this.label);
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  final _controller = TextEditingController();
  String _term = '';
  MediaKind? _kind;
  _Source _source = _Source.all;

  /// Telt op bij elke zoekopdracht: late antwoorden op een oude worden genegeerd.
  int _run = 0;
  bool _busy = false;
  bool _loadingMore = false;
  List<PodcastMatch> _podcasts = const [];
  List<OdyseeChannel> _channels = const [];
  List<OdyseeItem> _items = const [];
  bool _hasMore = false;
  int _from = 0;
  final List<String> _errors = [];

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool _shows(_Source s) => _source == _Source.all || _source == s;

  /// De podcastgids kent alleen podcasts, Rumble alleen video's.
  bool get _showsDirectory => _shows(_Source.directory) && _kind != MediaKind.video;
  bool get _showsRumble => _shows(_Source.rumble) && _kind != MediaKind.audio;

  void _submit() {
    _term = _controller.text.trim();
    _search();
  }

  Future<void> _search() async {
    final run = ++_run;
    final state = AppScope.read(context);
    final term = _term;
    setState(() {
      _podcasts = const [];
      _channels = const [];
      _items = const [];
      _hasMore = false;
      _loadingMore = false;
      _from = 0;
      _errors.clear();
      _busy = term.isNotEmpty;
    });
    if (term.isEmpty) return;

    // Elke bron apart: valt er een uit, dan blijven de andere resultaten staan.
    Future<void> part<T>(String name, Future<T> Function() load, void Function(T) show) async {
      try {
        final result = await load();
        if (mounted && run == _run) setState(() => show(result));
      } catch (_) {
        if (mounted && run == _run) setState(() => _errors.add(name));
      }
    }

    await Future.wait([
      if (_showsDirectory)
        part('de podcastgids', () => state.podcasts.search(term),
            (r) => _podcasts = SourceResolver.dedupe(r)),
      if (_shows(_Source.odysee)) ...[
        part('Odysee', () => state.odysee.search(term, kind: _kind), (page) {
          _items = page.items;
          _hasMore = page.hasMore;
          _from = OdyseeService.pageSize;
        }),
        part('Odysee-kanalen', () => state.odysee.searchChannels(term), (r) => _channels = r),
      ],
    ]);
    if (mounted && run == _run) setState(() => _busy = false);
  }

  Future<void> _more() async {
    final run = _run;
    setState(() => _loadingMore = true);
    try {
      final page = await AppScope.read(context).odysee.search(_term, kind: _kind, from: _from);
      if (!mounted || run != _run) return;
      final known = _items.map((i) => i.episode.id).toSet();
      setState(() {
        _items = [..._items, ...page.items.where((i) => !known.contains(i.episode.id))];
        _hasMore = page.hasMore;
        _from += OdyseeService.pageSize;
      });
    } catch (_) {
      if (mounted && run == _run) _message('Meer laden mislukt; controleer je verbinding.');
    } finally {
      if (mounted && run == _run) setState(() => _loadingMore = false);
    }
  }

  void _message(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// Volgt een podcast of kanaal (als dat nog niet zo was) en opent hem.
  Future<void> _follow(String feedUrl, String title) async {
    final state = AppScope.read(context);
    var feed = state.feedByUrl(feedUrl);
    if (feed == null) {
      _message('"$title" toevoegen…');
      try {
        feed = await state.addFeed(feedUrl);
      } catch (e) {
        if (mounted) _message('Toevoegen mislukt: ${e.toString().replaceFirst('Exception: ', '')}');
        return;
      }
      if (!mounted) return;
      _message('"${feed.title}" toegevoegd aan je feeds.');
    }
    final found = feed;
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => FeedDetailScreen(feed: found)));
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Ontdek'), actions: const [ThemeMenuButton()]),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: TextField(
              controller: _controller,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: "Zoek podcasts en video's",
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: 'Zoeken',
                  icon: const Icon(Icons.arrow_forward),
                  onPressed: _submit,
                ),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ),
          _filters(),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          Expanded(child: _term.isEmpty ? const _Intro() : _results(state)),
        ],
      ),
    );
  }

  Widget _filters() => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            _chipRow([
              for (final (kind, label, icon) in const [
                (null, 'Alles', Icons.all_inclusive),
                (MediaKind.audio, 'Podcasts', Icons.headphones),
                (MediaKind.video, "Video's", Icons.smart_display),
              ])
                ChoiceChip(
                  avatar: Icon(icon, size: 18),
                  label: Text(label),
                  selected: _kind == kind,
                  onSelected: (_) {
                    _kind = kind;
                    _search();
                  },
                ),
            ]),
            _chipRow([
              for (final s in _Source.values)
                ChoiceChip(
                  label: Text(s.label),
                  selected: _source == s,
                  onSelected: (_) {
                    _source = s;
                    _search();
                  },
                ),
            ]),
          ],
        ),
      );

  Widget _chipRow(List<Widget> chips) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(children: [
          for (final c in chips) Padding(padding: const EdgeInsets.only(right: 8), child: c),
        ]),
      );

  Widget _results(AppState state) {
    final mine = _shows(_Source.mine)
        ? state.searchEpisodes(_term, kind: _kind).take(_source == _Source.mine ? 100 : 5).toList()
        : const <(Episode, Feed)>[];
    final rows = <Widget>[
      if (_errors.isNotEmpty)
        ListTile(
          leading: Icon(Icons.cloud_off, color: Theme.of(context).colorScheme.error),
          title: Text('Zoeken mislukt bij ${_errors.join(' en ')}.'),
          trailing: TextButton(onPressed: _search, child: const Text('Opnieuw')),
        ),
      if (mine.isNotEmpty) ...[
        const _Header('In je feeds'),
        for (final (e, f) in mine) EpisodeTile(episode: e, feed: f, showFeed: true),
      ],
      if (_podcasts.isNotEmpty) ...[
        const _Header('Podcasts'),
        for (final p in _podcasts)
          _followTile(state, p.feedUrl, p.title, p.author, p.imageUrl, Icons.podcasts),
      ],
      if (_showsRumble) ...[
        const _Header('Rumble'),
        ListTile(
          leading: const Cover(fallbackIcon: Icons.travel_explore),
          title: Text('Zoek "$_term" op Rumble'),
          subtitle: Text(canBrowseRumble
              ? 'Tik daar op een video om hem hier af te spelen of te downloaden.'
              : 'Opent je browser. Plak de link van een video bij "Feed toevoegen".'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => openRumbleSearch(context, _term),
        ),
      ],
      if (_channels.isNotEmpty) ...[
        const _Header('Kanalen op Odysee'),
        for (final c in _channels)
          _followTile(state, c.feedUrl, c.title, c.name, c.imageUrl, Icons.person),
      ],
      if (_items.isNotEmpty) ...[
        const _Header('Op Odysee'),
        for (final i in _items) _odyseeTile(state, i),
        if (_hasMore)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Center(
              child: OutlinedButton(
                onPressed: _loadingMore ? null : _more,
                child: Text(_loadingMore ? 'Laden…' : 'Meer laden'),
              ),
            ),
          ),
      ],
    ];
    if (rows.isEmpty) {
      return _busy
          ? const SizedBox.shrink()
          : const Center(child: Text('Niets gevonden met deze filters.'));
    }
    return ListView.builder(
        padding: const EdgeInsets.only(bottom: 16),
        itemCount: rows.length,
        itemBuilder: (_, i) => rows[i]);
  }

  Widget _odyseeTile(AppState state, OdyseeItem item) {
    final channel = item.channel;
    final followed = channel == null ? null : state.feedByUrl(channel.feedUrl);
    return EpisodeTile(
      episode: item.episode,
      feed: followed ??
          Feed(url: channel?.feedUrl ?? '', title: channel?.title ?? 'Odysee'),
      showFeed: true,
      onFollow: channel == null || followed != null
          ? null
          : () => _follow(channel.feedUrl, channel.title),
    );
  }

  Widget _followTile(AppState state, String feedUrl, String title, String subtitle,
      String? image, IconData icon) {
    final followed = state.feedByUrl(feedUrl) != null;
    return ListTile(
      leading: Cover(url: image, fallbackIcon: icon),
      title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(followed ? '$subtitle · je volgt dit al' : subtitle,
          maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Icon(followed ? Icons.chevron_right : Icons.add_circle_outline),
      onTap: () => _follow(feedUrl, title),
    );
  }
}

class _Header extends StatelessWidget {
  final String label;
  const _Header(this.label);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(label,
            style: Theme.of(context)
                .textTheme
                .titleSmall
                ?.copyWith(color: Theme.of(context).colorScheme.primary)),
      );
}

class _Intro extends StatelessWidget {
  const _Intro();

  @override
  Widget build(BuildContext context) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: Column(
            children: [
              Icon(Icons.travel_explore, size: 72, color: Theme.of(context).colorScheme.primary),
              const SizedBox(height: 16),
              Text('Zoek iets om te luisteren of te kijken',
                  style: Theme.of(context).textTheme.titleLarge, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              const Text('In je eigen feeds, de podcastgids, Odysee en Rumble.',
                  textAlign: TextAlign.center),
            ],
          ),
        ),
      );
}
