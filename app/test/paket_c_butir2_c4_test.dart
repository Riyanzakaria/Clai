// Paket C Butir 2 (Ronde C4) — Ketuk baris saat trek LAIN sedang
// berputar tidak memotong.
//
// Bedah tiga hipotesis koordinator (vonis + bukti di
// LAPORAN-PAKETC-WORKER.md bagian BUTIR 2):
// (i) Sisi gapless (BANGKU-PERBAIKAN-C4 Butir 3): TERBUKTI Butir 1
//     tersamar — F1b mulai @9457903 (= 03:55:13,378 dari pasangan
//     uptime/wall transisi @9495108 ↔ 03:55:50,583), sedangkan
//     analisis-hening F1b baru tercatat 03:55:14,362 (984 ms SESUDAH
//     mulai). Saat ketuk, rencana belum tersimpan; tidak ada
//     perbaikan hantu untuk sisi ini — Butir 1 menutupnya.
// (ii) Sisi crossfade (Butir 9a): TERBUKTI — di `_xfPlayCurrent`,
//     `await _activePlayer.play();` berdiri SEBELUM
//     `unawaited(_silenceOnTrackStarted(t));`. Kontrak just_audio
//     (docstring vendored + AudioPlayer.java): Future play() dari
//     keadaan belum berputar baru selesai saat jeda/berhenti/tamat;
//     pemain pendatang di titik itu adalah instans mulai-baru
//     (sumbernya baru diganti lewat tangga; `_xfPlayCurrent` tidak
//     membalik `_xfActiveB` — flip hanya di _xfFinishRamp/
//     _xfSwapToPreloaded, yang keduanya memanggil kait TANPA await
//     play() di depannya dan terbukti memasang rencana di bangku).
//     F1b yang rencananya SUDAH tersimpan sejak 03:55 tetap berputar
//     utuh 37.210 ms (fix-b9-polling: updated 11122135 → 11159345,
//     posisi 46 → 10031 tanpa seek kepala) — satu-satunya penahan
//     kait selama itu adalah await tersebut. Perbaikan: pola Paket A
//     (play() tak di-await + catchError 'putar-gagal').
// (iii) Jalur gapless saat berputar DENGAN rencana tersimpan: GUGUR
//     — tidak ada divergensi selain (i). Sesudah Paket A, kait ekor
//     `_buildSource` berjalan sinkron sesudah play() dipanggil
//     (tak di-await), tanpa syarat keadaan berputar/jeda; penjaga
//     generasi hanya menggugurkan ketukan yang sudah dikalahkan
//     ketukan lebih baru (perilaku sah).
//
// Karena handler terikat platform channel just_audio/AudioSession
// (kendala yang sama dicatat Paket A/B dan Butir 1), pengujian
// mengunci di dua lapis: (1) kontrak kabel sumber di jahitan cacat
// `_xfPlayCurrent` + jahitan jalur gapless; (2) runtime
// SilenceCutEngine pada potret bangku Butir 9a (rencana tersimpan
// dipasang pada saat ketuk → kepala tersedia untuk diterapkan dan
// daerah di depan menembak).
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

  group('Paket C Butir 2 (ii) — kontrak kabel _xfPlayCurrent', () {
    final xf = bodyBetween(
      'Future<void> _xfPlayCurrent(',
      '/// Satu detak monitor',
    );

    test('play() TIDAK di-await sebelum kait potong hening', () {
      expect(
        xf,
        isNot(contains('await _activePlayer.play();')),
        reason: 'Future play() just_audio dari keadaan belum berputar '
            'baru selesai saat jeda/berhenti/tamat — meng-await-nya '
            'menahan _silenceOnTrackStarted sepanjang trek pada ketuk '
            'langsung crossfade (bangku 8108 Butir 9a: F1b utuh '
            '37.210 ms)',
      );
      expect(xf, contains('_activePlayer.play()'));
      // Pola Paket A: galat interupsi ditelan, galat lain dicatat.
      expect(xf, contains('isInterruptionError(e)'));
      expect(xf, contains("'putar-gagal'"));
    });

    test('kait + pernyataan pasca-putar berdiri SESUDAH play() '
        'dipanggil, tanpa tertahan', () {
      final playAt = xf.indexOf('_activePlayer.play()');
      expect(playAt, greaterThan(-1));
      for (final marker in [
        '_refreshNormalizationVisWant();',
        '_trackStartedAt = DateTime.now();',
        '_xfInstallSince = null;',
        '_ensureXfMonitor();',
        'unawaited(_silenceOnTrackStarted(t));',
      ]) {
        expect(xf.indexOf(marker), greaterThan(playAt),
            reason: '$marker harus tetap sesudah pemanggilan play() '
                'di ekor _xfPlayCurrent');
      }
      // Penjaga generasi pasca-pasang tetap mendahului play():
      // ketukan lebih baru tidak boleh menyalakan trek lama.
      final guardAt = xf.indexOf(
          'if (superseded()) return; // ketukan lebih baru tiba saat memasang');
      expect(guardAt, greaterThan(-1));
      expect(guardAt, lessThan(playAt));
    });

    test('_xfPlayCurrent tidak membalik pemain aktif — flip hanya '
        'di jalur ramp/tukar-preload yang kaitnya tanpa await', () {
      expect(xf, isNot(contains('_xfActiveB = !_xfActiveB')),
          reason: 'pemain pendatang jalur ketuk langsung adalah '
              '_activePlayer yang sumbernya diganti di tempat; flip '
              'milik _xfFinishRamp/_xfSwapToPreloaded');
      final ramp = bodyBetween(
          'Future<void> _xfFinishRamp()', 'Future<void> _xfSwapToPreloaded');
      expect(ramp, contains('unawaited(_silenceOnTrackStarted(next));'));
      expect(ramp, isNot(contains('await _activePlayer.play();')));
    });
  });

  group('Paket C Butir 2 (iii) — jalur gapless tanpa divergensi', () {
    test('playTracks gapless tetap lewat _buildOrNotify autoplay, '
        'dan _onIndexChanged hanya untuk gapless', () {
      final play = bodyBetween(
          'Future<void> playTracks(', 'Future<void> startRadio');
      expect(play, contains('await _buildOrNotify('));
      expect(play, contains('autoplay: true'));
      expect(play, contains('await _xfPlayCurrent(engine.current!'));
      // Kait indeks adalah jalur gapless; mode crossfade tidak
      // melewatinya — karena itu ketuk crossfade bergantung penuh
      // pada kait ekor _xfPlayCurrent (jahitan (ii) di atas).
      expect(
        handlerSrc,
        contains('if (idx != null && !_xfMode) _onIndexChanged(idx);'),
      );
    });
  });

  group('Paket C Butir 2 — runtime mesin pada potret bangku 9a', () {
    const f1b = Track(
      key: TrackKey('local', '1000000297'),
      title: 'c4-f1b-kepala-ekor',
      artistNames: 'Fixture',
      duration: Duration(seconds: 37),
      playableRef: '/nonexistent/c4-f1b.wav',
    );
    const f2 = Track(
      key: TrackKey('local', '1000000298'),
      title: 'c4-f2-hening-tengah',
      artistNames: 'Fixture',
      duration: Duration(seconds: 24),
      playableRef: '/nonexistent/c4-f2.wav',
    );

    test('rencana F1b tersimpan terpasang saat ketuk: kepala '
        '0-4800 tersedia untuk diterapkan dari posisi awal', () {
      final engine = SilenceCutEngine();
      // Keadaan bangku 9a: trek lain sedang berputar di pemain aktif;
      // ketuk F1b memasang rencananya (sudah tersimpan sejak 03:55)
      // untuk instans baru pada posisi ±46 ms (poll pertama bangku).
      engine.install(f1b, const [
        SilenceRegion(startMs: 0, endMs: 4800, kind: SilenceKind.head),
        SilenceRegion(
            startMs: 32200, endMs: 37000, kind: SilenceKind.tail),
      ], 'otomatis');
      expect(engine.active, isTrue);
      expect(engine.key, f1b.key);
      // Kepala belum diterapkan dan posisi awal masih di dalamnya —
      // inilah yang dikonsumsi _silenceApplyHead untuk seek maju ke
      // 4800 (di bangku lama kepala tidak pernah terpotong karena
      // pemasangan ini tertahan await play() sepanjang trek).
      expect(engine.headRegion,
          const SilenceRegion(
              startMs: 0, endMs: 4800, kind: SilenceKind.head));
      expect(engine.headApplied, isFalse);
      expect(engine.tailRegion,
          const SilenceRegion(
              startMs: 32200, endMs: 37000, kind: SilenceKind.tail));
    });

    test('trek tengah terpasang saat ketuk crossfade menembak '
        'daerahnya (pola F2 pada masuk crossfade)', () {
      final engine = SilenceCutEngine();
      engine.install(f2, const [
        SilenceRegion(
            startMs: 10150, endMs: 13850, kind: SilenceKind.middle),
      ], 'otomatis');
      SilenceRegion? fired;
      for (var pos = 0; pos <= 14000; pos += 200) {
        final hit = engine.feed(pos);
        if (hit != null) {
          fired = hit;
          break;
        }
      }
      expect(
        fired,
        const SilenceRegion(
            startMs: 10150, endMs: 13850, kind: SilenceKind.middle),
      );
    });
  });
}
