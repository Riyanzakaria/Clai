import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'package:clai/app.dart';
import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/l10n/app_localizations.dart';
import 'package:clai/player/format_win_book.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/services/ambient_controller.dart';
import 'package:clai/services/ambient_theme.dart';
import 'package:clai/ui/player_sheet.dart';

/// Ronde 8097 — penanda kualitas terikat ke ANAK YANG MENANG.
///
/// Reproduksi skenario HP pemilik (28 Nov 2026): resolusi adaptif
/// Opus 151 kbps dan resolusi muxed AAC 152 kbps SAMA-SAMA tercatat
/// untuk trek yang sama; yang menentukan label adalah anak yang
/// benar-benar dimuat/berbunyi, bukan catatan resolusi terakhir.
///
/// Kontrak yang dikunci:
/// - Laporan format dikumpulkan per percobaan tangga; hanya milik
///   percobaan yang MENANG yang dikomit (FormatWinBook.commitAttempt).
/// - Percobaan gugur / belum ada pemenang → label null.
/// - Anak proxy terpasang → format belum ditentukan (label null)
///   sampai proxy melaporkan sajiannya (commitServing): utama yang
///   mengalir → label utama; fallback yang mengalir → label AAC.
/// - D-18 dicabut: baris waktu Player tidak lagi memuat angka
///   bitrate kedua — satu-satunya teks "kbps" adalah penanda.
void main() {
  const track = Track(
    key: TrackKey('ytmusic', 'ikaw'),
    title: 'Ikaw Pa Rin Ang Pipiliin Ko',
    artistNames: 'Cup of Joe',
    playableRef: 'ikaw',
  );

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

  String? labelOf(FormatWinBook book, Track t) => formatLabelForPlayback(
        downloaded: false,
        downloadFormat: null,
        streamInfo: book[t.key],
      );

  LoadLadder ladder() => LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async => opusInfo(),
        resolveMuxed: (t) async => muxedInfo(),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: (t) => false,
      );

  /// Tiruan protokol _buildSource handler: bangun anak kepala pada
  /// anak tangga, kumpulkan laporan format percobaan itu, lempar
  /// untuk anak yang "gugur saat muat" ([loadFailRungs]); kembalikan
  /// catatan percobaan pemenang (yang oleh handler dikomit).
  Future<Map<TrackKey, StreamInfo?>> runBuild(
    LoadLadder l,
    Track t, {
    required Set<int> loadFailRungs,
  }) async {
    Map<TrackKey, StreamInfo?>? winning;
    await l.run(
      attempt: (rung) async {
        final records = <TrackKey, StreamInfo?>{};
        winning = records;
        await l.childFor(
          t,
          rung,
          strict: true,
          onChildFormat: (info) => records[t.key] = info,
        );
        if (loadFailRungs.contains(rung)) {
          throw StateError('anak $rung gugur saat muat');
        }
      },
    );
    return winning!;
  }

  group('skenario HP: dua resolusi tercatat, pemenang yang bicara', () {
    test(
        'kemenangan adaptif kini lewat anak proxy: komit percobaan '
        'null, label "Opus · 151 kbps" datang dari komit sajian',
        () async {
      // Ronde 8099 (penyesuaian semantik sah, rancangan §5): anak
      // adaptif URI bukan lagi percobaan pertama — kemenangan adaptif
      // jalur sehat kini dimenangkan anak PROXY, yang melaporkan null
      // saat bangun (format ditentukan saat menyajikan). Label format
      // adaptif terkomit dari titik yang sah untuk jalur ini:
      // laporan sajian (onServingFormat → commitServing).
      final l = ladder();
      final book = FormatWinBook();
      final records = await runBuild(l, track, loadFailRungs: const {});
      expect(records[track.key], isNull,
          reason: 'anak proxy melaporkan null saat bangun');
      book.commitAttempt(records);
      expect(labelOf(book, track), isNull);
      // Sajian utama (Opus direct) mengalir → label adaptif terkomit.
      book.commitServing(track.key, opusInfo());
      expect(labelOf(book, track), 'Opus · 151 kbps');
    });

    test(
        'kedua anak adaptif gugur saat muat, muxed menang → label '
        '"AAC · 152 kbps"; catatan percobaan gugur tidak pernah terkomit',
        () async {
      final l = ladder();
      final book = FormatWinBook();
      Map<TrackKey, StreamInfo?>? losingRecords;
      Map<TrackKey, StreamInfo?>? winningRecords;
      await l.run(
        attempt: (rung) async {
          final records = <TrackKey, StreamInfo?>{};
          if (rung == LoadLadder.rungAdaptiveUri) losingRecords = records;
          if (rung == LoadLadder.rungMuxedUri) winningRecords = records;
          await l.childFor(
            track,
            rung,
            strict: true,
            onChildFormat: (info) => records[track.key] = info,
          );
          // Ronde 8099: anak proxy dicoba lebih dulu — ia ikut dibuat
          // gugur agar tangga sampai ke adaptif URI lalu muxed.
          if (rung == LoadLadder.rungAdaptiveProxy ||
              rung == LoadLadder.rungAdaptiveUri) {
            throw StateError('anak adaptif gugur saat muat');
          }
        },
      );
      // Resolusi adaptif memang TERCATAT di peta percobaannya…
      expect(losingRecords![track.key]!.itag, 251);
      // …tetapi buku pemenang masih kosong: percobaan gugur tidak
      // menyentuh label (inilah cacat 8096 yang diperbaiki).
      expect(labelOf(book, track), isNull);
      book.commitAttempt(winningRecords!);
      expect(labelOf(book, track), 'AAC · 152 kbps');
    });

    test('semua anak gugur → run melempar, tak ada komit → label null',
        () async {
      final l = ladder();
      final book = FormatWinBook();
      await expectLater(
        runBuild(l, track,
            loadFailRungs: const {0, 1, 2}),
        throwsStateError,
      );
      // Handler hanya mengomit sesudah run() kembali sukses; di sini
      // run melempar sehingga buku tetap kosong.
      expect(labelOf(book, track), isNull);
    });

    test(
        'anak proxy menang → label null sampai sajian dilaporkan; '
        'utama mengalir → Opus; fallback mengalir → AAC', () async {
      final l = ladder();
      final book = FormatWinBook();
      // Ronde 8099: anak proxy kini dicoba PERTAMA, jadi ia menang
      // tanpa anak URI perlu gugur; himpunan gugur di bawah hanya
      // warisan pementasan lama dan tidak lagi menentukan hasil —
      // seluruh asersi uji ini tidak berubah.
      final records = await runBuild(l, track,
          loadFailRungs: const {
            LoadLadder.rungAdaptiveUri,
            LoadLadder.rungMuxedUri,
          });
      // Anak proxy melaporkan null: format belum ditentukan.
      expect(records[track.key], isNull);
      book.commitAttempt(records);
      expect(labelOf(book, track), isNull);
      // Proxy menyajikan utama (Opus direct) → label Opus.
      book.commitServing(track.key, opusInfo());
      expect(labelOf(book, track), 'Opus · 151 kbps');
      // Proxy beralih ke cadangan muxed → label mengikuti sajian.
      book.commitServing(track.key, muxedInfo());
      expect(labelOf(book, track), 'AAC · 152 kbps');
    });

    test(
        'komit anak proxy membuang catatan basi trek yang sama '
        '(sisa bangun sebelumnya tidak menempel)', () async {
      final book = FormatWinBook();
      book.commitAttempt({track.key: opusInfo()});
      expect(labelOf(book, track), 'Opus · 151 kbps');
      // Bangun baru memasang anak proxy untuk trek ini: format
      // kembali belum ditentukan — label lama WAJIB hilang, bukan
      // menempel selama proxy memutuskan sajiannya.
      book.commitAttempt({track.key: null});
      expect(labelOf(book, track), isNull);
    });
  });

  group('penjaga epoch sajian (Ronde 8099, cacat bangku Lari B)', () {
    test(
        'sajian yang tiba SELAMA percobaan bertahan dari catatan '
        'null percobaan itu sendiri', () {
      // Urutan produksi yang dibuktikan bangku: potret epoch di
      // awal percobaan → anak proxy menyajikan di tengah
      // setAudioSource (komit sajian) → komit percobaan pemenang
      // (null) TIDAK boleh menghapusnya.
      final book = FormatWinBook();
      final epochAtStart = book.servingEpoch;
      book.commitServing(track.key, muxedInfo());
      book.commitAttempt({track.key: null},
          servingEpochAtStart: epochAtStart);
      expect(labelOf(book, track), 'AAC · 152 kbps');
    });

    test(
        'sajian dari pembangunan SEBELUMNYA tetap terhapus oleh '
        'catatan null percobaan baru', () {
      // Kontrak 8097 utuh: label sajian basi tidak menempel saat
      // bangun baru memasang anak yang formatnya belum ditentukan.
      final book = FormatWinBook();
      book.commitServing(track.key, muxedInfo());
      expect(labelOf(book, track), 'AAC · 152 kbps');
      final epochAtStart = book.servingEpoch;
      book.commitAttempt({track.key: null},
          servingEpochAtStart: epochAtStart);
      expect(labelOf(book, track), isNull);
    });

    test(
        'catatan non-null menimpa sajian, dan catatan null '
        'percobaan berikutnya menghapusnya seperti biasa', () {
      final book = FormatWinBook();
      final e1 = book.servingEpoch;
      book.commitServing(track.key, muxedInfo());
      book.commitAttempt({track.key: opusInfo()},
          servingEpochAtStart: e1);
      expect(labelOf(book, track), 'Opus · 151 kbps');
      // Penanda epoch kunci dibersihkan oleh timpa non-null:
      // null berikutnya (potret sesudahnya) menghapus normal.
      final e2 = book.servingEpoch;
      book.commitAttempt({track.key: null},
          servingEpochAtStart: e2);
      expect(labelOf(book, track), isNull);
    });

    test(
        'tanpa potret epoch, perilaku lama utuh: null selalu '
        'menghapus (panggilan warisan)', () {
      final book = FormatWinBook();
      book.commitServing(track.key, muxedInfo());
      book.commitAttempt({track.key: null});
      expect(labelOf(book, track), isNull);
    });
  });

  group('protokol laporan childFor (onChildFormat)', () {
    test('anak URI adaptif melaporkan info resolusinya', () async {
      StreamInfo? reported;
      var calls = 0;
      await ladder().childFor(
        track,
        LoadLadder.rungAdaptiveUri,
        strict: true,
        onChildFormat: (info) {
          calls++;
          reported = info;
        },
      );
      expect(calls, 1);
      expect(reported!.itag, 251);
    });

    test('anak URI muxed melaporkan info resolusinya', () async {
      StreamInfo? reported;
      await ladder().childFor(
        track,
        LoadLadder.rungMuxedUri,
        strict: true,
        onChildFormat: (info) => reported = info,
      );
      expect(reported!.itag, 18);
    });

    test('anak proxy melaporkan null (format ditentukan saat saji)',
        () async {
      var calls = 0;
      StreamInfo? reported = opusInfo();
      final src = await ladder().childFor(
        track,
        // Ronde 8099: rungProxy → rungAdaptiveProxy.
        LoadLadder.rungAdaptiveProxy,
        strict: true,
        onChildFormat: (info) {
          calls++;
          reported = info;
        },
      );
      expect(src, isA<ResolvingAudioSource>());
      expect(calls, 1);
      expect(reported, isNull);
    });

    test('anak ketat yang resolusinya gugur: MELEMPAR, tanpa laporan',
        () async {
      final l = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async =>
            throw StateError('resolusi mati'),
        resolveMuxed: (t) async => muxedInfo(),
        tagFor: (t) => 'tag',
        isLocal: (t) => false,
      );
      var calls = 0;
      await expectLater(
        l.childFor(
          track,
          LoadLadder.rungAdaptiveUri,
          strict: true,
          onChildFormat: (_) => calls++,
        ),
        throwsStateError,
      );
      expect(calls, 0);
    });

    test('trek terunduh melewati tangga: anak berkas, laporan null',
        () async {
      final l = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async => opusInfo(),
        resolveMuxed: (t) async => muxedInfo(),
        tagFor: (t) => 'tag',
        isLocal: (t) => false,
        localFileFor: (t) => '/data/unduhan/ikaw.m4a',
      );
      var calls = 0;
      StreamInfo? reported = opusInfo();
      final src = await l.childFor(
        track,
        LoadLadder.rungAdaptiveUri,
        strict: true,
        onChildFormat: (info) {
          calls++;
          reported = info;
        },
      );
      expect(src, isA<UriAudioSource>());
      expect((src as UriAudioSource).uri.scheme, 'file');
      expect(calls, 1);
      expect(reported, isNull);
    });
  });

  group('ResolvingAudioSource.onServingFormat — kebenaran saji', () {
    FetchedBytes ok(String path, int start, int endInclusive) => FetchedBytes(
          statusCode: 206,
          contentLength: endInclusive - start + 1,
          contentRange: 'bytes $start-$endInclusive/5000000',
          body: Stream.value(
              List.filled(endInclusive - start + 1, 7)),
        );

    test('utama mengalir → dilaporkan SEKALI walau banyak permintaan',
        () async {
      final served = <StreamInfo>[];
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        onServingFormat: served.add,
        fetcher: (uri, {required start, required endInclusive}) async =>
            ok('adaptif', start, endInclusive),
      );
      await src.request(0, null);
      await src.request(ResolvingAudioSource.maxChunkBytes, null);
      expect(served.length, 1);
      expect(served.single.itag, 251);
    });

    test('utama ditolak → yang dilaporkan cadangan yang mengalir',
        () async {
      final served = <StreamInfo>[];
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        resolveFallback: () async => muxedInfo(),
        onServingFormat: served.add,
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path.contains('adaptif')) {
            return FetchedBytes(
                statusCode: 403,
                contentLength: 0,
                body: const Stream.empty());
          }
          return ok('muxed', start, endInclusive);
        },
      )..retryDelays = [Duration.zero, Duration.zero];
      await src.request(0, null);
      expect(src.fallbackActive, isTrue);
      expect(served.length, 1);
      expect(served.single.itag, 18);
    });

    test(
        'penolakan di rentang tengah (reqStart > 0 setelah byte utama mengalir) '
        'melempar galat bersih, TIDAK menyambung 0xBB & TIDAK ubah format sajian',
        () async {
      final served = <StreamInfo>[];
      var fallbackCalls = 0;
      var primaryRejectedCalls = 0;
      final servedOffsets = <(int start, int fillByte)>[];
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        resolveFallback: () async {
          fallbackCalls++;
          return muxedInfo();
        },
        onPrimaryRejected: () => primaryRejectedCalls++,
        onServingFormat: served.add,
        fetcher: (uri, {required start, required endInclusive}) async {
          if (uri.path.contains('adaptif')) {
            if (start == 0) {
              final len = endInclusive - start + 1;
              servedOffsets.add((start, 0xAA));
              return FetchedBytes(
                statusCode: 206,
                contentLength: len,
                contentRange: 'bytes $start-$endInclusive/5000000',
                body: Stream.value(List.filled(len, 0xAA)),
              );
            }
            return FetchedBytes(
              statusCode: 403,
              contentLength: 0,
              body: const Stream.empty(),
            );
          }
          final len = endInclusive - start + 1;
          servedOffsets.add((start, 0xBB));
          return FetchedBytes(
            statusCode: 206,
            contentLength: len,
            contentRange: 'bytes $start-$endInclusive/5000000',
            body: Stream.value(List.filled(len, 0xBB)),
          );
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      final r0 = await src.request(0, null);
      final b0 = await r0.stream.expand((c) => c).toList();
      expect(b0.first, 0xAA);
      expect(src.hasServedPrimaryBytes, isTrue);
      expect(served.map((i) => i.itag), [251]);

      await expectLater(
        src.request(ResolvingAudioSource.maxChunkBytes, null),
        throwsA(isA<Exception>()),
      );
      expect(src.fallbackActive, isFalse);
      expect(fallbackCalls, 0);
      expect(primaryRejectedCalls, 0);
      expect(served.map((i) => i.itag), [251]);
      expect(servedOffsets.where((e) => e.$2 == 0xBB), isEmpty);
    });

    test(
        'permintaan pertama serentak saat utama ditolak → resolveFallback & '
        'onPrimaryRejected masing-masing terpanggil SATU kali', () async {
      final served = <StreamInfo>[];
      var fallbackCalls = 0;
      var primaryRejectedCalls = 0;
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        resolveFallback: () async {
          fallbackCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return muxedInfo();
        },
        onPrimaryRejected: () => primaryRejectedCalls++,
        onServingFormat: served.add,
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
            contentRange: 'bytes $start-$endInclusive/5000000',
            body: Stream.value(List.filled(len, 0xBB)),
          );
        },
      )..retryDelays = [Duration.zero, Duration.zero];

      final results = await Future.wait([
        src.request(0, 1024),
        src.request(0, null),
      ]);
      expect(src.fallbackActive, isTrue);
      expect(src.hasServedPrimaryBytes, isFalse);
      expect(fallbackCalls, 1);
      expect(primaryRejectedCalls, 1);
      expect(served.map((i) => i.itag), [18]);
      final bytes0 = await results[0].stream.expand((c) => c).toList();
      final bytes1 = await results[1].stream.expand((c) => c).toList();
      expect(bytes0.first, 0xBB);
      expect(bytes1.first, 0xBB);
    });

    test('semua ditolak → tidak ada laporan sajian', () async {
      final served = <StreamInfo>[];
      final src = ResolvingAudioSource(
        track,
        () async => opusInfo(),
        onServingFormat: served.add,
        fetcher: (uri, {required start, required endInclusive}) async =>
            FetchedBytes(
                statusCode: 403,
                contentLength: 0,
                body: const Stream.empty()),
      )..retryDelays = [Duration.zero, Duration.zero];
      await expectLater(src.request(0, null), throwsA(anything));
      expect(served, isEmpty);
    });
  });

  group('D-18 dicabut — baris waktu Player bersih', () {
    QueueEngine engine() {
      final e = QueueEngine();
      e.playContext(
        PlayContext(kind: 'album', label: 'Album Uji', tracks: [
          Track(
            key: TrackKey('ytmusic', 'lagu-uji'),
            title: 'AKU TENANG',
            artistNames: 'Nabih Fvnky V2',
            duration: const Duration(minutes: 3, seconds: 47),
            playableRef: 'lagu-uji',
          ),
        ]),
        0,
      );
      return e;
    }

    Future<void> pumpBody(
      WidgetTester tester, {
      required String? Function() formatLabel,
    }) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      final changes = StreamController<TrackKey>.broadcast();
      addTearDown(changes.close);
      final palette = buildAmbientPalette(
        source: const Color(0xFFB43A2A),
        enabled: true,
        strength: AmbientStrength.hidup,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appDbProvider.overrideWithValue(_InstantDb())],
          child: MaterialApp(
            locale: const Locale('id'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: PlayerBoardBody(
                item: MediaItem(
                  id: 'lagu-uji',
                  title: 'AKU TENANG',
                  artist: 'Nabih Fvnky V2',
                  duration: const Duration(minutes: 3, seconds: 47),
                ),
                engine: engine(),
                contextLabel: 'Dari Album Uji',
                liked: false,
                amb: ambientUiSlice(
                  AmbientState(
                    enabled: true,
                    strength: AmbientStrength.hidup,
                    breathing: true,
                    reduceEffects: false,
                    palette: palette,
                    breathFactor: 1.0,
                  ),
                ),
                positionStream: const Stream<Duration>.empty(),
                initialPosition: const Duration(seconds: 84),
                playbackStateStream: const Stream<PlaybackState>.empty(),
                initialPlaybackState: PlaybackState(
                    playing: true,
                    processingState: AudioProcessingState.ready),
                waveformData: null,
                formatChanges: changes.stream,
                formatLabel: formatLabel,
                onClose: () {},
                onMore: () {},
                onLike: () {},
                artistTappable: false,
                onArtistTap: () {},
                onPlayPause: (_) {},
                onPrev: () {},
                onNext: () {},
                onShuffleToggle: () {},
                onRepeatCycle: () {},
                onSeek: (_) {},
                onLyrics: () {},
                onQueue: () {},
                onTimer: () {},
                onVoice: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets(
        'penanda tampil → SATU-SATUNYA teks kbps di Player adalah '
        'penanda; baris waktu hanya posisi & sisa', (tester) async {
      await pumpBody(tester, formatLabel: () => 'Opus · 151 kbps');
      expect(tester.takeException(), isNull);
      expect(find.text('Opus · 151 kbps'), findsOneWidget);
      expect(find.textContaining('kbps'), findsOneWidget);
      expect(find.text('1:24'), findsOneWidget);
      expect(find.text('-2:23'), findsOneWidget);
    });

    testWidgets('penanda absen → tidak ada teks kbps sama sekali',
        (tester) async {
      await pumpBody(tester, formatLabel: () => null);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('kbps'), findsNothing);
      expect(find.text('1:24'), findsOneWidget);
      expect(find.text('-2:23'), findsOneWidget);
    });
  });
}

class _InstantDb extends AppDb {
  @override
  Future<T?> pref<T>(String key) async => null;
}
