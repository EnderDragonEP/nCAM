import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../camera/models.dart';
import '../camera/recordings.dart';
import '../l10n/l10n.dart';
import '../state/clip_names.dart';
import '../state/downloads.dart';
import '../state/session.dart';
import 'format.dart';
import 'player_screen.dart';
import 'zoomable_view.dart';

/// Opens [recording] the way it is looked at: pictures in [PictureScreen], clips in
/// [PlayerScreen]. [lens] is the one to show first.
void openRecording(BuildContext context, Recording recording, Lens lens) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => recording.isPhoto
            ? PictureScreen(recording: recording, lens: lens)
            : PlayerScreen(recording: recording, lens: lens),
      ),
    );

enum PictureView { front, rear, both }

/// Shows the pictures the camera took at one moment: the front one, the rear one, or
/// both (one above the other in portrait, side by side in landscape). Each comes from the
/// phone's copy, or straight from the camera when it is not saved. Pinch to zoom, and
/// the fit button, work as in the player.
class PictureScreen extends ConsumerStatefulWidget {
  const PictureScreen({super.key, required this.recording, required this.lens});
  final Recording recording;
  final Lens lens;

  @override
  ConsumerState<PictureScreen> createState() => _PictureScreenState();
}

class _PictureScreenState extends ConsumerState<PictureScreen> {
  /// A picture without a recognisable lens is shown in the front's place.
  CameraFile? get _front => widget.recording.front ?? widget.recording.other;
  CameraFile? get _rear => widget.recording.rear;

  late PictureView _view = widget.lens == Lens.rear && _rear != null
      ? PictureView.rear
      : _front != null
      ? PictureView.front
      : PictureView.rear;

  /// Pictures read so far, by file name.
  final _pictures = <String, Uint8List>{};

  /// Why a picture could not be shown, by file name.
  final _errors = <String, Msg>{};
  final _reading = <String>{};

  /// How each picture on screen sits; a picture not listed shows whole.
  final _fits = <String, PictureFit>{};

  /// Tells every picture on screen how to sit (the fit button).
  final _fitCommand = FitCommand();

  @override
  void initState() {
    super.initState();
    _readShown();
  }

  @override
  void dispose() {
    _fitCommand.dispose();
    super.dispose();
  }

  List<CameraFile> get _shown => switch (_view) {
    PictureView.front => [?_front],
    PictureView.rear => [?_rear],
    PictureView.both => [?_front, ?_rear],
  };

  void _readShown() {
    for (final f in _shown) {
      _read(f);
    }
  }

  /// Whether [f] can be fetched from the camera: connected, and a real file on the card.
  bool _onCamera(CameraFile f) {
    final s = ref.read(sessionProvider);
    return s.connected && f.path.startsWith('/');
  }

  Future<void> _read(CameraFile f) async {
    if (_pictures.containsKey(f.name) || !_reading.add(f.name)) return;
    if (_errors.remove(f.name) != null) setState(() {});
    Msg? error;
    Uint8List? bytes;
    try {
      bytes = await ref.read(downloaderProvider).readLocal(f.name);
      if (bytes == null && !_onCamera(f)) {
        error = (l) => l.pictureNotSaved;
      } else if (bytes == null) {
        final reply = await ref
            .read(transportProvider)
            .get(
              downloadRequestFor(f).url,
              timeout: const Duration(seconds: 30),
              maxBytes: 32 * 1024 * 1024,
            );
        // The camera answers a missing file with a web page, not an error.
        if (_isJpeg(reply.body)) {
          bytes = reply.body;
        } else {
          error = (l) => l.pictureNotOnCamera;
        }
      }
    } catch (e) {
      error = (l) => l.pictureShowFailed('$e');
    } finally {
      _reading.remove(f.name);
    }
    if (!mounted) return;
    final shown = bytes;
    final failed = error;
    setState(() {
      if (shown != null) _pictures[f.name] = shown;
      if (failed != null) _errors[f.name] = failed;
    });
  }

  static bool _isJpeg(Uint8List b) =>
      b.length > 3 && b[0] == 0xFF && b[1] == 0xD8;

  void _show(PictureView view) {
    setState(() {
      _view = view;
      _fits.clear();
    });
    _readShown();
  }

  /// One picture, or what stands in for it.
  Widget _picture(CameraFile f, {String? label}) {
    final l = context.l10n;
    final bytes = _pictures[f.name];
    final error = _errors[f.name];
    final Widget content;
    if (bytes != null) {
      final size = jpegSize(bytes);
      content = ZoomableView(
        key: ValueKey(f.name),
        aspectRatio: size == null ? 16 / 9 : size.width / size.height,
        fitCommand: _fitCommand,
        onFitChanged: (fit) => setState(() => _fits[f.name] = fit),
        child: Image.memory(
          bytes,
          fit: BoxFit.fill,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => const Center(
            child: Icon(Icons.broken_image_outlined, color: Colors.white70),
          ),
        ),
      );
    } else if (error != null) {
      content = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            error(l),
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white),
          ),
        ),
      );
    } else {
      content = const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        content,
        if (label != null)
          Positioned(
            left: 8,
            top: 8,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(
                    label,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// Both pictures: one above the other when the space is taller than wide, side by
  /// side otherwise.
  Widget _pair(CameraFile front, CameraFile rear) {
    final l = context.l10n;
    return LayoutBuilder(
      builder: (context, box) {
        final a = ClipRect(child: _picture(front, label: l.front));
        final b = ClipRect(child: _picture(rear, label: l.rear));
        return box.maxWidth > box.maxHeight
            ? Row(
                children: [
                  Expanded(child: a),
                  const SizedBox(width: 4),
                  Expanded(child: b),
                ],
              )
            : Column(
                children: [
                  Expanded(child: a),
                  const SizedBox(height: 4),
                  Expanded(child: b),
                ],
              );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    // A picture that needed the camera is tried again once it is connected.
    ref.listen(sessionProvider.select((s) => s.connected), (was, now) {
      if (now && was != true && _errors.isNotEmpty) _readShown();
    });
    final r = widget.recording;
    final front = _front;
    final rear = _rear;
    final time = r.time;
    final date = time == null ? r.files.first.name : formatDateTime(time);
    final name = clipName(ref.watch(clipNamesProvider), r);
    final shown = _shown;
    final canPick = front != null && rear != null;

    final Widget picture =
        _view == PictureView.both && front != null && rear != null
        ? _pair(front, rear)
        : shown.isEmpty
        ? const SizedBox.shrink()
        : _picture(shown.first);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(name ?? date, maxLines: 1, overflow: TextOverflow.ellipsis),
            if (name != null)
              Text(
                date,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, color: Colors.white70),
              ),
          ],
        ),
        actions: [
          if (shown.any((f) => _pictures.containsKey(f.name)))
            FitButton(
              current: [
                for (final f in shown) _fits[f.name] ?? PictureFit.whole,
              ],
              onPressed: _fitCommand.apply,
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(child: picture),
            if (canPick)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Theme(
                  data: ThemeData.dark(useMaterial3: true),
                  child: SegmentedButton<PictureView>(
                    segments: [
                      ButtonSegment(
                        value: PictureView.front,
                        label: Text(l.front),
                      ),
                      ButtonSegment(
                        value: PictureView.rear,
                        label: Text(l.rear),
                      ),
                      ButtonSegment(
                        value: PictureView.both,
                        label: Text(l.both),
                      ),
                    ],
                    selected: {_view},
                    showSelectedIcon: false,
                    onSelectionChanged: (s) {
                      if (s.first != _view) _show(s.first);
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
