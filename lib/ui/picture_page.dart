import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The layout and the bars shared by the pages that show a picture full size: the
/// player and live view. One layout whether or not the picture is zoomed, so nothing
/// moves; zooming only makes the bars see-through and lets them fade away.

/// How long bars over a picture stay up untouched, unless the phone's accessibility
/// settings ask for longer.
const controlsTimeout = Duration(seconds: 3);

/// Android's "time to take action" accessibility setting, when it is longer than
/// [controlsTimeout].
final controlsTimeoutProvider = FutureProvider<Duration>((ref) async {
  const fallback = controlsTimeout;
  try {
    final ms = await const MethodChannel('ncam/camera')
        .invokeMethod<int>('controlsTimeout', {'ms': fallback.inMilliseconds});
    return ms == null || ms < fallback.inMilliseconds
        ? fallback
        : Duration(milliseconds: ms);
  } catch (_) {
    return fallback;
  }
});

/// A bar at the top or bottom of a picture page. It fades away when not [shown] and
/// cannot be tapped then; over a picture it is see-through.
class FadingBar extends StatelessWidget {
  const FadingBar({
    super.key,
    required this.shown,
    required this.top,
    required this.child,
    this.fadeKey,
  });

  final bool shown;
  final bool top;
  final Widget child;

  /// Key for the fading part (tests look at its opacity).
  final Key? fadeKey;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        key: fadeKey,
        opacity: shown ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: const [Color(0xB0000000), Color(0x00000000)],
            ),
          ),
          child: SafeArea(top: top, bottom: !top, child: child),
        ),
      ),
    );
  }
}

/// A picture with a bar above and below it.
///
/// In portrait the picture gets the space between the bars, and is painted first, so
/// a zoomed picture that spreads past its space shows through them. In landscape the
/// picture gets the whole screen and the bars float over it; the camera cut-out takes
/// one side, so both sides give way and the picture stays centred.
class PictureLayout extends StatelessWidget {
  const PictureLayout({
    super.key,
    required this.landscape,
    required this.picture,
    required this.top,
    required this.bottom,
  });

  final bool landscape;
  final Widget picture;
  final Widget top;
  final Widget bottom;

  @override
  Widget build(BuildContext context) {
    if (landscape) {
      final pad = MediaQuery.paddingOf(context);
      final side = math.max(pad.left, pad.right);
      return Stack(
        children: [
          Positioned.fill(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: side),
              child: picture,
            ),
          ),
          Positioned(left: 0, right: 0, top: 0, child: top),
          Positioned(left: 0, right: 0, bottom: 0, child: bottom),
        ],
      );
    }
    return CustomMultiChildLayout(
      delegate: _BetweenBars(),
      children: [
        LayoutId(id: _Slot.picture, child: picture),
        LayoutId(id: _Slot.top, child: top),
        LayoutId(id: _Slot.bottom, child: bottom),
      ],
    );
  }
}

enum _Slot { picture, top, bottom }

class _BetweenBars extends MultiChildLayoutDelegate {
  @override
  void performLayout(Size size) {
    final bar = BoxConstraints(
      minWidth: size.width,
      maxWidth: size.width,
      maxHeight: size.height,
    );
    final top = layoutChild(_Slot.top, bar);
    final bottom = layoutChild(_Slot.bottom, bar);
    final height = math.max(0.0, size.height - top.height - bottom.height);
    layoutChild(_Slot.picture, BoxConstraints.tight(Size(size.width, height)));
    positionChild(_Slot.top, Offset.zero);
    positionChild(_Slot.picture, Offset(0, top.height));
    positionChild(_Slot.bottom, Offset(0, size.height - bottom.height));
  }

  @override
  bool shouldRelayout(_BetweenBars oldDelegate) => false;
}

/// The bars' behaviour on a picture page: they hide by themselves after a while when
/// they lie over the picture (landscape, or a zoomed picture), go at once when two
/// fingers start to zoom, come back with a tap, and never hide with a screen reader on.
mixin AutoHidingBars<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  bool barsShown = true;
  Timer? _hideBars;
  Duration _barsTimeout = controlsTimeout;
  bool _barsAccessible = false;
  bool _barsLandscape = false;

  /// Whether a picture on the page is filled or zoomed in.
  bool get pictureZoomed;

  /// Whether the bars may hide by themselves: they lie over the picture, and no screen
  /// reader is on.
  bool get barsMayHide => (_barsLandscape || pictureZoomed) && !_barsAccessible;

  /// Told when the bars come or go (live view hides the app's dock with them).
  void onBarsShown(bool shown) {}

  void startBars() {
    ref.read(controlsTimeoutProvider.future).then((d) => _barsTimeout = d);
  }

  void stopBars() => _hideBars?.cancel();

  /// Call from build: notices a screen reader and the phone turning.
  void watchBars(BuildContext context, {required bool landscape}) {
    _barsAccessible = MediaQuery.accessibleNavigationOf(context);
    if (landscape != _barsLandscape) {
      // Turned: the bars now lie over the picture (or no longer do).
      _barsLandscape = landscape;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) touchBars();
      });
    }
  }

  void _setBars(bool shown) {
    if (barsShown == shown || !mounted) return;
    setState(() => barsShown = shown);
    onBarsShown(shown);
  }

  void showBars() {
    _hideBars?.cancel();
    _setBars(true);
  }

  /// Shows the bars and, where they hide by themselves, hides them again after a while.
  void touchBars() {
    showBars();
    if (!barsMayHide) return;
    _hideBars = Timer(_barsTimeout, () {
      if (mounted && barsMayHide) _setBars(false);
    });
  }

  void toggleBars() {
    if (barsShown && barsMayHide) {
      _hideBars?.cancel();
      _setBars(false);
    } else {
      touchBars();
    }
  }

  /// Two fingers on a picture: the bars get out of the way at once.
  void hideBarsForZoom() {
    if (_barsAccessible || !mounted) return;
    _hideBars?.cancel();
    _setBars(false);
  }
}
