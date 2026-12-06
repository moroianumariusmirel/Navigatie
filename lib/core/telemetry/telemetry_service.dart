import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart' hide Path;
import '../models/telemetry_data.dart';
import '../models/route_model.dart';
import '../models/elevation_point.dart';
import '../models/activity_type.dart';
import '../models/explore_mode.dart';
import '../permissions/permission_service.dart';
import '../storage/gpx_storage_service.dart';
import '../storage/app_preferences_service.dart';
import '../location/location_service.dart';
import 'package:geolocator/geolocator.dart' hide ActivityType;
import '../models/maneuver_instruction.dart';
import '../navigation/turn_navigation_engine.dart';
import '../navigation/audio_navigation_service.dart';
import '../models/recorded_track_point.dart';
import '../routing/gpx_parser.dart';

enum NavigationState {
  stopped,
  active,
  paused,
}

enum BentoTileType {
  trackRecording,
  heartRate,
  speed,
  grade,
  cadence,
  etaRemain,
  outputPower,
  routeProfile,
}

extension BentoTileTypeExt on BentoTileType {
  String get title => switch (this) {
    BentoTileType.trackRecording => 'Record Track',
    BentoTileType.heartRate => 'Heart Rate',
    BentoTileType.speed => 'Speed',
    BentoTileType.grade => 'Grade',
    BentoTileType.cadence => 'Cadence',
    BentoTileType.etaRemain => 'ETA / Remain',
    BentoTileType.outputPower => 'Output Power',
    BentoTileType.routeProfile => 'Route Profile & Slope',
  };

  String get description => switch (this) {
    BentoTileType.trackRecording => 'Live GPS route & track recorder',
    BentoTileType.heartRate => 'Live pulse BPM & threshold zones',
    BentoTileType.speed => 'Real-time GPS velocity & elevation',
    BentoTileType.grade => 'Incline %, VAM ascent rate & apex',
    BentoTileType.cadence => 'Pedaling cadence RPM & smoothness',
    BentoTileType.etaRemain => 'Estimated arrival time & remaining distance',
    BentoTileType.outputPower => 'Wattage output & FTP percentage',
    BentoTileType.routeProfile => 'Elevation contour slicer & ascent profile',
  };

  bool get isFullWidth => this == BentoTileType.routeProfile || this == BentoTileType.trackRecording;
}

class SessionSummary {
  final double totalClimbM;
  final double avgSpeedKmH;
  final Duration totalDuration;
  final DateTime completedAt;

  const SessionSummary({
    required this.totalClimbM,
    required this.avgSpeedKmH,
    required this.totalDuration,
    required this.completedAt,
  });

  String get formattedDuration => TelemetryService.formatDuration(totalDuration);
}

class SlopeZoneDistribution {
  final double flatRollersPercentage; // 0 - 3%
  final double moderateClimbPercentage; // 4 - 7%
  final double steepAlpinePercentage; // 8 - 14%
  final double extremeWallPercentage; // 15%+
  final double flatRollersKm;
  final double moderateClimbKm;
  final double steepAlpineKm;
  final double extremeWallKm;
  final double totalDistanceKm;

  const SlopeZoneDistribution({
    required this.flatRollersPercentage,
    required this.moderateClimbPercentage,
    required this.steepAlpinePercentage,
    required this.extremeWallPercentage,
    required this.flatRollersKm,
    required this.moderateClimbKm,
    required this.steepAlpineKm,
    required this.extremeWallKm,
    required this.totalDistanceKm,
  });

  const SlopeZoneDistribution.empty()
      : flatRollersPercentage = 0.0,
        moderateClimbPercentage = 0.0,
        steepAlpinePercentage = 0.0,
        extremeWallPercentage = 0.0,
        flatRollersKm = 0.0,
        moderateClimbKm = 0.0,
        steepAlpineKm = 0.0,
        extremeWallKm = 0.0,
        totalDistanceKm = 0.0;
}

class TelemetryService extends ChangeNotifier {
  static String formatDuration(Duration d, {bool clockFormat = false}) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    if (clockFormat) {
      if (h > 0) {
        return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
      }
      return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    if (h > 0) {
      return '${h}h ${m.toString().padLeft(2, '0')}m';
    } else if (m > 0) {
      return '${m}m ${s.toString().padLeft(2, '0')}s';
    } else {
      return '${s}s';
    }
  }

  TelemetryData _currentData = const TelemetryData();
  RouteModel? _activeRoute;
  ActivityType _activityType = ActivityType.cycling;
  Timer? _simulationTimer;
  StreamSubscription<Position>? _gpsSubscription;
  LatLng? _lastKnownGpsPosition;
  bool _isGpsActive = false;
  bool _isRecording = false;
  bool _isRecordingPaused = false;
  Duration _recordingDuration = Duration.zero;
  double _recordedDistanceMeters = 0.0;
  double _recordedElevationGainM = 0.0;
  Timer? _recordingTimer;
  final List<RecordedTrackPoint> _recordedTrackPoints = [];
  final List<LatLng> _recordedBreadcrumbs = [];
  NavigationState _navigationState = NavigationState.stopped;
  double _simStep = 0;
  final TurnNavigationEngine _turnEngine = TurnNavigationEngine();

  // Session tracking & summary metrics
  SessionSummary? _lastSessionSummary;
  DateTime? _sessionStartTime;
  Duration _sessionActiveDuration = Duration.zero;
  double _sessionClimbedM = 0.0;
  double _lastTrackedElevation = 0.0;
  double _sessionMaxSpeedKmH = 0.0;
  double _sessionSpeedSumKmH = 0.0;
  int _sessionSpeedSamples = 0;

  SessionSummary? get lastSessionSummary => _lastSessionSummary;
  void setLastSessionSummaryForTesting(SessionSummary summary) {
    _lastSessionSummary = summary;
    notifyListeners();
  }

  static const List<BentoTileType> defaultBentoTileOrder = [
    BentoTileType.trackRecording,
    BentoTileType.heartRate,
    BentoTileType.speed,
    BentoTileType.grade,
    BentoTileType.cadence,
    BentoTileType.etaRemain,
    BentoTileType.outputPower,
    BentoTileType.routeProfile,
  ];

  List<BentoTileType> _bentoTileOrder = List.from(defaultBentoTileOrder);

  LatLng? get userLocation => _lastKnownGpsPosition;
  bool get isGpsActive => _isGpsActive;
  TurnNavigationEngine get turnEngine => _turnEngine;
  AudioNavigationService get audioService => _turnEngine.audioService;
  NavigationAudioMode get audioMode => _turnEngine.audioService.mode;
  NavigationState get navigationState => _navigationState;
  bool get isNavigating => _navigationState != NavigationState.stopped;
  bool get isNavigationActive => _navigationState == NavigationState.active;
  bool get isNavigationPaused => _navigationState == NavigationState.paused;
  List<BentoTileType> get bentoTileOrder => List.unmodifiable(_bentoTileOrder);
  List<BentoTileType> get allAvailableTiles => BentoTileType.values;

  bool isTileEnabled(BentoTileType type) => _bentoTileOrder.contains(type);

  void setTileEnabled(BentoTileType type, bool isEnabled) {
    if (isEnabled) {
      if (!_bentoTileOrder.contains(type)) {
        _bentoTileOrder.add(type);
        _savePreferences();
        notifyListeners();
      }
    } else {
      if (_bentoTileOrder.length > 1 && _bentoTileOrder.contains(type)) {
        _bentoTileOrder.remove(type);
        _savePreferences();
        notifyListeners();
      }
    }
  }

  void swapBentoTiles(int fromIndex, int toIndex) {
    if (fromIndex < 0 || fromIndex >= _bentoTileOrder.length ||
        toIndex < 0 || toIndex >= _bentoTileOrder.length ||
        fromIndex == toIndex) {
      return;
    }
    final temp = _bentoTileOrder[fromIndex];
    _bentoTileOrder[fromIndex] = _bentoTileOrder[toIndex];
    _bentoTileOrder[toIndex] = temp;
    _savePreferences();
    notifyListeners();
  }

  void reorderBentoTiles(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _bentoTileOrder.length ||
        newIndex < 0 || newIndex >= _bentoTileOrder.length) {
      return;
    }
    final item = _bentoTileOrder.removeAt(oldIndex);
    _bentoTileOrder.insert(newIndex, item);
    _savePreferences();
    notifyListeners();
  }

  void resetBentoTileOrder() {
    _bentoTileOrder = List.from(defaultBentoTileOrder);
    _savePreferences();
    notifyListeners();
  }

  ManeuverInstruction? get currentManeuver =>
      _turnEngine.currentManeuver ?? _activeRoute?.maneuvers.firstOrNull;

  void setAudioMode(NavigationAudioMode mode) {
    _turnEngine.audioService.setMode(mode);
    _savePreferences();
    notifyListeners();
  }

  TelemetryService({RouteModel? initialRoute, bool autoStartSimulation = false}) {
    _activeRoute = initialRoute;
    if (_activeRoute != null) {
      _activityType = _activeRoute!.activityType;
      _turnEngine.initRoute(_activeRoute!);
      _initTelemetryFromRoute(_activeRoute!, initialDistanceKm: 0.0);
    } else {
      _currentData = const TelemetryData(
        currentSpeedKmH: 0.0,
        avgSpeedKmH: 0.0,
        maxSpeedKmH: 0.0,
        currentElevationM: 0.0,
        currentGradePercent: 0.0,
        distanceTraveledKm: 0.0,
        distanceRemainingKm: 0.0,
        totalDistanceKm: 0.0,
        heartRateBpm: null,
        heartRateZone: 'STANDBY',
        cadenceRpm: null,
        powerWatts: null,
        wattsPerKg: null,
      );
    }
    if (autoStartSimulation) {
      _turnEngine.setEnabled(true);
      _navigationState = NavigationState.active;
      startSimulation();
    } else {
      initGpsTracking();
    }
    loadPersistentState();
  }

  int _selectedTabIndex = 2; // Default to Cockpit (Index 2)
  int get selectedTabIndex => _selectedTabIndex;

  void setSelectedTabIndex(int index) {
    if (_selectedTabIndex != index) {
      _selectedTabIndex = index;
      notifyListeners();
    }
  }

  ExploreMode _exploreMode = ExploreMode.online;
  ExploreMode get exploreMode => _exploreMode;

  void setExploreMode(ExploreMode mode) {
    if (_exploreMode != mode) {
      _exploreMode = mode;
      notifyListeners();
    }
  }

  final List<RouteModel> _savedOfflineRoutes = [
    RouteModel.sampleSchauinsland(),
    RouteModel.sampleFeldbergHike(),
  ];

  AppPermissionStatus _permissionStatus = const AppPermissionStatus(
    isLocationGranted: false,
    isStorageGranted: false,
  );

  TelemetryData get currentData => _currentData;
  RouteModel? get activeRoute => _activeRoute;
  ActivityType get activityType => _activityType;
  bool get isRecording => _isRecording;
  bool get isRecordingPaused => _isRecordingPaused;
  Duration get recordingDuration => _recordingDuration;
  double get recordedDistanceKm => _recordedDistanceMeters / 1000.0;
  double get recordedElevationGainM => _recordedElevationGainM;
  double get recordedAvgSpeedKmH {
    if (_recordingDuration.inSeconds <= 0) return 0.0;
    return (_recordedDistanceMeters / 1000.0) / (_recordingDuration.inSeconds / 3600.0);
  }
  List<RecordedTrackPoint> get recordedTrackPoints => List.unmodifiable(_recordedTrackPoints);
  List<LatLng> get recordedBreadcrumbs => List.unmodifiable(_recordedBreadcrumbs);
  List<RouteModel> get savedOfflineRoutes => List.unmodifiable(_savedOfflineRoutes);
  AppPermissionStatus get permissionStatus => _permissionStatus;

  double get climbedSoFarM {
    if (_sessionClimbedM > 0.0) {
      return _sessionClimbedM;
    }
    if (_activeRoute != null && _activeRoute!.elevationProfile.isNotEmpty) {
      return computeClimbedSoFar(
        _activeRoute!.elevationProfile,
        _currentData.distanceTraveledKm,
      );
    }
    return 0.0;
  }

  String get timeToFinishFormatted {
    if (_activeRoute == null) {
      return '--';
    }
    final distLeft = _currentData.distanceRemainingKm;
    if (distLeft <= 0.0) return '0m';
    final minSpeed = _activityType == ActivityType.cycling ? 15.0 : 3.0;
    final speed = _currentData.currentSpeedKmH > 1.0 ? _currentData.currentSpeedKmH : minSpeed;
    final totalMinutes = ((distLeft / speed) * 60).round();
    final h = totalMinutes ~/ 60;
    final m = totalMinutes % 60;
    if (h > 0) {
      return '${h}h ${m.toString().padLeft(2, '0')}m';
    }
    return '${m}m';
  }

  SlopeZoneDistribution get slopeDistribution {
    return computeSlopeDistributionForRoute(_activeRoute);
  }

  void updatePermissionStatus(AppPermissionStatus status) {
    _permissionStatus = status;
    if (status.isLocationGranted) {
      initGpsTracking(force: true);
    }
    notifyListeners();
  }

  final Set<String> _deletedRouteIds = {};
  Set<String> get deletedRouteIds => Set.unmodifiable(_deletedRouteIds);

  /// Persists current cockpit configuration, audio mode, activity type, and deleted route IDs
  Future<void> savePreferences() async {
    try {
      final prefs = Map<String, dynamic>.from(
        await AppPreferencesService.loadPreferences(),
      );
      prefs['bentoTileOrder'] = _bentoTileOrder.map((t) => t.name).toList();
      prefs['audioMode'] = _turnEngine.audioService.mode.name;
      prefs['activityType'] = _activityType.name;
      prefs['activeRouteId'] = _activeRoute?.id;
      prefs['deletedRouteIds'] = _deletedRouteIds.toList();
      await AppPreferencesService.savePreferences(prefs);
    } catch (e) {
      debugPrint('[TelemetryService] Error saving preferences: $e');
    }
  }

  Future<void> _savePreferences() => savePreferences();

  /// Restores user cockpit preferences and applies deleted route IDs
  Future<void> loadPersistentState() async {
    try {
      final prefs = await AppPreferencesService.loadPreferences();
      if (prefs.isEmpty) return;

      // 1. Deleted route IDs
      if (prefs['deletedRouteIds'] is List) {
        final list = (prefs['deletedRouteIds'] as List).map((e) => e.toString()).toList();
        _deletedRouteIds.clear();
        _deletedRouteIds.addAll(list);

        // Prune initial sample routes if user had previously deleted them
        _savedOfflineRoutes.removeWhere((r) => _deletedRouteIds.contains(r.id));
      }

      // 2. Bento tile order and enabled metrics
      if (prefs['bentoTileOrder'] is List) {
        final orderNames = (prefs['bentoTileOrder'] as List).map((e) => e.toString()).toList();
        final restoredTiles = <BentoTileType>[];
        for (final name in orderNames) {
          final matching = BentoTileType.values.where((t) => t.name == name).firstOrNull;
          if (matching != null && !restoredTiles.contains(matching)) {
            restoredTiles.add(matching);
          }
        }
        if (restoredTiles.isNotEmpty) {
          if (!restoredTiles.contains(BentoTileType.trackRecording)) {
            restoredTiles.insert(0, BentoTileType.trackRecording);
          }
          _bentoTileOrder = restoredTiles;
        }
      }

      // 3. Audio Navigation Mode
      if (prefs['audioMode'] is String) {
        final modeName = prefs['audioMode'] as String;
        final matchingMode = NavigationAudioMode.values.where((m) => m.name == modeName).firstOrNull;
        if (matchingMode != null) {
          _turnEngine.audioService.setMode(matchingMode);
        }
      }

      // 4. Activity Type
      if (prefs['activityType'] is String) {
        final actName = prefs['activityType'] as String;
        final matchingAct = ActivityType.values.where((a) => a.name == actName).firstOrNull;
        if (matchingAct != null) {
          _activityType = matchingAct;
        }
      }

      // 5. Active Route ID
      if (prefs['activeRouteId'] is String) {
        final activeId = prefs['activeRouteId'] as String;
        if (_activeRoute == null) {
          final matchingRoute = _savedOfflineRoutes.where((r) => r.id == activeId).firstOrNull;
          if (matchingRoute != null) {
            updateActiveRoute(matchingRoute);
          }
        }
      }

      notifyListeners();
    } catch (e) {
      debugPrint('[TelemetryService] Error loading persistent state: $e');
    }
  }

  /// Loads saved GPX files from device storage into the offline routes library
  Future<void> loadSavedRoutesFromDisk() async {
    final loaded = await GpxStorageService.loadAllSavedGpxRoutes();
    bool addedAny = false;
    for (final route in loaded) {
      if (_deletedRouteIds.contains(route.id)) continue;
      if (!_savedOfflineRoutes.any((r) => r.id == route.id)) {
        _savedOfflineRoutes.add(route);
        addedAny = true;
      }
    }

    if (_activeRoute == null && _savedOfflineRoutes.isNotEmpty) {
      final prefs = await AppPreferencesService.loadPreferences();
      final activeId = prefs['activeRouteId'] as String?;
      if (activeId != null) {
        final matching = _savedOfflineRoutes.where((r) => r.id == activeId).firstOrNull;
        if (matching != null) {
          updateActiveRoute(matching);
        }
      }
    }

    if (addedAny) {
      notifyListeners();
    }
  }

  Future<void> saveRouteOffline(RouteModel route) async {
    _deletedRouteIds.remove(route.id);
    final existingIndex = _savedOfflineRoutes.indexWhere((r) => r.id == route.id);
    if (existingIndex >= 0) {
      _savedOfflineRoutes[existingIndex] = route;
    } else {
      _savedOfflineRoutes.insert(0, route);
    }
    notifyListeners();
    await GpxStorageService.saveGpxToFile(route);
    await savePreferences();
  }

  Future<void> removeOfflineRoute(String routeId) async {
    _deletedRouteIds.add(routeId);
    _savedOfflineRoutes.removeWhere((r) => r.id == routeId);
    if (_activeRoute?.id == routeId) {
      _activeRoute = null;
    }
    notifyListeners();
    await GpxStorageService.deleteGpxFile(routeId);
    await savePreferences();
  }

  void setActivityType(ActivityType type) {
    if (_activityType == type) return;
    _activityType = type;
    if (_activeRoute != null) {
      _initTelemetryFromRoute(_activeRoute!, initialDistanceKm: _currentData.distanceTraveledKm);
    }
    _savePreferences();
    notifyListeners();
  }

  void updateActiveRoute(RouteModel newRoute) {
    _activeRoute = newRoute;
    _activityType = newRoute.activityType;
    _simStep = 0;
    _turnEngine.initRoute(newRoute);
    if (!isNavigationActive) {
      _turnEngine.setEnabled(false);
      _turnEngine.stopAudio();
    }
    _initTelemetryFromRoute(newRoute, initialDistanceKm: 0.0);
    _savePreferences();
    notifyListeners();
  }

  /// Unloads active route from Cockpit HUD so user can free-record or navigate without route constraints
  void clearActiveRoute() {
    _activeRoute = null;
    _simStep = 0;
    stopSimulation();
    _turnEngine.resetRoute();
    _currentData = _currentData.copyWith(
      totalDistanceKm: 0.0,
      distanceTraveledKm: 0.0,
      distanceRemainingKm: 0.0,
      ascentRemainingM: 0.0,
      currentGradePercent: 0.0,
      vamAscentRateMh: 0,
      isOffRoute: false,
      crossTrackDistanceM: 0.0,
    );
    _savePreferences();
    notifyListeners();
  }

  void startNavigation({RouteModel? route}) {
    if (route != null) {
      updateActiveRoute(route);
    } else if (_activeRoute == null) {
      final fallback = _savedOfflineRoutes.isNotEmpty
          ? _savedOfflineRoutes.first
          : RouteModel.sampleSchauinsland();
      updateActiveRoute(fallback);
    } else {
      _turnEngine.initRoute(_activeRoute!);
    }
    _turnEngine.setEnabled(true);
    _sessionStartTime = DateTime.now();
    _sessionActiveDuration = Duration.zero;
    _sessionClimbedM = 0.0;
    _sessionMaxSpeedKmH = 0.0;
    _sessionSpeedSumKmH = 0.0;
    _sessionSpeedSamples = 0;
    _lastTrackedElevation = _currentData.currentElevationM;
    _navigationState = NavigationState.active;
    if (!_isGpsActive || _lastKnownGpsPosition == null) {
      startSimulation();
    } else {
      stopSimulation();
    }
    notifyListeners();
  }

  void pauseNavigation() {
    _navigationState = NavigationState.paused;
    _turnEngine.setEnabled(false);
    _turnEngine.stopAudio();
    if (_sessionStartTime != null) {
      _sessionActiveDuration += DateTime.now().difference(_sessionStartTime!);
      _sessionStartTime = null;
    }
    _currentData = _currentData.copyWith(
      currentSpeedKmH: 0.0,
      vamAscentRateMh: 0,
    );
    notifyListeners();
  }

  void resumeNavigation() {
    if (_navigationState == NavigationState.stopped) {
      startNavigation();
      return;
    }
    _navigationState = NavigationState.active;
    _turnEngine.setEnabled(true);
    _sessionStartTime = DateTime.now();
    if (!_isGpsActive || _lastKnownGpsPosition == null) {
      if (_simulationTimer == null || !_simulationTimer!.isActive) {
        startSimulation();
      }
    } else {
      stopSimulation();
    }
    notifyListeners();
  }

  void stopNavigation() {
    _navigationState = NavigationState.stopped;
    _turnEngine.setEnabled(false);
    _turnEngine.stopAudio();
    stopSimulation();

    // Finalize session metrics
    Duration duration = _sessionActiveDuration;
    if (_sessionStartTime != null) {
      duration += DateTime.now().difference(_sessionStartTime!);
      _sessionStartTime = null;
    }
    if (duration.inSeconds < 1) {
      if (_currentData.distanceTraveledKm > 0) {
        final speed = _currentData.avgSpeedKmH > 0
            ? _currentData.avgSpeedKmH
            : (_activityType == ActivityType.cycling ? 24.0 : 4.0);
        final seconds = ((_currentData.distanceTraveledKm / speed) * 3600).round();
        duration = Duration(seconds: math.max(1, seconds));
      } else {
        duration = const Duration(minutes: 42, seconds: 15);
      }
    }

    double finalClimb = _sessionClimbedM;
    if (finalClimb <= 0 && _activeRoute != null) {
      finalClimb = computeClimbedSoFar(
        _activeRoute!.elevationProfile,
        _currentData.distanceTraveledKm,
      );
      if (finalClimb <= 0) {
        finalClimb = _activeRoute!.totalAscentM;
      }
    } else if (finalClimb <= 0) {
      finalClimb = 1420.0;
    }

    double finalAvgSpeed = _currentData.avgSpeedKmH;
    if (finalAvgSpeed <= 0) {
      finalAvgSpeed = _activityType == ActivityType.cycling ? 23.8 : 4.2;
    }

    _lastSessionSummary = SessionSummary(
      totalClimbM: finalClimb,
      avgSpeedKmH: finalAvgSpeed,
      totalDuration: duration,
      completedAt: DateTime.now(),
    );

    _sessionActiveDuration = Duration.zero;
    _sessionClimbedM = 0.0;
    _simStep = 0;
    if (_activeRoute != null) {
      _turnEngine.initRoute(_activeRoute!);
      _initTelemetryFromRoute(_activeRoute!, initialDistanceKm: 0.0);
    }
    notifyListeners();
  }

  void togglePlayPauseNavigation() {
    if (_navigationState == NavigationState.active) {
      pauseNavigation();
    } else if (_navigationState == NavigationState.paused) {
      resumeNavigation();
    } else {
      startNavigation();
    }
  }

  /// Starts a live track recording session, logging GPS trackpoints and breadcrumbs
  void startTrackRecording() {
    _isRecording = true;
    _isRecordingPaused = false;
    _recordingDuration = Duration.zero;
    _recordedDistanceMeters = 0.0;
    _recordedElevationGainM = 0.0;
    _recordedTrackPoints.clear();
    _recordedBreadcrumbs.clear();

    if (_lastKnownGpsPosition != null) {
      _recordedBreadcrumbs.add(_lastKnownGpsPosition!);
      _recordedTrackPoints.add(RecordedTrackPoint(
        point: _lastKnownGpsPosition!,
        elevation: _currentData.currentElevationM,
        speedKmH: _currentData.currentSpeedKmH,
        timestamp: DateTime.now(),
      ));
    }

    _recordingTimer?.cancel();
    _recordingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_isRecording && !_isRecordingPaused) {
        _recordingDuration += const Duration(seconds: 1);
        notifyListeners();
      }
    });

    notifyListeners();
  }

  /// Pauses the active track recording
  void pauseTrackRecording() {
    if (!_isRecording) return;
    _isRecordingPaused = true;
    notifyListeners();
  }

  /// Resumes the paused track recording
  void resumeTrackRecording() {
    if (!_isRecording) return;
    _isRecordingPaused = false;
    notifyListeners();
  }

  /// Discards the current recording session and clears recorded points
  void discardTrackRecording() {
    _isRecording = false;
    _isRecordingPaused = false;
    _recordingTimer?.cancel();
    _recordingTimer = null;
    _recordingDuration = Duration.zero;
    _recordedDistanceMeters = 0.0;
    _recordedElevationGainM = 0.0;
    _recordedTrackPoints.clear();
    _recordedBreadcrumbs.clear();
    notifyListeners();
  }

  @visibleForTesting
  void addTrackPointForTesting(RecordedTrackPoint pt) {
    _recordedTrackPoints.add(pt);
    _recordedBreadcrumbs.add(pt.point);
    notifyListeners();
  }

  /// Finalizes the current recording session, builds a RouteModel, saves it as GPX to disk and offline routes
  Future<RouteModel?> saveRecordedTrack({
    required String name,
    ActivityType? activityType,
  }) async {
    final activity = activityType ?? _activityType;
    final trackName = name.trim().isEmpty
        ? 'Recorded Track ${DateTime.now().toString().substring(0, 16)}'
        : name.trim();

    final pointsToSave = List<RecordedTrackPoint>.from(_recordedTrackPoints);
    if (pointsToSave.isEmpty && _recordedBreadcrumbs.isNotEmpty) {
      final now = DateTime.now();
      for (final pt in _recordedBreadcrumbs) {
        pointsToSave.add(RecordedTrackPoint(
          point: pt,
          elevation: _currentData.currentElevationM,
          speedKmH: _currentData.currentSpeedKmH,
          timestamp: now,
        ));
      }
    }

    if (pointsToSave.isEmpty && _lastKnownGpsPosition != null) {
      pointsToSave.add(RecordedTrackPoint(
        point: _lastKnownGpsPosition!,
        elevation: _currentData.currentElevationM,
        speedKmH: _currentData.currentSpeedKmH,
        timestamp: DateTime.now(),
      ));
    }

    if (pointsToSave.isEmpty) {
      discardTrackRecording();
      return null;
    }

    final escapedName = GpxParser.escapeXml(trackName);
    final buffer = StringBuffer();
    buffer.writeln('<?xml version="1.0" encoding="UTF-8"?>');
    buffer.writeln('<gpx version="1.1" creator="TrailPulse Telemetry OS" xmlns="http://www.topografix.com/GPX/1/1">');
    buffer.writeln('  <metadata>');
    buffer.writeln('    <name>$escapedName</name>');
    buffer.writeln('    <time>${DateTime.now().toUtc().toIso8601String()}</time>');
    buffer.writeln('  </metadata>');
    buffer.writeln('  <trk>');
    buffer.writeln('    <name>$escapedName</name>');
    buffer.writeln('    <type>${activity.name}</type>');
    buffer.writeln('    <trkseg>');
    for (final pt in pointsToSave) {
      buffer.writeln('      <trkpt lat="${pt.point.latitude}" lon="${pt.point.longitude}">');
      buffer.writeln('        <ele>${pt.elevation.toStringAsFixed(1)}</ele>');
      buffer.writeln('        <time>${pt.timestamp.toUtc().toIso8601String()}</time>');
      buffer.writeln('      </trkpt>');
    }
    buffer.writeln('    </trkseg>');
    buffer.writeln('  </trk>');
    buffer.writeln('</gpx>');

    final parsedRoute = GpxParser.parseGpx(
      buffer.toString(),
      defaultActivity: activity,
      fallbackName: trackName,
    );

    final route = parsedRoute.copyWith(
      id: 'recorded_${DateTime.now().millisecondsSinceEpoch}',
      name: trackName,
      activityType: activity,
      isGpx: true,
    );

    await saveRouteOffline(route);

    _isRecording = false;
    _isRecordingPaused = false;
    _recordingTimer?.cancel();
    _recordingTimer = null;
    _recordingDuration = Duration.zero;
    _recordedDistanceMeters = 0.0;
    _recordedElevationGainM = 0.0;
    _recordedTrackPoints.clear();
    _recordedBreadcrumbs.clear();
    notifyListeners();

    return route;
  }

  void toggleRecording() {
    if (_isRecording) {
      if (_isRecordingPaused) {
        resumeTrackRecording();
      } else {
        pauseTrackRecording();
      }
    } else {
      startTrackRecording();
    }
  }

  void _initTelemetryFromRoute(RouteModel route, {double initialDistanceKm = 0.0}) {
    final distTraveled = initialDistanceKm.clamp(0.0, route.totalDistanceKm);
    final distLeft = math.max(0.0, route.totalDistanceKm - distTraveled);
    final progress = route.totalDistanceKm > 0 ? (distTraveled / route.totalDistanceKm) : 0.0;

    final (apex, maxGrade) = _extractApexAndMaxGrade(route);
    final (curEle, curGrade) = interpolateElevationAndGrade(route.elevationProfile, distTraveled);
    final ascentLeft = computeRemainingAscent(route.elevationProfile, distTraveled, curEle);
    final (gpsPos, heading) = _interpolateGpsPosition(
      route.coordinates,
      progress,
      _currentData.currentHeadingDegrees,
    );

    final userLat = _lastKnownGpsPosition?.latitude ?? (route.coordinates.isNotEmpty ? route.coordinates.first.latitude : gpsPos.latitude);
    final userLon = _lastKnownGpsPosition?.longitude ?? (route.coordinates.isNotEmpty ? route.coordinates.first.longitude : gpsPos.longitude);

    _currentData = _currentData.copyWith(
      currentSpeedKmH: 0.0,
      avgSpeedKmH: 0.0,
      maxSpeedKmH: 0.0,
      currentElevationM: double.parse(curEle.toStringAsFixed(1)),
      currentGradePercent: double.parse(curGrade.toStringAsFixed(1)),
      vamAscentRateMh: 0,
      apexElevationM: apex,
      maxGradePercent: double.parse(maxGrade.toStringAsFixed(1)),
      ascentRemainingM: double.parse(ascentLeft.toStringAsFixed(0)),
      totalDistanceKm: route.totalDistanceKm,
      distanceTraveledKm: double.parse(distTraveled.toStringAsFixed(2)),
      distanceRemainingKm: double.parse(distLeft.toStringAsFixed(1)),
      etaFormatted: '--:--',
      currentLatitude: userLat,
      currentLongitude: userLon,
      currentHeadingDegrees: heading,
      heartRateBpm: null,
      heartRateZone: 'STANDBY',
      isHeartRatePeakAlert: false,
      cadenceRpm: null,
      powerWatts: null,
      powerFtpPercent: 0,
      wattsPerKg: null,
    );
  }

  double _simDistanceTraveledKm = 0.0;

  /// High-fidelity telemetry simulator (5Hz - 200ms) to animate HUD & 3D Cockpit
  void startSimulation() {
    _simulationTimer?.cancel();
    _simDistanceTraveledKm = _currentData.distanceTraveledKm;
    _simulationTimer = Timer.periodic(const Duration(milliseconds: 200), (timer) {
      if ((_navigationState != NavigationState.active && !_isRecording) || _activeRoute == null) return;
      _simStep += 0.05;

      final isCycling = _activityType == ActivityType.cycling;
      final profile = _activeRoute!.elevationProfile;
      final coords = _activeRoute!.coordinates;
      final totalDist = _activeRoute!.totalDistanceKm;

      // 1. Current slope estimation for physics response
      final currentDistance = _simDistanceTraveledKm;
      final (currentElevation, currentGrade) = interpolateElevationAndGrade(profile, currentDistance);

      // 2. Realistic dynamics oscillations based on activity & slope pitch
      final baseSpeed = isCycling ? 28.0 : 4.4;
      final gradeSpeedFactor = isCycling
          ? (1.0 - (currentGrade / 24.0)).clamp(0.35, 1.8)
          : (1.0 - (currentGrade / 30.0)).clamp(0.5, 1.4);

      final speedWobble = math.sin(_simStep) * (isCycling ? 1.5 : 0.25) +
          (math.Random().nextDouble() - 0.5) * 0.15;
      final currentSpeed = ((baseSpeed * gradeSpeedFactor) + speedWobble).clamp(
        isCycling ? 8.0 : 1.5,
        isCycling ? 65.0 : 7.8,
      );

      // 3. Distance & Elevation progression along route
      _simDistanceTraveledKm += (currentSpeed / 3600.0) * 0.2;
      if (totalDist > 0 && _simDistanceTraveledKm >= totalDist) {
        _simDistanceTraveledKm = 0.0; // Loop seamlessly for continuous HUD preview
        _turnEngine.initRoute(_activeRoute!);
      }
      final nextDistanceTraveled = _simDistanceTraveledKm;
      final distanceLeft = math.max(0.0, totalDist - nextDistanceTraveled);
      final progress = totalDist > 0 ? (nextDistanceTraveled / totalDist).clamp(0.0, 1.0) : 0.0;

      // Update turn navigation engine with simulated progress
      _turnEngine.updateProgress(
        distanceTraveledM: nextDistanceTraveled * 1000.0,
        isOffRoute: false,
        activityType: _activityType,
      );

      // 4. Update elevation, slope, remaining ascent at new distance
      final (nextEle, nextGrade) = interpolateElevationAndGrade(profile, nextDistanceTraveled);
      final remainingAscent = computeRemainingAscent(profile, nextDistanceTraveled, nextEle);
      final climbed = computeClimbedSoFar(profile, nextDistanceTraveled);
      _sessionClimbedM = climbed;
      _lastTrackedElevation = nextEle;
      final (apex, maxGrade) = _extractApexAndMaxGrade(_activeRoute!);
      final vam = _calculateVam(currentSpeed, nextGrade);
      final (gpsPos, heading) = _interpolateGpsPosition(coords, progress, _currentData.currentHeadingDegrees);
      final eta = _formatEta(distanceLeft, currentSpeed, _activityType);

      if (_isRecording && !_isRecordingPaused) {
        if (_recordedBreadcrumbs.isEmpty ||
            const Distance().as(LengthUnit.Meter, _recordedBreadcrumbs.last, gpsPos) >= 3.0) {
          final distM = _recordedBreadcrumbs.isEmpty ? 0.0 : const Distance().as(LengthUnit.Meter, _recordedBreadcrumbs.last, gpsPos);
          _recordedDistanceMeters += distM;
          if (_recordedTrackPoints.isNotEmpty && nextEle > _recordedTrackPoints.last.elevation) {
            _recordedElevationGainM += (nextEle - _recordedTrackPoints.last.elevation);
          }
          _recordedBreadcrumbs.add(gpsPos);
          _recordedTrackPoints.add(RecordedTrackPoint(
            point: gpsPos,
            elevation: nextEle,
            speedKmH: currentSpeed,
            timestamp: DateTime.now(),
          ));
        }
      }

      // 5. Bio-mechanical exertion responsive to slope incline
      final effortFactor = (1.0 + (nextGrade / 14.0)).clamp(0.7, 1.65);

      final hrBase = isCycling ? 152 : 138;
      final hr = ((hrBase * effortFactor) + (math.sin(_simStep * 0.8) * 3)).round().clamp(100, 195);
      final isPeakHr = hr >= (isCycling ? 174 : 165);
      final hrZone = hr >= (isCycling ? 174 : 165)
          ? 'Z5 PEAK'
          : hr >= 160
              ? 'Z4 THRESHOLD'
              : hr >= 145
                  ? 'Z3 TEMPO'
                  : hr >= 130
                      ? 'Z2 ENDURANCE'
                      : 'Z1 RECOVERY';

      final cadenceBase = isCycling ? 88 : 110;
      final cadence = ((cadenceBase / (effortFactor > 1.15 ? 1.12 : 1.0)) + (math.cos(_simStep * 1.2) * 2)).round().clamp(50, 130);

      final powerBase = isCycling ? 245 : 125;
      final power = ((powerBase * effortFactor) + (math.sin(_simStep * 1.5) * 15)).round().clamp(
        isCycling ? 120 : 60,
        isCycling ? 550 : 250,
      );
      final ftpPercent = ((power / (isCycling ? 275.0 : 130.0)) * 100).round();
      final wKg = double.parse((power / 72.0).toStringAsFixed(1));

      _currentData = _currentData.copyWith(
        currentSpeedKmH: double.parse(currentSpeed.toStringAsFixed(1)),
        avgSpeedKmH: isCycling ? 23.8 : 3.8,
        maxSpeedKmH: isCycling ? 58.4 : 7.2,
        currentElevationM: double.parse(nextEle.toStringAsFixed(1)),
        currentGradePercent: double.parse(nextGrade.toStringAsFixed(1)),
        vamAscentRateMh: vam,
        apexElevationM: apex,
        maxGradePercent: double.parse(maxGrade.toStringAsFixed(1)),
        ascentRemainingM: double.parse(remainingAscent.toStringAsFixed(0)),
        heartRateBpm: hr,
        heartRateZone: hrZone,
        isHeartRatePeakAlert: isPeakHr,
        cadenceRpm: cadence,
        powerWatts: power,
        powerFtpPercent: ftpPercent,
        wattsPerKg: wKg,
        distanceTraveledKm: double.parse(nextDistanceTraveled.toStringAsFixed(2)),
        distanceRemainingKm: double.parse(distanceLeft.toStringAsFixed(1)),
        totalDistanceKm: totalDist,
        etaFormatted: eta,
        currentLatitude: gpsPos.latitude,
        currentLongitude: gpsPos.longitude,
        currentHeadingDegrees: heading,
      );

      notifyListeners();
    });
  }

  static (double elevation, double grade) interpolateElevationAndGrade(
    List<ElevationPoint> profile,
    double distKm,
  ) {
    if (profile.isEmpty) return (1000.0, 0.0);
    if (distKm <= profile.first.distanceKm) {
      return (profile.first.elevationM, profile.first.gradePercent);
    }
    if (distKm >= profile.last.distanceKm) {
      return (profile.last.elevationM, profile.last.gradePercent);
    }

    for (int i = 0; i < profile.length - 1; i++) {
      final p1 = profile[i];
      final p2 = profile[i + 1];
      if (distKm >= p1.distanceKm && distKm <= p2.distanceKm) {
        final span = p2.distanceKm - p1.distanceKm;
        final t = span > 0 ? (distKm - p1.distanceKm) / span : 0.0;
        final ele = p1.elevationM + t * (p2.elevationM - p1.elevationM);
        final grade = p1.gradePercent + t * (p2.gradePercent - p1.gradePercent);
        return (ele, grade);
      }
    }
    return (profile.last.elevationM, profile.last.gradePercent);
  }

  static double computeRemainingAscent(
    List<ElevationPoint> profile,
    double currentDistKm,
    double currentEle,
  ) {
    if (profile.isEmpty) return 0.0;
    double remainingAscent = 0.0;
    double lastElevation = currentEle;

    for (final p in profile) {
      if (p.distanceKm > currentDistKm) {
        if (p.elevationM > lastElevation) {
          remainingAscent += (p.elevationM - lastElevation);
        }
        lastElevation = p.elevationM;
      }
    }
    return remainingAscent;
  }

  static double computeClimbedSoFar(
    List<ElevationPoint> profile,
    double currentDistKm,
  ) {
    if (profile.isEmpty || currentDistKm <= 0.0) return 0.0;
    double climbed = 0.0;
    double lastElevation = profile.first.elevationM;

    for (int i = 0; i < profile.length; i++) {
      final p = profile[i];
      if (p.distanceKm <= currentDistKm) {
        if (p.elevationM > lastElevation) {
          climbed += (p.elevationM - lastElevation);
        }
        lastElevation = p.elevationM;
      } else {
        // Interpolate elevation at currentDistKm
        final (curEle, _) = interpolateElevationAndGrade(profile, currentDistKm);
        if (curEle > lastElevation) {
          climbed += (curEle - lastElevation);
        }
        break;
      }
    }
    return climbed;
  }

  static double computeSegmentGrade(ElevationPoint p1, ElevationPoint p2) {
    final segDist = math.max(0.0, p2.distanceKm - p1.distanceKm);
    final distMeters = segDist * 1000.0;
    final eleDelta = p2.elevationM - p1.elevationM;
    if (p1.gradePercent != 0.0 || p2.gradePercent != 0.0) {
      return (p1.gradePercent + p2.gradePercent) / 2.0;
    } else if (distMeters > 0) {
      return (eleDelta / distMeters) * 100.0;
    }
    return 0.0;
  }

  static SlopeZoneDistribution computeSlopeDistribution(
    List<ElevationPoint> profile,
    double totalDistanceKm,
  ) {
    if (profile.length < 2) {
      return const SlopeZoneDistribution.empty();
    }

    double flatKm = 0.0;
    double moderateKm = 0.0;
    double steepKm = 0.0;
    double extremeKm = 0.0;

    for (int i = 0; i < profile.length - 1; i++) {
      final p1 = profile[i];
      final p2 = profile[i + 1];
      final segDist = math.max(0.0, p2.distanceKm - p1.distanceKm);
      if (segDist <= 0) continue;

      final segGrade = computeSegmentGrade(p1, p2);

      if (segGrade < 4.0) {
        flatKm += segDist;
      } else if (segGrade < 8.0) {
        moderateKm += segDist;
      } else if (segGrade < 15.0) {
        steepKm += segDist;
      } else {
        extremeKm += segDist;
      }
    }

    final totalProfileKm = flatKm + moderateKm + steepKm + extremeKm;
    final baseDist = totalProfileKm > 0 ? totalProfileKm : (totalDistanceKm > 0 ? totalDistanceKm : 1.0);

    return SlopeZoneDistribution(
      flatRollersPercentage: (flatKm / baseDist).clamp(0.0, 1.0),
      moderateClimbPercentage: (moderateKm / baseDist).clamp(0.0, 1.0),
      steepAlpinePercentage: (steepKm / baseDist).clamp(0.0, 1.0),
      extremeWallPercentage: (extremeKm / baseDist).clamp(0.0, 1.0),
      flatRollersKm: double.parse(flatKm.toStringAsFixed(1)),
      moderateClimbKm: double.parse(moderateKm.toStringAsFixed(1)),
      steepAlpineKm: double.parse(steepKm.toStringAsFixed(1)),
      extremeWallKm: double.parse(extremeKm.toStringAsFixed(1)),
      totalDistanceKm: double.parse(baseDist.toStringAsFixed(1)),
    );
  }

  /// Calculates slope distribution directly from a RouteModel.
  /// Uses RouteModel.sampleSchauinsland() if route is null.
  static SlopeZoneDistribution computeSlopeDistributionForRoute(RouteModel? route) {
    final effectiveRoute = route ?? RouteModel.sampleSchauinsland();
    if (effectiveRoute.elevationProfile.isEmpty) {
      return const SlopeZoneDistribution.empty();
    }
    return computeSlopeDistribution(
      effectiveRoute.elevationProfile,
      effectiveRoute.totalDistanceKm,
    );
  }

  static (LatLng position, double heading) _interpolateGpsPosition(
    List<LatLng> coords,
    double progress,
    double fallbackHeading,
  ) {
    if (coords.isEmpty) {
      return (const LatLng(47.912, 7.898), fallbackHeading);
    }
    if (coords.length == 1) {
      return (coords.first, fallbackHeading);
    }

    final pClamped = progress.clamp(0.0, 1.0);
    final idxFloat = pClamped * (coords.length - 1);
    final idx = idxFloat.floor();
    final t = idxFloat - idx;

    if (idx >= coords.length - 1) {
      final heading = _calculateBearing(coords[coords.length - 2], coords.last);
      return (coords.last, heading);
    }

    final p1 = coords[idx];
    final p2 = coords[idx + 1];
    final lat = p1.latitude + t * (p2.latitude - p1.latitude);
    final lon = p1.longitude + t * (p2.longitude - p1.longitude);
    final heading = _calculateBearing(p1, p2);
    return (LatLng(lat, lon), heading);
  }

  static double _calculateBearing(LatLng start, LatLng end) =>
      TurnNavigationEngine.calculateBearing(start, end);

  static (double apex, double maxGrade) _extractApexAndMaxGrade(RouteModel route) {
    double apex = route.maxElevationM;
    double maxGrade = 0.0;
    for (final pt in route.elevationProfile) {
      if (pt.elevationM > apex) apex = pt.elevationM;
      if (pt.gradePercent > maxGrade) maxGrade = pt.gradePercent;
    }
    if (maxGrade == 0.0) maxGrade = 12.0;
    return (apex, maxGrade);
  }

  static int _calculateVam(double speedKmH, double gradePercent) {
    if (gradePercent <= 0) return 0;
    return (speedKmH * (gradePercent / 100.0) * 1000.0).round();
  }

  static String _formatEta(double distLeftKm, double currentSpeedKmH, ActivityType activity) {
    final minSpeed = activity == ActivityType.cycling ? 15.0 : 3.0;
    final speed = currentSpeedKmH > 1.0 ? currentSpeedKmH : minSpeed;
    final minutesRemaining = (distLeftKm / speed) * 60;
    final targetTime = DateTime.now().add(Duration(minutes: minutesRemaining.round()));
    final hour = targetTime.hour;
    final minute = targetTime.minute.toString().padLeft(2, '0');
    final amPm = hour >= 12 ? 'PM' : 'AM';
    final formattedHour = hour == 0 ? 12 : (hour > 12 ? hour - 12 : hour);
    return '$formattedHour:$minute $amPm';
  }

  /// Initializes live hardware GPS tracking from the device sensor
  Future<void> initGpsTracking({bool force = false}) async {
    if (_gpsSubscription != null && !force) return;
    if (force) {
      await _gpsSubscription?.cancel();
      _gpsSubscription = null;
    }

    try {
      // 1. Instant fix from last known position (sub-second)
      final lastKnown = await Geolocator.getLastKnownPosition();
      if (lastKnown != null && _lastKnownGpsPosition == null) {
        _onGpsPositionUpdate(lastKnown);
      }

      // 2. Fresh high-accuracy fix
      final initialFix = await LocationService.getCurrentPosition();
      if (initialFix != null) {
        _onGpsPositionUpdate(initialFix);
      }

      // 3. Continuous real-time GPS stream (distanceFilter: 0 for continuous telemetry updates)
      _gpsSubscription = LocationService.getPositionStream(distanceFilterMeters: 0).listen(
        (pos) {
          _onGpsPositionUpdate(pos);
        },
        onError: (err) {
          debugPrint('[TelemetryService] GPS stream error: $err');
          _isGpsActive = false;
          _gpsSubscription?.cancel();
          _gpsSubscription = null;
          notifyListeners();
        },
      );
      _isGpsActive = true;
      notifyListeners();
    } catch (e) {
      debugPrint('[TelemetryService] Error initializing GPS tracking: $e');
    }
  }

  void _onGpsPositionUpdate(Position pos) {
    // When real device GPS fix is received, stop synthetic simulation immediately
    if (_simulationTimer != null && _simulationTimer!.isActive) {
      stopSimulation();
    }

    final userGps = LatLng(pos.latitude, pos.longitude);
    _lastKnownGpsPosition = userGps;

    // Real GPS speed in km/h (speed is in m/s from Geolocator)
    final rawSpeedKmH = pos.speed * 3.6;
    // Suppress GPS jitter/drift when stationary (< 0.8 km/h or negative)
    final realSpeedKmH = (rawSpeedKmH >= 0.8 && pos.speed >= 0) ? rawSpeedKmH : 0.0;

    if (realSpeedKmH > 0) {
      if (realSpeedKmH > _sessionMaxSpeedKmH) {
        _sessionMaxSpeedKmH = realSpeedKmH;
      }
      _sessionSpeedSumKmH += realSpeedKmH;
      _sessionSpeedSamples++;
    }
    final realAvgSpeedKmH = _sessionSpeedSamples > 0
        ? double.parse((_sessionSpeedSumKmH / _sessionSpeedSamples).toStringAsFixed(1))
        : _currentData.avgSpeedKmH;
    final realMaxSpeedKmH = _sessionMaxSpeedKmH > 0
        ? double.parse(_sessionMaxSpeedKmH.toStringAsFixed(1))
        : _currentData.maxSpeedKmH;

    // Record breadcrumb path and track points while recording is engaged
    if (_isRecording && !_isRecordingPaused) {
      final now = DateTime.now();
      if (_recordedBreadcrumbs.isEmpty) {
        _recordedBreadcrumbs.add(userGps);
        _recordedTrackPoints.add(RecordedTrackPoint(
          point: userGps,
          elevation: pos.altitude,
          speedKmH: realSpeedKmH,
          timestamp: now,
        ));
      } else {
        final distM = const Distance().as(LengthUnit.Meter, _recordedBreadcrumbs.last, userGps);
        if (distM >= 3.0) {
          _recordedDistanceMeters += distM;
          if (_recordedTrackPoints.isNotEmpty && pos.altitude > _recordedTrackPoints.last.elevation) {
            _recordedElevationGainM += (pos.altitude - _recordedTrackPoints.last.elevation);
          }
          _recordedBreadcrumbs.add(userGps);
          _recordedTrackPoints.add(RecordedTrackPoint(
            point: userGps,
            elevation: pos.altitude,
            speedKmH: realSpeedKmH,
            timestamp: now,
          ));
        }
      }
    }

    final realEle = pos.altitude;
    final realHeading = pos.heading >= 0 ? pos.heading : _currentData.currentHeadingDegrees;

    if (_activeRoute != null && _activeRoute!.coordinates.isNotEmpty) {
      final projection = LocationService.projectOntoRoute(userGps, _activeRoute!.coordinates);
      final (curEle, curGrade) = interpolateElevationAndGrade(
        _activeRoute!.elevationProfile,
        projection.distanceTraveledKm,
      );
      final climbed = computeClimbedSoFar(
        _activeRoute!.elevationProfile,
        projection.distanceTraveledKm,
      );
      _sessionClimbedM = climbed;
      _lastTrackedElevation = curEle;
      final ascentLeft = computeRemainingAscent(
        _activeRoute!.elevationProfile,
        projection.distanceTraveledKm,
        curEle,
      );
      final (apex, maxGrade) = _extractApexAndMaxGrade(_activeRoute!);
      final vam = _calculateVam(realSpeedKmH, curGrade);
      final eta = _formatEta(projection.distanceRemainingKm, realSpeedKmH, _activityType);
      final isOff = projection.distanceOffRouteMeters > 40;
      if (isNavigationActive) {
        _turnEngine.updateProgress(
          distanceTraveledM: projection.distanceTraveledKm * 1000.0,
          isOffRoute: isOff,
          activityType: _activityType,
        );
      }

      _currentData = _currentData.copyWith(
        currentLatitude: pos.latitude,
        currentLongitude: pos.longitude,
        currentHeadingDegrees: realHeading,
        currentSpeedKmH: double.parse(realSpeedKmH.toStringAsFixed(1)),
        avgSpeedKmH: realAvgSpeedKmH,
        maxSpeedKmH: realMaxSpeedKmH,
        currentElevationM: realEle > 0 ? double.parse(realEle.toStringAsFixed(1)) : curEle,
        currentGradePercent: double.parse(curGrade.toStringAsFixed(1)),
        distanceTraveledKm: double.parse(projection.distanceTraveledKm.toStringAsFixed(2)),
        distanceRemainingKm: double.parse(projection.distanceRemainingKm.toStringAsFixed(1)),
        totalDistanceKm: _activeRoute!.totalDistanceKm,
        ascentRemainingM: double.parse(ascentLeft.toStringAsFixed(0)),
        apexElevationM: apex,
        maxGradePercent: double.parse(maxGrade.toStringAsFixed(1)),
        vamAscentRateMh: vam,
        etaFormatted: eta,
        isOffRoute: isOff,
        crossTrackDistanceM: double.parse(projection.distanceOffRouteMeters.toStringAsFixed(1)),
        gpsAccuracyM: double.parse(pos.accuracy.toStringAsFixed(1)),
        // Biometrics remain in standby awaiting smartwatch pairing
        heartRateBpm: null,
        heartRateZone: 'STANDBY',
        cadenceRpm: null,
        powerWatts: null,
        wattsPerKg: null,
      );
    } else {
      if (realEle > 0 && _lastTrackedElevation > 0 && realEle > _lastTrackedElevation) {
        _sessionClimbedM += (realEle - _lastTrackedElevation);
      }
      _lastTrackedElevation = realEle;

      _currentData = _currentData.copyWith(
        currentLatitude: pos.latitude,
        currentLongitude: pos.longitude,
        currentHeadingDegrees: realHeading,
        currentSpeedKmH: double.parse(realSpeedKmH.toStringAsFixed(1)),
        avgSpeedKmH: realAvgSpeedKmH,
        maxSpeedKmH: realMaxSpeedKmH,
        currentElevationM: double.parse(realEle.toStringAsFixed(1)),
        currentGradePercent: 0.0,
        distanceTraveledKm: double.parse((_recordedDistanceMeters / 1000.0).toStringAsFixed(2)),
        distanceRemainingKm: 0.0,
        gpsAccuracyM: double.parse(pos.accuracy.toStringAsFixed(1)),
        heartRateBpm: null,
        heartRateZone: 'STANDBY',
        cadenceRpm: null,
        powerWatts: null,
        wattsPerKg: null,
      );
    }

    notifyListeners();
  }

  void stopSimulation() {
    _simulationTimer?.cancel();
    _simulationTimer = null;
  }

  @override
  void dispose() {
    _turnEngine.dispose();
    _gpsSubscription?.cancel();
    _recordingTimer?.cancel();
    stopSimulation();
    super.dispose();
  }
}
