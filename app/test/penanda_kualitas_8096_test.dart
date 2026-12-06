import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:clai/app.dart';
import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/l10n/app_localizations.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/services/ambient_controller.dart';
import 'package:clai/services/ambient_theme.dart';
import 'package:clai/ui/player_sheet.dart';

/// Ronde 8096 — penanda kualitas AKTUAL di Player ("Opus · 150 kbps").
///
/// Kontrak kejujuran yang dikunci:
/// - Label lahir hanya dari identitas format aktual (codec + bitrate
///   StreamInfo hasil resolusi, atau catatan format unduhan aktual).
/// - Codec/bitrate tidak diketahui → label null → penanda TIDAK tampil.
/// - Pembulatan kbps ke bilangan terdekat (konsisten D-18):
///   149.628 bps → 150 kbps.
/// - Trek terunduh hanya memakai catatan unduhannya; tak tercatat →
///   null, TIDAK jatuh ke catatan streaming trek yang sama.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  StreamInfo info({String? codec, int? bitrate, int? itag}) => StreamInfo(
        url: 'https://example.invalid/aliran',
        mimeType: 'audio/webm',
        bitrate: bitrate,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        itag: itag,
        codec: codec,
      );

  group('codecDisplayName — string codecs mentah → nama tampilan', () {
    test('daftar codec muxed (video+audio) → nama codec AUDIONYA', () {
      // Temuan bangku 8096: format itag 18 membawa codecs gabungan
      // "avc1.42001E, mp4a.40.2" — penanda wajib membaca mp4a-nya.
      expect(codecDisplayName('avc1.42001E, mp4a.40.2'), 'AAC');
      expect(codecDisplayName('vp09.00.10.08, opus'), 'Opus');
      expect(
          formatBadgeLabel('avc1.42001E, mp4a.40.2', 141391), 'AAC · 141 kbps');
    });

    test('daftar hanya video → null (jujur absen)', () {
      expect(codecDisplayName('avc1.640028'), isNull);
      expect(codecDisplayName('av01.0.08M.08, vp09.00.10.08'), isNull);
    });

    test('petakan keluarga yang dikenal', () {
      expect(codecDisplayName('opus'), 'Opus');
      expect(codecDisplayName('mp4a.40.2'), 'AAC');
      expect(codecDisplayName('mp4a.40.5'), 'AAC');
      expect(codecDisplayName('mp3'), 'MP3');
      expect(codecDisplayName('flac'), 'FLAC');
      expect(codecDisplayName('vorbis'), 'Vorbis');
      expect(codecDisplayName('ec-3'), 'E-AC-3');
      expect(codecDisplayName('ac-3'), 'AC-3');
      expect(codecDisplayName('alac'), 'ALAC');
    });

    test('tidak dikenal / kosong → null (tidak dikarang)', () {
      expect(codecDisplayName(null), isNull);
      expect(codecDisplayName(''), isNull);
      expect(codecDisplayName('xyz.9'), isNull);
    });
  });

  group('formatBadgeLabel — "<Codec> · <kbps> kbps"', () {
    test('(1) Opus 149.628 bps → "Opus · 150 kbps" (bulat ke terdekat)',
        () {
      expect(formatBadgeLabel('opus', 149628), 'Opus · 150 kbps');
    });

    test('(2) fallback muxed AAC itag 18 → nilai AAC aktualnya', () {
      expect(formatBadgeLabel('mp4a.40.2', 96000), 'AAC · 96 kbps');
    });

    test('bitrate rendah 60.436 bps → "Opus · 60 kbps"', () {
      expect(formatBadgeLabel('opus', 60436), 'Opus · 60 kbps');
    });

    test('(3) identitas hilang → null (penanda absen)', () {
      expect(formatBadgeLabel(null, 149628), isNull);
      expect(formatBadgeLabel('opus', null), isNull);
      expect(formatBadgeLabel(null, null), isNull);
      expect(formatBadgeLabel('xyz.9', 128000), isNull);
    });
  });

  group('formatLabelForPlayback — pemilihan sumber label', () {
    test('streaming: memakai StreamInfo tangga', () {
      expect(
        formatLabelForPlayback(
          downloaded: false,
          downloadFormat: null,
          streamInfo: info(codec: 'opus', bitrate: 149628, itag: 251),
        ),
        'Opus · 150 kbps',
      );
    });

    test('unduhan tercatat: memakai format aktual unduhan', () {
      expect(
        formatLabelForPlayback(
          downloaded: true,
          downloadFormat: (codec: 'opus', bitrate: 149628),
          streamInfo: null,
        ),
        'Opus · 150 kbps',
      );
    });

    test('unduhan TAK tercatat: null — tidak jatuh ke catatan streaming',
        () {
      expect(
        formatLabelForPlayback(
          downloaded: true,
          downloadFormat: null,
          streamInfo: info(codec: 'opus', bitrate: 251000, itag: 251),
        ),
        isNull,
      );
    });

    test('lokal / belum teresolusi: null', () {
      expect(
        formatLabelForPlayback(
          downloaded: false,
          downloadFormat: null,
          streamInfo: null,
        ),
        isNull,
      );
    });
  });

  group('PlayerBoardBody — penanda di zona judul/artis', () {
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
      required Stream<TrackKey> formatChanges,
      required String? Function() formatLabel,
    }) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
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
                initialPosition: Duration.zero,
                playbackStateStream: const Stream<PlaybackState>.empty(),
                initialPlaybackState: PlaybackState(
                    playing: true,
                    processingState: AudioProcessingState.ready),
                waveformData: null,
                formatChanges: formatChanges,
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

    testWidgets('label ada → tampil persis "<Codec> · <kbps> kbps"',
        (tester) async {
      final changes = StreamController<TrackKey>.broadcast();
      addTearDown(changes.close);
      await pumpBody(tester,
          formatChanges: changes.stream,
          formatLabel: () => 'Opus · 150 kbps');
      expect(tester.takeException(), isNull);
      expect(find.text('Opus · 150 kbps'), findsOneWidget);
    });

    testWidgets('(3) label null → penanda absen total', (tester) async {
      final changes = StreamController<TrackKey>.broadcast();
      addTearDown(changes.close);
      await pumpBody(tester,
          formatChanges: changes.stream, formatLabel: () => null);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('kbps'), findsNothing);
    });

    testWidgets(
        '(4) peristiwa format → nilai berganti (ganti kualitas & fallback)',
        (tester) async {
      final changes = StreamController<TrackKey>.broadcast();
      addTearDown(changes.close);
      String? label = 'Opus · 150 kbps';
      await pumpBody(tester,
          formatChanges: changes.stream, formatLabel: () => label);
      expect(find.text('Opus · 150 kbps'), findsOneWidget);

      // Ganti kualitas ke Rendah: resolusi baru tercatat, peristiwa
      // terbit, label dibaca ulang → nilai aktual rendah.
      label = 'Opus · 60 kbps';
      changes.add(TrackKey('ytmusic', 'lagu-uji'));
      await tester.pump();
      expect(find.text('Opus · 60 kbps'), findsOneWidget);
      expect(find.text('Opus · 150 kbps'), findsNothing);

      // Fallback ke muxed: label menjadi nilai AAC aktual.
      label = 'AAC · 96 kbps';
      changes.add(TrackKey('ytmusic', 'lagu-uji'));
      await tester.pump();
      expect(find.text('AAC · 96 kbps'), findsOneWidget);
      expect(find.text('Opus · 60 kbps'), findsNothing);
    });
  });

  group('jalur cache warisan — codec dipulihkan, bukan ditebak', () {
    // Temuan bangku 8096: pemutaran yang dilayani stream_cache (slot
    // warisan tanpa kolom codec) membuat penanda absen walau format
    // aktualnya tercatat. cachedStream wajib memulihkan identitas dari
    // (a) kembaran stream_formats ber-URL sama, atau (b) mime penuh
    // warisan pra-C1; di luar itu tetap null.
    test('kembaran per-format ber-URL sama → codec + itag pulih',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      const k = TrackKey('ytmusic', 'trek-cache');
      await db.cacheStream(
          k,
          info(codec: 'opus', bitrate: 134209, itag: 251));
      final cached = await db.cachedStream(k);
      expect(cached, isNotNull);
      expect(cached!.codec, 'opus');
      expect(cached.itag, 251);
      expect(
          formatBadgeLabel(cached.codec, cached.bitrate), 'Opus · 134 kbps');
      await db.close();
    });

    test('mime penuh warisan pra-C1 → codec turun dari mime', () async {
      final db = AppDb();
      await db.openAt(':memory:');
      const k = TrackKey('ytmusic', 'trek-warisan');
      await db.cacheStream(
          k,
          StreamInfo(
            url: 'https://example.invalid/lama',
            mimeType: 'audio/webm; codecs="opus"',
            bitrate: 134209,
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
          ));
      final cached = await db.cachedStream(k);
      expect(cached, isNotNull);
      expect(cached!.codec, 'opus');
      await db.close();
    });

    test('tanpa kembaran dan mime polos → codec tetap null (jujur absen)',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      const k = TrackKey('ytmusic', 'trek-but');
      await db.cacheStream(k, info(bitrate: 134209));
      final cached = await db.cachedStream(k);
      expect(cached, isNotNull);
      expect(cached!.codec, isNull);
      expect(formatBadgeLabel(cached.codec, cached.bitrate), isNull);
      await db.close();
    });
  });
}

class _InstantDb extends AppDb {
  @override
  Future<T?> pref<T>(String key) async => null;
}
