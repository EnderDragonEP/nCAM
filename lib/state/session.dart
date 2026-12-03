import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../camera/camera_api.dart';
import '../camera/models.dart';
import '../camera/platform_transport.dart';
import '../camera/transport.dart';
import '../l10n/l10n.dart';
import 'auto_connect.dart';
import 'sync_on_connect.dart';
import 'credentials.dart';

final transportProvider = Provider<CameraTransport>(
  (ref) => PlatformCameraTransport(),
);

final cameraApiProvider = Provider<CameraApi>(
  (ref) => NovatekCameraApi(ref.watch(transportProvider)),
);

final credentialStoreProvider = Provider<CredentialStore>(
  (ref) => DeviceCredentialStore(),
);

/// The phone's clock. Overridden in tests.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// How long to wait between attempts while the camera's web server comes up after joining.
final cameraRetryDelayProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 1),
);

/// How long the camera needs to bring its Wi-Fi back up under a new name.
final wifiRestartDelayProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 10),
);

/// How often the recording state is read while connected, so the clip timer and the
/// record button stay true to the camera.
final statusPollIntervalProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 5),
);

/// Gap between the two file listings used to spot the clip being recorded.
final clockProbeDelayProvider = Provider<Duration>(
  (ref) => const Duration(milliseconds: 1500),
);

/// Result of the last attempt to set the camera's clock.
class TimeSync {
  const TimeSync({required this.at, this.error, this.cameraAheadBy});

  /// Phone time that was sent.
  final DateTime at;
  final String? error;

  /// How far the camera's clock was ahead of the phone's just before the sync (negative =
  /// behind). Only known when the camera was recording, because the clip being written
  /// carries the camera's current time.
  final Duration? cameraAheadBy;

  bool get ok => error == null;
}

class SessionState {
  const SessionState({
    this.loaded = false,
    this.saved,
    this.link = LinkState.disconnected,
    this.busy = false,
    this.error,
    this.status,
    this.statusAt,
    this.files,
    this.filesError,
    this.writing = const {},
    this.timeSync,
    this.vpnBlocked = false,
  });

  /// False until saved credentials have been read.
  final bool loaded;
  final CameraCredentials? saved;
  final LinkState link;

  /// A connect or a camera query is in progress.
  final bool busy;
  final Msg? error;
  final CameraStatus? status;

  /// When [status] was read from the camera; the clip timer counts on from here.
  final DateTime? statusAt;
  final List<CameraFile>? files;

  /// Why [files] is empty although the camera is connected: it would not give a list.
  /// The rest of the app keeps working.
  final Msg? filesError;

  /// Paths of the clips the camera is writing right now. They are still growing, so they
  /// are not offered for download.
  final Set<String> writing;
  final TimeSync? timeSync;

  /// Joined, but a VPN on the phone stops every request to the camera. Kept apart from
  /// [error] so it stays on screen while the app keeps trying.
  final bool vpnBlocked;

  bool get connected => link == LinkState.connected;

  static const _keep = Object();

  SessionState copyWith({
    bool? loaded,
    Object? saved = _keep,
    LinkState? link,
    bool? busy,
    Object? error = _keep,
    Object? status = _keep,
    Object? files = _keep,
    Object? filesError = _keep,
    Set<String>? writing,
    Object? timeSync = _keep,
    bool? vpnBlocked,
  }) => SessionState(
    loaded: loaded ?? this.loaded,
    saved: saved == _keep ? this.saved : saved as CameraCredentials?,
    link: link ?? this.link,
    busy: busy ?? this.busy,
    error: error == _keep ? this.error : error as Msg?,
    status: status == _keep ? this.status : status as CameraStatus?,
    statusAt: status == _keep ? statusAt : DateTime.now(),
    files: files == _keep ? this.files : files as List<CameraFile>?,
    filesError: filesError == _keep ? this.filesError : filesError as Msg?,
    writing: writing ?? this.writing,
    timeSync: timeSync == _keep ? this.timeSync : timeSync as TimeSync?,
    vpnBlocked: vpnBlocked ?? this.vpnBlocked,
  );
}

final sessionProvider = NotifierProvider<SessionController, SessionState>(
  SessionController.new,
);

/// Connects to the camera and keeps its status. Every time the link comes up - first
/// connect or an automatic rejoin - it reads the status and sets the camera's clock.
class SessionController extends Notifier<SessionState> {
  late CameraTransport _transport;
  late CameraApi _api;
  int _generation = 0;
  Timer? _poll;
  int _pollFailures = 0;
  bool _polling = false;
  bool _foreground = true;
  bool _reconnecting = false;

  @override
  SessionState build() {
    _transport = ref.watch(transportProvider);
    _api = ref.watch(cameraApiProvider);
    final sub = _transport.linkStates.listen(_onLink);
    _poll = Timer.periodic(
      ref.read(statusPollIntervalProvider),
      (_) => _tick(),
    );
    ref.onDispose(() {
      sub.cancel();
      _poll?.cancel();
    });
    Future.microtask(_loadSaved);
    return const SessionState();
  }

  /// The app tells the session whether it is on screen; nothing is polled in the
  /// background.
  void setForeground(bool foreground) {
    _foreground = foreground;
    if (foreground) _tick();
  }

  /// Reads the recording state so the clip timer and record button follow the camera.
  /// Three failures in a row while Android still calls the link connected mean the link
  /// is dead without Android noticing; it is then rebuilt.
  Future<void> _tick() async {
    if (!_foreground || _polling || !state.connected || state.busy) return;
    final status = state.status;
    if (status == null) {
      // Joined, but the camera never answered the first time: try again.
      unawaited(_onConnected());
      return;
    }
    final gen = _generation;
    _polling = true;
    try {
      final seconds = await _api.recordingSeconds();
      _pollFailures = 0;
      if (!ref.mounted || gen != _generation || state.busy) return;
      state = state.copyWith(
        status: status.withRecordingSeconds(seconds),
        vpnBlocked: false,
      );
    } catch (e) {
      if (!ref.mounted || gen != _generation) return;
      if (TransportException.isVpnBlocked(e)) {
        // A VPN switched on: rebuilding the link would not help.
        _pollFailures = 0;
        state = state.copyWith(vpnBlocked: true);
        return;
      }
      _pollFailures++;
      if (_pollFailures >= 3) {
        _pollFailures = 0;
        unawaited(reconnect());
      }
    } finally {
      _polling = false;
    }
  }

  /// Drops the camera link and joins again with the saved details. This is what fixed a
  /// stuck connection by hand (Disconnect, then Connect).
  Future<void> reconnect() async {
    final saved = state.saved;
    if (saved == null || _reconnecting) return;
    _reconnecting = true;
    try {
      await disconnect();
      if (!ref.mounted) return;
      await connect(saved.ssid, saved.password);
    } finally {
      _reconnecting = false;
    }
  }

  Future<void> _loadSaved() async {
    final saved = await ref.read(credentialStoreProvider).load();
    if (!ref.mounted) return;
    final auto = await ref.read(autoConnectProvider.notifier).ready;
    if (!ref.mounted) return;
    state = state.copyWith(loaded: true, saved: saved);
    // With auto-connect off, the home page offers a one-tap Connect instead.
    if (auto && saved != null && state.link == LinkState.disconnected) {
      await connect(saved.ssid, saved.password);
    }
  }

  void _onLink(LinkState link) {
    final was = state.link;
    state = state.copyWith(link: link);
    if (link == LinkState.connected && was != LinkState.connected) {
      unawaited(_onConnected());
    } else if (link != LinkState.connected) {
      _generation++;
      state = state.copyWith(busy: link == LinkState.connecting);
    }
  }

  /// Joins the camera's Wi-Fi and remembers the credentials once it works.
  Future<void> connect(String ssid, String password) async {
    state = state.copyWith(busy: true, error: null);
    try {
      await _transport.connect(ssid: ssid, password: password);
      final creds = CameraCredentials(ssid, password);
      await ref.read(credentialStoreProvider).save(creds);
      if (ref.mounted) state = state.copyWith(saved: creds);
    } on TransportException catch (e) {
      if (!ref.mounted) return;
      if (e.message == 'cancelled') {
        // The user pressed Cancel: not an error.
        state = state.copyWith(busy: false);
        return;
      }
      state = state.copyWith(
        busy: false,
        error: e.message == 'unavailable'
            ? (AppLocalizations l) => l.joinFailedHint(ssid)
            : (AppLocalizations l) => l.joinFailed(ssid, e.message),
      );
    }
  }

  Future<void> disconnect() async {
    _generation++;
    await _transport.disconnect();
    if (ref.mounted) {
      state = state.copyWith(
        busy: false,
        status: null,
        files: null,
        filesError: null,
        writing: const {},
        vpnBlocked: false,
      );
    }
  }

  /// Disconnects and forgets the saved camera.
  Future<void> forget() async {
    await disconnect();
    await ref.read(credentialStoreProvider).clear();
    if (ref.mounted) state = state.copyWith(saved: null, timeSync: null);
  }

  Future<void> _onConnected() async {
    final gen = ++_generation;
    bool stale() => !ref.mounted || gen != _generation;
    state = state.copyWith(busy: true, error: null);
    try {
      // The Wi-Fi link is reported up slightly before the camera's web server answers.
      final delay = ref.read(cameraRetryDelayProvider);
      CameraStatus? status;
      Object? lastError;
      for (var attempt = 0; attempt < 6 && status == null; attempt++) {
        try {
          status = await _api.status();
        } catch (e) {
          lastError = e;
          // A VPN fails every attempt at once; waiting does not change that. The
          // status poll tries again every few seconds.
          if (TransportException.isVpnBlocked(e)) break;
          await Future<void>.delayed(delay);
          if (stale()) return;
        }
      }
      if (stale()) return;
      if (status == null) {
        final error = lastError;
        state = _failed(
          error,
          (AppLocalizations l) => l.cameraNoAnswer('$error'),
        ).copyWith(busy: false);
        return;
      }
      state = state.copyWith(status: status, vpnBlocked: false);
      final files = await _listFiles();
      if (stale()) return;
      state = state.copyWith(files: files);
      final syncOnConnect = await ref
          .read(syncOnConnectProvider.notifier)
          .ready;
      if (stale()) return;
      if (syncOnConnect) {
        await _sync(status: status, before: files, stale: stale);
      } else {
        // Clock left alone; still spot the clip being recorded.
        await _probeWriting(status: status, before: files, stale: stale);
      }
    } catch (e) {
      if (stale()) return;
      state = _failed(e, (AppLocalizations l) => l.cameraError('$e'));
    } finally {
      if (!stale()) state = state.copyWith(busy: false);
    }
  }

  /// [state] after a camera query failed with [e]: a VPN in the way gets its own card
  /// (see [SessionState.vpnBlocked]), anything else shows [message].
  SessionState _failed(Object? e, Msg message) =>
      TransportException.isVpnBlocked(e)
      ? state.copyWith(vpnBlocked: true)
      : state.copyWith(error: message);

  /// Re-reads status and the file list.
  Future<void> refresh() async {
    if (!state.connected || state.busy) return;
    final gen = _generation;
    state = state.copyWith(busy: true, error: null);
    try {
      final status = await _api.status();
      state = state.copyWith(status: status, vpnBlocked: false);
      final files = await _listFiles();
      if (!ref.mounted || gen != _generation) return;
      state = state.copyWith(files: files);
      await _probeWriting(
        status: status,
        before: files,
        stale: () => !ref.mounted || gen != _generation,
      );
    } catch (e) {
      if (!ref.mounted || gen != _generation) return;
      state = _failed(e, (AppLocalizations l) => l.cameraError('$e'));
    } finally {
      if (ref.mounted && gen == _generation) {
        state = state.copyWith(busy: false);
      }
    }
  }

  /// Like [refresh], but waits for a query already in progress to finish first.
  Future<void> refreshWhenIdle() async {
    for (var i = 0; i < 100 && ref.mounted && state.busy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    if (ref.mounted) await refresh();
  }

  /// Deletes [files] from the camera, one after another, skipping clips that are still
  /// being written. Returns how many were deleted and the first error, if any.
  Future<({int deleted, String? error})> deleteFiles(
    List<CameraFile> files,
  ) async {
    var deleted = 0;
    String? error;
    for (final f in files) {
      if (state.writing.contains(f.path)) continue;
      try {
        await _api.deleteFile(f);
        deleted++;
        if (!ref.mounted) break;
        state = state.copyWith(
          files: [
            for (final x in state.files ?? const <CameraFile>[])
              if (x.path != f.path) x,
          ],
        );
      } catch (e) {
        error = '$e';
        break;
      }
    }
    if (ref.mounted) await refreshWhenIdle();
    return (deleted: deleted, error: error);
  }

  /// Gives the camera's Wi-Fi a new name and password, then rejoins it under them.
  /// Returns an error message, or null when the app is connected again.
  Future<Msg?> changeWifi(String ssid, String password) async {
    try {
      await _api.setWifi(ssid, password);
    } catch (e) {
      return (AppLocalizations l) => l.wifiRefused('$e');
    }
    // Saved before reconnecting: from here on the old credentials are useless.
    final creds = CameraCredentials(ssid, password);
    await ref.read(credentialStoreProvider).save(creds);
    if (!ref.mounted) return null;
    state = state.copyWith(saved: creds);
    await disconnect();
    await Future<void>.delayed(ref.read(wifiRestartDelayProvider));
    if (!ref.mounted) return null;
    await connect(ssid, password);
    return ref.mounted ? state.error : null;
  }

  /// Tells the camera to start recording and checks that it did. Returns an error
  /// message, or null when the camera is recording.
  Future<Msg?> startRecording() => _setRecording(true);

  /// Tells the camera to stop recording and checks that it did. Returns an error
  /// message, or null when the camera has stopped.
  Future<Msg?> stopRecording() => _setRecording(false);

  Future<Msg?> _setRecording(bool on) async {
    try {
      await _api.setRecording(on);
    } catch (e) {
      return on
          ? (AppLocalizations l) => l.startRefused('$e')
          : (AppLocalizations l) => l.stopRefused('$e');
    }
    await Future<void>.delayed(ref.read(clockProbeDelayProvider));
    if (!ref.mounted) return null;
    try {
      final seconds = await _api.recordingSeconds();
      final status = state.status;
      if (ref.mounted && status != null) {
        state = state.copyWith(status: status.withRecordingSeconds(seconds));
      }
    } catch (e) {
      return on
          ? (AppLocalizations l) => l.startNoAnswer('$e')
          : (AppLocalizations l) => l.stopNoAnswer('$e');
    }
    final recording = state.status?.isRecording ?? false;
    if (recording == on) return null;
    return on
        ? (AppLocalizations l) => l.stillNotRecording
        : (AppLocalizations l) => l.stillRecording;
  }

  /// Manual "Sync time".
  Future<void> syncTime() async {
    if (!state.connected || state.busy) return;
    final gen = _generation;
    bool stale() => !ref.mounted || gen != _generation;
    state = state.copyWith(busy: true, error: null);
    try {
      final status = await _api.status();
      state = state.copyWith(status: status);
      final files = await _listFiles();
      if (stale()) return;
      state = state.copyWith(files: files);
      await _sync(status: status, before: files, stale: stale);
    } catch (e) {
      if (stale()) return;
      state = state.copyWith(
        timeSync: TimeSync(at: ref.read(clockProvider)(), error: '$e'),
      );
    } finally {
      if (!stale()) state = state.copyWith(busy: false);
    }
  }

  Future<void> _sync({
    required CameraStatus status,
    required List<CameraFile> before,
    required bool Function() stale,
  }) async {
    Duration? ahead;
    try {
      final after = await _probeWriting(
        status: status,
        before: before,
        stale: stale,
      );
      if (stale()) return;
      if (after != null) {
        ahead = estimateCameraAhead(before, after, ref.read(clockProvider)());
      }
    } catch (_) {
      // The estimate is a nicety; the sync itself still goes ahead.
    }
    final now = ref.read(clockProvider)();
    try {
      await _api.setTime(now);
      if (stale()) return;
      state = state.copyWith(
        timeSync: TimeSync(at: now, cameraAheadBy: ahead),
      );
    } catch (e) {
      if (stale()) return;
      state = state.copyWith(
        timeSync: TimeSync(at: now, error: '$e', cameraAheadBy: ahead),
      );
    }
  }

  /// The camera's files. A camera that will not give a list (it does that instead of
  /// sending an empty one) yields no files and a note, not a failed connection: status,
  /// clock sync, live view and settings do not depend on the list.
  Future<List<CameraFile>> _listFiles() async {
    try {
      final files = [
        for (final f in await _api.listFiles())
          if (f.isMedia) f,
      ];
      if (ref.mounted && state.filesError != null) {
        state = state.copyWith(filesError: null);
      }
      return files;
    } on FileListUnavailable catch (e) {
      if (ref.mounted) {
        final recording = state.status?.isRecording ?? false;
        state = state.copyWith(
          filesError: recording
              ? (AppLocalizations l) => l.listRefusedRecording(e.message)
              : (AppLocalizations l) => l.listRefused(e.message),
        );
      }
      return const [];
    }
  }

  /// For a camera that will not list its files while it records: stops recording, reads
  /// the list, and starts recording again, whatever happens in between. The camera
  /// closes the clip it was writing, so that one can be downloaded too. If the list is
  /// still refused, it is read in playback mode, where the vendor's app reads it. A
  /// camera that was not recording is left that way. Returns an error message, or null
  /// when the list was read and the camera is back as it was.
  Future<Msg?> refreshPausingRecording() async {
    if (!state.connected || state.busy) return null;
    final gen = _generation;
    bool stale() => !ref.mounted || gen != _generation;
    final wait = ref.read(clockProbeDelayProvider);
    final retry = ref.read(cameraRetryDelayProvider);
    state = state.copyWith(busy: true, error: null);
    Msg? problem;
    var wasRecording = state.status?.isRecording ?? true;
    var playback = false;
    Future<List<CameraFile>?> read(int tries) async {
      for (var i = 0; i < tries; i++) {
        try {
          return [
            for (final f in await _api.listFiles())
              if (f.isMedia) f,
          ];
        } on FileListUnavailable {
          await Future<void>.delayed(retry);
        }
      }
      return null;
    }

    try {
      wasRecording = await _api.recordingSeconds() > 0;
      List<CameraFile>? files;
      if (wasRecording) {
        await _api.setRecording(false);
        for (var i = 0; i < 10; i++) {
          if (await _api.recordingSeconds() == 0) break;
          await Future<void>.delayed(wait);
        }
        files = await read(4);
      }
      if (files == null) {
        playback = true;
        await _api.setPlaybackMode(true);
        files = await read(4);
      }
      if (stale()) return null;
      if (files == null) {
        problem = (AppLocalizations l) => l.listRefusedStopped;
      } else {
        // Nothing is being written until recording starts again.
        state = state.copyWith(
          files: files,
          writing: const {},
          filesError: null,
        );
      }
    } catch (e) {
      problem = (AppLocalizations l) => l.listReadFailed('$e');
    } finally {
      // Never leave the camera stopped, or in playback mode (no live view there).
      Msg? restart;
      try {
        if (playback) {
          try {
            await _api.setPlaybackMode(false);
          } catch (_) {
            // Starting to record puts it back in movie mode too.
          }
        }
        if (wasRecording) {
          await _api.setRecording(true);
          await Future<void>.delayed(wait);
        }
        final status = await _api.status();
        if (!stale()) state = state.copyWith(status: status);
        if (wasRecording && !status.isRecording) {
          restart = (AppLocalizations l) => l.recordingDidNotRestart;
        }
      } catch (e) {
        if (wasRecording) {
          restart = (AppLocalizations l) => l.recordingMaybeOff('$e');
        }
      }
      if (!stale()) state = state.copyWith(busy: false);
      final first = problem;
      if (restart != null) {
        problem = first == null
            ? restart
            : (AppLocalizations l) => '${first(l)} ${restart!(l)}';
      }
    }
    return problem;
  }

  /// Lists the files a second time to find the clips that are still growing. Returns the
  /// second listing, or null when the camera is not recording.
  Future<List<CameraFile>?> _probeWriting({
    required CameraStatus status,
    required List<CameraFile> before,
    required bool Function() stale,
  }) async {
    if (!status.isRecording) {
      state = state.copyWith(writing: const {});
      return null;
    }
    await Future<void>.delayed(ref.read(clockProbeDelayProvider));
    if (stale()) return null;
    final after = await _listFiles();
    if (stale()) return null;
    state = state.copyWith(
      files: after,
      writing: {for (final f in filesBeingWritten(before, after)) f.path},
    );
    return after;
  }
}

/// Files that changed between two listings, or appeared in the second one: the clips being
/// recorded.
List<CameraFile> filesBeingWritten(
  List<CameraFile> before,
  List<CameraFile> after,
) {
  final old = {for (final f in before) f.path: f};
  return [
    for (final f in after)
      if (switch (old[f.path]) {
        null => true,
        final o =>
          (o.size - f.size).abs() > math.max(o.sizeSlack, f.sizeSlack) ||
              o.writeTime != f.writeTime,
      })
        f,
  ];
}

/// The camera cannot be asked for its clock. While it records, though, the clip being
/// written is stamped with the camera's current time every second or two. So the write
/// time of that clip, in a listing taken at [phoneNow], is the camera's clock to within a
/// few seconds. Returns null when no clip is being written.
Duration? estimateCameraAhead(
  List<CameraFile> before,
  List<CameraFile> after,
  DateTime phoneNow,
) {
  DateTime? newest;
  for (final f in filesBeingWritten(before, after)) {
    final t = f.writeTime;
    if (t != null && (newest == null || t.isAfter(newest))) newest = t;
  }
  if (newest == null) return null;
  final ahead = newest.difference(phoneNow);
  // Below this the estimate is just the stamping interval, not a real offset.
  return ahead.abs() < const Duration(seconds: 5) ? Duration.zero : ahead;
}
