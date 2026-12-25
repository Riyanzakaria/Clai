// Formasi lompat-sebelumnya ke trek bercap senyap (insiden 2.1.2):
//
// Menguji dua titik masuk (akhir alami & Next manual), kegagalan riwayat
// di mode crossfade, dan varian sembuh:
//  1. Akhir alami → trek berikutnya menggantung >6 dtk (cap senyap terbit) →
//     maju mendarat di trek sehat (<3 dtk) → skipToPrevious() ke target gagal:
//     pintu menolak memotong (honor=false), tangga mencoba target, pemulihan
//     mengambil alih tanpa crossfade-putar-gagal maupun kebangkitan
//     mediaItem mati di atas pemain idle dengan playIntentActive=false.
//  2. Next manual → target tercap senyap → maju ke trek sehat →
//     skipToPrevious() setelah target pulih: target berbunyi dan
//     cap-senyap-gugur tercatat.
import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18763;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  test(
    'akhir alami → cap senyap → skipToPrevious ke target gagal '
    'pulih lewat L-10 tanpa dead reconcile (crossfade)',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      var deadReconcileObserved = false;
      late final StreamSubscription<PlaybackState> psSub;
      psSub = s.handler.playbackState.listen((st) {
        final itemId = s.handler.mediaItem.valueOrNull?.id;
        final curId = s.handler.engine.current?.id;
        if (!s.handler.playIntentActive &&
            st.processingState == AudioProcessingState.idle &&
            itemId == 'ytmusic|ls_b' &&
            curId == 'ls_a') {
          deadReconcileObserved = true;
        }
      });
      try {
        await toCrossfade(s);
        final tracks = [
          bt('ls_0', secs: 2),
          bt('ls_a', secs: 20),
          bt('ls_b', secs: 20),
        ];
        s.provider.modes['ls_a'] = BenchMode.hang;
        await s.handler.playTracks(tracks, 0, kind: 'search', label: 'LompatSenyap');

        expect(
          await waitFor(
            () =>
                tap.has('cap-umur-upaya') &&
                world.playingNow &&
                s.handler.engine.current?.id == 'ls_b',
            label: 'akhir alami → cap senyap ls_a → ls_b berbunyi',
            timeout: const Duration(seconds: 40),
          ),
          isTrue,
          reason: 'sesi harus menerbitkan cap senyap pada ls_a lalu berbunyi di ls_b\n'
              '${tap.dump()}',
        );
        tap.drain();

        s.provider.modes['ls_a'] = BenchMode.fail;
        await s.handler.skipToPrevious();
        tap.drain();

        expect(
          tap.ofKindWith('pintu-ditolak', 'capKunci=ytmusic:ls_a').any(
            (e) =>
                e.detail.contains('honor=false') &&
                e.detail.contains('suspect=true') &&
                e.detail.contains('capJenis=senyap') &&
                e.detail.contains('subjek=ytmusic:ls_a'),
          ),
          isTrue,
          reason: 'pintu harus mencatat penolakan potong dengan honor=false '
              'untuk ls_a bercap senyap\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu ls_a'),
          isEmpty,
          reason: 'perintah Previous eksplisit tidak pernah dipotong di pintu\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('crossfade-tangga-gagal', 'Lagu ls_a').length,
          greaterThanOrEqualTo(1),
          reason: 'tangga muat harus benar-benar mencoba ls_a\n${tap.dump()}',
        );
        expect(
          tap.countKind('crossfade-putar-gagal'),
          0,
          reason: 'kegagalan kepala perintah skipToPrevious tidak boleh masuk '
              'jalur rekonsiliasi usang\n${tap.dump()}',
        );
        expect(
          deadReconcileObserved,
          isFalse,
          reason: 'mediaItem ls_b tidak boleh dibangkitkan di atas pemain idle '
              'dengan playIntentActive=false saat engine masih di ls_a',
        );
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu ls_a').length,
          1,
          reason: 'ekonomi pemulihan harus mengambil alih tepat sekali atas ls_a\n'
              '${tap.dump()}',
        );
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'ls_b',
            label: 'sesi pulih kembali memutar trek sehat ls_b',
            timeout: const Duration(seconds: 90),
          ),
          isTrue,
          reason: 'pemulihan harus mengembalikan putaran sehat pada ls_b\n'
              '${tap.dump()}',
        );
      } finally {
        await psSub.cancel();
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 180)),
  );

  test(
    'Next manual → cap senyap → skipToPrevious ke target yang sembuh '
    'berbunyi & menggugurkan cap senyap (cap-senyap-gugur)',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('lh_0', secs: 20),
          bt('lh_a', secs: 20),
          bt('lh_b', secs: 20),
        ];
        await s.handler.playTracks(tracks, 0, kind: 'search', label: 'SembuhSenyap');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'lh_0',
            label: 'lh_0 berbunyi',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );

        s.provider.modes['lh_a'] = BenchMode.hang;
        unawaited(s.handler.skipToNext());
        expect(
          await waitFor(
            () =>
                tap.has('cap-umur-upaya') &&
                world.playingNow &&
                s.handler.engine.current?.id == 'lh_b',
            label: 'Next → cap senyap lh_a → maju ke lh_b berbunyi',
            timeout: const Duration(seconds: 40),
          ),
          isTrue,
          reason: 'cap senyap lh_a harus terbit sebelum mendarat di lh_b\n'
              '${tap.dump()}',
        );
        tap.drain();

        s.provider.modes['lh_a'] = BenchMode.ok;
        await s.handler.skipToPrevious();
        expect(
          await waitFor(
            () =>
                world.playingNow &&
                s.handler.engine.current?.id == 'lh_a' &&
                tap.has('cap-senyap-gugur'),
            label: 'lh_a berbunyi & menggugurkan cap senyap',
            timeout: const Duration(seconds: 20),
          ),
          isTrue,
          reason: 'lh_a yang sembuh harus berbunyi dan menerbitkan '
              'cap-senyap-gugur\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('pintu-ditolak', 'capKunci=ytmusic:lh_a').any(
            (e) =>
                e.detail.contains('honor=false') &&
                e.detail.contains('suspect=true') &&
                e.detail.contains('capJenis=senyap'),
          ),
          isTrue,
          reason: 'pintu harus mencatat penolakan potong dengan honor=false\n'
              '${tap.dump()}',
        );
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );

  group('Sapuan tepi navigasi & interaksi niat', () {
    test(
      'burst Prev/Next cepat melintasi target bercap & gapless Next→Prev '
      'membatalkan eskalasi-lompat maju',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await toCrossfade(s);
          s.provider.modes['lb_slow'] = BenchMode.slow;
          s.provider.slowDelays['lb_slow'] = const Duration(seconds: 3);
          final tracks = [
            bt('lb_0', secs: 20),
            bt('lb_slow', secs: 20),
            bt('lb_ok', secs: 20),
          ];
          await s.handler.playTracks(tracks, 0, kind: 'search', label: 'Burst');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'lb_0',
              label: 'lb_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 50));
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await s.handler.skipToPrevious();
          await s.handler.skipToNext();
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'lb_ok',
              label: 'burst berakhir pada lb_ok',
              timeout: const Duration(seconds: 25),
            ),
            isTrue,
            reason: tap.dump(),
          );
          tap.drain();
          expect(tap.countKind('crossfade-putar-gagal'), 0);

          // Gapless Next → Prev cepat membatalkan verifikasi maju agar tidak eskalasi maju.
          await s.handler.setTransitionMode('gapless');
          final glTracks = [
            bt('gx_0', secs: 20),
            bt('gx_1', secs: 20),
            bt('gx_2', secs: 20),
          ];
          await s.handler.playTracks(glTracks, 0, kind: 'search', label: 'GlRev');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'gx_0',
              label: 'gx_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          tap.drain();
          await s.handler.skipToNext();
          await s.handler.skipToPrevious();
          await Future<void>.delayed(const Duration(milliseconds: 1800));
          tap.drain();
          expect(tap.countKind('eskalasi-lompat'), 0, reason: tap.dump());
          expect(s.handler.engine.current?.id, 'gx_0');
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 120)),
    );

    test(
      'batas antrean & jeda sadar vs autoStop: Next di akhir / Prev di awal '
      'tidak memaksa putar dari jeda user & memulihkan sesi dari autoStop',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await toCrossfade(s);
          final t0 = bt('bd_0', secs: 20);
          final t1 = bt('bd_1', secs: 20);
          await s.handler.playTracks([t0, t1], 0, kind: 'search', label: 'Batas');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'bd_0',
              label: 'bd_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          // >3s restart pada trek yang sedang berbunyi
          await Future<void>.delayed(const Duration(milliseconds: 3200));
          await s.handler.skipToPrevious();
          expect(s.handler.engine.current?.id, 'bd_0');
          expect(world.playingNow, isTrue);

          // Jeda sadar pengguna: Next/Prev tidak menyalakan niat atau autoplay
          await s.handler.pause();
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(s.handler.playIntentActive, isFalse);
          await s.handler.skipToNext();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(s.handler.engine.current?.id, 'bd_1');
          expect(s.handler.playIntentActive, isFalse);
          expect(s.handler.lastPauseCause, PauseCause.user);
          expect(world.playingNow, isFalse);

          // Next pada trek terakhir (antrean habis) tetap diam ketika user-paused
          await s.handler.skipToNext();
          expect(s.handler.playIntentActive, isFalse);
          expect(world.playingNow, isFalse);

          // Reconcile guard saat jeda sadar + gagal: tidak resurrect mediaItem ke idle player
          s.provider.modes['bd_0'] = BenchMode.fail;
          await s.handler.skipToPrevious();
          expect(s.handler.mediaItem.valueOrNull?.id, isNot('ytmusic|bd_1'));
          expect(s.handler.playIntentActive, isFalse);

          // Sekarang bangkitkan autoStop pada sesi 2 trek gagal → pulih via skipToPrevious dari autoStop
          s.provider.modes['st_0'] = BenchMode.fail;
          s.provider.modes['st_1'] = BenchMode.fail;
          s.provider.modes['st_2'] = BenchMode.fail;
          await s.handler.playTracks(
            [bt('st_0'), bt('st_1'), bt('st_2')],
            0,
            kind: 'search',
            label: 'AutoStop',
          );
          expect(
            await waitFor(
              () => s.handler.lastPauseCause == PauseCause.autoStop,
              label: 'sesi masuk autoStop',
              timeout: const Duration(seconds: 40),
            ),
            isTrue,
            reason: tap.dump(),
          );
          // Pulihkan st_1 (ada di riwayat) lalu tekan Next/Previous dari autoStop
          s.provider.modes['st_1'] = BenchMode.ok;
          await s.handler.skipToPrevious();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.lastPauseCause == PauseCause.none &&
                  s.handler.playIntentActive,
              label: 'skipToPrevious dari autoStop menyegarkan niat & memutar',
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
      timeout: const Timeout(Duration(seconds: 120)),
    );

    test(
      'skip di tengah pemulihan rentang-tengah aktif membatalkan pemulihan lama '
      '& mendarat bersih di trek tujuan',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await toCrossfade(s);
          world.platform.reopenProxyOnSeek = true;
          s.provider.modes['mr_a'] = BenchMode.adaptiveSeek403;
          final a = bt('mr_a', secs: 30);
          final b = bt('mr_b', secs: 20);
          await s.handler.playTracks([a, b], 0, kind: 'search', label: 'MidSkip');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'mr_a',
              label: 'mr_a berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          s.provider.modeOverride = (t, {required isMuxed}) {
            if (t.id == 'mr_a' && isMuxed) return BenchMode.slow;
            return null;
          };
          s.provider.slowDelays['mr_a'] = const Duration(seconds: 4);
          unawaited(s.handler.seek(const Duration(seconds: 10)));
          await Future<void>.delayed(const Duration(milliseconds: 250));
          await s.handler.skipToNext();
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'mr_b',
              label: 'skipToNext mengalahkan pemulihan rentang-tengah ke mr_b',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
          await Future<void>.delayed(const Duration(seconds: 4));
          expect(s.handler.engine.current?.id, 'mr_b');
          expect(world.playingNow, isTrue);
        } finally {
          tap.stop();
          await s.close();
        }
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    test(
      'repro foreground 2.1.2 (skip 3x burst → seek tengah + batas/idle + play rebuild)',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await toCrossfade(s);
          world.platform.reopenProxyOnSeek = true;
          final f0 = bt('fg_0', secs: 30);
          final f1 = bt('fg_1', secs: 30);
          final f2 = bt('fg_2', secs: 30);
          final f3 = bt('fg_3', secs: 30);
          s.provider.modes['fg_3'] = BenchMode.slow;
          s.provider.slowDelays['fg_3'] = const Duration(milliseconds: 500);

          await s.handler.playTracks([f0, f1, f2, f3], 0,
              kind: 'search', label: 'FgBurst');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'fg_0',
              label: 'fg_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );

          // Skip 3x beruntun lalu seek ke tengah SELAGI fg_3 masih memuat.
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 40));
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 40));
          unawaited(s.handler.skipToNext());
          await Future<void>.delayed(const Duration(milliseconds: 80));
          expect(s.handler.engine.current?.id, 'fg_3');
          await s.handler.seek(const Duration(seconds: 11));

          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'fg_3' &&
                  s.handler.position >= const Duration(seconds: 10),
              label: 'fg_3 berbunyi koheren di posisi seek tengah (~11 dtk)',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
          tap.drain();

          // Ketukan Next di ujung antrean tidak boleh mem-basi-kan pemilik errorStream fg_3.
          await s.handler.skipToNext();
          s.provider.modes['fg_3'] = BenchMode.adaptiveSeek403;
          world.platform.postReadyFailures['fg_3'] = const PostReadyFailureSpec(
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
                  s.handler.engine.current?.id == 'fg_3' &&
                  s.handler.position >= const Duration(seconds: 10),
              label: 'p.errorStream fg_3 tetap memulihkan sesudah Next ujung antrean',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );
          expect(tap.countKind('galat-terkalahkan-gugur'), 0, reason: tap.dump());
          expect(tap.countKind('sesi-zombi'), 0, reason: tap.dump());

          // Item 3A & Item 8: bila trek terkomit jatuh ke idle senyap (tanpa errorStream),
          // play() wajib membangun ulang bersih di posisi aman alih-alih no-op di idle.
          tap.drain();
          s.provider.modes['fg_3'] = BenchMode.ok;
          world.platform.postReadyFailures['fg_3'] = const PostReadyFailureSpec(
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
              label: 'fg_3 jatuh ke idle senyap pasca-komit',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
          );
          await s.handler.play();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'fg_3' &&
                  s.handler.playIntentActive &&
                  s.handler.position >= const Duration(seconds: 9),
              label: 'play() membangkitkan ulang fg_3 dari idle di posisi tengah',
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

    test(
      'paralel gapless: _previousViaHistoryCore memutar aktif, holdPlayFuture tidak memblokir, & serah-terima gagal',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          await s.handler.setTransitionMode('gapless');
          world.platform.holdPlayFuture = true;
          final g0 = bt('gh_0', secs: 25);
          final g1 = bt('gh_1', secs: 25);
          final g2 = bt('gh_2', secs: 25);
          await s.handler.playTracks([g0, g1, g2], 0,
              kind: 'search', label: 'GlHist');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'gh_0',
              label: 'gh_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          // jumpTo memisahkan g0 keluar dari jendela agar skipToPrevious lewat riwayat.
          await s.handler
              .jumpTo(g1.key)
              .timeout(const Duration(seconds: 8));
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'gh_1',
              label: 'gh_1 berbunyi setelah jumpTo',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );

          await s.handler.skipToPrevious().timeout(const Duration(seconds: 8));
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'gh_0' &&
                  s.handler.playIntentActive,
              label: '_previousViaHistoryCore tetap memutar aktif & tidak terjeda',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Varian riwayat gagal di gapless menyerah-terima ke L-10.
          await s.handler.jumpTo(g2.key).timeout(const Duration(seconds: 8));
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'gh_2',
              label: 'gh_2 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          s.provider.modes['gh_0'] = BenchMode.fail;
          await s.handler.skipToPrevious().timeout(const Duration(seconds: 8));
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'gh_2' &&
                  s.handler.playIntentActive,
              label: 'kegagalan historyPrevious gapless pulih ke gh_2',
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

    test(
      'antrean 1 lagu selesai alami tanpa spam ulang-trek-sama & Pause/Play pulih dari idle',
      () async {
        final tap = LogTap()..start();
        final s = await world.openSession();
        try {
          s.handler.engine.autoplayEnabled = false;
          final single = bt('one_0', secs: 2);
          await s.handler.playTracks([single], 0,
              kind: 'search', label: 'OneTrack');
          expect(
            await waitFor(
              () => s.handler.engine.current?.id == 'one_0',
              label: 'one_0 mulai',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 4800));
          expect(
            tap.countKind('ulang-trek-sama'),
            0,
            reason: 'akhir alami antrean 1 lagu tidak boleh menyepam log ulang-trek-sama\n'
                '${tap.dump()}',
          );

          // Batas awal dari keadaan mati (idle, played kosong): skipToPrevious membangun ulang.
          await toCrossfade(s);
          final longTrack = bt('rev_0', secs: 30);
          await s.handler.playTracks([longTrack], 0,
              kind: 'search', label: 'Revival');
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'rev_0',
              label: 'rev_0 berbunyi',
              timeout: const Duration(seconds: 15),
            ),
            isTrue,
          );
          await s.handler.seek(const Duration(seconds: 8));
          await Future<void>.delayed(const Duration(milliseconds: 300));
          world.platform.postReadyFailures['rev_0'] = const PostReadyFailureSpec(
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
              label: 'rev_0 jatuh ke idle pasca-komit di ~8 dtk',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
          );
          await s.handler.pause();
          await s.handler.play();
          expect(
            await waitFor(
              () =>
                  world.playingNow &&
                  s.handler.engine.current?.id == 'rev_0' &&
                  s.handler.position >= const Duration(seconds: 7),
              label: 'Pause → idle → Play membangun ulang rev_0 di ~8 dtk',
              timeout: const Duration(seconds: 20),
            ),
            isTrue,
            reason: tap.dump(),
          );

          // Batas awal (<=3 dtk, played.isEmpty) saat sumber idle: skipToPrevious menghidupkan ulang.
          await s.handler.seek(const Duration(milliseconds: 200));
          await Future<void>.delayed(const Duration(milliseconds: 200));
          world.platform.postReadyFailures['rev_0'] = const PostReadyFailureSpec(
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
              label: 'rev_0 jatuh ke idle pada posisi <=3 dtk',
              timeout: const Duration(seconds: 10),
            ),
            isTrue,
          );
          await s.handler.skipToPrevious();
          expect(
            await waitFor(
              () => world.playingNow && s.handler.engine.current?.id == 'rev_0',
              label: 'skipToPrevious pada batas idle membangun ulang rev_0',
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
  });
}
