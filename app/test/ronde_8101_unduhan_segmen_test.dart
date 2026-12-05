// Ronde 8101 — tes pengunci unduhan per segmen Range.
//
// Mesin segmen (SegmentedFetcher) diuji langsung terhadap server
// HTTP lokal sungguhan (preseden f2_batch21_ocr_model_test):
// rakitan byte-persis, resume dari byte persis, jeda di tengah
// segmen, server pengabaian Range, anggaran ulang + resolusi
// segar, dan kegagalan permanen yang jujur. Tingkat layanan
// (DownloadService utuh) mengunci ujung-ke-ujung: selesai done
// dengan format tercatat, jatuh ke kandidat muxed, dan ukuran
// akhir tak cocok tetap corrupt.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/services/download_service.dart';

/// Pola byte deterministik: byte ke-i = (i * 31 + 7) % 256.
List<int> polaByte(int n) => List<int>.generate(n, (i) => (i * 31 + 7) % 256);

({int start, int end})? rangeDari(HttpRequest req) {
  final h = req.headers.value('range');
  if (h == null) return null;
  final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(h.trim());
  if (m == null) return null;
  return (start: int.parse(m.group(1)!), end: int.parse(m.group(2)!));
}

/// Penyaji Range baku: 206 + Content-Range jujur; tanpa Range → 200.
Future<void> sajikanRange(HttpRequest req, List<int> body) async {
  final resp = req.response;
  final r = rangeDari(req);
  if (r == null) {
    resp.statusCode = 200;
    resp.headers.contentLength = body.length;
    resp.add(body);
  } else {
    final end = r.end >= body.length ? body.length - 1 : r.end;
    final slice = body.sublist(r.start, end + 1);
    resp.statusCode = 206;
    resp.headers.set('content-range', 'bytes ${r.start}-$end/${body.length}');
    resp.headers.contentLength = slice.length;
    resp.add(slice);
  }
  await resp.close();
}

Future<HttpServer> mulaiServer(
    Future<void> Function(HttpRequest req) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) {
    unawaited(() async {
      try {
        await handler(req);
      } catch (_) {
        try {
          req.response.statusCode = 500;
          await req.response.close();
        } catch (_) {/* klien sudah pergi */}
      }
    }());
  });
  return server;
}

String urlServer(HttpServer s, String path) =>
    'http://127.0.0.1:${s.port}$path';

SegmentedFetcher fetcherUji({int seg = 1024}) => SegmentedFetcher(
      dio: Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 10),
      )),
      segmentSizeBytes: seg,
      retryDelays: const [Duration.zero, Duration.zero],
    );

StreamInfo infoUji(String url, {int? contentLength}) => StreamInfo(
      url: url,
      mimeType: 'audio/webm',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
      contentLength: contentLength,
      itag: 251,
      codec: 'opus',
      bitrate: 131000,
    );

void main() {
  group('SegmentedFetcher', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('seg8101');
    });
    tearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('rakitan multi-segmen byte-persis, total dari Content-Range',
        () async {
      final body = polaByte(10000);
      final starts = <int>[];
      final server = await mulaiServer((req) async {
        final r = rangeDari(req);
        if (r != null) starts.add(r.start);
        await sajikanRange(req, body);
      });
      addTearDown(() => server.close(force: true));
      final path = '${dir.path}/a.webm';
      final progres = <(int, int?)>[];
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/lagu')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (d, t) => progres.add((d, t)),
      );
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
      expect(progres.last, (body.length, body.length));
      // 10000 byte / 1024 = 10 jendela, mulai persis di batas segmen.
      expect(starts, [0, 1024, 2048, 3072, 4096, 5120, 6144, 7168, 8192, 9216]);
    });

    test('berkas lebih kecil dari satu segmen: satu permintaan', () async {
      final body = polaByte(300);
      var jumlah = 0;
      final server = await mulaiServer((req) async {
        jumlah++;
        await sajikanRange(req, body);
      });
      addTearDown(() => server.close(force: true));
      final path = '${dir.path}/kecil.webm';
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/kecil')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(hasil.size, 300);
      expect(jumlah, 1);
      expect(await File(path).readAsBytes(), body);
    });

    test('resume dari tengah segmen: permintaan pertama di byte persis',
        () async {
      final body = polaByte(6000);
      final starts = <int>[];
      final server = await mulaiServer((req) async {
        final r = rangeDari(req);
        if (r != null) starts.add(r.start);
        await sajikanRange(req, body);
      });
      addTearDown(() => server.close(force: true));
      final path = '${dir.path}/resume.webm';
      // Partial: 1500 byte pertama (di tengah segmen kedua 1024–2048).
      await File(path).writeAsBytes(body.sublist(0, 1500));
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/lagu')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 1500,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(starts.first, 1500);
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });

    test('jeda di tengah segmen: byte parsial persis, lanjut menuntaskan',
        () async {
      final body = polaByte(16384);
      final starts = <int>[];
      final gerbang = Completer<void>();
      var tahanSekali = true;
      final server = await mulaiServer((req) async {
        final r = rangeDari(req)!;
        starts.add(r.start);
        final end = r.end >= body.length ? body.length - 1 : r.end;
        final slice = body.sublist(r.start, end + 1);
        final resp = req.response;
        // Tanpa ini respons ditahan di buffer server sampai close —
        // 400 byte pertama tak pernah tiba di klien selagi tertahan.
        resp.bufferOutput = false;
        resp.statusCode = 206;
        resp.headers
            .set('content-range', 'bytes ${r.start}-$end/${body.length}');
        resp.headers.contentLength = slice.length;
        if (tahanSekali && r.start == 0) {
          tahanSekali = false;
          // Tulis 400 byte pertama segmen, lalu TAHAN koneksi
          // terbuka tanpa data lagi — jeda deterministik mendarat
          // di tengah segmen, bukan bergantung pada granularitas
          // potongan jaringan.
          resp.add(slice.sublist(0, 400));
          await resp.flush();
          await gerbang.future;
          await resp.close();
          return;
        }
        resp.add(slice);
        await resp.close();
      });
      addTearDown(() => server.close(force: true));
      final path = '${dir.path}/jeda.webm';
      final progres = <int>[];
      final token = CancelToken();
      final masaDepan = fetcherUji().fetch(
        info: infoUji(urlServer(server, '/tertahan')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 0,
        token: token,
        onProgress: (d, _) => progres.add(d),
      );
      // Hanya 400 byte yang pernah dikirim sebelum tertahan —
      // progres pasti berhenti tepat di 400.
      while (progres.isEmpty || progres.last != 400) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      token.cancel();
      await expectLater(masaDepan, throwsA(isA<DioException>()));
      gerbang.complete(); // lepaskan penangan server yang tertahan
      final panjangParsial = await File(path).length();
      // Berkas di disk == byte terlaporkan terakhir, di tengah segmen.
      expect(panjangParsial, 400);
      expect(progres.last, 400);
      // Lanjut dari byte persis itu (token BARU — token lama batal).
      starts.clear();
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/tertahan')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: panjangParsial,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(starts.first, panjangParsial);
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });

    test('server mengabaikan Range: gugur aliran-tunggal, tetap utuh',
        () async {
      final body = polaByte(5000);
      final server = await mulaiServer((req) async {
        final resp = req.response;
        resp.statusCode = 200;
        resp.headers.contentLength = body.length;
        resp.add(body);
        await resp.close();
      });
      addTearDown(() => server.close(force: true));
      // Dari nol.
      final p1 = '${dir.path}/polos1.webm';
      final h1 = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/polos')),
        refreshInfo: () async => null,
        path: p1,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(h1.size, body.length);
      expect(await File(p1).readAsBytes(), body);
      // Dari resume: berkas ditimpa dari nol, hasil tetap utuh.
      final p2 = '${dir.path}/polos2.webm';
      await File(p2).writeAsBytes(body.sublist(0, 2000));
      final h2 = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/polos')),
        refreshInfo: () async => null,
        path: p2,
        resumeFrom: 2000,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(h2.size, body.length);
      expect(await File(p2).readAsBytes(), body);
    });

    test('segmen gagal sesaat: ulang dari byte persis, tanpa refresh',
        () async {
      final body = polaByte(6000);
      // Server menjatuhkan dua permintaan pertama yang jendelanya
      // berada di segmen ketiga (2048–3072): hanya 300 byte ditulis
      // lalu koneksi ditutup dengan content-length penuh.
      var jatuhkan = 2;
      final jejak = <(int start, int terkirim)>[];
      final server = await mulaiServer((req) async {
        final r = rangeDari(req)!;
        final end = r.end >= body.length ? body.length - 1 : r.end;
        final slice = body.sublist(r.start, end + 1);
        final resp = req.response;
        resp.statusCode = 206;
        resp.headers
            .set('content-range', 'bytes ${r.start}-$end/${body.length}');
        resp.headers.contentLength = slice.length;
        if (r.start >= 2048 && r.start < 3072 && jatuhkan > 0) {
          jatuhkan--;
          resp.add(slice.sublist(0, 300));
          jejak.add((r.start, 300));
          await resp.close();
          return;
        }
        resp.add(slice);
        jejak.add((r.start, slice.length));
        await resp.close();
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/gagal-sesaat.webm';
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/rapuh')),
        refreshInfo: () async {
          refresh++;
          return null;
        },
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
      expect(refresh, 0);
      // Invarian byte-persis di jendela yang dijatuhkan: tepat 3
      // percobaan; percobaan pertama mulai di awal jendela; setiap
      // percobaan berikutnya mulai dari byte yang sudah tertulis
      // klien — tidak pernah melompati byte (badan parsial yang
      // gugur bersama galat transport boleh diminta ulang, dan di
      // tumpukan uji ini memang terbuang bersama galatnya).
      final diJendela =
          jejak.where((j) => j.$1 >= 2048 && j.$1 < 3072).toList();
      expect(diJendela.length, 3);
      expect(diJendela.first.$1, 2048);
      for (var i = 1; i < diJendela.length; i++) {
        final prev = diJendela[i - 1];
        final cur = diJendela[i];
        expect(cur.$1, greaterThanOrEqualTo(prev.$1));
        expect(cur.$1, lessThanOrEqualTo(prev.$1 + prev.$2));
      }
    });

    test('URL mati sesudah segmen pertama: resolusi segar tepat sekali',
        () async {
      final body = polaByte(6000);
      final server = await mulaiServer((req) async {
        if (req.uri.path == '/buruk') {
          final r = rangeDari(req)!;
          if (r.start > 0) {
            req.response.statusCode = 403;
            await req.response.close();
            return;
          }
        }
        await sajikanRange(req, body);
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/segar.webm';
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/buruk')),
        refreshInfo: () async {
          refresh++;
          return infoUji(urlServer(server, '/baik'));
        },
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(refresh, 1);
      expect(hasil.info.url, endsWith('/baik'));
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });

    test('gagal permanen: DioException, refresh tetap tepat sekali', () async {
      var permintaan = 0;
      final server = await mulaiServer((req) async {
        permintaan++;
        req.response.statusCode = 403;
        await req.response.close();
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/permanen.webm';
      await expectLater(
        fetcherUji().fetch(
          info: infoUji(urlServer(server, '/mati')),
          refreshInfo: () async {
            refresh++;
            return infoUji(urlServer(server, '/mati-juga'));
          },
          path: path,
          resumeFrom: 0,
          token: CancelToken(),
          onProgress: (_, __) {},
        ),
        throwsA(isA<DioException>()),
      );
      expect(refresh, 1);
      // Anggaran terbatas: 3 percobaan URL awal + 3 sesudah refresh.
      expect(permintaan, 6);
    });

    test('aliran menutup prematur terus-menerus: kandidat gugur jujur',
        () async {
      final body = polaByte(6000);
      final server = await mulaiServer((req) async {
        final r = rangeDari(req)!;
        final end = r.end >= body.length ? body.length - 1 : r.end;
        final slice = body.sublist(r.start, end + 1);
        final resp = req.response;
        resp.statusCode = 206;
        resp.headers
            .set('content-range', 'bytes ${r.start}-$end/${body.length}');
        resp.headers.contentLength = slice.length;
        // Selalu hanya separuh jendela, lalu tutup — kemajuan byte
        // TIDAK mereset anggaran kegagalan (RANCANG §5).
        resp.add(slice.sublist(0, slice.length ~/ 2));
        await resp.close();
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/prematur.webm';
      await expectLater(
        fetcherUji().fetch(
          info: infoUji(urlServer(server, '/putus')),
          refreshInfo: () async {
            refresh++;
            return infoUji(urlServer(server, '/putus'));
          },
          path: path,
          resumeFrom: 0,
          token: CancelToken(),
          onProgress: (_, __) {},
        ),
        throwsA(isA<DioException>()),
      );
      expect(refresh, 1);
    });

    test('total tak diketahui (Content-Range *): EOF dari segmen pendek',
        () async {
      final body = polaByte(2500);
      final server = await mulaiServer((req) async {
        final r = rangeDari(req)!;
        final end = r.end >= body.length ? body.length - 1 : r.end;
        final slice = body.sublist(r.start, end + 1);
        final resp = req.response;
        resp.statusCode = 206;
        resp.headers.set('content-range', 'bytes ${r.start}-$end/*');
        resp.headers.contentLength = slice.length;
        resp.add(slice);
        await resp.close();
      });
      addTearDown(() => server.close(force: true));
      final path = '${dir.path}/bintang.webm';
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/bintang')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });

    test('200 di tengah pengambilan: gugur jujur, berkas tidak korup',
        () async {
      final body = polaByte(6000);
      Future<void> handler(HttpRequest req) async {
        final r = rangeDari(req)!;
        if (r.start == 0) {
          await sajikanRange(req, body);
          return;
        }
        // Segmen lanjutan dijawab 200 berbadan utuh — tidak boleh
        // disambung di tengah berkas.
        final resp = req.response;
        resp.statusCode = 200;
        resp.headers.contentLength = body.length;
        resp.add(body);
        await resp.close();
      }

      final server = await mulaiServer(handler);
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/dua-ratus.webm';
      await expectLater(
        fetcherUji().fetch(
          info: infoUji(urlServer(server, '/aneh')),
          refreshInfo: () async {
            refresh++;
            return infoUji(urlServer(server, '/aneh-juga'));
          },
          path: path,
          resumeFrom: 0,
          token: CancelToken(),
          onProgress: (_, __) {},
        ),
        throwsA(isA<DioException>()),
      );
      expect(refresh, 1);
      // Hanya segmen pertama yang tertulis — nol byte sampah 200.
      expect(await File(path).length(), 1024);
      expect(await File(path).readAsBytes(), body.sublist(0, 1024));
    });
  });

  group('DownloadService — unduhan bersegmen ujung-ke-ujung', () {
    late Directory dir;
    late AppDb db;
    late _PenyediaUnduh provider;
    late DownloadService svc;
    HttpServer? server;

    final trek = Track(
      key: const TrackKey('ytmusic', 'dl8101'),
      title: 'Lagu Uji 8101',
      artistNames: 'Artis Uji',
      duration: const Duration(minutes: 3),
      playableRef: 'dl8101',
    );

    setUpAll(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('unduh8101');
      // Binding uji memasang HttpClient tiruan (semua permintaan
      // berbalas 400) — kembalikan klien sungguhan agar Dio menembak
      // server lokal tes apa adanya.
      HttpOverrides.global = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => dir.path,
      );
      db = AppDb();
      await db.openAt('${dir.path}/t.db');
      provider = _PenyediaUnduh();
      svc = DownloadService(db, provider);
    });

    tearDown(() async {
      await server?.close(force: true);
      server = null;
      await db.close();
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    Future<DownloadItemState> tungguStatus(
        Set<DownloadStatus> ingin) async {
      final sw = Stopwatch()..start();
      while (sw.elapsed < const Duration(seconds: 20)) {
        final item = svc.itemFor(trek.key);
        if (item != null && ingin.contains(item.status)) return item;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('status ${svc.itemFor(trek.key)?.status} tak mencapai $ingin');
    }

    test('selesai done: berkas utuh, checksum + format tercatat', () async {
      final body = polaByte(5000);
      server = await mulaiServer((req) => sajikanRange(req, body));
      provider.infoAdaptif = StreamInfo(
        url: urlServer(server!, '/adaptif'),
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        contentLength: body.length,
        itag: 251,
        codec: 'opus',
        bitrate: 131000,
      );
      await svc.download(trek, StreamQuality.normal);
      final item = await tungguStatus({DownloadStatus.done});
      final berkas = File(item.localPath!);
      expect(await berkas.readAsBytes(), body);
      expect(item.codec, 'opus');
      expect(item.formatBitrate, 131000);
      final row = await db.downloadItem(trek.key);
      expect(row?['status'], 'done');
      expect(row?['codec'], 'opus');
      expect(row?['format_bitrate'], 131000);
      expect(row?['checksum'], sha256.convert(body).toString());
      expect(svc.downloadedFormats.containsKey(trek.key), isTrue);
    });

    test('kandidat adaptif gugur permanen: muxed yang menang', () async {
      final body = polaByte(4500);
      server = await mulaiServer((req) async {
        if (req.uri.path == '/mati') {
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        await sajikanRange(req, body);
      });
      provider.infoAdaptif = StreamInfo(
        url: urlServer(server!, '/mati'),
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        itag: 251,
        codec: 'opus',
        bitrate: 131000,
      );
      provider.infoMuxed = StreamInfo(
        url: urlServer(server!, '/muxed'),
        mimeType: 'audio/mp4',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        contentLength: body.length,
        itag: 18,
        codec: 'aac',
        bitrate: 96000,
      );
      await svc.download(trek, StreamQuality.normal);
      final item = await tungguStatus({DownloadStatus.done});
      expect(item.localPath, endsWith('.m4a'));
      expect(await File(item.localPath!).readAsBytes(), body);
      expect(item.codec, 'aac');
      // Muxed diresolusi tepat sekali sebagai kandidat (bukan refresh
      // beruntun): adaptif menyerah lewat anggaran fetcher-nya.
      expect(provider.panggilMuxed, 1);
    });

    test(
        'kandidat adaptif menyerah sesudah menulis byte: partial yatim '
        'dibuang, muxed menang bersih', () async {
      // Cermin bangku 8101 lari 1 (RANCANG-8101 §13.1): sumber
      // adaptif melayani Range hanya sampai 1 MiB lalu menolak 403 —
      // dua segmen penuh sempat tertulis sebelum kandidat gugur.
      final bodyAdaptif = polaByte(1572864);
      final bodyMuxed =
          List<int>.generate(1200000, (i) => (i * 17 + 3) % 256);
      server = await mulaiServer((req) async {
        if (req.uri.path == '/adaptif') {
          final r = rangeDari(req);
          if (r != null && r.start >= 1048576) {
            req.response.statusCode = 403;
            await req.response.close();
            return;
          }
          await sajikanRange(req, bodyAdaptif);
          return;
        }
        await sajikanRange(req, bodyMuxed);
      });
      provider.infoAdaptif = StreamInfo(
        url: urlServer(server!, '/adaptif'),
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        contentLength: bodyAdaptif.length,
        itag: 251,
        codec: 'opus',
        bitrate: 131000,
      );
      provider.infoMuxed = StreamInfo(
        url: urlServer(server!, '/muxed'),
        mimeType: 'audio/mp4',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        contentLength: bodyMuxed.length,
        itag: 18,
        codec: 'aac',
        bitrate: 96000,
      );
      await svc.download(trek, StreamQuality.normal);
      final item = await tungguStatus({DownloadStatus.done});
      expect(item.localPath, endsWith('.m4a'));
      expect(await File(item.localPath!).readAsBytes(), bodyMuxed);
      expect(item.codec, 'aac');
      // Inti pengunci §13.1: map unduhan hanya berisi berkas
      // pemenang — partial .webm 1 MiB milik kandidat gugur sudah
      // dibuang, bukan tertinggal sebagai yatim.
      final isiMap = Directory(File(item.localPath!).parent.path)
          .listSync()
          .whereType<File>()
          .toList();
      expect(isiMap.length, 1);
      expect(isiMap.single.path, item.localPath);
    });

    test('ukuran akhir tak cocok: tetap dinyatakan corrupt', () async {
      final body = polaByte(4000);
      server = await mulaiServer((req) async {
        // 200 berbadan utuh TANPA content-length (chunked): total
        // kerja tak pernah diketahui mesin segmen.
        final resp = req.response;
        resp.statusCode = 200;
        resp.add(body);
        await resp.close();
      });
      provider.infoAdaptif = StreamInfo(
        url: urlServer(server!, '/tanpa-total'),
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
      // Tanam baris lama dengan bytesTotal basi yang salah.
      await db.cacheTracks([trek]);
      await db.saveDownloadItem(trek.key,
          status: 'paused',
          bytesTotal: body.length + 500,
          bytesDone: 0,
          quality: 'normal');
      await svc.load();
      await svc.download(trek, StreamQuality.normal);
      final item = await tungguStatus({DownloadStatus.corrupt});
      expect(item.bytesDone, body.length);
      final row = await db.downloadItem(trek.key);
      expect(row?['status'], 'corrupt');
    });
  });
}

/// Provider palsu untuk tes layanan: resolusi bisa diatur per tes.
class _PenyediaUnduh implements MusicProvider {
  StreamInfo? infoAdaptif;
  StreamInfo? infoMuxed;
  int panggilMuxed = 0;

  @override
  String get id => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  Future<SearchResults> search(String query) async => const SearchResults();
  @override
  Future<List<String>> searchSuggestions(String query) async => const [];
  @override
  Future<ContentPage> getAlbum(String albumId) async =>
      ContentPage(kind: 'album', id: albumId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getPlaylist(String playlistId) async => ContentPage(
      kind: 'playlist', id: playlistId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getArtist(String artistId) async =>
      ContentPage(kind: 'artist', id: artistId, title: 'x', tracks: const []);
  @override
  Future<List<Track>> getRelated(Track seed) async => const [];
  @override
  Future<List<Track>> getSameArtist(Track seed) async => const [];
  @override
  Future<List<Artist>> getSimilarArtists(Track seed) async => const [];
  @override
  Future<List<Track>> getSameGenre(Track seed) async => const [];
  @override
  Future<StreamInfo> resolveStream(Track track, StreamQuality quality,
      {bool Function()? stillWanted}) async {
    final info = infoAdaptif;
    if (info == null) throw StateError('info adaptif belum diatur');
    return info;
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    panggilMuxed++;
    return infoMuxed;
  }
}
