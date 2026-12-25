// Formasi bangku & unit — Mekanisme On-Device OnDevice (terbukti DEX):
// 1. Klien player on-device: VISIONOS (1.02, id=101) & IOS_PRODUCER (0.147.945,
//    id=92) di www.youtube.com/youtubei/v1/player?prettyPrint=false tanpa key=,
//    dengan X-Goog-Visitor-Id anonim dan User-Agent pasangan persis (tanpa cookie).
// 2. Probe awal `&range=0-1023` (`probeRangeHead1KiB` + `filterProbedAdaptiveFormats`)
//    sebelum format dipilih — format yang ditolak edge (403) langsung dibuang.
// 3. Transport pemutaran default `ResolvingAudioSource`: header HTTP `Range:`
//    terbatas (512 KiB) dengan pasangan UA persis, bukan query
//    `&range=`, tembus byte 0, >1 MiB (1049283), hingga EOF.
// 4. Formasi bangku penuh (crossfade & gapless): play awal melewati 1 menit,
//    seek ke atas 1 menit -> tunggu 5 detik posisi jalan -> selesai -> lagu
//    berikutnya otomatis berjalan tanpa macet.

import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/ytmusic/innertube.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18791;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final world = BenchWorld(_port);
  late HttpServer mediaServer;
  const totalBytes = 2097152; // 2 MiB
  const iosProducerUa =
      'com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)';
  const visionOsUa =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  var probeHits = 0;
  var headerRangeHits = 0;
  var queryRangeLeaks = 0;
  var cookieLeaks = 0;

  setUpAll(() async {
    await world.startAll();
    mediaServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    mediaServer.listen((req) async {
      if (req.headers.value(HttpHeaders.cookieHeader) != null) {
        cookieLeaks++;
      }
      final path = req.uri.path;
      // Endpoint probe 1 KiB (&range=0-1023)
      if (path == '/probe_refuse' || path == '/probe_ok') {
        probeHits++;
        final ua = req.headers.value(HttpHeaders.userAgentHeader);
        final qRange = req.uri.queryParameters['range'];
        if (ua != iosProducerUa || qRange != '0-1023') {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        if (path == '/probe_refuse') {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = 1024;
        req.response.add(List<int>.filled(1024, 0x55));
        await req.response.close();
        return;
      }

      // Endpoint playback bounded HTTP Range header
      if (path == '/videoplayback') {
        if (req.uri.queryParameters.containsKey('range')) {
          queryRangeLeaks++;
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        final ua = req.headers.value(HttpHeaders.userAgentHeader);
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        final m = rangeHeader == null
            ? null
            : RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(rangeHeader);
        if (ua != iosProducerUa || m == null) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        final start = int.parse(m.group(1)!);
        final rawEnd = int.parse(m.group(2)!);
        final end = rawEnd >= totalBytes ? totalBytes - 1 : rawEnd;
        final len = end - start + 1;
        if (len > ResolvingAudioSource.maxChunkBytes) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        headerRangeHits++;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$totalBytes',
        );
        req.response.contentLength = len;
        req.response.add(List<int>.filled(len, 0xBB));
        await req.response.close();
        return;
      }

      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await mediaServer.close(force: true);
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

  Future<void> runFullPlaySeek5sAndNext({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}sway_full';
    final id2 = '${prefix}next_track';
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      // Lagu 1 berdurasi 70 dtk: play dari awal -> seek ke 1:01 (61 dtk) ->
      // tunggu 5 dtk (posisi terus jalan melewati 1:05+) sampai selesai ->
      // lagu berikutnya otomatis berbunyi.
      await s.handler.playTracks(
        [bt(id1, secs: 70), bt(id2, secs: 60)],
        0,
        kind: 'search',
        label: 'OnDeviceOnDevice',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: lagu 1 berbunyi dari awal',
          timeout: const Duration(seconds: 10),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(minutes: 1, seconds: 1));
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1),
          label: '$prefix: seek ke 1:01 mendarat',
          timeout: const Duration(seconds: 6),
        ),
        isTrue,
        reason: tap.dump(),
      );

      final posAfterSeek = s.handler.position;
      await Future<void>.delayed(const Duration(seconds: 5));
      if (s.handler.engine.current?.id == id1) {
        expect(
          s.handler.position,
          greaterThanOrEqualTo(posAfterSeek + const Duration(seconds: 4)),
          reason: tap.dump(),
        );
      }

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: lagu berikutnya otomatis berbunyi',
          timeout: const Duration(seconds: 14),
        ),
        isTrue,
        reason: tap.dump(),
      );

      tap.drain();
      expect(tap.countKind('cap-umur-upaya'), 0, reason: tap.dump());
      expect(tap.countKind('loading-abadi'), 0, reason: tap.dump());
      expect(tap.countKind('pintu-ditolak'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Unit & HTTP nyata : Klien On-Device OnDevice + Probe 1 KiB + Range Header', () {
    test('daftar klien, ID numerik (VISIONOS=101, IOS_PRODUCER=92), dan rotasi UA tertolak', () {
      expect(
        YtMusicProvider.onDevicePlayerClientNames,
        equals(<String>['VISIONOS', 'IOS_PRODUCER']),
      );
      expect(YtMusicProvider.clientHeaderIdFor('VISIONOS'), '101');
      expect(YtMusicProvider.clientHeaderIdFor('IOS_PRODUCER'), '92');

      final rotated = YtMusicProvider.orderOnDeviceClientNames(
        rejectedUserAgent: visionOsUa,
      );
      expect(rotated, equals(<String>['IOS_PRODUCER', 'VISIONOS']));
    });

    test('probeRangeHead1KiB & filterProbedAdaptiveFormats membuang format 403 sebelum format dipilih', () async {
      probeHits = 0;
      cookieLeaks = 0;
      final base = 'http://127.0.0.1:${mediaServer.port}';
      final rawPlayer = <String, dynamic>{
        'playabilityStatus': {'status': 'OK'},
        'streamingData': {
          'expiresInSeconds': '21540',
          'adaptiveFormats': [
            {
              'itag': 251,
              'mimeType': 'audio/webm; codecs="opus"',
              'bitrate': 145000,
              'contentLength': '$totalBytes',
              'url': '$base/probe_refuse?itag=251',
            },
            {
              'itag': 140,
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 129000,
              'contentLength': '$totalBytes',
              'url': '$base/probe_ok?itag=140',
            },
          ],
        },
      };

      final filtered = await YtMusicProvider.filterProbedAdaptiveFormats(
        rawPlayer,
        (url) => YtMusicProvider.probeRangeHead1KiB(
          url,
          userAgent: iosProducerUa,
        ),
      );
      expect(filtered, isNotNull);
      expect(probeHits, 2);
      expect(cookieLeaks, 0);

      final chosen = pickStreamFormat(
        filtered!,
        StreamQuality.high,
        userAgent: iosProducerUa,
      );
      expect(chosen, isNotNull);
      expect(chosen!.itag, 140);
      expect(chosen.userAgent, iosProducerUa);

      // Bila seluruh URL gagal probe, kembalikan null agar resolver pindah klien.
      final allDead = await YtMusicProvider.filterProbedAdaptiveFormats(
        {
          'streamingData': {
            'adaptiveFormats': [
              {
                'itag': 251,
                'mimeType': 'audio/webm',
                'bitrate': 145000,
                'url': '$base/probe_refuse?itag=251',
              },
            ],
          },
        },
        (url) => YtMusicProvider.probeRangeHead1KiB(
          url,
          userAgent: iosProducerUa,
        ),
      );
      expect(allDead, isNull);
    });

    test('ResolvingAudioSource default memakai header HTTP Range terbatas (512 KiB) + UA pasangan', () async {
      headerRangeHits = 0;
      queryRangeLeaks = 0;
      cookieLeaks = 0;
      const track = Track(
        key: TrackKey('ytmusic', '3EszkD0Wwp8'),
        title: 'COLORCODE Sway',
        artistNames: 'COLORCODE',
        playableRef: '3EszkD0Wwp8',
      );
      final src = ResolvingAudioSource(
        track,
        () async => StreamInfo(
          url: 'http://127.0.0.1:${mediaServer.port}/videoplayback?itag=140&clen=$totalBytes',
          mimeType: 'audio/mp4',
          itag: 140,
          contentLength: totalBytes,
          userAgent: iosProducerUa,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
      );

      final r0 = await src.request(0, null);
      expect(r0.offset, 0);
      expect(r0.sourceLength, totalBytes);
      expect(r0.contentLength, ResolvingAudioSource.maxChunkBytes);
      await r0.stream.drain<void>();

      // Melewati 1 MiB (persis start=1049283 dari log HP)
      final rMid = await src.request(1049283, null);
      expect(rMid.offset, 1049283);
      expect(rMid.contentLength, ResolvingAudioSource.maxChunkBytes);
      await rMid.stream.drain<void>();

      // Sampai EOF
      final rEnd = await src.request(totalBytes - 2048, null);
      expect(rEnd.offset, totalBytes - 2048);
      expect(rEnd.contentLength, 2048);
      await rEnd.stream.drain<void>();

      expect(headerRangeHits, 3);
      expect(queryRangeLeaks, 0);
      expect(cookieLeaks, 0);
      expect(src.fallbackActive, isFalse);
    });
  });

  group('Formasi Bangku : Play >1 Menit, Seek >1 Menit (Tunggu 5 dtk), Lagu Berikutnya Jalan', () {
    test(
      'Kasus 1 (crossfade): play awal -> seek 1:01 tunggu 5 dtk jalan -> selesai -> lagu berikutnya jalan',
      () => runFullPlaySeek5sAndNext(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): play awal -> seek 1:01 tunggu 5 dtk jalan -> selesai -> lagu berikutnya jalan',
      () => runFullPlaySeek5sAndNext(xf: false, prefix: 'gp_'),
    );
  });
}
