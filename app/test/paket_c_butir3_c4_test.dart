// Paket C Butir 3 (Ronde C4) — Baris log potong-hening ekor hilang
// di mode crossfade.
//
// Vonis Langkah A (bedah kode, bukti lengkap di
// LAPORAN-PAKETC-WORKER.md bagian BUTIR 3): ekor DITAATI monitor
// crossfade. `_xfTick` menghitung `remaining` dari
// `_silenceEffectiveDuration(durRaw)` — yang mengembalikan awal ekor
// bila rencana trek berjalan punya ekor — dan memulai ramp saat
// `remaining <= rampMs`. Pada potret bangku 8108 Butir 9a (F1b:
// durasi 37000, ekor 32200-37000, ramp 6000) ramp wajib mulai pada
// posisi 32200-6000 = 26200; hitungan koordinator dari bangku
// ±26376, selisih 176 ms < satu periode detak monitor (200 ms).
// Yang hilang hanya baris lognya: `_silenceTick` menelan daerah ekor
// saat `_xfMode` (return tanpa log, sesuai RANCANG §3), dan tidak
// ada emisi lain di jalur crossfade.
//
// Perbaikan = emisi log SAJA di titik komitmen ramp, diputuskan
// oleh klaim murni di SilenceCutEngine (`claimCrossfadeTailLog`).
// Penanda sekali-per-instans SENGAJA terpisah dari
// `firedRegionStarts`: penanda itu milik predikat lintas-masuk
// gapless — memakainya akan membungkam seek ekor gapless pada
// instans yang sama bila ramp dibatalkan/mode berganti sesudah
// komitmen, dan sebaliknya tembakan `_silenceTick` mode crossfade
// (yang menandai fired tanpa log) bisa menelan emisi ini.
//
// Pengujian mengunci di dua lapis (pola putaran ini; handler terikat
// platform channel sehingga tidak bisa dieksekusi langsung di VM):
// (1) runtime klaim mesin pada potret bangku persis; (2) kontrak
// kabel sumber `_xfTick` — emisi hanya di cabang komitmen ramp,
// sesudah repeat-one dan penjaga degradasi.
import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/silence_cut_engine.dart';
import 'package:clai/player/silence_plan.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();

  String bodyBetween(String startMarker, String endMarker) {
    final start = handlerSrc.indexOf(startMarker);
    if (start < 0) throw StateError('$startMarker tidak ditemukan');
    final end = handlerSrc.indexOf(endMarker, start);
    if (end <= start) {
      throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
    }
    return handlerSrc.substring(start, end);
  }

  // Potret bangku 8108 Butir 9a persis: F1b 37 dtk, kepala 0-4800,
  // ekor 32200-37000, sumber otomatis.
  const f1b = Track(
    key: TrackKey('local', '1000000297'),
    title: 'c4-f1b-kepala-ekor',
    artistNames: 'Fixture',
    duration: Duration(seconds: 37),
    playableRef: '/nonexistent/c4-f1b.wav',
  );
  const f1bPlan = [
    SilenceRegion(startMs: 0, endMs: 4800, kind: SilenceKind.head),
    SilenceRegion(startMs: 32200, endMs: 37000, kind: SilenceKind.tail),
  ];

  group('Paket C Butir 3 — runtime klaim log ekor crossfade', () {
    test('komitmen ramp berbasis ekor menerbitkan baris PERSIS format '
        'gapless bangku, sekali per instans', () {
      final engine = SilenceCutEngine();
      engine.install(f1b, f1bPlan, 'otomatis');
      // Baris yang sama verbatim dengan jalur gapless bangku Butir 3:
      // potong-hening "c4-f1b-kepala-ekor": tail 32200-37000 ms (otomatis)
      expect(
        engine.claimCrossfadeTailLog(37000),
        '"c4-f1b-kepala-ekor": tail 32200-37000 ms (otomatis)',
      );
      // Detak/komitmen berikutnya pada instans yang sama: diam.
      expect(engine.claimCrossfadeTailLog(37000), isNull);
      expect(engine.claimCrossfadeTailLog(37000), isNull);
    });

    test('instans baru (install ulang) boleh menerbitkan lagi — '
        'penanda direset saat install', () {
      final engine = SilenceCutEngine();
      engine.install(f1b, f1bPlan, 'otomatis');
      expect(engine.claimCrossfadeTailLog(37000), isNotNull);
      engine.install(f1b, f1bPlan, 'otomatis');
      expect(
        engine.claimCrossfadeTailLog(37000),
        '"c4-f1b-kepala-ekor": tail 32200-37000 ms (otomatis)',
      );
    });

    test('sumber mengikuti rencana terpasang: ajaran', () {
      final engine = SilenceCutEngine();
      engine.install(f1b, f1bPlan, 'ajaran');
      expect(
        engine.claimCrossfadeTailLog(37000),
        '"c4-f1b-kepala-ekor": tail 32200-37000 ms (ajaran)',
      );
    });

    test('tidak ada ekor → tidak terbit', () {
      final engine = SilenceCutEngine();
      engine.install(f1b, const [
        SilenceRegion(startMs: 0, endMs: 4800, kind: SilenceKind.head),
        SilenceRegion(startMs: 10150, endMs: 13850, kind: SilenceKind.middle),
      ], 'otomatis');
      expect(engine.claimCrossfadeTailLog(37000), isNull);
    });

    test('akhir efektif == durasi mentah (awal ekor >= durasi) → '
        'tidak terbit, dan klaim gugur TIDAK menelan penanda', () {
      final engine = SilenceCutEngine();
      engine.install(f1b, f1bPlan, 'otomatis');
      // Durasi mentah yang terbaca lebih pendek/sama dengan awal ekor:
      // tidak ada pemendekan, tidak ada emisi.
      expect(engine.claimCrossfadeTailLog(32200), isNull);
      expect(engine.claimCrossfadeTailLog(30000), isNull);
      // Klaim-klaim gugur itu tidak menandai: durasi mentah yang sah
      // pada detak lain tetap menerbitkan tepat sekali.
      expect(
        engine.claimCrossfadeTailLog(37000),
        '"c4-f1b-kepala-ekor": tail 32200-37000 ms (otomatis)',
      );
      expect(engine.claimCrossfadeTailLog(37000), isNull);
    });

    test('klaim crossfade TIDAK membungkam jalur gapless instans '
        'yang sama: firedRegionStarts utuh, feed tetap menembak ekor',
        () {
      final engine = SilenceCutEngine();
      engine.install(f1b, f1bPlan, 'otomatis');
      expect(engine.claimCrossfadeTailLog(37000), isNotNull);
      // Penanda emisi terpisah dari penanda tembakan lintas-masuk.
      expect(engine.firedRegionStarts, isEmpty);
      expect(engine.xfTailLoggedStarts, {32200});
      // Bila mode berganti ke gapless pada instans ini (mis. ramp
      // dibatalkan), pemantau gapless tetap bisa menembak ekor lewat
      // lintas-masuk oleh putar seperti biasa.
      engine.syncPosition(32000);
      expect(engine.feed(32000), isNull); // detak penyelarasan awal
      final hit = engine.feed(32300);
      expect(
        hit,
        const SilenceRegion(
            startMs: 32200, endMs: 37000, kind: SilenceKind.tail),
      );
    });

    test('mesin tanpa rencana aktif → tidak terbit', () {
      final engine = SilenceCutEngine();
      expect(engine.claimCrossfadeTailLog(37000), isNull);
      engine.install(f1b, const [], 'kosong');
      expect(engine.claimCrossfadeTailLog(37000), isNull);
    });
  });

  group('Paket C Butir 3 — kontrak kabel _xfTick', () {
    final tick = bodyBetween('void _xfTick()', 'Future<void> _xfPreload');

    test('monitor memakai akhir efektif sebagai dasar sisa ramp', () {
      expect(tick, contains('final dur = _silenceEffectiveDuration(durRaw);'));
      expect(tick, contains('final remaining = dur - active.position;'));
    });

    test('emisi berdiri di cabang komitmen ramp: sesudah _xfStartRamp, '
        'digerbangi ramp berjalan + akhir efektif, sekali panggil', () {
      final rampAt = tick.indexOf('_xfStartRamp();');
      final claimAt = tick.indexOf('claimCrossfadeTailLog(');
      expect(rampAt, greaterThan(-1));
      expect(claimAt, greaterThan(rampAt),
          reason: 'log hanya terbit bila ramp sungguh dimulai '
              '(komitmen), bukan saat detak biasa atau preload');
      // Satu-satunya situs klaim di seluruh handler.
      expect('claimCrossfadeTailLog('.allMatches(handlerSrc).length, 1);
      // Gerbang titik itu: cabang ramp mensyaratkan bukan degradasi,
      // dan emisi mensyaratkan ramp berjalan + dur efektif < mentah.
      expect(
        tick,
        contains(
            'if (remaining.inMilliseconds <= rampMs && !_xfPreloadDegraded) {'),
      );
      expect(tick, contains('if (_xfRamping && dur < durRaw) {'));
      expect(
        tick,
        contains("Observability.instance.log('potong-hening', tailLog);"),
      );
    });

    test('repeat-one kembali SEBELUM titik emisi (ditangani pemutar, '
        'bukan ramp)', () {
      final repeatAt =
          tick.indexOf('if (engine.repeat == RepeatMode.one) return;');
      final claimAt = tick.indexOf('claimCrossfadeTailLog(');
      expect(repeatAt, greaterThan(-1));
      expect(repeatAt, lessThan(claimAt));
    });

    test('jalur gapless tidak berubah: _silenceTick tetap menelan '
        'ekor saat crossfade dan menembak + log pada gapless', () {
      final silenceTick = bodyBetween(
          'void _silenceTick()', 'Duration _silenceEffectiveDuration');
      expect(
        silenceTick,
        contains('if (region.kind == SilenceKind.tail && _xfMode) return;'),
      );
      // Tembakan gapless tetap seek + baris log berformat sama:
      // templat judul + kind + rentang + sumber yang sama persis
      // dengan yang dihasilkan klaim crossfade.
      expect(silenceTick, contains("'potong-hening'"));
      expect(
        silenceTick,
        contains(
            '"\${t.title}": \${region.kind.name} \${region.startMs}-\${region.endMs} ms '),
      );
    });
  });
}
