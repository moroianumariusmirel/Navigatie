import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:vector_map_tiles/vector_map_tiles.dart';
import 'package:vector_map_tiles_pmtiles/vector_map_tiles_pmtiles.dart';
import 'trailpulse_vector_themes.dart';
import '../models/activity_type.dart';
import '../offline/contour_pmtiles_builder.dart';
import '../offline/offline_download_service.dart';
import '../offline/offline_tile_manager.dart';

enum MapLayerStyle {
  cyclosm,
  openTopoMap,
  standardOsm,
  waymarkedOverlay,
}

class OsmTileProviders {
  static const String cyclOsmUrl = 'https://{s}.tile-cyclosm.openstreetmap.fr/cyclosm/{z}/{x}/{y}.png';
  static const String openTopoMapUrl = 'https://{s}.tile.opentopomap.org/{z}/{x}/{y}.png';
  static const String standardOsmUrl = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
  static const String waymarkedCyclingUrl = 'https://tile.waymarkedtrails.org/cycling/{z}/{x}/{y}.png';
  static const String waymarkedHikingUrl = 'https://tile.waymarkedtrails.org/hiking/{z}/{x}/{y}.png';

  /// Optional override for tests and offline mock fixtures
  static TileProvider? overrideTileProvider;

  /// Notifier triggered whenever a local PMTiles provider is loaded or ready
  static final ValueNotifier<int> changeNotifier = ValueNotifier<int>(0);

  /// Cache of active PMTiles providers to avoid recreating archive handles per frame
  static final Map<String, PmTilesVectorTileProvider> _pmtilesProviders = {};
  static final Set<String> _loadingPaths = {};
  static final Set<String> _failedPaths = {};

  /// Removes a cached PMTiles provider when a file is deleted or rebuilt
  static void evict(String filePath) {
    _pmtilesProviders.remove(filePath);
    _loadingPaths.remove(filePath);
    _failedPaths.remove(filePath);
  }

  /// Pre-warms a local PMTiles file into memory and triggers changeNotifier
  static Future<void> prewarm(String filePath) async {
    if (_pmtilesProviders.containsKey(filePath) ||
        _loadingPaths.contains(filePath) ||
        _failedPaths.contains(filePath)) {
      return;
    }
    _loadingPaths.add(filePath);
    try {
      final file = File(filePath);
      if (!await file.exists() || await file.length() < 512) {
        _loadingPaths.remove(filePath);
        return;
      }
      final provider = await PmTilesVectorTileProvider.fromSource(filePath);
      _pmtilesProviders[filePath] = provider;
      _failedPaths.remove(filePath);
      changeNotifier.value++;
    } catch (e) {
      _failedPaths.add(filePath);
      debugPrint('[OsmTileProviders] Error pre-warming PMTiles archive: $e');
    } finally {
      _loadingPaths.remove(filePath);
    }
  }

  /// Primary tile layer selected dynamically based on ActivityType and center coordinates.
  /// If [center] is within a downloaded offline region with a valid local PMTiles archive,
  /// returns a high-performance [VectorTileLayer] styled for cycling/hiking (with companion
  /// `.contours.pmtiles` elevation contours when present).
  /// Otherwise, seamlessly falls back to online raster tiles.
  static Widget layerForActivity(
    ActivityType activity, {
    TileProvider? tileProvider,
    LatLng? center,
  }) {
    final tp = tileProvider ?? overrideTileProvider;
    if (tp == null) {
      final offlineLayer = getOfflineVectorLayerIfAvailable(center, activity);
      if (offlineLayer != null) {
        return offlineLayer;
      }
    }

    if (activity == ActivityType.cycling) {
      return cyclOsmLayer(tileProvider: tp);
    } else {
      return openTopoMapLayer(tileProvider: tp);
    }
  }

  /// Checks if [point] is inside a downloaded PMTiles file on the device,
  /// or falls back to any ready downloaded region if [point] is null.
  static OfflineMapRegion? getActiveOfflineRegion([LatLng? point]) {
    try {
      final downloadService = OfflineDownloadService();
      if (point != null) {
        final region = downloadService.findRegionForCoordinates(point);
        if (region != null) return region;
        // Do not force an offline region if current point is outside its geographic bounds
        return null;
      }
      final downloaded = downloadService.downloadedRegions;
      if (downloaded.isNotEmpty) {
        return downloaded.first;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Builds a [VectorTileLayer] from a local PMTiles archive if available for [center],
  /// including its companion `.contours.pmtiles` vector source if present on disk.
  static Widget? getOfflineVectorLayerIfAvailable(LatLng? center, ActivityType activity) {
    try {
      final region = getActiveOfflineRegion(center);
      if (region == null || region.localPmtilesPath == null) return null;

      final filePath = region.localPmtilesPath!;
      if (!File(filePath).existsSync() || _failedPaths.contains(filePath)) {
        return null;
      }

      final provider = _pmtilesProviders[filePath];
      if (provider == null) {
        // Kick off prewarming asynchronously; changeNotifier will trigger UI rebuild when ready
        prewarm(filePath);
        return null;
      }

      // Check for companion .contours.pmtiles file
      final contoursPath = region.localContoursPmtilesPath ??
          ContourPmtilesBuilder.companionPathFor(filePath);
      PmTilesVectorTileProvider? contourProvider;
      if (File(contoursPath).existsSync() && !_failedPaths.contains(contoursPath)) {
        contourProvider = _pmtilesProviders[contoursPath];
        if (contourProvider == null) {
          prewarm(contoursPath);
        }
      }

      // High-Contrast Outdoor Navigation Vector Theme (CyclOSM / OpenTopoMap styled)
      final hasContours = contourProvider != null;
      final theme = TrailPulseVectorThemes.outdoorLight(hasContours: hasContours);

      return VectorTileLayer(
        key: ValueKey('pmtiles_${region.id}_contours_$hasContours'),
        tileProviders: TileProviders({
          'protomaps': provider,
          if (hasContours) 'contours': contourProvider,
        }),
        theme: theme,
        layerMode: VectorTileLayerMode.vector,
        maximumTileSubstitutionDifference: 1,
      );
    } catch (e) {
      debugPrint('[OsmTileProviders] Offline vector layer error: $e');
      return null;
    }
  }

  /// Builds a high-speed online vector layer powered by OpenFreeMap (OpenMapTiles schema)
  static Widget openFreeMapVectorLayer({ActivityType activity = ActivityType.cycling}) {
    final theme = TrailPulseVectorThemes.outdoorLight(hasContours: false);

    return VectorTileLayer(
      key: const ValueKey('openfreemap_online_vector'),
      tileProviders: TileProviders({
        'protomaps': NetworkVectorTileProvider(
          urlTemplate: 'https://tiles.openfreemap.org/planet/{z}/{x}/{y}.pbf',
        ),
      }),
      theme: theme,
      layerMode: VectorTileLayerMode.vector,
    );
  }

  /// CyclOSM - Designed specifically for bicycles, gravel tracks, MTB grades and smooth/rough surfaces
  static TileLayer cyclOsmLayer({TileProvider? tileProvider}) {
    final tp = tileProvider ?? overrideTileProvider;
    return TileLayer(
      urlTemplate: cyclOsmUrl,
      subdomains: const ['a', 'b', 'c'],
      userAgentPackageName: 'com.trailpulse.trailpulse',
      fallbackUrl: standardOsmUrl,
      tileProvider: tp,
      maxZoom: 20,
    );
  }

  /// OpenTopoMap - Topographic contour lines, hill contours, elevation summits and hiking paths
  static TileLayer openTopoMapLayer({TileProvider? tileProvider}) {
    final tp = tileProvider ?? overrideTileProvider;
    return TileLayer(
      urlTemplate: openTopoMapUrl,
      subdomains: const ['a', 'b', 'c'],
      userAgentPackageName: 'com.trailpulse.trailpulse',
      fallbackUrl: standardOsmUrl,
      tileProvider: tp,
      maxZoom: 17,
    );
  }

  /// Standard OpenStreetMap as clean reference fallback
  static TileLayer standardOsmLayer({TileProvider? tileProvider}) {
    final tp = tileProvider ?? overrideTileProvider;
    return TileLayer(
      urlTemplate: standardOsmUrl,
      userAgentPackageName: 'com.trailpulse.trailpulse',
      tileProvider: tp,
      maxZoom: 19,
    );
  }

  /// Waymarked Trails Cycling Overlay (transparent route overlay)
  static TileLayer waymarkedCyclingOverlay({TileProvider? tileProvider}) {
    final tp = tileProvider ?? overrideTileProvider;
    return TileLayer(
      urlTemplate: waymarkedCyclingUrl,
      userAgentPackageName: 'com.trailpulse.trailpulse',
      tileProvider: tp,
      maxZoom: 18,
    );
  }

  /// Waymarked Trails Hiking Overlay (transparent trail overlay)
  static TileLayer waymarkedHikingOverlay({TileProvider? tileProvider}) {
    final tp = tileProvider ?? overrideTileProvider;
    return TileLayer(
      urlTemplate: waymarkedHikingUrl,
      userAgentPackageName: 'com.trailpulse.trailpulse',
      tileProvider: tp,
      maxZoom: 18,
    );
  }
}

/// Lightweight memory-backed tile provider for automated testing and offline fallback
class MockWhiteTileProvider extends TileProvider {
  static final Uint8List _tileBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAQAAAAEAAQMAAABmvDolAAAAAXNSR0IB2cksfwAAAAlwSFlzAAALEwAACxMBAJqcGAAAAANQTFRF////p8QbyAAAAB9JREFUeJztwQENAAAAwqD3T20ON6AAAAAAAAAAAL4NIQAAAfFnIe4AAAAASUVORK5CYII=',
  );

  @override
  ImageProvider<Object> getImage(TileCoordinates coordinates, TileLayer options) {
    return MemoryImage(_tileBytes);
  }
}
