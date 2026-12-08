// Formasi Zombi Ulang-Satu-Lagu (dual-mode crossfade + gapless): membuktikan
// bahwa kegagalan pasca-komit (berbunyi posMs > 0 lalu jatuh ke
// ProcessingState.idle dengan playing == true) tertangkap errorStream tanpa
// menunggu pengawas zombi 10 dtk, menghabiskan anggaran coba-lagi per trek
// secara deterministik, menghitung 1 kegagalan asli, memajukan antrean ke
// trek sehat, dan mengunci berhenti-otomatis pada 3 korban beruntun.
import 'package:clai/l10n/l10n.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18759;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  Future<void> runLeg1({
    required bool xf,
    required String prefix,
    required int? errorCode,
    bool useProxyFallback = false,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final openId = '${prefix}g';
      final victimId = '${prefix}v';
      final healthyId = '${prefix}z';
      final tracks = [
        bt(openId),
        bt(victimId, secs: 20),
        bt(healthyId, secs: 60),
      ];
      if (useProxyFallback) {
        s.provider.modes[victimId] = BenchMode.proxyFallbackPostReadyFail;
      }
      world.platform.postReadyFailures[victimId] = PostReadyFailureSpec(
        failAfter: const Duration(milliseconds: 1200),
        errorCode: errorCode,
        errorMessage: errorCode == null ? null : 'gagal pasca-siap bangku',
      );
      unawaited(s.handler.playTracks(
        tracks,
        0,
        kind: 'search',
        label: 'Formasi Zombi Leg1 $prefix',
      ));

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == healthyId,
          label: '$prefix pengikut sehat $healthyId berbunyi',
          timeout: const Duration(seconds: 180),
        ),
        isTrue,
        reason: 'korban $victimId harus menghabiskan coba-lagi dan maju ke '
            '$healthyId\n${tap.dump()}',
      );
      tap.drain();

      final genuineKind = xf ? 'player-error-xf' : 'player-error';
      expect(
        tap.ofKindWith(genuineKind, 'Lagu $victimId').length,
        1,
        reason: 'korban dihitung tepat 1 kegagalan asli\n${tap.dump()}',
      );
      expect(
        tap.has('berhenti-otomatis'),
        isFalse,
        reason: 'satu korban tidak mengunci berhenti-otomatis\n${tap.dump()}',
      );
      if (errorCode != null) {
        expect(
          tap.countKind('sesi-zombi'),
          0,
          reason: 'sub-mode errorStream ($errorCode) harus pulih tanpa '
              'entri sesi-zombi\n${tap.dump()}',
        );
      } else {
        expect(
          tap.ofKindWith('sesi-zombi', 'Lagu $victimId'),
          isNotEmpty,
          reason: 'gugur senyap ditopang pengawas sesi-zombi\n${tap.dump()}',
        );
      }
      if (useProxyFallback) {
        expect(
          tap.ofKindWith('format-tercatat', 'proxy-saji'),
          isNotEmpty,
          reason: 'fallback muxed harus menyajikan potongan 0 (proxy-saji)\n'
              '${tap.dump()}',
        );
      } else {
        expect(
          tap.ofKindWith('tangga-muat-maju', 'Lagu $victimId').length,
          2,
          reason: 'coba-lagi satu trek harus naik tangga dan habis '
              'deterministik tanpa reset posMs > 0\n${tap.dump()}',
        );
      }
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runLeg2({
    required bool xf,
    required String prefix,
    required int? errorCode,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final v1 = '${prefix}1';
      final v2 = '${prefix}2';
      final v3 = '${prefix}3';
      final healthyId = '${prefix}z';
      final tracks = [
        bt(v1, secs: 20),
        bt(v2, secs: 20),
        bt(v3, secs: 20),
        bt(healthyId, secs: 60),
      ];
      for (final id in [v1, v2, v3]) {
        world.platform.postReadyFailures[id] = PostReadyFailureSpec(
          failAfter: const Duration(milliseconds: 500),
          errorCode: errorCode,
          errorMessage: errorCode == null ? null : 'gagal pasca-siap bangku',
        );
      }
      unawaited(s.handler.playTracks(
        tracks,
        0,
        kind: 'search',
        label: 'Formasi Zombi Leg2 $prefix',
      ));

      expect(
        await waitFor(
          () => tap.has('berhenti-otomatis'),
          label: '$prefix berhenti-otomatis mengunci sesudah 3 korban',
          timeout: const Duration(seconds: 300),
        ),
        isTrue,
        reason: 'tiga korban beruntun harus mengunci berhenti-otomatis\n'
            '${tap.dump()}',
      );
      tap.drain();

      final stops = tap.ofKind('berhenti-otomatis');
      expect(stops.length, 1);
      expect(stops.single.detail, contains('gagalBeruntun=3'));
      expect(s.noticesWith(l10n.noticeAutoStop), 1);
      expect(s.handler.lastPauseCause, PauseCause.autoStop);
      expect(world.playingNow, isFalse);
      if (errorCode != null) {
        expect(
          tap.countKind('sesi-zombi'),
          0,
          reason: 'sub-mode errorStream ($errorCode) harus pulih tanpa '
              'entri sesi-zombi\n${tap.dump()}',
        );
      }
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runQueueEndedHygiene({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final onlyId = '${prefix}o';
      world.platform.postReadyFailures[onlyId] = const PostReadyFailureSpec(
        failAfter: Duration(milliseconds: 1200),
        errorCode: 1001,
      );
      unawaited(s.handler.playTracks(
        [bt(onlyId, secs: 20)],
        0,
        kind: 'search',
        label: 'Formasi Zombi QueueEnded $prefix',
      ));

      expect(
        await waitFor(
          () => s.noticesWith(l10n.noticeQueueEnded) > 0,
          label: '$prefix akhir antrean pemulihan',
          timeout: const Duration(seconds: 90),
        ),
        isTrue,
        reason: 'ujung antrean pemulihan harus memancarkan noticeQueueEnded\n'
            '${tap.dump()}',
      );
      tap.drain();
      expect(s.noticesWith(l10n.noticeQueueEnded), 1);
      expect(world.playingNow, isFalse);
      expect(s.handler.playIntentActive, isFalse);
      expect(tap.has('berhenti-otomatis'), isFalse);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runProbationPostReadyFail({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final v1 = '${prefix}1';
      final v2 = '${prefix}2';
      final v3 = '${prefix}3';
      final p1 = '${prefix}p1';
      final p2 = '${prefix}p2';
      final tracks = [
        bt(v1, secs: 20),
        bt(v2, secs: 20),
        bt(v3, secs: 20),
        bt(p1, secs: 20),
        bt(p2, secs: 60),
      ];
      for (final id in [v1, v2, v3, p1]) {
        world.platform.postReadyFailures[id] = const PostReadyFailureSpec(
          failAfter: Duration(milliseconds: 500),
          errorCode: 1001,
          errorMessage: 'gagal pasca-siap bangku',
        );
      }
      unawaited(s.handler.playTracks(
        tracks,
        0,
        kind: 'search',
        label: 'Formasi Zombi Probation $prefix',
      ));

      expect(
        await waitFor(
          () => tap.ofKind('berhenti-otomatis').length >= 2,
          label: '$prefix percobaan gagal pasca-siap <5 dtk mengunci ulang',
          timeout: const Duration(seconds: 180),
        ),
        isTrue,
        reason: 'kandidat percobaan $p1 yang berkomit lalu gugur sebelum 5 dtk '
            'wajib mengunci ulang berhenti-otomatis tanpa maju ke $p2\n'
            '${tap.dump()}',
      );
      tap.drain();

      final stops = tap.ofKind('berhenti-otomatis');
      expect(stops.length, 2);
      expect(stops.first.detail, contains('gagalBeruntun=3'));
      expect(stops[1].detail, contains('gagalBeruntun=1'));
      expect(stops[1].detail, contains('kunci=${bt(p1).key}'));
      expect(tap.has('niat-dipulihkan-komit'), isTrue);
      expect(tap.ofKind('percobaan-pulih-otomatis').length, 1);
      expect(s.handler.engine.current?.id, p1);
      expect(s.handler.lastPauseCause, PauseCause.autoStop);
      expect(world.playingNow, isFalse);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runTimedOutRetryAfterQueueEnded({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final v1 = '${prefix}v1';
      world.platform.postReadyFailures[v1] = const PostReadyFailureSpec(
        failAfter: Duration(milliseconds: 500),
        errorCode: 1001,
        errorMessage: 'gagal pasca-siap bangku',
      );
      s.provider.modeOverride = (track, {required isMuxed}) {
        final calls = s.provider.resolveCalls.where((id) => id == v1).length;
        if (calls >= 2) {
          s.provider.slowDelays[v1] = const Duration(seconds: 30);
          return BenchMode.slow;
        }
        return BenchMode.ok;
      };
      unawaited(s.handler.playTracks(
        [bt(v1, secs: 30)],
        0,
        kind: 'search',
        label: 'Formasi Zombi TimeoutQueueEnded $prefix',
      ));

      expect(
        await waitFor(
          () => s.noticesWith(l10n.noticeQueueEnded) > 0,
          label: '$prefix akhir antrean sesudah coba-lagi melewati tenggat',
          timeout: const Duration(seconds: 90),
        ),
        isTrue,
        reason: 'coba-lagi lambat harus melewati tenggat dan menutup antrean\n'
            '${tap.dump()}',
      );
      await Future<void>.delayed(const Duration(seconds: 10));
      tap.drain();

      expect(s.noticesWith(l10n.noticeQueueEnded), 1);
      expect(world.playingNow, isFalse);
      expect(s.handler.playIntentActive, isFalse);
      expect(tap.has('berhenti-otomatis'), isFalse);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runStopDuringSlowRecovery({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final v1 = '${prefix}1';
      final v2 = '${prefix}2';
      world.platform.postReadyFailures[v1] = const PostReadyFailureSpec(
        failAfter: Duration(milliseconds: 500),
        errorCode: 1001,
        errorMessage: 'gagal pasca-siap bangku',
      );
      s.provider.modeOverride = (track, {required isMuxed}) {
        if (track.id == v1) {
          final calls = s.provider.resolveCalls.where((id) => id == v1).length;
          return calls >= 2 ? BenchMode.fail : BenchMode.ok;
        }
        if (track.id == v2) {
          s.provider.slowDelays[v2] = const Duration(seconds: 8);
          return BenchMode.slow;
        }
        return BenchMode.ok;
      };
      unawaited(s.handler.playTracks(
        [bt(v1, secs: 20), bt(v2, secs: 30)],
        0,
        kind: 'search',
        label: 'Formasi Zombi StopMidRecovery $prefix',
      ));

      expect(
        await waitFor(
          () => s.handler.engine.current?.id == v2,
          label: '$prefix pemulihan maju ke $v2 yang masih memuat lambat',
          timeout: const Duration(seconds: 45),
        ),
        isTrue,
        reason: 'pemulihan $v1 harus maju ke $v2 sebelum stop()\n${tap.dump()}',
      );
      tap.drain();
      final genuineKind = xf ? 'player-error-xf' : 'player-error';
      final noticesBeforeStop = s.notices.length;
      final errorsBeforeStop = tap.countKind(genuineKind);

      await s.handler.stop();
      await Future<void>.delayed(const Duration(seconds: 10));
      tap.drain();

      expect(world.playingNow, isFalse);
      expect(s.handler.playIntentActive, isFalse);
      expect(s.handler.engine.current?.id, v2);
      expect(s.notices.length, noticesBeforeStop);
      expect(tap.countKind(genuineKind), errorsBeforeStop);
      expect(tap.countKind('loading-abadi'), 0);
      expect(tap.countKind('sesi-zombi'), 0);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runHoldPlayFutureGaplessRecovery({
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      world.platform.holdPlayFuture = true;
      final g = '${prefix}g';
      final v1 = '${prefix}v1';
      final v2 = '${prefix}v2';
      final z = '${prefix}z';
      var v1MuxedFailed = false;
      var v2MuxedHungOnce = false;
      s.provider.modeOverride = (track, {required isMuxed}) {
        if (track.id == v1) {
          if (isMuxed) {
            v1MuxedFailed = true;
            return BenchMode.fail;
          }
          return v1MuxedFailed
              ? BenchMode.ok
              : BenchMode.proxyFallbackPostReadyFail;
        }
        if (track.id == v2) {
          if (isMuxed && !v2MuxedHungOnce) {
            v2MuxedHungOnce = true;
            return BenchMode.hang;
          }
          return v2MuxedHungOnce
              ? BenchMode.fail
              : BenchMode.proxyFallbackPostReadyFail;
        }
        return BenchMode.ok;
      };
      unawaited(s.handler.playTracks(
        [bt(g, secs: 2), bt(v1, secs: 30), bt(v2, secs: 20), bt(z, secs: 60)],
        0,
        kind: 'search',
        label: 'Formasi Zombi HoldPlayFuture $prefix',
      ));

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == v1,
          label: '$prefix $v1 pulih dan berbunyi sesudah gagal siapkan anak',
          timeout: const Duration(seconds: 60),
        ),
        isTrue,
        reason: '$v1 harus pulih via coba-lagi gapless meski holdPlayFuture aktif\n'
            '${tap.dump()}',
      );
      await s.handler.skipToNext();

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == z,
          label: '$prefix $v2 yang macet loading tetap diawasi dan maju ke $z',
          timeout: const Duration(seconds: 120),
        ),
        isTrue,
        reason: 'coba-lagi $v1 tidak boleh menahan _recovering selama playback '
            'sehingga pengawas loading $v2 mati\n${tap.dump()}',
      );
      tap.drain();

      expect(tap.ofKindWith('loading-abadi', 'Lagu $v2'), isNotEmpty);
      expect(tap.has('berhenti-otomatis'), isFalse);
    } finally {
      tap.stop();
      await s.close();
    }
  }

  test('kebersihan pintu: isDoorSubjectSounding menolak idle/completed', () {
    expect(
      isDoorSubjectSounding(
        playing: true,
        processingState: ProcessingState.idle,
        committedKey: 'ytmusic|a',
        subjectKey: 'ytmusic|a',
      ),
      isFalse,
    );
    expect(
      isDoorSubjectSounding(
        playing: true,
        processingState: ProcessingState.completed,
        committedKey: 'ytmusic|a',
        subjectKey: 'ytmusic|a',
      ),
      isFalse,
    );
    expect(
      isDoorSubjectSounding(
        playing: true,
        processingState: ProcessingState.ready,
        committedKey: 'ytmusic|a',
        subjectKey: 'ytmusic|a',
      ),
      isTrue,
    );
  });

  group('Zombi Ulang-Satu-Lagu — crossfade', () {
    test(
      'Leg 1 (errorCode 1001): korban habis via errorStream (0 sesi-zombi), '
      '1 gagal asli, pengikut sehat berbunyi',
      () => runLeg1(xf: true, prefix: 'zxc', errorCode: 1001),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 1 (gugur senyap): pengawas sesi-zombi menopang, korban habis '
      'deterministik, pengikut sehat berbunyi',
      () => runLeg1(xf: true, prefix: 'zxs', errorCode: null),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 1 (proxyFallbackPostReadyFail + errorCode 1001): adaptif 403 → '
      'muxed 206 → gugur pasca-siap pulih via errorStream, pengikut berbunyi',
      () => runLeg1(
        xf: true,
        prefix: 'zxp',
        errorCode: 1001,
        useProxyFallback: true,
      ),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 2 (errorCode 1001): 3 korban beruntun mengunci berhenti-otomatis',
      () => runLeg2(xf: true, prefix: 'z2x', errorCode: 1001),
      timeout: const Timeout(Duration(seconds: 360)),
    );

    test(
      'Leg 2 (gugur senyap): 3 korban beruntun mengunci berhenti-otomatis',
      () => runLeg2(xf: true, prefix: 'z2s', errorCode: null),
      timeout: const Timeout(Duration(seconds: 360)),
    );

    test(
      'Kebersihan queueEnded tanpa potongan: hentikan pemain & matikan niat',
      () => runQueueEndedHygiene(xf: true, prefix: 'zxq'),
      timeout: const Timeout(Duration(seconds: 180)),
    );

    test(
      'Percobaan pasca-berhenti-otomatis gugur <5 dtk: mengunci ulang tanpa maju',
      () => runProbationPostReadyFail(xf: true, prefix: 'zxp2'),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Coba-lagi melewati tenggat lalu queueEnded tidak bangkit memutar',
      () => runTimedOutRetryAfterQueueEnded(xf: true, prefix: 'zxtq'),
      timeout: const Timeout(Duration(seconds: 180)),
    );

    test(
      'stop() di tengah pemulihan maju membatalkan sisa resolusi lambat',
      () => runStopDuringSlowRecovery(xf: true, prefix: 'zxst'),
      timeout: const Timeout(Duration(seconds: 120)),
    );
  });

  group('Zombi Ulang-Satu-Lagu — gapless', () {
    test(
      'Leg 1 (errorCode 1001): korban habis via errorStream (0 sesi-zombi), '
      '1 gagal asli, pengikut sehat berbunyi',
      () => runLeg1(xf: false, prefix: 'zgc', errorCode: 1001),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 1 (gugur senyap): pengawas sesi-zombi menopang, korban habis '
      'deterministik, pengikut sehat berbunyi',
      () => runLeg1(xf: false, prefix: 'zgs', errorCode: null),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 1 (proxyFallbackPostReadyFail + errorCode 1001): adaptif 403 → '
      'muxed 206 → gugur pasca-siap pulih via errorStream, pengikut berbunyi',
      () => runLeg1(
        xf: false,
        prefix: 'zgp',
        errorCode: 1001,
        useProxyFallback: true,
      ),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Leg 2 (errorCode 1001): 3 korban beruntun mengunci berhenti-otomatis',
      () => runLeg2(xf: false, prefix: 'g2x', errorCode: 1001),
      timeout: const Timeout(Duration(seconds: 360)),
    );

    test(
      'Leg 2 (gugur senyap): 3 korban beruntun mengunci berhenti-otomatis',
      () => runLeg2(xf: false, prefix: 'g2s', errorCode: null),
      timeout: const Timeout(Duration(seconds: 360)),
    );

    test(
      'Kebersihan queueEnded tanpa potongan: hentikan pemain & matikan niat',
      () => runQueueEndedHygiene(xf: false, prefix: 'zgq'),
      timeout: const Timeout(Duration(seconds: 180)),
    );

    test(
      'Percobaan pasca-berhenti-otomatis gugur <5 dtk: mengunci ulang tanpa maju',
      () => runProbationPostReadyFail(xf: false, prefix: 'zgp2'),
      timeout: const Timeout(Duration(seconds: 240)),
    );

    test(
      'Coba-lagi melewati tenggat lalu queueEnded tidak bangkit memutar',
      () => runTimedOutRetryAfterQueueEnded(xf: false, prefix: 'zgtq'),
      timeout: const Timeout(Duration(seconds: 180)),
    );

    test(
      'stop() di tengah pemulihan maju membatalkan sisa resolusi lambat',
      () => runStopDuringSlowRecovery(xf: false, prefix: 'zgst'),
      timeout: const Timeout(Duration(seconds: 120)),
    );

    test(
      'Coba-lagi gapless tidak menahan _recovering selama future play()',
      () => runHoldPlayFutureGaplessRecovery(prefix: 'zghp'),
      timeout: const Timeout(Duration(seconds: 240)),
    );
  });
}
