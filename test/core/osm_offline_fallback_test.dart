import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trailpulse/core/models/activity_type.dart';
import 'package:trailpulse/core/routing/routing_engine.dart';
import 'package:trailpulse/core/routing/osm_routing_service.dart';
import 'package:trailpulse/core/routing/graph/road_graph_builder.dart';

void main() {
  group('OsmRoutingService Offline Fallback Tests', () {
    final pmtilesFile = File('romania_bucegi_brasov.pmtiles');
    final rgraphFile = File('romania_bucegi_brasov.rgraph');

    setUpAll(() async {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = Directory.current.path;
      // Build test rgraph next to test pmtiles
      if (!rgraphFile.existsSync()) {
        await RoadGraphBuilder.buildAndSaveFromPmtiles(pmtilesFile, rgraphFile);
      }
    });

    tearDownAll(() {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = null;
      if (rgraphFile.existsSync()) {
        rgraphFile.deleteSync();
      }
    });

    setUp(() {
      OsmRoutingService.simulatedOfflineMode = true;
    });

    tearDown(() {
      OsmRoutingService.simulatedOfflineMode = false;
    });

    test('calculateRoute falls back to OnDeviceOfflineRouter and follows roads instead of straight lines', () async {
      // Points inside Bucegi/Brasov region (Brasov to Poiana Brasov)
      final points = [
        const LatLng(45.6420, 25.5900), // Brasov
        const LatLng(45.5950, 25.5530), // Poiana Brasov
      ];

      final route = await OsmRoutingService.calculateRoute(
        points: points,
        activityType: ActivityType.cycling,
        customName: 'Brasov to Poiana Offline Route',
      );

      // Verify that offline route followed road network
      expect(route.coordinates.length, greaterThan(10),
          reason: 'Must not be a straight 2-point line! Must contain intermediate road nodes.');
      expect(route.totalDistanceKm, greaterThan(4.0));
      expect(route.maneuvers.isNotEmpty, isTrue);
      expect(route.id.startsWith('offline_router'), isTrue,
          reason: 'Must be routed via on-device offline road router');
    });

    test('calculateRoute throws OfflineRoutingException when no offline map covers the area', () async {
      // Points far away from any downloaded region (e.g., in the ocean / Antarctica)
      final points = [
        const LatLng(-75.0, 0.0),
        const LatLng(-75.1, 0.1),
      ];

      expect(
        () => OsmRoutingService.calculateRoute(
          points: points,
          activityType: ActivityType.hiking,
          customName: 'Remote Wilderness',
        ),
        throwsA(isA<OfflineRoutingException>().having(
          (e) => e.type,
          'type',
          OfflineRoutingErrorType.noMapDownloaded,
        )),
      );
    });

    test('calculateRoute falls back to straight line only when enableStraightLineFallback is true', () async {
      OsmRoutingService.enableStraightLineFallback = true;
      addTearDown(() => OsmRoutingService.enableStraightLineFallback = false);

      final points = [
        const LatLng(-75.0, 0.0),
        const LatLng(-75.1, 0.1),
      ];

      final route = await OsmRoutingService.calculateRoute(
        points: points,
        activityType: ActivityType.hiking,
        customName: 'Remote Wilderness',
      );

      expect(route.id.startsWith('offline_calc'), isTrue);
      expect(route.coordinates.length, equals(2));
    });

    test('calculateRoute rethrows OfflineRoutingException when points cannot snap to road network', () async {
      // Point A is in Brasov road network, but Point B is far from any mapped road in the region (> 5km)
      final points = [
        const LatLng(45.6420, 25.5900),
        const LatLng(45.3010, 25.2510),
      ];

      expect(
        () => OsmRoutingService.calculateRoute(
          points: points,
          activityType: ActivityType.cycling,
        ),
        throwsA(isA<OfflineRoutingException>()),
      );
    });
  });
}
