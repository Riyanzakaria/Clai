// Paket B (Ronde C4) — Penanda manual Teach-Once menangkap posisi 0:00 saat jeda.
//
// Kontrak yang dikunci:
// (1) Saat pemain JEDA (aliran posisi `positionStream` tidak berdenyut bagi
//     pelanggan baru), mengetuk "Tandai potong dari posisi ini" pada
//     SilenceTeachSheet menangkap `handler.position` sinkron (mis. 14.795 ms →
//     "Potong ditandai dari 0:14"), BUKAN 0:00.
// (2) Ketukan kedua ("Sampai posisi ini") menyimpan ajaran mode manual ke DB,
//     mencatat log `ajaran-potong`, dan menyegarkan rencana `SilenceCutEngine`
//     dengan sumber `'ajaran'`.
// (3) Saat lagu berjalan (posisi berubah di antara dua ketukan), penanda
//     tetap mengikuti posisi terkini pada saat ketukan.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:clai/app.dart';
import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/l10n/app_localizations.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/silence_plan.dart';
import 'package:clai/player/similarity.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/services/observability.dart';
import 'package:clai/ui/silence_teach_sheet.dart';

class _FakeProvider implements MusicProvider {
  @override
  String get id => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  Future<SearchResults> search(String query) async => const SearchResults();
  @override
  Future<List<String>> searchSuggestions(String query) async => const [];
  @override
  Future<ContentPage> getAlbum(String albumId) async =>
      ContentPage(kind: 'album', id: albumId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getPlaylist(String playlistId) async =>
      ContentPage(kind: 'playlist', id: playlistId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getArtist(String artistId) async =>
      ContentPage(kind: 'artist', id: artistId, title: 'x', tracks: const []);
  @override
  Future<List<Track>> getRelated(Track seed) async => const [];
  @override
  Future<List<Track>> getSameArtist(Track seed) async => const [];
  @override
  Future<List<Artist>> getSimilarArtists(Track seed) async => const [];
  @override
  Future<List<Track>> getSameGenre(Track seed) async => const [];
  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async =>
      StreamInfo(
        url: 'https://example.invalid/x',
        mimeType: 'audio/mp4',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async => null;
}

class _FakeSimilarity implements SimilaritySource {
  @override
  Future<List<Track>> sameArtist(Track seed) async => const [];
  @override
  Future<List<Track>> related(Track seed) async => const [];
  @override
  Future<List<Artist>> similarArtists(Track seed) async => const [];
  @override
  Future<List<Track>> artistTopTracks(String artistId) async => const [];
  @override
  Future<List<Track>> sameGenre(Track seed) async => const [];
}

class _StubPositionHandler extends ClaiAudioHandler {
  Duration stubPosition = Duration.zero;
  _StubPositionHandler({
    required super.db,
    required super.provider,
    required super.similaritySource,
  });

  @override
  Duration get position => stubPosition;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('Paket B — penanda manual Teach-Once pada keadaan jeda', () {
    late Directory dir;
    late AppDb db;
    late _StubPositionHandler handler;

    const f3 = Track(
      key: TrackKey('local', '1000000299'),
      title: 'c4-f3-tanpa-hening',
      artistNames: 'Fixture',
      duration: Duration(seconds: 30),
      playableRef: '/nonexistent/c4-f3.wav',
    );

    setUp(() async {
      Observability.instance.entries.clear();
      dir = await Directory.systemTemp.createTemp('paket_b_c4');
      db = AppDb();
      await db.openAt('${dir.path}/t.db');
      await db.saveTrackSilence(
        f3.key,
        durationMs: 30000,
        windows: encodeWindowsDb(List<double>.filled(300, -25)),
        fileSize: 0,
        fileMtime: 0,
      );
      handler = _StubPositionHandler(
        db: db,
        provider: _FakeProvider(),
        similaritySource: _FakeSimilarity(),
      );
      handler.engine.current = f3;
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });

    tearDown(() async {
      await handler.setSilenceEnabled(false);
      await db.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    Widget tree() => ProviderScope(
      overrides: [
        appDbProvider.overrideWithValue(db),
        audioHandlerProvider.overrideWithValue(handler),
      ],
      child: const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: Locale('id'),
        home: Scaffold(body: SilenceTeachSheet(track: f3)),
      ),
    );

    Future<void> untilFound(WidgetTester tester, Finder finder) async {
      for (var i = 0; i < 150; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (finder.evaluate().isNotEmpty) return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await tester.pump();
    }

    testWidgets(
      'jeda tanpa denyut positionStream: tangkap 0:14 lalu simpan daerah manual',
      (tester) async {
        await tester.runAsync(() async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          // Keadaan bangku Butir 4: F3 dijeda di 14.795 ms; positionStream
          // tidak memancarkan peristiwa apa pun setelah lembar dibuka.
          handler.stubPosition = const Duration(milliseconds: 14795);
          await tester.pumpWidget(tree());
          await untilFound(
            tester,
            find.text('Tandai potong dari posisi ini'),
          );

          await tester.tap(find.text('Tandai potong dari posisi ini'));
          await tester.pump();

          expect(find.text('Potong ditandai dari 0:14'), findsOneWidget);
          expect(find.text('Potong ditandai dari 0:00'), findsNothing);
          expect(find.text('Sampai posisi ini'), findsOneWidget);

          // Ketukan kedua menyelesaikan rentang manual [14795, 18500].
          handler.stubPosition = const Duration(milliseconds: 18500);
          await tester.tap(find.text('Sampai posisi ini'));
          await untilFound(tester, find.text('0:14 – 0:18'));

          final saved = await db.trackTeaching(f3.key);
          expect(saved, isNotNull);
          expect(saved!.mode, 'manual');
          expect(handler.silenceEngine.source, 'ajaran');
          expect(handler.silenceEngine.regions, [
            const SilenceRegion(
              startMs: 14795,
              endMs: 18500,
              kind: SilenceKind.middle,
            ),
          ]);
          expect(
            Observability.instance.entries.any(
              (e) =>
                  e.kind == 'ajaran-potong' &&
                  e.detail.contains('mode manual, 1 daerah'),
            ),
            isTrue,
          );
        });
      },
    );

    testWidgets(
      'lagu berjalan: penanda mengikuti posisi terkini pada saat ketukan',
      (tester) async {
        await tester.runAsync(() async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          handler.stubPosition = const Duration(milliseconds: 5200);
          await tester.pumpWidget(tree());
          await untilFound(
            tester,
            find.text('Tandai potong dari posisi ini'),
          );

          await tester.tap(find.text('Tandai potong dari posisi ini'));
          await tester.pump();
          expect(find.text('Potong ditandai dari 0:05'), findsOneWidget);

          handler.stubPosition = const Duration(milliseconds: 9400);
          await tester.tap(find.text('Sampai posisi ini'));
          await untilFound(tester, find.text('0:05 – 0:09'));

          expect(handler.silenceEngine.regions, [
            const SilenceRegion(
              startMs: 5200,
              endMs: 9400,
              kind: SilenceKind.middle,
            ),
          ]);
        });
      },
    );
  });
}
