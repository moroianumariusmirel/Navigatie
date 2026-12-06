import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:latlong2/latlong.dart';
import '../maps/osm_tile_providers.dart';
import '../storage/app_preferences_service.dart';
import 'contour_pmtiles_builder.dart';
import 'offline_tile_manager.dart';
import 'offline_manifest_service.dart';
import 'pmtiles_extractor.dart';
import 'download_foreground_bridge.dart';
import 'package:pmtiles/pmtiles.dart';
import '../routing/graph/road_graph_builder.dart';
import '../routing/routing_engine.dart';

class OfflineDownloadService extends ChangeNotifier {
  static final OfflineDownloadService _instance = OfflineDownloadService._internal();
  factory OfflineDownloadService() => _instance;
  OfflineDownloadService._internal();

  @visibleForTesting
  OfflineDownloadService.test();

  List<OfflineCountry> _countries = OfflineTileManager.europeanCountries();
  List<OfflineCountry> get countries => List.unmodifiable(_countries);

  OfflineManifest? _manifest;
  OfflineManifest? get manifest => _manifest;
  bool _isSyncingManifest = false;
  bool get isSyncingManifest => _isSyncingManifest;

  final Map<String, bool> _cancelTokens = {};
  final Map<String, http.Client> _activeClients = {};
  final Set<String> _buildsInProgress = {};
  final Set<String> _contourBuildsInProgress = {};
  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  double _totalStorageUsedMb = 0.0;
  double get totalStorageUsedMb => _totalStorageUsedMb;

  /// Loads downloaded regions registry and syncs with on-device files
  Future<void> initialize() async {
    try {
      final baseDir = await _getOfflineMapsDirectory();
      if (!baseDir.existsSync()) {
        baseDir.createSync(recursive: true);
      }

      final prefs = await AppPreferencesService.loadPreferences();
      final downloadedRegistry = prefs['downloadedOfflineRegions'];

      final Map<String, String> registeredPaths = {};
      if (downloadedRegistry is List) {
        for (final item in downloadedRegistry) {
          if (item is Map && item['id'] is String) {
            final path = (item['localPmtilesPath'] ?? item['path']) as String?;
            if (path != null && !path.endsWith('.contours.pmtiles')) {
              final file = File(path);
              if (file.existsSync() && isValidPmtilesFile(file)) {
                registeredPaths[item['id'] as String] = path;
              }
            }
          }
        }
      }

      // Check on-disk pmtiles and .part files that match region IDs or aliases
      final Map<String, int> partialFiles = {};
      final candidateDirs = <Directory>[baseDir];
      try {
        final cur = Directory.current;
        if (cur.existsSync() && cur.path != baseDir.path) {
          candidateDirs.add(cur);
        }
      } catch (_) {}

      for (final searchDir in candidateDirs) {
        if (!searchDir.existsSync()) continue;
        final onDiskFiles = searchDir.listSync().whereType<File>();
        for (final file in onDiskFiles) {
          final filename = file.uri.pathSegments.last;
          if (filename.endsWith('.contours.pmtiles') ||
              filename.endsWith('.contours.pmtiles.part')) {
            continue;
          }
          if (filename.endsWith('.pmtiles.part')) {
            final rawId = filename.substring(0, filename.length - 13);
            partialFiles[rawId] = file.lengthSync();
            if (rawId.startsWith('romania_')) {
              partialFiles['ro_${rawId.substring(8)}'] = file.lengthSync();
            } else if (rawId.startsWith('ro_')) {
              partialFiles['romania_${rawId.substring(3)}'] = file.lengthSync();
            }
          } else if (filename.endsWith('.pmtiles')) {
            if (isValidPmtilesFile(file)) {
              final rawId = filename.substring(0, filename.length - 8);
              registeredPaths[rawId] = file.path;

              // Support aliases: romania_all <-> ro_all, romania_bucegi_brasov <-> ro_bucegi_brasov
              if (rawId.startsWith('romania_')) {
                registeredPaths['ro_${rawId.substring(8)}'] = file.path;
              } else if (rawId.startsWith('ro_')) {
                registeredPaths['romania_${rawId.substring(3)}'] = file.path;
              }
            }
          }
        }
      }

      final regionsNeedingContours = <OfflineMapRegion>[];

      // Sync state with catalog
      _countries = _countries.map((country) {
        final updatedRegions = country.regions.map((region) {
          final localPath = registeredPaths[region.id] ??
              registeredPaths['ro_${region.id}'] ??
              (region.id.startsWith('ro_')
                  ? registeredPaths['romania_${region.id.substring(3)}']
                  : null);
          if (localPath != null && File(localPath).existsSync()) {
            final fileSize = File(localPath).lengthSync();
            final actualSizeMb = double.parse((fileSize / (1024 * 1024)).toStringAsFixed(1));
            final rgraphPath = localPath.replaceAll('.pmtiles', '.rgraph');
            final hasRgraph = File(rgraphPath).existsSync();
            final contoursPath = ContourPmtilesBuilder.companionPathFor(localPath);
            final hasContours = isValidPmtilesFile(File(contoursPath));

            final readyRegion = region.copyWith(
              state: RegionDownloadState.ready,
              downloadProgress: 1.0,
              localPmtilesPath: localPath,
              localContoursPmtilesPath: hasContours ? contoursPath : null,
              isContoursReady: hasContours,
              localRoutingGraphPath: hasRgraph ? rgraphPath : null,
              isRoutingGraphReady: hasRgraph,
              downloadedBytes: fileSize,
              totalBytes: fileSize,
              sizeMb: actualSizeMb,
            );
            if (!hasContours) {
              regionsNeedingContours.add(readyRegion);
            }
            return readyRegion;
          }

          // Check if partial download exists on disk
          final partialBytes = partialFiles[region.id] ??
              partialFiles['ro_${region.id}'] ??
              (region.id.startsWith('ro_') ? partialFiles['romania_${region.id.substring(3)}'] : null);
          if (partialBytes != null && partialBytes > 0) {
            final targetTotal = region.totalBytes > 0
                ? region.totalBytes
                : (region.sizeMb * 1024 * 1024).round();
            final progress = (partialBytes / targetTotal).clamp(0.0, 0.99);
            return region.copyWith(
              state: RegionDownloadState.failed,
              downloadProgress: progress,
              downloadedBytes: partialBytes,
              totalBytes: targetTotal,
              errorMessage: 'Download interrupted. Tap Retry to resume.',
            );
          }

          return region;
        }).toList();

        return OfflineCountry(
          id: country.id,
          name: country.name,
          flag: country.flag,
          totalSizeMb: country.totalSizeMb,
          regions: updatedRegions,
        );
      }).toList();

      // Pre-warm active PMTiles and companion .contours.pmtiles into memory
      for (final path in registeredPaths.values.toSet()) {
        OsmTileProviders.prewarm(path);
        final contoursPath = ContourPmtilesBuilder.companionPathFor(path);
        if (File(contoursPath).existsSync()) {
          OsmTileProviders.prewarm(contoursPath);
        }
      }

      // Generate companion .contours.pmtiles in background for any existing downloaded regions
      for (final r in regionsNeedingContours) {
        if (r.localPmtilesPath != null) {
          unawaited(_buildContoursForRegion(r, File(r.localPmtilesPath!)));
        }
      }

      _calculateTotalStorage();
      _isInitialized = true;
      notifyListeners();

      // Check cached manifest to update dynamic sizes immediately
      final cached = await OfflineManifestService.loadCachedManifest();
      if (cached != null) {
        applyManifest(cached);
      }

      // Non-blocking background sync from remote manifest
      unawaited(syncManifest());
    } catch (e) {
      debugPrint('[OfflineDownloadService] Init error: $e');
    }
  }

  /// Applies an OfflineManifest to update sizes of un-downloaded regions dynamically
  void applyManifest(OfflineManifest manifest) {
    _manifest = manifest;
    _countries = _countries.map((country) {
      final updatedRegions = country.regions.map((region) {
        final info = manifest.regions[region.id];
        if (info != null) {
          // If already downloaded and ready on-disk, maintain the real on-disk length
          if (region.state == RegionDownloadState.ready) {
            return region.copyWith(
              downloadUrl: info.downloadUrl ?? region.downloadUrl,
            );
          }
          return region.copyWith(
            sizeMb: info.sizeMb,
            totalBytes: info.totalBytes,
            downloadUrl: info.downloadUrl ?? region.downloadUrl,
          );
        }
        return region;
      }).toList();

      return OfflineCountry(
        id: country.id,
        name: country.name,
        flag: country.flag,
        totalSizeMb: country.effectiveTotalSizeMb,
        regions: updatedRegions,
      );
    }).toList();
    _calculateTotalStorage();
    notifyListeners();
  }

  /// Synchronizes latest manifest from remote server in the background
  Future<bool> syncManifest({String? url, http.Client? client}) async {
    if (_isSyncingManifest) return false;
    _isSyncingManifest = true;
    notifyListeners();
    try {
      final remote = await OfflineManifestService.fetchRemoteManifest(
        url: url,
        client: client,
      );
      if (remote != null) {
        applyManifest(remote);
        return true;
      }
    } finally {
      _isSyncingManifest = false;
      notifyListeners();
    }
    return false;
  }

  Future<Directory> _getOfflineMapsDirectory() async {
    try {
      final appDocDir = await getApplicationDocumentsDirectory();
      return Directory('${appDocDir.path}/offline_maps');
    } catch (e) {
      // Fallback for tests
      return Directory(Directory.systemTemp.path);
    }
  }

  void _calculateTotalStorage() {
    double total = 0.0;
    for (final country in _countries) {
      for (final region in country.regions) {
        if (region.state == RegionDownloadState.ready && region.localPmtilesPath != null) {
          final file = File(region.localPmtilesPath!);
          if (file.existsSync()) {
            total += file.lengthSync() / (1024 * 1024);
          } else {
            total += region.sizeMb;
          }
          final contoursPath = region.localContoursPmtilesPath ??
              ContourPmtilesBuilder.companionPathFor(region.localPmtilesPath!);
          final contoursFile = File(contoursPath);
          if (contoursFile.existsSync()) {
            total += contoursFile.lengthSync() / (1024 * 1024);
          }
        }
      }
    }
    _totalStorageUsedMb = double.parse(total.toStringAsFixed(1));
  }

  List<OfflineMapRegion> get downloadedRegions {
    final list = <OfflineMapRegion>[];
    for (final c in _countries) {
      for (final r in c.regions) {
        if (r.state == RegionDownloadState.ready) {
          list.add(r);
        }
      }
    }
    return list;
  }

  OfflineMapRegion? findRegionForCoordinates(LatLng point) {
    // 1. Prefer specific sub-regions first
    for (final c in _countries) {
      for (final r in c.subRegions) {
        if (r.state == RegionDownloadState.ready && r.contains(point)) {
          return r;
        }
      }
    }
    // 2. Check national master regions
    for (final c in _countries) {
      final master = c.masterRegion;
      if (master != null &&
          master.state == RegionDownloadState.ready &&
          master.contains(point)) {
        return master;
      }
    }
    return null;
  }

  bool isLocationCoveredOffline(LatLng point) =>
      findRegionForCoordinates(point) != null;

  /// Returns the geographic center of the first available downloaded region,
  /// or null if no offline map has been downloaded yet.
  LatLng? get defaultOfflineCenter {
    for (final country in _countries) {
      for (final region in country.regions) {
        if (region.state == RegionDownloadState.ready && region.localPmtilesPath != null) {
          return region.center;
        }
      }
    }
    return null;
  }

  static int _readUint64LE(ByteData bd, int offset) {
    final low = bd.getUint32(offset, Endian.little);
    final high = bd.getUint32(offset + 4, Endian.little);
    return (high * 0x100000000) + low;
  }

  /// Verifies if a file exists, has adequate size, and conforms strictly to PMTiles V3
  /// including the requirement that rootDirectoryOffset + rootDirectoryLength <= 16384.
  static bool isValidPmtilesFile(File file) {
    try {
      if (!file.existsSync() || file.lengthSync() < 512) return false;
      final raf = file.openSync(mode: FileMode.read);
      final headerBytes = raf.readSync(127);
      raf.closeSync();

      if (headerBytes.length < 127) return false;
      if (utf8.decode(headerBytes.sublist(0, 7), allowMalformed: true) != 'PMTiles') {
        return false;
      }

      final bd = ByteData.sublistView(Uint8List.fromList(headerBytes));
      final version = bd.getUint8(7);
      if (version != 3) return false;

      final rootDirOffset = _readUint64LE(bd, 8);
      final rootDirLength = _readUint64LE(bd, 16);
      if (rootDirLength == 0 || rootDirOffset + rootDirLength > 16384) {
        return false;
      }

      final tileDataOffset = _readUint64LE(bd, 56); // 0x38
      final fileSize = file.lengthSync();
      if (tileDataOffset > fileSize) {
        return false;
      }

      return true;
    } catch (_) {
      return false;
    }
  }

  /// Starts downloading a region (streams to disk with progress callbacks)
  Future<void> startDownload(OfflineMapRegion targetRegion, {bool simulate = false}) async {
    final regionId = targetRegion.id;
    _cancelTokens[regionId] = false;

    _updateRegionState(regionId, (r) => r.copyWith(
          state: RegionDownloadState.downloading,
          downloadProgress: 0.02,
          errorMessage: null,
        ));

    // Start Android Foreground Service notification
    unawaited(DownloadForegroundBridge.start(
      title: 'Downloading ${targetRegion.name}',
      progressPercent: 2,
      text: 'Connecting to map server...',
    ));

    try {
      final mapsDir = await _getOfflineMapsDirectory();
      if (!mapsDir.existsSync()) {
        mapsDir.createSync(recursive: true);
      }
      final targetFile = File('${mapsDir.path}/$regionId.pmtiles');
      final tempFile = File('${mapsDir.path}/$regionId.pmtiles.part');

      // Check if simulation, direct pre-cut PMTiles URL, or in-app extractor
      final isDemoUrl = targetRegion.downloadUrl.contains('example.com') ||
          simulate;
      final isDirectPreCutPmtiles = targetRegion.downloadUrl.isNotEmpty &&
          targetRegion.downloadUrl.startsWith('http') &&
          !targetRegion.downloadUrl.contains('github.com/trailpulse') &&
          targetRegion.downloadUrl.endsWith('.pmtiles');

      if (isDemoUrl) {
        await _simulateDownload(targetRegion, tempFile, targetFile);
      } else if (isDirectPreCutPmtiles) {
        try {
          await _realDownload(targetRegion, tempFile, targetFile);
        } catch (e) {
          final isNetworkDrop = _isNetworkDropError(e);
          if (isNetworkDrop) {
            // Screen lock or transient network drop: DO NOT fallback to extractor,
            // preserve .part file so user can tap Resume!
            rethrow;
          }
          debugPrint(
              '[OfflineDownloadService] Direct download failed ($e), falling back to in-app extractor');
          if (tempFile.existsSync()) tempFile.deleteSync();
          await _extractFromProtomaps(targetRegion, targetFile);
        }
      } else {
        await _extractFromProtomaps(targetRegion, targetFile);
      }

      if (_cancelTokens[regionId] == true) {
        if (tempFile.existsSync()) tempFile.deleteSync();
        _updateRegionState(regionId, (r) => r.copyWith(
              state: RegionDownloadState.notDownloaded,
              downloadProgress: 0.0,
              errorMessage: null,
            ));
        return;
      }

      // Validate PMTiles magic header before marking ready
      if (!isValidPmtilesFile(targetFile)) {
        if (targetFile.existsSync()) targetFile.deleteSync();
        throw Exception('Downloaded file is not a valid PMTiles archive');
      }

      final fileSize = targetFile.lengthSync();
      final actualSizeMb = double.parse((fileSize / (1024 * 1024)).toStringAsFixed(1));

      // Mark ready and persist
      OfflineMapRegion? readyRegion;
      _updateRegionState(regionId, (r) {
        final updated = r.copyWith(
          state: RegionDownloadState.ready,
          downloadProgress: 1.0,
          localPmtilesPath: targetFile.path,
          downloadedBytes: fileSize,
          totalBytes: fileSize,
          sizeMb: actualSizeMb,
          errorMessage: null,
        );
        readyRegion = updated;
        return updated;
      });

      await _persistDownloadedRegistry();
      _calculateTotalStorage();
      await OsmTileProviders.prewarm(targetFile.path);
      notifyListeners();

      // Trigger asynchronous companion .contours.pmtiles generation and pre-warming
      unawaited(_buildContoursForRegion(readyRegion ?? targetRegion, targetFile));

      // Trigger asynchronous road graph generation for offline routing only if routable
      if (targetRegion.maxZoom >= kMinRoutingZoom) {
        unawaited(_buildRoutingGraphForRegion(regionId, targetFile));
      }
    } catch (e) {
      debugPrint('[OfflineDownloadService] Download error for $regionId: $e');
      final humanError = _formatErrorMessage(e);

      // Check if partial file survived on disk so we do NOT wipe progress to 0%
      int partialBytes = 0;
      double preservedProgress = 0.0;
      try {
        final mapsDir = await _getOfflineMapsDirectory();
        final tempFile = File('${mapsDir.path}/$regionId.pmtiles.part');
        if (tempFile.existsSync()) {
          partialBytes = tempFile.lengthSync();
          final targetTotal = targetRegion.totalBytes > 0
              ? targetRegion.totalBytes
              : (targetRegion.sizeMb * 1024 * 1024).round();
          if (targetTotal > 0) {
            preservedProgress = (partialBytes / targetTotal).clamp(0.0, 0.99);
          }
        }
      } catch (_) {}

      _updateRegionState(regionId, (r) => r.copyWith(
            state: RegionDownloadState.failed,
            downloadProgress: preservedProgress > 0 ? preservedProgress : 0.0,
            downloadedBytes: partialBytes > 0 ? partialBytes : r.downloadedBytes,
            errorMessage: humanError,
          ));
      notifyListeners();
    } finally {
      _cancelTokens.remove(regionId);
      _activeClients.remove(regionId);
      unawaited(DownloadForegroundBridge.stop());
    }
  }

  bool _isNetworkDropError(dynamic error) {
    final msg = error.toString().toLowerCase();
    return error is SocketException ||
        msg.contains('socketexception') ||
        msg.contains('connection reset') ||
        msg.contains('clientexception') ||
        msg.contains('failed host lookup') ||
        msg.contains('timeoutexception') ||
        msg.contains('timed out') ||
        msg.contains('connection closed');
  }

  String _formatErrorMessage(dynamic error) {
    final msg = error.toString();
    if (msg.contains('SocketException') || msg.contains('Failed host lookup')) {
      return 'No internet connection. Check your network and retry.';
    } else if (msg.contains('TimeoutException') || msg.contains('timed out')) {
      return 'Connection timed out. Network is slow or unreachable.';
    } else if (msg.contains('HTTP 429')) {
      return 'Server busy. Please wait a moment and retry.';
    } else if (msg.contains('HTTP 404')) {
      return 'Map file not found on server.';
    } else if (msg.contains('cancelled') || msg.contains('Cancelled')) {
      return 'Download cancelled.';
    } else {
      return 'Download failed: $msg';
    }
  }

  Future<void> _simulateDownload(
    OfflineMapRegion region,
    File tempFile,
    File targetFile,
  ) async {
    final regionId = region.id;
    const totalSteps = 20;
    final stepBytes = (region.sizeMb * 1024 * 1024 / totalSteps).round();

    final sink = tempFile.openWrite();
    for (int step = 1; step <= totalSteps; step++) {
      if (_cancelTokens[regionId] == true) {
        await sink.close();
        return;
      }
      await Future.delayed(const Duration(milliseconds: 100));
      sink.add(List.filled(1024, 0)); // write dummy data

      final progress = step / totalSteps;
      _updateRegionState(regionId, (r) => r.copyWith(
            downloadProgress: progress,
            downloadedBytes: step * stepBytes,
            totalBytes: (region.sizeMb * 1024 * 1024).round(),
          ));
    }
    await sink.close();

    if (targetFile.existsSync()) targetFile.deleteSync();
    await tempFile.rename(targetFile.path);
  }

  Future<void> _realDownload(
    OfflineMapRegion region,
    File tempFile,
    File targetFile,
  ) async {
    final regionId = region.id;
    final client = http.Client();
    _activeClients[regionId] = client;

    // Check if partial download exists on disk to resume
    int existingBytes = 0;
    if (tempFile.existsSync()) {
      existingBytes = tempFile.lengthSync();
    }

    final request = http.Request('GET', Uri.parse(region.downloadUrl));
    if (existingBytes > 0) {
      request.headers['Range'] = 'bytes=$existingBytes-';
      debugPrint('[OfflineDownloadService] Requesting resume for $regionId from byte $existingBytes');
    }

    final response = await client.send(request);

    if (response.statusCode >= 400 && response.statusCode != 416) {
      throw Exception('HTTP error ${response.statusCode} downloading ${region.downloadUrl}');
    }

    // 416 Range Not Satisfiable: file might already be complete or URL changed
    if (response.statusCode == 416) {
      if (isValidPmtilesFile(tempFile)) {
        if (targetFile.existsSync()) targetFile.deleteSync();
        await tempFile.rename(targetFile.path);
        return;
      } else {
        // Reset and restart
        if (tempFile.existsSync()) tempFile.deleteSync();
        existingBytes = 0;
        final retryReq = http.Request('GET', Uri.parse(region.downloadUrl));
        final retryRes = await client.send(retryReq);
        if (retryRes.statusCode >= 400) {
          throw Exception('HTTP error ${retryRes.statusCode} downloading ${region.downloadUrl}');
        }
        return _consumeDownloadStream(region, tempFile, targetFile, retryRes, 0, client);
      }
    }

    final isPartial = response.statusCode == 206;
    if (!isPartial && existingBytes > 0) {
      // Server did not honor range; reset partial file
      existingBytes = 0;
      if (tempFile.existsSync()) tempFile.deleteSync();
    }

    await _consumeDownloadStream(region, tempFile, targetFile, response, existingBytes, client);
  }

  Future<void> _consumeDownloadStream(
    OfflineMapRegion region,
    File tempFile,
    File targetFile,
    http.StreamedResponse response,
    int initialBytes,
    http.Client client,
  ) async {
    final regionId = region.id;
    final contentLength = response.contentLength;
    final totalBytes = (contentLength != null && contentLength > 0)
        ? (initialBytes + contentLength)
        : (region.totalBytes > 0 ? region.totalBytes : (region.sizeMb * 1024 * 1024).round());

    int receivedBytes = initialBytes;
    final sink = tempFile.openWrite(mode: initialBytes > 0 ? FileMode.append : FileMode.write);
    int bytesSinceLastFlush = 0;
    int lastForegroundNotificationPercent = -1;

    try {
      await for (final chunk in response.stream) {
        if (_cancelTokens[regionId] == true) {
          await sink.flush();
          await sink.close();
          client.close();
          return;
        }

        sink.add(chunk);
        receivedBytes += chunk.length;
        bytesSinceLastFlush += chunk.length;

        // Periodic disk flush every 2 MB to guarantee progress on lock/crash
        if (bytesSinceLastFlush >= 2 * 1024 * 1024) {
          await sink.flush();
          bytesSinceLastFlush = 0;
        }

        final progress = (receivedBytes / totalBytes).clamp(0.0, 1.0);
        final percent = (progress * 100).toInt();

        // Update Android Foreground Notification every 2%
        if (percent != lastForegroundNotificationPercent && (percent - lastForegroundNotificationPercent).abs() >= 2) {
          lastForegroundNotificationPercent = percent;
          final downloadedMb = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
          final totalMb = (totalBytes / (1024 * 1024)).toStringAsFixed(1);
          unawaited(DownloadForegroundBridge.update(
            title: 'Downloading ${region.name}',
            progressPercent: percent,
            text: '$downloadedMb MB / $totalMb MB ($percent%)',
          ));
        }

        _updateRegionState(
          regionId,
          (r) => r.copyWith(
            downloadProgress: progress,
            downloadedBytes: receivedBytes,
            totalBytes: totalBytes,
          ),
          forceNotify: false,
        );
      }

      await sink.flush();
    } finally {
      await sink.close();
      client.close();
    }

    if (_cancelTokens[regionId] == true) {
      return;
    }

    if (targetFile.existsSync()) targetFile.deleteSync();
    await tempFile.rename(targetFile.path);
  }

  Future<void> _extractFromProtomaps(
    OfflineMapRegion region,
    File targetFile,
  ) async {
    final regionId = region.id;
    final client = http.Client();
    _activeClients[regionId] = client;

    await InAppPmtilesExtractor.extractRegion(
      region: region,
      targetFile: targetFile,
      httpClient: client,
      isCancelled: () => _cancelTokens[regionId] == true,
      onProgress: (progress, receivedBytes, totalBytes) {
        _updateRegionState(regionId, (r) => r.copyWith(
              downloadProgress: progress,
              downloadedBytes: receivedBytes,
              totalBytes: totalBytes,
            ));
      },
    );
  }

  void cancelDownload(String regionId) {
    _cancelTokens[regionId] = true;
    _activeClients[regionId]?.close();
    _updateRegionState(regionId, (r) => r.copyWith(
          state: RegionDownloadState.notDownloaded,
          downloadProgress: 0.0,
        ));
    notifyListeners();
  }

  Future<void> deleteRegion(String regionId) async {
    for (final country in _countries) {
      for (final region in country.regions) {
        if (region.id == regionId) {
          if (region.localPmtilesPath != null) {
            final basePath = region.localPmtilesPath!;
            OsmTileProviders.evict(basePath);
            final file = File(basePath);
            if (file.existsSync()) {
              try {
                file.deleteSync();
              } catch (e) {
                debugPrint('[OfflineDownloadService] Error deleting file: $e');
              }
            }
            final companionPath = region.localContoursPmtilesPath ??
                ContourPmtilesBuilder.companionPathFor(basePath);
            OsmTileProviders.evict(companionPath);
            final companionFile = File(companionPath);
            if (companionFile.existsSync()) {
              try {
                companionFile.deleteSync();
              } catch (_) {}
            }
          }

          // Also delete associated .rgraph file if present
          if (region.localRoutingGraphPath != null) {
            final rgraphFile = File(region.localRoutingGraphPath!);
            if (rgraphFile.existsSync()) {
              try {
                rgraphFile.deleteSync();
              } catch (_) {}
            }
          }

          _updateRegionState(regionId, (r) => r.copyWith(
                state: RegionDownloadState.notDownloaded,
                downloadProgress: 0.0,
                localPmtilesPath: null,
                localContoursPmtilesPath: null,
                isContoursReady: false,
                localRoutingGraphPath: null,
                isRoutingGraphReady: false,
                downloadedBytes: 0,
                totalBytes: 0,
              ));

          await _persistDownloadedRegistry();
          _calculateTotalStorage();
          notifyListeners();
          return;
        }
      }
    }
  }

  /// Builds the companion `.contours.pmtiles` vector archive for a downloaded region
  Future<void> _buildContoursForRegion(OfflineMapRegion region, File basePmtilesFile) async {
    final regionId = region.id;
    if (_contourBuildsInProgress.contains(regionId)) {
      return;
    }
    _contourBuildsInProgress.add(regionId);
    try {
      final contoursPath = ContourPmtilesBuilder.companionPathFor(basePmtilesFile.path);
      final contoursFile = File(contoursPath);

      if (!isValidPmtilesFile(contoursFile)) {
        debugPrint('[OfflineDownloadService] Building companion .contours.pmtiles for $regionId in isolate...');
        await ContourPmtilesBuilder.buildAndSaveForRegion(
          region: region,
          destinationFile: contoursFile,
        );
        debugPrint('[OfflineDownloadService] Companion .contours.pmtiles ready for $regionId at $contoursPath');
      }

      if (isValidPmtilesFile(contoursFile)) {
        _updateRegionState(regionId, (r) => r.copyWith(
              localContoursPmtilesPath: contoursPath,
              isContoursReady: true,
            ));
        _calculateTotalStorage();
        await _persistDownloadedRegistry();
        await OsmTileProviders.prewarm(contoursPath);
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[OfflineDownloadService] Companion contours build error for $regionId: $e');
    } finally {
      _contourBuildsInProgress.remove(regionId);
    }
  }

  /// Builds the offline routing graph for a downloaded region in the background
  Future<void> _buildRoutingGraphForRegion(String regionId, File pmtilesFile) async {
    if (_buildsInProgress.contains(regionId)) {
      debugPrint('[OfflineDownloadService] Graph build already in progress for $regionId');
      return;
    }
    _buildsInProgress.add(regionId);
    try {
      final archive = await PmTilesArchive.fromFile(pmtilesFile);
      if (archive.header.maxZoom < kMinRoutingZoom) {
        debugPrint(
            '[OfflineDownloadService] Region $regionId is overview-only (maxZoom: ${archive.header.maxZoom} < $kMinRoutingZoom). Skipping graph build.');
        return;
      }

      final rgraphPath = pmtilesFile.path.replaceAll('.pmtiles', '.rgraph');
      final rgraphFile = File(rgraphPath);

      if (!rgraphFile.existsSync() || rgraphFile.lengthSync() < 100) {
        debugPrint('[OfflineDownloadService] Building road routing graph for $regionId in isolate...');
        await RoadGraphBuilder.buildAndSaveFromPmtiles(pmtilesFile, rgraphFile);
        debugPrint('[OfflineDownloadService] Road routing graph ready for $regionId at $rgraphPath');
      }

      if (rgraphFile.existsSync() && rgraphFile.lengthSync() >= 100) {
        // Invalidate memory cache so router picks up newly built graph immediately
        OnDeviceOfflineRouter.invalidateCache();

        _updateRegionState(regionId, (r) => r.copyWith(
              localRoutingGraphPath: rgraphPath,
              isRoutingGraphReady: true,
            ));
        await _persistDownloadedRegistry();
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[OfflineDownloadService] Road graph build error for $regionId: $e');
    } finally {
      _buildsInProgress.remove(regionId);
    }
  }

  /// Import user-supplied .pmtiles file directly from phone storage / USB
  Future<OfflineMapRegion?> importLocalPmtilesFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pmtiles'],
      );

      if (result == null || result.files.isEmpty) return null;
      final pickedPath = result.files.single.path;
      if (pickedPath == null) return null;

      final sourceFile = File(pickedPath);
      if (!sourceFile.existsSync()) return null;

      final mapsDir = await _getOfflineMapsDirectory();
      if (!mapsDir.existsSync()) mapsDir.createSync(recursive: true);

      final originalName = result.files.single.name;
      final targetFile = File('${mapsDir.path}/$originalName');
      await sourceFile.copy(targetFile.path);

      if (!isValidPmtilesFile(targetFile)) {
        if (targetFile.existsSync()) targetFile.deleteSync();
        throw Exception('Imported file is not a valid PMTiles archive');
      }

      final fileSize = targetFile.lengthSync();
      final sizeMb = double.parse((fileSize / (1024 * 1024)).toStringAsFixed(1));

      // Check if file name matches any existing catalog region
      final baseId = originalName.replaceAll('.pmtiles', '').toLowerCase();
      OfflineMapRegion? matchedRegion;

      for (final c in _countries) {
        for (final r in c.regions) {
          if (r.id.toLowerCase() == baseId ||
              baseId.contains(r.id.toLowerCase()) ||
              r.name.toLowerCase().contains(baseId)) {
            matchedRegion = r;
            break;
          }
        }
        if (matchedRegion != null) break;
      }

      final importedRegion = (matchedRegion != null)
          ? matchedRegion.copyWith(
              state: RegionDownloadState.ready,
              downloadProgress: 1.0,
              localPmtilesPath: targetFile.path,
              downloadedBytes: fileSize,
              totalBytes: fileSize,
            )
          : OfflineMapRegion(
              id: 'imported_$baseId',
              countryId: 'custom',
              countryName: 'Imported',
              countryFlag: '📂',
              name: originalName,
              description: 'Imported local PMTiles vector archive',
              sizeMb: sizeMb,
              minLat: -90.0,
              minLon: -180.0,
              maxLat: 90.0,
              maxLon: 180.0,
              state: RegionDownloadState.ready,
              downloadProgress: 1.0,
              localPmtilesPath: targetFile.path,
              downloadedBytes: fileSize,
              totalBytes: fileSize,
            );

      if (matchedRegion != null) {
        _updateRegionState(importedRegion.id, (_) => importedRegion);
      } else {
        _upsertCustomRegion(importedRegion);
      }
      await _persistDownloadedRegistry();
      _calculateTotalStorage();
      await OsmTileProviders.prewarm(targetFile.path);
      unawaited(_buildContoursForRegion(importedRegion, targetFile));
      notifyListeners();
      return importedRegion;
    } catch (e) {
      debugPrint('[OfflineDownloadService] Import error: $e');
      return null;
    }
  }

  void _upsertCustomRegion(OfflineMapRegion customRegion) {
    final customCountryIdx = _countries.indexWhere((c) => c.id == 'custom');
    if (customCountryIdx >= 0) {
      final existing = _countries[customCountryIdx];
      final regionIdx = existing.regions.indexWhere((r) => r.id == customRegion.id);
      final updatedRegions = List<OfflineMapRegion>.from(existing.regions);
      if (regionIdx >= 0) {
        updatedRegions[regionIdx] = customRegion;
      } else {
        updatedRegions.add(customRegion);
      }
      final totalMb = updatedRegions.fold<double>(0.0, (sum, r) => sum + r.sizeMb);
      final updatedCountries = List<OfflineCountry>.from(_countries);
      updatedCountries[customCountryIdx] = OfflineCountry(
        id: existing.id,
        name: existing.name,
        flag: existing.flag,
        totalSizeMb: double.parse(totalMb.toStringAsFixed(1)),
        regions: updatedRegions,
      );
      _countries = updatedCountries;
    } else {
      _countries = [
        OfflineCountry(
          id: 'custom',
          name: 'Imported',
          flag: '📂',
          totalSizeMb: customRegion.sizeMb,
          regions: [customRegion],
        ),
        ..._countries,
      ];
    }
  }

  final Map<String, int> _lastNotifyTimestamp = {};

  void _updateRegionState(
    String regionId,
    OfflineMapRegion Function(OfflineMapRegion) updater, {
    bool forceNotify = true,
  }) {
    _countries = _countries.map((country) {
      final updated = country.regions.map((region) {
        if (region.id == regionId) {
          return updater(region);
        }
        return region;
      }).toList();

      return OfflineCountry(
        id: country.id,
        name: country.name,
        flag: country.flag,
        totalSizeMb: country.totalSizeMb,
        regions: updated,
      );
    }).toList();

    final now = DateTime.now().millisecondsSinceEpoch;
    final last = _lastNotifyTimestamp[regionId] ?? 0;

    if (forceNotify || (now - last > 300)) {
      _lastNotifyTimestamp[regionId] = now;
      notifyListeners();
    }
  }

  Future<void> _persistDownloadedRegistry() async {
    try {
      final registry = <Map<String, dynamic>>[];
      for (final country in _countries) {
        for (final region in country.regions) {
          if (region.state == RegionDownloadState.ready && region.localPmtilesPath != null) {
            final map = region.toJson();
            if (region.localRoutingGraphPath != null) {
              map['localRoutingGraphPath'] = region.localRoutingGraphPath;
            }
            map['isRoutingGraphReady'] = region.isRoutingGraphReady;
            registry.add(map);
          }
        }
      }
      final prefs = await AppPreferencesService.loadPreferences();
      prefs['downloadedOfflineRegions'] = registry;
      await AppPreferencesService.savePreferences(prefs);
    } catch (e) {
      debugPrint('[OfflineDownloadService] Persist error: $e');
    }
  }
}
