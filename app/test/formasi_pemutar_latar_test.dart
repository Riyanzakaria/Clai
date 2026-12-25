// Formasi bangku & unit :
//  1. Gapless recovery firstOnly: pemulihan rentang-tengah pada antrean panjang
//     dengan ekor lambat tetap pulih cepat di posisi > 1 menit (65 dtk) tanpa
//     menunggu ekor, lalu posisi terus berjalan >= 5 detik.
//  2. Eskalasi loading crossfade memakai jalur pemulihan (_xfSkipNext +
//     stepDeadline), bukan skipToNext() publik.
//  3. MainActivity.kt membungkus visSink?.success(...) dalam runOnUiThread.
//  4. YtMusicProvider._resolveMuxedFallback mencakup > 2 klien (seluruh
//     _streamClients, bukan .take(2)).
//  5. DirectStreamService.clearTrackExclusion membebaskan trek dari
//     pengecualian 5 menit saat pemulihan/perintah ulang eksplisit, dan
//     DirectWebEngine tetap mengizinkan retry worker segar saat WebView sudah
//     terpasang di latar.
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18781;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  group('Formasi : Pemulihan Gapless firstOnly & Eskalasi Crossfade', () {
    test(
      'Kasus 1 (gapless): pemulihan rentang-tengah firstOnly pulih cepat di > 1 menit walau ekor antrean lambat',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await s.handler.setTransitionMode('gapless');
          const id1 = 'gp_p3_head';
          final tracks = <Track>[
            bt(id1, secs: 120),
            for (var i = 2; i <= 10; i++) bt('gp_p3_tail_$i', secs: 30),
          ];
          // Ekor antrean sangat lambat: bila pemulihan memakai firstOnly: false,
          // resolusi ekor akan membakar stepDeadline.
          for (var i = 2; i <= 10; i++) {
            final tid = 'gp_p3_tail_$i';
            s.provider.modes[tid] = BenchMode.slow;
            s.provider.slowDelays[tid] = const Duration(seconds: 8);
          }

          await s.handler.playTracks(
            tracks,
            0,
            kind: 'search',
            label: 'FirstOnly',
          );
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == id1,
              label: 'gp_p3_head berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Seek melewati 1 menit (65 dtk) lalu picu HTTP 500 sekali.
          await s.handler.seek(const Duration(seconds: 65));
          await Future<void>.delayed(const Duration(milliseconds: 300));
          tap.drain();
          world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
            failAfter: Duration(seconds: 65),
            errorCode: 2004,
            errorMessage:
                'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
            once: true,
          );

          expect(
            await waitFor(
              () =>
                  tap.has('tangga-demosi-rentang') &&
                  world.playingNow &&
                  s.handler.engine.current?.id == id1 &&
                  s.handler.position >= const Duration(seconds: 64),
              label: 'kepala pulih cepat di >= 64 dtk tanpa terblokir ekor lambat',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Tunggu >= 5 detik dan buktikan posisi terus berjalan.
          final posAfterRecover = s.handler.position;
          await Future<void>.delayed(const Duration(milliseconds: 5500));
          tap.drain();
          expect(world.playingNow, isTrue, reason: tap.dump());
          expect(s.handler.engine.current?.id, id1, reason: tap.dump());
          expect(
            s.handler.position,
            greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
            reason:
                'posisi harus terus berjalan >= 4 dtk sesudah pulih firstOnly '
                '(awal=$posAfterRecover, kini=${s.handler.position})\n'
                '${tap.dump()}',
          );
          expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
        } finally {
          tap.stop();
          await s.close();
        }
      },
    );

    test('Kasus 2: eskalasi loading crossfade menyatu ke jalur pemulihan (bukan skipToNext publik)', () {
      final src = File('lib/player/audio_handler.dart').readAsStringSync();
      final start = src.indexOf('Future<void> _forceAdvanceAfterLoadingEscalation() async');
      final end = src.indexOf('static const Duration _recentSeekWindow', start);
      expect(start, greaterThan(-1));
      expect(end, greaterThan(start));
      final body = src.substring(start, end);
      expect(body, contains('await _xfSkipNext(stepDeadline: _recoveryStepDeadline);'));
      expect(body, contains('await _routeRecoveryStepTimeout('));
      expect(body, contains('await _routeRecoveryAdvanceFailure('));
      expect(body, isNot(contains('await skipToNext();')));
    });
  });

  group('Unit & Kontrak : Native Visualizer, Cakupan Muxed, & Fallback Latar DIRECT', () {
    test('Kasus 3: MainActivity.kt membungkus visSink?.success dalam runOnUiThread', () {
      final kt = File(
        'android/app/src/main/kotlin/com/riyanzakaria/clai/MainActivity.kt',
      ).readAsStringSync();
      final start = kt.indexOf('private fun visListener(');
      final end = kt.indexOf('private fun visStart(', start);
      expect(start, greaterThan(-1));
      expect(end, greaterThan(start));
      final visBlock = kt.substring(start, end);
      expect(visBlock, contains('runOnUiThread {'));
      expect(visBlock, contains('visSink?.success('));
    });

    test('Kasus 4: YtMusicProvider._resolveMuxedFallback mencakup > 2 klien (seluruh _streamClients)', () {
      expect(YtMusicProvider.muxedFallbackClientNames.length, greaterThan(2));
      expect(
        YtMusicProvider.muxedFallbackClientNames,
        containsAll(<String>['ANDROID', 'IOS', 'ANDROID_VR']),
      );
      final yt = File('lib/providers/ytmusic/ytmusic_provider.dart').readAsStringSync();
      final start = yt.indexOf('Future<StreamInfo?> _resolveMuxedFallback(');
      final end = yt.indexOf('Future<Map<String, dynamic>> _postWithContext(', start);
      expect(start, greaterThan(-1));
      expect(end, greaterThan(start));
      final muxBody = yt.substring(start, end);
      expect(muxBody, contains('for (final client in _muxedFallbackClients)'));
      expect(muxBody, isNot(contains('_streamClients.take(2)')));
    });

    test('Kasus 5: clearTrackExclusion mencabut pengecualian 5 menit & worker latar tetap bisa retry segar', () async {
      var watchCalls = 0;
      final svc = DirectStreamService(
        fetchWatchContext: (_) async {
          watchCalls++;
          return const WatchPageData(
            visitorData: 'vd',
            signatureTimestamp: 20000,
            jsUrl: 'https://www.youtube.com/s/player/abc/base.js',
            html: '<html></html>',
          );
        },
        resolveDirectFormats: (
          _, {
          String? visitorData,
          int? signatureTimestamp,
          String? playerPoToken,
        }) async =>
            const DirectResolveData(
          formats: [
            DirectFormat(
              itag: 251,
              mime: 'audio/webm; codecs="opus"',
              bitrate: 128000,
              directUrl: 'https://rr1.googlevideo.com/videoplayback?itag=251',
            ),
          ],
        ),
        fetchText: (_) async => 'var player = 1;',
        readEnabled: () async => true,
        buildSession: (_) async => const DirectSessionResult(
          ok: true,
          visitorData: 'vd',
          visitorToken: 'vt',
        ),
        mintToken: (_) async => const DirectMintResult(ok: true, token: 'tok'),
        solve: ({
          required String playerJs,
          String? playerKey,
          List<String> nChallenges = const [],
          List<String> sigChallenges = const [],
        }) async =>
            const EjsSolveOutcome(ok: true),
      );
      const track = Track(
        key: TrackKey('ytmusic', 'p3_bg'),
        title: 'Lagu Latar',
        artistNames: 'Artis',
        playableRef: 'p3_bg',
      );

      // 2x penolakan -> trek dikecualikan 5 menit
      svc.markFetchRejected(track.key);
      svc.markFetchRejected(track.key);
      final skipped = await svc.tryResolve(track, StreamQuality.normal);
      expect(skipped, isNull);
      expect(svc.stats.lastCause, DirectFailCause.excluded.label);
      expect(watchCalls, 0);

      // clearTrackExclusion (dipanggil saat pemulihan/retry eksplisit) -> kembali aktif
      svc.clearTrackExclusion(track.key);
      final recovered = await svc.tryResolve(track, StreamQuality.normal);
      expect(recovered, isNotNull);
      expect(recovered!.viaDirectPath, isTrue);
      expect(watchCalls, 1);

      // Pastikan DirectWebEngine mengizinkan retry worker segar saat WebView terpasang di latar
      final dw = File('lib/services/direct_web_engine.dart').readAsStringSync();
      expect(
        dw,
        contains('DirectEngineRegistry.appInForeground ||'),
      );
      expect(
        dw,
        contains('DirectEngineRegistry.current != null'),
      );
    });
  });
}
