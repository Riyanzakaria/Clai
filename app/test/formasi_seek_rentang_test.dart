import 'package:audio_service/audio_service.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/services/gate_metrics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18761;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  Future<void> runSeekFormation({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      world.platform.reopenProxyOnSeek = true;
      var exclusions = 0;
      s.handler.directRejectedHook = (_) => exclusions++;

      final id1 = '${prefix}seek1';
      final id2 = '${prefix}next2';
      final tracks = [bt(id1, secs: 30), bt(id2, secs: 30)];
      s.provider.modes[id1] = BenchMode.adaptiveSeek403;

      final failuresBefore = GateMetrics.instance.playbackFailures;
      await s.handler.playTracks(tracks, 0, kind: 'search', label: 'Seek $prefix');
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: trek utama mulai berbunyi',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
      );

      // Pastikan posisi bergerak > 0 sehingga sesi terkomit tercatat sudah berbunyi.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      const seekTarget = Duration(seconds: 12);
      await s.handler.seek(seekTarget);

      expect(
        await waitFor(
          () =>
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.playbackState.valueOrNull?.position != null &&
              s.handler.position >= const Duration(seconds: 11),
          label: '$prefix: bangun ulang bersih ke muxed mendarat di target seek & berbunyi',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      expect(world.platform.detectedMixedByteContainers, 0);
      expect(
        tap.collected.where((e) => e.detail.contains('media3=3003')),
        isEmpty,
        reason: tap.dump(),
      );
      expect(tap.ofKind('pemulihan-tanpa-tangga'), isEmpty, reason: tap.dump());
      expect(exclusions, 0);
      expect(
        GateMetrics.instance.playbackFailures - failuresBefore,
        0,
        reason: 'kegagalan rentang tengah tidak boleh dihitung gagal asli',
      );
      expect(s.handler.lastPauseCause, PauseCause.none);
      expect(s.handler.debugLoadRung, LoadLadder.rungMuxedUri);

      // Trek berikutnya harus kembali mencoba audio-only (muxed tidak lengket lintas trek).
      await s.handler.skipToNext();
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: trek berikutnya mulai berbunyi',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
      );
      expect(s.handler.debugLoadRung, LoadLadder.rungAdaptiveProxy);

      // Putar ulang trek id1 sesudahnya wajib tetap sehat.
      await s.handler.playTracks(tracks, 0, kind: 'search', label: 'Seek $prefix');
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: putar ulang sesudahnya berhasil',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
      );
      expect(GateMetrics.instance.playbackFailures - failuresBefore, 0);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runNoSeekBoundaryFormation({
    required bool xf,
    required String prefix,
    bool staleUpdatePositionOnError = false,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      world.platform.staleUpdatePositionOnError = staleUpdatePositionOnError;
      var exclusions = 0;
      s.handler.directRejectedHook = (_) => exclusions++;

      final id1 = '${prefix}auto1';
      final id2 = '${prefix}next2';
      final tracks = [bt(id1, secs: 6), bt(id2, secs: 6)];
      s.provider.modes[id1] = BenchMode.adaptiveSeek403;
      world.platform.proxyWindowReopenAt[id1] = const Duration(milliseconds: 1200);

      final failuresBefore = GateMetrics.instance.playbackFailures;
      await s.handler.playTracks(tracks, 0, kind: 'search', label: 'Boundary $prefix');

      expect(
        await waitFor(
          () => tap.has('tangga-demosi-rentang') && world.playingNow,
          label: '$prefix: batas 1 MiB tanpa seek pulih ke muxed di posisi lanjut',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Posisi pemulihan harus mempertahankan posisi dekat titik gagal (>= 1000 ms), bukan restart 0:00.
      final detail = tap.ofKind('tangga-demosi-rentang').first.detail;
      final posMatch = RegExp(r'pulih ke posisi (\d+) md').firstMatch(detail);
      expect(posMatch, isNotNull, reason: detail);
      final restoredMs = int.parse(posMatch!.group(1)!);
      expect(
        restoredMs,
        greaterThanOrEqualTo(1000),
        reason: 'tidak boleh restart dari 0:00 ($detail)',
      );

      expect(
        await waitFor(
          () => s.handler.engine.current?.id == id2 && world.playingNow,
          label: '$prefix: trek berlanjut alami hingga tamat & maju ke pengikut tanpa restart kedua',
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(tap.countKind('tangga-demosi-rentang'), 1);
      expect(
        tap.ofKind('ulang-trek-sama').where((e) => e.detail.contains('tanda=ulang')),
        isEmpty,
        reason: tap.dump(),
      );
      expect(tap.ofKind('pemulihan-tanpa-tangga'), isEmpty, reason: tap.dump());
      expect(exclusions, 0);
      expect(GateMetrics.instance.playbackFailures - failuresBefore, 0);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi seek & rentang tengah pasca-komit', () {
    test('crossfade + seek adaptif 403 → bangun ulang muxed bersih di target',
        () => runSeekFormation(xf: true, prefix: 'xf_'));

    test('gapless + seek adaptif 403 → bangun ulang muxed bersih di target',
        () => runSeekFormation(xf: false, prefix: 'gl_'));

    test(
        'Kelanjutan tanpa seek (crossfade): batas jendela 1 MiB 403 → pulih '
        'muxed dekat posisi gagal (bukan 0) & tamat alami',
        () => runNoSeekBoundaryFormation(xf: true, prefix: 'axf_'));

    test(
        'Kelanjutan tanpa seek (gapless): batas jendela 1 MiB 403 → pulih '
        'muxed dekat posisi gagal (bukan 0) & tamat alami',
        () => runNoSeekBoundaryFormation(xf: false, prefix: 'agl_'));

    test(
        'Tanpa seek setia-HP (crossfade): idle membawa 1 ms basi → pulih '
        'ke posisi berbunyi (>= 1000 ms) bukan 1 ms & tamat alami',
        () => runNoSeekBoundaryFormation(
            xf: true, prefix: 'sxf_', staleUpdatePositionOnError: true));

    test(
        'Tanpa seek setia-HP (gapless): idle membawa 1 ms basi → pulih '
        'ke posisi berbunyi (>= 1000 ms) bukan 1 ms & tamat alami',
        () => runNoSeekBoundaryFormation(
            xf: false, prefix: 'sgl_', staleUpdatePositionOnError: true));
  });

  group('Unit pemulihan posisi rentang tengah', () {
    test('idle + 1 ms basi memilih posisi berbunyi terakhir, bukan 1 ms', () {
      expect(
        resolveMidStreamRestorePosition(
          attemptKey: 'ytmusic:KrQQ9ffKqUA',
          recentUserSeekPos: null,
          playerState: ProcessingState.idle,
          livePosition: const Duration(milliseconds: 1),
          soundedKey: 'ytmusic:KrQQ9ffKqUA',
          soundedPosition: const Duration(seconds: 65),
          fallbackLastPosition: const Duration(milliseconds: 1),
          fallbackFromPostCommitIdle: true,
        ),
        const Duration(seconds: 65),
      );
    });

    test('ready memilih nilai paling maju antara posisi hidup dan berbunyi; seek menang; idle lama ditolak', () {
      expect(
        resolveMidStreamRestorePosition(
          attemptKey: 'ytmusic:k1',
          recentUserSeekPos: null,
          playerState: ProcessingState.ready,
          livePosition: const Duration(seconds: 70),
          soundedKey: 'ytmusic:k1',
          soundedPosition: const Duration(seconds: 65),
          fallbackLastPosition: Duration.zero,
          fallbackFromPostCommitIdle: false,
        ),
        const Duration(seconds: 70),
      );
      expect(
        resolveMidStreamRestorePosition(
          attemptKey: 'ytmusic:k1',
          recentUserSeekPos: const Duration(seconds: 12),
          playerState: ProcessingState.idle,
          livePosition: const Duration(milliseconds: 1),
          soundedKey: 'ytmusic:k1',
          soundedPosition: const Duration(seconds: 65),
          fallbackLastPosition: const Duration(milliseconds: 1),
          fallbackFromPostCommitIdle: true,
        ),
        const Duration(seconds: 12),
      );
      expect(
        resolveMidStreamRestorePosition(
          attemptKey: 'ytmusic:k2',
          recentUserSeekPos: null,
          playerState: ProcessingState.idle,
          livePosition: const Duration(milliseconds: 1),
          soundedKey: 'ytmusic:k1',
          soundedPosition: const Duration(seconds: 65),
          fallbackLastPosition: const Duration(milliseconds: 1),
          fallbackFromPostCommitIdle: true,
        ),
        Duration.zero,
      );
    });
  });

  group('Sapuan kasus tepi seek', () {
    test('seek saat jeda: pulih ke muxed pada posisi target tetapi tetap jeda',
        () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        world.platform.reopenProxyOnSeek = true;
        world.platform.staleUpdatePositionOnError = true;
        final t = bt('paused_seek', secs: 30);
        s.provider.modes[t.id] = BenchMode.adaptiveSeek403;
        await s.handler.playTracks([t], 0, kind: 'search', label: 'Paused Seek');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == t.id,
            label: 'trek berbunyi sebelum jeda',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.handler.pause();
        expect(world.playingNow, isFalse);

        await s.handler.seek(const Duration(seconds: 14));
        expect(
          await waitFor(
            () => tap.has('tangga-demosi-rentang'),
            label: 'demosi rentang saat jeda selesai',
            timeout: const Duration(seconds: 25),
          ),
          isTrue,
          reason: tap.dump(),
        );
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(world.playingNow, isFalse);
        expect(s.handler.lastPauseCause, PauseCause.user);
        expect(
          s.handler.position,
          greaterThanOrEqualTo(const Duration(seconds: 13)),
        );
      } finally {
        tap.stop();
        await s.close();
      }
    });

    test('seek pada trek terakhir + RepeatMode.one: tetap pada trek, mode ulang terjaga',
        () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        world.platform.reopenProxyOnSeek = true;
        final last = bt('last_r1', secs: 30);
        s.provider.modes[last.id] = BenchMode.adaptiveSeek403;
        await s.handler.setRepeatMode(AudioServiceRepeatMode.one);
        await s.handler.playTracks([last], 0, kind: 'search', label: 'Repeat1 Seek');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == last.id,
            label: 'trek terakhir mulai',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.handler.seek(const Duration(seconds: 15));
        expect(
          await waitFor(
            () =>
                tap.has('tangga-demosi-rentang') &&
                world.playingNow &&
                s.handler.engine.current?.id == last.id &&
                s.handler.position >=
                    const Duration(seconds: 14),
            label: 'trek terakhir pulih & tetap ulang-satu',
            timeout: const Duration(seconds: 25),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(s.handler.engine.repeat, RepeatMode.one);
      } finally {
        tap.stop();
        await s.close();
      }
    });

    test('seek di tengah ramp crossfade membatalkan ramp & menjaga trek aktif tetap berbunyi',
        () async {
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(3);
        final a = bt('ramp_a', secs: 6);
        final b = bt('ramp_b', secs: 20);
        await s.handler.playTracks([a, b], 0, kind: 'search', label: 'Ramp Seek');
        expect(
          await waitFor(
            () =>
                s.handler.engine.current?.id == a.id &&
                s.handler.crossfadeRampingForTest,
            label: 'ramp crossfade a→b aktif',
            timeout: const Duration(seconds: 20),
          ),
          isTrue,
        );
        await s.handler.seek(const Duration(seconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(s.handler.crossfadeRampingForTest, isFalse);
        expect(s.handler.engine.current?.id, a.id);
        expect(world.playingNow, isTrue);
      } finally {
        await s.close();
      }
    });

    test('trek lokal gagal 3003 tidak memicu demosi tangga muxed', () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        const local = Track(
          key: TrackKey('local', 'loc1'),
          title: 'Lokal Rusak',
          artistNames: 'Artis',
          duration: Duration(seconds: 20),
          playableRef: 'content://media/external/audio/media/99',
        );
        world.platform.postReadyFailures[local.id] = const PostReadyFailureSpec(
          failAfter: Duration(milliseconds: 300),
          errorCode: 0,
          errorMessage:
              'Source error | natif: media3=3003 (ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED)',
        );
        await s.handler.playTracks([local], 0, kind: 'search', label: 'Local Seek');
        expect(
          await waitFor(
            () => tap.has('player-error'),
            label: 'galat trek lokal ditangani jalur normal',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(tap.has('tangga-demosi-rentang'), isFalse);
        expect(tap.has('bangun-ulang-rentang'), isFalse);
        expect(s.handler.debugLoadRung, LoadLadder.rungAdaptiveProxy);
      } finally {
        tap.stop();
        await s.close();
      }
    });

    test('pemenang sudah muxed + galat 2008 → bangun ulang instans muxed segar di posisi target & seek cepat mendarat di target terbaru', () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        var exclusions = 0;
        s.handler.directRejectedHook = (_) => exclusions++;
        // Paksa pemenang lengket sudah di anak muxed sebelum trek dimuat.
        s.provider.modes['pre_a'] = BenchMode.adaptiveSeek403;
        world.platform.reopenProxyOnSeek = true;
        final pre = bt('pre_a', secs: 30);
        await s.handler.playTracks([pre], 0, kind: 'search', label: 'PreMux');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == pre.id,
            label: 'pre_a berbunyi',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.handler.seek(const Duration(seconds: 8));
        expect(
          await waitFor(
            () => tap.has('tangga-demosi-rentang') && world.playingNow,
            label: 'sesi sudah di anak muxed',
            timeout: const Duration(seconds: 25),
          ),
          isTrue,
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungMuxedUri);

        // Sekarang trek baru mulai dari audio-only, lalu memicu sendiri demosi muxed pada galat 2008 pasca-seek.
        final muxTrack = bt('already_mux', secs: 30);
        final failuresBefore = GateMetrics.instance.playbackFailures;
        await s.handler.playTracks([muxTrack], 0, kind: 'search', label: 'MuxSeek');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == muxTrack.id,
            label: 'already_mux berbunyi di anak audio-only',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungAdaptiveProxy);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // Spam seek cepat lalu memicu kegagalan 2008 sekali sebelum instans muxed bersih.
        await s.handler.seek(const Duration(seconds: 11));
        await s.handler.seek(const Duration(seconds: 16));
        world.platform.postReadyFailures[muxTrack.id] = const PostReadyFailureSpec(
          failAfter: Duration.zero,
          errorCode: 0,
          errorMessage:
              'Source error | natif: media3=2008 (ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)',
          once: true,
        );
        expect(
          await waitFor(
            () =>
                tap.ofKindWith('tangga-demosi-rentang', muxTrack.title).isNotEmpty &&
                world.playingNow &&
                s.handler.position >= const Duration(seconds: 15),
            label: 'already_mux mendemosi dirinya ke muxed bersih di target terbaru (>=15 dtk)',
            timeout: const Duration(seconds: 20),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungMuxedUri);

        // Trek pemenang yang memang sudah di muxed sejak muat awal + galat 2008 →
        // membangun ulang instans muxed segar ('bangun-ulang-rentang') di target,
        // sementara trek berikutnya tetap mulai di audio-only.
        final muxWin = bt('mux_win', secs: 30);
        s.provider.modeOverride = (t, {required isMuxed}) {
          if (t.id == muxWin.id) {
            return isMuxed ? BenchMode.adaptiveSeek403 : BenchMode.fail;
          }
          return s.provider.modeOf(t);
        };
        await s.handler.playTracks([muxWin], 0, kind: 'search', label: 'MuxWin');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == muxWin.id,
            label: 'mux_win menang langsung di anak muxed',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungMuxedUri);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await s.handler.seek(const Duration(seconds: 11));
        await s.handler.seek(const Duration(seconds: 16));
        world.platform.postReadyFailures[muxWin.id] = const PostReadyFailureSpec(
          failAfter: Duration.zero,
          errorCode: 0,
          errorMessage:
              'Source error | natif: media3=2008 (ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)',
          once: true,
        );
        expect(
          await waitFor(
            () =>
                tap.ofKindWith('bangun-ulang-rentang', muxWin.title).isNotEmpty &&
                world.playingNow &&
                s.handler.position >= const Duration(seconds: 15),
            label: 'mux_win membangun ulang instans muxed segar di target terbaru (>=15 dtk)',
            timeout: const Duration(seconds: 20),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungMuxedUri);

        final afterMux = bt('after_mux', secs: 30);
        await s.handler.playTracks([afterMux], 0, kind: 'search', label: 'AfterMux');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == afterMux.id,
            label: 'trek berikutnya tetap mulai di audio-only',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(s.handler.debugLoadRung, LoadLadder.rungAdaptiveProxy);
        expect(exclusions, 0);
        expect(GateMetrics.instance.playbackFailures - failuresBefore, 0);
      } finally {
        s.provider.modeOverride = null;
        tap.stop();
        await s.close();
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('sapuan setia-HP: trek terakhir, gagal pasca-seek jendela tengah, kegagalan kedua anti-loop, & pasok balik 500 ms', () async {
      // 1) Trek terakhir di antrean (single-track) dengan updatePosition=1ms pada error -> pulih >= 1000ms & selesai.
      final tap1 = LogTap()..start();
      final s1 = await world.openSession();
      try {
        await toCrossfade(s1);
        world.platform.staleUpdatePositionOnError = true;
        final tLast = bt('last_stale', secs: 6);
        s1.provider.modes[tLast.id] = BenchMode.adaptiveSeek403;
        world.platform.proxyWindowReopenAt[tLast.id] =
            const Duration(milliseconds: 1200);
        final fb0 = GateMetrics.instance.playbackFailures;
        await s1.handler.playTracks([tLast], 0, kind: 'search', label: 'LastStale');
        expect(
          await waitFor(
            () => tap1.has('tangga-demosi-rentang') && world.playingNow,
            label: 'trek terakhir pulih ke muxed',
            timeout: const Duration(seconds: 25),
          ),
          isTrue,
          reason: tap1.dump(),
        );
        final detail = tap1.ofKind('tangga-demosi-rentang').first.detail;
        final m = RegExp(r'pulih ke posisi (\d+) md').firstMatch(detail);
        expect(m, isNotNull, reason: detail);
        expect(int.parse(m!.group(1)!), greaterThanOrEqualTo(1000));
        expect(
          await waitFor(
            () =>
                s1.handler.playbackState.valueOrNull?.processingState ==
                AudioProcessingState.completed,
            label: 'trek terakhir selesai alami setelah pulih',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
          reason: tap1.dump(),
        );
        expect(GateMetrics.instance.playbackFailures - fb0, 0);
      } finally {
        tap1.stop();
        await s1.close();
      }

      // 2) Pasok balik 500 ms + jangkar seek + kegagalan kedua di episode yang sama (pengawal anti-loop).
      final tap2 = LogTap()..start();
      final s2 = await world.openSession();
      try {
        await toCrossfade(s2);
        world.platform.staleUpdatePositionOnError = true;
        final tMid = bt('mid_loop', secs: 30);
        await s2.handler.playTracks([tMid, bt('tail_ok', secs: 20)], 0,
            kind: 'search', label: 'MidLoop');
        expect(
          await waitFor(
            () => world.playingNow && s2.handler.engine.current?.id == tMid.id,
            label: 'tMid mulai berbunyi',
            timeout: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await Future<void>.delayed(const Duration(milliseconds: 700));
        expect(s2.handler.debugLastSoundedPosition, greaterThan(Duration.zero));
        expect(s2.handler.debugLastSoundedAt, isNotNull);
        expect(
          DateTime.now().difference(s2.handler.debugLastSoundedAt!),
          lessThan(const Duration(seconds: 2)),
        );

        await s2.handler.seek(Duration.zero);
        expect(
          s2.handler.debugLastSoundedPosition,
          lessThan(const Duration(milliseconds: 500)),
        );
        await s2.handler.seek(const Duration(seconds: 8));
        expect(
          s2.handler.debugLastSoundedPosition,
          greaterThanOrEqualTo(const Duration(seconds: 8)),
        );

        // Galat 2008 berulang (once: false): pertama bangun ulang bersih di ~8 dtk;
        // kegagalan kedua pada episode sama ditangani pengawal anti-loop (menghitung gagal asli).
        final fb1 = GateMetrics.instance.playbackFailures;
        world.platform.postReadyFailures[tMid.id] = const PostReadyFailureSpec(
          failAfter: Duration(seconds: 8, milliseconds: 200),
          errorCode: 0,
          errorMessage:
              'Source error | natif: media3=2008 (ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)',
          once: false,
        );
        expect(
          await waitFor(
            () =>
                tap2.has('tangga-demosi-rentang') &&
                tap2.has('player-error-xf') &&
                GateMetrics.instance.playbackFailures > fb1,
            label: 'gagal pertama demosi bersih, gagal kedua memicu akunting anti-loop',
            timeout: const Duration(seconds: 25),
          ),
          isTrue,
          reason: tap2.dump(),
        );
        final d2 = tap2.ofKind('tangga-demosi-rentang').first.detail;
        final m2 = RegExp(r'pulih ke posisi (\d+) md').firstMatch(d2);
        expect(m2, isNotNull, reason: d2);
        expect(int.parse(m2!.group(1)!), greaterThanOrEqualTo(8000));
      } finally {
        tap2.stop();
        await s2.close();
      }
    });
  });
}
