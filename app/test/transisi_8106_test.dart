import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Ronde 8106 — perbaikan temuan HP atas 8105: sesudah transisi
/// crossfade, lagu berikutnya BERBUNYI tapi tombol putar/jeda
/// di Player tampil seolah jeda.
///
/// Bukti bangku 8106 (builds/bukti-ronde-8106/BANGKU.md):
///
/// (REPRO) TERTANGKAP di jalur RAMP (§2.5): batas WIRO
/// (katalog) → Bangku Dua (lokal) — state media session
/// yang diterbitkan dari handler.playbackState turun ke
/// PAUSED selama 4 sampel pengawas berurutan
/// (14:53:07,3–14:53:09,7, ≥2,3 dtk, posisi beku di
/// posisi pemain lama 248.767) sementara trek masuk
/// sudah berbunyi sejak awal ramp dan posisinya maju;
/// koreksi baru datang ±4,2 dtk sesudah komit dari
/// peristiwa susulan pemain masuk. Insiden 3746
/// crossfade-mulai → 3747 status-pemain playing=false
/// → 3748 akhir-alami.
///
/// (MEKANISME) Tombol membaca handler.playbackState;
/// pendengar playbackEventStream membuang peristiwa
/// pemain diam (p != _activePlayer). Kedua jalur komit
/// crossfade membalik _xfActiveB TANPA siaran ulang:
/// play pemain masuk terbuang (masih diam), pause
/// pemain keluar jadi siaran terakhir (playing=false),
/// flip senyap. Koreksi hanya datang bila pemain baru
/// mengeluarkan playbackEvent sesudah flip — sumber
/// terbuffer penuh/lokal bisa lama tak mengeluarkannya.
///
/// (KONTROL) Gapless TIDAK kena (§2.7): satu batas
/// gapless teramati bersih (375 sampel pengawas, nol
/// non-PLAYING) — satu pemain, tanpa flip. Sapuan 10
/// batas lokal→lokal (§2.4) juga nol penurunan terbit:
/// balapan antar-pipa turunan playerEventStream
/// mengantar peristiwa jeda sesudah flip pada lari
/// itu; tangkapan §2.5 membuktikan arah sebaliknya
/// nyata. Perbaikan menutup balapan secara
/// deterministik, bukan mengandalkan arah balapan.
///
/// (KUNCI) _xfRebroadcastAfterFlip: sesudah flip di
/// _xfFinishRamp dan _xfSwapToPreloaded, handler
/// menyiarkan ulang _transformState dari potret
/// pemain aktif BARU (pola setNotificationLiked) +
/// log 'transisi-siar-ulang' sebagai alat bukti
/// bangku. Penjaga pendengar TIDAK diubah;
/// _xfPlayCurrent (tanpa flip) TIDAK memanggilnya.
///
/// Handler konkret tidak bisa dibangun di unit test
/// (konstruktor menyentuh kanal platform — kendala
/// yang sama dicatat suite 8054/8055/8057/8104/8105);
/// yang dikunci di sini adalah KONTRAK SUMBERNYA,
/// pasangan bukti bangkunya.
void main() {
  final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();

  // Tanpa expect di sini: fungsi ini dipanggil saat deklarasi grup
  // (di luar badan tes) — penanda yang membusuk harus tetap
  // menggagalkan suite dengan keras, jadi lempar StateError.
  String bodyOf(String src, String startMarker, String endMarker) {
    final start = src.indexOf(startMarker);
    if (start < 0) {
      throw StateError('penanda awal tidak ditemukan: $startMarker');
    }
    final end = src.indexOf(endMarker, start + startMarker.length);
    if (end <= start) {
      throw StateError('penanda akhir tidak ditemukan: $endMarker');
    }
    return src.substring(start, end);
  }

  group('8106 — helper siaran ulang sesudah flip', () {
    test('helper menyiarkan potret pemain aktif baru + log bukti', () {
      final body = bodyOf(
        handlerSrc,
        'void _xfRebroadcastAfterFlip() {',
        'Future<void> _xfFinishRamp() async {',
      );
      expect(body.contains('final p = _activePlayer;'), isTrue);
      expect(
        body.contains(
            'playbackState.add(_transformState(p.playbackEvent, p));'),
        isTrue,
      );
      expect(body.contains("'transisi-siar-ulang'"), isTrue);
      expect(body.contains('playing=\${p.playing}'), isTrue);
    });

    test('helper terdefinisi tepat satu kali', () {
      final hits =
          'void _xfRebroadcastAfterFlip()'.allMatches(handlerSrc).length;
      expect(hits, 1);
    });
  });

  group('8106 — kedua jalur komit memanggilnya sesudah flip', () {
    test('_xfFinishRamp: jeda keluar → flip → siaran ulang', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfFinishRamp() async {',
        '/// Tukar ke preload yang SUDAH TERPASANG sebagai potong biasa',
      );
      final pauseAt = body.indexOf('await outgoing.pause();');
      final flipAt = body.indexOf('_xfActiveB = !_xfActiveB;');
      final castAt = body.indexOf('_xfRebroadcastAfterFlip();');
      expect(pauseAt, greaterThanOrEqualTo(0));
      expect(flipAt, greaterThan(pauseAt));
      expect(castAt, greaterThan(flipAt));
      expect('_xfRebroadcastAfterFlip();'.allMatches(body).length, 1);
    });

    test('_xfSwapToPreloaded: putar masuk → jeda keluar → flip → siaran',
        () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfSwapToPreloaded(Track next) async {',
        '/// Pakai preload terpasang bila ada untuk trek ini',
      );
      final playAt = body.indexOf('_startPlaybackAsync(incoming);');
      final pauseAt = body.indexOf('await outgoing.pause();');
      final flipAt = body.indexOf('_xfActiveB = !_xfActiveB;');
      final castAt = body.indexOf('_xfRebroadcastAfterFlip();');
      expect(playAt, greaterThanOrEqualTo(0));
      expect(pauseAt, greaterThan(playAt));
      expect(flipAt, greaterThan(pauseAt));
      expect(castAt, greaterThan(flipAt));
      expect('_xfRebroadcastAfterFlip();'.allMatches(body).length, 1);
    });

    test('total situs pemanggilan di handler = 2 (dua jalur komit saja)',
        () {
      final hits = '_xfRebroadcastAfterFlip();'.allMatches(handlerSrc).length;
      expect(hits, 2);
    });
  });

  group('8106 — yang TIDAK berubah (lingkup bedah)', () {
    test('penjaga pendengar peristiwa tetap membuang pemain diam', () {
      expect(handlerSrc.contains('if (p != _activePlayer) return;'), isTrue);
    });

    test('_xfPlayCurrent tidak memanggil siaran ulang (tak ada flip)', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfPlayCurrent(',
        '/// Satu detak monitor (200 ms)',
      );
      expect(body.contains('_xfRebroadcastAfterFlip'), isFalse);
      expect(body.contains('_xfActiveB = !_xfActiveB'), isFalse);
    });
  });
}
