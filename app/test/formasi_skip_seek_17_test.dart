// Formasi Issue #17: Skip/seek interference & last-intent-wins
// (burst Next/Prev cepat, seek selagi muat, gapless Next→Prev di loading,
// skip/seek manual di tengah pemulihan aktif, & paritas jeda PauseCause.user).
import 'package:audio_service/audio_service.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18767;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  group('Unit predikat murni Issue #17', () {
    test('shouldDeferSeek menunda selama tak terkomit, muat/pasang, atau pulih',
        () {
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|b',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: false,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 1,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: false,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: true,
          xfInstallBusy: true,
          gaplessBuildsInFlight: 0,
          recovering: false,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 1,
          recovering: false,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: true,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: false,
          gaplessAnchorPending: true,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: false,
          playerLoading: true,
        ),
        isTrue,
      );
      expect(
        shouldDeferSeek(
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          recovering: false,
        ),
        isFalse,
      );
    });

    test('effectiveTrackPosition memakai posisi tertunda/nol saat sedang muat',
        () {
      expect(
        effectiveTrackPosition(
          playerPosition: const Duration(seconds: 15),
          currentKey: 'ytmusic|b',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: true,
          xfInstallBusy: true,
          gaplessBuildsInFlight: 0,
          pendingLoadSeekKey: 'ytmusic|a',
          pendingLoadSeekPos: const Duration(seconds: 9),
        ),
        Duration.zero,
      );
      expect(
        effectiveTrackPosition(
          playerPosition: const Duration(seconds: 15),
          currentKey: 'ytmusic|b',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: true,
          xfInstallBusy: true,
          gaplessBuildsInFlight: 0,
          pendingLoadSeekKey: 'ytmusic|b',
          pendingLoadSeekPos: const Duration(seconds: 11),
        ),
        const Duration(seconds: 11),
      );
      expect(
        effectiveTrackPosition(
          playerPosition: const Duration(seconds: 15),
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          pendingLoadSeekKey: null,
          pendingLoadSeekPos: null,
          gaplessAnchorPending: true,
        ),
        Duration.zero,
      );
      expect(
        effectiveTrackPosition(
          playerPosition: const Duration(seconds: 15),
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          pendingLoadSeekKey: 'ytmusic|a',
          pendingLoadSeekPos: const Duration(seconds: 11),
          playerLoading: true,
        ),
        const Duration(seconds: 11),
      );
      expect(
        effectiveTrackPosition(
          playerPosition: const Duration(seconds: 15),
          currentKey: 'ytmusic|a',
          committedKey: 'ytmusic|a',
          playerLoadsInFlight: 0,
          xfMode: false,
          xfInstallBusy: false,
          gaplessBuildsInFlight: 0,
          pendingLoadSeekKey: null,
          pendingLoadSeekPos: null,
        ),
        const Duration(seconds: 15),
      );
    });

    test(
        'isCurrentGenOwner hanya mengembalikan true untuk pemilik generasi berjalan',
        () {
      expect(isCurrentGenOwner(null, 2), isFalse);
      expect(isCurrentGenOwner(1, 2), isFalse);
      expect(isCurrentGenOwner(2, 2), isTrue);
    });

    test(
        'isDoorCutExemptForPreviouslyCommittedTrack hanya membebaskan trek '
        'terkomit sebelumnya yang bukan penghasil cap', () {
      expect(
        isDoorCutExemptForPreviouslyCommittedTrack(
          subjectKey: 'ytmusic|gh_2',
          committedKey: 'ytmusic|gh_2',
          lastRejectKey: 'ytmusic|gh_0',
          anchorBuildFailed: false,
        ),
        isTrue,
      );
      expect(
        isDoorCutExemptForPreviouslyCommittedTrack(
          subjectKey: 'ytmusic|gh_2',
          committedKey: 'ytmusic|gh_2',
          lastRejectKey: 'ytmusic|gh_2',
          anchorBuildFailed: false,
        ),
        isFalse,
      );
      expect(
        isDoorCutExemptForPreviouslyCommittedTrack(
          subjectKey: 'ytmusic|new_follower',
          committedKey: 'ytmusic|gh_2',
          lastRejectKey: 'ytmusic|gh_0',
          anchorBuildFailed: false,
        ),
        isFalse,
      );
      expect(
        isDoorCutExemptForPreviouslyCommittedTrack(
          subjectKey: 'ytmusic|gh_2',
          committedKey: 'ytmusic|gh_2',
          lastRejectKey: null,
          anchorBuildFailed: false,
        ),
        isFalse,
      );
      expect(
        isDoorCutExemptForPreviouslyCommittedTrack(
          subjectKey: 'ytmusic|gh_2',
          committedKey: 'ytmusic|gh_2',
          lastRejectKey: 'ytmusic|gh_0',
          anchorBuildFailed: true,
        ),
        isFalse,
      );
    });
  });

  group('Formasi Issue #17 — Skip/seek & last-intent-wins', () {
    test(
      'F17-1 gapless parity foreground 2.1.2: burst Next 3x → seek tengah + '
      'Next batas + pulih rentang + play dari idle',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          world.platform.reopenProxyOnSeek = true;
          final f0 = bt('glf_0', secs: 30);
          final f1 = bt('glf_1', secs: 30);
          final f2 = bt('glf_2', secs: 30);
          final f3 = bt('glf_3', secs: 30);
          s.provider.modes['glf_3'] = BenchMode.slow;
          s.provider.slowDelays['glf_3'] = const Duration(milliseconds: 800);

          await s.handler.playTracks([f0, f1, f2, f3], 0,
              kind: 'search', label: 'GlFgBurst');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'glf_0',
              label: 'glf_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );

          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 40));
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 40));
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(s.handler.engine.current?.id, 'glf_3');
          await s.handler.seek(const Duration(seconds: 11));
          // Trek lama glf_0 tidak boleh ikut ter-seek saat glf_3 masih memuat.
          expect(
            s.handler.position < const Duration(seconds: 10),
            isTrue,
            reason: 'seek saat glf_3 memuat tidak boleh melompati posisi glf_0',
          );

          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'glf_3' &&
                  s.handler.position >= const Duration(seconds: 10),
              label: 'glf_3 mendarat & berbunyi di ~11 dtk',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
          tap.drain();

          await s.handler.skipToNext();
          s.provider.modes['glf_3'] = BenchMode.adaptiveSeek403;
          world.platform.postReadyFailures['glf_3'] = const PostReadyFailureSpec(
            failAfter: Duration.zero,
            errorCode: 0,
            errorMessage:
                'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=InvalidResponseCodeException(Response code: 500)',
            once: true,
          );
          expect(
            await waitFor(
              () =>
                  tap.has('tangga-demosi-rentang') &&
                  world.playingNow &&
                  s.handler.engine.current?.id == 'glf_3' &&
                  s.handler.position >= const Duration(seconds: 10),
              label: 'glf_3 pulih lewat tangga-demosi-rentang setelah Next batas',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
          expect(tap.countKind('galat-terkalahkan-gugur'), 0, reason: tap.dump());

          tap.drain();
          s.provider.modes['glf_3'] = BenchMode.ok;
          world.platform.postReadyFailures['glf_3'] = const PostReadyFailureSpec(
            failAfter: Duration.zero,
            errorCode: null,
            errorMessage: null,
            once: true,
          );
          expect(
            await waitFor(
              () =>
                  s.handler.playbackState.valueOrNull?.processingState ==
                      AudioProcessingState.idle &&
                  world.platform.instances
                      .every((p) => p.disposed || !p.prepared),
              label: 'glf_3 jatuh ke idle senyap',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
          );
          await s.handler.play();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'glf_3' &&
                  s.handler.playIntentActive &&
                  s.handler.position >= const Duration(seconds: 9),
              label: 'play() membangkitkan glf_3 dari idle di posisi tengah',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    for (final xf in [true, false]) {
      test(
        'F17-2 (${xf ? 'crossfade' : 'gapless'}): Next dari >3 dtk ke trek '
        'lambat → langsung Previous selagi muat kembali ke trek awal',
        () async {
          final tap = LogTap()..start();
          final s = await world.openSession();
          try {
            if (xf) await toCrossfade(s);
            final p = xf ? 'x2' : 'g2';
            final t0 = bt('${p}_0', secs: 30);
            final t1 = bt('${p}_1', secs: 30);
            s.provider.modes[t1.id] = BenchMode.slow;
            s.provider.slowDelays[t1.id] = const Duration(milliseconds: 2500);

            await s.handler.playTracks([t0, t1], 0,
                kind: 'search', label: 'NextGt3Prev$p');
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t0.id,
                label: '${t0.id} berbunyi',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
            );
            await s.handler.seek(const Duration(seconds: 12));
            await Future<void>.delayed(const Duration(milliseconds: 250));
            expect(s.handler.position >= const Duration(seconds: 12), isTrue);

            unawaited(s.handler.skipToNext());
            await Future<void>.delayed(const Duration(milliseconds: 80));
            expect(s.handler.engine.current?.id, t1.id);

            await s.handler.skipToPrevious();
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t0.id,
                label: 'kembali ke ${t0.id} dan berbunyi',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
              reason: tap.dump(),
            );
            await Future<void>.delayed(const Duration(milliseconds: 2800));
            expect(s.handler.engine.current?.id, t0.id);
            expect(world.playingNow, isTrue);
          } finally {
            tap.stop();
            await s.close();
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );

      test(
        'F17-3 (${xf ? 'crossfade' : 'gapless'}): burst 3x Previous cepat '
        'melintasi trek tengah lambat berakhir bersih di t0',
        () async {
          final tap = LogTap()..start();
          final s = await world.openSession();
          try {
            if (xf) await toCrossfade(s);
            final p = xf ? 'x3' : 'g3';
            final t0 = bt('${p}_0', secs: 20);
            final t1 = bt('${p}_1', secs: 20);
            final t2 = bt('${p}_2', secs: 20);
            final t3 = bt('${p}_3', secs: 20);
            await s.handler.playTracks([t0, t1, t2, t3], 0,
                kind: 'search', label: 'PrevBurst$p');
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t0.id,
                label: '${t0.id} berbunyi',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
            );
            for (final target in [t1, t2, t3]) {
              await s.handler.jumpTo(target.key);
              expect(
                await waitFor(
                  () =>
                      world.playingNow &&
                      s.handler.engine.current?.id == target.id,
                  label: '${target.id} berbunyi',
                  timeout: const Duration(seconds: 15),
                ),
                isTrue,
              );
            }

            s.provider.modes[t1.id] = BenchMode.slow;
            s.provider.slowDelays[t1.id] = const Duration(milliseconds: 2500);
            unawaited(s.handler.skipToPrevious());
            await Future<void>.delayed(const Duration(milliseconds: 40));
            unawaited(s.handler.skipToPrevious());
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await s.handler.skipToPrevious();

            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == t0.id,
                label: 'burst Previous mendarat di ${t0.id}',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
              reason: tap.dump(),
            );
            await Future<void>.delayed(const Duration(milliseconds: 2800));
            expect(s.handler.engine.current?.id, t0.id);
            expect(world.playingNow, isTrue);
          } finally {
            tap.stop();
            await s.close();
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    test(
      'F17-4 gapless: Next → Prev cepat selagi anak jendela target di '
      'ProcessingState.loading kembali ke t0 tanpa eskalasi-lompat',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          final t0 = bt('gl_w0', secs: 20);
          final t1 = bt('gl_w1', secs: 20);
          final t2 = bt('gl_w2', secs: 20);
          s.provider.modes[t1.id] = BenchMode.slow;
          s.provider.slowDelays[t1.id] = const Duration(seconds: 2);

          await s.handler.playTracks([t0, t1, t2], 0,
              kind: 'search', label: 'GlLoadingPrev');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == t0.id,
              label: '${t0.id} berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          // Tunggu _extendSourceToQueue memasang t1 & t2 ke jendela sumber.
          await Future<void>.delayed(const Duration(milliseconds: 400));
          tap.drain();

          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 60));
          expect(
            s.handler.playbackState.valueOrNull?.processingState,
            AudioProcessingState.loading,
          );
          await s.handler.skipToPrevious();

          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == t0.id,
              label: '${t0.id} kembali berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );
          await Future<void>.delayed(const Duration(milliseconds: 2300));
          tap.drain();
          expect(s.handler.engine.current?.id, t0.id);
          expect(world.playingNow, isTrue);
          expect(tap.countKind('eskalasi-lompat'), 0, reason: tap.dump());
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test(
      'F17-5 gapless: skipToNext & skipToPrevious manual di tengah '
      '_recovering aktif membatalkan pemulihan dan mendarat koheren',
      () async {
        // Varian A: skipToNext selama pemulihan rentang-tengah aktif (sesi bersih).
        final tapA = LogTap()..start();
        final sA = await world.openSession();
        try {
          world.platform.reopenProxyOnSeek = true;
          sA.provider.modes['gmr_a'] = BenchMode.adaptiveSeek403;
          final a = bt('gmr_a', secs: 30);
          final b = bt('gmr_b', secs: 20);
          await sA.handler.playTracks([a, b], 0,
              kind: 'search', label: 'GlMidNext');
          expect(
            await waitFor(
              () =>
                  world.playingNow && sA.handler.engine.current?.id == 'gmr_a',
              label: 'gmr_a berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          sA.provider.modeOverride = (t, {required isMuxed}) {
            if (t.id == 'gmr_a' && isMuxed) return BenchMode.slow;
            return null;
          };
          sA.provider.slowDelays['gmr_a'] = const Duration(seconds: 4);
          unawaited(sA.handler.seek(const Duration(seconds: 10)));
          expect(
            await waitFor(
              () => tapA.has('tangga-demosi-rentang'),
              label: 'pemulihan rentang-tengah gmr_a dimulai sebelum Next',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
            reason: tapA.dump(),
          );
          await sA.handler.skipToNext();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  sA.handler.engine.current?.id == 'gmr_b' &&
                  sA.handler.mediaItem.valueOrNull?.id == 'ytmusic|gmr_b',
              label: 'skipToNext mengalahkan pemulihan gapless ke gmr_b',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tapA.dump(),
          );
          await Future<void>.delayed(const Duration(milliseconds: 4200));
          expect(sA.handler.engine.current?.id, 'gmr_b');
          expect(sA.handler.mediaItem.valueOrNull?.id, 'ytmusic|gmr_b');
          expect(world.playingNow, isTrue);
        } finally {
          tapA.stop();
          await sA.close();
        }

        // Varian B: skipToPrevious selama pemulihan rentang-tengah aktif (sesi terpisah).
        final tapB = LogTap()..start();
        final sB = await world.openSession();
        try {
          world.platform.reopenProxyOnSeek = true;
          sB.provider.modes['gmr_d'] = BenchMode.adaptiveSeek403;
          final c = bt('gmr_c', secs: 20);
          final d = bt('gmr_d', secs: 30);
          await sB.handler.playTracks([c, d], 0,
              kind: 'search', label: 'GlMidPrev');
          expect(
            await waitFor(
              () =>
                  world.playingNow && sB.handler.engine.current?.id == 'gmr_c',
              label: 'gmr_c berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 400));
          await sB.handler.skipToNext();
          expect(
            await waitFor(
              () =>
                  world.playingNow && sB.handler.engine.current?.id == 'gmr_d',
              label: 'gmr_d berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          sB.provider.modeOverride = (t, {required isMuxed}) {
            if (t.id == 'gmr_d' && isMuxed) return BenchMode.slow;
            return null;
          };
          sB.provider.slowDelays['gmr_d'] = const Duration(seconds: 4);
          unawaited(sB.handler.seek(const Duration(seconds: 10)));
          expect(
            await waitFor(
              () => tapB.has('tangga-demosi-rentang'),
              label: 'pemulihan rentang-tengah gmr_d dimulai sebelum Previous',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
            reason: tapB.dump(),
          );
          await sB.handler.skipToPrevious();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  sB.handler.engine.current?.id == 'gmr_c' &&
                  sB.handler.mediaItem.valueOrNull?.id == 'ytmusic|gmr_c',
              label: 'skipToPrevious mengalahkan pemulihan gapless ke gmr_c',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tapB.dump(),
          );
          await Future<void>.delayed(const Duration(milliseconds: 4200));
          expect(sB.handler.engine.current?.id, 'gmr_c');
          expect(sB.handler.mediaItem.valueOrNull?.id, 'ytmusic|gmr_c');
          expect(world.playingNow, isTrue);
        } finally {
          tapB.stop();
          await sB.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'F17-6: seek manual di tengah pemulihan trek sama (crossfade & gapless) '
      '+ paritas skip PauseCause.user di gapless (jendela & riwayat)',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          // Varian A: seek selama pemulihan rentang-tengah trek sama (crossfade & gapless).
          for (final xf in [true, false]) {
            if (xf) {
              await toCrossfade(s);
            } else {
              await s.handler.setTransitionMode('gapless');
            }
            world.platform.reopenProxyOnSeek = true;
            final id = xf ? 'ska_xf' : 'ska_gl';
            s.provider.modeOverride = null;
            s.provider.modes[id] = BenchMode.adaptiveSeek403;
            await s.handler.playTracks([bt(id, secs: 30)], 0,
                kind: 'search', label: 'MidSeek$id');
            expect(
              await waitFor(
                () => world.playingNow && s.handler.engine.current?.id == id,
                label: '$id berbunyi',
                timeout: const Duration(seconds: 15),
              ),
              isTrue,
            );
            await Future<void>.delayed(const Duration(milliseconds: 300));
            s.provider.modeOverride = (t, {required isMuxed}) {
              if (t.id == id && isMuxed) return BenchMode.slow;
              return null;
            };
            s.provider.slowDelays[id] = const Duration(milliseconds: 1500);
            unawaited(s.handler.seek(const Duration(seconds: 5)));
            await Future<void>.delayed(const Duration(milliseconds: 250));
            await s.handler.seek(const Duration(seconds: 14));
            expect(
              await waitFor(
                () =>
                    world.playingNow &&
                    s.handler.engine.current?.id == id &&
                    s.handler.position >= const Duration(seconds: 13),
                label: '$id pulih langsung ke seek 14 dtk (${xf ? 'xf' : 'gl'})',
                timeout: const Duration(seconds: 20),
              ),
              isTrue,
              reason: tap.dump(),
            );
          }

          // Varian B: paritas PauseCause.user di gapless (jendela & riwayat).
          s.provider.modeOverride = null;
          world.platform.reopenProxyOnSeek = false;
          await s.handler.setTransitionMode('gapless');
          final pu0 = bt('pu_0', secs: 20);
          final pu1 = bt('pu_1', secs: 20);
          final pu2 = bt('pu_2', secs: 20);
          await s.handler.playTracks([pu0, pu1, pu2], 0,
              kind: 'search', label: 'GlUserPause');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'pu_0',
              label: 'pu_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 400));

          await s.handler.pause();
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(s.handler.playIntentActive, isFalse);

          await s.handler.skipToNext();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(s.handler.engine.current?.id, 'pu_1');
          expect(s.handler.playIntentActive, isFalse);
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(world.playingNow, isFalse);

          await s.handler.skipToPrevious();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(s.handler.engine.current?.id, 'pu_0');
          expect(s.handler.playIntentActive, isFalse);
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(world.playingNow, isFalse);

          // Jalur riwayat saat jeda sadar pengguna: jumpTo ke pu_1 mengeluarkan pu_0 dari jendela.
          await s.handler.jumpTo(pu1.key);
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'pu_1',
              label: 'pu_1 berbunyi setelah jumpTo',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await s.handler.pause();
          await s.handler.skipToPrevious();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(s.handler.engine.current?.id, 'pu_0');
          expect(s.handler.playIntentActive, isFalse);
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(world.playingNow, isFalse);
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 120)),
    );
  });
}
