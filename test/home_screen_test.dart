import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncam/camera/fake_transport.dart';
import 'package:ncam/downloads/fake_downloader.dart';
import 'package:ncam/state/credentials.dart';
import 'package:ncam/state/downloads.dart';
import 'package:ncam/state/session.dart';
import 'package:ncam/ui/home_screen.dart';

void main() {
  testWidgets('first run: enter credentials, connect, see status', (
    tester,
  ) async {
    final fake = FakeCameraTransport();
    // Tall screen so every card on the home screen is built.
    tester.view.physicalSize = const Size(1080, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          transportProvider.overrideWithValue(fake),
          downloaderProvider.overrideWithValue(FakeDownloader()),
          credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
          cameraRetryDelayProvider.overrideWithValue(Duration.zero),
          clockProbeDelayProvider.overrideWithValue(Duration.zero),
        ],
        child: const MaterialApp(home: HomeScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Not connected'), findsOneWidget);

    await tester.enterText(find.byType(TextField).at(0), 'NoodleCam');
    await tester.enterText(find.byType(TextField).at(1), 'secret');
    await tester.tap(find.widgetWithText(FilledButton, 'Connect'));
    await tester.pumpAndSettle();

    expect(find.text('Connected to NoodleCam'), findsOneWidget);
    expect(find.text('Recording'), findsOneWidget);
    expect(find.text('DVR52AFHW3_YL_V3.19_TS'), findsOneWidget);
    expect(find.textContaining('Clock synced at'), findsOneWidget);
    expect(find.textContaining('Current clip:'), findsOneWidget);
    expect(find.text('3 recordings'), findsOneWidget);
    expect(fake.timeSet, isNotNull);
  });

  testWidgets('a VPN in the way is explained until it lets the app through', (
    tester,
  ) async {
    // Seen 2026-11-24: joined, but every request failed with EPERM.
    final fake = FakeCameraTransport()..vpnBlocks = true;
    tester.view.physicalSize = const Size(1080, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          transportProvider.overrideWithValue(fake),
          downloaderProvider.overrideWithValue(FakeDownloader()),
          credentialStoreProvider.overrideWithValue(
            MemoryCredentialStore(const CameraCredentials('NoodleCam', 'x')),
          ),
          cameraRetryDelayProvider.overrideWithValue(Duration.zero),
          clockProbeDelayProvider.overrideWithValue(Duration.zero),
        ],
        child: const MaterialApp(home: HomeScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Connected to NoodleCam'), findsOneWidget);
    expect(find.text('A VPN is blocking the camera'), findsOneWidget);
    expect(find.textContaining('EPERM'), findsNothing);
    await tester.tap(find.text('VPN settings'));
    await tester.pump();
    expect(fake.vpnSettingsOpened, 1);

    // nCAM excluded from the VPN: the next status check gets through.
    fake.vpnBlocks = false;
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('A VPN is blocking the camera'), findsNothing);
    expect(find.text('DVR52AFHW3_YL_V3.19_TS'), findsOneWidget);
  });
}
