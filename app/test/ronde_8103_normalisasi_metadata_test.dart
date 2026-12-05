import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/loudness_gain.dart';
import 'package:clai/providers/ytmusic/innertube.dart';
import 'package:clai/services/ambient_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Ronde 8103 (C2) — Normalisasi kenyaringan dari metadata.
/// Sumber kebenaran: builds/bukti-ronde-8103/RANCANG-8103.md.
/// Mengunci: matematika gain metadata (D1/D2), penguraian
/// playerConfig.audioConfig di kedua picker (D3), skema v11 +
/// pembersihan satu-kali track_gains (D4), dan predikat lingkup
/// pengukuran/Visualizer (D8/D9).

Map<String, dynamic> playerRes({
  Map<String, dynamic>? audioConfig,
  bool withConfig = true,
}) {
  return <String, dynamic>{
    'playabilityStatus': {'status': 'OK'},
    if (withConfig)
      'playerConfig': {
        if (audioConfig != null) 'audioConfig': audioConfig,
      },
    'streamingData': {
      'expiresInSeconds': 21600,
      'adaptiveFormats': [
        {
          'itag': 251,
          'mimeType': 'audio/webm; codecs="opus"',
          'bitrate': 149628,
          'audioSampleRate': '48000',
          'contentLength': '5184483',
          'url': 'https://contoh/251',
        },
        {
          'itag': 140,
          'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
          'bitrate': 131072,
          'audioSampleRate': '44100',
          'contentLength': '4300517',
          'url': 'https://contoh/140',
        },
      ],
      'formats': [
        {
          'itag': 18,
          'mimeType': 'video/mp4; codecs="avc1.42001E, mp4a.40.2"',
          'bitrate': 162246,
          'audioSampleRate': '44100',
          'contentLength': '5253155',
          'url': 'https://contoh/18',
        },
      ],
    },
  };
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('(a) matematika loudness metadata (D1/D2)', () {
    test('perceptualLoudnessDb selalu menang atas loudnessDb', () {
      expect(
          measuredLufsFromMetadata(
              loudnessDb: -1.0, perceptualLoudnessDb: -12.5),
          -12.5);
    });

    test('loudnessDb saja → dikonversi lewat rujukan −7 LUFS', () {
      expect(measuredLufsFromMetadata(loudnessDb: -1.0), -8.0);
      expect(measuredLufsFromMetadata(loudnessDb: 0.0), -7.0);
      expect(measuredLufsFromMetadata(loudnessDb: -13.5), -20.5);
    });

    test('keduanya absen → null (tidak dinormalisasi)', () {
      expect(measuredLufsFromMetadata(), isNull);
      expect(gainFromMetadataLoudness(null), isNull);
      expect(metadataGainFor(null), isNull);
    });

    test('gain: terukur di target → 1.0; lebih keras → dipotong', () {
      expect(gainFromMetadataLoudness(-14.0), closeTo(1.0, 1e-9));
      // −8 LUFS: selisih −6 dB → faktor ≈ 0.501.
      expect(gainFromMetadataLoudness(-8.0), closeTo(0.5012, 0.001));
      // 0 LUFS: selisih −14 dB (di dalam jepit) → ≈ 0.1995.
      expect(gainFromMetadataLoudness(0.0), closeTo(0.1995, 0.001));
    });

    test('gain dijepit asimetris: naik maks +3 dB, potong maks −15 dB', () {
      // −30 LUFS: selisih +16 dB → dijepit +3 dB ≈ 1.4125.
      expect(gainFromMetadataLoudness(-30.0), closeTo(1.4125, 0.001));
      // +10 LUFS: selisih −24 dB → dijepit −15 dB ≈ 0.1778.
      expect(gainFromMetadataLoudness(10.0), closeTo(0.1778, 0.001));
    });

    test('metadataGainFor membaca catatan StreamInfo', () {
      final info = StreamInfo(
        url: 'https://contoh/x',
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
        loudnessDb: -1.0,
      );
      // loudnessDb −1 → terukur −8 LUFS → faktor ≈ 0.501.
      expect(metadataGainFor(info), closeTo(0.5012, 0.001));
      final tanpa = StreamInfo(
        url: 'https://contoh/y',
        mimeType: 'audio/webm',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
      expect(metadataGainFor(tanpa), isNull);
    });
  });

  group('(b) penguraian playerConfig.audioConfig (D3)', () {
    test('pickStreamFormat membawa kedua nilai loudness', () {
      final info = pickStreamFormat(
          playerRes(audioConfig: {
            'loudnessDb': -8.24,
            'perceptualLoudnessDb': -15.24,
            'enablePerceptualLoudness': true,
          }),
          StreamQuality.normal);
      expect(info, isNotNull);
      expect(info!.loudnessDb, -8.24);
      expect(info.perceptualLoudnessDb, -15.24);
    });

    test('pickMuxedFallbackFormat membawa nilai yang sama (sifat trek)', () {
      final info = pickMuxedFallbackFormat(playerRes(audioConfig: {
        'loudnessDb': -8.24,
        'perceptualLoudnessDb': -15.24,
      }));
      expect(info, isNotNull);
      expect(info!.itag, 18);
      expect(info.loudnessDb, -8.24);
      expect(info.perceptualLoudnessDb, -15.24);
    });

    test('tanpa playerConfig → loudness null, pemilihan tetap jalan', () {
      final info = pickStreamFormat(
          playerRes(withConfig: false), StreamQuality.normal);
      expect(info, isNotNull);
      expect(info!.loudnessDb, isNull);
      expect(info.perceptualLoudnessDb, isNull);
    });

    test('audioConfig parsial: hanya loudnessDb (bentuk String tertoleransi)',
        () {
      final loud = loudnessFromPlayerResponse(
          playerRes(audioConfig: {'loudnessDb': '-3.5'}));
      expect(loud.loudnessDb, -3.5);
      expect(loud.perceptualLoudnessDb, isNull);
    });

    test('audioConfig kosong / bentuk aneh → null, tidak melempar', () {
      expect(
          loudnessFromPlayerResponse(playerRes(audioConfig: const {}))
              .loudnessDb,
          isNull);
      final aneh = playerRes();
      aneh['playerConfig'] = {'audioConfig': 'bukan-peta'};
      expect(loudnessFromPlayerResponse(aneh).loudnessDb, isNull);
      expect(loudnessFromPlayerResponse(const {}).loudnessDb, isNull);
    });
  });

  group('(c) predikat lingkup (D8/D9)', () {
    test('loudnessMeasurableFor: hanya berkas lokal', () {
      expect(loudnessMeasurableFor(const TrackKey('local', 'a')), isTrue);
      expect(loudnessMeasurableFor(const TrackKey('ytmusic', 'a')), isFalse);
    });

    test('normalizationWantsVisualizer: nyala DAN lokal', () {
      expect(
          normalizationWantsVisualizer(
              normalizationOn: true, currentProviderId: 'local'),
          isTrue);
      expect(
          normalizationWantsVisualizer(
              normalizationOn: true, currentProviderId: 'ytmusic'),
          isFalse);
      expect(
          normalizationWantsVisualizer(
              normalizationOn: false, currentProviderId: 'local'),
          isFalse);
      expect(
          normalizationWantsVisualizer(
              normalizationOn: true, currentProviderId: null),
          isFalse);
    });
  });

  group('(d) skema v11 + saveDownloadItem loudness (D4)', () {
    test('skema segar versi 11 dengan kolom loudness download_items',
        () async {
      final db = AppDb();
      final d = await db.openAt(':memory:');
      expect(await d.getVersion(), 14);
      expect(AppDb.schemaVersion, 14);
      final cols = await d.rawQuery('PRAGMA table_info(download_items)');
      final names = cols.map((c) => c['name']).toSet();
      expect(names, containsAll(['loudness_db', 'perceptual_loudness_db']));
      await db.close();
    });

    test('saveDownloadItem dengan loudness → downloadLoudness terbaca',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      const k = TrackKey('ytmusic', 'unduh-loud');
      await db.saveDownloadItem(k,
          status: 'done',
          bytesTotal: 5184483,
          bytesDone: 5184483,
          localPath: '/tmp/unduh-loud.webm',
          quality: 'normal',
          itag: 251,
          codec: 'opus',
          mime: 'audio/webm',
          formatBitrate: 149628,
          loudnessDb: -8.24,
          perceptualLoudnessDb: -15.24);
      final loud = await db.downloadLoudness(k);
      expect(loud, isNotNull);
      expect(loud!.loudnessDb, -8.24);
      expect(loud.perceptualLoudnessDb, -15.24);
      // Baris tanpa loudness & kunci tanpa baris → null.
      const k2 = TrackKey('ytmusic', 'unduh-tanpa');
      await db.saveDownloadItem(k2,
          status: 'done', bytesDone: 1, quality: 'normal');
      expect(await db.downloadLoudness(k2), isNull);
      expect(
          await db.downloadLoudness(const TrackKey('ytmusic', 'tak-ada')),
          isNull);
      await db.close();
    });

    test(
        'migrasi v10 → v11: kolom muncul, baris lama utuh, '
        'track_gains DIKOSONGKAN sekali, stream_formats utuh', () async {
      final dir = await Directory.systemTemp.createTemp('clai_mig11');
      final path = '${dir.path}/v10.db';
      final v10 = await databaseFactoryFfi.openDatabase(path,
          options: OpenDatabaseOptions(
            version: 10,
            onCreate: (d, v) async {
              await d.execute('''CREATE TABLE download_items (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL, status TEXT NOT NULL,
                bytes_total INTEGER, bytes_done INTEGER NOT NULL DEFAULT 0, local_path TEXT, checksum TEXT,
                quality TEXT NOT NULL, itag INTEGER, codec TEXT, mime TEXT, format_bitrate INTEGER,
                PRIMARY KEY (provider_id, provider_track_id))''');
              await d.execute('''CREATE TABLE stream_formats (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL,
                itag INTEGER NOT NULL,
                codec TEXT, mime TEXT, bitrate INTEGER, sample_rate INTEGER,
                content_length INTEGER, loudness_db REAL, perceptual_loudness_db REAL,
                resolved_url TEXT, expires_at INTEGER, updated_at INTEGER NOT NULL,
                PRIMARY KEY (provider_id, provider_track_id, itag))''');
              await d.execute('''CREATE TABLE track_gains (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL,
                gain REAL NOT NULL, updated_at INTEGER NOT NULL,
                PRIMARY KEY (provider_id, provider_track_id))''');
              await d.execute('''CREATE TABLE stream_cache (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL, resolved_url TEXT NOT NULL,
                mime TEXT, bitrate INTEGER, expires_at INTEGER NOT NULL,
                PRIMARY KEY (provider_id, provider_track_id))''');
            },
          ));
      // Gain BASI warisan (yang wajib dibersihkan migrasi ini):
      await v10.insert('track_gains', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'gain': 2.5,
        'updated_at': 1,
      });
      await v10.insert('track_gains', {
        'provider_id': 'local',
        'provider_track_id': 'lokal1',
        'gain': 0.5,
        'updated_at': 1,
      });
      await v10.insert('download_items', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'status': 'done',
        'bytes_total': 1000,
        'bytes_done': 1000,
        'local_path': '/tmp/lama.m4a',
        'checksum': null,
        'quality': 'normal',
        'itag': 140,
        'codec': 'mp4a.40.2',
        'mime': 'audio/mp4',
        'format_bitrate': 131072,
      });
      await v10.insert('stream_formats', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'itag': 251,
        'codec': 'opus',
        'mime': 'audio/webm',
        'bitrate': 149628,
        'sample_rate': 48000,
        'content_length': 5184483,
        'loudness_db': -8.24,
        'perceptual_loudness_db': -15.24,
        'resolved_url': 'https://contoh/251',
        'expires_at':
            DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        'updated_at': 1,
      });
      await v10.close();

      final db = AppDb();
      final d = await db.openAt(path);
      expect(await d.getVersion(), 14);

      // Pembersihan T4 terbukti: tabel kosong sesudah migrasi.
      final gains = await d.query('track_gains');
      expect(gains, isEmpty,
          reason: 'gain basi warisan wajib dikosongkan sekali oleh migrasi');

      // Baris unduhan lama utuh; kolom loudness barunya NULL (jujur absen).
      final dl = await db.downloadItem(const TrackKey('ytmusic', 'lama1'));
      expect(dl, isNotNull);
      expect(dl!['itag'], 140);
      expect(dl['loudness_db'], isNull);
      expect(dl['perceptual_loudness_db'], isNull);
      expect(await db.downloadLoudness(const TrackKey('ytmusic', 'lama1')),
          isNull);

      // stream_formats tidak disentuh migrasi.
      final fmts =
          await db.cachedStreamFormats(const TrackKey('ytmusic', 'lama1'));
      expect(fmts, hasLength(1));
      expect(fmts.single.loudnessDb, -8.24);
      expect(fmts.single.perceptualLoudnessDb, -15.24);
      await db.close();
      await dir.delete(recursive: true);
    });
  });
}
