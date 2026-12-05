import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/silence_plan.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Jendela sintetis: [loud] dB = bunyi hidup, sisanya hening -90 dB.
List<double> windows({
  required int total,
  List<(int, int)> silentRanges = const [],
  double loudDb = -20,
  double silentDb = -90,
}) {
  final out = List<double>.filled(total, loudDb);
  for (final (s, e) in silentRanges) {
    for (var i = s; i < e && i < total; i++) {
      out[i] = silentDb;
    }
  }
  return out;
}

void main() {
  group('deteksi potong hening', () {
    test('kepala panjang: bantalan 200 ms persis', () {
      final det = detectSilencePlan(
        windows(total: 130, silentRanges: [(0, 30)]),
        SilenceSensitivity.medium,
      );
      expect(det.rejected, isFalse);
      expect(det.regions, [
        const SilenceRegion(startMs: 0, endMs: 2800, kind: SilenceKind.head),
      ]);
    });

    test('ekor panjang: bantalan 200 ms persis', () {
      final det = detectSilencePlan(
        windows(total: 130, silentRanges: [(100, 130)]),
        SilenceSensitivity.medium,
      );
      expect(det.regions, [
        const SilenceRegion(
          startMs: 10200,
          endMs: 13000,
          kind: SilenceKind.tail,
        ),
      ]);
    });

    test('hening tengah: bantalan 150 ms dua sisi persis', () {
      final det = detectSilencePlan(
        windows(total: 120, silentRanges: [(50, 70)]),
        SilenceSensitivity.medium,
      );
      expect(det.regions, [
        const SilenceRegion(
          startMs: 5150,
          endMs: 6850,
          kind: SilenceKind.middle,
        ),
      ]);
    });

    test('tanpa hening: nol daerah', () {
      final det = detectSilencePlan(
        windows(total: 100),
        SilenceSensitivity.high,
      );
      expect(det.regions, isEmpty);
      expect(det.rejected, isFalse);
    });

    test('pelan-hidup -35 dB kontinu: nol potong di semua kepekaan', () {
      for (final s in SilenceSensitivity.values) {
        final det = detectSilencePlan(List<double>.filled(200, -35), s);
        expect(det.regions, isEmpty, reason: 'kepekaan $s');
        expect(det.rejected, isFalse, reason: 'kepekaan $s');
      }
    });

    test('seluruhnya hening: ditolak', () {
      final det = detectSilencePlan(
        List<double>.filled(100, -90),
        SilenceSensitivity.medium,
      );
      expect(det.rejected, isTrue);
      expect(det.regions, isEmpty);
    });

    test('total potong > 40%: ditolak', () {
      // 1 dtk hidup, 5 dtk hening tengah, 1 dtk hidup (total 7 dtk).
      final det = detectSilencePlan(
        windows(total: 70, silentRanges: [(10, 60)]),
        SilenceSensitivity.medium,
      );
      expect(det.rejected, isTrue);
      expect(det.regions, isEmpty);
    });

    test('toleransi satu jendela liar di tengah rentang', () {
      final w = windows(total: 120, silentRanges: [(50, 70)]);
      w[60] = -20; // satu jendela liar di tengah rentang hening
      final det = detectSilencePlan(w, SilenceSensitivity.medium);
      expect(det.regions, [
        const SilenceRegion(
          startMs: 5150,
          endMs: 6850,
          kind: SilenceKind.middle,
        ),
      ]);
    });

    test('hening di bawah durasi minimum kepekaan tidak dipotong', () {
      // 1 dtk hening tengah: di bawah minimum Sedang (1500 ms).
      final det = detectSilencePlan(
        windows(total: 120, silentRanges: [(50, 60)]),
        SilenceSensitivity.medium,
      );
      expect(det.regions, isEmpty);
      // Tetapi cukup untuk Tinggi (1000 ms) — sisa efektifnya
      // 1000-300=700 >= 400, jadi dipotong.
      final detHigh = detectSilencePlan(
        windows(total: 120, silentRanges: [(50, 60)]),
        SilenceSensitivity.high,
      );
      expect(detHigh.regions, [
        const SilenceRegion(
          startMs: 5150,
          endMs: 5850,
          kind: SilenceKind.middle,
        ),
      ]);
    });

    test('peta kepekaan: ambang & minimum sesuai RANCANG', () {
      expect(SilenceSensitivity.low.thresholdDb, -50);
      expect(SilenceSensitivity.low.minSilenceMs, 2500);
      expect(SilenceSensitivity.medium.thresholdDb, -45);
      expect(SilenceSensitivity.medium.minSilenceMs, 1500);
      expect(SilenceSensitivity.high.thresholdDb, -40);
      expect(SilenceSensitivity.high.minSilenceMs, 1000);
    });
  });

  group('resolusi ajaran', () {
    const auto = [
      SilenceRegion(startMs: 0, endMs: 2800, kind: SilenceKind.head),
    ];
    const manual = [
      SilenceRegion(startMs: 1000, endMs: 3000, kind: SilenceKind.middle),
    ];

    test('ajaran manual menang mutlak atas otomatis', () {
      final plan = resolveEffectivePlan(
        teachingMode: 'manual',
        teachingRegionsJson: encodeRegionsJson(manual),
        autoRegions: auto,
      );
      expect(plan.regions, manual);
      expect(plan.source, 'ajaran');
      expect(plan.teachingCorrupted, isFalse);
    });

    test('mode bebas: kosong', () {
      final plan = resolveEffectivePlan(
        teachingMode: 'bebas',
        teachingRegionsJson: null,
        autoRegions: auto,
      );
      expect(plan.regions, isEmpty);
      expect(plan.source, 'bebas');
    });

    test('ajaran rusak: kosong + penanda, BUKAN jatuh ke otomatis', () {
      final plan = resolveEffectivePlan(
        teachingMode: 'manual',
        teachingRegionsJson: '{bukan json',
        autoRegions: auto,
      );
      expect(plan.regions, isEmpty);
      expect(plan.teachingCorrupted, isTrue);
      expect(plan.source, 'rusak');
    });

    test('tanpa ajaran: otomatis berlaku', () {
      final plan = resolveEffectivePlan(
        teachingMode: null,
        teachingRegionsJson: null,
        autoRegions: auto,
      );
      expect(plan.regions, auto);
      expect(plan.source, 'otomatis');
    });
  });

  group('predikat pemantau', () {
    const region = SilenceRegion(
      startMs: 5000,
      endMs: 7000,
      kind: SilenceKind.middle,
    );

    test('lintas-masuk oleh putar menembak', () {
      expect(
        silenceCrossingFires(
          prevMs: 4800,
          nowMs: 5100,
          elapsedMs: 200,
          region: region,
        ),
        isTrue,
      );
    });

    test('seek pengguna ke dalam daerah tidak menembak', () {
      // Lompatan posisi jauh melebihi waktu berlalu = seek.
      expect(
        silenceCrossingFires(
          prevMs: 1000,
          nowMs: 6000,
          elapsedMs: 200,
          region: region,
        ),
        isFalse,
      );
    });

    test('posisi sudah di dalam daerah sejak awal tidak menembak ulang', () {
      expect(
        silenceCrossingFires(
          prevMs: 5500,
          nowMs: 5700,
          elapsedMs: 200,
          region: region,
        ),
        isFalse,
      );
    });
  });

  group('kuantisasi jendela int8', () {
    test('pulang-pergi persis untuk nilai terkuantisasi', () {
      final src = [-96.0, -45.0, -1.0, 0.0, -50.4, -49.6];
      final bytes = encodeWindowsDb(src);
      final back = decodeWindowsDb(bytes);
      expect(back, [-96.0, -45.0, -1.0, 0.0, -50.0, -50.0]);
    });

    test('nilai di luar rentang dijepit [-96, 0]', () {
      expect(quantizeWindowDb(-120), -96);
      expect(quantizeWindowDb(12), 0);
      expect(quantizeWindowDb(double.nan), -96);
    });
  });

  group('migrasi v12', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('fixture v11 → upgrade: dua tabel lahir, baris lama utuh', () async {
      final dir = await Directory.systemTemp.createTemp('clai_mig12');
      final path = '${dir.path}/v11.db';
      final v11 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 11,
          onCreate: (d, v) async {
            await d.execute(
              'CREATE TABLE user_prefs (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, schema_v INTEGER NOT NULL)',
            );
          },
        ),
      );
      await v11.insert('user_prefs', {
        'key': 'silence.enabled',
        'value_json': 'true',
        'schema_v': 1,
      });
      await v11.close();

      final db = AppDb();
      final d = await db.openAt(path);
      expect(await d.getVersion(), 14);
      expect(AppDb.schemaVersion, 14);
      expect(await db.pref<bool>('silence.enabled'), isTrue);
      final tables = await d.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('track_silence','track_teachings')",
      );
      expect(tables.map((r) => r['name']).toSet(), {
        'track_silence',
        'track_teachings',
      });

      // Baca/tulis kedua tabel lewat metode AppDb.
      const k = TrackKey('local', 'lagu-1');
      await db.saveTrackTeaching(
        k,
        mode: 'manual',
        regionsJson: encodeRegionsJson(const [
          SilenceRegion(startMs: 0, endMs: 900, kind: SilenceKind.head),
        ]),
      );
      final teaching = await db.trackTeaching(k);
      expect(teaching?.mode, 'manual');
      await db.saveTrackSilence(
        k,
        durationMs: 3000,
        windows: encodeWindowsDb([-90, -20, -90]),
        fileSize: 123,
        fileMtime: 456,
      );
      final sil = await db.trackSilence(k);
      expect(sil?.durationMs, 3000);
      expect(sil?.fileSize, 123);
      expect(decodeWindowsDb(sil!.windows), [-90.0, -20.0, -90.0]);
      await db.deleteTrackTeaching(k);
      expect(await db.trackTeaching(k), isNull);
      await db.close();
      await dir.delete(recursive: true);
    });
  });
}
