// Formasi bangku & unit — Perbaikan Akar Resolver & Transport:
// Reproduksi trek TANPA muxed (resolveMuxedFallback == null), adaptif anonim
// (itag 140) menolak reqStart >= 1 MiB dengan HTTP 403, tanpa login cookie
// Google, dan tanpa menurunkan kualitas sebagai satu-satunya jalan.
//
// Kasus:
//  1. crossfade & gapless (In-Place Upgrade): play awal lewat adaptif anonim
//     (itag 140) -> menyentuh dinding 1 MiB -> refreshPrimaryFor memanggil
//     resolveStreamFreshForItag(preferredItag: 140) -> naik in-place ke
//     DIRECT-1 (itag 140 + pot + UA Firefox) -> putar alami melewati 1 MiB
//     lalu seek ke 1:20 + tunggu >= 5 dtk posisi terus berjalan, 0 muxed,
//     0 turun kualitas, 0 skip.
//  2. crossfade & gapless (Cross-Itag Upgrade): trek tanpa muxed, adaptif
//     anonim (itag 140) ditolak di 1:20, DIRECT-1 hanya menyediakan itag 251
//     (Opus 140k) -> isCompatiblePrimaryRefresh menolak campur kontainer ->
//     _maybeRecoverMidStreamFailure menaikkan kualitas-sama lewat DIRECT-1
//     ('tangga-naik-direct', bukan 'tangga-turun-kualitas') -> seek 1:20
//     tunggu >= 5 dtk posisi terus berjalan pada kualitas normal.
//  3. Unit murni: pickStreamFormat membawa userAgent & preferredItag,
//     pickDirectFormat & DirectStreamService menghormati preferredItag, dan
//     ResolvingAudioSource.maxPrimaryRefreshes selaras SegmentedFetcher (24).
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:clai/providers/ytmusic/innertube.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
import 'package:clai/services/download_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18786;

class _NoMuxedDirectUpgradeProvider extends BenchProvider
    implements FreshResolution, TargetedFreshResolution {
  _NoMuxedDirectUpgradeProvider(
    super.mediaPort, {
    required this.serverPort,
    required this.totalBytes,
    required this.guardedIds,
    required this.directHasMatchingItag140,
  });

  final int serverPort;
  final int totalBytes;
  final Set<String> guardedIds;
  final bool directHasMatchingItag140;

  final Map<String, int> _resolveCounts = {};
  final List<int?> requestedPreferredItags = [];

  StreamInfo _mkAnon140(Track t) => StreamInfo(
        url: 'http://127.0.0.1:$serverPort/anon_140/${t.id}',
        mimeType: 'audio/mp4',
        itag: 140,
        codec: 'aac',
        bitrate: 128000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  StreamInfo _mkDirect(Track t, {required int itag}) => StreamInfo(
        url:
            'http://127.0.0.1:$serverPort/direct_$itag/${t.id}?pot=TOK-P8&cpn=ABCDEFGHIJKLMNOP',
        mimeType: itag == 140 ? 'audio/mp4' : 'audio/webm',
        itag: itag,
        codec: itag == 140 ? 'aac' : 'opus',
        bitrate: itag == 140 ? 128000 : 140000,
        contentLength: totalBytes,
        userAgent: kDirectPathUserAgent,
        viaDirectPath: true,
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
      final n = (_resolveCounts[track.id] ?? 0) + 1;
      _resolveCounts[track.id] = n;
      // Resolusi ke-1 (cold-start): jatuh ke adaptif anonim itag 140.
      if (n == 1) return _mkAnon140(track);
      // Resolusi berikutnya (sesi DIRECT-1 sudah hangat): kembalikan DIRECT-1.
      return _mkDirect(
        track,
        itag: directHasMatchingItag140 ? 140 : 251,
      );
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
    requestedPreferredItags.add(preferredItag);
    if (guardedIds.contains(track.id)) {
      final chosenItag =
          (preferredItag == 140 && directHasMatchingItag140) ? 140 : 251;
      return _mkDirect(track, itag: chosenItag);
    }
    return super.resolveStream(track, quality);
  }

  // Trek TANPA muxed: selalu null.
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

      // Adaptif anonim menolak segala reqStart >= 1 MiB (dinding 1 menit nyata).
      if (req.uri.path.startsWith('/anon_140/') && start >= oneMiB) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      // Jalur DIRECT-1 wajib membawa pot + UA Firefox (pasangan UA-URL ketat).
      if (req.uri.path.startsWith('/direct_')) {
        final ua = req.headers.value(HttpHeaders.userAgentHeader);
        final pot = req.uri.queryParameters['pot'];
        if (ua != kDirectPathUserAgent || pot != 'TOK-P8') {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
      }

      // Byte kontainer identik untuk itag 140 (0xAA), berbeda untuk itag 251 (0xCC).
      final fill = req.uri.path.startsWith('/direct_251/') ? 0xCC : 0xAA;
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

  Future<void> runInPlaceDirectUpgrade({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}sway_nomux_sameitag';
    final id2 = '${prefix}next_sameitag';
    final prov = _NoMuxedDirectUpgradeProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      directHasMatchingItag140: true,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;
      world.platform.proxyWindowReopenAt[id1] = const Duration(seconds: 2);

      // 1. Play dari awal -> tembus dinding 1 MiB lewat refreshPrimaryFor(itag 140).
      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'InPlace',
      );
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1,
          label: '$prefix: tembus dinding 1 MiB in-place ke DIRECT-1 itag 140',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(prov.requestedPreferredItags, contains(140));
      expect(world.platform.detectedMixedByteContainers, 0);

      // 2. Seek ke atas 1 menit (1:20) -> tunggu >= 5 dtk -> posisi terus jalan.
      await s.handler.seek(const Duration(minutes: 1, seconds: 20));
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 19),
          label: '$prefix: seek 1:20 mendarat mulus di DIRECT-1',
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
            'posisi harus terus berjalan >= 4 dtk di atas 1 menit '
            '(awal=$posAfterSeek, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(s.handler.effectiveQualityFor(bt(id1).key), StreamQuality.normal);
      expect(tap.countKind('tangga-turun-kualitas'), 0, reason: tap.dump());
      expect(tap.countKind('sesi-zombi'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runCrossItagDirectUpgrade({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}sway_nomux_crossitag';
    final id2 = '${prefix}next_crossitag';
    final prov = _NoMuxedDirectUpgradeProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      directHasMatchingItag140: false,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'CrossItag',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: lagu berbunyi awal di adaptif anonim itag 140',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Seek ke 1:20 -> anonim 140 kena 403 -> DIRECT-1 hanya punya 251 ->
      // bangun ulang kualitas-sama ('tangga-naik-direct') tanpa turun ke low!
      await s.handler.seek(const Duration(minutes: 1, seconds: 20));
      expect(
        await waitFor(
          () =>
              tap.has('tangga-naik-direct') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 19),
          label: '$prefix: naik kualitas-sama ke DIRECT-1 itag 251 di 1:20',
          timeout: const Duration(seconds: 14),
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
      expect(s.handler.effectiveQualityFor(bt(id1).key), StreamQuality.normal);
      expect(tap.countKind('tangga-turun-kualitas'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Akar Resolver & Transport Tanpa Muxed', () {
    test(
      'Kasus 1 (crossfade): tanpa muxed + anonim 403 >= 1 MiB -> naik in-place DIRECT-1 itag sama -> play & seek 1:20 jalan >= 5 dtk',
      () => runInPlaceDirectUpgrade(xf: true, prefix: 'xf1_'),
    );
    test(
      'Kasus 1 (gapless): tanpa muxed + anonim 403 >= 1 MiB -> naik in-place DIRECT-1 itag sama -> play & seek 1:20 jalan >= 5 dtk',
      () => runInPlaceDirectUpgrade(xf: false, prefix: 'gp1_'),
    );
    test(
      'Kasus 2 (crossfade): tanpa muxed + DIRECT-1 beda itag (251) -> tangga-naik-direct kualitas sama -> seek 1:20 jalan >= 5 dtk',
      () => runCrossItagDirectUpgrade(xf: true, prefix: 'xf2_'),
    );
    test(
      'Kasus 2 (gapless): tanpa muxed + DIRECT-1 beda itag (251) -> tangga-naik-direct kualitas sama -> seek 1:20 jalan >= 5 dtk',
      () => runCrossItagDirectUpgrade(xf: false, prefix: 'gp2_'),
    );
  });

  group('Unit murni ', () {
    test('pickStreamFormat membawa userAgent klien dan menghormati preferredItag', () {
      final res = <String, dynamic>{
        'playabilityStatus': {'status': 'OK'},
        'streamingData': {
          'expiresInSeconds': '21600',
          'adaptiveFormats': [
            {
              'itag': 140,
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 128000,
              'url': 'https://gv/140',
            },
            {
              'itag': 251,
              'mimeType': 'audio/webm; codecs="opus"',
              'bitrate': 140000,
              'url': 'https://gv/251',
            },
          ],
        },
      };
      final chosen = pickStreamFormat(
        res,
        StreamQuality.normal,
        userAgent: 'IOS-UA-TEST',
        preferredItag: 140,
      );
      expect(chosen, isNotNull);
      expect(chosen!.itag, 140);
      expect(chosen.userAgent, 'IOS-UA-TEST');
    });

    test('pickDirectFormat & DirectStreamService menghormati preferredItag', () async {
      const fmts = [
        DirectFormat(
          itag: 140,
          mime: 'audio/mp4; codecs="mp4a.40.2"',
          bitrate: 128000,
          directUrl: 'https://gv/140?n=N1',
        ),
        DirectFormat(
          itag: 251,
          mime: 'audio/webm; codecs="opus"',
          bitrate: 140000,
          directUrl: 'https://gv/251?n=N2',
        ),
      ];
      expect(
        pickDirectFormat(fmts, StreamQuality.normal, preferredItag: 140)?.itag,
        140,
      );

      final svc = DirectStreamService(
        fetchWatchContext: (_) async => const WatchPageData(
          html: '<html>w</html>',
          visitorData: 'VD',
          signatureTimestamp: 20761,
          jsUrl: '/s/player/p8/base.js',
          source: 'uji',
        ),
        resolveDirectFormats: (_, {visitorData, signatureTimestamp, playerPoToken}) async =>
            const DirectResolveData(
          playability: 'OK',
          formats: fmts,
          expiresInSeconds: 21600,
        ),
        fetchText: (_) async => 'JS',
        readEnabled: () async => true,
        buildSession: (_) async =>
            const DirectSessionResult(ok: true, ttlSecs: 43200, visitorToken: 'VT'),
        mintToken: (_) async => const DirectMintResult(ok: true, token: 'POT-140'),
        solve: ({required playerJs, nChallenges = const [], sigChallenges = const [], playerKey}) async =>
            EjsSolveOutcome(
          ok: true,
          n: {for (final c in nChallenges) c: 'S-$c'},
          sig: {for (final c in sigChallenges) c: 'SIG-$c'},
        ),
      );
      final info = await svc.tryResolve(
        const Track(
          key: TrackKey('ytmusic', 'p8t'),
          title: 'Sway',
          artistNames: 'COLORCODE',
          playableRef: '3EszkD0Wwp8',
        ),
        StreamQuality.normal,
        forceFresh: true,
        preferredItag: 140,
      );
      expect(info, isNotNull);
      expect(info!.itag, 140);
      expect(info.viaDirectPath, isTrue);
      expect(info.url, contains('pot=POT-140'));
    });

    test('ResolvingAudioSource.maxPrimaryRefreshes selaras SegmentedFetcher', () {
      const track = Track(
        key: TrackKey('ytmusic', 'p8r'),
        title: 'Uji',
        artistNames: 'A',
        playableRef: 'p8r',
      );
      final src = ResolvingAudioSource(
        track,
        () async => StreamInfo(
          url: 'https://gv/a',
          mimeType: 'audio/mp4',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
      );
      expect(src.maxPrimaryRefreshes, SegmentedFetcher.defaultMaxRefreshes);
    });
  });
}
