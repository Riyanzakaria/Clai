// Formasi insiden "Sway" (22 Des 2026):
// HTTP 500 rentang tengah (media3=2004 ERROR_CODE_IO_BAD_HTTP_STATUS)
// ketika aliran muxed (itag 18) tidak tersedia untuk trek bersangkutan.
//
// Kasus:
//  A. crossfade & gapless: muxed gagal/tidak tersedia, kualitas audio lebih
//     rendah sehat -> tidak demosi buta ke muxed, tidak melempar StateError
//     muxed, tidak menodai networkSuspect, turun kualitas audio-only dan pulih
//     di posisi tengah dengan 0 lagu terlewati.
//  B. crossfade & gapless: muxed tidak tersedia, HTTP 500 persisten di semua
//     kualitas -> pemulihan terbatas keluar bersih dengan melewati trek ke
//     lagu sehat berikutnya (tanpa loop macet tak berujung).
//  C. Kontrol regresi (crossfade & gapless): muxed tersedia + HTTP 500 rentang
//     tengah -> demosi rentang ke anak muxed tetap berjalan seperti semula.
//  D. Unit murni helper error_describe.dart (isMuxedUnavailableError &
//     isHttp500Error).
//  E. Unit murni LoadLadder: kegagalan rungMuxedUri membersihkan
//     muxedOverrideTrackKey agar percobaan berikutnya tidak menabrak StateError
//     muxed yang sama.
import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18775;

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

  Future<void> runCaseANoMuxedStepDown({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      s.handler.quality = StreamQuality.high;
      final id1 = '${prefix}a1';
      final id2 = '${prefix}a2';
      s.provider.modeOverride = (track, {required bool isMuxed}) {
        if (isMuxed && track.id == id1) return BenchMode.fail;
        return null;
      };
      await s.handler.playTracks(
        [bt(id1, secs: 24), bt(id2, secs: 20)],
        0,
        kind: 'search',
        label: 'SwayCaseA',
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

      await s.handler.seek(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      tap.drain();

      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 10),
        errorCode: 2004,
        errorMessage:
            'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
        once: true,
      );

      expect(
        await waitFor(
          () =>
              (tap.has('tangga-naik-direct') ||
                  tap.has('tangga-turun-kualitas')) &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(seconds: 9),
          label: '$prefix: $id1 turun kualitas & pulih di posisi tengah',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      expect(
        tap.collected.where((e) => e.detail.contains('aliran muxed tidak tersedia')),
        isEmpty,
        reason: tap.dump(),
      );
      expect(tap.countKind('tangga-demosi-rentang'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCaseBPersistent500CleanSkip({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      s.handler.quality = StreamQuality.low;
      final id1 = '${prefix}b1';
      final id2 = '${prefix}b2';
      s.provider.modeOverride = (track, {required bool isMuxed}) {
        if (isMuxed && track.id == id1) return BenchMode.fail;
        return null;
      };
      await s.handler.playTracks(
        [bt(id1, secs: 24), bt(id2, secs: 20)],
        0,
        kind: 'search',
        label: 'SwayCaseB',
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

      await s.handler.seek(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      tap.drain();

      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 10),
        errorCode: 2004,
        errorMessage:
            'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
      );

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: $id1 dilewati bersih ke $id2',
          timeout: const Duration(seconds: 40),
        ),
        isTrue,
        reason: tap.dump(),
      );

      expect(
        tap.collected.where((e) => e.detail.contains('aliran muxed tidak tersedia')),
        isEmpty,
        reason: tap.dump(),
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCaseCRegressionMuxedAvailable({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      final id1 = '${prefix}c1';
      final id2 = '${prefix}c2';
      await s.handler.playTracks(
        [bt(id1, secs: 24), bt(id2, secs: 20)],
        0,
        kind: 'search',
        label: 'SwayCaseC',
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

      await s.handler.seek(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      tap.drain();

      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 10),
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
              s.handler.debugLoadRung == LoadLadder.rungMuxedUri,
          label: '$prefix: demosi muxed tetap berjalan saat muxed tersedia',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCaseFSeekMidTrack403NoDoorCutCascade({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      s.handler.quality = StreamQuality.low;
      final id1 = '${prefix}f1';
      final id2 = '${prefix}f2';
      final id3 = '${prefix}f3';
      final id4 = '${prefix}f4';
      var t1MidSeekStarted = false;
      s.provider.modeOverride = (track, {required bool isMuxed}) {
        if (track.id == id1) {
          if (isMuxed) return BenchMode.fail;
          if (t1MidSeekStarted) return BenchMode.fail;
        }
        return null;
      };
      await s.handler.playTracks(
        [bt(id1, secs: 24), bt(id2, secs: 20), bt(id3, secs: 20), bt(id4, secs: 20)],
        0,
        kind: 'search',
        label: 'SwayCaseF',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 berbunyi sebelum seek tengah',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      tap.drain();
      t1MidSeekStarted = true;
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 10),
        errorCode: 2004,
        errorMessage:
            'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
      );

      // Trek 1 yang gagal seek tengah (tanpa muxed & resolusi ulang ditolak)
      // tidak boleh meracuni networkSuspect dan tidak boleh memicu door-cut
      // beruntun pada 3 lagu sehat berikutnya ($id2..$id4) atau autoStop.
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: $id2 langsung berbunyi tanpa door-cut beruntun',
          timeout: const Duration(seconds: 40),
        ),
        isTrue,
        reason: tap.dump(),
      );
      tap.drain();
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('pemulihan-potong'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());

      // Uji juga tombol Play eksplisit (mini-player) saat cap suspect aktif:
      // tidak boleh diperlakukan sebagai calon door-cut ('pintu-ditolak').
      s.handler.noteNetworkRejection();
      tap.drain();
      await s.handler.pauseNow();
      await s.handler.play();
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: play() eksplisit tetap memutar walau suspect aktif',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );
      tap.drain();
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      if (xf) {
        // _shouldCutLadderAtDoor tetap mencatat observabilitas pintu-ditolak
        // saat capAt != null, tetapi perintah play() pengguna wajib memakai
        // honor=false (bukan calon potongan pintu otomatis).
        expect(
          tap.ofKindWith('pintu-ditolak', 'honor=true'),
          isEmpty,
          reason: tap.dump(),
        );
      }
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCaseGOverOneMinuteSeekAndContinue({
    required bool xf,
    required String prefix,
  }) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      s.handler.quality = StreamQuality.high;
      final id1 = '${prefix}g1';
      final id2 = '${prefix}g2';
      s.provider.modeOverride = (track, {required bool isMuxed}) {
        if (isMuxed && track.id == id1) return BenchMode.fail;
        return null;
      };
      await s.handler.playTracks(
        [bt(id1, secs: 95), bt(id2, secs: 30)],
        0,
        kind: 'search',
        label: 'SwayCaseG',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 berbunyi sebelum seek melewati 1 menit',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Play -> langsung seek melewati 1 menit (61 dtk, titik dinding 1 MiB).
      await s.handler.seek(const Duration(seconds: 61));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      tap.drain();
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(seconds: 61),
        errorCode: 2004,
        errorMessage:
            'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
        once: true,
      );

      expect(
        await waitFor(
          () =>
              (tap.has('tangga-naik-direct') ||
                  tap.has('tangga-turun-kualitas')) &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(seconds: 60),
          label: '$prefix: $id1 pulih di posisi >= 60 dtk tanpa skip',
          timeout: const Duration(seconds: 25),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Tunggu >= 5 detik dan buktikan posisi TERUS JALAN melewati titik 1 menit,
      // bukan macet dan bukan skip ke lagu berikutnya.
      final posAfterRecover = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk pasca-pulih '
            '(awal=$posAfterRecover, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi insiden Sway (HTTP 500 tengah lagu + muxed tidak tersedia)', () {
    test(
      'Kasus A (crossfade): turun kualitas audio-only tanpa StateError muxed & tanpa menodai networkSuspect',
      () => runCaseANoMuxedStepDown(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus A (gapless): turun kualitas audio-only tanpa StateError muxed & tanpa menodai networkSuspect',
      () => runCaseANoMuxedStepDown(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus B (crossfade): HTTP 500 persisten + muxed kosong melewati trek secara bersih',
      () => runCaseBPersistent500CleanSkip(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus B (gapless): HTTP 500 persisten + muxed kosong melewati trek secara bersih',
      () => runCaseBPersistent500CleanSkip(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus C (crossfade): regresi kontrol — muxed tersedia tetap demosi ke muxed',
      () => runCaseCRegressionMuxedAvailable(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus C (gapless): regresi kontrol — muxed tersedia tetap demosi ke muxed',
      () => runCaseCRegressionMuxedAvailable(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus F (crossfade): seek tengah gagal 403/500 + muxed kosong tidak memicu door-cut beruntun & play() tidak masuk pintu-ditolak',
      () => runCaseFSeekMidTrack403NoDoorCutCascade(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus F (gapless): seek tengah gagal 403/500 + muxed kosong tidak memicu door-cut beruntun & play() tidak masuk pintu-ditolak',
      () => runCaseFSeekMidTrack403NoDoorCutCascade(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus G (crossfade): play -> seek melewati 1 menit (61 dtk) -> tunggu >= 5 dtk posisi terus jalan tanpa macet/skip',
      () => runCaseGOverOneMinuteSeekAndContinue(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus G (gapless): play -> seek melewati 1 menit (61 dtk) -> tunggu >= 5 dtk posisi terus jalan tanpa macet/skip',
      () => runCaseGOverOneMinuteSeekAndContinue(xf: false, prefix: 'gp_'),
    );
  });

  group('Kasus D & E: unit murni error_describe & LoadLadder', () {
    test('Kasus D: isMuxedUnavailableError dan isHttp500Error mengenali kelas galat dengan tepat', () {
      expect(
        isMuxedUnavailableError(
          StateError('aliran muxed tidak tersedia untuk "Sway"'),
        ),
        isTrue,
      );
      expect(isMuxedUnavailableError(StateError('galat lain')), isFalse);
      expect(isMuxedUnavailableError(Exception('aliran muxed tidak tersedia')), isFalse);

      expect(
        isHttp500Error(
          PlayerException(2004, 'natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500', 0),
        ),
        isTrue,
      );
      expect(
        isHttp500Error(
          PlayerException(2004, 'natif: media3=2004, sebab=Response code: 500', 0),
        ),
        isTrue,
      );
      expect(
        isHttp500Error(
          PlayerException(2004, 'natif: media3=2004, sebab=HTTP 403', 0),
        ),
        isFalse,
      );
    });

    test('Kasus E: kegagalan rungMuxedUri membersihkan muxedOverrideTrackKey', () async {
      final track = bt('sway_unit', secs: 180);
      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async => StreamInfo(
          url: 'https://example.com/adaptive/${t.id}',
          mimeType: 'audio/mp4',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
        resolveMuxed: (_) async => null,
        tagFor: (_) => null,
        isLocal: (_) => false,
      );

      ladder.demoteToMuxedForTrack(track.key);
      expect(ladder.muxedOverrideTrackKey, track.key);

      await expectLater(
        ladder.run(
          trackKey: track.key,
          attempt: (rung) async {
            if (rung == LoadLadder.rungMuxedUri) {
              throw StateError('aliran muxed tidak tersedia untuk "${track.title}"');
            }
            throw Exception('simulasi gagal anak $rung');
          },
        ),
        throwsException,
      );
      expect(ladder.muxedOverrideTrackKey, isNull);
    });
  });
}
