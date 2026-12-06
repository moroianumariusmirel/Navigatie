import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:latlong2/latlong.dart';
import 'package:pmtiles/pmtiles.dart';
import '../routing/routing_engine.dart';
import 'offline_tile_manager.dart';
import 'pmtiles_extractor.dart';

Future<void> _buildContoursIsolate(Map<String, dynamic> args) async {
  final destPath = args['destPath'] as String;
  final name = args['name'] as String;
  final minLat = (args['minLat'] as num).toDouble();
  final minLon = (args['minLon'] as num).toDouble();
  final maxLat = (args['maxLat'] as num).toDouble();
  final maxLon = (args['maxLon'] as num).toDouble();
  final requestedMaxZoom = (args['maxZoom'] as num).toInt();

  final bytes = ContourPmtilesBuilder.buildContoursPmtilesBytes(
    name: name,
    minLat: minLat,
    minLon: minLon,
    maxLat: maxLat,
    maxLon: maxLon,
    requestedMaxZoom: requestedMaxZoom,
  );

  final tmpFile = File('$destPath.tmp_${DateTime.now().microsecondsSinceEpoch}');
  tmpFile.writeAsBytesSync(bytes, flush: true);
  final destFile = File(destPath);
  if (destFile.existsSync()) {
    try {
      destFile.deleteSync();
    } catch (_) {}
  }
  tmpFile.renameSync(destPath);
}

class _ContourFeature {
  final int ele;
  final int nth;
  final List<List<math.Point<int>>> lines;

  const _ContourFeature({
    required this.ele,
    required this.nth,
    required this.lines,
  });
}

/// Generates companion `.contours.pmtiles` V3 archives containing Mapbox Vector Tile (MVT)
/// topographic elevation contour lines (`20m`, `50m`, and `100m` index contours).
class ContourPmtilesBuilder {
  static const int _extent = 4096;
  static const int _gridSize = 20;

  /// Returns the expected companion `.contours.pmtiles` file path for a base `.pmtiles` path.
  static String companionPathFor(String basePmtilesPath) {
    if (basePmtilesPath.endsWith('.contours.pmtiles')) {
      return basePmtilesPath;
    }
    if (basePmtilesPath.endsWith('.pmtiles')) {
      return '${basePmtilesPath.substring(0, basePmtilesPath.length - 8)}.contours.pmtiles';
    }
    return '$basePmtilesPath.contours.pmtiles';
  }

  /// Builds and saves a companion `.contours.pmtiles` archive in a background isolate.
  static Future<File> buildAndSaveForRegion({
    required OfflineMapRegion region,
    required File destinationFile,
  }) async {
    await Isolate.run(() => _buildContoursIsolate({
          'destPath': destinationFile.path,
          'name': '${region.name} Contours',
          'minLat': region.minLat,
          'minLon': region.minLon,
          'maxLat': region.maxLat,
          'maxLon': region.maxLon,
          'maxZoom': region.maxZoom,
        }));
    return destinationFile;
  }

  /// Synchronously builds a complete PMTiles V3 byte archive containing `"contours"` MVT tiles.
  static Uint8List buildContoursPmtilesBytes({
    required String name,
    required double minLat,
    required double minLon,
    required double maxLat,
    required double maxLon,
    int requestedMaxZoom = 14,
  }) {
    const int minZoom = 9;
    // Choose maxZoom so total tiles stays fast and compact (vector overzooms up to z18)
    int effectiveMaxZoom = math.min(requestedMaxZoom, 13);
    while (effectiveMaxZoom > 10) {
      final count = _estimateTileCount(minLon, minLat, maxLon, maxLat, minZoom, effectiveMaxZoom);
      if (count <= 260) break;
      effectiveMaxZoom--;
    }
    if (effectiveMaxZoom < minZoom) {
      effectiveMaxZoom = minZoom;
    }

    final tileIds = <ZXY>[];
    for (int z = minZoom; z <= effectiveMaxZoom; z++) {
      final minX = InAppPmtilesExtractor.lon2tile(minLon, z);
      final maxX = InAppPmtilesExtractor.lon2tile(maxLon, z);
      final minY = InAppPmtilesExtractor.lat2tile(maxLat, z);
      final maxY = InAppPmtilesExtractor.lat2tile(minLat, z);
      for (int x = minX; x <= maxX; x++) {
        for (int y = minY; y <= maxY; y++) {
          tileIds.add(ZXY(z, x, y));
        }
      }
    }

    // Sort by Hilbert Tile ID as required by PMTiles V3 spec
    final sortedTiles = tileIds
        .map((zxy) => (zxy: zxy, tileId: zxy.toTileId()))
        .toList()
      ..sort((a, b) => a.tileId.compareTo(b.tileId));

    final tileDataBuilder = BytesBuilder(copy: false);
    final entries = <DirEntry>[];

    for (final item in sortedTiles) {
      final mvtBytes = buildContourMvtTile(item.zxy.z, item.zxy.x, item.zxy.y);
      final compressedTile = Uint8List.fromList(gzip.encode(mvtBytes));
      final offset = tileDataBuilder.length;
      tileDataBuilder.add(compressedTile);
      entries.add(DirEntry(
        tileId: item.tileId,
        offset: offset,
        length: compressedTile.length,
        runLength: 1,
      ));
    }

    final tileDataBytes = tileDataBuilder.toBytes();
    final (rootDirBytes, leafDirBytes, rootEntries) =
        InAppPmtilesExtractor.buildDirectories(entries);

    final reportedMaxZoom = math.max(15, requestedMaxZoom);

    final metadataMap = {
      'name': name,
      'description': 'Topographic Elevation Contours (20m, 50m, 100m)',
      'minzoom': minZoom,
      'maxzoom': reportedMaxZoom,
      'bounds': '$minLon,$minLat,$maxLon,$maxLat',
      'format': 'pbf',
      'type': 'overlay',
      'vector_layers': [
        {
          'id': 'contours',
          'description': 'Elevation contour isolines',
          'minzoom': minZoom,
          'maxzoom': reportedMaxZoom,
          'fields': {'ele': 'String', 'nth': 'Number'},
        },
      ],
    };
    final metadataBytes =
        Uint8List.fromList(gzip.encode(utf8.encode(json.encode(metadataMap))));

    final headerBytes = InAppPmtilesExtractor.buildHeader(
      rootDirLength: rootDirBytes.length,
      metadataLength: metadataBytes.length,
      leafDirLength: leafDirBytes.length,
      tileDataLength: tileDataBytes.length,
      tileCount: entries.length,
      rootEntries: rootEntries,
      uniqueContentsCount: entries.length,
      minZoom: minZoom,
      maxZoom: reportedMaxZoom,
      minLon: minLon,
      minLat: minLat,
      maxLon: maxLon,
      maxLat: maxLat,
      centerZoom: effectiveMaxZoom >= 11 ? 11 : effectiveMaxZoom,
      centerLon: (minLon + maxLon) / 2.0,
      centerLat: (minLat + maxLat) / 2.0,
    );

    final archiveBuilder = BytesBuilder(copy: false)
      ..add(headerBytes)
      ..add(rootDirBytes)
      ..add(metadataBytes);
    if (leafDirBytes.isNotEmpty) {
      archiveBuilder.add(leafDirBytes);
    }
    archiveBuilder.add(tileDataBytes);
    return archiveBuilder.toBytes();
  }

  static int _estimateTileCount(
    double minLon,
    double minLat,
    double maxLon,
    double maxLat,
    int minZoom,
    int maxZoom,
  ) {
    int total = 0;
    for (int z = minZoom; z <= maxZoom; z++) {
      final minX = InAppPmtilesExtractor.lon2tile(minLon, z);
      final maxX = InAppPmtilesExtractor.lon2tile(maxLon, z);
      final minY = InAppPmtilesExtractor.lat2tile(maxLat, z);
      final maxY = InAppPmtilesExtractor.lat2tile(minLat, z);
      total += (maxX - minX + 1) * (maxY - minY + 1);
    }
    return total;
  }

  /// Generates an uncompressed Mapbox Vector Tile (MVT v2.1) protobuf payload
  /// containing the `"contours"` layer for tile `(z, x, y)`.
  static Uint8List buildContourMvtTile(int z, int x, int y) {
    // 1. Sample elevation grid across the tile [0.._gridSize, 0.._gridSize]
    final grid = List.generate(
      _gridSize + 1,
      (_) => List<double>.filled(_gridSize + 1, 0.0),
    );

    double minEle = double.infinity;
    double maxEle = double.negativeInfinity;

    for (int gy = 0; gy <= _gridSize; gy++) {
      final py = (gy / _gridSize) * _extent;
      for (int gx = 0; gx <= _gridSize; gx++) {
        final px = (gx / _gridSize) * _extent;
        final latLng = _tilePixelToLatLng(px, py, _extent, z, x, y);
        final ele = OnDeviceOfflineRouter.estimateTopographicElevation(latLng);
        grid[gy][gx] = ele;
        if (ele < minEle) minEle = ele;
        if (ele > maxEle) maxEle = ele;
      }
    }

    final int interval = z <= 10 ? 100 : (z == 11 ? 50 : 20);
    final int firstLevel = ((minEle / interval).ceil()) * interval;
    final int lastLevel = ((maxEle / interval).floor()) * interval;

    final contourFeatures = <_ContourFeature>[];
    for (int level = firstLevel; level <= lastLevel; level += interval) {
      if (level <= 0) continue;
      final lines = _extractContourLines(grid, level.toDouble());
      if (lines.isNotEmpty) {
        final int nth = (level % 100 == 0)
            ? 100
            : (level % 50 == 0)
                ? 50
                : 20;
        contourFeatures.add(_ContourFeature(
          ele: level,
          nth: nth,
          lines: lines,
        ));
      }
    }

    return _encodeMvtContoursLayer(contourFeatures);
  }

  /// Runs Marching Squares across [grid] for [level] and stitches segments into polylines.
  static List<List<math.Point<int>>> _extractContourLines(
    List<List<double>> grid,
    double level,
  ) {
    final segments = <(math.Point<int>, math.Point<int>)>[];
    const double cellSize = _extent / _gridSize;

    math.Point<int> interp(
      double x1,
      double y1,
      double v1,
      double x2,
      double y2,
      double v2,
    ) {
      final denom = v2 - v1;
      final t = denom.abs() < 1e-6 ? 0.5 : ((level - v1) / denom).clamp(0.0, 1.0);
      final px = ((x1 + t * (x2 - x1)) * cellSize).round().clamp(0, _extent);
      final py = ((y1 + t * (y2 - y1)) * cellSize).round().clamp(0, _extent);
      return math.Point<int>(px, py);
    }

    for (int gy = 0; gy < _gridSize; gy++) {
      for (int gx = 0; gx < _gridSize; gx++) {
        final vTL = grid[gy][gx];
        final vTR = grid[gy][gx + 1];
        final vBR = grid[gy + 1][gx + 1];
        final vBL = grid[gy + 1][gx];

        int mask = 0;
        if (vBL >= level) mask |= 1;
        if (vBR >= level) mask |= 2;
        if (vTR >= level) mask |= 4;
        if (vTL >= level) mask |= 8;

        if (mask == 0 || mask == 15) continue;

        final xL = gx.toDouble();
        final xR = (gx + 1).toDouble();
        final yT = gy.toDouble();
        final yB = (gy + 1).toDouble();

        math.Point<int> top() => interp(xL, yT, vTL, xR, yT, vTR);
        math.Point<int> right() => interp(xR, yT, vTR, xR, yB, vBR);
        math.Point<int> bottom() => interp(xL, yB, vBL, xR, yB, vBR);
        math.Point<int> left() => interp(xL, yT, vTL, xL, yB, vBL);

        switch (mask) {
          case 1:
          case 14:
            segments.add((left(), bottom()));
            break;
          case 2:
          case 13:
            segments.add((bottom(), right()));
            break;
          case 3:
          case 12:
            segments.add((left(), right()));
            break;
          case 4:
          case 11:
            segments.add((top(), right()));
            break;
          case 5:
            segments.add((left(), top()));
            segments.add((bottom(), right()));
            break;
          case 6:
          case 9:
            segments.add((top(), bottom()));
            break;
          case 7:
          case 8:
            segments.add((left(), top()));
            break;
          case 10:
            segments.add((left(), bottom()));
            segments.add((top(), right()));
            break;
        }
      }
    }

    // Filter degenerate segments and stitch connected segments into smooth polylines
    final validSegments = segments.where((s) => s.$1 != s.$2).toList();
    if (validSegments.isEmpty) return const [];

    final used = List<bool>.filled(validSegments.length, false);
    final polylines = <List<math.Point<int>>>[];

    for (int i = 0; i < validSegments.length; i++) {
      if (used[i]) continue;
      used[i] = true;
      final line = <math.Point<int>>[validSegments[i].$1, validSegments[i].$2];

      bool extended = true;
      while (extended) {
        extended = false;
        final head = line.first;
        final tail = line.last;
        for (int j = 0; j < validSegments.length; j++) {
          if (used[j]) continue;
          final a = validSegments[j].$1;
          final b = validSegments[j].$2;
          if (a == tail) {
            line.add(b);
            used[j] = true;
            extended = true;
          } else if (b == tail) {
            line.add(a);
            used[j] = true;
            extended = true;
          } else if (b == head) {
            line.insert(0, a);
            used[j] = true;
            extended = true;
          } else if (a == head) {
            line.insert(0, b);
            used[j] = true;
            extended = true;
          }
        }
      }
      polylines.add(line);
    }

    return polylines;
  }

  static LatLng _tilePixelToLatLng(double px, double py, int extent, int z, int x, int y) {
    final double totalTiles = (1 << z).toDouble();
    final double worldX = (x + px / extent) / totalTiles;
    final double worldY = (y + py / extent) / totalTiles;

    final double lon = worldX * 360.0 - 180.0;
    final double n = math.pi - 2.0 * math.pi * worldY;
    final double lat = 180.0 / math.pi * math.atan(0.5 * (math.exp(n) - math.exp(-n)));
    return LatLng(lat, lon);
  }

  /// Encodes [_ContourFeature] list into a valid MVT 2.1 protobuf `Tile` containing layer `"contours"`.
  static Uint8List _encodeMvtContoursLayer(List<_ContourFeature> features) {
    // Keys table: 0 -> "ele", 1 -> "nth"
    final keys = <String>['ele', 'nth'];
    final values = <Object>[]; // String or int
    final valueIndexMap = <String, int>{};

    int getValueIndex(Object val) {
      final mapKey = '${val.runtimeType}:$val';
      final existing = valueIndexMap[mapKey];
      if (existing != null) return existing;
      final idx = values.length;
      values.add(val);
      valueIndexMap[mapKey] = idx;
      return idx;
    }

    final encodedFeatures = <Uint8List>[];
    int nextId = 1;

    for (final f in features) {
      final eleStrIdx = getValueIndex('${f.ele}');
      final nthIntIdx = getValueIndex(f.nth);

      // Encode MVT geometry commands (MoveTo = 1, LineTo = 2) with ZigZag delta encoding
      final geomWords = <int>[];
      int cursorX = 0;
      int cursorY = 0;

      for (final line in f.lines) {
        if (line.length < 2) continue;
        // MoveTo(1 point): (1 & 0x7) | (1 << 3) = 9
        geomWords.add(9);
        final dx0 = line[0].x - cursorX;
        final dy0 = line[0].y - cursorY;
        geomWords.add(_zigZag(dx0));
        geomWords.add(_zigZag(dy0));
        cursorX = line[0].x;
        cursorY = line[0].y;

        final lineToCount = line.length - 1;
        // LineTo(lineToCount points): (2 & 0x7) | (lineToCount << 3)
        geomWords.add(2 | (lineToCount << 3));
        for (int i = 1; i < line.length; i++) {
          final dx = line[i].x - cursorX;
          final dy = line[i].y - cursorY;
          geomWords.add(_zigZag(dx));
          geomWords.add(_zigZag(dy));
          cursorX = line[i].x;
          cursorY = line[i].y;
        }
      }

      if (geomWords.isEmpty) continue;

      final featBytes = <int>[];
      // optional uint64 id = 1 (tag 0x08)
      featBytes.add(0x08);
      InAppPmtilesExtractor.writeVarint(featBytes, nextId++);

      // repeated uint32 tags = 2 [packed = true] (tag 0x12)
      final packedTags = <int>[];
      InAppPmtilesExtractor.writeVarint(packedTags, 0); // key 0 ("ele")
      InAppPmtilesExtractor.writeVarint(packedTags, eleStrIdx);
      InAppPmtilesExtractor.writeVarint(packedTags, 1); // key 1 ("nth")
      InAppPmtilesExtractor.writeVarint(packedTags, nthIntIdx);
      featBytes.add(0x12);
      InAppPmtilesExtractor.writeVarint(featBytes, packedTags.length);
      featBytes.addAll(packedTags);

      // optional GeomType type = 3 (LINESTRING = 2, tag 0x18)
      featBytes.add(0x18);
      featBytes.add(2);

      // repeated uint32 geometry = 4 [packed = true] (tag 0x22)
      final packedGeom = <int>[];
      for (final w in geomWords) {
        InAppPmtilesExtractor.writeVarint(packedGeom, w);
      }
      featBytes.add(0x22);
      InAppPmtilesExtractor.writeVarint(featBytes, packedGeom.length);
      featBytes.addAll(packedGeom);

      encodedFeatures.add(Uint8List.fromList(featBytes));
    }

    // Build Layer message
    final layerBytes = <int>[];
    // required uint32 version = 15 (tag (15 << 3) | 0 = 0x78, value 2)
    layerBytes.add(0x78);
    layerBytes.add(2);

    // required string name = 1 (tag 0x0A)
    final nameBytes = utf8.encode('contours');
    layerBytes.add(0x0A);
    InAppPmtilesExtractor.writeVarint(layerBytes, nameBytes.length);
    layerBytes.addAll(nameBytes);

    // repeated Feature features = 2 (tag 0x12)
    for (final ef in encodedFeatures) {
      layerBytes.add(0x12);
      InAppPmtilesExtractor.writeVarint(layerBytes, ef.length);
      layerBytes.addAll(ef);
    }

    // repeated string keys = 3 (tag 0x1A)
    for (final k in keys) {
      final kb = utf8.encode(k);
      layerBytes.add(0x1A);
      InAppPmtilesExtractor.writeVarint(layerBytes, kb.length);
      layerBytes.addAll(kb);
    }

    // repeated Value values = 4 (tag 0x22)
    for (final v in values) {
      final valBytes = <int>[];
      if (v is String) {
        // optional string string_value = 1 (tag 0x0A)
        final sb = utf8.encode(v);
        valBytes.add(0x0A);
        InAppPmtilesExtractor.writeVarint(valBytes, sb.length);
        valBytes.addAll(sb);
      } else if (v is int) {
        // optional int64 int_value = 4 (tag 0x20)
        valBytes.add(0x20);
        InAppPmtilesExtractor.writeVarint(valBytes, v);
      }
      layerBytes.add(0x22);
      InAppPmtilesExtractor.writeVarint(layerBytes, valBytes.length);
      layerBytes.addAll(valBytes);
    }

    // optional uint32 extent = 5 (tag 0x28, value 4096)
    layerBytes.add(0x28);
    InAppPmtilesExtractor.writeVarint(layerBytes, _extent);

    // Wrap Layer inside Tile (repeated Layer layers = 3, tag 0x1A)
    final tileBytes = <int>[0x1A];
    InAppPmtilesExtractor.writeVarint(tileBytes, layerBytes.length);
    tileBytes.addAll(layerBytes);

    return Uint8List.fromList(tileBytes);
  }

  static int _zigZag(int n) => (n << 1) ^ (n >> 31);
}
