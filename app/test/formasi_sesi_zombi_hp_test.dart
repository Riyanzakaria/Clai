// Formasi bangku — Reproduksi Log Insiden HP Nyata (23 Des 09:19–09:20,
// COLORCODE Sway ytmusic:3EszkD0Wwp8):
//   lagu berbunyi -> menit 1 ke atas / seek rentang tengah -> ExoPlayer jatuh
//   senyap ke ProcessingState.idle dengan sumber masih terpasang -> sebelumnya
//   menunggu 10 dtk sampai sesi-zombi ('proses idle macet') lalu
//   _maybeRecoverMidStreamFailure menolak 'proses idle macet', jatuh ke
//   player-error-xf anak adaptif yang sama dan berhenti di COLORCODE A Reprise.
//
// Kasus:
//  1. crossfade & gapless: ResolvingAudioSource menolak rentang tengah (403)
//     dan ExoPlayer jatuh senyap ke idle (errorCode: null) -> jalur cepat
//     playbackEventStream langsung memicu _maybeRecoverMidStreamFailure TANPA
//     menunggu 10 dtk sesi-zombi (0 sesi-zombi), demosi ke muxed di 1:12,
//     tunggu >= 5 dtk posisi terbukti terus berjalan (> 1:16).
//  2. crossfade & gapless: ExoPlayer jatuh senyap ke idle di menit 1 ke atas
//     (1:10) TANPA sinyal proxy window -> sesi-zombi ('proses idle macet')
//     diterima _maybeRecoverMidStreamFailure -> langsung demosi ke muxed di
//     1:10 (bukan berhenti di COLORCODE A Reprise) -> tunggu >= 5 dtk posisi
//     terbukti terus berjalan (> 1:14).
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18785;

class _HpMidStreamIdleProvider extends BenchProvider {
  _HpMidStreamIdleProvider(
    super.mediaPort, {
    required this.serverPort,
    required this.totalBytes,
    required this.guardedIds,
    required this.rejectAdaptiveRange,
  });

  final int serverPort;
  final int totalBytes;
  final Set<String> guardedIds;
  final bool rejectAdaptiveRange;

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (guardedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      final path = rejectAdaptiveRange ? 'adaptif_403' : 'adaptif_ok';
      return StreamInfo(
        url: 'http://127.0.0.1:$serverPort/$path/${track.id}',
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
      return StreamInfo(
        url: 'http://127.0.0.1:$serverPort/muxed/${track.id}',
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

      if (req.uri.path.startsWith('/adaptif_403/') && start > 0) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      final fill = req.uri.path.startsWith('/muxed/') ? 0xBB : 0xAA;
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

  Future<void> runProxy403SilentIdle({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}colorcode_sway';
    final id2 = '${prefix}colorcode_reprise';
    final prov = _HpMidStreamIdleProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      rejectAdaptiveRange: true,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;
      world.platform.silentIdleOnProxyRangeFailure = true;

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'ProxySilentIdle',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: COLORCODE Sway berbunyi sebelum seek 1:12',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      final sw = Stopwatch()..start();
      await s.handler.seek(const Duration(minutes: 1, seconds: 12));
      expect(
        await waitFor(
          () =>
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 11),
          label:
              '$prefix: gugur senyap idle pasca-403 proxy langsung demosi muxed tanpa 10 dtk sesi-zombi',
          timeout: const Duration(seconds: 8),
        ),
        isTrue,
        reason: 'elapsed=${sw.elapsedMilliseconds}ms\n${tap.dump()}',
      );
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 8)));
      expect(tap.countKind('sesi-zombi'), 0, reason: tap.dump());

      final posAfterRecover = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk di 1:12 '
            '(awal=$posAfterRecover, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runZombieIdleAtMinuteOne({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}sway_zombi';
    final id2 = '${prefix}reprise_zombi';
    final prov = _HpMidStreamIdleProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      rejectAdaptiveRange: false,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(minutes: 1, seconds: 10),
        errorCode: null,
        errorMessage: null,
        once: true,
      );

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'ZombieIdle',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: COLORCODE Sway berbunyi sebelum seek 1:10',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(minutes: 1, seconds: 10));
      expect(
        await waitFor(
          () =>
              tap.has('sesi-zombi') &&
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 9),
          label:
              '$prefix: sesi-zombi di menit 1+ langsung demosi ke muxed & lanjut berbunyi',
          timeout: const Duration(seconds: 18),
        ),
        isTrue,
        reason: tap.dump(),
      );

      final posAfterRecover = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah pulih sesi-zombi '
            '(awal=$posAfterRecover, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Reproduksi HP Nyata Menit 1+ & Sesi-Zombi', () {
    test(
      'Kasus 1 (crossfade): 403 rentang tengah + idle senyap -> pulih muxed seketika (0 sesi-zombi) -> jalan >= 5 dtk',
      () => runProxy403SilentIdle(xf: true, prefix: 'xf1_'),
    );
    test(
      'Kasus 1 (gapless): 403 rentang tengah + idle senyap -> pulih muxed seketika (0 sesi-zombi) -> jalan >= 5 dtk',
      () => runProxy403SilentIdle(xf: false, prefix: 'gp1_'),
    );
    test(
      'Kasus 2 (crossfade): sesi-zombi di 1:10 tanpa sinyal proxy -> demosi muxed di 1:10 -> jalan >= 5 dtk',
      () => runZombieIdleAtMinuteOne(xf: true, prefix: 'xf2_'),
    );
    test(
      'Kasus 2 (gapless): sesi-zombi di 1:10 tanpa sinyal proxy -> demosi muxed di 1:10 -> jalan >= 5 dtk',
      () => runZombieIdleAtMinuteOne(xf: false, prefix: 'gp2_'),
    );
  });
}
