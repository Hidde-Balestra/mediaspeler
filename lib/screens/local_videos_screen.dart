import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models.dart';
import '../services/app_state.dart';
import '../services/download_manager.dart';
import '../widgets/common.dart';
import '../widgets/download_button.dart';
import '../widgets/episode_tile.dart';
import 'player_screen.dart';

/// Alles wat zonder internet afspeelt: downloads en zelf gekozen video's.
class LocalVideosScreen extends StatefulWidget {
  const LocalVideosScreen({super.key});

  @override
  State<LocalVideosScreen> createState() => _LocalVideosScreenState();
}

class _LocalVideosScreenState extends State<LocalVideosScreen> {
  MediaKind? _kind;

  Future<void> _pick(BuildContext context) async {
    final state = AppScope.read(context);
    final files = await FilePicker.pickFiles(
      dialogTitle: "Kies video's",
      type: FileType.video,
    );
    if (files.isEmpty) return;
    await state.addLocalVideos([
      for (final f in files)
        LocalVideo(
          // Bestandspad waar mogelijk, anders de content:// URI (Android).
          uri: f.path ?? f.uri.toString(),
          name: f.name,
          added: DateTime.now(),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final allDownloads = state.downloads.all;
    // Zelf gekozen bestanden zijn altijd video's.
    final videos = _kind == MediaKind.audio ? const <LocalVideo>[] : state.localVideos;
    final downloads =
        allDownloads.where((d) => _kind == null || d.item.kind == _kind).toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Op dit apparaat'),
        actions: const [ThemeMenuButton()],
      ),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'fab-local',
        onPressed: () => _pick(context),
        icon: const Icon(Icons.video_file),
        label: const Text("Video's kiezen"),
      ),
      body: state.localVideos.isEmpty && allDownloads.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.video_library,
                        size: 72, color: Theme.of(context).colorScheme.primary),
                    const SizedBox(height: 16),
                    Text("Nog geen video's", style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(height: 8),
                    const Text(
                      "Kies video's van je apparaat, of download een aflevering of video "
                      'om hem zonder internet af te spelen.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.only(bottom: 88),
              itemCount: 1 + downloads.length + videos.length,
              itemBuilder: (context, i) {
                if (i == 0) return _header(context, allDownloads);
                if (i <= downloads.length) return _DownloadTile(download: downloads[i - 1]);
                final v = videos[i - 1 - downloads.length];
                final item = MediaItem.fromLocal(v);
                final saved = state.savedPosition(item.id);
                return Dismissible(
                  key: ValueKey(v.uri),
                  direction: DismissDirection.endToStart,
                  background: Container(
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 24),
                    color: Theme.of(context).colorScheme.errorContainer,
                    child: const Icon(Icons.delete),
                  ),
                  onDismissed: (_) => state.removeLocalVideo(v),
                  child: ListTile(
                    leading: const Cover(fallbackIcon: Icons.movie),
                    title: Text(v.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(saved != null
                        ? 'Verder vanaf ${formatDuration(saved)}'
                        : 'Toegevoegd ${formatDate(v.added)}'),
                    onTap: () async {
                      await state.play(item);
                      if (context.mounted) {
                        Navigator.of(context).push(
                            MaterialPageRoute(builder: (_) => const PlayerScreen()));
                      }
                    },
                  ),
                );
              },
            ),
    );
  }

  Widget _header(BuildContext context, List<Download> downloads) {
    if (downloads.isEmpty) return const SizedBox.shrink();
    final bytes = downloads.fold(0, (sum, d) => sum + d.received);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            children: [
              for (final (kind, label) in const [
                (null, 'Alles'),
                (MediaKind.audio, 'Podcasts'),
                (MediaKind.video, "Video's"),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: _kind == kind,
                  onSelected: (_) => setState(() => _kind = kind),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
            child: Text('Downloads: ${formatBytes(bytes)}',
                style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ),
    );
  }
}

class _DownloadTile extends StatelessWidget {
  final Download download;
  const _DownloadTile({required this.download});

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final d = download;
    final saved = state.savedPosition(d.item.id);
    final status = switch (d.status) {
      DownloadStatus.done => [
          formatBytes(d.received),
          if (saved != null) 'verder vanaf ${formatDuration(saved)}',
        ].join(' · '),
      DownloadStatus.failed => d.error ?? 'Mislukt.',
      _ => downloadLabel(d)!,
    };
    return ListTile(
      leading: Cover(
          url: d.item.imageUrl,
          fallbackIcon: d.item.kind == MediaKind.video ? Icons.movie : Icons.podcasts),
      title: Text(d.item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text([?d.item.subtitle, status].join('\n'),
          maxLines: 3, overflow: TextOverflow.ellipsis),
      trailing: d.status == DownloadStatus.failed
          ? IconButton(
              tooltip: 'Verwijderen',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => confirmRemoveDownload(context, d))
          : DownloadButton(item: d.item, iconOnly: true),
      onTap: () => switch (d.status) {
        DownloadStatus.done => playMediaItem(context, d.item),
        DownloadStatus.failed => state.downloads.start(d.item),
        _ => null,
      },
    );
  }
}
