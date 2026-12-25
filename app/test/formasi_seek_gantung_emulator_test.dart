// Formasi bangku & unit — Reproduksi Keadaan Emulator Nyata:
// "Januari 0:14 -> seek 1:51" pada kondisi non-ideal (refresh URL menggantung
// atau URL segar tetap 403 di start > 0 seperti InnerTube non-DIRECT nyata).
//
// Kasus:
//  1. crossfade & gapless: refreshPrimary MENGGANTUNG (Completer tak selesai)
//     saat seek ke 1:51 -> refreshTimeout (4 dtk) memutus gantung Buffering ->
//     pemulihan rentang-tengah demosi ke muxed di 1:51 dalam < 12 dtk ->
//     tunggu >= 5 dtk posisi terbukti terus berjalan (> 1:55).
//  2. crossfade & gapless: refreshPrimary mengembalikan URL baru (gen2) yang
//     TETAP 403 pada start > 0 (dinding 1 MiB InnerTube non-DIRECT nyata) ->
//     tidak terjebak Loading 16+ dtk, langsung demosi ke muxed di 1:51 ->
//     tunggu >= 5 dtk posisi terus berjalan (> 1:55).
//  3. Unit murni: ResolvingAudioSource.refreshTimeout memutus refresh gantung,
//     fallback muxed sah saat !_hasServedPrimaryBytes walau reqStart > 0, dan
//     YtMusicProvider.muxedFallbackClientNames memakai 3 klien aktif cepat.
import 'dart:async';
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18782;

class _RealWorldSeekProvider extends BenchProvider implements FreshResolution {
  _RealWorldSeekProvider(
    super.mediaPort, {
    required this.serverPort,
    required this.totalBytes,
    required this.guardedIds,
    required this.hangFresh,
  });

  final int serverPort;
  final int totalBytes;
  final Set<String> guardedIds;
  final bool hangFresh;
  int freshCalls = 0;

  StreamInfo _mkAdaptive(Track t, String genPath) => StreamInfo(
        url: 'http://127.0.0.1:$serverPort/$genPath/${t.id}',
        mimeType: 'audio/mp4',
        itag: 251,
        codec: 'opus',
        bitrate: 128000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  StreamInfo _mkMuxed(Track t) => StreamInfo(
        url: 'http://127.0.0.1:$serverPort/muxed/${t.id}',
        mimeType: 'video/mp4',
        itag: 18,
        bitrate: 96000,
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
      return _mkAdaptive(track, 'gen1');
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo> resolveStreamFresh(
    Track track,
    StreamQuality quality,
  ) {
    freshCalls++;
    if (guardedIds.contains(track.id)) {
      if (hangFresh) return Completer<StreamInfo>().future;
      return Future.value(_mkAdaptive(track, 'gen2'));
    }
    return super.resolveStream(track, quality);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    if (guardedIds.contains(track.id)) return _mkMuxed(track);
    return super.resolveMuxedFallback(track);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallbackFresh(Track track) =>
      resolveMuxedFallback(track);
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

      // Baik gen1 maupun gen2 menolak start > 0 dengan 403 (dinding 1 MiB nyata).
      if ((req.uri.path.startsWith('/gen1/') ||
              req.uri.path.startsWith('/gen2/')) &&
          start > 0) {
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

  Future<void> runSeekAt151NonIdeal({
    required bool xf,
    required String prefix,
    required bool hangFresh,
  }) async {
    final id1 = '${prefix}januari_${hangFresh ? 'hang' : '403'}';
    final id2 = '${prefix}next_${hangFresh ? 'hang' : '403'}';
    final prov = _RealWorldSeekProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      hangFresh: hangFresh,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 60)],
        0,
        kind: 'search',
        label: 'EmulatorSeek',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: $id1 berbunyi sebelum seek 1:51',
          timeout: const Duration(seconds: 15),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Reproduksi persis uji emulator: seek ke 1:51 (111 dtk).
      final sw = Stopwatch()..start();
      await s.handler.seek(const Duration(minutes: 1, seconds: 51));
      expect(
        await waitFor(
          () =>
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 50),
          label: '$prefix: pulih cepat ke muxed di 1:51 tanpa gantung Buffering/Loading',
          timeout: const Duration(seconds: 14),
        ),
        isTrue,
        reason: 'elapsed=${sw.elapsedMilliseconds}ms\n${tap.dump()}',
      );
      sw.stop();
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 14)),
        reason: 'pemulihan seek 1:51 tidak boleh menggantung >= 14 dtk',
      );

      // Tunggu >= 5 detik dan buktikan posisi terus berjalan melewati 1:51.
      final posAfterRecover = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5500));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterRecover + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk di sekitar 1:51 '
            '(awal=$posAfterRecover, kini=${s.handler.position})\n'
            '${tap.dump()}',
      );
      expect(prov.freshCalls, greaterThanOrEqualTo(1));
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Reproduksi Emulator Seek 1:51 Non-Ideal', () {
    test(
      'Kasus 1 (crossfade): refreshPrimary menggantung saat seek 1:51 -> timeout 4 dtk -> pulih muxed -> jalan >= 5 dtk',
      () => runSeekAt151NonIdeal(xf: true, prefix: 'xf_', hangFresh: true),
    );
    test(
      'Kasus 1 (gapless): refreshPrimary menggantung saat seek 1:51 -> timeout 4 dtk -> pulih muxed -> jalan >= 5 dtk',
      () => runSeekAt151NonIdeal(xf: false, prefix: 'gp_', hangFresh: true),
    );
    test(
      'Kasus 2 (crossfade): URL segar (gen2) tetap 403 di 1:51 -> gagal cepat ke muxed -> jalan >= 5 dtk',
      () => runSeekAt151NonIdeal(xf: true, prefix: 'xf_', hangFresh: false),
    );
    test(
      'Kasus 2 (gapless): URL segar (gen2) tetap 403 di 1:51 -> gagal cepat ke muxed -> jalan >= 5 dtk',
      () => runSeekAt151NonIdeal(xf: false, prefix: 'gp_', hangFresh: false),
    );
  });

  group('Unit murni ', () {
    const track = Track(
      key: TrackKey('ytmusic', 'p4u'),
      title: 'Uji ',
      artistNames: 'Artis',
      playableRef: 'p4u',
    );
    StreamInfo mkInfo(String url, {int itag = 251}) => StreamInfo(
          url: url,
          mimeType: 'audio/mp4',
          itag: itag,
          contentLength: 2000000,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        );

    test('refreshTimeout memutus refreshPrimary yang menggantung', () async {
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/gen1'),
        refreshPrimary: () => Completer<StreamInfo?>().future,
        refreshTimeout: const Duration(milliseconds: 150),
        fetcher: (uri, {required start, required endInclusive}) async {
          if (start > 0) {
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
      )..retryDelays = [Duration.zero];

      await src.request(0, null);
      final sw = Stopwatch()..start();
      await expectLater(
        src.request(ResolvingAudioSource.maxChunkBytes, null),
        throwsException,
      );
      sw.stop();
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('sumber baru (!hasServedPrimaryBytes) tetap boleh fallback muxed pada reqStart > 0', () async {
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/adaptif', itag: 251),
        resolveFallback: () async => mkInfo('https://contoh/muxed', itag: 18),
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path.contains('adaptif')) {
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
            body: Stream.value(List.filled(len, 0xBB)),
          );
        },
      )..retryDelays = [Duration.zero];

      final res = await src.request(ResolvingAudioSource.maxChunkBytes, null);
      expect(src.fallbackActive, isTrue);
      expect(res.offset, ResolvingAudioSource.maxChunkBytes);
    });

    test('YtMusicProvider.muxedFallbackClientNames hanya 3 klien aktif cepat', () {
      expect(
        YtMusicProvider.muxedFallbackClientNames,
        equals(<String>['ANDROID', 'IOS', 'ANDROID_VR']),
      );
    });
  });
}
