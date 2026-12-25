// Formasi Issue #18 — paritas pemulihan latar, prioritas audio-only saat
// jaringan terdegradasi, ketahanan WebView/DIRECT, dan kebangkitan timer.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/resolving_audio_source.dart' hide unawaited;
import 'package:clai/providers/music_provider.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18769;

class _Issue18Provider extends BenchProvider implements DirectCacheInvalidator {
  _Issue18Provider(super.mediaPort);

  final List<({String id, StreamQuality quality})> adaptiveQualities = [];
  final List<String> muxedCalls = [];
  final List<TrackKey> clearedDirectKeys = [];

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    adaptiveQualities.add((id: track.id, quality: quality));
    final info = await super.resolveStream(
      track,
      quality,
      stillWanted: stillWanted,
    );
    final bps = switch (quality) {
      StreamQuality.low => 64000,
      StreamQuality.normal => 128000,
      StreamQuality.high => 256000,
    };
    return StreamInfo(
      url: info.url,
      mimeType: info.mimeType,
      bitrate: bps,
      itag: info.itag ?? (quality == StreamQuality.low ? 250 : 251),
      codec: info.codec ?? 'opus',
      expiresAt: info.expiresAt,
      userAgent: info.userAgent,
      viaDirectPath: info.viaDirectPath,
    );
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) {
    muxedCalls.add(track.id);
    return super.resolveMuxedFallback(track);
  }

  @override
  void clearDirectCacheFor(TrackKey key) {
    clearedDirectKeys.add(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(() async {
    DirectEngineRegistry.setAppInForeground(true);
    await world.stopAll();
  });

  Future<void> toMode(BenchSession s, {required bool xf}) async {
    if (xf) {
      await s.handler.setTransitionMode('crossfade');
      await s.handler.setCrossfadeSecs(1);
    } else {
      await s.handler.setTransitionMode('gapless');
    }
  }

  group('Formasi Issue #18', () {
    for (final xf in [false, true]) {
      final modeName = xf ? 'crossfade' : 'gapless';

      test(
        'F18-1 ($modeName): wedged buffering pause -> play membangun ulang di posisi aman',
        () async {
          final tap = LogTap()..start();
          final prov = _Issue18Provider(_port);
          final s = await world.openSession(providerOverride: prov);
          try {
            await toMode(s, xf: xf);
            final t1 = bt('w_${modeName}_1', secs: 30);
            await s.handler.playTracks([t1], 0, kind: 'search', label: 'F18-1');
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t1.id,
                label: '$modeName: $t1 mulai berbunyi',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
              reason: tap.dump(),
            );

            await s.handler.seek(const Duration(seconds: 9));
            expect(
              await waitFor(
                () => s.handler.position >= const Duration(seconds: 9),
                label: '$modeName: seek mencapai >=9 dtk',
                timeout: const Duration(seconds: 10),
              ),
              isTrue,
            );

            await s.handler.pause();
            expect(
              await waitFor(
                () => !world.playingNow,
                label: '$modeName: jeda selesai',
                timeout: const Duration(seconds: 5),
              ),
              isTrue,
            );

            final active = world.platform.instances
                .lastWhere((p) => !p.disposed && p.children.isNotEmpty);
            active.simulateWedgedState(
              ProcessingStateMessage.buffering,
              isPlaying: false,
              at: const Duration(seconds: 9),
            );
            expect(
              await waitFor(
                () =>
                    s.handler.playbackState.valueOrNull?.processingState ==
                        AudioProcessingState.buffering &&
                    !world.playingNow,
                label: '$modeName: pemain terjepit di buffering + jeda',
                timeout: const Duration(seconds: 5),
              ),
              isTrue,
            );

            final resolvesBefore = prov.resolveCalls.length;
            await s.handler.play();

            expect(
              await waitFor(
                () =>
                    world.playingNow &&
                    s.handler.playIntentActive &&
                    s.handler.engine.current?.id == t1.id &&
                    s.handler.position >= const Duration(seconds: 8),
                label: '$modeName: play() membangkitkan pipa terjepit di posisi ~9 dtk',
                timeout: const Duration(seconds: 20),
              ),
              isTrue,
              reason: tap.dump(),
            );
            expect(prov.resolveCalls.length, greaterThan(resolvesBefore));
            expect(prov.clearedDirectKeys, contains(t1.key));
          } finally {
            tap.stop();
            await s.close();
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    test(
      'F18-2: kegagalan WebView latar + Next/Prev tetap bersih tanpa cap 60 dtk',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        var provenRejections = 0;
        DirectEngineRegistry.setAppInForeground(false);
        try {
          final sw = Stopwatch()..start();
          final obtained = await DirectEngineRegistry.obtain();
          sw.stop();
          expect(obtained, isNull);
          expect(sw.elapsedMilliseconds, lessThan(500));

          final directSvc = DirectStreamService(
            fetchWatchContext: (_) async => const WatchPageData(
              html: '<html>watch</html>',
              visitorData: 'VD',
              signatureTimestamp: 20761,
              jsUrl: '/s/player/base.js',
              source: 'uji',
            ),
            resolveDirectFormats: (t, {visitorData, signatureTimestamp, playerPoToken}) async =>
                const DirectResolveData(playability: 'OK', formats: []),
            fetchText: (_) async => '',
            readEnabled: () async => true,
            buildSession: (_) async =>
                const DirectSessionResult(ok: false, errors: ['latar belakang']),
          );
          directSvc.onProvenRejection = (_) {
            provenRejections++;
            s.handler.noteNetworkRejection();
          };
          final bgTrack = bt('bg_fail', secs: 20);
          expect(
            await directSvc.tryResolve(bgTrack, StreamQuality.normal),
            isNull,
          );
          expect(directSvc.stats.lastCause, DirectFailCause.session.label);
          expect(provenRejections, 0);
          expect(s.handler.networkSuspect, isFalse);

          final t1 = bt('bg_1', secs: 20);
          final t2 = bt('bg_2', secs: 20);
          final t3 = bt('bg_3', secs: 20);
          await s.handler.playTracks(
            [t1, t2, t3],
            0,
            kind: 'search',
            label: 'F18-2',
          );
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == t1.id,
              label: 't1 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await s.handler.pause();
          final active = world.platform.instances
              .lastWhere((p) => !p.disposed && p.children.isNotEmpty);
          active.simulateWedgedState(
            ProcessingStateMessage.buffering,
            isPlaying: false,
            at: const Duration(seconds: 1),
          );

          await s.handler.skipToNext();
          expect(
            await waitFor(
              () => s.handler.engine.current?.id == t2.id,
              label: 'Next maju bersih ke t2 dari keadaan buffering terjepit',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );
          expect(tap.countKind('tangga-dipotong-di-pintu'), 0);

          await s.handler.skipToPrevious();
          expect(
            await waitFor(
              () => s.handler.engine.current?.id == t1.id,
              label: 'Prev kembali bersih ke t1',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );
          expect(s.handler.networkSuspect, isFalse);
        } finally {
          DirectEngineRegistry.setAppInForeground(true);
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'F18-3: gangguan transport tengah lagu menurunkan audio-only normal -> low sebelum muxed (muxedServes == 0)',
      () async {
        final tap = LogTap()..start();
        final prov = _Issue18Provider(_port);
        final s = await world.openSession(providerOverride: prov);
        try {
          s.handler.quality = StreamQuality.normal;
          final t1 = bt('step_1', secs: 30);
          final t2 = bt('step_2', secs: 20);
          await s.handler.playTracks(
            [t1, t2],
            0,
            kind: 'search',
            label: 'F18-3',
          );
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == t1.id,
              label: 'step_1 mulai berbunyi pada normal',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await s.handler.seek(const Duration(seconds: 9));
          await Future<void>.delayed(const Duration(milliseconds: 300));

          world.platform.postReadyFailures[t1.id] = const PostReadyFailureSpec(
            failAfter: Duration(seconds: 9),
            errorCode: 2001,
            errorMessage:
                'Source error | natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)',
            once: true,
          );

          expect(
            await waitFor(
              () =>
                  tap.has('tangga-turun-kualitas') &&
                  world.playingNow &&
                  s.handler.engine.current?.id == t1.id &&
                  s.handler.position >= const Duration(seconds: 8),
              label: 'step_1 pulih pada audio-only low tanpa muxed',
              timeout: const Duration(seconds: 25),
            ),
            isTrue,
            reason: tap.dump(),
          );

          final t1Qualities = prov.adaptiveQualities
              .where((e) => e.id == t1.id)
              .map((e) => e.quality)
              .toList();
          expect(t1Qualities, contains(StreamQuality.normal));
          expect(t1Qualities, contains(StreamQuality.low));
          expect(world.muxedServes, 0);
          expect(prov.muxedCalls, isEmpty);
          expect(s.handler.debugLoadRung, LoadLadder.rungAdaptiveProxy);

          // Trek berikutnya tetap memakai kualitas normal.
          await s.handler.skipToNext();
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == t2.id,
              label: 'step_2 berbunyi pada normal',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          final t2Qualities = prov.adaptiveQualities
              .where((e) => e.id == t2.id)
              .map((e) => e.quality)
              .toList();
          expect(t2Qualities, isNotEmpty);
          expect(t2Qualities.last, StreamQuality.normal);
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    for (final xf in [false, true]) {
      final modeName = xf ? 'crossfade' : 'gapless';

      test(
        'F18-4 ($modeName): itag 18 khusus-trek saja; trek berikutnya kembali ke audio-only',
        () async {
          final tap = LogTap()..start();
          final prov = _Issue18Provider(_port);
          final s = await world.openSession(providerOverride: prov);
          try {
            await toMode(s, xf: xf);
            world.platform.reopenProxyOnSeek = true;
            final t1 = bt('ts_${modeName}_1', secs: 30);
            final t2 = bt('ts_${modeName}_2', secs: 30);
            prov.modes[t1.id] = BenchMode.adaptiveSeek403;

            await s.handler.playTracks(
              [t1, t2],
              0,
              kind: 'search',
              label: 'F18-4',
            );
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t1.id,
                label: '$modeName: ${t1.id} berbunyi di audio-only',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
            );
            await Future<void>.delayed(const Duration(milliseconds: 300));
            await s.handler.seek(const Duration(seconds: 12));

            expect(
              await waitFor(
                () =>
                    tap.has('tangga-demosi-rentang') &&
                    world.playingNow &&
                    s.handler.engine.current?.id == t1.id &&
                    s.handler.debugLoadRung == LoadLadder.rungMuxedUri &&
                    s.handler.currentFormatLabelFor(t1.key) == 'AAC · 96 kbps',
                label: '$modeName: ${t1.id} ter-demosi ke muxed',
                timeout: const Duration(seconds: 25),
              ),
              isTrue,
              reason: tap.dump(),
            );
            final muxedCallsAfterT1 = prov.muxedCalls.length;
            expect(muxedCallsAfterT1, greaterThan(0));
            expect(prov.muxedCalls, everyElement(t1.id));
            tap.drain();
            expect(
              tap.ofKindWith('format-tercatat', '${t1.key} itag=18'),
              isNotEmpty,
              reason: tap.dump(),
            );

            await s.handler.skipToNext();
            expect(
              await waitFor(
                () =>
                    world.playingNow &&
                    s.handler.engine.current?.id == t2.id &&
                    s.handler.debugLoadRung == LoadLadder.rungAdaptiveProxy &&
                    s.handler.currentFormatLabelFor(t2.key) == 'Opus · 128 kbps',
                label: '$modeName: ${t2.id} kembali audio-only',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
              reason: tap.dump(),
            );
            expect(prov.muxedCalls.length, muxedCallsAfterT1);
            expect(prov.muxedCalls, everyElement(t1.id));
            expect(
              prov.adaptiveQualities.where((e) => e.id == t2.id),
              isNotEmpty,
            );
            tap.drain();
            expect(
              tap.ofKindWith('format-tercatat', '${t2.key} itag=18'),
              isEmpty,
              reason: tap.dump(),
            );
          } finally {
            tap.stop();
            await s.close();
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    test(
      'F18-5: stop -> play menghidupkan ulang timer pengawas + lockscreen Play dari autoStop',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          final okTrack = bt('revive_ok', secs: 30);
          await s.handler.playTracks(
            [okTrack],
            0,
            kind: 'search',
            label: 'F18-5a',
          );
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == okTrack.id,
              label: 'revive_ok mulai berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );

          await s.handler.stop();
          expect(
            await waitFor(
              () => !world.playingNow && !s.handler.playIntentActive,
              label: 'stop() mematikan putar & niat',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
          );

          tap.drain();
          await s.handler.play();
          expect(
            await waitFor(
              () => world.playingNow && s.handler.playIntentActive,
              label: 'play() sesudah stop() menghidupkan putar lagi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Buktikan _stallTimer hidup lagi setelah stop -> play: macet memicu loading-abadi.
          s.handler.noteNetworkRejection();
          final active = world.platform.instances
              .lastWhere((p) => !p.disposed && p.children.isNotEmpty);
          active.simulateWedgedState(
            ProcessingStateMessage.buffering,
            isPlaying: false,
          );
          expect(
            await waitFor(
              () => tap.has('loading-abadi'),
              label: 'timer pengawas hidup kembali dan menembak loading-abadi',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Bagian B: autoStop -> notifikasi tetap actionable dengan Play -> hidup lagi.
          tap.drain();
          final c1 = bt('as_1', secs: 20);
          final c2 = bt('as_2', secs: 20);
          final c3 = bt('as_3', secs: 20);
          for (final id in [c1.id, c2.id, c3.id]) {
            world.platform.postReadyFailures[id] = const PostReadyFailureSpec(
              failAfter: Duration(milliseconds: 500),
              errorCode: 1001,
              errorMessage: 'gagal pasca-siap F18-5',
            );
          }
          unawaited(
            s.handler.playTracks(
              [c1, c2, c3],
              0,
              kind: 'search',
              label: 'F18-5b',
            ),
          );
          expect(
            await waitFor(
              () =>
                  tap.has('berhenti-otomatis') &&
                  s.handler.lastPauseCause == PauseCause.autoStop,
              label: 'kaskade masuk autoStop',
              timeout: const Duration(seconds: 90),
            ),
            isTrue,
            reason: tap.dump(),
          );

          final st = s.handler.playbackState.valueOrNull;
          expect(st, isNotNull);
          expect(st!.processingState, AudioProcessingState.ready);
          expect(st.playing, isFalse);
          expect(st.controls, contains(MediaControl.play));
          expect(
            s.handler.mediaItem.valueOrNull?.id,
            '${c3.providerId}|${c3.id}',
          );

          world.platform.postReadyFailures.remove(c3.id);
          tap.drain();
          await s.handler.play();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.lastPauseCause == PauseCause.none &&
                  s.handler.engine.current?.id == c3.id &&
                  s.handler.playIntentActive,
              label: 'Play dari lockscreen membangkitkan sesi dari autoStop',
              timeout: const Duration(seconds: 25),
            ),
            isTrue,
            reason: tap.dump(),
          );
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 180)),
    );
  });

  group('Unit Issue #18', () {
    test('lowerAudioQuality menurunkan high -> normal -> low -> null', () {
      expect(lowerAudioQuality(StreamQuality.high), StreamQuality.normal);
      expect(lowerAudioQuality(StreamQuality.normal), StreamQuality.low);
      expect(lowerAudioQuality(StreamQuality.low), isNull);
    });

    test('shouldRebuildOnPlay mendeteksi idle, mismatch, autoStop, dan buffering terjepit', () {
      expect(
        shouldRebuildOnPlay(
          hasAudioSource: false,
          processingState: ProcessingState.ready,
          playing: false,
          committedMatchesCurrent: true,
          installBusy: false,
          wasAutoStopped: false,
          prePlaySuspect: false,
        ),
        isTrue,
      );
      expect(
        shouldRebuildOnPlay(
          hasAudioSource: true,
          processingState: ProcessingState.buffering,
          playing: false,
          committedMatchesCurrent: true,
          installBusy: false,
          wasAutoStopped: false,
          prePlaySuspect: false,
        ),
        isTrue,
      );
      expect(
        shouldRebuildOnPlay(
          hasAudioSource: true,
          processingState: ProcessingState.loading,
          playing: true,
          committedMatchesCurrent: true,
          installBusy: false,
          wasAutoStopped: false,
          prePlaySuspect: true,
        ),
        isTrue,
      );
      expect(
        shouldRebuildOnPlay(
          hasAudioSource: true,
          processingState: ProcessingState.ready,
          playing: false,
          committedMatchesCurrent: true,
          installBusy: false,
          wasAutoStopped: false,
          prePlaySuspect: false,
        ),
        isFalse,
      );
      expect(
        shouldRebuildOnPlay(
          hasAudioSource: true,
          processingState: ProcessingState.buffering,
          playing: false,
          committedMatchesCurrent: true,
          installBusy: true,
          wasAutoStopped: false,
          prePlaySuspect: true,
        ),
        isFalse,
      );
    });

    test('shouldBypassGaplessWindowOnSkip melewati jendela saat autoStop/suspect/macet saja', () {
      expect(
        shouldBypassGaplessWindowOnSkip(
          targetIsXf: false,
          switchingFromXf: false,
          recoveryOwnsCurrentGen: false,
          wasAutoStopped: true,
          networkSuspect: false,
          processingState: ProcessingState.ready,
          playing: false,
        ),
        isTrue,
      );
      expect(
        shouldBypassGaplessWindowOnSkip(
          targetIsXf: false,
          switchingFromXf: false,
          recoveryOwnsCurrentGen: false,
          wasAutoStopped: false,
          networkSuspect: true,
          processingState: ProcessingState.ready,
          playing: true,
        ),
        isTrue,
      );
      expect(
        shouldBypassGaplessWindowOnSkip(
          targetIsXf: false,
          switchingFromXf: false,
          recoveryOwnsCurrentGen: false,
          wasAutoStopped: false,
          networkSuspect: false,
          processingState: ProcessingState.buffering,
          playing: false,
        ),
        isTrue,
      );
      expect(
        shouldBypassGaplessWindowOnSkip(
          targetIsXf: false,
          switchingFromXf: false,
          recoveryOwnsCurrentGen: false,
          wasAutoStopped: false,
          networkSuspect: false,
          processingState: ProcessingState.loading,
          playing: true,
        ),
        isFalse,
      );
    });

    test('directCauseProvesNetwork & isTransportOrTimeoutError klasifikasi tepat', () {
      for (final c in const [
        DirectFailCause.engine,
        DirectFailCause.session,
        DirectFailCause.solver,
        DirectFailCause.minter,
      ]) {
        expect(directCauseProvesNetwork(c), isFalse, reason: c.name);
      }
      expect(directCauseProvesNetwork(DirectFailCause.context), isTrue);
      expect(directCauseProvesNetwork(DirectFailCause.timeout), isTrue);

      expect(isTransportOrTimeoutError(const SocketException('reset')), isTrue);
      expect(isTransportOrTimeoutError(TimeoutException('timeout')), isTrue);
      expect(
        isTransportOrTimeoutError(
          PlayerException(0, 'Source error | natif: media3=2002', 0),
        ),
        isTrue,
      );
      expect(
        isTransportOrTimeoutError(
          PlayerException(0, 'aliran byte macet >15 dtk', 0),
        ),
        isTrue,
      );
      expect(
        isTransportOrTimeoutError(
          PlayerException(0, 'Source error | natif: media3=3003', 0),
        ),
        isFalse,
      );
    });

    test('DirectStreamService: _inFlight multi-stillWanted, forceFresh terisolasi, & clearCacheFor', () async {
      var resolveCount = 0;
      final gate = Completer<void>();
      final svc = DirectStreamService(
        fetchWatchContext: (_) async => const WatchPageData(
          html: '<html>watch</html>',
          visitorData: 'VD',
          signatureTimestamp: 20761,
          jsUrl: '/s/player/base.js',
          source: 'uji',
        ),
        resolveDirectFormats: (t, {visitorData, signatureTimestamp, playerPoToken}) async {
          resolveCount++;
          if (resolveCount == 1) await gate.future;
          return DirectResolveData(
            playability: 'OK',
            formats: [
              DirectFormat(
                itag: 251,
                mime: 'audio/webm; codecs="opus"',
                bitrate: 140000,
                directUrl: 'https://gv/videoplayback?n=N1&r=$resolveCount',
              ),
            ],
          );
        },
        fetchText: (_) async => 'JS',
        readEnabled: () async => true,
        buildSession: (_) async =>
            const DirectSessionResult(ok: true, ttlSecs: 43200, visitorToken: 'VT'),
        mintToken: (_) async => const DirectMintResult(ok: true, token: 'TOK'),
        solve: ({required playerJs, nChallenges = const [], sigChallenges = const [], playerKey}) async =>
            EjsSolveOutcome(ok: true, n: {for (final c in nChallenges) c: c}),
      );

      final t = bt('inf_1', secs: 20);
      var w1 = true;
      var w2 = true;
      final f1 = svc.tryResolve(t, StreamQuality.normal, stillWanted: () => w1);
      final f2 = svc.tryResolve(t, StreamQuality.normal, stillWanted: () => w2);
      // forceFresh tidak bergabung dengan in-flight non-fresh.
      final fFresh = svc.tryResolve(
        t,
        StreamQuality.normal,
        forceFresh: true,
        stillWanted: () => true,
      );

      await Future<void>.delayed(const Duration(milliseconds: 20));
      w1 = false; // pemanggil pertama mati, tetapi pemanggil kedua masih hidup!
      gate.complete();

      final r1 = await f1;
      final r2 = await f2;
      final rFresh = await fFresh;
      expect(r1, isNotNull);
      expect(r2, isNotNull);
      expect(rFresh, isNotNull);
      expect(resolveCount, 2);

      // clearCacheFor menghapus cache memori untuk trek target saja.
      final other = bt('inf_2', secs: 20);
      expect(await svc.tryResolve(other, StreamQuality.normal), isNotNull);
      expect(resolveCount, 3);
      svc.clearCacheFor(t.key);
      expect(await svc.tryResolve(other, StreamQuality.normal), isNotNull);
      expect(resolveCount, 3); // other masih dari cache memori
      expect(await svc.tryResolve(t, StreamQuality.normal), isNotNull);
      expect(resolveCount, 4); // t diresolusi ulang
    });

    test('DirectEngineWaiters.cancelPendingWaiters menyelesaikan semua waiter tertunda', () async {
      final waiters = DirectEngineWaiters();
      final s = waiters.startSession();
      final m = waiters.startMint();
      final e = waiters.startEjs();
      waiters.cancelPendingWaiters(reason: 'dilepas');
      expect((await s.future).ok, isFalse);
      expect((await m.future).ok, isFalse);
      expect((await e.future).ok, isFalse);
      expect(waiters.sessionWaiter, isNull);
      expect(waiters.mintWaiter, isNull);
      expect(waiters.ejsWaiter, isNull);
    });

    test('ResolvingAudioSource: 1 coba-ulang cepat transport & lapor onWindowFailure', () async {
      const t = Track(
        key: TrackKey('ytmusic', 'tx'),
        title: 'Uji Transport',
        artistNames: 'A',
        playableRef: 'tx',
      );
      StreamInfo infoFor(String url) => StreamInfo(
            url: url,
            mimeType: 'audio/webm',
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
          );
      FetchedBytes okResp() => FetchedBytes(
            statusCode: HttpStatus.partialContent,
            contentLength: 3,
            contentRange: 'bytes 0-2/3',
            body: Stream<List<int>>.fromIterable(['abc'.codeUnits]),
          );

      var fetches = 0;
      var windowFailures = 0;
      final src = ResolvingAudioSource(
        t,
        () async => infoFor('https://gv/adaptive'),
        resolveFallback: () async => infoFor('https://gv/muxed'),
        onWindowFailure: (_, _, _) => windowFailures++,
        fetcher: (uri, {required start, required endInclusive}) async {
          fetches++;
          if (fetches == 1) throw const SocketException('transient reset');
          return okResp();
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      final r = await src.request(0, 3);
      expect(await r.stream.expand((c) => c).toList(), 'abc'.codeUnits);
      expect(fetches, 2);
      expect(windowFailures, 0);
      expect(src.fallbackActive, isFalse);

      // Gagal transport dua kali beruntun -> lapor isTransportError=true, tanpa fallback muxed.
      var sawTransportReport = false;
      var sawMuxedFetch = false;
      final src2 = ResolvingAudioSource(
        t,
        () async => infoFor('https://gv/adaptive'),
        resolveFallback: () async {
          sawMuxedFetch = true;
          return infoFor('https://gv/muxed');
        },
        onWindowFailure: (status, isTransport, reqStart) {
          if (status == null && isTransport && reqStart == 512) {
            sawTransportReport = true;
          }
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          throw TimeoutException('putus');
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      await expectLater(src2.request(512, 1024), throwsA(isA<TimeoutException>()));
      expect(sawTransportReport, isTrue);
      expect(sawMuxedFetch, isFalse);
    });

    test('kontrak AudioPlayer.java & PATCHES.md menetapkan batas waktu HTTP eksplisit', () {
      final javaSrc = File(
        'third_party/just_audio/android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java',
      ).readAsStringSync();
      final patchesSrc =
          File('third_party/just_audio/PATCHES.md').readAsStringSync();
      expect(javaSrc, contains('.setConnectTimeoutMs(10_000)'));
      expect(javaSrc, contains('.setReadTimeoutMs(15_000)'));
      expect(patchesSrc, contains('setConnectTimeoutMs(10_000)'));
      expect(patchesSrc, contains('setReadTimeoutMs(15_000)'));
    });
  });
}
