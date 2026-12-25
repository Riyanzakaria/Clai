import 'package:clai/domain/models.dart';
import 'package:clai/player/format_win_book.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// Ronde 8099 — promosi proxy jadi percobaan adaptif pertama
/// (rancangan terkunci: builds/bukti-ronde-8099/RANCANG-8099.md).
/// Tes ini mengunci keputusan rancangan di tingkat tangga & sumber:
///
///  - urutan rotasi baru persis: proxy adaptif → adaptif URI → muxed;
///  - kemenangan proxy-pertama mengomit label adaptif dari titik
///    yang sah (komit sajian, bukan komit percobaan);
///  - kegagalan proxy-pertama jatuh ke adaptif URI, yang mengomit
///    label adaptif dari catatan percobaannya (resolusi segar);
///  - demosi & masa percobaan 8093 terpetakan ke anak utama baru:
///    kemenangan adaptif URI saat ter-demosi BUKAN pemulihan anak
///    utama — ambang berganda, anak utama dipulihkan masa percobaan
///    berikutnya;
///  - anggaran permintaan worst-case per pembangunan TIDAK
///    terlampaui: urutan percobaan tangga persis [proxy, adaptif
///    URI, adaptif URI (coba-ulang), muxed], penyiap tepat 1×, dan
///    di dalam anak proxy: utama 403 = tepat 3 ambilan + 1 ambilan
///    cadangan per jendela permintaan pertama (tanpa tumpukan
///    coba-ulang tingkat tangga di atas coba-ulang internal proxy).
void main() {
  const track = Track(
      key: TrackKey('ytmusic', 'x'),
      title: 'Uji',
      artistNames: 'A',
      playableRef: 'x');

  StreamInfo opusInfo() => StreamInfo(
        url: 'https://contoh/adaptif',
        mimeType: 'audio/webm',
        bitrate: 151000,
        itag: 251,
        codec: 'opus',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  StreamInfo muxedInfo() => StreamInfo(
        url: 'https://contoh/muxed',
        mimeType: 'video/mp4',
        bitrate: 152000,
        itag: 18,
        codec: 'avc1.42001E, mp4a.40.2',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  String? labelOf(FormatWinBook book) => formatLabelForPlayback(
        downloaded: false,
        downloadFormat: null,
        streamInfo: book[track.key],
      );

  LoadLadder ladder({
    void Function(int toRung)? onDemoted,
    void Function(int fromRung)? onRecovered,
  }) =>
      LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async => opusInfo(),
        resolveMuxed: (t) async => muxedInfo(),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: (t) => false,
        onDemoted: onDemoted,
        onRecoveredToAdaptive: onRecovered,
      );

  group('urutan rotasi baru', () {
    test('lengket awal = anak proxy; urutan percobaan [proxy, URI, muxed]',
        () {
      final l = ladder();
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.orderForAttempt(), [
        LoadLadder.rungAdaptiveProxy,
        LoadLadder.rungAdaptiveUri,
        LoadLadder.rungMuxedUri,
      ]);
      expect(LoadLadder.rungLabel(LoadLadder.rungAdaptiveProxy),
          contains('proxy'));
    });

    test('kemenangan muxed tidak lengket; rotasi dari demosi muxed khusus-trek: [muxed, proxy, URI]',
        () async {
      final l = ladder();
      final won = await l.run(
          trackKey: track.key,
          attempt: (rung) async {
            if (rung != LoadLadder.rungMuxedUri) {
              throw StateError('adaptif gugur');
            }
          });
      expect(won, LoadLadder.rungMuxedUri);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      l.demoteToMuxedForTrack(track.key);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.orderForAttempt(track.key), [
        LoadLadder.rungMuxedUri,
        LoadLadder.rungAdaptiveProxy,
        LoadLadder.rungAdaptiveUri,
      ]);
    });

    test('advance bergerak ke URI lalu muxed khusus-trek & resetSticky ke proxy',
        () async {
      final l = ladder();
      expect(l.advance(trackKey: track.key), LoadLadder.rungAdaptiveUri);
      expect(l.advance(trackKey: track.key), LoadLadder.rungMuxedUri);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.advance(trackKey: track.key), LoadLadder.rungAdaptiveProxy);
      l.demoteToMuxedForTrack(track.key);
      l.resetSticky();
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungAdaptiveProxy);
    });
  });

  group('kemenangan & label di bawah urutan baru', () {
    test(
        'kemenangan proxy-pertama: komit percobaan null; label adaptif '
        'terkomit dari sajian utama; sajian cadangan mengubah label',
        () async {
      final demoted = <int>[];
      final l = ladder(onDemoted: demoted.add);
      final book = FormatWinBook();
      AudioSource? built;
      Map<TrackKey, StreamInfo?>? winningRecords;
      final won = await l.run(
        attempt: (rung) async {
          final records = <TrackKey, StreamInfo?>{};
          winningRecords = records;
          built = await l.childFor(
            track,
            rung,
            strict: true,
            onChildFormat: (info) => records[track.key] = info,
          );
        },
      );
      expect(won, LoadLadder.rungAdaptiveProxy);
      expect(built, isA<ResolvingAudioSource>());
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(demoted, isEmpty);
      // Komit percobaan anak proxy = null: label belum ditentukan.
      book.commitAttempt(winningRecords!);
      expect(labelOf(book), isNull);
      // Titik komit yang sah untuk jalur ini: sajian.
      book.commitServing(track.key, opusInfo());
      expect(labelOf(book), 'Opus · 151 kbps');
      // Proxy beralih internal ke cadangan → label mengikuti sajian.
      book.commitServing(track.key, muxedInfo());
      expect(labelOf(book), 'AAC · 152 kbps');
    });

    test(
        'kegagalan proxy-pertama jatuh ke adaptif URI: label adaptif '
        'terkomit dari catatan percobaan pemenang', () async {
      final demoted = <int>[];
      final l = ladder(onDemoted: demoted.add);
      final book = FormatWinBook();
      final attempted = <int>[];
      Map<TrackKey, StreamInfo?>? winningRecords;
      final won = await l.run(
        attempt: (rung) async {
          attempted.add(rung);
          final records = <TrackKey, StreamInfo?>{};
          winningRecords = records;
          await l.childFor(
            track,
            rung,
            strict: true,
            onChildFormat: (info) => records[track.key] = info,
          );
          if (rung == LoadLadder.rungAdaptiveProxy) {
            throw StateError('anak proxy gugur saat muat');
          }
        },
      );
      expect(attempted,
          [LoadLadder.rungAdaptiveProxy, LoadLadder.rungAdaptiveUri]);
      expect(won, LoadLadder.rungAdaptiveUri);
      expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
      expect(demoted, [LoadLadder.rungAdaptiveUri],
          reason: 'lengket meninggalkan anak utama = demosi (8093)');
      // Anak adaptif URI melaporkan resolusinya saat bangun — label
      // adaptif terkomit dari catatan percobaan, tanpa menunggu sajian.
      expect(winningRecords![track.key]!.itag, 251);
      book.commitAttempt(winningRecords!);
      expect(labelOf(book), 'Opus · 151 kbps');
    });
  });

  group('demosi & masa percobaan terpetakan (8093 di urutan baru)', () {
    test(
        'turun ke adaptif URI: kemenangan URI menghitung masa '
        'percobaan; kemenangan URI di run percobaan BUKAN pemulihan '
        'utama; anak utama pulih pada percobaan ambang ganda',
        () async {
      final demoted = <int>[];
      final recovered = <int>[];
      final l = ladder(onDemoted: demoted.add, onRecovered: recovered.add);
      var proxyDown = true;
      var proxyAttempts = 0;
      Future<int> load() => l.run(attempt: (rung) async {
            if (rung == LoadLadder.rungAdaptiveProxy) {
              proxyAttempts++;
              if (proxyDown) throw StateError('403 proxy');
            }
          });

      // Demosi ke anak adaptif URI (proxy gugur, URI menang).
      expect(await load(), LoadLadder.rungAdaptiveUri);
      expect(demoted, [LoadLadder.rungAdaptiveUri]);
      expect(proxyAttempts, 1);

      // 5 kemenangan di URI memenuhi ambang awal → run percobaan:
      // proxy dicoba di depan, masih gugur; URI menang. Itu BUKAN
      // pemulihan anak utama: tanpa peristiwa pulih, lengket tetap
      // di URI, ambang berganda.
      for (var i = 0; i < 5; i++) {
        await load();
      }
      expect(await load(), LoadLadder.rungAdaptiveUri);
      expect(proxyAttempts, 2);
      expect(recovered, isEmpty,
          reason: 'kemenangan angkutan kedua bukan pemulihan utama');
      expect(l.lastRunRecoveredToAdaptive, isFalse);
      expect(l.stickyRung, LoadLadder.rungAdaptiveUri);

      // Ambang ganda (10): 5 kemenangan lagi BELUM memicu percobaan.
      proxyDown = false;
      for (var i = 0; i < 5; i++) {
        await load();
      }
      expect(proxyAttempts, 2,
          reason: 'masa percobaan belum datang pada ambang awal');
      // 5 lagi memenuhi 10 → percobaan: proxy sehat menang → pulih.
      for (var i = 0; i < 5; i++) {
        await load();
      }
      expect(await load(), LoadLadder.rungAdaptiveProxy);
      expect(proxyAttempts, 3);
      expect(recovered, [LoadLadder.rungAdaptiveUri]);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
    });
  });

  group('anggaran permintaan worst-case (rancangan §3)', () {
    test(
        'semua anak gugur: urutan percobaan tangga persis [proxy, '
        'adaptif URI, adaptif URI (coba-ulang), muxed]; penyiap 1×; '
        'catatan gugur tepat 3 (satu per anak)', () async {
      final l = ladder();
      final attempted = <int>[];
      final failedRungs = <int>[];
      var prepareCalls = 0;
      await expectLater(
        l.run(
          attempt: (rung) async {
            attempted.add(rung);
            throw StateError('gugur-$rung');
          },
          onRungFailed: (rung, e, st) => failedRungs.add(rung),
          prepareAdaptiveRetry: (e, st) async {
            prepareCalls++;
            return true;
          },
        ),
        throwsA(predicate((e) =>
            e.toString().contains('gugur-${LoadLadder.rungMuxedUri}'))),
      );
      // Anggaran tangga per pembangunan: 4 percobaan, BUKAN 5 —
      // anak proxy tidak menerima coba-ulang tingkat tangga di atas
      // coba-ulang internalnya (larangan menumpuk, rancangan §3).
      expect(attempted, [
        LoadLadder.rungAdaptiveProxy,
        LoadLadder.rungAdaptiveUri,
        LoadLadder.rungAdaptiveUri, // satu-satunya coba-ulang tangga
        LoadLadder.rungMuxedUri,
      ]);
      expect(prepareCalls, 1);
      expect(failedRungs, [
        LoadLadder.rungAdaptiveProxy,
        LoadLadder.rungAdaptiveUri,
        LoadLadder.rungMuxedUri,
      ]);
    });

    test(
        'di dalam anak proxy: utama 403 (3 ambilan) + cadangan ikut '
        'gugur (1 ambilan) → request melempar; laporan penolakan 1×',
        () async {
      var primaryFetches = 0;
      var fallbackFetches = 0;
      var rejectedCalls = 0;
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        resolveFallback: () async => muxedInfo(),
        onPrimaryRejected: () => rejectedCalls++,
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.toString().contains('adaptif')) {
            primaryFetches++;
            return FetchedBytes(
                statusCode: 403,
                contentLength: 0,
                body: const Stream.empty());
          }
          fallbackFetches++;
          return FetchedBytes(
              statusCode: 500,
              contentLength: 0,
              body: const Stream.empty());
        },
      )..retryDelays = [Duration.zero, Duration.zero];
      await expectLater(src.request(0, null), throwsException);
      // Anggaran internal per jendela pertama (rancangan §3):
      // 1 + 2 coba-ulang untuk utama, 1 untuk cadangan — total 4.
      expect(primaryFetches, 3);
      expect(fallbackFetches, 1);
      expect(rejectedCalls, 1);
    });
  });
}
