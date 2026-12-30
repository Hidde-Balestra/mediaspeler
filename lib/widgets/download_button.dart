import 'package:flutter/material.dart';

import '../models.dart';
import '../services/app_state.dart';
import '../services/download_manager.dart';

String formatBytes(int bytes) {
  final mb = bytes / (1024 * 1024);
  return mb >= 1024 ? '${(mb / 1024).toStringAsFixed(1)} GB' : '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
}

/// Korte status voor in een lijst, of null als er geen download is.
String? downloadLabel(Download? d) => switch (d?.status) {
      null => null,
      DownloadStatus.queued => 'wacht op download',
      DownloadStatus.running => d!.progress == null
          ? 'downloaden: ${formatBytes(d.received)}'
          : 'downloaden: ${(d.progress! * 100).floor()}%',
      DownloadStatus.done => 'gedownload',
      DownloadStatus.failed => 'download mislukt',
    };

/// Vraagt om bevestiging en verwijdert dan de download.
Future<void> confirmRemoveDownload(BuildContext context, Download d) async {
  final state = AppScope.read(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('Download verwijderen?'),
      content: Text(d.item.title),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Annuleren')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Verwijderen')),
      ],
    ),
  );
  if (ok == true) await state.downloads.remove(d.item.id);
}

/// Downloaden, voortgang (tik = stoppen), opnieuw proberen of verwijderen.
/// Onzichtbaar voor items die niet te downloaden zijn.
class DownloadButton extends StatelessWidget {
  final MediaItem item;
  final bool iconOnly;
  final String label;
  const DownloadButton(
      {super.key, required this.item, this.iconOnly = false, this.label = 'Downloaden'});

  @override
  Widget build(BuildContext context) {
    if (!DownloadManager.canDownload(item)) return const SizedBox.shrink();
    final manager = AppScope.of(context).downloads;
    final d = manager[item.id];

    final (Widget icon, String text, VoidCallback action) = switch (d?.status) {
      null => (const Icon(Icons.download), label, () => manager.start(item)),
      DownloadStatus.queued || DownloadStatus.running => (
          SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, value: d!.progress)),
          d.progress == null
              ? 'Download stoppen'
              : 'Download stoppen (${(d.progress! * 100).floor()}%)',
          () => manager.remove(item.id),
        ),
      DownloadStatus.failed => (
          const Icon(Icons.refresh),
          'Download hervatten',
          () => manager.start(d!.item),
        ),
      DownloadStatus.done => (
          const Icon(Icons.download_done),
          'Download verwijderen',
          () => confirmRemoveDownload(context, d!),
        ),
    };
    return iconOnly
        ? IconButton(tooltip: text, icon: icon, onPressed: action)
        : OutlinedButton.icon(onPressed: action, icon: icon, label: Text(text));
  }
}
