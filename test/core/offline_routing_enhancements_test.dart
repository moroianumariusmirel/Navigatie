import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trailpulse/core/routing/offline_routing_graph.dart';
import 'package:trailpulse/core/routing/routing_engine.dart';
import 'package:trailpulse/core/routing/graph/pmtiles_road_extractor.dart';
import 'package:trailpulse/core/routing/graph/road_graph_builder.dart';

void main() {
  group('Offline Routing Enhancements Tests', () {
    late OfflineRoutingGraph graph;
    final pmtilesFile = File('romania_bucegi_brasov.pmtiles');
    final rgraphFile = File('test_enhancements.rgraph');

    setUpAll(() async {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = Directory.current.path;
      expect(pmtilesFile.existsSync(), isTrue);
      graph = await RoadGraphBuilder.buildAndSaveFromPmtiles(pmtilesFile, rgraphFile);
    });

    tearDownAll(() {
      OnDeviceOfflineRouter.testDefaultDirectoryPath = null;
      OnDeviceOfflineRouter.invalidateCache();
      if (rgraphFile.existsSync()) {
        rgraphFile.deleteSync();
      }
    });

    test('PmtilesRoadExtractor extracts real road types, names, and oneway flags', () async {
      final segments = await PmtilesRoadExtractor.extractRoadSegments(pmtilesFile);
      expect(segments.isNotEmpty, isTrue);

      final roadTypes = segments.map((s) => s.roadType).toSet();
      // Should now contain diverse road classifications beyond just residential
      expect(roadTypes.contains(RoadType.primary), isTrue, reason: 'Must contain primary roads like DN1E');
      expect(roadTypes.contains(RoadType.tertiary) || roadTypes.contains(RoadType.secondary), isTrue);
      expect(roadTypes.contains(RoadType.track) || roadTypes.contains(RoadType.path), isTrue);

      final namedSegments = segments.where((s) => s.name != null && s.name!.isNotEmpty).toList();
      expect(namedSegments.length, greaterThan(100), reason: 'Must extract real street/road names');
      expect(namedSegments.any((s) => s.name!.contains('Poienii') || s.name!.contains('DN1E')), isTrue);

      final oneWaySegments = segments.where((s) => s.isOneWay).toList();
      expect(oneWaySegments.isNotEmpty, isTrue, reason: 'Must capture oneway restrictions');
    });

    test('findNearestNode snaps to connected component, avoiding isolated fragments', () {
      // Gara Sinaia coordinates
      const pGara = LatLng(45.3533, 25.5540);
      // Peles Castle coordinates
      const pPeles = LatLng(45.3598, 25.5360);

      final nodeGara = graph.findNearestNode(pGara, maxDistanceMeters: 500);
      final nodePeles = graph.findNearestNode(pPeles, maxDistanceMeters: 500);

      expect(nodeGara, isNotNull);
      expect(nodePeles, isNotNull);

      // Verify node is in a substantial component (> 1000 nodes), not the 17-node fragment
      // Quick BFS to verify component size
      int countConnected(int startId) {
        final visited = <int>{startId};
        final queue = <int>[startId];
        while (queue.isNotEmpty && visited.length < 500) {
          final curr = queue.removeLast();
          final edges = graph.adjacency[curr];
          if (edges != null) {
            for (final e in edges) {
              if (visited.add(e.targetId)) {
                queue.add(e.targetId);
              }
            }
          }
        }
        return visited.length;
      }

      expect(countConnected(nodeGara!.id), greaterThanOrEqualTo(500),
          reason: 'Gara node must snap to the main connected network, not a dead-end fragment');
      expect(countConnected(nodePeles!.id), greaterThanOrEqualTo(500),
          reason: 'Peles node must snap to the main connected network');
    });

    test('Computes successful offline route from Sinaia Station to Peles Castle', () {
      const pGara = LatLng(45.3533, 25.5540);
      const pPeles = LatLng(45.3598, 25.5360);

      final nodeGara = graph.findNearestNode(pGara);
      final nodePeles = graph.findNearestNode(pPeles);

      expect(nodeGara, isNotNull);
      expect(nodePeles, isNotNull);

      final path = graph.findPathAStar(
        startNodeId: nodeGara!.id,
        targetNodeId: nodePeles!.id,
        profile: OutdoorRoutingProfile.hiking,
      );

      expect(path, isNotNull, reason: 'Must find a valid path between Sinaia Gara and Peles Castle');
      expect(path!.isNotEmpty, isTrue);

      final totalDist = path.fold(0.0, (acc, e) => acc + e.distanceMeters);
      expect(totalDist, greaterThan(1000));
      expect(totalDist, lessThan(4000));
    });

    test('Routing profiles apply distinct costs based on extracted road types', () {
      const primaryEdge = RoutingEdge(
        sourceId: 1,
        targetId: 2,
        distanceMeters: 1000,
        roadType: RoadType.primary,
      );

      const trackEdge = RoutingEdge(
        sourceId: 2,
        targetId: 3,
        distanceMeters: 1000,
        roadType: RoadType.track,
      );

      final roadBikeCostPrimary = primaryEdge.computeCost(OutdoorRoutingProfile.roadBike);
      final roadBikeCostTrack = trackEdge.computeCost(OutdoorRoutingProfile.roadBike);

      final mtbCostPrimary = primaryEdge.computeCost(OutdoorRoutingProfile.mountainBike);
      final mtbCostTrack = trackEdge.computeCost(OutdoorRoutingProfile.mountainBike);

      // Road bike prefers primary roads over unpaved tracks
      expect(roadBikeCostPrimary, lessThan(roadBikeCostTrack));
      // Mountain bike heavily prefers tracks over primary roads
      expect(mtbCostTrack, lessThan(mtbCostPrimary));
    });
  });
}
