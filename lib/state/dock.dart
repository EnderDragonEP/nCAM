import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A page showing a picture full size (live view) has hidden its bars; the dock goes
/// with them, and comes back with them.
final dockHiddenProvider = NotifierProvider<DockHiddenController, bool>(
  DockHiddenController.new,
);

class DockHiddenController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool hidden) {
    // The app may be closing, the shell (and this) going with it.
    if (ref.mounted) state = hidden;
  }
}
