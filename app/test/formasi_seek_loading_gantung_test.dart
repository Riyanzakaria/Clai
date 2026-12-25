// Formasi bangku — Reproduksi Emulator "Bunga Hati 0:36 -> seek 1:27 ->
// tetap Loading di 1:27 sesudah 8 dan 16 detik":
//
// Akar cacat yang direproduksi:
//  1. Saat seek ke 1:27 menggantung senyap di rentang tengah (proxy tidak cepat
//     403), LoadingWatchdog menembak 'loading abadi' pada 6 dtk
//     (seekBufferingStall). Sebelum , _maybeRecoverMidStreamFailure
//     menolak 'loading abadi' (isMidStreamRecoverableError == false), sehingga
//     pemulihan jatuh ke attempts==1 pada anak adaptif yang SAMA dengan
//     stepDeadline 25 dtk — menahan UI di Loading 1:27 melewati 8 dan 16 dtk.
//  2. Bila rebuild rentang-tengah melewati midDeadline (8 dtk), generasi yang
//     kedaluwarsa harus digugurkan (_supersedeTimedOutRecoveryAttempt) dan
//     stepDeadline konteks rentang-tengah dibatasi <= 8 dtk agar tidak bocor
//     menjadi gantung 25 dtk.
//
// Kasus:
//  1. crossfade & gapless: adaptif start > 0 menggantung senyap (tidak membalas)
//     saat seek ke 1:27 -> buffering beku -> loading-abadi (6 dtk) ->
//     _maybeRecoverMidStreamFailure langsung demosi ke muxed di 1:27 ->
//     pulih & berbunyi < 14 dtk -> tunggu >= 5 dtk posisi terbukti terus
//     berjalan (> 1:31).
//  2. crossfade & gapless: adaptif start > 0 DAN muxed sama-sama menggantung ->
//     tidak terjebak Loading 25+ dtk di 1:27; generasi timeout digugurkan dan
//     pemutar maju bersih ke lagu berikutnya (< 20 dtk).
import 'dart:async';
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18784;

class _SeekHangProvider extends BenchProvider {
  _SeekHangProvider(
    super.mediaPort, {
    required this.serverPort,
    required this.totalBytes,
    required this.guardedIds,
    required this.hangMuxed,
  });

  final int serverPort;
  final int totalBytes;
  final Set<String> guardedIds;
  final bool hangMuxed;

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (guardedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      return StreamInfo(
        url: 'http://127.0.0.1:$serverPort/adaptif/${track.id}',
        mimeType: 'audio/mp4',
        itag: 251,
        codec: 'opus',
        bitrate: 128000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    if (guardedIds.contains(track.id)) {
      final path = hangMuxed ? 'muxed_hang' : 'muxed_ok';
      return StreamInfo(
        url: 'http://127.0.0.1:$serverPort/$path/${track.id}',
        mimeType: 'video/mp4',
        itag: 18,
        bitrate: 96000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
    }
    return super.resolveMuxedFallback(track);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);
  late HttpServer realServer;
  final pendingHangs = <Completer<void>>[];
  const totalBytes = 3145728; // 3 MiB

  setUpAll(() async {
    await world.startAll();
    realServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    realServer.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final m = range == null
          ? null
          : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = m == null ? 0 : int.parse(m.group(1)!);
      final endStr = m?.group(2);
      final rawEnd = (endStr == null || endStr.isEmpty)
          ? totalBytes - 1
          : int.parse(endStr);
      final cappedEnd = rawEnd >= totalBytes ? totalBytes - 1 : rawEnd;

      // Adaptif menggantung senyap saat seek ke rentang tengah (start > 0),
      // atau muxed_hang menggantung senyap untuk uji batas midDeadline.
      if ((req.uri.path.startsWith('/adaptif/') && start > 0) ||
          req.uri.path.startsWith('/muxed_hang/')) {
        final c = Completer<void>();
        pendingHangs.add(c);
        await c.future;
        try {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
        } catch (_) {}
        return;
      }

      final fill = req.uri.path.startsWith('/muxed_ok/') ? 0xBB : 0xAA;
      final len = cappedEnd - start + 1;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$cappedEnd/$totalBytes',
      );
      req.response.contentLength = len;
      req.response.add(List.filled(len, fill));
      await req.response.close();
    });
  });

  tearDown(() {
    for (final c in pendingHangs) {
      if (!c.isCompleted) c.complete();
    }
    pendingHangs.clear();
  });

  tearDownAll(() async {
    await realServer.close(force: true);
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

  Future<void> runSilentSeekHangRecover({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}bunga_hati';
    final id2 = '${prefix}bahagia_lagi';
    final prov = _SeekHangProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      hangMuxed: false,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.stallBufferingOnProxySeek = true;

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'SeekHang',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: Bunga Hati berbunyi sebelum seek 1:27',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Reproduksi persis uji emulator: seek ke 1:27 (87 dtk) saat rentang
      // tengah adaptif menggantung senyap -> buffering beku -> loading-abadi
      // (6 dtk) -> langsung demosi ke muxed di 1:27 dan berbunyi < 14 dtk.
      final sw = Stopwatch()..start();
      await s.handler.seek(const Duration(minutes: 1, seconds: 27));
      expect(
        await waitFor(
          () =>
              tap.has('loading-abadi') &&
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 26),
          label:
              '$prefix: loading-abadi pasca-seek langsung demosi ke muxed di 1:27',
          timeout: const Duration(seconds: 14),
        ),
        isTrue,
        reason: 'elapsed=${sw.elapsedMilliseconds}ms\n${tap.dump()}',
      );
      sw.stop();
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 14)),
        reason: 'seek 1:27 tidak boleh terjebak Loading >= 14 dtk',
      );

      // Syarat riyan: tunggu >= 5 dtk dan buktikan posisi terus berjalan.
      final posAfterRecover = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah pulih di 1:27 '
            '(awal=$posAfterRecover, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runBothHangAdvancesCleanly({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}bunga_hang_all';
    final id2 = '${prefix}sehat_berikutnya';
    final prov = _SeekHangProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      hangMuxed: true,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.stallBufferingOnProxySeek = true;

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'BothHang',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: lagu 1 berbunyi sebelum seek 1:27',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Adaptif start>0 & muxed sama-sama menggantung -> harus keluar dari
      // jebakan Loading (tidak tertahan 33+ dtk) dan maju ke lagu sehat.
      final sw = Stopwatch()..start();
      await s.handler.seek(const Duration(minutes: 1, seconds: 27));
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: maju bersih ke lagu sehat tanpa terjebak 25+ dtk',
          timeout: const Duration(seconds: 20),
        ),
        isTrue,
        reason: 'elapsed=${sw.elapsedMilliseconds}ms\n${tap.dump()}',
      );
      sw.stop();
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 20)),
        reason: 'gantung adaptif+muxed harus maju jauh di bawah 25 dtk (< 20 dtk)',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Reproduksi Seek 1:27 Loading Gantung (Emulator)', () {
    test(
      'Kasus 1 (crossfade): seek 1:27 adaptif menggantung senyap -> loading-abadi 6 dtk -> demosi muxed -> jalan >= 5 dtk',
      () => runSilentSeekHangRecover(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): seek 1:27 adaptif menggantung senyap -> loading-abadi 6 dtk -> demosi muxed -> jalan >= 5 dtk',
      () => runSilentSeekHangRecover(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus 2 (crossfade): adaptif+muxed menggantung -> midDeadline gugurkan generasi & maju ke lagu sehat',
      () => runBothHangAdvancesCleanly(xf: true, prefix: 'xf2_'),
    );
    test(
      'Kasus 2 (gapless): adaptif+muxed menggantung -> midDeadline gugurkan generasi & maju ke lagu sehat',
      () => runBothHangAdvancesCleanly(xf: false, prefix: 'gp2_'),
    );
  });
}
