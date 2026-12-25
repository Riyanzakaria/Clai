import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/ytmusic/innertube.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// Uji matematika rentang ResolvingAudioSource (v4.1) terhadap kontrak proxy
/// just_audio 0.10.6 (_proxyHandlerForSource): bila ExoPlayer mengirim Range dan
/// offset != null, proxy menghitung offset + contentLength! - 1 — contentLength
/// null = handler runtuh = "(0) Source error". Rencana di sini harus selalu aman.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
    const MethodChannel('com.ryanheise.audio_session'),
    (call) async => null,
  );
  group('parseContentRange', () {
    test('bentuk standar terurai penuh', () {
      final cr = parseContentRange('bytes 0-1023/4300517');
      expect(cr, isNotNull);
      expect(cr!.start, 0);
      expect(cr.end, 1023);
      expect(cr.total, 4300517);
    });
    test('total bintang = null, sampah = null', () {
      expect(parseContentRange('bytes 10-19/*')!.total, isNull);
      expect(parseContentRange('ngawur'), isNull);
      expect(parseContentRange(null), isNull);
    });
  });

  group('fetchWindow — selalu terbatas (penolakan 403 googlevideo)', () {
    test('permintaan terbuka (end null) dibatasi satu chunk', () {
      final w = fetchWindow(0, null);
      expect(w.start, 0);
      expect(w.endInclusive, ResolvingAudioSource.maxChunkBytes - 1);
    });
    test('end jauh dipotong ke satu chunk dari start', () {
      final w = fetchWindow(5000, 5000 + 10 * ResolvingAudioSource.maxChunkBytes);
      expect(w.endInclusive - w.start + 1, ResolvingAudioSource.maxChunkBytes);
    });
    test('end di dalam chunk dipertahankan (eksklusif → inklusif)', () {
      final w = fetchWindow(100, 350);
      expect(w.endInclusive, 349);
    });
    test('total diketahui menambatkan end', () {
      final w = fetchWindow(4000, null, knownTotal: 4300);
      expect(w.endInclusive, 4299);
    });
  });

  group('planResponse 206', () {
    test('Content-Range lengkap: offset/panjang persis dari header', () {
      final p = planResponse(rangeRequested: true, reqStart: 0, statusCode: 206,
          fetchedContentLength: 1024, contentRange: 'bytes 0-1023/4300517', knownSourceLength: null);
      expect(p.offset, 0);
      expect(p.contentLength, 1024);
      expect(p.sourceLength, 4300517);
      expect(p.skipBytes, 0);
    });
    test('tanpa Content-Range: sourceLength = offset + panjang terambil', () {
      final p = planResponse(rangeRequested: true, reqStart: 2000, statusCode: 206,
          fetchedContentLength: 500, contentRange: null, knownSourceLength: null);
      expect(p.offset, 2000);
      expect(p.contentLength, 500);
      expect(p.sourceLength, 2500);
    });
    test('chunked (cl -1) dengan Content-Range: panjang dari selisih header', () {
      final p = planResponse(rangeRequested: true, reqStart: 100, statusCode: 206,
          fetchedContentLength: -1, contentRange: 'bytes 100-1123/9000', knownSourceLength: null);
      expect(p.offset, 100);
      expect(p.contentLength, 1024);
      expect(p.sourceLength, 9000);
    });
    test('chunked tanpa header & range diminta: offset WAJIB null (anti ledakan proxy)', () {
      final p = planResponse(rangeRequested: true, reqStart: 0, statusCode: 206,
          fetchedContentLength: -1, contentRange: null, knownSourceLength: null);
      expect(p.contentLength, isNull);
      expect(p.offset, isNull);
      expect(p.rangeRequestsSupported, isFalse);
    });
    test('konsisten antar panggilan berturutan (total diingat)', () {
      final p1 = planResponse(rangeRequested: true, reqStart: 0, statusCode: 206,
          fetchedContentLength: 1048576, contentRange: 'bytes 0-1048575/4300517', knownSourceLength: null);
      final p2 = planResponse(rangeRequested: true, reqStart: 1048576, statusCode: 206,
          fetchedContentLength: -1, contentRange: null, knownSourceLength: p1.sourceLength);
      expect(p2.sourceLength, 4300517);
      expect(p2.contentLength, 4300517 - 1048576);
    });
  });

  group('planResponse 200 (Range diabaikan server)', () {
    test('dari awal: offset 0, panjang penuh', () {
      final p = planResponse(rangeRequested: true, reqStart: 0, statusCode: 200,
          fetchedContentLength: 4000, contentRange: null, knownSourceLength: null);
      expect(p.offset, 0);
      expect(p.contentLength, 4000);
      expect(p.sourceLength, 4000);
      expect(p.skipBytes, 0);
    });
    test('start>0 & panjang diketahui: byte dilewati, offset = posisi diminta', () {
      final p = planResponse(rangeRequested: true, reqStart: 1500, statusCode: 200,
          fetchedContentLength: 4000, contentRange: null, knownSourceLength: null);
      expect(p.skipBytes, 1500);
      expect(p.offset, 1500);
      expect(p.contentLength, 2500);
      expect(p.sourceLength, 4000);
    });
    test('start>0 & panjang tak diketahui: offset null, tanpa lewati (cabang 200 aman)', () {
      final p = planResponse(rangeRequested: true, reqStart: 1500, statusCode: 200,
          fetchedContentLength: -1, contentRange: null, knownSourceLength: null);
      expect(p.offset, isNull);
      expect(p.skipBytes, 0);
      expect(p.rangeRequestsSupported, isFalse);
    });
    test('start di luar berkas: aliran kosong yang jujur', () {
      final p = planResponse(rangeRequested: true, reqStart: 9999, statusCode: 200,
          fetchedContentLength: 4000, contentRange: null, knownSourceLength: null);
      expect(p.contentLength, 0);
    });
  });

  group('skipBytes', () {
    test('melewati lintas potongan', () async {
      final out = await skipBytes(Stream.fromIterable([[1, 2, 3], [4, 5, 6], [7]]), 4).toList();
      expect(out.expand((e) => e).toList(), [5, 6, 7]);
    });
    test('melewati lebih dari isi = kosong', () async {
      final out = await skipBytes(Stream.fromIterable([[1, 2]]), 99).toList();
      expect(out.expand((e) => e).toList(), isEmpty);
    });
    test('nol = apa adanya', () async {
      final out = await skipBytes(Stream.fromIterable([[9, 9]]), 0).toList();
      expect(out.expand((e) => e).toList(), [9, 9]);
    });
  });

  group('ResolvingAudioSource dengan fetcher palsu', () {
    const track = Track(key: TrackKey('ytmusic', 'x'), title: 'Uji', artistNames: 'A', playableRef: 'x');
    StreamInfo info(String url) => StreamInfo(url: url, mimeType: 'audio/webm', expiresAt: DateTime.now().add(const Duration(hours: 1)));

    test('permintaan pertama selalu TERBATAS (tidak pernah open-ended)', () async {
      int? seenEnd;
      final src = ResolvingAudioSource(track, () async => info('https://contoh/a'),
          fetcher: (uri, {required start, required endInclusive}) async {
        seenEnd = endInclusive;
        return FetchedBytes(statusCode: 206, contentLength: endInclusive - start + 1,
            contentRange: 'bytes $start-$endInclusive/5000000',
            body: Stream.value(List.filled(endInclusive - start + 1, 7)));
      });
      final r = await src.request(0, null); // pola ExoPlayer: terbuka
      expect(seenEnd, ResolvingAudioSource.maxChunkBytes - 1);
      expect(r.contentLength, ResolvingAudioSource.maxChunkBytes);
      expect(r.sourceLength, 5000000);
      expect(r.offset, 0);
    });

    test('403 pada URL utama → coba-ulang dulu, lalu beralih ke cadangan muxed & lengket', () async {
      final hits = <String>[];
      final src = ResolvingAudioSource(track, () async => info('https://contoh/adaptif'),
          resolveFallback: () async => info('https://contoh/muxed'),
          fetcher: (uri, {required start, required endInclusive}) async {
            hits.add(uri.host + uri.path);
            if (uri.path.contains('adaptif')) {
              return FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty());
            }
            return FetchedBytes(statusCode: 206, contentLength: 10,
                contentRange: 'bytes $start-${start + 9}/100', body: Stream.value(List.filled(10, 3)));
          })
        // Tahap 3: coba-ulang sebelum vonis adalah perilaku baku kini
        // (dulu tes ini menegaskan "sekali coba" — digantikan instruksi
        // penanganan error 2026-11-08: 403 pertama bukan kematian).
        ..retryDelays = [Duration.zero, Duration.zero];
      final r1 = await src.request(0, null);
      expect(r1.contentLength, 10);
      expect(src.fallbackActive, isTrue);
      final r2 = await src.request(10, 20);
      expect(r2.contentLength, 10);
      // adaptif dicoba 1+2 coba-ulang pada jendela pertama; sesudahnya lengket ke muxed
      expect(hits.where((h) => h.contains('adaptif')).length, 3);
      expect(hits.where((h) => h.contains('muxed')).length, 2);
    });

    test('403 tanpa cadangan → galat jujur berisi status', () async {
      final src = ResolvingAudioSource(track, () async => info('https://contoh/adaptif'),
          fetcher: (uri, {required start, required endInclusive}) async =>
              FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty()));
      expect(() => src.request(0, null), throwsA(predicate((e) => e.toString().contains('403'))));
    });

    test('sudah menyajikan byte utama → request(0, null) berikutnya yang 403 pun TIDAK beralih ke cadangan', () async {
      var fallbackCalls = 0;
      var allowPrimary = true;
      final src = ResolvingAudioSource(
        track,
        () async => info('https://contoh/adaptif'),
        resolveFallback: () async {
          fallbackCalls++;
          return info('https://contoh/muxed');
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path.contains('adaptif') && allowPrimary) {
            return FetchedBytes(
              statusCode: 206,
              contentLength: 10,
              contentRange: 'bytes $start-${start + 9}/100',
              body: Stream.value(List.filled(10, 0xAA)),
            );
          }
          return FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty());
        },
      )..retryDelays = [Duration.zero, Duration.zero];
      await src.request(0, null);
      expect(src.hasServedPrimaryBytes, isTrue);
      allowPrimary = false;
      await expectLater(src.request(0, null), throwsException);
      expect(src.fallbackActive, isFalse);
      expect(fallbackCalls, 0);
    });

    test('cadangan muxed aktif → permintaan terbuka (end null) tidak dipotong 1 MiB, permintaan terbatas tetap terbatas', () async {
      final seenEnds = <int?>[];
      final src = ResolvingAudioSource(
        track,
        () async => info('https://contoh/adaptif'),
        resolveFallback: () async => info('https://contoh/muxed'),
        fetcher: (uri, {required start, required endInclusive}) async =>
            FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty()),
        openFetcher: (uri, {required start, required endInclusive}) async {
          seenEnds.add(endInclusive);
          final len = endInclusive == null ? 1500000 : (endInclusive - start + 1);
          return FetchedBytes(
            statusCode: endInclusive == null && start == 0 ? 200 : 206,
            contentLength: len,
            contentRange: endInclusive == null && start == 0
                ? null
                : 'bytes $start-${start + len - 1}/2500000',
            body: Stream.value(List.filled(len, 0xBB)),
          );
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      final rOpen = await src.request(0, null);
      expect(src.fallbackActive, isTrue);
      expect(seenEnds.last, isNull);
      expect(rOpen.contentLength, 1500000);

      final rBounded = await src.request(100, 350);
      expect(seenEnds.last, 349);
      expect(rBounded.contentLength, 250);

      final rSeekOpen = await src.request(500000, null);
      expect(seenEnds.last, isNull);
      expect(rSeekOpen.contentLength, 1500000);
    });
  });

  group('Proksi nyata just_audio + ResolvingAudioSource (pola byte terukur)', () {
    test('0xAA di byte 0 + 403 di offset seek → proksi 500, nol byte 0xBB terselip; fallback byte 0 mengucur >1 MiB 0xBB', () async {
      const total = 1400000; // > 1 MiB
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (req.uri.path == '/adaptif') {
          final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          final start = m == null ? 0 : int.parse(m.group(1)!);
          if (start > 0) {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          final endStr = m?.group(2);
          final end = (endStr == null || endStr.isEmpty) ? total - 1 : int.parse(endStr);
          final cappedEnd = end >= total ? total - 1 : end;
          final len = cappedEnd - start + 1;
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$cappedEnd/$total');
          req.response.contentLength = len;
          req.response.add(List.filled(len, 0xAA));
          await req.response.close();
          return;
        }
        // /muxed: layani GET penuh (tanpa Range) & open Range bytes=<start>-
        if (range == null) {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = total;
          req.response.add(List.filled(total, 0xBB));
          await req.response.close();
          return;
        }
        final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
        final start = int.parse(m.group(1)!);
        final endStr = m.group(2);
        final end = (endStr == null || endStr.isEmpty) ? total - 1 : int.parse(endStr);
        final cappedEnd = end >= total ? total - 1 : end;
        final len = cappedEnd - start + 1;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$cappedEnd/$total');
        req.response.contentLength = len;
        req.response.add(List.filled(len, 0xBB));
        await req.response.close();
      });

      final origPlatform = JustAudioPlatform.instance;
      final fake = _ProxyCapturePlatform();
      JustAudioPlatform.instance = fake;
      HttpOverrides.global = null;
      final player = AudioPlayer(useProxyForRequestHeaders: false);
      final client = HttpClient();
      try {
        const tr = Track(key: TrackKey('ytmusic', 'p'), title: 'Proksi', artistNames: 'A', playableRef: 'p');
        StreamInfo sInfo(String path, int itag) => StreamInfo(
              url: 'http://127.0.0.1:${server.port}$path',
              mimeType: 'audio/mp4',
              itag: itag,
              expiresAt: DateTime.now().add(const Duration(hours: 1)),
            );

        // Kasus 1: adaptif sukses di byte 0 (0xAA), lalu seek di rentang tengah ditolak 403 -> proksi 500, nol 0xBB.
        final src1 = ResolvingAudioSource(
          tr,
          () async => sInfo('/adaptif', 251),
          resolveFallback: () async => sInfo('/muxed', 18),
        )..retryDelays = [Duration.zero, Duration.zero];
        await player.setAudioSource(src1, preload: true);
        final proxyUri1 = Uri.parse(fake.lastLoadedUri!);

        final r0 = await _httpGetRange(client, proxyUri1, 'bytes=0-');
        expect(r0.status, HttpStatus.partialContent);
        expect(r0.bytes.length, ResolvingAudioSource.maxChunkBytes);
        expect(r0.bytes.every((b) => b == 0xAA), isTrue);

        final rSeek = await _httpGetRange(client, proxyUri1, 'bytes=${ResolvingAudioSource.maxChunkBytes}-');
        expect(rSeek.status, HttpStatus.internalServerError);
        expect(rSeek.bytes.where((b) => b == 0xBB), isEmpty);
      } finally {
        client.close(force: true);
        await player.dispose();
        JustAudioPlatform.instance = origPlatform;
        await server.close(force: true);
      }
    });

    test('proksi nyata just_audio: adaptif 403 di byte 0 → fallback muxed mengalir utuh > 1 MiB (0xBB)', () async {
      const total = 1400000;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path == '/adaptif') {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range == null) {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = total;
          req.response.add(List.filled(total, 0xBB));
          await req.response.close();
          return;
        }
        final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
        final start = int.parse(m.group(1)!);
        final endStr = m.group(2);
        final end = (endStr == null || endStr.isEmpty) ? total - 1 : int.parse(endStr);
        final cappedEnd = end >= total ? total - 1 : end;
        final len = cappedEnd - start + 1;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$cappedEnd/$total');
        req.response.contentLength = len;
        req.response.add(List.filled(len, 0xBB));
        await req.response.close();
      });

      final origPlatform = JustAudioPlatform.instance;
      final fake = _ProxyCapturePlatform();
      JustAudioPlatform.instance = fake;
      HttpOverrides.global = null;
      final player = AudioPlayer(useProxyForRequestHeaders: false);
      final client = HttpClient();
      try {
        const tr = Track(key: TrackKey('ytmusic', 'm'), title: 'Mux', artistNames: 'A', playableRef: 'm');
        StreamInfo sInfo(String path, int itag) => StreamInfo(
              url: 'http://127.0.0.1:${server.port}$path',
              mimeType: 'audio/mp4',
              itag: itag,
              expiresAt: DateTime.now().add(const Duration(hours: 1)),
            );
        final src = ResolvingAudioSource(
          tr,
          () async => sInfo('/adaptif', 251),
          resolveFallback: () async => sInfo('/muxed', 18),
        )..retryDelays = [Duration.zero, Duration.zero];
        await player.setAudioSource(src, preload: true);
        final proxyUri = Uri.parse(fake.lastLoadedUri!);

        final r0 = await _httpGetRange(client, proxyUri, 'bytes=0-');
        expect(src.fallbackActive, isTrue);
        expect(r0.status, HttpStatus.partialContent);
        expect(r0.bytes.length, total); // > 1 MiB, tidak terpotong ke 1 MiB
        expect(r0.bytes.every((b) => b == 0xBB), isTrue);
      } finally {
        client.close(force: true);
        await player.dispose();
        JustAudioPlatform.instance = origPlatform;
        await server.close(force: true);
      }
    });
  });

  test('pickMuxedFallbackFormat: itag 18 dari fixture player ANDROID', () {
    final res = jsonDecode(File('test/fixtures/player_android.json').readAsStringSync()) as Map<String, dynamic>;
    final fb = pickMuxedFallbackFormat(res);
    expect(fb, isNotNull);
    expect(fb!.mimeType, 'video/mp4');
    expect(fb.url, startsWith('https://'));
  });

  test('enforceChunkInactivityTimeout: memutus aliran macet setelah chunk awal', () async {
    final ctl = StreamController<List<int>>();
    final guarded = enforceChunkInactivityTimeout(
      ctl.stream,
      timeout: const Duration(milliseconds: 60),
    );
    ctl.add([1, 2, 3]);
    final chunks = <List<int>>[];
    Object? err;
    final done = Completer<void>();
    guarded.listen(
      chunks.add,
      onError: (Object e) => err = e,
      onDone: done.complete,
    );
    await done.future.timeout(const Duration(seconds: 2));
    expect(chunks, [
      [1, 2, 3],
    ]);
    expect(err, isA<TimeoutException>());
    await ctl.close();
  });

  group(': maxChunkBytes 512 KiB & penyegaran URL itag sama pada reqStart > 0', () {
    const track = Track(
      key: TrackKey('ytmusic', 'p1'),
      title: 'Uji ',
      artistNames: 'Artis',
      playableRef: 'p1',
    );
    StreamInfo mkInfo(String url, {int? itag = 251, String mime = 'audio/mp4', int? len = 2000000}) =>
        StreamInfo(
          url: url,
          mimeType: mime,
          itag: itag,
          contentLength: len,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        );

    test('maxChunkBytes selaras SegmentedFetcher = 512 KiB', () {
      expect(ResolvingAudioSource.maxChunkBytes, 512 * 1024);
    });

    test('403 pada reqStart > 0 → refreshPrimary itag sama sembuh 206 tanpa fallback muxed', () async {
      var refreshCalls = 0;
      var refreshedEvents = 0;
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/gen1'),
        refreshPrimary: () async {
          refreshCalls++;
          return mkInfo('https://contoh/gen2');
        },
        resolveFallback: () async => mkInfo('https://contoh/muxed', itag: 18),
        onPrimaryRefreshed: (fresh, reqStart, statusCode) {
          refreshedEvents++;
          expect(fresh.url, 'https://contoh/gen2');
          expect(reqStart, ResolvingAudioSource.maxChunkBytes);
          expect(statusCode, 403);
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path == '/gen1' && start > 0) {
            return FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty());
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

      final r0 = await src.request(0, null);
      expect(r0.contentLength, ResolvingAudioSource.maxChunkBytes);

      final r1 = await src.request(ResolvingAudioSource.maxChunkBytes, null);
      expect(r1.offset, ResolvingAudioSource.maxChunkBytes);
      expect(r1.contentLength, ResolvingAudioSource.maxChunkBytes);
      expect(refreshCalls, 1);
      expect(refreshedEvents, 1);
      expect(src.fallbackActive, isFalse);
    });

    test('410 Gone pada reqStart > 0 → langsung refreshPrimary itag sama dan sembuh 206', () async {
      var gen1MidHits = 0;
      var refreshCalls = 0;
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/gen1'),
        refreshPrimary: () async {
          refreshCalls++;
          return mkInfo('https://contoh/gen2');
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path == '/gen1' && start > 0) {
            gen1MidHits++;
            return FetchedBytes(statusCode: 410, contentLength: 0, body: const Stream.empty());
          }
          final len = endInclusive - start + 1;
          return FetchedBytes(
            statusCode: 206,
            contentLength: len,
            contentRange: 'bytes $start-$endInclusive/2000000',
            body: Stream.value(List.filled(len, 0xAA)),
          );
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      await src.request(0, null);
      final r1 = await src.request(ResolvingAudioSource.maxChunkBytes, null);
      expect(r1.offset, ResolvingAudioSource.maxChunkBytes);
      expect(gen1MidHits, 1); // 410 tidak buang retryDelays pada URL mati
      expect(refreshCalls, 1);
    });

    test('refreshPrimary dengan itag berbeda atau contentLength tak cocok ditolak demi keamanan kontainer', () async {
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/gen1', itag: 251, len: 2000000),
        refreshPrimary: () async => mkInfo('https://contoh/gen2', itag: 140, len: 2000000),
        fetcher: (uri, {required start, required endInclusive}) async {
          if (start > 0) {
            return FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty());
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
      await expectLater(
        src.request(ResolvingAudioSource.maxChunkBytes, null),
        throwsException,
      );
      expect(src.fallbackActive, isFalse);
    });

    test('aturan perolehan: URL segar yang tetap 403 tidak memicu loop penyegaran', () async {
      var refreshCalls = 0;
      final src = ResolvingAudioSource(
        track,
        () async => mkInfo('https://contoh/gen1'),
        refreshPrimary: () async {
          refreshCalls++;
          return mkInfo('https://contoh/gen${refreshCalls + 1}');
        },
        fetcher: (uri, {required start, required endInclusive}) async {
          if (start > 0) {
            return FetchedBytes(statusCode: 403, contentLength: 0, body: const Stream.empty());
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
      await expectLater(
        src.request(ResolvingAudioSource.maxChunkBytes, null),
        throwsException,
      );
      await expectLater(
        src.request(ResolvingAudioSource.maxChunkBytes, null),
        throwsException,
      );
      expect(refreshCalls, 1);
    });
  });
}

Future<({int status, List<int> bytes})> _httpGetRange(
    HttpClient client, Uri uri, String range) async {
  final req = await client.getUrl(uri);
  req.headers.set(HttpHeaders.rangeHeader, range);
  final res = await req.close();
  final body = await res.expand((c) => c).toList();
  return (status: res.statusCode, bytes: body);
}

class _ProxyCapturePlatform extends JustAudioPlatform {
  String? lastLoadedUri;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _ProxyCapturePlayer(request.id, (uri) => lastLoadedUri = uri);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
          DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _ProxyCapturePlayer extends AudioPlayerPlatform {
  _ProxyCapturePlayer(super.id, this.onUri);
  final void Function(String uri) onUri;
  final _ev = StreamController<PlaybackEventMessage>.broadcast();
  final _data = StreamController<PlayerDataMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _ev.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _data.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    AudioSourceMessage msg = request.audioSourceMessage;
    while (msg is ConcatenatingAudioSourceMessage && msg.children.isNotEmpty) {
      msg = msg.children.first;
    }
    if (msg is UriAudioSourceMessage) onUri(msg.uri);
    _ev.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: const Duration(seconds: 30),
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
    ));
    return LoadResponse(duration: const Duration(seconds: 30));
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();
  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) async =>
          SetAutomaticallyWaitsToMinimizeStallingResponse();
  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) async =>
          SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();
  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) async =>
      SetPreferredPeakBitRateResponse();
  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) async =>
      SetAllowsExternalPlaybackResponse();
  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _ev.close();
    await _data.close();
    return DisposeResponse();
  }
}
