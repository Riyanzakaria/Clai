import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Ronde 8104 — perbaikan cacat transisi dua mode (perintah pemilik
/// 2026-11-30: "perbaiki semuanya, baik mode gapless atau crossfade").
///
/// Tiga mekanisme TERBUKTI di bangku (builds/bukti-ronde-8104/BANGKU.md
/// §1–§2) yang dikunci di sini:
///
/// (X1a) Peristiwa completed pemain lama tiba di jendela ramp/flip →
/// _xfAdvanceAfterEnd menjalankan jalur cadangan → _xfPlayCurrent
/// memasang ulang trek masuk yang sedang mengintro → kejeda + intro
/// mengulang + trek terbuang oleh pemulihan detektor (log semalam
/// 847–851; maju-tiga-kali 1682–1688). Kunci: penjaga _xfRamping +
/// log 'crossfade-ramp-memiliki-transisi' di kepala _xfAdvanceAfterEnd.
///
/// (X1b) Selama jendela pemasangan _xfPlayCurrent, kunci engine sudah
/// trek baru tetapi posisi/durasi pemain masih milik trek lama
/// (completed) → detektor ulang mempersenjatai pada kunci baru lalu
/// menembak saat sumber baru terpasang di ≈0 (bangku id 1836–1838).
/// Kunci: cap _xfInstallSince disetel di pintu _xfPlayCurrent,
/// dibersihkan di ujungnya, dan _repeatTick menahan umpan + reset
/// selama jendela itu di mode crossfade.
///
/// (X3) play() jalur crossfade memilih target lanjut dari
/// `_player.audioSource != null ? _player : _playerB` — sesudah ramp
/// mendaratkan trek di pemain B, play() menghidupkan pemain A (trek
/// lama, tersaring) dan trek tampil tidak pernah lanjut (bangku log
/// 1860–1863 + foto 23/24). Kunci: target = _activePlayer, dan pola
/// pemilihan lama tidak boleh ada lagi di berkas.
///
/// (X2) Umpan perekam waveform di app.dart menulis RMS sesi mana pun
/// ke trek berjalan: selama crossfade dua sesi Visualizer hidup —
/// ember nada konstan bergaris hening dari sesi diam, ekor fade-out
/// berisi energi intro trek masuk (BANGKU §2). Kunci: feed hanya bila
/// sessionId peristiwa == sesi aktif handler; noteRmsEvent (penghitung
/// verifikasi) tetap di luar gerbang.
///
/// Handler konkret tidak bisa dibangun di unit test (konstruktor
/// menyentuh kanal platform — kendala yang sama dicatat suite
/// 8054/8055/8057), dan cacat X1 adalah balapan waktu yang tidak bisa
/// dikunci uji unit secara langsung; yang dikunci di sini adalah
/// KONTRAK SUMBERNYA (penjaga/gerbang/cap pada tempatnya), pasangan
/// bukti bangkunya. Pola sapuan yang sama seperti
/// putar_pulih_8057_test.
void main() {
  final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();
  final appSrc = File('lib/app.dart').readAsStringSync();

  // Tanpa expect di sini: fungsi ini dipanggil saat deklarasi grup
  // (di luar badan tes) — penanda yang membusuk harus tetap menggagalkan
  // suite dengan keras, jadi lempar StateError.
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

  group('X1a — penjaga ramp di _xfAdvanceAfterEnd', () {
    final body = bodyOf(
      handlerSrc,
      'Future<void> _xfAdvanceAfterEnd() async {',
      '/// Alih gapless → crossfade di batas lagu',
    );

    test('penjaga _xfRamping ada sebelum pemeriksaan repeat-one', () {
      final guardAt = body.indexOf('if (_xfRamping) {');
      final repeatAt = body.indexOf('if (engine.repeat == RepeatMode.one)');
      expect(guardAt, greaterThanOrEqualTo(0));
      expect(repeatAt, greaterThan(guardAt));
    });

    test('penjaga mencatat log yang terhitung lalu return', () {
      final guardAt = body.indexOf('if (_xfRamping) {');
      final window = body.substring(guardAt, guardAt + 700);
      expect(window.contains("'crossfade-ramp-memiliki-transisi'"), isTrue);
      expect(window.contains('return;'), isTrue);
      // Penjaga harus berdiri SEBELUM jalur cadangan apa pun berjalan.
      expect(body.indexOf('takeNextForCrossfade'), greaterThan(guardAt));
    });
  });

  group('X1b — gerbang detektor selama jendela pemasangan', () {
    test('_xfPlayCurrent menyetel dan membersihkan cap pemasangan', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfPlayCurrent(',
        '/// Satu detak monitor (200 ms)',
      );
      final setAt = body.indexOf('_xfInstallSince = DateTime.now();');
      final resetPlayersAt = body.indexOf('await _xfResetPlayers();');
      final clearAt = body.indexOf('_xfInstallSince = null;');
      final monitorAt = body.indexOf('_ensureXfMonitor();');
      expect(setAt, greaterThanOrEqualTo(0));
      expect(resetPlayersAt, greaterThan(setAt),
          reason: 'cap harus disetel sebelum pekerjaan pemasangan');
      expect(clearAt, greaterThan(setAt));
      expect(monitorAt, greaterThan(clearAt),
          reason: 'cap dibersihkan di ujung, sesudah play() & komit');
    });

    test('_repeatTick menahan umpan + reset selama jendela (crossfade)', () {
      final body = bodyOf(
        handlerSrc,
        'void _repeatTick() {',
        '/// Pemulihan detektor:',
      );
      final gateAt = body.indexOf('if (_xfMode && _xfInstallBusy) {');
      final feedAt = body.indexOf('_repeatDetector.feed(');
      expect(gateAt, greaterThanOrEqualTo(0));
      expect(feedAt, greaterThan(gateAt));
      final window = body.substring(gateAt, gateAt + 200);
      expect(window.contains('_repeatDetector.reset();'), isTrue);
      expect(window.contains('return;'), isTrue);
    });

    test('cap pemasangan kedaluwarsa sendiri (60 dtk) — tak melumpuhkan',
        () {
      final body = bodyOf(
        handlerSrc,
        'bool get _xfInstallBusy {',
        'return true;',
      );
      expect(body.contains('inSeconds >= 60'), isTrue);
      expect(body.contains('_xfInstallSince = null;'), isTrue);
    });
  });

  group('X3 — play() crossfade menargetkan pemain aktif', () {
    test('pemilihan lama berbasis audioSource tidak ada lagi', () {
      expect(
        handlerSrc.contains('_player.audioSource != null ? _player : _playerB'),
        isFalse,
        reason: 'pola cacat X3 masih hidup di handler',
      );
    });

    test('cabang lanjut memakai _activePlayer + penjaga putar-balik', () {
      final body = bodyOf(
        handlerSrc,
        "Observability.instance.log(\n            'putar-gagal-tanpa-sumber',\n            '\"\${engine.current!.title}\" (crossfade):",
        'await audible.play();',
      );
      expect(body.contains('final audible = _activePlayer;'), isTrue);
      expect(
        body.indexOf('shouldRewindBeforePlay(audible.processingState)'),
        greaterThan(body.indexOf('final audible = _activePlayer;')),
      );
    });
  });

  group('X2 — umpan waveform hanya dari sesi aktif (app.dart)', () {
    test('feed dijaga kesamaan sesi; null tidak diumpankan', () {
      final gateAt = appSrc.indexOf(
          'if (cur != null && evSession != null && evSession == activeSession) {');
      expect(gateAt, greaterThanOrEqualTo(0));
      final feedAt = appSrc.indexOf('.feed(', gateAt);
      expect(feedAt, greaterThan(gateAt));
    });

    test('penghitung atribusi tetap menghitung semua peristiwa', () {
      final noteAt = appSrc.indexOf('.noteRmsEvent(');
      final gateAt = appSrc.indexOf(
          'if (cur != null && evSession != null && evSession == activeSession) {');
      expect(noteAt, greaterThanOrEqualTo(0));
      expect(gateAt, greaterThan(noteAt),
          reason: 'noteRmsEvent harus di LUAR gerbang umpan (instrumen)');
    });
  });
}
