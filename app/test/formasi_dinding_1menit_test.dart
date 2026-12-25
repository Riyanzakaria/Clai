// Formasi bangku — Dinding 1 Menit & Seek Tengah pada ResolvingAudioSource:
//
// Memverifikasi perbaikan akar pada jalur proxy adaptif (anak 1):
//  1. Play -> langsung seek melewati 1 menit (65 dtk) -> proxy menerima HTTP 403
//     pada reqStart > 0 -> ResolvingAudioSource menyegarkan URL itag sama lewat
//     FreshResolution tanpa HTTP 500, tanpa demosi muxed, tanpa skip -> tunggu
//     >= 5 detik dan buktikan posisi terus berjalan.
//  2. Putar dari awal (0:00) melintasi batas jendela 1 MiB secara alami tanpa
//     seek (proxyWindowReopenAt) -> proxy menerima HTTP 403 -> refresh URL itag
//     sama sembuh mulus -> tunggu >= 5 detik, posisi terus berjalan tanpa putus.
//  3. Putar -> seek ke 58 dtk lalu biarkan putar alami melintasi tepat titik
//     1 menit (60 dtk, proxyWindowReopenAt = 60 dtk) -> tunggu >= 6 detik ->
//     posisi terbukti melewati > 1 menit dan terus berjalan tanpa macet/skip.
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18779;

class _FreshProvider extends BenchProvider implements FreshResolution {
  _FreshProvider(
    super.mediaPort, {
    required this.freshServerPort,
    required this.totalBytes,
    required this.guardedIds,
  });

  final int freshServerPort;
  final int totalBytes;
  final Set<String> guardedIds;
  int freshCalls = 0;

  StreamInfo _mkStream(Track t, String genPath) => StreamInfo(
        url: 'http://127.0.0.1:$freshServerPort/$genPath/${t.id}',
        mimeType: 'audio/mp4',
        itag: 251,
        codec: 'opus',
        bitrate: 128000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (guardedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      return _mkStream(track, 'gen1');
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo> resolveStreamFresh(
    Track track,
    StreamQuality quality,
  ) async {
    freshCalls++;
    if (guardedIds.contains(track.id)) {
      return _mkStream(track, 'gen2');
    }
    return super.resolveStream(track, quality);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    if (guardedIds.contains(track.id)) return null;
    return super.resolveMuxedFallback(track);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallbackFresh(Track track) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);
  late HttpServer freshServer;
  const totalBytes = 2097152; // 2 MiB (> 1 MiB)
  var gen1MidRejects = 0;
  var gen2MidServes = 0;

  setUpAll(() async {
    await world.startAll();
    freshServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    freshServer.listen((req) async {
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

      if (req.uri.path.startsWith('/gen1/') && start > 0) {
        gen1MidRejects++;
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      if (req.uri.path.startsWith('/gen2/') && start > 0) {
        gen2MidServes++;
      }
      final len = cappedEnd - start + 1;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$cappedEnd/$totalBytes',
      );
      req.response.contentLength = len;
      req.response.add(List.filled(len, 0xAA));
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await freshServer.close(force: true);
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

  Future<void> runCase1SeekPastOneMinute({
    required bool xf,
    required String prefix,
  }) async {
    gen1MidRejects = 0;
    gen2MidServes = 0;
    final id1 = '${prefix}p1_seek';
    final id2 = '${prefix}p1_next';
    final prov = _FreshProvider(
      _port,
      freshServerPort: freshServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;

      await s.handler.playTracks(
        [bt(id1, secs: 120), bt(id2, secs: 30)],
        0,
        kind: 'search',
        label: 'Seek',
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

      // Play -> langsung seek melewati 1 menit (65 dtk).
      await s.handler.seek(const Duration(seconds: 65));
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              prov.freshCalls >= 1 &&
              gen2MidServes >= 1,
          label: '$prefix: proxy menyegarkan URL itag sama pada seek > 1 menit',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Tunggu >= 5 detik dan buktikan posisi terus berjalan melewati 1 menit.
      final posAfterSeek = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterSeek + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk pasca-seek > 1 menit '
            '(awal=$posAfterSeek, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(gen1MidRejects, greaterThanOrEqualTo(1));
      expect(world.platform.detectedMixedByteContainers, 0);
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCase2PlayFromStartCrossesBoundary({
    required bool xf,
    required String prefix,
  }) async {
    gen1MidRejects = 0;
    gen2MidServes = 0;
    final id1 = '${prefix}p1_start';
    final id2 = '${prefix}p1_start_next';
    final prov = _FreshProvider(
      _port,
      freshServerPort: freshServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      // Putar dari 0:00 dan lintas batas jendela 1 MiB secara alami tanpa seek.
      world.platform.proxyWindowReopenAt[id1] = const Duration(seconds: 2);

      await s.handler.playTracks(
        [bt(id1, secs: 120), bt(id2, secs: 30)],
        0,
        kind: 'search',
        label: 'FromStart',
      );
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              prov.freshCalls >= 1 &&
              gen2MidServes >= 1,
          label: '$prefix: putar dari awal menyegarkan URL di batas jendela',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      final posAfterBoundary = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterBoundary + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah batas jendela '
            '(awal=$posAfterBoundary, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(gen1MidRejects, greaterThanOrEqualTo(1));
      expect(world.platform.detectedMixedByteContainers, 0);
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCase3ContinuousCrossOneMinuteMark({
    required bool xf,
    required String prefix,
  }) async {
    gen1MidRejects = 0;
    gen2MidServes = 0;
    final id1 = '${prefix}p1_cross60';
    final id2 = '${prefix}p1_cross60_next';
    final prov = _FreshProvider(
      _port,
      freshServerPort: freshServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.proxyWindowReopenAt[id1] = const Duration(seconds: 60);

      await s.handler.playTracks(
        [bt(id1, secs: 120), bt(id2, secs: 30)],
        0,
        kind: 'search',
        label: 'Cross60',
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

      // Posisikan di 58 dtk lalu biarkan putar alami melintasi titik tepat 1 menit (60 dtk).
      await s.handler.seek(const Duration(seconds: 58));
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              prov.freshCalls >= 1 &&
              gen2MidServes >= 1 &&
              s.handler.position >= const Duration(seconds: 61),
          label: '$prefix: melintasi titik 1 menit (60 dtk) secara kontinu',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      final posPastMinute = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posPastMinute + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan melewati 1 menit tanpa macet '
            '(awal=$posPastMinute, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(world.platform.detectedMixedByteContainers, 0);
      expect(tap.countKind('tangga-dipotong-di-pintu'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Dinding 1 Menit & Seek Tengah (refresh URL itag sama)', () {
    test(
      'Kasus 1 (crossfade): play -> seek > 1 menit -> refresh URL itag sama -> tunggu >= 5 dtk posisi terus jalan',
      () => runCase1SeekPastOneMinute(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): play -> seek > 1 menit -> refresh URL itag sama -> tunggu >= 5 dtk posisi terus jalan',
      () => runCase1SeekPastOneMinute(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus 2 (crossfade): putar dari awal melintasi batas jendela tanpa putus -> posisi terus jalan',
      () => runCase2PlayFromStartCrossesBoundary(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 2 (gapless): putar dari awal melintasi batas jendela tanpa putus -> posisi terus jalan',
      () => runCase2PlayFromStartCrossesBoundary(xf: false, prefix: 'gp_'),
    );
    test(
      'Kasus 3 (crossfade): putar kontinu melintasi titik 1 menit (58 dtk -> >65 dtk) tanpa putus/skip',
      () => runCase3ContinuousCrossOneMinuteMark(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 3 (gapless): putar kontinu melintasi titik 1 menit (58 dtk -> >65 dtk) tanpa putus/skip',
      () => runCase3ContinuousCrossOneMinuteMark(xf: false, prefix: 'gp_'),
    );
  });
}
