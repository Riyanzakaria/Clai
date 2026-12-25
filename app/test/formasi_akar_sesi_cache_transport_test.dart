// Formasi bangku & unit — Tiga Cacat Akar Tersisa Hasil Audit Penuh:
//  1. Sesi DIRECT-1 basi di menit 1+: saat URL viaDirectPath==true sendiri
//     kena HTTP 403 pada reqStart >= 1 MiB, refreshAdaptiveFor kini mengirim
//     invalidateDirectSession=true agar DirectStreamService menyegarkan sesi
//     BotGuard sekali (bukan mencetak ulang token dari sesi mati yang sama),
//     tanpa mengecualikan trek 5 menit dan tanpa menurunkan kualitas.
//  2. Cache SQLite stream_cache tidak lagi menerima URL DIRECT-1 (&pot= +
//     UA Firefox) dan _resolveLegacyChain menolak entri DB lama yang memuat
//     pot= agar tidak pernah menyajikan URL Firefox dengan UA ANDROID.
//  3. ResolvingAudioSource langsung melompat ke refreshPrimaryFor pada 403
//     pertama reqStart > 0 untuk URL non-DIRECT (!viaDirectPath), menghemat
//     1,25 dtk retry sia-sia pada URL anonim yang pasti ditolak.
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18787;

class _StaleDirectSessionProvider extends BenchProvider
    implements FreshResolution, TargetedFreshResolution {
  _StaleDirectSessionProvider(
    super.mediaPort, {
    required this.directService,
    required this.guardedIds,
  });

  final DirectStreamService directService;
  final Set<String> guardedIds;
  final List<bool> invalidateFlags = [];

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (guardedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      final info = await directService.tryResolve(
        track,
        quality,
        stillWanted: stillWanted,
      );
      if (info != null) return info;
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo> resolveStreamFresh(
    Track track,
    StreamQuality quality,
  ) =>
      resolveStreamFreshForItag(track, quality);

  @override
  Future<StreamInfo> resolveStreamFreshForItag(
    Track track,
    StreamQuality quality, {
    int? preferredItag,
    bool invalidateDirectSession = false,
    String? rejectedUserAgent,
  }) async {
    invalidateFlags.add(invalidateDirectSession);
    if (invalidateDirectSession) {
      directService.invalidateSession();
    }
    final info = await directService.tryResolve(
      track,
      quality,
      forceFresh: true,
      preferredItag: preferredItag,
    );
    if (info != null) return info;
    return super.resolveStream(track, quality);
  }

  // Trek tanpa muxed.
  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async => null;

  @override
  Future<StreamInfo?> resolveMuxedFallbackFresh(Track track) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);
  late HttpServer realServer;
  const totalBytes = 3145728; // 3 MiB
  const oneMiB = 1048576;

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

      final pot = req.uri.queryParameters['pot'];
      final ua = req.headers.value(HttpHeaders.userAgentHeader);
      // Sesi 1 (POT-GEN1) sah di byte 0..<1 MiB, lalu basi (403) di >= 1 MiB.
      // Hanya sesi segar (POT-GEN2) + UA Firefox yang lolos >= 1 MiB.
      if (ua != kDirectPathUserAgent ||
          (pot == 'POT-GEN1' && start >= oneMiB) ||
          (pot != 'POT-GEN1' && pot != 'POT-GEN2')) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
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

  Future<void> runStaleDirectSessionRefresh({
    required bool xf,
    required String prefix,
  }) async {
    var sessionGen = 0;
    final directService = DirectStreamService(
      fetchWatchContext: (_) async => const WatchPageData(
        html: '<html>w</html>',
        visitorData: 'VD-P9',
        signatureTimestamp: 20761,
        jsUrl: '/s/player/p9/base.js',
        source: 'uji-p9',
      ),
      resolveDirectFormats: (
        t, {
        visitorData,
        signatureTimestamp,
        playerPoToken,
      }) async =>
          DirectResolveData(
        playability: 'OK',
        formats: [
          DirectFormat(
            itag: 251,
            mime: 'audio/webm; codecs="opus"',
            bitrate: 140000,
            contentLength: totalBytes,
            directUrl:
                'http://127.0.0.1:${realServer.port}/direct/${t.id}?n=RAWN&sgen=$sessionGen',
          ),
        ],
        expiresInSeconds: 21600,
      ),
      fetchText: (_) async => 'JS',
      readEnabled: () async => true,
      buildSession: (_) async {
        sessionGen++;
        return DirectSessionResult(
          ok: true,
          ttlSecs: 43200,
          visitorToken: 'VT-$sessionGen',
        );
      },
      mintToken: (_) async => DirectMintResult(
        ok: true,
        token: sessionGen <= 1 ? 'POT-GEN1' : 'POT-GEN2',
      ),
      solve: ({
        required playerJs,
        nChallenges = const [],
        sigChallenges = const [],
        playerKey,
      }) async =>
          EjsSolveOutcome(
        ok: true,
        n: {for (final c in nChallenges) c: 'S-$c'},
        sig: {for (final c in sigChallenges) c: 'SIG-$c'},
      ),
    );

    final id1 = '${prefix}sway_stale_direct';
    final id2 = '${prefix}next_stale_direct';
    final prov = _StaleDirectSessionProvider(
      _port,
      directService: directService,
      guardedIds: {id1},
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;
      world.platform.proxyWindowReopenAt[id1] = const Duration(seconds: 2);

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'StaleDirect',
      );
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1,
          label: '$prefix: sesi DIRECT basi disegarkan in-place ke POT-GEN2',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(sessionGen, greaterThanOrEqualTo(2));
      expect(prov.invalidateFlags, contains(true));
      expect(directService.stats.consecutiveFailures, 0);

      // Seek ke 1:20 dan tunggu >= 5 dtk -> posisi terus berjalan.
      await s.handler.seek(const Duration(minutes: 1, seconds: 20));
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 19),
          label: '$prefix: seek 1:20 berjalan mulus pada sesi DIRECT segar',
          timeout: const Duration(seconds: 8),
        ),
        isTrue,
        reason: tap.dump(),
      );
      final posAfterSeek = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterSeek + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk di 1:20 '
            '(awal=$posAfterSeek, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(tap.countKind('tangga-turun-kualitas'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Sesi DIRECT Basi di Menit 1+', () {
    test(
      'Kasus 1 (crossfade): DIRECT POT-GEN1 403 >= 1 MiB -> invalidateSession -> POT-GEN2 -> play & seek 1:20 jalan >= 5 dtk',
      () => runStaleDirectSessionRefresh(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): DIRECT POT-GEN1 403 >= 1 MiB -> invalidateSession -> POT-GEN2 -> play & seek 1:20 jalan >= 5 dtk',
      () => runStaleDirectSessionRefresh(xf: false, prefix: 'gp_'),
    );
  });

  group('Unit murni ', () {
    test('YtMusicProvider.isDirectPotUrl mengenali URL ber-token pot=', () {
      expect(
        YtMusicProvider.isDirectPotUrl('https://gv/v?a=1&pot=ABC&cpn=X'),
        isTrue,
      );
      expect(
        YtMusicProvider.isDirectPotUrl('https://gv/v?pot=ABC'),
        isTrue,
      );
      expect(
        YtMusicProvider.isDirectPotUrl('https://gv/v?itag=140&clen=1234'),
        isFalse,
      );
    });

    test('non-DIRECT 403 pada reqStart > 0 langsung lompat ke refresh tanpa retryDelays sia-sia', () async {
      const track = Track(
        key: TrackKey('ytmusic', 'p9f'),
        title: 'FastRefresh',
        artistNames: 'A',
        playableRef: 'p9f',
      );
      var gen1MidFetches = 0;
      var refreshCalls = 0;
      final src = ResolvingAudioSource(
        track,
        () async => StreamInfo(
          url: 'https://contoh/anon',
          mimeType: 'audio/mp4',
          itag: 140,
          contentLength: 2000000,
          viaDirectPath: false,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
        refreshPrimaryFor: (failed) async {
          refreshCalls++;
          return StreamInfo(
            url: 'https://contoh/direct?pot=OK',
            mimeType: 'audio/mp4',
            itag: failed.itag,
            contentLength: 2000000,
            viaDirectPath: true,
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
          );
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path == '/anon' && start > 0) {
            gen1MidFetches++;
            return FetchedBytes(
              statusCode: 403,
              contentLength: 0,
              body: const Stream.empty(),
            );
          }
          final len = endInclusive - start + 1;
          return FetchedBytes(
            statusCode: 206,
            contentLength: len,
            contentRange: 'bytes $start-$endInclusive/2000000',
            body: Stream.value(List.filled(len, 0xAA)),
          );
        },
      )..retryDelays = const [
          Duration(seconds: 5),
          Duration(seconds: 5),
        ];

      await src.request(0, null);
      final sw = Stopwatch()..start();
      final r1 = await src.request(ResolvingAudioSource.maxChunkBytes, null);
      sw.stop();
      expect(r1.offset, ResolvingAudioSource.maxChunkBytes);
      expect(gen1MidFetches, 1);
      expect(refreshCalls, 1);
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });
}
