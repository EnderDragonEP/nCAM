import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncam/camera/fake_transport.dart';
import 'package:ncam/downloads/fake_downloader.dart';
import 'package:ncam/state/camera_watch.dart';
import 'package:ncam/state/credentials.dart';
import 'package:ncam/state/downloads.dart';
import 'package:ncam/state/session.dart';
import 'package:ncam/ui/app_shell.dart';
import 'package:ncam/ui/home_screen.dart';
import 'package:ncam/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late FakeWatchPlatform watch;
  late MemoryCredentialStore store;

  late FakeCameraTransport camera;

  Future<ProviderContainer> open(
    WidgetTester tester, {
    Widget screen = const SettingsScreen(),
  }) async {
    tester.view.physicalSize = const Size(1080, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          transportProvider.overrideWithValue(camera),
          downloaderProvider.overrideWithValue(FakeDownloader()),
          credentialStoreProvider.overrideWithValue(store),
          watchPlatformProvider.overrideWithValue(watch),
          cameraRetryDelayProvider.overrideWithValue(Duration.zero),
          clockProbeDelayProvider.overrideWithValue(Duration.zero),
        ],
        child: MaterialApp(home: screen),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(screen.runtimeType)),
    );
  }

  Finder tile(String title) => find.widgetWithText(SwitchListTile, title);

  setUp(() {
    camera = FakeCameraTransport();
    SharedPreferences.setMockInitialValues({});
    watch = FakeWatchPlatform();
    store = MemoryCredentialStore(const CameraCredentials('NoodleCam', 'x'));
  });

  testWidgets(
    'off by default; the home page switch starts it for the saved camera',
    (tester) async {
      await open(tester, screen: const HomeScreen());
      expect(
        tester.widget<SwitchListTile>(tile("Background clock sync")).value,
        isFalse,
      );
      expect(watch.running, isFalse);

      await tester.tap(tile("Background clock sync"));
      await tester.pumpAndSettle();
      expect(watch.running, isTrue);
      expect(watch.ssid, 'NoodleCam');
      expect(watch.newClip, isTrue);
      expect(watch.margin, const Duration(seconds: 5));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('camera_watch'), isTrue);

      await tester.tap(tile("Background clock sync"));
      await tester.pumpAndSettle();
      expect(watch.running, isFalse);
    },
  );

  testWidgets('Settings has its other choices, and leads to the switch', (
    tester,
  ) async {
    final c = await open(tester);
    // Off: only the way to the switch.
    expect(tile("Background clock sync"), findsNothing);
    expect(find.text('The switch is on the home page.'), findsOneWidget);
    expect(find.text('Hide notification'), findsNothing);
    expect(find.text('Sync margin'), findsNothing);

    await c.read(cameraWatchProvider.notifier).setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Sync margin'), findsOneWidget);
    // Cutting the misnamed clip short can be turned off.
    await tester.tap(tile('New clip after sync'));
    await tester.pumpAndSettle();
    expect(watch.newClip, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('camera_watch_new_clip'), isFalse);

    c.read(shellTabProvider.notifier).show(ShellTab.settings);
    await tester.tap(find.text('Background clock sync'));
    await tester.pumpAndSettle();
    expect(c.read(shellTabProvider), isNull); // the home page
  });

  testWidgets('a new sync margin goes to the running service', (tester) async {
    SharedPreferences.setMockInitialValues({'camera_watch': true});
    await open(tester);
    expect(watch.margin, const Duration(seconds: 5));

    final tile = find.widgetWithText(ListTile, 'Sync margin');
    expect(
      find.descendant(of: tile, matching: find.text('±5 s')),
      findsOneWidget,
    );

    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.tap(find.text('±30 s'));
    await tester.pumpAndSettle();
    expect(watch.running, isTrue);
    expect(watch.margin, const Duration(seconds: 30));
    expect(
      find.descendant(of: tile, matching: find.text('±30 s')),
      findsOneWidget,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('sync_margin_seconds'), 30);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Always sync'));
    await tester.pumpAndSettle();
    expect(watch.margin, Duration.zero);
  });

  testWidgets('the home page asks for no battery limits while they apply', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'camera_watch': true});
    await open(tester, screen: const HomeScreen());
    expect(find.text('No battery limits'), findsOneWidget);

    await tester.tap(find.text('No battery limits'));
    await tester.pumpAndSettle();
    expect(watch.calls, contains('askUnrestricted'));
    expect(find.text('No battery limits'), findsNothing);
  });

  testWidgets('the notification and battery shortcuts open Android settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'camera_watch': true});
    await open(tester);
    expect(watch.running, isTrue); // started again with the app
    expect(find.text('Keeps Android from stopping the sync.'), findsOneWidget);

    await tester.tap(find.text('No battery limits'));
    await tester.pumpAndSettle();
    expect(watch.calls, contains('askUnrestricted'));
    expect(
      find.text('Keeps Android from stopping the sync. (Allowed)'),
      findsOneWidget,
    );

    await tester.tap(find.text('Hide notification'));
    await tester.pumpAndSettle();
    expect(watch.calls, contains('openNotificationSettings'));
  });

  testWidgets('needs a saved camera, and stops when it is forgotten', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'camera_watch': true});
    final c = await open(tester, screen: const HomeScreen());
    expect(watch.running, isTrue);
    await c.read(sessionProvider.notifier).forget();
    await tester.pumpAndSettle();
    expect(watch.running, isFalse);
    expect(find.text('Connect to the camera first.'), findsOneWidget);
  });

  testWidgets(
    'while it waits for the camera, the home page offers Reconnect, not Cancel',
    (tester) async {
      SharedPreferences.setMockInitialValues({'camera_watch': true});
      await open(tester, screen: const HomeScreen());
      expect(find.text('Connected to NoodleCam'), findsOneWidget);

      // The camera goes away (the car is off): the clock sync waits for it.
      camera.dropLink();
      await tester.pumpAndSettle();
      expect(find.text('Waiting for NoodleCam'), findsOneWidget);
      expect(
        find.text('Background clock sync joins it when it starts.'),
        findsOneWidget,
      );
      expect(find.widgetWithText(TextButton, 'Cancel'), findsNothing);

      // Back in the car: join now rather than when a Wi-Fi scan finds it.
      final joins = camera.connectCount;
      await tester.tap(find.widgetWithText(TextButton, 'Reconnect'));
      await tester.pumpAndSettle();
      expect(camera.connectCount, joins + 1);
      expect(find.text('Connected to NoodleCam'), findsOneWidget);
    },
  );

  testWidgets('without it, a lost camera can still be cancelled', (
    tester,
  ) async {
    await open(tester, screen: const HomeScreen());
    camera.dropLink();
    await tester.pumpAndSettle();
    expect(find.text('Lost NoodleCam'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
  });

  testWidgets('cannot be turned on without a saved camera', (tester) async {
    store = MemoryCredentialStore();
    await open(tester, screen: const HomeScreen());
    expect(
      tester.widget<SwitchListTile>(tile("Background clock sync")).onChanged,
      isNull,
    );
  });
}
