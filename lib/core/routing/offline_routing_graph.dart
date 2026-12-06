import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:latlong2/latlong.dart';
import 'routing_engine.dart';

/// Node representing an intersection or milestone in the road/trail network
class RoutingNode {
  final int id;
  final double lat;
  final double lon;
  final double? elevationM;

  const RoutingNode({
    required this.id,
    required this.lat,
    required this.lon,
    this.elevationM,
  });

  LatLng get toLatLng => LatLng(lat, lon);

  Map<String, dynamic> toJson() => {
        'id': id,
        'lat': lat,
        'lon': lon,
        if (elevationM != null) 'ele': elevationM,
      };

  factory RoutingNode.fromJson(Map<String, dynamic> json) {
    return RoutingNode(
      id: (json['id'] as num).toInt(),
      lat: (json['lat'] as num).toDouble(),
      lon: (json['lon'] as num).toDouble(),
      elevationM: (json['ele'] as num?)?.toDouble(),
    );
  }
}

/// Road/pathway classification in OpenStreetMap
enum RoadType {
  motorway,
  primary,
  secondary,
  tertiary,
  residential,
  track,
  path,
  cycleway,
  footway,
  unknown,
}

/// Directed edge between two nodes representing a road or trail segment
class RoutingEdge {
  final int sourceId;
  final int targetId;
  final double distanceMeters;
  final RoadType roadType;
  final String? name;
  final bool isOneWay;
  final List<LatLng>? geometry; // Intermediate points along curved roads

  const RoutingEdge({
    required this.sourceId,
    required this.targetId,
    required this.distanceMeters,
    this.roadType = RoadType.residential,
    this.name,
    this.isOneWay = false,
    this.geometry,
  });

  /// Cost factor based on activity profile (hiking vs cycling)
  /// For Cycling: heavily favors tracks, gravel, and trails per user preference!
  double computeCost(OutdoorRoutingProfile profile) {
    double factor = 1.0;
    switch (profile) {
      case OutdoorRoutingProfile.roadBike:
        switch (roadType) {
          case RoadType.cycleway:
            factor = 0.8;
            break;
          case RoadType.primary:
          case RoadType.secondary:
          case RoadType.tertiary:
          case RoadType.residential:
            factor = 1.0;
            break;
          case RoadType.track:
            factor = 1.8;
            break;
          case RoadType.path:
          case RoadType.footway:
            factor = 2.5;
            break;
          case RoadType.motorway:
            factor = 100.0; // prohibited
            break;
          default:
            factor = 1.2;
        }
        break;

      case OutdoorRoutingProfile.gravelBike:
      case OutdoorRoutingProfile.mountainBike:
        switch (roadType) {
          case RoadType.cycleway:
          case RoadType.track:
          case RoadType.path:
            factor = 0.7; // strongly prefer gravel tracks and outdoor trails!
            break;
          case RoadType.footway:
          case RoadType.residential:
          case RoadType.tertiary:
            factor = 1.0;
            break;
          case RoadType.secondary:
            factor = 1.4;
            break;
          case RoadType.primary:
            factor = 2.2; // avoid busy paved highways
            break;
          case RoadType.motorway:
            factor = 100.0;
            break;
          default:
            factor = 1.0;
        }
        break;

      case OutdoorRoutingProfile.hiking:
        switch (roadType) {
          case RoadType.path:
          case RoadType.footway:
          case RoadType.track:
            factor = 0.7; // strongly prefer outdoor trails & tracks
            break;
          case RoadType.cycleway:
          case RoadType.residential:
            factor = 1.1;
            break;
          case RoadType.secondary:
          case RoadType.tertiary:
            factor = 2.0;
            break;
          case RoadType.primary:
          case RoadType.motorway:
            factor = 10.0; // avoid busy paved roads on foot
            break;
          default:
            factor = 1.0;
        }
        break;
    }

    return distanceMeters * factor;
  }

  Map<String, dynamic> toJson() => {
        's': sourceId,
        't': targetId,
        'd': distanceMeters,
        'type': roadType.name,
        if (name != null) 'name': name,
        if (isOneWay) 'ow': true,
        if (geometry != null && geometry!.isNotEmpty)
          'geo': geometry!.map((p) => [p.latitude, p.longitude]).toList(),
      };

  factory RoutingEdge.fromJson(Map<String, dynamic> json) {
    RoadType rType = RoadType.unknown;
    final typeStr = json['type'] as String?;
    if (typeStr != null) {
      for (final val in RoadType.values) {
        if (val.name == typeStr) {
          rType = val;
          break;
        }
      }
    }

    List<LatLng>? geom;
    if (json['geo'] is List) {
      geom = (json['geo'] as List).map((pt) {
        final pair = pt as List;
        return LatLng((pair[0] as num).toDouble(), (pair[1] as num).toDouble());
      }).toList();
    }

    return RoutingEdge(
      sourceId: (json['s'] as num).toInt(),
      targetId: (json['t'] as num).toInt(),
      distanceMeters: (json['d'] as num).toDouble(),
      roadType: rType,
      name: json['name'] as String?,
      isOneWay: json['ow'] == true,
      geometry: geom,
    );
  }
}

/// Binary min-heap item for fast O(log N) A* open set
class _AStarHeapNode {
  final int nodeId;
  final double priority;

  const _AStarHeapNode(this.nodeId, this.priority);
}

class _AStarMinHeap {
  final List<_AStarHeapNode> _data = [];

  bool get isNotEmpty => _data.isNotEmpty;
  bool get isEmpty => _data.isEmpty;
  int get length => _data.length;

  void push(int nodeId, double priority) {
    _data.add(_AStarHeapNode(nodeId, priority));
    _siftUp(_data.length - 1);
  }

  _AStarHeapNode pop() {
    final top = _data.first;
    final last = _data.removeLast();
    if (_data.isNotEmpty) {
      _data[0] = last;
      _siftDown(0);
    }
    return top;
  }

  void _siftUp(int index) {
    while (index > 0) {
      final parent = (index - 1) >> 1;
      if (_data[index].priority < _data[parent].priority) {
        final tmp = _data[index];
        _data[index] = _data[parent];
        _data[parent] = tmp;
        index = parent;
      } else {
        break;
      }
    }
  }

  void _siftDown(int index) {
    final length = _data.length;
    while (true) {
      final left = (index << 1) + 1;
      final right = left + 1;
      int smallest = index;

      if (left < length && _data[left].priority < _data[smallest].priority) {
        smallest = left;
      }
      if (right < length && _data[right].priority < _data[smallest].priority) {
        smallest = right;
      }

      if (smallest != index) {
        final tmp = _data[index];
        _data[index] = _data[smallest];
        _data[smallest] = tmp;
        index = smallest;
      } else {
        break;
      }
    }
  }
}

/// A spatial road network graph for offline routing
class OfflineRoutingGraph {
  final Map<int, RoutingNode> nodes = {};
  final Map<int, List<RoutingEdge>> adjacency = {};
  static const Distance _distCalc = Distance();

  // Spatial grid index (0.01 deg ~ 1.1km buckets) for fast O(1) nearest-node snapping
  // Packed 64-bit integer key: (y.toUnsigned(32) << 32) | x.toUnsigned(32)
  final Map<int, List<int>> _spatialGrid = {};
  static const double _gridSize = 0.01;

  // Cached map of nodeId -> component size (number of connected nodes)
  Map<int, int>? _nodeComponentSizes;

  static int _gridKey(int x, int y) {
    return ((y + 100000) * 1000000) + (x + 100000);
  }

  void _ensureComponentSizes() {
    if (_nodeComponentSizes != null) return;
    final compSizes = <int, int>{};
    final visited = <int>{};

    for (final startId in nodes.keys) {
      if (visited.contains(startId)) continue;
      final componentNodes = <int>[];
      final queue = <int>[startId];
      visited.add(startId);

      while (queue.isNotEmpty) {
        final curr = queue.removeLast();
        componentNodes.add(curr);

        final neighbors = adjacency[curr];
        if (neighbors != null) {
          for (final edge in neighbors) {
            final next = edge.targetId;
            if (visited.add(next)) {
              queue.add(next);
            }
          }
        }
      }

      final size = componentNodes.length;
      for (final id in componentNodes) {
        compSizes[id] = size;
      }
    }

    _nodeComponentSizes = compSizes;
  }

  void addNode(RoutingNode node) {
    _nodeComponentSizes = null;
    nodes[node.id] = node;
    final x = (node.lon / _gridSize).floor();
    final y = (node.lat / _gridSize).floor();
    final key = _gridKey(x, y);
    _spatialGrid.putIfAbsent(key, () => []).add(node.id);
  }

  void addEdge(RoutingEdge edge) {
    _nodeComponentSizes = null;
    adjacency.putIfAbsent(edge.sourceId, () => []).add(edge);
    if (!edge.isOneWay) {
      // Add reverse edge
      final reverseGeom = edge.geometry != null ? List<LatLng>.from(edge.geometry!.reversed) : null;
      adjacency.putIfAbsent(edge.targetId, () => []).add(
            RoutingEdge(
              sourceId: edge.targetId,
              targetId: edge.sourceId,
              distanceMeters: edge.distanceMeters,
              roadType: edge.roadType,
              name: edge.name,
              isOneWay: false,
              geometry: reverseGeom,
            ),
          );
    }
  }

  /// Snaps a GPS point to the nearest road network node in the graph
  /// using bounded concentric ring expansion without full-graph scanning.
  ///
  /// If [minComponentSize] > 1, prefers nodes belonging to a connected
  /// road network of at least [minComponentSize] nodes to avoid snapping
  /// to isolated dead-end fragments (e.g. private driveways, cut footways).
  RoutingNode? findNearestNode(
    LatLng point, {
    double maxDistanceMeters = 5000,
    int minComponentSize = 50,
  }) {
    if (nodes.isEmpty) return null;

    if (minComponentSize > 1) {
      _ensureComponentSizes();
    }

    final startX = (point.longitude / _gridSize).floor();
    final startY = (point.latitude / _gridSize).floor();

    // 1 grid cell ~ 780m - 1110m. Calculate max ring search bounds.
    final maxRing = (maxDistanceMeters / 700.0).ceil();

    RoutingNode? bestConnectedNode;
    double bestConnectedDist = double.infinity;

    RoutingNode? bestAnyNode;
    double bestAnyDist = double.infinity;

    for (int ring = 0; ring <= maxRing; ring++) {
      for (int dx = -ring; dx <= ring; dx++) {
        for (int dy = -ring; dy <= ring; dy++) {
          if (ring > 0 && dx.abs() != ring && dy.abs() != ring) {
            continue; // interior already visited in previous rings
          }
          final key = _gridKey(startX + dx, startY + dy);
          final nodeIds = _spatialGrid[key];
          if (nodeIds != null) {
            for (final id in nodeIds) {
              final node = nodes[id];
              if (node != null) {
                final d = _distCalc.as(LengthUnit.Meter, point, node.toLatLng);
                if (d < bestAnyDist) {
                  bestAnyDist = d;
                  bestAnyNode = node;
                }

                if (minComponentSize > 1) {
                  final compSize = _nodeComponentSizes?[id] ?? 1;
                  if (compSize >= minComponentSize && d < bestConnectedDist) {
                    bestConnectedDist = d;
                    bestConnectedNode = node;
                  }
                }
              }
            }
          }
        }
      }

      // If we found a well-connected node and its distance is within the ring boundary, stop early
      if (bestConnectedNode != null && bestConnectedDist <= (ring * 700.0)) {
        break;
      }
      if (minComponentSize <= 1 && bestAnyNode != null && bestAnyDist <= (ring * 700.0)) {
        break;
      }
    }

    if (bestConnectedNode != null && bestConnectedDist <= maxDistanceMeters) {
      return bestConnectedNode;
    }

    if (bestAnyNode != null && bestAnyDist <= maxDistanceMeters) {
      return bestAnyNode;
    }

    return null;
  }

  /// Finds the optimal path between startNodeId and targetNodeId using fast binary-heap A*
  List<RoutingEdge>? findPathAStar({
    required int startNodeId,
    required int targetNodeId,
    required OutdoorRoutingProfile profile,
    int? maxIterations,
  }) {
    if (!nodes.containsKey(startNodeId) || !nodes.containsKey(targetNodeId)) {
      return null;
    }

    if (startNodeId == targetNodeId) {
      return [];
    }

    final limit = maxIterations ?? math.max(200000, nodes.length * 4);
    final targetNode = nodes[targetNodeId]!;
    final heap = _AStarMinHeap();
    final cameFromEdge = <int, RoutingEdge>{};
    final gScore = <int, double>{startNodeId: 0.0};
    final closedSet = <int>{};

    final h0 = _heuristic(nodes[startNodeId]!, targetNode);
    heap.push(startNodeId, h0);

    int iterations = 0;
    while (heap.isNotEmpty && iterations < limit) {
      iterations++;
      final top = heap.pop();
      final current = top.nodeId;

      if (current == targetNodeId) {
        // Reconstruct path
        final path = <RoutingEdge>[];
        int currId = targetNodeId;
        while (cameFromEdge.containsKey(currId)) {
          final edge = cameFromEdge[currId]!;
          path.add(edge);
          currId = edge.sourceId;
        }
        return path.reversed.toList();
      }

      if (closedSet.contains(current)) continue;
      closedSet.add(current);

      final currentG = gScore[current] ?? double.infinity;
      final neighbors = adjacency[current];
      if (neighbors == null) continue;

      for (final edge in neighbors) {
        final neighbor = edge.targetId;
        if (closedSet.contains(neighbor)) continue;

        final tentativeG = currentG + edge.computeCost(profile);

        if (tentativeG < (gScore[neighbor] ?? double.infinity)) {
          cameFromEdge[neighbor] = edge;
          gScore[neighbor] = tentativeG;
          final neighborNode = nodes[neighbor];
          if (neighborNode != null) {
            final f = tentativeG + _heuristic(neighborNode, targetNode);
            heap.push(neighbor, f);
          }
        }
      }
    }

    return null; // No path found within iteration limit
  }

  double _heuristic(RoutingNode a, RoutingNode b) {
    // Admissible Euclidean/Haversine distance in meters
    return _distCalc.as(LengthUnit.Meter, a.toLatLng, b.toLatLng);
  }

  /// Serializes graph to high-performance compact binary format
  Uint8List toBinaryBytes() {
    final builder = BytesBuilder(copy: false);

    // Header: 14 bytes
    // Magic: 'TPRG' (0x54, 0x50, 0x52, 0x47)
    // Version: uint16 = 2
    // nodeCount: uint32
    // edgeCount: uint32
    final headerData = ByteData(14);
    headerData.setUint8(0, 0x54);
    headerData.setUint8(1, 0x50);
    headerData.setUint8(2, 0x52);
    headerData.setUint8(3, 0x47);
    headerData.setUint16(4, 2, Endian.little);
    headerData.setUint32(6, nodes.length, Endian.little);

    // Collect unique edges (deduplicated bidirectional representation)
    final uniqueEdges = <RoutingEdge>[];
    final visitedEdges = <String>{};
    for (final edges in adjacency.values) {
      for (final edge in edges) {
        final key = edge.isOneWay
            ? '${edge.sourceId}->${edge.targetId}'
            : '${math.min(edge.sourceId, edge.targetId)}<->${math.max(edge.sourceId, edge.targetId)}';
        if (!visitedEdges.contains(key)) {
          visitedEdges.add(key);
          uniqueEdges.add(edge);
        }
      }
    }

    headerData.setUint32(10, uniqueEdges.length, Endian.little);
    builder.add(headerData.buffer.asUint8List());

    // Write nodes: 24 bytes per node
    final nodesBytes = ByteData(nodes.length * 24);
    int nodeOffset = 0;
    for (final node in nodes.values) {
      nodesBytes.setInt32(nodeOffset, node.id, Endian.little);
      nodesBytes.setFloat64(nodeOffset + 4, node.lat, Endian.little);
      nodesBytes.setFloat64(nodeOffset + 12, node.lon, Endian.little);
      nodesBytes.setFloat32(nodeOffset + 20, node.elevationM ?? double.nan, Endian.little);
      nodeOffset += 24;
    }
    builder.add(nodesBytes.buffer.asUint8List());

    // Write edges
    for (final edge in uniqueEdges) {
      final nameBytes = edge.name != null ? utf8.encode(edge.name!) : null;
      final geom = edge.geometry;
      final hasName = nameBytes != null && nameBytes.isNotEmpty;
      final hasGeom = geom != null && geom.isNotEmpty;

      int flags = 0;
      if (edge.isOneWay) flags |= 1;
      if (hasName) flags |= 2;
      if (hasGeom) flags |= 4;

      final fixedEdge = ByteData(14);
      fixedEdge.setInt32(0, edge.sourceId, Endian.little);
      fixedEdge.setInt32(4, edge.targetId, Endian.little);
      fixedEdge.setFloat32(8, edge.distanceMeters, Endian.little);
      fixedEdge.setUint8(12, edge.roadType.index);
      fixedEdge.setUint8(13, flags);
      builder.add(fixedEdge.buffer.asUint8List());

      if (hasName) {
        final nameLenData = ByteData(2);
        nameLenData.setUint16(0, nameBytes.length, Endian.little);
        builder.add(nameLenData.buffer.asUint8List());
        builder.add(nameBytes);
      }

      if (hasGeom) {
        final geomHeader = ByteData(2);
        geomHeader.setUint16(0, geom.length, Endian.little);
        builder.add(geomHeader.buffer.asUint8List());

        final geomPoints = ByteData(geom.length * 16);
        int pOffset = 0;
        for (final pt in geom) {
          geomPoints.setFloat64(pOffset, pt.latitude, Endian.little);
          geomPoints.setFloat64(pOffset + 8, pt.longitude, Endian.little);
          pOffset += 16;
        }
        builder.add(geomPoints.buffer.asUint8List());
      }
    }

    return builder.takeBytes();
  }

  /// Deserializes graph from binary bytes
  static OfflineRoutingGraph fromBinaryBytes(Uint8List bytes) {
    final graph = OfflineRoutingGraph();
    final byteData = ByteData.sublistView(bytes);

    if (bytes.length < 14) {
      throw const FormatException('Corrupt binary routing graph: file too short');
    }

    // Verify magic 'TPRG'
    if (byteData.getUint8(0) != 0x54 ||
        byteData.getUint8(1) != 0x50 ||
        byteData.getUint8(2) != 0x52 ||
        byteData.getUint8(3) != 0x47) {
      throw const FormatException('Invalid magic header for binary routing graph');
    }

    final version = byteData.getUint16(4, Endian.little);
    if (version != 2) {
      throw FormatException('Unsupported binary routing graph version: $version');
    }

    final nodeCount = byteData.getUint32(6, Endian.little);
    final edgeCount = byteData.getUint32(10, Endian.little);

    int offset = 14;

    // Read nodes
    for (int i = 0; i < nodeCount; i++) {
      final id = byteData.getInt32(offset, Endian.little);
      final lat = byteData.getFloat64(offset + 4, Endian.little);
      final lon = byteData.getFloat64(offset + 12, Endian.little);
      final rawEle = byteData.getFloat32(offset + 20, Endian.little);
      final ele = rawEle.isNaN ? null : rawEle.toDouble();
      offset += 24;

      graph.addNode(RoutingNode(id: id, lat: lat, lon: lon, elevationM: ele));
    }

    // Read edges
    for (int i = 0; i < edgeCount; i++) {
      final sourceId = byteData.getInt32(offset, Endian.little);
      final targetId = byteData.getInt32(offset + 4, Endian.little);
      final distanceMeters = byteData.getFloat32(offset + 8, Endian.little);
      final roadTypeIndex = byteData.getUint8(offset + 12);
      final flags = byteData.getUint8(offset + 13);
      offset += 14;

      final isOneWay = (flags & 1) != 0;
      final hasName = (flags & 2) != 0;
      final hasGeom = (flags & 4) != 0;

      String? name;
      if (hasName) {
        final nameLen = byteData.getUint16(offset, Endian.little);
        offset += 2;
        name = utf8.decode(bytes.sublist(offset, offset + nameLen));
        offset += nameLen;
      }

      List<LatLng>? geometry;
      if (hasGeom) {
        final pointCount = byteData.getUint16(offset, Endian.little);
        offset += 2;
        geometry = <LatLng>[];
        for (int p = 0; p < pointCount; p++) {
          final pLat = byteData.getFloat64(offset, Endian.little);
          final pLon = byteData.getFloat64(offset + 8, Endian.little);
          offset += 16;
          geometry.add(LatLng(pLat, pLon));
        }
      }

      final roadType = (roadTypeIndex < RoadType.values.length)
          ? RoadType.values[roadTypeIndex]
          : RoadType.unknown;

      graph.addEdge(RoutingEdge(
        sourceId: sourceId,
        targetId: targetId,
        distanceMeters: distanceMeters.toDouble(),
        roadType: roadType,
        name: name,
        isOneWay: isOneWay,
        geometry: geometry,
      ));
    }

    return graph;
  }

  /// Loads an [OfflineRoutingGraph] from disk inside a background isolate.
  /// Automatically detects and supports binary or legacy JSON formats.
  static Future<OfflineRoutingGraph> loadFromFile(File file) async {
    final path = file.path;
    return await Isolate.run(() => _loadFromFileSync(path));
  }

  static OfflineRoutingGraph _loadFromFileSync(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      throw FileSystemException('Routing graph file does not exist', path);
    }

    final bytes = file.readAsBytesSync();
    if (bytes.isEmpty) {
      throw FormatException('Routing graph file is empty: $path');
    }

    // Legacy JSON detection: starts with '{' (0x7B)
    if (bytes[0] == 0x7B) {
      final jsonStr = utf8.decode(bytes);
      return OfflineRoutingGraph.fromJsonString(jsonStr);
    }

    // Binary format loader
    return OfflineRoutingGraph.fromBinaryBytes(bytes);
  }

  /// Serializes graph to compact JSON (legacy format)
  String toJsonString() {
    final data = {
      'nodes': nodes.values.map((n) => n.toJson()).toList(),
      'edges': <Map<String, dynamic>>[],
    };

    final edgesList = data['edges'] as List<Map<String, dynamic>>;
    final visitedEdges = <String>{};

    for (final edges in adjacency.values) {
      for (final edge in edges) {
        final key = edge.isOneWay
            ? '${edge.sourceId}->${edge.targetId}'
            : '${math.min(edge.sourceId, edge.targetId)}<->${math.max(edge.sourceId, edge.targetId)}';
        if (!visitedEdges.contains(key)) {
          visitedEdges.add(key);
          edgesList.add(edge.toJson());
        }
      }
    }

    return jsonEncode(data);
  }

  /// Deserializes graph from JSON string (legacy format)
  static OfflineRoutingGraph fromJsonString(String jsonString) {
    final graph = OfflineRoutingGraph();
    final data = jsonDecode(jsonString) as Map<String, dynamic>;

    if (data['nodes'] is List) {
      for (final item in data['nodes'] as List) {
        graph.addNode(RoutingNode.fromJson(item as Map<String, dynamic>));
      }
    }

    if (data['edges'] is List) {
      for (final item in data['edges'] as List) {
        graph.addEdge(RoutingEdge.fromJson(item as Map<String, dynamic>));
      }
    }

    return graph;
  }
}
