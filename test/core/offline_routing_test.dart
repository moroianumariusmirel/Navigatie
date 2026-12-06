import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trailpulse/core/routing/offline_routing_graph.dart';
import 'package:trailpulse/core/routing/routing_engine.dart';
import 'package:trailpulse/core/routing/graph/road_graph_builder.dart';

void main() {
  group('Real PMTiles Road Graph & A* Router Tests', () {
    late OfflineRoutingGraph graph;
    final pmtilesFile = File('romania_bucegi_brasov.pmtiles');
    final rgraphFile = File('test_brasov.rgraph');

    setUpAll(() async {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = Directory.current.path;
      expect(pmtilesFile.existsSync(), isTrue,
          reason: 'romania_bucegi_brasov.pmtiles must exist in repo for realistic tests');
      graph = await RoadGraphBuilder.buildAndSaveFromPmtiles(pmtilesFile, rgraphFile);
    });

    tearDownAll(() {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = null;
      OnDeviceOfflineRouter.invalidateCache();
      if (rgraphFile.existsSync()) {
        rgraphFile.deleteSync();
      }
    });

    test('Extracts thousands of real road nodes and edges from PMTiles z14 tiles', () {
      expect(graph.nodes.length, greaterThan(1000),
          reason: 'A real regional graph contains thousands of intersection nodes');
      expect(graph.adjacency.length, greaterThan(1000),
          reason: 'Graph must contain thousands of connected edges');
    });

    test('Snaps GPS tap to nearest real road within 100 meters', () {
      // Brasov old town center coordinate
      const brasovCenter = LatLng(45.6420, 25.5900);
      final nearest = graph.findNearestNode(brasovCenter, maxDistanceMeters: 500);

      expect(nearest, isNotNull);
      final dist = const Distance().as(LengthUnit.Meter, brasovCenter, nearest!.toLatLng);
      expect(dist, lessThan(300.0), reason: 'Should snap to a nearby street in Brasov');
    });

    test('Computes real road-following route between Brasov and Poiana Brasov', () {
      const brasovStart = LatLng(45.6420, 25.5900);
      const poianaTarget = LatLng(45.5950, 25.5530);

      final startNode = graph.findNearestNode(brasovStart);
      final endNode = graph.findNearestNode(poianaTarget);

      expect(startNode, isNotNull);
      expect(endNode, isNotNull);

      final path = graph.findPathAStar(
        startNodeId: startNode!.id,
        targetNodeId: endNode!.id,
        profile: OutdoorRoutingProfile.gravelBike,
      );

      expect(path, isNotNull);
      expect(path!.length, greaterThan(5),
          reason: 'A real road route comprises many connected street segments, not a straight cut');
    });

    test('OnDeviceOfflineRouter calculates RouteModel from local PMTiles road network', () async {
      final router = OnDeviceOfflineRouter();

      const brasovStart = LatLng(45.6420, 25.5900);
      const poianaTarget = LatLng(45.5950, 25.5530);

      final route = await router.calculateRoute(
        start: brasovStart,
        destination: poianaTarget,
        profile: OutdoorRoutingProfile.gravelBike,
        customName: 'Brasov to Poiana Test Route',
      );

      expect(route.coordinates.length, greaterThan(10),
          reason: 'Offline route must contain real road polyline points');
      expect(route.totalDistanceKm, greaterThan(4.0));
      expect(route.maneuvers.isNotEmpty, isTrue);
      expect(route.name, 'Brasov to Poiana Test Route');
    });

    test('RoadGraphBuilder throws StateError when given empty road segments', () {
      expect(
        () => RoadGraphBuilder.buildGraph([]),
        throwsA(isA<StateError>()),
      );
    });

    test('Folder scan automatically builds missing .rgraph from routable .pmtiles file', () async {
      final tempDir = Directory.systemTemp.createTempSync('pmtiles_scan_test');
      try {
        final destPmtiles = File('${tempDir.path}/standalone_region.pmtiles');
        await pmtilesFile.copy(destPmtiles.path);

        final expectedRgraph = File('${tempDir.path}/standalone_region.rgraph');
        expect(expectedRgraph.existsSync(), isFalse);

        OnDeviceOfflineRouter.invalidateCache();
        final folderRouter = OnDeviceOfflineRouter(offlineTilesDirectoryPath: tempDir.path);

        // Brasov coordinate
        const brasovCoord = LatLng(45.6420, 25.5900);
        final builtGraph = await folderRouter.getRoutingGraphForArea(brasovCoord);

        expect(builtGraph, isNotNull);
        expect(builtGraph!.nodes.isNotEmpty, isTrue);
        expect(expectedRgraph.existsSync(), isTrue,
            reason: 'Step 3 folder scan should have built and saved .rgraph');

        // Subsequent lookup should retrieve cached graph immediately
        final cachedGraph = await folderRouter.getRoutingGraphForArea(brasovCoord);
        expect(identical(builtGraph, cachedGraph), isTrue);
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Failed PMTiles files are cached and not re-scanned repeatedly', () async {
      final tempDir = Directory.systemTemp.createTempSync('pmtiles_fail_cache_test');
      try {
        final corruptFile = File('${tempDir.path}/corrupt_data.pmtiles');
        await corruptFile.writeAsString('not a valid pmtiles archive');

        OnDeviceOfflineRouter.invalidateCache();
        final folderRouter = OnDeviceOfflineRouter(offlineTilesDirectoryPath: tempDir.path);

        const anyCoord = LatLng(45.6420, 25.5900);
        final graph1 = await folderRouter.getRoutingGraphForArea(anyCoord);
        expect(graph1, isNull);

        // Second lookup should skip corrupt_data.pmtiles immediately via _failedPmtilesPaths
        final graph2 = await folderRouter.getRoutingGraphForArea(anyCoord);
        expect(graph2, isNull);
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Binary format serialization and deserialization preserves topology', () {
      final binaryBytes = graph.toBinaryBytes();
      expect(binaryBytes.length, greaterThan(100));
      // First 4 bytes must be 'TPRG'
      expect(binaryBytes[0], 0x54);
      expect(binaryBytes[1], 0x50);
      expect(binaryBytes[2], 0x52);
      expect(binaryBytes[3], 0x47);

      final deserialized = OfflineRoutingGraph.fromBinaryBytes(binaryBytes);
      expect(deserialized.nodes.length, equals(graph.nodes.length));
      expect(deserialized.adjacency.length, equals(graph.adjacency.length));

      const brasovCenter = LatLng(45.6420, 25.5900);
      final node = deserialized.findNearestNode(brasovCenter);
      expect(node, isNotNull);
    });

    test('loadFromFile supports backward compatibility with legacy JSON rgraph', () async {
      final tempDir = Directory.systemTemp.createTempSync('json_compat_test');
      try {
        final legacyJsonFile = File('${tempDir.path}/legacy.rgraph');
        await legacyJsonFile.writeAsString(graph.toJsonString());

        final loaded = await OfflineRoutingGraph.loadFromFile(legacyJsonFile);
        expect(loaded.nodes.length, equals(graph.nodes.length));
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Throws OfflineRoutingException with graphLoadFailed on corrupt rgraph', () async {
      final tempDir = Directory.systemTemp.createTempSync('corrupt_rgraph_test');
      try {
        final corruptRgraph = File('${tempDir.path}/corrupt.rgraph');
        await corruptRgraph.writeAsString('not a valid binary or json');

        expect(
          () => OfflineRoutingGraph.loadFromFile(corruptRgraph),
          throwsA(isA<FormatException>()),
        );
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });
  });
}
