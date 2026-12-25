// Formasi bangku & unit — Reproduksi Cold-Start DIRECT-1 Emulator:
// Episode log insiden emulator 03:31:10:
//   play Tapi Tahukah Kamu -> DIRECT-1 cold-start (WebView/BotGuard 8+ dtk)
//   tanpa batas tunggu -> 03:31:16 cap-umur-upaya (6 dtk) -> loading-abadi
//   (7 dtk) -> Bahagia Lagi & Bunga Hati terantre di _serialized ->
//   tenggat langkah pemulihan -> berhenti-otomatis gagalBeruntun=3.
//
// Kasus:
//  1. crossfade & gapless: cold-start DIRECT-1 butuh 8 dtk (> suspectThreshold
//     6 dtk terkunci) pada antrean [Tapi Tahukah Kamu, Bahagia Lagi, Bunga Hati]
//     -> lagu 1 berbunyi dalam < 6 dtk via fallback warisan tanpa cap-umur-upaya,
//     tanpa loading-abadi, tanpa berhenti-otomatis -> seek melewati 1 menit
//     (1:15) + tunggu >= 5 dtk posisi terbukti terus berjalan -> sesudah
//     pemanasan latar selesai (hasWarmSession == true), lagu 2 teresolusi
//     lewat DIRECT-1 (viaDirectPath == true) dan berbunyi bersih.
//  2. Unit murni: DirectStreamService.tryResolve(callerBudget: ...) melepas
//     pemanggil di batas waktu tanpa demosi kesehatan / onProvenRejection,
//     membiarkan pemanasan latar tuntas, mencegah antrean kepala _serialized
//     pada trek kedua saat cold-start masih berjalan, menyerap DirectSuperseded
//     pasca-lepas tanpa galat tak tertangkap, dan menjaga ambang 6 dtk terkunci.
import 'dart:async';

import 'package:clai/domain/models.dart';
import 'package:clai/player/loading_watchdog.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18783;

const _watchPage = WatchPageData(
  html: '<html>watch</html>',
  visitorData: 'VD-P5',
  signatureTimestamp: 20761,
  jsUrl: '/s/player/p5/base.js',
  source: 'uji-p5',
);

DirectStreamService _buildSlowColdDirectService({
  required int mediaPort,
  required Future<DirectSessionResult> Function(String html) buildSession,
  required List<String> events,
  void Function(Track track)? onProvenRejection,
}) {
  return DirectStreamService(
    fetchWatchContext: (_) async => _watchPage,
    resolveDirectFormats: (
      track, {
      visitorData,
      signatureTimestamp,
      playerPoToken,
    }) async =>
        DirectResolveData(
      playability: 'OK',
      formats: [
        DirectFormat(
          itag: 251,
          mime: 'audio/mp4',
          bitrate: 140000,
          contentLength: 3145728,
          directUrl:
              'http://127.0.0.1:$mediaPort/media/${track.id}?n=RAWN&sig=OK',
        ),
      ],
      expiresInSeconds: 21600,
    ),
    fetchText: (_) async => 'PLAYERJS',
    readEnabled: () async => true,
    onEvent: (kind, detail) => events.add('$kind: $detail'),
    buildSession: buildSession,
    mintToken: (_) async => const DirectMintResult(ok: true, token: 'TOK-P5'),
    solve: ({
      required playerJs,
      nChallenges = const [],
      sigChallenges = const [],
      playerKey,
    }) async =>
        EjsSolveOutcome(
      ok: true,
      n: {for (final c in nChallenges) c: 'SOLVED-$c'},
      sig: {for (final c in sigChallenges) c: 'SIG-$c'},
    ),
  )..onProvenRejection = onProvenRejection;
}

class _ColdStartDirectBenchProvider extends BenchProvider {
  _ColdStartDirectBenchProvider(
    super.mediaPort, {
    required this.directService,
  });

  final DirectStreamService directService;

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    final direct = await directService.tryResolve(
      track,
      quality,
      stillWanted: stillWanted,
      callerBudget: directService.hasWarmSession
          ? YtMusicProvider.directWarmCallerBudget
          : YtMusicProvider.directColdCallerBudget,
    );
    if (direct != null) {
      resolveCalls.add(track.id);
      return direct;
    }
    if (stillWanted != null && !stillWanted()) {
      throw const DirectSuperseded();
    }
    final info = await super.resolveStream(
      track,
      quality,
      stillWanted: stillWanted,
    );
    directService.noteLegacyPath();
    return info;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(() async {
    await world.startAll();
  });

  tearDownAll(() async {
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

  Future<void> runColdStartScenario({
    required bool xf,
    required String prefix,
  }) async {
    final directEvents = <String>[];
    final sessionGate = Completer<DirectSessionResult>();
    var sessionBuilds = 0;

    final directService = _buildSlowColdDirectService(
      mediaPort: _port,
      events: directEvents,
      buildSession: (_) {
        sessionBuilds++;
        return sessionGate.future;
      },
    );
    final prov = _ColdStartDirectBenchProvider(
      _port,
      directService: directService,
    );

    final id1 = '${prefix}tapi_tahukah_kamu';
    final id2 = '${prefix}bahagia_lagi';
    final id3 = '${prefix}bunga_hati';

    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);

      // Reproduksi persis play awal saat DIRECT-1 cold-start macet > 6 dtk.
      final sw = Stopwatch()..start();
      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 200), bt(id3, secs: 190)],
        0,
        kind: 'search',
        label: 'ColdStart',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: lagu 1 berbunyi cepat walau DIRECT-1 cold-start macet',
          timeout: const Duration(milliseconds: 5500),
        ),
        isTrue,
        reason: 'elapsed=${sw.elapsedMilliseconds}ms\n'
            'directEvents=$directEvents\n${tap.dump()}',
      );
      sw.stop();
      expect(
        sw.elapsed,
        lessThan(LoadingWatchdog.suspectThreshold),
        reason: 'play awal harus tuntas di bawah suspectThreshold 6 dtk terkunci',
      );

      // Pastikan TIDAK ada cap-umur-upaya, loading-abadi, maupun auto-stop 3 lagu.
      tap.drain();
      expect(tap.countKind('cap-umur-upaya'), 0, reason: tap.dump());
      expect(tap.countKind('loading-abadi'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.handler.networkSuspect, isFalse, reason: tap.dump());
      expect(directService.stats.consecutiveFailures, 0);
      expect(directService.stats.inCooldown, isFalse);
      expect(
        directEvents.any((e) => e.startsWith('direct-lepas-tunggu:')),
        isTrue,
        reason: 'directEvents=$directEvents',
      );
      expect(sessionBuilds, 1);

      // Syarat riyan: play -> langsung seek melewati 1 menit -> tunggu >= 5 dtk.
      await s.handler.seek(const Duration(minutes: 1, seconds: 15));
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 14),
          label: '$prefix: seek 1:15 mendarat mulus',
          timeout: const Duration(seconds: 6),
        ),
        isTrue,
        reason: tap.dump(),
      );
      final posAfterSeek = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterSeek + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk sesudah seek 1:15 '
            '(awal=$posAfterSeek, kini=${s.handler.position})\n${tap.dump()}',
      );

      // Pemanasan sesi DIRECT-1 di latar akhirnya selesai (~8+ dtk di emulator).
      if (!sessionGate.isCompleted) {
        sessionGate.complete(
          const DirectSessionResult(ok: true, ttlSecs: 43200, visitorToken: 'VT'),
        );
      }
      expect(
        await waitFor(
          () => directService.hasWarmSession,
          label: '$prefix: pemanasan latar menuntaskan sesi DIRECT-1',
          timeout: const Duration(seconds: 4),
        ),
        isTrue,
        reason: 'directEvents=$directEvents',
      );

      // Lagu berikutnya (Bahagia Lagi) berbunyi mulus & jalur DIRECT-1 hangat
      // siap dipakai tanpa jatuh ke fallback lagi.
      await s.handler.skipToNext();
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: lagu 2 berbunyi mulus sesudah pemanasan latar',
          timeout: const Duration(seconds: 8),
        ),
        isTrue,
        reason: 'directEvents=$directEvents\n${tap.dump()}',
      );
      final warmInfo = await directService.tryResolve(
        bt(id3, secs: 190),
        StreamQuality.normal,
        callerBudget: YtMusicProvider.directWarmCallerBudget,
      );
      expect(warmInfo, isNotNull, reason: 'directEvents=$directEvents');
      expect(warmInfo!.viaDirectPath, isTrue);
      expect(directService.stats.okCount, greaterThanOrEqualTo(1));
      expect(directService.stats.lastPath, 'direct');
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(tap.countKind('cap-umur-upaya'), 0, reason: tap.dump());
    } finally {
      if (!sessionGate.isCompleted) {
        sessionGate.complete(
          const DirectSessionResult(ok: false, errors: ['tutup uji']),
        );
      }
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Reproduksi Cold-Start DIRECT-1 Emulator', () {
    test(
      'Kasus 1 (crossfade): cold-start macet > 6 dtk -> lagu 1 jalan cepat tanpa cap/auto-stop -> seek >1 mnt jalan >=5 dtk -> lagu 2 hangat lewat DIRECT-1',
      () => runColdStartScenario(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): cold-start macet > 6 dtk -> lagu 1 jalan cepat tanpa cap/auto-stop -> seek >1 mnt jalan >=5 dtk -> lagu 2 hangat lewat DIRECT-1',
      () => runColdStartScenario(xf: false, prefix: 'gp_'),
    );
  });

  group('Unit murni ', () {
    Track mkTrack(String id) => Track(
          key: TrackKey('ytmusic', id),
          title: 'Lagu $id',
          artistNames: 'Artis',
          playableRef: id,
        );

    test(
      'callerBudget melepas pemanggil tanpa demosi/cap, trek kedua tidak terantre _serialized, lalu sesi hangat dipakai',
      () async {
        final events = <String>[];
        var provenRejections = 0;
        final sessionGate = Completer<DirectSessionResult>();
        final svc = _buildSlowColdDirectService(
          mediaPort: _port,
          events: events,
          buildSession: (_) => sessionGate.future,
          onProvenRejection: (_) => provenRejections++,
        );

        expect(svc.hasWarmSession, isFalse);

        // Trek 1: cold-start melepas pada callerBudget (120 ms) dengan null.
        final sw1 = Stopwatch()..start();
        final r1 = await svc.tryResolve(
          mkTrack('t1'),
          StreamQuality.normal,
          callerBudget: const Duration(milliseconds: 120),
        );
        sw1.stop();
        expect(r1, isNull);
        expect(sw1.elapsed, lessThan(const Duration(seconds: 1)));
        expect(svc.stats.consecutiveFailures, 0);
        expect(svc.stats.fallbackCount, 0);
        expect(svc.stats.inCooldown, isFalse);
        expect(provenRejections, 0);

        // Trek 2 saat cold-start trek 1 masih jalan: langsung dilepas tanpa
        // menunggu _serialized maupun menunggu callerBudget penuh.
        final sw2 = Stopwatch()..start();
        final r2 = await svc.tryResolve(
          mkTrack('t2'),
          StreamQuality.normal,
          callerBudget: const Duration(seconds: 2),
        );
        sw2.stop();
        expect(r2, isNull);
        expect(sw2.elapsed, lessThan(const Duration(milliseconds: 200)));

        // Pemanasan latar selesai -> sesi hangat -> trek 3 langsung lewat DIRECT-1.
        sessionGate.complete(
          const DirectSessionResult(ok: true, ttlSecs: 43200, visitorToken: 'VT'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(svc.hasWarmSession, isTrue);

        final r3 = await svc.tryResolve(
          mkTrack('t3'),
          StreamQuality.normal,
          callerBudget: const Duration(seconds: 2),
        );
        expect(r3, isNotNull);
        expect(r3!.viaDirectPath, isTrue);
        expect(svc.stats.consecutiveFailures, 0);
      },
    );

    test(
      'DirectSuperseded yang terjadi sesudah callerBudget lepas tidak bocor sebagai unhandled error',
      () async {
        final events = <String>[];
        final sessionGate = Completer<DirectSessionResult>();
        var wanted = true;
        final svc = _buildSlowColdDirectService(
          mediaPort: _port,
          events: events,
          buildSession: (_) => sessionGate.future,
        );

        final r = await svc.tryResolve(
          mkTrack('sup'),
          StreamQuality.normal,
          stillWanted: () => wanted,
          callerBudget: const Duration(milliseconds: 80),
        );
        expect(r, isNull);

        // Pemanggil sudah pindah lagu setelah dilepas callerBudget.
        wanted = false;
        sessionGate.complete(
          const DirectSessionResult(ok: true, ttlSecs: 43200, visitorToken: 'VT'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
        // Sesi tetap tersimpan hangat sebelum _checkWanted membuang kelanjutan trek lama.
        expect(svc.hasWarmSession, isTrue);
      },
    );

    test('ambang terkunci suspectThreshold tetap 6 dtk dan anggaran pemanggil di bawahnya', () {
      expect(LoadingWatchdog.suspectThreshold, const Duration(seconds: 6));
      expect(
        YtMusicProvider.directColdCallerBudget,
        lessThan(LoadingWatchdog.suspectThreshold),
      );
      expect(
        YtMusicProvider.directWarmCallerBudget,
        lessThan(LoadingWatchdog.suspectThreshold),
      );
    });
  });
}
