import 'dart:convert';
import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/providers/ytmusic/innertube.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Ronde 8095 (C1) — Skema cache per-format.
/// Sumber kebenaran: builds/bukti-ronde-8095/RANCANG.md.

Map<String, dynamic> fixture(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;

StreamInfo info(String url,
        {int? itag,
        String? codec,
        String mime = 'audio/webm',
        int? bitrate = 128000,
        int? sampleRate,
        int? contentLength,
        DateTime? expiresAt}) =>
    StreamInfo(
      url: url,
      mimeType: mime,
      bitrate: bitrate,
      expiresAt:
          expiresAt ?? DateTime.now().add(const Duration(hours: 1)),
      itag: itag,
      codec: codec,
      sampleRate: sampleRate,
      contentLength: contentLength,
    );

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('(a) codecFromMime', () {
    test('ekstrak parameter codecs', () {
      expect(codecFromMime('audio/webm; codecs="opus"'), 'opus');
      expect(codecFromMime('audio/mp4; codecs="mp4a.40.2"'), 'mp4a.40.2');
    });

    test('tanpa parameter codecs → null; null → null', () {
      expect(codecFromMime('audio/webm'), isNull);
      expect(codecFromMime(null), isNull);
    });
  });

  group('(b) pickStreamFormat membawa identitas format', () {
    test('fixture player: itag/codec/sampleRate/contentLength terisi', () {
      final picked = pickStreamFormat(
          fixture('player_android.json'), StreamQuality.normal);
      expect(picked, isNotNull);
      // Kualitas normal (plafon 160k): tertinggi ≤ plafon di fixture
      // adalah itag 251 (opus 144895 bps, 48 kHz, 4300517 byte).
      expect(picked!.itag, 251);
      expect(picked.codec, 'opus');
      expect(picked.sampleRate, 48000);
      expect(picked.contentLength, 4300517);
      // mimeType tetap bentuk terpotong seperti perilaku lama.
      expect(picked.mimeType, 'audio/webm');
    });
  });

  group('(c) pickMuxedFallbackFormat membawa identitas format', () {
    test('fixture player: itag 18 dan codec tercatat', () {
      final fb = pickMuxedFallbackFormat(fixture('player_android.json'));
      expect(fb, isNotNull);
      expect(fb!.itag, 18);
      expect(fb.codec, 'avc1.42001E, mp4a.40.2');
      expect(fb.mimeType, 'video/mp4');
    });
  });

  group('(d) DB — stream_formats per-format', () {
    const k = TrackKey('ytmusic', 'trek1');
    const k2 = TrackKey('ytmusic', 'trek2');

    test(
        'dua format trek sama hidup berdampingan; slot warisan = terakhir',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      await db.cacheStream(
          k,
          info('https://contoh/251',
              itag: 251, codec: 'opus', sampleRate: 48000,
              contentLength: 4300517));
      await db.cacheStream(
          k,
          info('https://contoh/140',
              itag: 140,
              codec: 'mp4a.40.2',
              mime: 'audio/mp4',
              sampleRate: 44100,
              contentLength: 4106201));

      final formats = await db.cachedStreamFormats(k);
      expect(formats.map((f) => f.itag), containsAll([251, 140]));
      expect(formats.length, 2,
          reason: 'format kedua tidak menimpa format pertama');

      final f251 = await db.cachedStreamFormat(k, 251);
      expect(f251, isNotNull);
      expect(f251!.url, 'https://contoh/251');
      expect(f251.codec, 'opus');
      expect(f251.sampleRate, 48000);
      expect(f251.contentLength, 4300517);

      expect(await db.cachedStreamFormat(k, 999), isNull);

      // Slot stream_cache warisan tetap berisi hasil terakhir.
      final legacy = await db.cachedStream(k);
      expect(legacy, isNotNull);
      expect(legacy!.url, 'https://contoh/140');
      await db.close();
    });

    test('entri kedaluwarsa → null', () async {
      final db = AppDb();
      await db.openAt(':memory:');
      await db.cacheStream(
          k,
          info('https://contoh/lama',
              itag: 251,
              codec: 'opus',
              expiresAt:
                  DateTime.now().subtract(const Duration(minutes: 1))));
      expect(await db.cachedStreamFormat(k, 251), isNull);
      expect(await db.cachedStreamFormats(k), isEmpty);
      await db.close();
    });

    test('cacheStream warisan (itag null) tidak membuat baris format',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      await db.cacheStream(k, info('https://contoh/warisan'));
      expect(await db.cachedStreamFormats(k), isEmpty);
      expect((await db.cachedStream(k))!.url, 'https://contoh/warisan');
      await db.close();
    });

    test(
        'clearStreamCacheFor menghapus format trek itu, bukan trek lain',
        () async {
      final db = AppDb();
      await db.openAt(':memory:');
      await db.cacheStream(k, info('https://contoh/251', itag: 251));
      await db.cacheStream(k2, info('https://contoh/lain', itag: 140));
      await db.clearStreamCacheFor(k);
      expect(await db.cachedStreamFormats(k), isEmpty);
      expect(await db.cachedStream(k), isNull);
      expect((await db.cachedStreamFormats(k2)).single.itag, 140);
      await db.close();
    });
  });

  group('(e) migrasi v9 → v10 (kini berlanjut ke v11, Ronde 8103)', () {
    test(
        'versi akhir 11, data lama utuh, stream_formats kosong, '
        'kolom format download_items NULL di baris lama', () async {
      final dir = await Directory.systemTemp.createTemp('clai_mig10');
      final path = '${dir.path}/v9.db';
      final v9 = await databaseFactoryFfi.openDatabase(path,
          options: OpenDatabaseOptions(
            version: 9,
            onCreate: (d, v) async {
              await d.execute('''CREATE TABLE tracks (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL, title TEXT NOT NULL,
                artist_names TEXT NOT NULL, album_id TEXT, artist_ids TEXT, duration_ms INTEGER, artwork_url TEXT,
                is_explicit INTEGER NOT NULL DEFAULT 0, playable_ref TEXT NOT NULL, cached_at INTEGER NOT NULL,
                PRIMARY KEY (provider_id, provider_track_id))''');
              await d.execute('''CREATE TABLE download_items (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL, status TEXT NOT NULL,
                bytes_total INTEGER, bytes_done INTEGER NOT NULL DEFAULT 0, local_path TEXT, checksum TEXT,
                quality TEXT NOT NULL, PRIMARY KEY (provider_id, provider_track_id))''');
              await d.execute('''CREATE TABLE stream_cache (
                provider_id TEXT NOT NULL, provider_track_id TEXT NOT NULL, resolved_url TEXT NOT NULL,
                mime TEXT, bitrate INTEGER, expires_at INTEGER NOT NULL,
                PRIMARY KEY (provider_id, provider_track_id))''');
            },
          ));
      await v9.insert('tracks', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'title': 'Lagu Lama',
        'artist_names': 'Artis Lama',
        'album_id': null,
        'artist_ids': null,
        'duration_ms': 120000,
        'artwork_url': null,
        'is_explicit': 0,
        'playable_ref': 'lama1',
        'cached_at': 1,
      });
      await v9.insert('download_items', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'status': 'done',
        'bytes_total': 1000,
        'bytes_done': 1000,
        'local_path': '/tmp/lama.m4a',
        'checksum': null,
        'quality': 'normal',
      });
      await v9.insert('stream_cache', {
        'provider_id': 'ytmusic',
        'provider_track_id': 'lama1',
        'resolved_url': 'https://contoh/lama',
        'mime': 'audio/mp4',
        'bitrate': 128000,
        'expires_at':
            DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      });
      await v9.close();

      final db = AppDb();
      final d = await db.openAt(path);
      expect(await d.getVersion(), 14);
      expect(AppDb.schemaVersion, 14);

      final lama = await db.trackByKey(const TrackKey('ytmusic', 'lama1'));
      expect(lama, isNotNull);
      expect(lama!.title, 'Lagu Lama');

      final dl = await db.downloadItem(const TrackKey('ytmusic', 'lama1'));
      expect(dl, isNotNull);
      expect(dl!['status'], 'done');

      final cached =
          await db.cachedStream(const TrackKey('ytmusic', 'lama1'));
      expect(cached, isNotNull);
      expect(cached!.url, 'https://contoh/lama');

      final tables = await d.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='stream_formats'");
      expect(tables, isNotEmpty);
      final fmtRows = await d.query('stream_formats');
      expect(fmtRows, isEmpty);

      final cols = await d.rawQuery('PRAGMA table_info(download_items)');
      final colNames = cols.map((c) => c['name']).toList();
      expect(colNames, containsAll(['itag', 'codec', 'mime', 'format_bitrate']));
      expect(dl['itag'], isNull);
      expect(dl['codec'], isNull);
      expect(dl['mime'], isNull);
      expect(dl['format_bitrate'], isNull);
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  group('(f) saveDownloadItem dengan parameter format', () {
    test('itag/codec/mime/formatBitrate terbaca kembali persis', () async {
      final db = AppDb();
      await db.openAt(':memory:');
      const k = TrackKey('ytmusic', 'unduh1');
      await db.saveDownloadItem(k,
          status: 'done',
          bytesTotal: 4300517,
          bytesDone: 4300517,
          localPath: '/tmp/unduh1.webm',
          quality: 'normal',
          itag: 251,
          codec: 'opus',
          mime: 'audio/webm',
          formatBitrate: 144895);
      final row = await db.downloadItem(k);
      expect(row, isNotNull);
      expect(row!['itag'], 251);
      expect(row['codec'], 'opus');
      expect(row['mime'], 'audio/webm');
      expect(row['format_bitrate'], 144895);
      expect(row['status'], 'done');
      expect(row['quality'], 'normal');
      await db.close();
    });
  });
}
