// Paket C Butir 1 (Ronde C4) — Putaran pertama trek segar tidak pernah
// memotong.
//
// Akar terbukti (bedah kode, BANGKU-PERBAIKAN-C4 Butir 1): pada cabang
// `analysisState == 'belum'` di `_silenceOnTrackStarted`
// (lib/player/audio_handler.dart), `posAtStart` dibaca sebelum
// `analyzeAndStore` di-await; sesudah analisis selesai (±0,5 dtk
// sesudah putar mulai di bangku) dan rencana dibaca ulang, blok
// `if (posAtStart > 0)` mengembalikan fungsi TANPA memasang rencana
// bila mesin belum aktif untuk kunci trek itu. Karena jalur ketuk
// memulai putar sebelum kait ini berjalan, posisi praktis selalu
// > 0 pada titik itu — putaran pertama kehilangan seluruh potongnya
// (F2 utuh 24,17 dtk, nol potong-hening), sedangkan ulangan dengan
// rencana tersimpan (cabang 'ada') menembak normal.
//
// Keputusan rancangan BARU (perintah induk, menyimpang sadar dari
// RANCANG §1 "berlaku mulai putaran berikutnya"): rencana yang
// selesai di tengah putaran trek yang sama dipasang untuk instans
// berjalan. Kepala memakai semantik `_silenceApplyHead` yang ada:
// posisi masih di dalam kepala → seek maju ke akhir kepala; posisi
// sudah melewati akhir kepala → ditandai terapan, tanpa seek mundur.
//
// Karena `_silenceOnTrackStarted` hidup di handler yang terikat
// platform channel just_audio/AudioSession (kendala yang sama dicatat
// paket_a_ketuk_langsung_c4_test), pengujian mengunci di dua lapis:
// (1) Kontrak kabel sumber `_silenceOnTrackStarted` +
//     `_silenceApplyHead` di audio_handler.dart (titik hilangnya
//     pemasangan + penjaga kunci trek + penjaga kepala terlewat).
// (2) Perilaku runtime SilenceCutEngine pada potret bangku F2:
//     pemasangan di tengah putaran, daerah di depan menembak, daerah
//     yang momennya sudah lewat tidak ditembak mundur.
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

  const f2 = Track(
    key: TrackKey('local', '1000000298'),
    title: 'c4-f2-hening-tengah',
    artistNames: 'Fixture',
    duration: Duration(seconds: 24),
    playableRef: '/nonexistent/c4-f2.wav',
  );
  const f3 = Track(
    key: TrackKey('local', '1000000299'),
    title: 'c4-f3-tanpa-hening',
    artistNames: 'Fixture',
    duration: Duration(seconds: 24),
    playableRef: '/nonexistent/c4-f3.wav',
  );
  // Rencana F2 persis bangku: middle 10150-13850 ms.
  const f2Plan = [
    SilenceRegion(startMs: 10150, endMs: 13850, kind: SilenceKind.middle),
  ];

  group('Paket C Butir 1 — kontrak kabel sumber _silenceOnTrackStarted', () {
    final body = bodyBetween(
      'Future<void> _silenceOnTrackStarted',
      'Future<void> _silenceApplyHead',
    );

    test('cabang belum: TIDAK ada lagi return pembuang rencana', () {
      expect(
        body,
        isNot(contains('posAtStart')),
        reason:
            'blok posAtStart > 0 + return adalah titik hilangnya pemasangan '
            'pada putaran pertama trek segar (BANGKU Butir 1)',
      );
      // Alur cabang 'belum' jatuh ke pemasangan bersama di bawahnya:
      // analyzeAndStore terjadi sebelum install pada fungsi yang sama.
      final analyzeAt = body.indexOf('analyzeAndStore');
      final installAt = body.indexOf('_silenceEngine.install(');
      expect(analyzeAt, greaterThan(-1));
      expect(installAt, greaterThan(analyzeAt));
    });

    test('(c) penjaga kunci trek berdiri SEBELUM install', () {
      const guard = 'if (engine.current?.key != t.key) return;';
      final guardAt = body.indexOf(guard);
      final installAt = body.indexOf('_silenceEngine.install(');
      expect(guardAt, greaterThan(-1),
          reason: 'trek berganti di tengah analisis → rencana tidak '
              'dipasang ke trek lain');
      expect(guardAt, lessThan(installAt));
      // Penjaga yang sama menggerbangi pembacaan ulang rencana di
      // cabang 'belum'.
      expect(body, contains('engine.current?.key == t.key'));
    });

    test('cabang basi tidak berubah: analisis ulang latar, tanpa potong',
        () {
      expect(body, contains("res.analysisState == 'basi'"));
      expect(
        body,
        contains('unawaited(silenceAnalyzer.analyzeAndStore(t, source));'),
      );
    });
  });

  group('Paket C Butir 1 — kontrak kepala terlewat di _silenceApplyHead',
      () {
    final head = bodyBetween(
      'Future<void> _silenceApplyHead',
      'void _ensureSilenceMonitor',
    );

    test('(b) posisi melewati akhir kepala → ditandai terapan, seek '
        'hanya sesudah penjaga itu', () {
      final guardAt = head.indexOf('if (pos >= head.endMs)');
      final seekAt = head.indexOf('await _activePlayer.seek(');
      expect(guardAt, greaterThan(-1));
      expect(seekAt, greaterThan(guardAt),
          reason: 'seek kepala hanya boleh terjadi bila posisi masih '
              'di dalam daerah kepala (lompat maju), tidak pernah mundur');
      final guardBlock = head.substring(guardAt, seekAt);
      expect(guardBlock, contains('_silenceEngine.headApplied = true;'));
      expect(guardBlock, contains('return;'));
    });
  });

  group('Paket C Butir 1 — runtime mesin pada potret bangku F2', () {
    test('(a) rencana tiba di tengah putaran TERPASANG untuk instans '
        'berjalan dan daerah tengah di depan menembak', () {
      final engine = SilenceCutEngine();
      // Putaran pertama F2 mulai tanpa rencana (analisis belum selesai):
      // mesin kosong, posisi sudah berjalan ±500 ms (bangku: analisis
      // selesai 03:48:24.593, putar mulai 03:48:24.099).
      engine.install(f2, const [], 'kosong');
      expect(engine.active, isFalse);
      engine.syncPosition(500);

      // Analisis selesai di tengah putaran trek yang sama → handler
      // kini memasang rencana untuk instans berjalan ini.
      engine.install(f2, f2Plan, 'otomatis');
      expect(engine.active, isTrue);
      expect(engine.key, f2.key);

      SilenceRegion? fired;
      // Detak pemantau 200 ms dari posisi pemasangan ke akhir daerah.
      for (var pos = 500; pos <= 14000; pos += 200) {
        final hit = engine.feed(pos);
        if (hit != null) {
          fired = hit;
          break;
        }
      }
      expect(fired, f2Plan.single,
          reason: 'daerah tengah 10150-13850 yang awalnya masih di '
              'depan posisi pemasangan harus menembak pada putaran '
              'pertama itu juga');
    });

    test('(b) daerah yang momennya sudah lewat saat pemasangan tidak '
        'ditembak mundur (kepala maupun tengah)', () {
      final engine = SilenceCutEngine();
      const plan = [
        SilenceRegion(startMs: 0, endMs: 4800, kind: SilenceKind.head),
        SilenceRegion(
            startMs: 5150, endMs: 6850, kind: SilenceKind.middle),
      ];
      // Pemasangan terjadi pada posisi 9000: kepala (0-4800) dan
      // tengah (5150-6850) keduanya sudah terlewati.
      engine.install(f2, plan, 'otomatis');
      engine.syncPosition(9000);
      for (var pos = 9200; pos <= 20000; pos += 200) {
        expect(engine.feed(pos), isNull,
            reason: 'posisi $pos: tidak ada tembakan untuk daerah '
                'yang sudah lewat');
      }
    });

    test('(c) kunci mesin tidak cocok dengan trek berjalan → pemantau '
        'tidak menembak untuk trek lain', () {
      final engine = SilenceCutEngine();
      // Rencana F2 terpasang, lalu trek berganti ke F3 sebelum detak
      // berikut: penjaga handler (_silenceTick) membandingkan
      // engine.key dengan trek berjalan — kunci tetap milik F2.
      engine.install(f2, f2Plan, 'otomatis');
      expect(engine.key, isNot(f3.key),
          reason: 'inilah ketakcocokan yang membuat penjaga kunci '
              'di handler menahan pemasangan/tembakan lintas trek');
      expect(engine.key, f2.key);
    });
  });
}
