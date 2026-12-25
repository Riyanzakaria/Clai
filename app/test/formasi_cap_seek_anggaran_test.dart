// Formasi bangku & unit — Cap Jaringan Spesifik-Lagu, Seek dari Idle,
// Anti-Seek Ganda Crossfade, & Anggaran Pemulihan Rentang-Tengah per Posisi.
//
// Kasus:
//  1. crossfade & gapless: penolakan spesifik-lagu (RegionUnavailableException)
//     pada awal putar tidak menyalakan cap global networkSuspect dan tidak
//     memotong lagu sehat berikutnya di pintu.
//  2. crossfade & gapless: seek() saat sumber berada di ProcessingState.idle
//     (sesudah berhenti-otomatis) membangunkan sumber langsung di posisi target
//     (> 1 menit) dan posisi terus berjalan >= 5 detik.
//  3. crossfade & gapless: anggaran pemulihan rentang-tengah per posisi — pulih
//     di posisi 1 (20 dtk), lalu seek melewati 1 menit (65 dtk) dan kena HTTP 500
//     kedua -> tetap pulih lagi dan tunggu >= 5 detik posisi terus berjalan.
//  4. Unit murni: isTrackSpecificRejectionError, canAttemptMidStreamRebuild,
//     dan shouldSkipRedundantPostLoadSeek.
import 'dart:io';

import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18780;

class _RegionRejectProvider extends BenchProvider {
  _RegionRejectProvider(super.mediaPort, {required this.regionBlockedIds});

  final Set<String> regionBlockedIds;

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) {
    if (regionBlockedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      return Future.error(
        RegionUnavailableException('tidak tersedia di wilayah ini: ${track.title}'),
      );
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    if (regionBlockedIds.contains(track.id)) return null;
    return super.resolveMuxedFallback(track);
  }
}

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

  Future<void> runCase1TrackSpecificRejectionNoGlobalCap({
    required bool xf,
    required String prefix,
  }) async {
    final bad1 = '${prefix}p2_region1';
    final ok2 = '${prefix}p2_ok2';
    final ok3 = '${prefix}p2_ok3';
    final prov = _RegionRejectProvider(_port, regionBlockedIds: {bad1});
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      await s.handler.playTracks(
        [bt(bad1, secs: 30), bt(ok2, secs: 30), bt(ok3, secs: 30)],
        0,
        kind: 'search',
        label: 'Region',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == ok2,
          label: '$prefix: $bad1 dilewati bersih ke $ok2 tanpa cap global',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );
      tap.drain();
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('pemulihan-potong'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCase2SeekFromIdleWakesAtTarget({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      final id1 = '${prefix}p2_idle1';
      final id2 = '${prefix}p2_idle2';
      final id3 = '${prefix}p2_idle3';
      s.provider.modes[id1] = BenchMode.fail;
      s.provider.modes[id2] = BenchMode.fail;
      s.provider.modes[id3] = BenchMode.fail;

      await s.handler.playTracks(
        [bt(id1, secs: 120), bt(id2, secs: 120), bt(id3, secs: 120)],
        0,
        kind: 'search',
        label: 'IdleSeek',
      );
      expect(
        await waitFor(
          () => s.handler.lastPauseCause == PauseCause.autoStop,
          label: '$prefix: masuk autoStop (pemain idle)',
          timeout: const Duration(seconds: 30),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Sumber kembali sehat; pengguna langsung mengetuk seek melewati 1 menit (65 dtk).
      s.provider.modes[id1] = BenchMode.ok;
      s.provider.modes[id2] = BenchMode.ok;
      s.provider.modes[id3] = BenchMode.ok;
      tap.drain();
      final targetTrackId = s.handler.engine.current!.id;

      await s.handler.seek(const Duration(seconds: 65));
      expect(
        await waitFor(
          () =>
              tap.has('seek-bangunkan-sumber') &&
              world.playingNow &&
              s.handler.engine.current?.id == targetTrackId &&
              s.handler.position >= const Duration(seconds: 64),
          label: '$prefix: seek dari idle membangunkan sumber di >= 64 dtk',
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Tunggu >= 5 detik dan buktikan posisi terus berjalan melewati 1 menit.
      final posAfterWake = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, targetTrackId, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterWake + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah seek-bangunkan-sumber '
            '(awal=$posAfterWake, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCase3RepeatedMidStreamSeekRecovery({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      final id1 = '${prefix}p2_rep1';
      final id2 = '${prefix}p2_rep2';
      await s.handler.playTracks(
        [bt(id1, secs: 120), bt(id2, secs: 30)],
        0,
        kind: 'search',
        label: 'RepeatedMid',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 berbunyi',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Pemulihan rentang-tengah ke-1 pada posisi 20 dtk (demosi ke muxed).
      await s.handler.seek(const Duration(seconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      tap.drain();
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 20),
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
              s.handler.position >= const Duration(seconds: 19),
          label: '$prefix: pemulihan rentang-tengah ke-1 berhasil di ~20 dtk',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Pemulihan rentang-tengah ke-2 pada posisi berbeda (> 1 menit = 65 dtk).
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
              tap.has('bangun-ulang-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(seconds: 64),
          label: '$prefix: pemulihan rentang-tengah ke-2 berhasil di ~65 dtk',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Tunggu >= 5 detik dan buktikan posisi terus berjalan melewati 1 menit.
      final posAfterSecond = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterSecond + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah pemulihan ke-2 '
            '(awal=$posAfterSecond, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Cap Spesifik-Lagu, Seek dari Idle, & Anggaran Rentang-Tengah', () {
    test(
      'Kasus 1 (crossfade): penolakan spesifik-lagu tidak menyalakan cap global & tidak memotong lagu sehat',
      () => runCase1TrackSpecificRejectionNoGlobalCap(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): penolakan spesifik-lagu tidak menyalakan cap global & tidak memotong lagu sehat',
      () => runCase1TrackSpecificRejectionNoGlobalCap(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus 2 (crossfade): seek() dari idle membangunkan sumber di > 1 menit & posisi terus jalan >= 5 dtk',
      () => runCase2SeekFromIdleWakesAtTarget(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 2 (gapless): seek() dari idle membangunkan sumber di > 1 menit & posisi terus jalan >= 5 dtk',
      () => runCase2SeekFromIdleWakesAtTarget(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus 3 (crossfade): pemulihan rentang-tengah berulang di posisi berbeda (20 dtk lalu 65 dtk) -> tunggu >= 5 dtk terus jalan',
      () => runCase3RepeatedMidStreamSeekRecovery(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 3 (gapless): pemulihan rentang-tengah berulang di posisi berbeda (20 dtk lalu 65 dtk) -> tunggu >= 5 dtk terus jalan',
      () => runCase3RepeatedMidStreamSeekRecovery(xf: false, prefix: 'gp_'),
    );
  });

  group('Unit murni ', () {
    test('isTrackSpecificRejectionError memisahkan penolakan lagu dari gangguan jaringan', () {
      expect(
        isTrackSpecificRejectionError(
          RegionUnavailableException('wilayah diblokir'),
        ),
        isTrue,
      );
      expect(
        isTrackSpecificRejectionError(
          StateError('aliran muxed tidak tersedia untuk "Sway"'),
        ),
        isTrue,
      );
      expect(
        isTrackSpecificRejectionError(
          PlayerException(2004, 'natif: media3=2004, sebab=HTTP 403', 0),
        ),
        isTrue,
      );
      expect(
        isTrackSpecificRejectionError(
          PlayerException(2004, 'natif: media3=2004, sebab=HTTP 404', 0),
        ),
        isTrue,
      );
      expect(
        isTrackSpecificRejectionError(
          PlayerException(3003, 'natif: media3=3003 (ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED)', 0),
        ),
        isTrue,
      );

      // Gangguan jaringan sejati & kegagalan resolver generik -> false (tetap menyalakan cap)
      expect(
        isTrackSpecificRejectionError(const SocketException('network unreachable')),
        isFalse,
      );
      expect(
        isTrackSpecificRejectionError(
          PlayerException(2001, 'natif: media3=2001 (ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)', 0),
        ),
        isFalse,
      );
      expect(
        isTrackSpecificRejectionError(StateError('resolver menolak t1')),
        isFalse,
      );
    });

    test('canAttemptMidStreamRebuild mengizinkan posisi berbeda hingga batas 3 & memutus posisi sama', () {
      expect(
        canAttemptMidStreamRebuild(
          usedCount: 0,
          lastTarget: null,
          target: const Duration(seconds: 20),
        ),
        isTrue,
      );
      // Posisi sama (< 5 dtk) ditolak agar galat persisten tidak loop
      expect(
        canAttemptMidStreamRebuild(
          usedCount: 1,
          lastTarget: const Duration(seconds: 20),
          target: const Duration(seconds: 22),
        ),
        isFalse,
      );
      // Posisi berbeda (>= 5 dtk) diizinkan
      expect(
        canAttemptMidStreamRebuild(
          usedCount: 1,
          lastTarget: const Duration(seconds: 20),
          target: const Duration(seconds: 65),
        ),
        isTrue,
      );
      // Batas atas 3 tercapai -> ditolak
      expect(
        canAttemptMidStreamRebuild(
          usedCount: 3,
          lastTarget: const Duration(seconds: 65),
          target: const Duration(seconds: 95),
        ),
        isFalse,
      );
    });

    test('shouldSkipRedundantPostLoadSeek mencegah seek ganda saat initialPosition sudah mendarat', () {
      expect(
        shouldSkipRedundantPostLoadSeek(
          targetSeek: const Duration(seconds: 65),
          loadedWithInitPos: const Duration(seconds: 65),
          playerPosition: const Duration(milliseconds: 65600),
        ),
        isTrue,
      );
      // Pengguna seek ke posisi BARU saat muat berlangsung -> jangan dilewati
      expect(
        shouldSkipRedundantPostLoadSeek(
          targetSeek: const Duration(seconds: 90),
          loadedWithInitPos: const Duration(seconds: 65),
          playerPosition: const Duration(seconds: 65),
        ),
        isFalse,
      );
      // Platform mengabaikan initialPosition (masih di 0) -> jangan dilewati
      expect(
        shouldSkipRedundantPostLoadSeek(
          targetSeek: const Duration(seconds: 65),
          loadedWithInitPos: const Duration(seconds: 65),
          playerPosition: Duration.zero,
        ),
        isFalse,
      );
    });
  });
}
