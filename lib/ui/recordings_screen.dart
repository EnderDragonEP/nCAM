import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../camera/models.dart';
import '../camera/recordings.dart';
import '../downloads/downloader.dart';
import '../l10n/l10n.dart';
import '../state/clip_names.dart';
import '../state/downloads.dart';
import '../state/session.dart';
import 'clip_thumbnail.dart';
import 'fast_mode.dart';
import 'format.dart';
import 'picture_screen.dart';
import 'recording_search.dart';

enum LensFilter { both, front, rear }

class RecordingsScreen extends ConsumerStatefulWidget {
  const RecordingsScreen({super.key, this.onBack});

  /// When shown inside the dock, the back arrow returns to the home page.
  final VoidCallback? onBack;

  @override
  ConsumerState<RecordingsScreen> createState() => _RecordingsScreenState();
}

class _RecordingsScreenState extends ConsumerState<RecordingsScreen> {
  LensFilter _filter = LensFilter.both;
  bool _selecting = false;
  final Set<String> _selected = {};
  bool _searching = false;
  final _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    // Fresh list every time the page opens. After the first frame, because starting a
    // refresh changes the session while the page is still being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  /// The list was already read the hard way ([_readPaused]) since it last came by
  /// itself; a camera that still sends none is not paused over and over.
  bool _pausedForList = false;

  /// Reads the list again.
  Future<void> _refresh() {
    _pausedForList = false;
    return ref.read(sessionProvider.notifier).refreshWhenIdle();
  }

  /// The camera refused its list, or, stopped, sent an empty one (it may only list in
  /// playback mode then).
  static bool _noList(SessionState s) =>
      s.filesError != null ||
      (s.files != null &&
          s.files!.isEmpty &&
          s.status != null &&
          s.status!.hasCard &&
          !s.status!.isRecording);

  /// The camera sent no list: pause recording for the few seconds it takes to read it,
  /// without asking, as the vendor's app does.
  Future<void> _readPaused() async {
    if (!mounted || _pausedForList) return;
    final session = ref.read(sessionProvider);
    if (!session.connected || session.busy || !_noList(session)) return;
    _pausedForList = true;
    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    final wasRecording = session.status?.isRecording ?? false;
    final problem = await ref
        .read(sessionProvider.notifier)
        .refreshPausingRecording();
    if (!mounted) return;
    final note = problem?.call(l) ?? (wasRecording ? l.pauseToListDone : null);
    if (note != null) messenger.showSnackBar(SnackBar(content: Text(note)));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _closeSearch() => setState(() {
    _search.clear();
    _query = '';
    _searching = false;
  });

  /// The files of [r] that the current filter shows.
  List<CameraFile> _visibleFiles(Recording r) => [
    if (_filter != LensFilter.rear) ?r.front,
    if (_filter != LensFilter.front) ?r.rear,
    ?r.other,
  ];

  void _toggle(Recording r) => setState(() {
    if (!_selected.remove(r.id)) _selected.add(r.id);
    if (_selected.isEmpty) _selecting = false;
  });

  void _stopSelecting() => setState(() {
    _selecting = false;
    _selected.clear();
  });

  Future<void> _download(List<CameraFile> files) async {
    final resolver = ref.read(fileStatusProvider);
    final requests = [
      for (final f in files)
        if (resolver.view(f).downloadable) downloadRequestFor(f),
    ];
    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    if (requests.isEmpty) {
      messenger.showSnackBar(SnackBar(content: Text(l.nothingToDownload)));
      return;
    }
    try {
      await ref.read(downloaderProvider).enqueue(requests);
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(l.downloadStartFailed('$e'))),
      );
    }
  }

  /// Some days the camera sends no list at all while it records.
  Future<void> _pauseToList() async {
    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.pauseToListTitle),
        content: Text(l.pauseToListBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.pauseToListAction),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final problem = await ref
        .read(sessionProvider.notifier)
        .refreshPausingRecording();
    messenger.showSnackBar(
      SnackBar(content: Text(problem?.call(l) ?? l.pauseToListDone)),
    );
  }

  /// Asks, then deletes the visible files of [recordings] from the camera. Returns false
  /// if the user backed out.
  Future<bool> _delete(List<Recording> recordings) async {
    final resolver = ref.read(fileStatusProvider);
    final files = [
      for (final r in recordings)
        if (!r.beingWritten) ..._visibleFiles(r),
    ];
    if (files.isEmpty) return false;
    final busy = files.where((f) {
      final s = resolver.view(f).status;
      return s == FileStatus.queued ||
          s == FileStatus.running ||
          s == FileStatus.waiting;
    }).length;
    final unsaved = files
        .where((f) => resolver.view(f).status != FileStatus.saved)
        .length;
    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    if (busy > 0) {
      messenger.showSnackBar(SnackBar(content: Text(l.deleteWhileDownloading)));
      return false;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.deleteFromCameraTitle(files.length)),
        content: Text(
          [
            l.cannotUndo,
            if (unsaved == 0)
              l.allSavedOnPhone
            else if (unsaved == files.length)
              l.noneSavedOnPhone
            else
              l.someNotSavedOnPhone(unsaved),
          ].join('\n\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;
    final result = await ref.read(sessionProvider.notifier).deleteFiles(files);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          result.error == null
              ? l.deletedFromCamera(result.deleted)
              : l.deletedSomeFromCamera(
                  result.deleted,
                  files.length,
                  result.error!,
                ),
        ),
      ),
    );
    return true;
  }

  @override
  Widget build(BuildContext context) {
    // No list (while it records, some days): read it with recording paused. Once the
    // session is idle, and not from inside its own change.
    ref.listen(
      sessionProvider.select((s) => s.connected && !s.busy && _noList(s)),
      (_, stuck) {
        if (stuck) Future.microtask(_readPaused);
      },
    );
    ref.watch(recordingGuardProvider);
    final session = ref.watch(sessionProvider);
    final names = ref.watch(clipNamesProvider);
    final l = context.l10n;
    // Selected recordings stay selected while a search hides them.
    final recordings = ref
        .watch(recordingsProvider)
        .where((r) => _visibleFiles(r).isNotEmpty)
        .toList();
    final shown = [
      for (final r in recordings)
        if (recordingMatches(l, r, clipName(names, r), _query)) r,
    ];
    final resolver = ref.watch(fileStatusProvider);
    final jobs = ref.watch(downloadJobsProvider).value ?? const [];

    final items = <Widget>[];
    String? lastDay;
    for (final r in shown) {
      final day = r.time == null ? l.unknownDate : formatDay(l, r.time!);
      if (day != lastDay) {
        lastDay = day;
        items.add(_DayHeader(day));
      }
      items.add(
        _RecordingTile(
          recording: r,
          name: clipName(names, r),
          views: [for (final f in _visibleFiles(r)) resolver.view(f)],
          selecting: _selecting,
          selected: _selected.contains(r.id),
          onTap: _selecting && !r.beingWritten ? () => _toggle(r) : null,
          onLongPress: r.beingWritten
              ? null
              : () => setState(() {
                  _selecting = true;
                  _selected.add(r.id);
                }),
          onFile: _onFile,
          onDelete: () => _delete([r]),
          // Saved or not: a clip that is not on the phone plays from the camera.
          onPlay: session.connected && !r.beingWritten ? () => _play(r) : null,
        ),
      );
    }

    return PopScope(
      canPop: !_selecting && !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) {
          _stopSelecting();
        } else {
          _closeSearch();
        }
      },
      child: Scaffold(
        appBar: _selecting
            ? AppBar(
                leading: IconButton(
                  tooltip: l.cancelSelection,
                  onPressed: _stopSelecting,
                  icon: const Icon(Icons.close),
                ),
                title: Text(l.selectedCount(_selected.length)),
                actions: [
                  IconButton(
                    tooltip: l.selectAll,
                    onPressed: () => setState(() {
                      _selected.addAll([
                        for (final r in shown)
                          if (!r.beingWritten) r.id,
                      ]);
                    }),
                    icon: const Icon(Icons.select_all),
                  ),
                  IconButton(
                    tooltip: l.deleteSelectedFromCamera,
                    onPressed: () {
                      final chosen = [
                        for (final r in recordings)
                          if (_selected.contains(r.id)) r,
                      ];
                      _delete(chosen).then((done) {
                        if (done && mounted) _stopSelecting();
                      });
                    },
                    icon: const Icon(Icons.delete_outline),
                  ),
                  IconButton(
                    tooltip: l.downloadSelected,
                    onPressed: () {
                      final files = [
                        for (final r in recordings)
                          if (_selected.contains(r.id)) ..._visibleFiles(r),
                      ];
                      _stopSelecting();
                      _download(files);
                    },
                    icon: const Icon(Icons.download),
                  ),
                ],
              )
            : AppBar(
                leading: widget.onBack == null
                    ? null
                    : BackButton(onPressed: widget.onBack),
                title: Text(l.recordingsTitle),
                actions: [
                  IconButton(
                    tooltip: l.search,
                    onPressed: recordings.isEmpty || _searching
                        ? null
                        : () => setState(() => _searching = true),
                    icon: const Icon(Icons.search),
                  ),
                  IconButton(
                    tooltip: l.selectSeveral,
                    onPressed: recordings.isEmpty
                        ? null
                        : () => setState(() => _selecting = true),
                    icon: const Icon(Icons.checklist),
                  ),
                  IconButton(
                    tooltip: l.refresh,
                    onPressed: session.busy || !session.connected
                        ? null
                        : () => _refresh(),
                    icon: const Icon(Icons.refresh),
                  ),
                ],
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(4),
                  child: session.busy
                      ? const LinearProgressIndicator()
                      : const SizedBox(height: 4),
                ),
              ),
        body: Column(
          children: [
            if (_searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SearchBar(
                  controller: _search,
                  autoFocus: true,
                  hintText: l.searchHint,
                  leading: const Icon(Icons.search),
                  elevation: const WidgetStatePropertyAll(0),
                  onChanged: (text) => setState(() => _query = text.trim()),
                  trailing: [
                    IconButton(
                      tooltip: l.closeSearch,
                      onPressed: _closeSearch,
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: SegmentedButton<LensFilter>(
                segments: [
                  ButtonSegment(
                    value: LensFilter.both,
                    label: Text(l.frontAndRear),
                  ),
                  ButtonSegment(value: LensFilter.front, label: Text(l.front)),
                  ButtonSegment(value: LensFilter.rear, label: Text(l.rear)),
                ],
                selected: {_filter},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() => _filter = s.first),
              ),
            ),
            const FastModeSwitch(),
            const RecordingPausedBanner(
              margin: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            ),
            Expanded(
              child: items.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              recordings.isNotEmpty
                                  ? l.noMatch(_query)
                                  : session.connected && session.busy
                                  ? l.readingCard
                                  : session.filesError != null
                                  ? session.filesError!(l)
                                  : session.connected
                                  ? l.noRecordings
                                  : l.connectToSeeRecordings,
                              textAlign: TextAlign.center,
                            ),
                            if (recordings.isEmpty &&
                                session.filesError != null &&
                                (session.status?.isRecording ?? false)) ...[
                              const SizedBox(height: 16),
                              FilledButton.tonalIcon(
                                onPressed: session.busy ? null : _pauseToList,
                                icon: const Icon(Icons.pause_circle_outline),
                                label: Text(l.pauseToList),
                              ),
                            ],
                          ],
                        ),
                      ),
                    )
                  : RefreshIndicator(
                      onRefresh: _refresh,
                      child: ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        children: items,
                      ),
                    ),
            ),
            _QueueBar(jobs: jobs),
          ],
        ),
      ),
    );
  }

  /// Plays a recording, or shows a picture, from the phone or the camera.
  void _play(Recording r) => openRecording(
    context,
    r,
    _visibleFiles(r).firstOrNull?.lens ?? Lens.front,
  );

  void _onFile(FileView v) {
    final downloader = ref.read(downloaderProvider);
    switch (v.status) {
      case FileStatus.onCamera:
        _download([v.file]);
      case FileStatus.failed:
        final job = v.job;
        if (job != null) {
          downloader.retry(job.id);
        } else {
          _download([v.file]);
        }
      case FileStatus.queued || FileStatus.running || FileStatus.waiting:
        final job = v.job;
        if (job != null) downloader.cancel(job.id);
      case FileStatus.saved:
        final recording = ref
            .read(recordingsProvider)
            .where((r) => r.files.any((f) => f.name == v.file.name))
            .firstOrNull;
        if (recording != null) openRecording(context, recording, v.file.lens);
      case FileStatus.writing:
        break;
    }
  }
}

class _DayHeader extends StatelessWidget {
  const _DayHeader(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        label,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

class _RecordingTile extends StatelessWidget {
  const _RecordingTile({
    required this.recording,
    required this.views,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
    required this.onFile,
    required this.onDelete,
    this.onPlay,
    this.name,
  });

  final VoidCallback onDelete;
  final VoidCallback? onPlay;
  final Recording recording;

  /// The name given to the recording on the phone, if any.
  final String? name;
  final List<FileView> views;
  final bool selecting;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final void Function(FileView) onFile;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l = context.l10n;
    final r = recording;
    final time = r.time;
    final length = r.length;
    final title = [
      time == null ? r.files.first.name : formatClock(time),
      if (length != null) formatSpan(l, length),
    ].join(' · ');

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        color: selected ? theme.colorScheme.secondaryContainer : null,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2, right: 12),
              child: Stack(
                children: [
                  ClipThumbnail(
                    key: ValueKey(views.first.file.name),
                    file: views.first.file,
                    // Nothing is requested for a clip the camera is still writing.
                    enabled: !r.beingWritten,
                  ),
                  if (selecting || r.beingWritten)
                    Positioned(
                      left: 4,
                      top: 4,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surface,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          !selecting
                              ? Icons.fiber_manual_record
                              : r.beingWritten
                              ? Icons.block
                              : selected
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          size: 20,
                          color: !selecting
                              ? Colors.red
                              : r.beingWritten
                              ? theme.colorScheme.outline
                              : theme.colorScheme.primary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(title, style: theme.textTheme.titleMedium),
                      ),
                      if (!selecting && onPlay != null)
                        SizedBox(
                          height: 28,
                          child: IconButton(
                            tooltip: r.isPhoto
                                ? l.showPicture
                                : l.playFromCamera,
                            padding: EdgeInsets.zero,
                            iconSize: 22,
                            onPressed: onPlay,
                            icon: Icon(
                              r.isPhoto
                                  ? Icons.photo_outlined
                                  : Icons.play_circle_outline,
                            ),
                          ),
                        ),
                      if (!selecting && !r.beingWritten)
                        SizedBox(
                          height: 28,
                          child: PopupMenuButton<String>(
                            tooltip: l.more,
                            padding: EdgeInsets.zero,
                            iconSize: 20,
                            onSelected: (_) => onDelete(),
                            itemBuilder: (context) => [
                              PopupMenuItem(
                                value: 'delete',
                                child: Text(l.deleteFromCamera),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  if (name != null)
                    Text(
                      name!,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  if (r.beingWritten)
                    Text(l.recordingNow, style: theme.textTheme.bodySmall),
                  if (r.nameDateSuspect && r.start != null)
                    Text(
                      l.clockWasWrongAtStart(formatDateTime(r.start!)),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final v in views)
                        _FileChip(
                          view: v,
                          onPressed: selecting ? null : () => onFile(v),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FileChip extends StatelessWidget {
  const _FileChip({required this.view, required this.onPressed});
  final FileView view;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final l = context.l10n;
    final lens = switch (view.file.lens) {
      Lens.front => l.front,
      Lens.rear => l.rear,
      Lens.unknown => view.file.name,
    };
    final size = formatBytes(view.file.size);
    final job = view.job;
    final percent = job?.fraction == null
        ? null
        : (job!.fraction! * 100).floor();

    final (Widget avatar, String label, String tooltip) = switch (view.status) {
      FileStatus.onCamera => (
        const Icon(Icons.download, size: 18),
        l.chipSize(lens, size),
        l.chipDownload,
      ),
      FileStatus.writing => (
        const Icon(Icons.fiber_manual_record, size: 18, color: Colors.red),
        l.chipSize(lens, size),
        l.chipStillRecording,
      ),
      FileStatus.queued => (
        const Icon(Icons.schedule, size: 18),
        l.chipQueued(lens),
        l.tapToCancel,
      ),
      FileStatus.running => (
        SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2.5,
            value: job?.fraction,
          ),
        ),
        percent == null
            ? l.chipDownloadingStart(lens)
            : l.chipDownloading(lens, percent),
        l.tapToCancel,
      ),
      FileStatus.waiting => (
        const Icon(Icons.wifi_off, size: 18),
        percent == null
            ? l.chipRetryingStart(lens)
            : l.chipRetrying(lens, percent),
        l.tapToCancel,
      ),
      FileStatus.failed => (
        Icon(Icons.error_outline, size: 18, color: scheme.error),
        l.chipFailed(lens),
        job?.error ?? l.downloadFailed,
      ),
      FileStatus.saved => (
        Icon(Icons.check_circle, size: 18, color: scheme.primary),
        l.chipSaved(lens),
        view.file.isPhoto ? l.showPicture : l.play,
      ),
    };
    return Tooltip(
      message: tooltip,
      child: ActionChip(
        avatar: avatar,
        label: Text(label),
        onPressed: view.status == FileStatus.writing ? null : onPressed,
      ),
    );
  }
}

/// Summary of the queue, shown while there is something to report.
class _QueueBar extends ConsumerWidget {
  const _QueueBar({required this.jobs});
  final List<DownloadJob> jobs;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = jobs.where((j) => j.active).toList();
    final failed = jobs.where((j) => j.state == DownloadState.failed).toList();
    if (active.isEmpty && failed.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final l = context.l10n;
    final downloader = ref.read(downloaderProvider);
    final List<Widget> children;

    if (active.isNotEmpty) {
      final current = active.firstWhere(
        (j) => j.state != DownloadState.queued,
        orElse: () => active.first,
      );
      final done = jobs.where((j) => j.state == DownloadState.done).length;
      final remaining = active.fold<int>(
        0,
        (sum, j) => sum + (j.total - j.received).clamp(0, j.total),
      );
      final speed = current.bytesPerSecond;
      final detail = current.state == DownloadState.waiting
          ? l.queueRetrying(current.error ?? '')
          : [
              if (speed > 0) l.perSecond(formatBytes(speed)),
              if (speed > 0)
                l.timeLeft(
                  formatSpan(l, Duration(seconds: remaining ~/ speed)),
                ),
              if (speed <= 0) l.starting,
            ].join(' · ');
      children = [
        Row(
          children: [
            Expanded(
              child: Text(
                l.queueDownloading(
                  done + 1,
                  done + active.length,
                  current.name,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
            ),
            TextButton(
              onPressed: () => downloader.cancel(),
              child: Text(l.cancelAll),
            ),
          ],
        ),
        LinearProgressIndicator(value: current.fraction),
        const SizedBox(height: 6),
        Text(detail, style: theme.textTheme.bodySmall),
      ];
    } else {
      children = [
        Row(
          children: [
            Expanded(
              child: Text(
                failed.length == 1
                    ? l.oneDownloadFailed(failed.first.error ?? '')
                    : l.downloadsFailed(failed.length),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              onPressed: () {
                for (final j in failed) {
                  downloader.retry(j.id);
                }
              },
              child: Text(l.resume),
            ),
            TextButton(
              onPressed: downloader.clearFinished,
              child: Text(l.dismiss),
            ),
          ],
        ),
      ];
    }

    return Material(
      elevation: 8,
      color: theme.colorScheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children,
          ),
        ),
      ),
    );
  }
}
