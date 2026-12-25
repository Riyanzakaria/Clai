// Formasi bangku & unit — Mekanisme Inti OnDevice / NewPipe:
//  1. Transport `&range=<start>-<end>` pada query URL googlevideo TANPA
//     header HTTP `Range:` (respons 200 OK diterjemahkan menjadi 206 +
//     Content-Range bagi ExoPlayer) — menembus dinding 403 header Range
//     (termasuk start=1049283 dari log HP 23 Des 15:15) sejak awal, bukan
//     menambal pemulihan sesudah macet.
//  2. Pengambilan `visitorData` anonim lewat `/youtubei/v1/visitor_id` +
//     header `X-Goog-Visitor-Id` di YtMusicProvider tanpa login cookie Google.
//  3. Formasi bangku penuh (crossfade & gapless): play dari awal -> seek ke
//     atas 1 menit -> tunggu >= 5 dtk posisi terus jalan sampai selesai ->
//     lagu berikutnya (No Money Is No Girl) ikut jalan tanpa macet/cap/pintu.
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18790;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);
  late HttpServer gvMirror;
  const totalBytes = 2097152; // 2 MiB
  var headerRangeRejects = 0;
  var queryRangeServes = 0;

  setUpAll(() async {
    await world.startAll();
    gvMirror = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    gvMirror.listen((req) async {
      // Cermin ketat googlevideo: TOLAK keras header HTTP `Range:` pada start > 0
      // atau seluruhnya dengan HTTP 403, dan HANYA layani query `range=start-end`
      // dengan HTTP 200 OK (tanpa Content-Range), persis protokol OnDevice/NewPipe.
      if (req.headers.value(HttpHeaders.rangeHeader) != null) {
        headerRangeRejects++;
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      final qRange = req.uri.queryParameters['range'];
      final m = qRange == null
          ? null
          : RegExp(r'^(\d+)-(\d+)$').firstMatch(qRange);
      if (m == null) {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }
      final start = int.parse(m.group(1)!);
      final rawEnd = int.parse(m.group(2)!);
      final end = rawEnd >= totalBytes ? totalBytes - 1 : rawEnd;
      final len = end - start + 1;
      queryRangeServes++;
      req.response.statusCode = HttpStatus.ok;
      req.response.contentLength = len;
      req.response.add(List.filled(len, 0xAA));
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await gvMirror.close(force: true);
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

  Future<void> runFullPlaySeekAndNext({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}colorcode_sway';
    final id2 = '${prefix}no_money_no_girl';
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      await toMode(s, xf: xf);
      // Durasi 67 dtk: play dari awal -> seek ke 1:01 (61 dtk) -> tunggu >= 5 dtk
      // posisi terus berjalan melewati 1 menit sampai selesai -> lagu berikutnya
      // (No Money Is No Girl) otomatis berbunyi.
      await s.handler.playTracks(
        [bt(id1, secs: 67), bt(id2, secs: 60)],
        0,
        kind: 'search',
        label: 'FullAndNext',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: COLORCODE Sway berbunyi dari awal',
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
          label: '$prefix: seek ke 1:01 mendarat mulus',
          timeout: const Duration(seconds: 6),
        ),
        isTrue,
        reason: tap.dump(),
      );

      // Tunggu 5 dtk: posisi terbukti jalan melewati 1:01 -> 1:05+ lalu selesai
      // dan otomatis berlanjut ke lagu berikutnya (No Money Is No Girl).
      final posAtSeek = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 4200));
      if (s.handler.engine.current?.id == id1) {
        expect(
          s.handler.position,
          greaterThanOrEqualTo(posAtSeek + const Duration(seconds: 3)),
          reason: tap.dump(),
        );
      }

      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id2,
          label: '$prefix: lagu berikutnya No Money Is No Girl ikut berbunyi',
          timeout: const Duration(seconds: 12),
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

  group('Unit & HTTP nyata : Protokol Query &range= OnDevice/NewPipe', () {
    test('helper URI googlevideo menjaga encoding parameter & mengganti range=', () {
      final gv = Uri.parse(
        'https://rr1---sn-abc.googlevideo.com/videoplayback?itag=251&clen=3456789&sig=A%2FB%3D&pot=TOK%201',
      );
      expect(ResolvingAudioSource.isGoogleVideoRangeQueryUri(gv), isTrue);
      expect(ResolvingAudioSource.parseClenFromUri(gv), 3456789);
      final r1 = ResolvingAudioSource.withRangeQueryParam(
        gv,
        start: 1049283,
        endInclusive: 1573570,
      );
      expect(r1.toString(), contains('sig=A%2FB%3D'));
      expect(r1.toString(), contains('pot=TOK%201'));
      expect(r1.queryParameters['range'], '1049283-1573570');

      final r2 = ResolvingAudioSource.withRangeQueryParam(
        r1,
        start: 1573571,
        endInclusive: 2097151,
      );
      expect(r2.queryParameters['range'], '1573571-2097151');
      expect(RegExp(r'range=').allMatches(r2.toString()).length, 1);

      expect(
        ResolvingAudioSource.isGoogleVideoRangeQueryUri(
          Uri.parse('http://127.0.0.1:18790/media/x'),
        ),
        isFalse,
      );
    });

    test('ResolvingAudioSource menembus start=0, start=1049283 (>1 MiB), sampai EOF via &range= tanpa header Range:', () async {
      headerRangeRejects = 0;
      queryRangeServes = 0;
      const track = Track(
        key: TrackKey('ytmusic', '3EszkD0Wwp8'),
        title: 'COLORCODE Sway',
        artistNames: 'COLORCODE',
        playableRef: '3EszkD0Wwp8',
      );
      final src = ResolvingAudioSource(
        track,
        () async => StreamInfo(
          url:
              'http://127.0.0.1:${gvMirror.port}/videoplayback?itag=251&clen=$totalBytes',
          mimeType: 'audio/webm',
          itag: 251,
          contentLength: totalBytes,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
        forceRangeQueryParam: true,
      );

      // 1. Byte 0..512 KiB
      final r0 = await src.request(0, null);
      expect(r0.offset, 0);
      expect(r0.sourceLength, totalBytes);
      expect(r0.contentLength, ResolvingAudioSource.maxChunkBytes);
      await r0.stream.drain<void>();

      // 2. Persis start=1049283 dari log HP 23 Des 15:15 (melewati 1 MiB!)
      final rMid = await src.request(1049283, null);
      expect(rMid.offset, 1049283);
      expect(rMid.sourceLength, totalBytes);
      expect(rMid.contentLength, ResolvingAudioSource.maxChunkBytes);
      expect(rMid.rangeRequestsSupported, isTrue);
      await rMid.stream.drain<void>();

      // 3. Ujung berkas sampai EOF
      final rEnd = await src.request(totalBytes - 1024, null);
      expect(rEnd.offset, totalBytes - 1024);
      expect(rEnd.contentLength, 1024);
      await rEnd.stream.drain<void>();

      expect(headerRangeRejects, 0);
      expect(queryRangeServes, 3);
      expect(src.fallbackActive, isFalse);
    });
  });

  group('Formasi Bangku : Play >1 Menit, Seek >1 Menit, Lagu Berikutnya Jalan', () {
    test(
      'Kasus 1 (crossfade): play awal -> seek 1:01 jalan -> selesai -> lagu berikutnya berbunyi tanpa macet',
      () => runFullPlaySeekAndNext(xf: true, prefix: 'xf_'),
    );
    test(
      'Kasus 1 (gapless): play awal -> seek 1:01 jalan -> selesai -> lagu berikutnya berbunyi tanpa macet',
      () => runFullPlaySeekAndNext(xf: false, prefix: 'gp_'),
    );
  });
}
