// Ronde C3 (AutoEQ, kandidat 8110) — tes pengunci.
//
// Dua lapis seperti pola C4 (paket_c_butir1_c4_test):
// (1) Perilaku runtime logika MURNI: matematika kurva §3, resolver
//     §6 (5 kasus), serialisasi kurva pulang-pergi.
// (2) Kontrak kabel sumber (bodyBetween): handler memakai resolver
//     di jalur sesi-baru, pramuat crossfade hanya menyentuh sesi
//     diam, analyzer meneruskan bandFreqsHz, natif membaca
//     bandFreqsHz dan mengembalikan bandDb, DB v14 terdaftar.
// (3) Migrasi dengan pola app_db_test (sqflite_ffi): berkas versi 12
//     dibuka lewat AppDb — baris lama utuh, tabel track_autoeq lahir
//     dan bisa dipakai (v12→v14); berkas versi 13 — baris
//     track_autoeq TERHAPUS oleh invalidasi v14 (Perbaikan C3-1:
//     kurva kandidat 8110 dihitung dengan matematika cacat),
//     sedangkan tabel & baris lain utuh (v13→v14).
import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/autoeq_curve.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  group('C3 — matematika kurva (RANCANG §3)', () {
    test('spektrum datar → semua gain 0', () {
      expect(AutoEqCurve.computeGainsMb([-20, -20, -20, -20, -20]),
          [0, 0, 0, 0, 0]);
      expect(AutoEqCurve.computeGainsMb([-7.5, -7.5]), [0, 0]);
    });

    test('daftar kosong → daftar kosong', () {
      expect(AutoEqCurve.computeGainsMb(const []), isEmpty);
    });

    test('spektrum miring bas → tanda & urutan benar', () {
      // Bas berat di kiri: pita rendah diturunkan, pita tinggi
      // dinaikkan, monoton naik.
      final gains = AutoEqCurve.computeGainsMb([0, -10, -20]);
      expect(gains, [-600, 0, 600]);
      for (var i = 1; i < gains.length; i++) {
        expect(gains[i], greaterThanOrEqualTo(gains[i - 1]));
      }
    });

    test('jepit ±600 mB pada masukan ekstrem', () {
      final gains = AutoEqCurve.computeGainsMb([0, -100]);
      expect(gains, [-600, 600]);
    });

    test('pembulatan ke kelipatan 10 mB terdekat', () {
      // Sasaran −1,234 dB: gain = ∓123,4 mB → ∓120 mB.
      final gains = AutoEqCurve.computeGainsMb([0, -2.468]);
      expect(gains, [-120, 120]);
      for (final g in AutoEqCurve.computeGainsMb([-3.7, -9.1, -20.9, 0])) {
        expect(g % 10, 0);
      }
    });
  });

  group('C3 — resolver (RANCANG §6, 5 kasus)', () {
    const freqs = [60, 230, 910, 3600, 14000];
    const curve = AutoEqCurve(
      gainsMb: [300, 100, 0, -100, -300],
      freqsHz: freqs,
    );
    AutoEqResolution run({
      bool master = true,
      bool auto = true,
      AutoEqCurve? c = curve,
      List<int> cur = freqs,
    }) =>
        AutoEqResolver.resolve(
          masterEnabled: master,
          autoEnabled: auto,
          curve: c,
          currentFreqsHz: cur,
          manualPreset: 2,
          manualBands: const [10, 20, 30, 40, 50],
        );

    test('kasus 1: induk mati → mati', () {
      final r = run(master: false);
      expect(r.source, AutoEqSource.mati);
    });

    test('kasus 2: auto mati → manual tersimpan', () {
      final r = run(auto: false);
      expect(r.source, AutoEqSource.manual);
      expect(r.preset, 2);
      expect(r.bandLevels, [10, 20, 30, 40, 50]);
    });

    test('kasus 3: auto + kurva cocok → otomatis (preset −1 + kurva)', () {
      final r = run();
      expect(r.source, AutoEqSource.otomatis);
      expect(r.preset, -1);
      expect(r.bandLevels, [300, 100, 0, -100, -300]);
    });

    test('kasus 4: auto tanpa kurva → manual', () {
      final r = run(c: null);
      expect(r.source, AutoEqSource.manual);
      expect(r.preset, 2);
    });

    test('kasus 5: frekuensi tak cocok → manual', () {
      final r = run(cur: const [31, 62, 125, 250, 500]);
      expect(r.source, AutoEqSource.manual);
      // Urutan berbeda pun tak cocok (daftar harus persis sama).
      final r2 = run(cur: const [230, 60, 910, 3600, 14000]);
      expect(r2.source, AutoEqSource.manual);
    });
  });

  group('C3 — serialisasi kurva pulang-pergi', () {
    test('JSON pulang-pergi persis', () {
      const curve = AutoEqCurve(
        gainsMb: [600, -120, 0, 45 * 10, -600],
        freqsHz: [60, 230, 910, 3600, 14000],
      );
      final back = AutoEqCurve.tryFromJsonString(curve.toJsonString());
      expect(back, curve);
      expect(back!.gainsMb, curve.gainsMb);
      expect(back.freqsHz, curve.freqsHz);
    });

    test('JSON rusak / bentuk salah → null, bukan lemparan', () {
      expect(AutoEqCurve.tryFromJsonString(null), isNull);
      expect(AutoEqCurve.tryFromJsonString(''), isNull);
      expect(AutoEqCurve.tryFromJsonString('{rusak'), isNull);
      expect(AutoEqCurve.tryFromJsonString('{"gains":[1]}'), isNull);
      expect(
        AutoEqCurve.tryFromJsonString('{"gains":[1,2],"freqs":[60]}'),
        isNull,
        reason: 'panjang gains/freqs tak sama = kurva tidak sah',
      );
    });
  });

  group('C3 — kontrak sumber', () {
    final handlerSrc =
        File('lib/player/audio_handler.dart').readAsStringSync();
    final analyzerSrc =
        File('lib/services/silence_analyzer.dart').readAsStringSync();
    final nativeSrc = File(
      'android/app/src/main/kotlin/com/riyanzakaria/clai/MainActivity.kt',
    ).readAsStringSync();
    final dbSrc = File('lib/data/app_db.dart').readAsStringSync();

    String bodyBetween(String src, String startMarker, String endMarker) {
      final start = src.indexOf(startMarker);
      if (start < 0) throw StateError('$startMarker tidak ditemukan');
      final end = src.indexOf(endMarker, start);
      if (end <= start) {
        throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
      }
      return src.substring(start, end);
    }

    test('handler: _applyEqToSession pembungkus resolver jalur sesi-baru',
        () {
      final wrapper = bodyBetween(
        handlerSrc,
        'Future<void> _applyEqToSession',
        'Track? _trackForKey',
      );
      expect(wrapper, contains('_applyEffectiveEqToSession(sessionId)'));
      final eff = bodyBetween(
        handlerSrc,
        'Future<void> _applyEffectiveEqToSession',
        'Future<void> _autoEqOnTrackStarted',
      );
      expect(eff, contains('AutoEqResolver.resolve('));
      expect(eff, contains('AutoEqSource.otomatis'));
    });

    test('handler: pramuat crossfade HANYA sesi pemain diam', () {
      final preload = bodyBetween(
        handlerSrc,
        'Future<void> _xfPreload',
        'void _xfStartRamp',
      );
      expect(
        preload,
        contains('unawaited(_autoEqOnTrackStarted(next, idleOnly: true));'),
      );
      final hook = bodyBetween(
        handlerSrc,
        'Future<void> _autoEqOnTrackStarted',
        'Future<void> _autoEqEnsureAndApply',
      );
      expect(hook, contains('_idlePlayer.androidAudioSessionId'));
      expect(hook, contains('if (!autoEqEnabled || idleOnly) return;'));
    });

    test('handler: penyelesaian tengah-putaran menerapkan + log', () {
      final done = bodyBetween(
        handlerSrc,
        'Future<void> _autoEqEnsureAndApply',
        '/// Pelacak sesi per pemain',
      );
      expect(done, contains('silenceAnalyzer.ensureAutoEq('));
      expect(done, contains("'autoeq-diterapkan'"));
      expect(done, contains('engine.current?.key != t.key'));
    });

    test('analyzer meneruskan bandFreqsHz + ensureAutoEq berpenjaga', () {
      expect(analyzerSrc, contains("'bandFreqsHz': bandFreqsHz"));
      expect(analyzerSrc, contains('Future<bool> ensureAutoEq('));
      expect(analyzerSrc, contains('AutoEqCurve.computeGainsMb(bandDb)'));
      expect(analyzerSrc, contains("'autoeq-tak-cukup-data'"));
      expect(analyzerSrc, contains("'autoeq-analisis-gagal'"));
    });

    test('natif membaca bandFreqsHz dan mengembalikan bandDb', () {
      expect(nativeSrc, contains('call.argument<List<Int>>("bandFreqsHz")'));
      expect(nativeSrc, contains('out["bandDb"]'));
      expect(nativeSrc, contains('out["bandWindows"]'));
      expect(nativeSrc, contains('fftBandPowers('));
    });

    test('DB v14 terdaftar (skema + migrasi + buat-baru + invalidasi)',
        () {
      expect(dbSrc, contains('static const schemaVersion = 14;'));
      expect(dbSrc, contains('if (oldV < 13)'));
      expect(dbSrc, contains('CREATE TABLE IF NOT EXISTS track_autoeq'));
      expect(dbSrc, contains('_createF13Tables(b);'));
      // v14 = invalidasi cache AutoEQ (Perbaikan C3-1).
      expect(dbSrc, contains('if (oldV < 14)'));
      expect(dbSrc, contains("await d.execute('DELETE FROM track_autoeq');"));
    });

    test('natif: bandDb tanpa jepit langit-langit, tepi & Hann benar',
        () {
      // Perbaikan C3-1 butir 1: langit-langit 0 dB dibuang, hanya
      // lantai −96 yang dipertahankan.
      expect(
        nativeSrc,
        contains('(10 * log10(avg)).coerceAtLeast(-96.0)'),
      );
      expect(
        nativeSrc,
        isNot(contains('(10 * log10(avg)).coerceIn(-96.0, 0.0)')),
      );
      // Butir 2: tepi luar atas min(20 kHz, Nyquist).
      expect(
        nativeSrc,
        contains('e[bandCount] = min(20000.0, sampleRate / 2.0)'),
      );
      // Butir 3: penyebut Hann memakai n (sampel yang benar-benar
      // mengisi bingkai), bukan count.
      expect(nativeSrc, contains('cos(2.0 * Math.PI * i / (n - 1))'));
    });
  });

  group('C3 — migrasi DB (pola app_db_test)', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('v12→v14: baris v12 utuh; track_autoeq lahir & pulang-pergi',
        () async {
      final dir = await Directory.systemTemp.createTemp('clai_mig13');
      final path = '${dir.path}/v12.db';
      final v12 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 12,
          onCreate: (d, v) async {
            await d.execute(
              'CREATE TABLE user_prefs (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, schema_v INTEGER NOT NULL)',
            );
            await d.execute('''CREATE TABLE track_silence (
              provider_id TEXT, provider_track_id TEXT,
              duration_ms INTEGER, windows BLOB, file_size INTEGER,
              file_mtime INTEGER, analyzed_at INTEGER,
              PRIMARY KEY (provider_id, provider_track_id))''');
          },
        ),
      );
      await v12.insert('user_prefs', {
        'key': 'audiofx.enabled',
        'value_json': 'true',
        'schema_v': 1,
      });
      await v12.insert('track_silence', {
        'provider_id': 'local',
        'provider_track_id': 'lagu1',
        'duration_ms': 1000,
        'file_size': 42,
        'file_mtime': 7,
        'analyzed_at': 1,
      });
      await v12.close();

      final db = AppDb();
      final d = await db.openAt(path);
      expect(await d.getVersion(), 14);
      expect(await db.pref<bool>('audiofx.enabled'), isTrue);
      final sil = await db.trackSilence(const TrackKey('local', 'lagu1'));
      expect(sil, isNotNull);
      expect(sil!.durationMs, 1000);

      const key = TrackKey('local', 'lagu1');
      expect(await db.trackAutoEq(key), isNull);
      await db.saveTrackAutoEq(
        key,
        gainsMb: const [100, -200, 0],
        freqsHz: const [60, 230, 910],
        fileSize: 42,
        fileMtime: 7,
      );
      final row = await db.trackAutoEq(key);
      expect(row, isNotNull);
      expect(row!.gainsMb, [100, -200, 0]);
      expect(row.freqsHz, [60, 230, 910]);
      expect(row.fileSize, 42);
      expect(row.fileMtime, 7);
      await db.close();
      await dir.delete(recursive: true);
    });

    test('v13→v14: baris track_autoeq TERHAPUS, tabel & baris lain utuh',
        () async {
      final dir = await Directory.systemTemp.createTemp('clai_mig14');
      final path = '${dir.path}/v13.db';
      final v13 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 13,
          onCreate: (d, v) async {
            await d.execute(
              'CREATE TABLE user_prefs (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, schema_v INTEGER NOT NULL)',
            );
            await d.execute('''CREATE TABLE track_silence (
              provider_id TEXT, provider_track_id TEXT,
              duration_ms INTEGER, windows BLOB, file_size INTEGER,
              file_mtime INTEGER, analyzed_at INTEGER,
              PRIMARY KEY (provider_id, provider_track_id))''');
            await d.execute('''CREATE TABLE track_teachings (
              provider_id TEXT, provider_track_id TEXT,
              mode TEXT, regions_json TEXT, updated_at INTEGER,
              PRIMARY KEY (provider_id, provider_track_id))''');
            await d.execute('''CREATE TABLE track_autoeq (
              provider_id TEXT, provider_track_id TEXT,
              gains_mb TEXT, freqs_hz TEXT,
              file_size INTEGER, file_mtime INTEGER, computed_at INTEGER,
              PRIMARY KEY (provider_id, provider_track_id))''');
          },
        ),
      );
      await v13.insert('user_prefs', {
        'key': 'audiofx.enabled',
        'value_json': 'true',
        'schema_v': 1,
      });
      await v13.insert('track_silence', {
        'provider_id': 'local',
        'provider_track_id': 'lagu1',
        'duration_ms': 1000,
        'file_size': 42,
        'file_mtime': 7,
        'analyzed_at': 1,
      });
      await v13.insert('track_teachings', {
        'provider_id': 'local',
        'provider_track_id': 'lagu1',
        'mode': 'manual',
        'regions_json': '[]',
        'updated_at': 9,
      });
      // Kurva "cacat" ala kandidat 8110 yang wajib gugur di v14.
      await v13.insert('track_autoeq', {
        'provider_id': 'local',
        'provider_track_id': 'lagu1',
        'gains_mb': '[-250,-250,-250,-250,600]',
        'freqs_hz': '[60,230,910,3600,14000]',
        'file_size': 42,
        'file_mtime': 7,
        'computed_at': 1,
      });
      await v13.close();

      final db = AppDb();
      final d = await db.openAt(path);
      expect(await d.getVersion(), 14);

      // Cache AutoEQ terinvalidasi: baris lama hilang, tabel tetap
      // ada dan bisa dipakai ulang untuk hitung-ulang.
      const key = TrackKey('local', 'lagu1');
      expect(await db.trackAutoEq(key), isNull);
      final autoeqRows = await d.query('track_autoeq');
      expect(autoeqRows, isEmpty);

      // Data lain utuh: pref, analisis hening, ajaran potong.
      expect(await db.pref<bool>('audiofx.enabled'), isTrue);
      final sil = await db.trackSilence(key);
      expect(sil, isNotNull);
      expect(sil!.durationMs, 1000);
      final teachings = await d.query('track_teachings');
      expect(teachings, hasLength(1));
      expect(teachings.first['mode'], 'manual');

      await db.close();
      await dir.delete(recursive: true);
    });
  });
}
