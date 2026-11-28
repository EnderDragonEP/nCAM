import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The margins offered, in seconds. 0 sets the clock every time.
const syncMarginChoices = [0, 5, 10, 30, 60];

/// The margin until the user picks another.
const defaultSyncMargin = Duration(seconds: 5);

final syncMarginProvider = NotifierProvider<SyncMarginController, Duration>(
  SyncMarginController.new,
);

/// How close the camera's clock may be to the phone's for the background clock sync to
/// leave it alone: it is not set again, and the clip being recorded is not cut short.
/// The camera's clock can only be read while it records; otherwise it is set anyway.
/// The app's own sync on connect, and Sync time, always set it. Kept between launches.
class SyncMarginController extends Notifier<Duration> {
  static const _key = 'sync_margin_seconds';
  final _loaded = Completer<void>();

  /// Completes once the stored choice has been read.
  Future<void> get ready => _loaded.future;

  @override
  Duration build() {
    Future.microtask(_load);
    return defaultSyncMargin;
  }

  Future<void> _load() async {
    var value = defaultSyncMargin;
    try {
      final prefs = await SharedPreferences.getInstance();
      final seconds = prefs.getInt(_key);
      if (seconds != null && seconds >= 0) value = Duration(seconds: seconds);
    } catch (_) {
      // Storage unavailable: keep the default.
    }
    if (ref.mounted) state = value;
    if (!_loaded.isCompleted) _loaded.complete();
  }

  Future<void> set(Duration value) async {
    // A choice made while the stored one is still being read must not be overwritten.
    await ready;
    state = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_key, value.inSeconds);
    } catch (_) {}
  }
}
