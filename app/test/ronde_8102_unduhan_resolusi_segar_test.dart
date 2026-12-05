// Ronde 8102 — tes pengunci resolusi segar per segmen.
//
// Latar (RANCANG-8102): penyegaran 8101 terbukti no-op (resolusi
// biasa mengembalikan URL mati yang sama dari cache). Ronde ini
// mengunci: (1) model kuota per instans URL — URL segar
// menuntaskan berkas ADAPTIF utuh dari byte persis; (2) dinding
// mutlak per offset berkas — kandidat gugur sesudah TEPAT satu
// penyegaran (aturan perolehan: penyegaran tanpa segmen tuntas
// tak pernah memperoleh berikutnya), layanan jatuh ke muxed
// tepat sekali dan berkas murni muxed; (3) jeda selama segmen
// sesudah penyegaran — parsial persis, lanjut menuntaskan;
// (4) kontrak bawaan Fresh == biasa; (5) tryResolve forceFresh
// sungguh melewati cache memori DIRECT; (6) ujung-ke-ujung
// layanan memakai jalur Fresh untuk penyegaran, bukan resolusi
// awal yang ter-cache.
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
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:clai/services/direct_stream_service.dart';
import 'package:clai/services/direct_web_engine.dart';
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

/// Penangan model KUOTA PER INSTANS URL (hipotesis Cabang A):
/// setiap path hanya melayani total [kuota] byte lintas
/// permintaan; permintaan yang akan melampaui sisa kuotanya
/// ditolak 403 utuh. [terlayani] mencatat byte per path.
Future<void> Function(HttpRequest) penanganKuota(
  List<int> body,
  Map<String, int> terlayani,
  int kuota,
) {
  return (req) async {
    final r = rangeDari(req);
    if (r == null) {
      await sajikanRange(req, body);
      return;
    }
    final end = r.end >= body.length ? body.length - 1 : r.end;
    final n = end - r.start + 1;
    final sudah = terlayani[req.uri.path] ?? 0;
    if (sudah + n > kuota) {
      req.response.statusCode = 403;
      await req.response.close();
      return;
    }
    terlayani[req.uri.path] = sudah + n;
    await sajikanRange(req, body);
  };
}

void main() {
  group('SegmentedFetcher — resolusi segar per segmen (8102)', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('seg8102');
    });
    tearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    test('kuota per instans URL: penyegaran menuntaskan adaptif utuh',
        () async {
      final body = polaByte(6000);
      final terlayani = <String, int>{};
      final server =
          await mulaiServer(penanganKuota(body, terlayani, 2048));
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/kuota.webm';
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server, '/u0')),
        refreshInfo: () async {
          refresh++;
          return infoUji(urlServer(server, '/u$refresh'));
        },
        path: path,
        resumeFrom: 0,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      // 6000 byte, kuota 2048/URL, segmen 1024: u0 melayani 2
      // segmen, u1 dua lagi, u2 sisanya — tepat 2 penyegaran,
      // masing-masing DIPEROLEH oleh segmen tuntas sebelumnya.
      expect(refresh, 2);
      expect(hasil.info.url, endsWith('/u2'));
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });

    test('dinding mutlak per offset: gugur sesudah tepat 1 penyegaran',
        () async {
      final body = polaByte(6000);
      final server = await mulaiServer((req) async {
        final r = rangeDari(req)!;
        if (r.start >= 2048) {
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        await sajikanRange(req, body);
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/mutlak.webm';
      await expectLater(
        fetcherUji().fetch(
          info: infoUji(urlServer(server, '/v0')),
          refreshInfo: () async {
            refresh++;
            return infoUji(urlServer(server, '/v$refresh'));
          },
          path: path,
          resumeFrom: 0,
          token: CancelToken(),
          onProgress: (_, __) {},
        ),
        throwsA(isA<DioException>()),
      );
      // URL segar pun ditolak di offset yang sama dan tak ada
      // segmen tuntas sesudahnya → tak ada penyegaran kedua.
      expect(refresh, 1);
      // Berkas hanya berisi byte adaptif kandidat itu sendiri —
      // tidak pernah tercampur kandidat lain di tingkat fetcher.
      expect(await File(path).length(), 2048);
      expect(await File(path).readAsBytes(), body.sublist(0, 2048));
    });

    test('jeda selama segmen sesudah penyegaran: parsial persis, lanjut',
        () async {
      final body = polaByte(4096);
      final terlayani = <String, int>{};
      final gerbang = Completer<void>();
      var tahanSekali = true;
      final kuota = penanganKuota(body, terlayani, 2048);
      final server = await mulaiServer((req) async {
        // Segmen pertama milik URL hasil penyegaran (/u1) ditulis
        // 300 byte lalu ditahan — jeda mendarat di tengah segmen
        // PERTAMA sesudah resolusi segar.
        if (tahanSekali && req.uri.path == '/u1') {
          tahanSekali = false;
          final r = rangeDari(req)!;
          final slice = body.sublist(r.start, r.start + 300);
          final resp = req.response;
          resp.bufferOutput = false;
          resp.statusCode = 206;
          // Header menggambarkan segmen PENUH (pola tes jeda 8101);
          // hanya 300 byte yang ditulis sebelum koneksi ditahan.
          resp.headers.set('content-range',
              'bytes ${r.start}-${r.start + 1023}/${body.length}');
          resp.headers.contentLength = 1024;
          resp.add(slice);
          await resp.flush();
          await gerbang.future;
          await resp.close();
          return;
        }
        await kuota(req);
      });
      addTearDown(() => server.close(force: true));
      var refresh = 0;
      final path = '${dir.path}/jeda-segar.webm';
      final progres = <int>[];
      final token = CancelToken();
      final masaDepan = fetcherUji().fetch(
        info: infoUji(urlServer(server, '/u0')),
        refreshInfo: () async {
          refresh++;
          return infoUji(urlServer(server, '/u$refresh'));
        },
        path: path,
        resumeFrom: 0,
        token: token,
        onProgress: (d, _) => progres.add(d),
      );
      // u0 menuntaskan 2048 (2 segmen), penyegaran ke u1, lalu
      // 300 byte segmen tertahan — progres berhenti tepat 2348.
      while (progres.isEmpty || progres.last != 2348) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      token.cancel();
      await expectLater(masaDepan, throwsA(isA<DioException>()));
      gerbang.complete();
      expect(refresh, 1);
      // Akuntansi jeda utuh: berkas di disk == byte terlaporkan.
      expect(await File(path).length(), 2348);
      // Lanjut dari byte persis dengan instans URL baru.
      final starts = <int>[];
      final server2 = await mulaiServer((req) async {
        starts.add(rangeDari(req)!.start);
        await sajikanRange(req, body);
      });
      addTearDown(() => server2.close(force: true));
      final hasil = await fetcherUji().fetch(
        info: infoUji(urlServer(server2, '/lanjut')),
        refreshInfo: () async => null,
        path: path,
        resumeFrom: 2348,
        token: CancelToken(),
        onProgress: (_, __) {},
      );
      expect(starts.first, 2348);
      expect(hasil.size, body.length);
      expect(await File(path).readAsBytes(), body);
    });
  });

  group('Kontrak Fresh provider + DIRECT forceFresh (8102)', () {
    test('pemilihan jalur penyegaran: hanya FreshResolution yang segar',
        () async {
      // Provider polos (tanpa FreshResolution) disegarkan mesin
      // unduh lewat resolusi biasanya — perilaku 8101, terkunci
      // secara perilaku oleh suite 8101 yang tetap hijau (fake
      // di sana pun polos). Provider segar mengimplementasikan
      // antarmukanya. Pemilihan `is FreshResolution` di _run
      // adalah satu-satunya titik keputusan.
      expect(_PenyediaPolos(), isNot(isA<FreshResolution>()));
      expect(_PenyediaSegar(), isA<FreshResolution>());
    });

    test('tryResolve forceFresh melewati cache memori, hasil segar ter-cache',
        () async {
      var resolveCalls = 0;
      final svc = DirectStreamService(
        fetchWatchContext: (videoId) async => const WatchPageData(
          html: '<html>watch</html>',
          visitorData: 'VD',
          signatureTimestamp: 20761,
          jsUrl: '/s/player/x/base.js',
          source: 'uji',
        ),
        resolveDirectFormats: (t,
            {visitorData, signatureTimestamp, playerPoToken}) async {
          resolveCalls++;
          return const DirectResolveData(
            playability: 'OK',
            formats: [
              DirectFormat(
                itag: 251,
                mime: 'audio/webm; codecs="opus"',
                bitrate: 140000,
                contentLength: 4300517,
                directUrl:
                    'https://gv/videoplayback?expire=9&n=RAWN&sig=ABC',
              ),
            ],
            expiresInSeconds: 21600,
          );
        },
        fetchText: (url) async => 'PLAYERJS',
        readEnabled: () async => true,
        buildSession: (html) async =>
            const DirectSessionResult(ok: true, ttlSecs: 43200),
        mintToken: (videoId) async =>
            const DirectMintResult(ok: true, token: 'TOK'),
        solve: (
                {required playerJs,
                nChallenges = const [],
                sigChallenges = const [],
                playerKey}) async =>
            EjsSolveOutcome(
          ok: true,
          n: {for (final c in nChallenges) c: 'SOLVED-$c'},
          sig: {for (final c in sigChallenges) c: 'SIG-$c'},
        ),
      );
      const trek = Track(
        key: TrackKey('ytmusic', 'F1'),
        title: 'F1',
        artistNames: 'A',
        playableRef: 'F1',
      );
      final pertama = await svc.tryResolve(trek, StreamQuality.normal);
      expect(pertama, isNotNull);
      expect(resolveCalls, 1);
      // Panggilan biasa kedua: cache memori — tanpa jahitan ulang,
      // URL identik (cpn yang sama).
      final kedua = await svc.tryResolve(trek, StreamQuality.normal);
      expect(resolveCalls, 1);
      expect(kedua?.url, pertama!.url);
      // forceFresh: jahitan SUNGGUH berjalan lagi dan URL terakit
      // BERBEDA (nonce cpn per rakitan, RANCANG-8102 §1.2).
      final segar =
          await svc.tryResolve(trek, StreamQuality.normal, forceFresh: true);
      expect(resolveCalls, 2);
      expect(segar, isNotNull);
      expect(segar!.url, isNot(pertama.url));
      expect(segar.url, contains('&pot=TOK'));
      // Hasil segar menggantikan cache: panggilan biasa berikutnya
      // mengembalikan URL segar tanpa jahitan ketiga.
      final ketiga = await svc.tryResolve(trek, StreamQuality.normal);
      expect(resolveCalls, 2);
      expect(ketiga?.url, segar.url);
    });
  });

  group('DownloadService — penyegaran sungguhan ujung-ke-ujung (8102)', () {
    late Directory dir;
    late AppDb db;
    late _PenyediaSegar provider;
    late DownloadService svc;
    HttpServer? server;

    final trek = Track(
      key: const TrackKey('ytmusic', 'dl8102'),
      title: 'Lagu Uji 8102',
      artistNames: 'Artis Uji',
      duration: const Duration(minutes: 3),
      playableRef: 'dl8102',
    );

    setUpAll(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('unduh8102');
      HttpOverrides.global = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => dir.path,
      );
      db = AppDb();
      await db.openAt('${dir.path}/t.db');
      provider = _PenyediaSegar();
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

    Future<DownloadItemState> tungguStatus(Set<DownloadStatus> ingin) async {
      final sw = Stopwatch()..start();
      while (sw.elapsed < const Duration(seconds: 30)) {
        final item = svc.itemFor(trek.key);
        if (item != null && ingin.contains(item.status)) return item;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('status ${svc.itemFor(trek.key)?.status} tak mencapai $ingin');
    }

    StreamInfo infoOpus(String url, int len) => StreamInfo(
          url: url,
          mimeType: 'audio/webm',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
          contentLength: len,
          itag: 251,
          codec: 'opus',
          bitrate: 131000,
        );

    test('adaptif tuntas lewat resolusi Fresh (muxed tak tersentuh)',
        () async {
      final body = polaByte(1572864); // 1,5 MiB — cermin bangku 8101
      final terlayani = <String, int>{};
      server = await mulaiServer((req) async {
        if (req.uri.path == '/muxed') {
          await sajikanRange(req, body);
          return;
        }
        // Kuota 1 MiB per instans URL adaptif (segmen layanan
        // 512 KiB → 2 segmen per URL).
        await penanganKuota(body, terlayani, 1048576)(req);
      });
      provider.infoAwal = infoOpus(urlServer(server!, '/a1'), body.length);
      provider.pembuatSegar =
          () => infoOpus(urlServer(server!, '/a2'), body.length);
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
      expect(await File(item.localPath!).readAsBytes(), body);
      expect(item.codec, 'opus');
      final row = await db.downloadItem(trek.key);
      expect(row?['codec'], 'opus');
      expect(row?['checksum'], sha256.convert(body).toString());
      // Penyegaran berjalan lewat jalur Fresh TEPAT sekali;
      // resolusi awal (yang ter-cache) tidak dipanggil ulang dan
      // kandidat muxed tidak pernah diresolusi.
      expect(provider.panggilBiasa, 1);
      expect(provider.panggilSegar, 1);
      expect(provider.panggilMuxed, 0);
    });

    test('dinding mutlak: muxed menang tepat sekali, berkas murni',
        () async {
      final bodyAdaptif = polaByte(1572864);
      final bodyMuxed =
          List<int>.generate(1200000, (i) => (i * 17 + 3) % 256);
      server = await mulaiServer((req) async {
        if (req.uri.path == '/muxed') {
          await sajikanRange(req, bodyMuxed);
          return;
        }
        final r = rangeDari(req);
        if (r != null && r.start >= 1048576) {
          req.response.statusCode = 403;
          await req.response.close();
          return;
        }
        await sajikanRange(req, bodyAdaptif);
      });
      provider.infoAwal =
          infoOpus(urlServer(server!, '/a1'), bodyAdaptif.length);
      provider.pembuatSegar =
          () => infoOpus(urlServer(server!, '/a2'), bodyAdaptif.length);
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
      // Anggaran terbatas: adaptif menyegarkan tepat sekali lalu
      // gugur; muxed diresolusi tepat sekali sebagai kandidat.
      expect(provider.panggilSegar, 1);
      expect(provider.panggilMuxed, 1);
      expect(provider.panggilMuxedSegar, 0);
      // §13.1 tetap utuh: partial adaptif dibuang, satu berkas saja.
      final isiMap = Directory(File(item.localPath!).parent.path)
          .listSync()
          .whereType<File>()
          .toList();
      expect(isiMap.length, 1);
      expect(isiMap.single.path, item.localPath);
    });
  });
}

/// Provider polos TANPA FreshResolution — penyegarannya di
/// mesin unduh jatuh ke resolusi biasa (perilaku 8101).
class _PenyediaPolos implements MusicProvider {
  final infoAdaptif = StreamInfo(
    url: 'http://contoh/adaptif',
    mimeType: 'audio/webm',
    expiresAt: DateTime.now().add(const Duration(hours: 1)),
    itag: 251,
    codec: 'opus',
    bitrate: 131000,
  );
  final infoMuxed = StreamInfo(
    url: 'http://contoh/muxed',
    mimeType: 'audio/mp4',
    expiresAt: DateTime.now().add(const Duration(hours: 1)),
    itag: 18,
    codec: 'aac',
    bitrate: 96000,
  );

  @override
  String get id => 'polos';
  @override
  String get displayName => 'Polos';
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
          {bool Function()? stillWanted}) async =>
      infoAdaptif;
  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async => infoMuxed;
}

/// Provider layanan 8102: membedakan resolusi awal, Fresh, dan
/// muxed dengan penghitung — membuktikan kabel `_run`.
class _PenyediaSegar implements MusicProvider, FreshResolution {
  StreamInfo? infoAwal;
  StreamInfo Function()? pembuatSegar;
  StreamInfo? infoMuxed;
  int panggilBiasa = 0;
  int panggilSegar = 0;
  int panggilMuxed = 0;
  int panggilMuxedSegar = 0;

  @override
  String get id => 'segar8102';
  @override
  String get displayName => 'Segar 8102';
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
    panggilBiasa++;
    final info = infoAwal;
    if (info == null) throw StateError('info awal belum diatur');
    return info;
  }

  @override
  Future<StreamInfo> resolveStreamFresh(
      Track track, StreamQuality quality) async {
    panggilSegar++;
    final g = pembuatSegar;
    if (g == null) throw StateError('pembuat segar belum diatur');
    return g();
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    panggilMuxed++;
    return infoMuxed;
  }

  @override
  Future<StreamInfo?> resolveMuxedFallbackFresh(Track track) async {
    panggilMuxedSegar++;
    return infoMuxed;
  }
}
