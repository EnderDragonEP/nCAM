import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../state/dock.dart';
import '../state/downloads.dart';
import '../state/live.dart';
import '../state/pip.dart';
import 'picture_page.dart';
import 'zoomable_view.dart';

class LiveScreen extends ConsumerStatefulWidget {
  const LiveScreen({super.key, this.onBack});

  /// When shown inside the dock, the back arrow returns to the home page.
  final VoidCallback? onBack;

  @override
  ConsumerState<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends ConsumerState<LiveScreen>
    with AutoHidingBars<LiveScreen> {
  /// Tells the picture how to sit (the fit button).
  final _fitCommand = FitCommand();
  PictureFit _fit = PictureFit.whole;
  late final DockHiddenController _dock;

  @override
  bool get pictureZoomed => _fit != PictureFit.whole;

  @override
  void onBarsShown(bool shown) => _dock.set(!shown);

  @override
  void initState() {
    super.initState();
    _dock = ref.read(dockHiddenProvider.notifier);
    startBars();
  }

  @override
  void dispose() {
    stopBars();
    _fitCommand.dispose();
    // Not while the page is being taken down: the shell is building then.
    if (!barsShown) {
      final dock = _dock;
      Future.microtask(() => dock.set(false));
    }
    super.dispose();
  }

  void _onFit(PictureFit fit) {
    setState(() => _fit = fit);
    // Back to the whole picture: the bars return (and stay where they may).
    if (fit == PictureFit.whole) touchBars();
  }

  @override
  Widget build(BuildContext context) {
    final onBack = widget.onBack;
    final live = ref.watch(liveProvider);
    final controller = ref.read(liveProvider.notifier);
    final frame = live.frame;
    final view = live.viewIndex;
    final l = context.l10n;
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    watchBars(context, landscape: landscape);

    final picture = Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        if (frame != null)
          // Pinch to fill the screen or zoom in, as in the player; zoomed in, the
          // picture spreads under the bars.
          ZoomableView(
            aspectRatio: _aspectOf(frame),
            clip: false,
            fitCommand: _fitCommand,
            onPinch: hideBarsForZoom,
            onFitChanged: _onFit,
            child: Image.memory(
              frame,
              fit: BoxFit.fill,
              // Keep showing the previous picture until the next one is decoded.
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
        if (live.status == LiveStatus.playing)
          // The inset view has the rear picture in the top-left corner.
          Positioned(
            left: view == liveViewInset ? null : 8,
            right: view == liveViewInset ? 8 : null,
            top: 8,
            child: _LimitedNotice(live),
          ),
        if (live.status == LiveStatus.connecting)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(color: Colors.white),
                const SizedBox(height: 12),
                Text(
                  live.message?.call(l) ?? l.liveStarting,
                  style: const TextStyle(color: Colors.white),
                ),
              ],
            ),
          ),
        if (live.status == LiveStatus.failed)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    live.message?.call(l) ?? l.liveStoppedShort,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: controller.retry,
                    child: Text(l.tryAgain),
                  ),
                ],
              ),
            ),
          ),
      ],
    );

    final topBar = SizedBox(
      height: kToolbarHeight,
      child: Row(
        children: [
          if (onBack != null)
            BackButton(color: Colors.white, onPressed: onBack)
          else if (Navigator.canPop(context))
            const BackButton(color: Colors.white)
          else
            const SizedBox(width: 8),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              l.liveTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 20),
            ),
          ),
          if (frame != null)
            FitButton(
              color: Colors.white,
              current: [_fit],
              onPressed: (fit) {
                _fitCommand.apply(fit);
                touchBars();
              },
            ),
          const PipButton(color: Colors.white),
          if (live.status == LiveStatus.playing)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Text(
                l.fps(live.framesPerSecond),
                style: const TextStyle(color: Colors.white70),
              ),
            )
          else
            const SizedBox(width: 4),
        ],
      ),
    );

    final bottomBar = view == null
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.all(12),
            // Only as tall as the buttons: the bar must not reach over the picture.
            child: Center(
              heightFactor: 1,
              child: Theme(
                data: ThemeData.dark(useMaterial3: true),
                child: SegmentedButton<int>(
                  segments: [
                    for (final i in {...liveViews, view}.toList()..sort())
                      ButtonSegment(
                        value: i,
                        label: Text(switch (i) {
                          liveViewFront => l.front,
                          liveViewRear => l.rear,
                          liveViewBoth => l.both,
                          liveViewInset => l.inset,
                          _ => l.viewNumber(i + 1),
                        }),
                      ),
                  ],
                  selected: {view},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) async {
                    touchBars();
                    final messenger = ScaffoldMessenger.of(context);
                    final error = await controller.setView(s.first);
                    if (error != null) {
                      messenger.showSnackBar(
                        SnackBar(content: Text(l.viewSwitchFailed(error))),
                      );
                    }
                  },
                ),
              ),
            ),
          );

    return PipHost(
      // Closing the floating window ends the live stream.
      onClosed: onBack ?? () => Navigator.maybePop(context),
      pipChild: _LivePip(live: live),
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: toggleBars,
          child: PictureLayout(
            landscape: landscape,
            picture: picture,
            top: FadingBar(
              shown: barsShown,
              top: true,
              fadeKey: const ValueKey('live-top-bar'),
              child: topBar,
            ),
            bottom: FadingBar(
              shown: barsShown,
              top: false,
              fadeKey: const ValueKey('live-bottom-bar'),
              child: bottomBar,
            ),
          ),
        ),
      ),
    );
  }
}

/// A small note over the picture when something holds the live view back: a download
/// sharing the camera's Wi-Fi, a weak signal, or simply few pictures getting through.
class _LimitedNotice extends ConsumerWidget {
  const _LimitedNotice(this.live);
  final LiveState live;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.l10n;
    final downloading =
        ref.watch(downloadJobsProvider).value?.any((j) => j.active) ?? false;
    final signal = live.signal;
    final weak = signal != null && signal < liveWeakSignal;
    final fps = live.framesPerSecond;
    final slow = fps > 0 && fps < liveSlowFps;
    final reasons = [
      if (downloading) l.liveReasonDownloading,
      if (weak) l.liveReasonWeakSignal(signal),
      if (slow && !downloading && !weak) l.liveReasonSlowLink,
    ];
    if (reasons.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black54,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.speed, size: 14, color: Colors.white70),
              const SizedBox(width: 4),
              Text(
                l.liveLimited(reasons.join(', ')),
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Live view inside the floating window: just the picture.
class _LivePip extends StatelessWidget {
  const _LivePip({required this.live});
  final LiveState live;

  @override
  Widget build(BuildContext context) {
    final frame = live.frame;
    return ColoredBox(
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (frame != null)
            Image.memory(
              frame,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          if (live.status == LiveStatus.connecting)
            const Center(
              child: SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: Colors.white,
                ),
              ),
            ),
          // Stopped: say so instead of spinning forever. Tap the window to
          // expand it and use Try again.
          if (live.status == LiveStatus.failed)
            const Center(
              child: Icon(Icons.videocam_off_outlined, color: Colors.white70),
            ),
        ],
      ),
    );
  }
}

/// The live picture's shape, read from the JPEG itself; 16:9 until one has arrived.
double _aspectOf(Uint8List frame) {
  final size = jpegSize(frame);
  return size == null ? 16 / 9 : size.width / size.height;
}
