import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trailpulse/core/models/activity_type.dart';
import 'package:trailpulse/core/models/recorded_track_point.dart';
import 'package:trailpulse/core/storage/gpx_storage_io.dart';
import 'package:trailpulse/core/storage/app_preferences_io.dart';
import 'package:trailpulse/core/telemetry/telemetry_service.dart';
import 'package:trailpulse/ui/cockpit/widgets/save_track_modal.dart';
import 'package:trailpulse/ui/cockpit/widgets/track_recording_tile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('track_recording_test_');
    GpxPlatformStorage.testDirectory = tempDir;
    AppPreferencesPlatformStorage.testDirectory = tempDir;
  });

  tearDown(() {
    GpxPlatformStorage.testDirectory = null;
    AppPreferencesPlatformStorage.testDirectory = null;
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('Track Recording Telemetry Service Logic', () {
    test('Initial state does not record on app launch', () {
      final telemetry = TelemetryService(autoStartSimulation: false);
      expect(telemetry.isRecording, isFalse);
      expect(telemetry.isRecordingPaused, isFalse);
      expect(telemetry.recordingDuration, equals(Duration.zero));
      expect(telemetry.recordedDistanceKm, equals(0.0));
      expect(telemetry.recordedElevationGainM, equals(0.0));
      expect(telemetry.recordedTrackPoints, isEmpty);
      expect(telemetry.recordedBreadcrumbs, isEmpty);
      telemetry.dispose();
    });

    test('startTrackRecording, pauseTrackRecording, resumeTrackRecording, discardTrackRecording lifecycle', () {
      final telemetry = TelemetryService(autoStartSimulation: false);
      expect(telemetry.isRecording, isFalse);

      // Start
      telemetry.startTrackRecording();
      expect(telemetry.isRecording, isTrue);
      expect(telemetry.isRecordingPaused, isFalse);

      // Pause
      telemetry.pauseTrackRecording();
      expect(telemetry.isRecording, isTrue);
      expect(telemetry.isRecordingPaused, isTrue);

      // Resume
      telemetry.resumeTrackRecording();
      expect(telemetry.isRecording, isTrue);
      expect(telemetry.isRecordingPaused, isFalse);

      // Discard
      telemetry.discardTrackRecording();
      expect(telemetry.isRecording, isFalse);
      expect(telemetry.isRecordingPaused, isFalse);
      expect(telemetry.recordingDuration, equals(Duration.zero));
      expect(telemetry.recordedTrackPoints, isEmpty);
      expect(telemetry.recordedBreadcrumbs, isEmpty);

      telemetry.dispose();
    });

    test('saveRecordedTrack generates GPX and saves RouteModel to offline routes', () async {
      final telemetry = TelemetryService(autoStartSimulation: false);
      telemetry.startTrackRecording();

      // Add sample points via addTrackPointForTesting
      telemetry.addTrackPointForTesting(
        RecordedTrackPoint(
          point: const LatLng(45.500, 25.500),
          elevation: 1000.0,
          speedKmH: 15.0,
          timestamp: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      );
      telemetry.addTrackPointForTesting(
        RecordedTrackPoint(
          point: const LatLng(45.510, 25.510),
          elevation: 1080.0,
          speedKmH: 18.0,
          timestamp: DateTime.now(),
        ),
      );

      final initialOfflineCount = telemetry.savedOfflineRoutes.length;

      final saved = await telemetry.saveRecordedTrack(
        name: 'Bucegi Plateau Circuit',
        activityType: ActivityType.hiking,
      );

      expect(saved, isNotNull);
      expect(saved!.name, equals('Bucegi Plateau Circuit'));
      expect(saved.activityType, equals(ActivityType.hiking));
      expect(saved.isGpx, isTrue);
      expect(saved.coordinates.length, equals(2));
      expect(telemetry.isRecording, isFalse);
      expect(telemetry.savedOfflineRoutes.length, equals(initialOfflineCount + 1));
      expect(telemetry.savedOfflineRoutes.first.name, equals('Bucegi Plateau Circuit'));

      telemetry.dispose();
    });

    test('BentoTileType.trackRecording is full-width and part of tile system', () {
      expect(BentoTileType.trackRecording.isFullWidth, isTrue);
      expect(TelemetryService.defaultBentoTileOrder.contains(BentoTileType.trackRecording), isTrue);
    });
  });

  group('TrackRecordingTile and SaveTrackModal Widgets', () {
    testWidgets('TrackRecordingTile renders Idle state and transitions to Active on tap', (WidgetTester tester) async {
      final telemetry = TelemetryService(autoStartSimulation: false);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TrackRecordingTile(telemetryService: telemetry),
          ),
        ),
      );
      await tester.pump();

      // Header and start button visible in idle state
      expect(find.text('TRACK RECORDER'), findsOneWidget);
      expect(find.text('START RECORDING'), findsOneWidget);
      expect(find.byKey(const Key('track_recording_start_button')), findsOneWidget);
      expect(find.text('STOP & SAVE'), findsNothing);

      // Tap START RECORDING
      await tester.tap(find.byKey(const Key('track_recording_start_button')));
      await tester.pump();

      // State transitions to recording
      expect(telemetry.isRecording, isTrue);
      expect(find.text('RECORDING TRACK'), findsOneWidget);
      expect(find.text('PAUSE'), findsOneWidget);
      expect(find.text('STOP & SAVE'), findsOneWidget);

      // Tap PAUSE
      await tester.tap(find.byKey(const Key('track_recording_pause_button')));
      await tester.pump();

      expect(telemetry.isRecordingPaused, isTrue);
      expect(find.text('RECORDING PAUSED'), findsOneWidget);
      expect(find.text('RESUME'), findsOneWidget);

      // Tap RESUME
      await tester.tap(find.byKey(const Key('track_recording_resume_button')));
      await tester.pump();

      expect(telemetry.isRecordingPaused, isFalse);
      expect(find.text('RECORDING TRACK'), findsOneWidget);

      telemetry.dispose();
    });

    testWidgets('SaveTrackModal opens, allows entering name, selecting activity, and saving', (WidgetTester tester) async {
      final telemetry = TelemetryService(autoStartSimulation: false);
      telemetry.startTrackRecording();
      telemetry.addTrackPointForTesting(
        RecordedTrackPoint(
          point: const LatLng(44.430, 26.100),
          elevation: 85.0,
          speedKmH: 22.0,
          timestamp: DateTime.now(),
        ),
      );
      telemetry.addTrackPointForTesting(
        RecordedTrackPoint(
          point: const LatLng(44.440, 26.110),
          elevation: 95.0,
          speedKmH: 24.0,
          timestamp: DateTime.now(),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                key: const Key('open_modal_btn'),
                onPressed: () => SaveTrackModal.show(context, telemetry),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Open Modal
      await tester.tap(find.byKey(const Key('open_modal_btn')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      // Verify modal content
      expect(find.text('SAVE RECORDED TRACK'), findsOneWidget);
      expect(find.text('TRACK NAME'), findsOneWidget);
      expect(find.text('ACTIVITY TYPE'), findsOneWidget);
      expect(find.text('Cycling'), findsOneWidget);
      expect(find.text('Hiking'), findsOneWidget);
      expect(find.text('DISCARD'), findsOneWidget);
      expect(find.text('SAVE ROUTE'), findsOneWidget);

      // Enter custom route name
      final nameInput = find.byKey(const Key('save_track_name_input'));
      expect(nameInput, findsOneWidget);
      await tester.enterText(nameInput, 'Weekend Morning Ride');
      await tester.pump(const Duration(milliseconds: 100));

      // Select Hiking activity
      await tester.tap(find.text('Hiking'));
      await tester.pump(const Duration(milliseconds: 100));

      // Tap SAVE ROUTE
      final saveBtn = find.byKey(const Key('save_track_confirm_button'));
      final buttonWidget = tester.widget<ElevatedButton>(saveBtn);
      expect(buttonWidget.onPressed, isNotNull);
      buttonWidget.onPressed!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(telemetry.savedOfflineRoutes.any((r) => r.name == 'Weekend Morning Ride'), isTrue);

      telemetry.dispose();
    });
  });
}
