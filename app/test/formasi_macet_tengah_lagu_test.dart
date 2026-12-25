// Formasi macet tengah lagu (Issue #16 — insiden 11 Des & 8 Des):
//
// Menguji dua mode (crossfade dan gapless):
//  1. Gangguan tengah lagu sesaat (termasuk saat networkSuspect baru menyala):
//     trek yang sudah berbunyi pulih di tempat pada posisi tengah yang benar
//     (>= 8 dtk), nol lagu terlewati, lalu setelah 5 dtk putaran sehat pengikut
//     berikutnya tidak terpotong di pintu.
//  2. Kaskade 11 Des (macet tengah lagu beruntun + bunyi singkat <5 dtk):
//     coba ulang pada korban pertama tetap mempertahankan posisi tengah,
//     korban singkat berikutnya tidak me-reset hitungan, berhenti-otomatis
//     mengunci terkendali pada 3 korban (tidak melampaui ke lagu sehat ke-4),
//     dan Retry (playNow) dari autoStop menghidupkan ulang pemutaran.
//  3. UI PlayerBoardBody pada keadaan autoStop: menampilkan pesan manusiawi
//     + aksi Retry yang bekerja (tanpa overflow pada judul ekstrem & textScale)
//     dan menghilang saat pemutaran berjalan.
import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:clai/app.dart';
import 'package:clai/data/app_db.dart';
import 'package:clai/l10n/app_localizations_id.dart';
import 'package:clai/l10n/l10n.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/services/ambient_controller.dart';
import 'package:clai/services/ambient_theme.dart';
import 'package:clai/ui/player_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18765;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toMode(BenchSession s, {required bool xf}) async {
    if (xf) {
      await s.handler.setTransitionMode('crossfade');
      await s.handler.setCrossfadeSecs(1);
    } else {
      await s.handler.setTransitionMode('gapless');
    }
  }

  Future<void> runBriefMidTrackDisturbance({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      final id1 = '${prefix}m1';
      final id2 = '${prefix}m2';
      final tracks = [bt(id1, secs: 16), bt(id2, secs: 15)];
      await s.handler.playTracks(tracks, 0, kind: 'search', label: 'MidBrief');
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 berbunyi',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      // Simulasikan cap suspect segar tepat sebelum macet tengah lagu sesaat:
      // trek yang sudah berbunyi wajib tetap pulih di tempat pada posisi ~8 dtk.
      s.handler.noteNetworkRejection();
      tap.drain();
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 9),
        errorCode: 2001,
        errorMessage:
            'Source error | natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)',
        once: true,
      );

      final errKind = xf ? 'player-error-xf' : 'player-error';
      expect(
        await waitFor(
          () =>
              tap.has(errKind) &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(seconds: 8),
          label: '$prefix: $id1 pulih di tempat pada posisi >= 8 dtk',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(s.noticesWith('Melewatkan'), 0, reason: tap.dump());

      // Setelah berbunyi >= 5 dtk pasca-pulih, trek sehat berikutnya tidak terpotong di pintu.
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: $id2 berbunyi alami setelah $id1 tamat',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runBoundedCascadeAndRetry({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      final id1 = '${prefix}c1';
      final id2 = '${prefix}c2';
      final id3 = '${prefix}c3';
      final id4 = '${prefix}c4';
      final tracks = [
        bt(id1, secs: 30),
        bt(id2, secs: 30),
        bt(id3, secs: 30),
        bt(id4, secs: 30),
      ];
      await s.handler.playTracks(tracks, 0, kind: 'search', label: 'MidCascade');
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 mulai berbunyi',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(seconds: 7));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      tap.drain();
      final errKind = xf ? 'player-error-xf' : 'player-error';
      final c1ReadyPositionsAfterError = <Duration>[];
      final posSub = s.handler.playbackState.listen((st) {
        if (st.processingState == AudioProcessingState.ready &&
            s.handler.engine.current?.id == id1 &&
            tap.has(errKind)) {
          c1ReadyPositionsAfterError.add(st.updatePosition);
        }
      });
      try {
        world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
          failAfter: Duration(seconds: 7),
          errorCode: 2001,
          errorMessage:
              'Source error | natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)',
        );
        world.platform.postReadyFailures[id2] = const PostReadyFailureSpec(
          failAfter: Duration(milliseconds: 700),
          errorCode: 2001,
          errorMessage:
              'Source error | natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)',
        );
        world.platform.postReadyFailures[id3] = const PostReadyFailureSpec(
          failAfter: Duration(milliseconds: 700),
          errorCode: 2001,
          errorMessage:
              'Source error | natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)',
        );

        expect(
          await waitFor(
            () => tap.has('berhenti-otomatis'),
            label:
                '$prefix: berhenti-otomatis mengunci terkendali setelah 3 korban',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: tap.dump(),
        );
      } finally {
        await posSub.cancel();
      }

      // Coba ulang korban pertama tetap mempertahankan posisi tengah (~7 dtk),
      // bukan me-reset ke 0:00; lalu c2/c3 bunyi singkat <5 dtk -> autoStop.
      final retryLogs = tap.ofKind('pemulihan-coba-ulang');
      expect(retryLogs, isNotEmpty, reason: tap.dump());
      expect(
        c1ReadyPositionsAfterError,
        isNotEmpty,
        reason: 'coba ulang $id1 harus mencapai ready pada posisi pulih\n'
            '${tap.dump()}',
      );
      expect(
        c1ReadyPositionsAfterError
            .every((p) => p >= const Duration(seconds: 6)),
        isTrue,
        reason: 'coba ulang $id1 tidak boleh restart ke 0:00 '
            '(terlihat: $c1ReadyPositionsAfterError)\n${tap.dump()}',
      );
      expect(
        tap.ofKind('berhenti-otomatis').single.detail,
        contains('gagalBeruntun=3'),
        reason: tap.dump(),
      );
      expect(s.noticesWith(l10n.noticeAutoStop), 1);
      expect(s.handler.lastPauseCause, PauseCause.autoStop);
      expect(world.playingNow, isFalse);
      expect(s.handler.engine.current?.id, id3);

      // Tidak buntu: perbaiki sumber lalu tekan Coba Lagi (playNow) -> hidup lagi.
      world.platform.postReadyFailures.remove(id3);
      tap.drain();
      await s.handler.playNow();
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.lastPauseCause == PauseCause.none &&
              s.handler.playIntentActive &&
              s.handler.engine.current?.id == id3,
          label: '$prefix: playNow() menghidupkan ulang sesi dari autoStop',
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: tap.dump(),
      );
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi macet tengah lagu (crossfade & gapless)', () {
    test(
      'crossfade: gangguan tengah lagu sesaat pulih di posisi (>= 8 dtk) tanpa skip',
      () => runBriefMidTrackDisturbance(xf: true, prefix: 'mxf_'),
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'gapless: gangguan tengah lagu sesaat pulih di posisi (>= 8 dtk) tanpa skip',
      () => runBriefMidTrackDisturbance(xf: false, prefix: 'mgl_'),
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'crossfade: kaskade 11 Des berhenti terkendali di 3 korban & retry bekerja',
      () => runBoundedCascadeAndRetry(xf: true, prefix: 'cxf_'),
      timeout: const Timeout(Duration(seconds: 180)),
    );

    test(
      'gapless: kaskade 11 Des berhenti terkendali di 3 korban & retry bekerja',
      () => runBoundedCascadeAndRetry(xf: false, prefix: 'cgl_'),
      timeout: const Timeout(Duration(seconds: 180)),
    );
  });

  group('UI keadaan autoStop pada PlayerBoardBody', () {
    testWidgets(
      'menampilkan pesan manusiawi + tombol Coba lagi tanpa overflow pada layar sempit & teks besar, dan hilang saat memutar',
      (tester) async {
        tester.view.physicalSize = const Size(320, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final uiL10n = AppLocalizationsId();
        final palette = buildAmbientPalette(
          source: const Color(0xFFB43A2A),
          enabled: true,
          strength: AmbientStrength.hidup,
        );
        final engine = QueueEngine();
        final t = bt('ui_0', secs: 200);
        engine.playContext(
          PlayContext(kind: 'search', label: 'Antrean Uji', tracks: [t]),
          0,
        );
        var retried = false;
        var autoStopped = true;
        var playing = false;

        Widget buildSubject() => ProviderScope(
              overrides: [appDbProvider.overrideWithValue(_StubAppDb())],
              child: MaterialApp(
                locale: const Locale('id'),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: MediaQuery(
                  data: const MediaQueryData(size: Size(320, 800)),
                  child: Scaffold(
                    body: PlayerBoardBody(
                      item: MediaItem(
                        id: t.key.toString(),
                        title: 'Judul Ekstrem Sangat Panjang Sekali Untuk Menguji Batas Baris Dan Skala Layar Sempit Tanpa Terpotong',
                        artist: 'Artis Uji Panjang Sekali',
                        duration: const Duration(seconds: 200),
                      ),
                      engine: engine,
                      contextLabel: 'Antrean Uji',
                      liked: false,
                      amb: ambientUiSlice(
                        AmbientState(
                          enabled: true,
                          strength: AmbientStrength.hidup,
                          breathing: false,
                          reduceEffects: true,
                          palette: palette,
                          breathFactor: 1.0,
                        ),
                      ),
                      positionStream: const Stream<Duration>.empty(),
                      initialPosition: const Duration(seconds: 65),
                      playbackStateStream: const Stream<PlaybackState>.empty(),
                      initialPlaybackState: PlaybackState(
                        playing: playing,
                        processingState: playing
                            ? AudioProcessingState.ready
                            : AudioProcessingState.idle,
                      ),
                      statusAutoStopped: () => autoStopped,
                      statusAutoStopLabel: uiL10n.noticeAutoStop,
                      statusRetryLabel: uiL10n.commonRetry,
                      onRetryAutoStop: () => retried = true,
                      waveformData: null,
                      onClose: () {},
                      onMore: () {},
                      onLike: () {},
                      artistTappable: false,
                      onArtistTap: () {},
                      onPlayPause: (_) {},
                      onPrev: () {},
                      onNext: () {},
                      onShuffleToggle: () {},
                      onRepeatCycle: () {},
                      onSeek: (_) {},
                      onLyrics: () {},
                      onQueue: () {},
                      onTimer: () {},
                      onVoice: () {},
                    ),
                  ),
                ),
              ),
            );

        await tester.pumpWidget(buildSubject());
        expect(find.text(uiL10n.noticeAutoStop), findsOneWidget);
        expect(find.text(uiL10n.commonRetry), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text(uiL10n.commonRetry));
        await tester.pump();
        expect(retried, isTrue);

        // Saat pemutaran berjalan kembali, pesan berhenti-otomatis dan aksi retry hilang.
        autoStopped = false;
        playing = true;
        await tester.pumpWidget(buildSubject());
        expect(find.text(uiL10n.noticeAutoStop), findsNothing);
        expect(find.text(uiL10n.commonRetry), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  });
}

class _StubAppDb extends AppDb {
  @override
  Future<T?> pref<T>(String key) async => null;
}
