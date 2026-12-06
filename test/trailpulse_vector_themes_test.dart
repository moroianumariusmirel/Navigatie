import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;
import 'package:flutter_test/flutter_test.dart';
import 'package:pmtiles/pmtiles.dart';
import 'package:trailpulse/core/maps/trailpulse_vector_themes.dart';
import 'package:trailpulse/core/offline/contour_pmtiles_builder.dart';
import 'package:trailpulse/core/offline/offline_download_service.dart';
import 'package:trailpulse/core/offline/offline_tile_manager.dart';
import 'package:vector_tile_renderer/vector_tile_renderer.dart' as vtr;
import 'package:vector_tile_renderer/src/tileset.dart' as vtr_tileset;
import 'package:vector_tile_renderer/src/tile_source.dart' as vtr_source;
import 'package:vector_tile_renderer/src/model/tile_model.dart' as vtr_model;
import 'package:vector_tile_renderer/src/model/geometry_model.dart' as vtr_geom;

void main() {
  group('TrailPulseVectorThemes Tests', () {
    test('outdoorLight theme compiles successfully with and without contours', () {
      final baseTheme = TrailPulseVectorThemes.outdoorLight(hasContours: false);
      expect(baseTheme, isNotNull);
      expect(baseTheme.tileSources.contains('contours'), isFalse);
      expect(baseTheme.layers.any((l) => l.id.startsWith('tp_contours')), isFalse);

      final contourTheme = TrailPulseVectorThemes.outdoorLight(hasContours: true);
      expect(contourTheme, isNotNull);
      expect(contourTheme.tileSources.contains('contours'), isTrue);
      expect(contourTheme.layers.any((l) => l.id.startsWith('tp_contours')), isTrue);

      final layerIds = contourTheme.layers.map((l) => l.id).toSet();

      // Background & Terrain
      expect(layerIds.contains('tp_background'), isTrue);
      expect(layerIds.contains('tp_earth'), isTrue);
      expect(layerIds.contains('tp_landuse_nature'), isTrue);
      expect(layerIds.contains('tp_water'), isTrue);
      expect(layerIds.contains('tp_water_lines'), isTrue);
      expect(layerIds.contains('tp_buildings'), isTrue);

      // Elevation Contours (20m, 50m, 100m, labels)
      expect(layerIds.contains('tp_contours_20m'), isTrue);
      expect(layerIds.contains('tp_contours_50m'), isTrue);
      expect(layerIds.contains('tp_contours_100m'), isTrue);
      expect(layerIds.contains('tp_contours_labels'), isTrue);

      // Full Roads Hierarchy
      expect(layerIds.contains('tp_roads_highway'), isTrue);
      expect(layerIds.contains('tp_roads_highway_casing'), isTrue);
      expect(layerIds.contains('tp_roads_major'), isTrue);
      expect(layerIds.contains('tp_roads_major_casing'), isTrue);
      expect(layerIds.contains('tp_roads_medium'), isTrue);
      expect(layerIds.contains('tp_roads_medium_casing'), isTrue);
      expect(layerIds.contains('tp_roads_minor'), isTrue);
      expect(layerIds.contains('tp_roads_minor_casing'), isTrue);
      expect(layerIds.contains('tp_roads_cycleway'), isTrue);
      expect(layerIds.contains('tp_roads_track'), isTrue);
      expect(layerIds.contains('tp_roads_path'), isTrue);

      // Labels
      expect(layerIds.contains('tp_places'), isTrue);
      expect(layerIds.contains('tp_roads_labels'), isTrue);
    });

    test('tacticalDark theme compiles successfully and defines high-contrast layers', () {
      final darkTheme = TrailPulseVectorThemes.tacticalDark(hasContours: true);
      expect(darkTheme, isNotNull);
      expect(darkTheme.layers.length, greaterThanOrEqualTo(8));

      final layerIds = darkTheme.layers.map((l) => l.id).toSet();
      expect(layerIds.contains('tp_dark_background'), isTrue);
      expect(layerIds.contains('tp_dark_earth'), isTrue);
      expect(layerIds.contains('tp_dark_contours_100m'), isTrue);
      expect(layerIds.contains('tp_dark_roads_minor'), isTrue);
      expect(layerIds.contains('tp_dark_roads_medium'), isTrue);
      expect(layerIds.contains('tp_dark_roads_major'), isTrue);
      expect(layerIds.contains('tp_dark_roads_highway'), isTrue);
    });

    test('outdoorLight caches instances in memory', () {
      final t1 = TrailPulseVectorThemes.outdoorLight();
      final t2 = TrailPulseVectorThemes.outdoorLight();
      expect(identical(t1, t2), isTrue);

      final tc1 = TrailPulseVectorThemes.outdoorLight(hasContours: true);
      final tc2 = TrailPulseVectorThemes.outdoorLight(hasContours: true);
      expect(identical(tc1, tc2), isTrue);
      expect(identical(t1, tc1), isFalse);
    });

    test('outdoorLight renders into PictureRecorder without crashing', () async {
      final theme = TrailPulseVectorThemes.outdoorLight(hasContours: false);

      // Create a synthetic tile with major and minor road features
      final tileModel = vtr_model.Tile(layers: [
        vtr_model.TileLayer(
          name: 'roads',
          extent: 4096,
          features: [
            vtr_model.TileFeature(
              type: vtr_model.TileFeatureType.linestring,
              properties: {'kind': 'major_road', 'name': 'DN1'},
              lines: [
                vtr_geom.TileLine([
                  const Point<double>(0.0, 0.0),
                  const Point<double>(4096.0, 4096.0),
                ])
              ],
              points: null,
              polygons: null,
            ),
            vtr_model.TileFeature(
              type: vtr_model.TileFeatureType.linestring,
              properties: {'kind': 'minor_road', 'name': 'Strada Lunga'},
              lines: [
                vtr_geom.TileLine([
                  const Point<double>(0.0, 2048.0),
                  const Point<double>(4096.0, 2048.0),
                ])
              ],
              points: null,
              polygons: null,
            ),
          ],
        ),
      ]);

      final tileset = vtr_tileset.Tileset({'protomaps': tileModel});
      final tileSource = vtr_source.TileSource(tileset: tileset);

      final renderer = vtr.Renderer(theme: theme);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);

      // Verify rendering at zoom 12 (Romania Master level)
      renderer.render(canvas, tileSource, zoom: 12.0, rotation: 0.0, zoomScaleFactor: 1.0);
      final pic = recorder.endRecording();
      final img = await pic.toImage(256, 256);
      expect(img.width, equals(256));
      expect(img.height, equals(256));
    });

    test('ContourPmtilesBuilder generates valid companion .contours.pmtiles and renders contours', () async {
      expect(
        ContourPmtilesBuilder.companionPathFor('/maps/ro_bucegi_brasov.pmtiles'),
        equals('/maps/ro_bucegi_brasov.contours.pmtiles'),
      );

      const region = OfflineMapRegion(
        id: 'test_bucegi',
        countryId: 'ro',
        countryName: 'Romania',
        countryFlag: '🇷🇴',
        name: 'Bucegi Test',
        description: 'Bucegi test bounds',
        sizeMb: 5.0,
        minLat: 45.38,
        minLon: 25.42,
        maxLat: 45.46,
        maxLon: 25.52,
      );

      final pmtilesBytes = ContourPmtilesBuilder.buildContoursPmtilesBytes(
        name: region.name,
        minLat: region.minLat,
        minLon: region.minLon,
        maxLat: region.maxLat,
        maxLon: region.maxLon,
        requestedMaxZoom: 12,
      );
      expect(pmtilesBytes.length, greaterThan(512));

      final tempDir = Directory.systemTemp.createTempSync('contours_pmtiles_test_');
      try {
        final file = File('${tempDir.path}/test_bucegi.contours.pmtiles');
        file.writeAsBytesSync(pmtilesBytes, flush: true);

        expect(OfflineDownloadService.isValidPmtilesFile(file), isTrue);

        final archive = await PmTilesArchive.fromFile(file);
        try {
          expect(archive.header.tileType, equals(TileType.mvt));
          expect(archive.header.minZoom, equals(9));
          expect(archive.header.maxZoom, equals(15));

          // Decode an MVT contour tile and verify 'contours' layer with 'ele' & 'nth'
          final mvtBytes = ContourPmtilesBuilder.buildContourMvtTile(12, 2337, 1475);
          expect(mvtBytes, isNotEmpty);

          final vectorTile = vtr.VectorTileReader().read(mvtBytes);
          final theme = TrailPulseVectorThemes.outdoorLight(hasContours: true);
          final contourTileModel = vtr.TileFactory(theme, const vtr.Logger.noop())
              .createTileData(vectorTile)
              .toTile();
          final contoursLayer = contourTileModel.layers.firstWhere((l) => l.name == 'contours');
          expect(contoursLayer.features, isNotEmpty);
          expect(contoursLayer.features.first.properties.containsKey('ele'), isTrue);
          expect(contoursLayer.features.first.properties.containsKey('nth'), isTrue);

          // Render combined protomaps + contours sources with outdoorLight theme
          final tileset = vtr_tileset.Tileset({
            'protomaps': vtr_model.Tile(layers: const []),
            'contours': contourTileModel,
          });
          final tileSource = vtr_source.TileSource(tileset: tileset);
          final renderer = vtr.Renderer(theme: theme);
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder);
          renderer.render(canvas, tileSource, zoom: 12.0, rotation: 0.0, zoomScaleFactor: 1.0);
          final pic = recorder.endRecording();
          final img = await pic.toImage(256, 256);
          expect(img.width, equals(256));
        } finally {
          await archive.close();
        }
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });
  });
}
