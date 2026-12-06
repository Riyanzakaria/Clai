import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Ronde 8103 — pengunci TEMUAN-8103-1 (bangku pemulihan 2,
/// BANGKU.md §6.4): log `normalisasi-tanpa-data` (klausul D6) dan
/// pemuatan fallback DB di `_gainFor` TIDAK terjangkau dari putaran
/// manual/resume.
///
/// Akar terbukti (kode + bangku): `QueueEngine.playContext`
/// menetapkan `engine.current` ke trek tujuan secara sinkron,
/// sehingga penjaga ganti-kunci `_onIndexChanged`
/// (`engine.current?.key != t.key`) bernilai salah dan blok
/// pemanggil `_gainFor` di jalur gapless terlewati pada setiap
/// putar `playTracks`; cabang bangun-ulang resume di `play()`
/// juga tidak pernah memanggilnya. Akibatnya loudness yang hanya
/// ada di DB (baris unduhan / stream_formats, catatan buku tanpa
/// loudness) tidak teraplikasi pada putaran manual/resume sampai
/// ada komit/kemajuan alami — gagal menuju 1.0, tak pernah gain
/// salah, tetapi klausul terkunci D6 tak terpenuhi pada skenario
/// yang diresepkan rancangannya sendiri.
///
/// Perbaikan yang dikunci di sini (adendum RANCANG-8103 §11,
/// keputusan pemilik 30 Nov 02:28): SATU titik di corong bangun
/// `_buildSource` — sesudah penjaga pasca-pasang dan SEBELUM
/// `_applyVolume()` pasca-komit (titik D7), gain trek berbunyi
/// (`engine.current`, kunci yang persis dibaca `_applyVolume`)
/// dimuat lewat `await _gainFor(head)`. Semua pembangunan
/// perintah (playTracks/jumpTo/radio/bangun-ulang resume/
/// _rebuildTail/restore) berjangkar di trek berbunyi dan melewati
/// titik itu; `_gainFor` hanya mengisi cache per kunci (tidak
/// pernah menerapkan volume) sehingga tak ada penerapan ganda,
/// rampa crossfade tak tersentuh, dan gerbang saklar-mati di
/// `_gainFactor` tetap memotong ke 1.0 untuk semua jalur.
///
/// Handler konkret tidak bisa dibangun di unit test (konstruktor
/// menyentuh kanal platform — kendala yang sama dicatat
/// putar_pulih_8057_test), jadi kontraknya diverifikasi pada KABEL
/// SUMBER dengan pola sapuan rumah yang sama; perilaku hidupnya
/// (log terbit + gain teraplikasi pada putar manual/resume)
/// dibuktikan di bench emulator skenario (c) penuh + (c2) + (d).
void main() {
  final src = File('lib/player/audio_handler.dart').readAsStringSync();

  String bodyBetween(String startMarker, String endMarker) {
    final start = src.indexOf(startMarker);
    if (start < 0) throw StateError('$startMarker tidak ditemukan');
    final end = src.indexOf(endMarker, start);
    if (end <= start) {
      throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
    }
    return src.substring(start, end);
  }

  int count(String haystack, String needle) =>
      haystack.split(needle).length - 1;

  group('corong _buildSource — titik perbaikan TEMUAN-8103-1', () {
    final build = bodyBetween(
        'Future<void> _buildSource({', 'Future<void> _maybeExtendWindow');

    test('penanda temuan + muat gain ada di badan _buildSource', () {
      expect(build, contains('TEMUAN-8103-1'));
      expect(build, contains('await _gainFor(head);'));
      expect(build, contains('final head = engine.current;'),
          reason:
              'kunci yang dimuat harus kunci yang dibaca _applyVolume: '
              'engine.current pada saat komit bangun ini');
    });

    test('urutan: penjaga pasca-pasang → _gainFor → _applyVolume', () {
      final guardAt = build.indexOf('dikalahkan saat memasang');
      final gainAt = build.indexOf('await _gainFor(head);');
      final applyAt = build.indexOf('await _applyVolume();', gainAt);
      expect(guardAt, greaterThan(-1));
      expect(gainAt, greaterThan(guardAt),
          reason:
              'pembangunan yang dikalahkan generasi tidak boleh membayar '
              'muat gain — penjaga pasca-pasang mendahului titik sisip');
      expect(applyAt, greaterThan(gainAt),
          reason:
              'penerapan volume pertama pasca-komit harus sudah membawa '
              'gain yang dimuat (await, bukan unawaited)');
      expect(count(build, 'await _applyVolume();'), 1,
          reason:
              'satu-satunya penerapan volume di _buildSource adalah '
              'penerapan pasca-komit itu — sisipan tidak menambah '
              'penerapan kedua');
    });
  });

  group('_gainFor — rantai fallback yang kini terjangkau perintah', () {
    final gainFor = bodyBetween('Future<double> _gainFor(Track t) async {',
        'void _syncCatalogGainFromBook');

    test('cache sesi dibaca lebih dulu (corong komit menang)', () {
      expect(gainFor.indexOf('final cached = _gainCache[t.key];'),
          lessThan(gainFor.indexOf('metadataGainFor(_formatBook')),
          reason:
              'nilai corong komit (titik-menang) tidak boleh tertimpa '
              'muatan DB yang lebih tua');
    });

    test('urutan fallback: buku → unduhan → stream_formats → tanpa-data',
        () {
      final bookAt = gainFor.indexOf('metadataGainFor(_formatBook');
      final dlAt = gainFor.indexOf('db.downloadLoudness');
      final sfAt = gainFor.indexOf('db.cachedStreamFormats');
      final logAt = gainFor.indexOf('normalisasi-tanpa-data');
      expect(bookAt, greaterThan(-1));
      expect(dlAt, greaterThan(bookAt));
      expect(sfAt, greaterThan(dlAt));
      expect(logAt, greaterThan(sfAt),
          reason:
              'log tanpa-data hanya boleh terbit sesudah SEMUA sumber '
              'dicoba — klausul kejujuran D6');
    });

    test('ujung tanpa data: cache tepat 1.0 + log sekali per sesi', () {
      expect(gainFor, contains('_gainCache[t.key] = 1.0;'));
      expect(gainFor, contains('_noLoudnessLogged.add(t.key)'),
          reason: 'dedupe log per kunci per sesi tidak boleh hilang');
      expect(gainFor, contains('return 1.0;'));
    });
  });

  group('cakupan jalur perintah lewat corong yang sama', () {
    test('_buildOrNotify menyalurkan ke _buildSource apa adanya', () {
      final notify = bodyBetween(
          'Future<bool> _buildOrNotify({', 'Future<void> _buildSource({');
      expect(notify, contains('await _buildSource('));
    });

    test('playTracks (manual) mencapai corong lewat _buildOrNotify', () {
      final body =
          bodyBetween('Future<void> playTracks(', 'Future<void> startRadio(');
      expect(body, contains('_buildOrNotify('));
      expect(body, contains('firstOnly: true'));
    });

    test('resume play() membangun ulang lewat corong yang sama', () {
      final play =
          bodyBetween('Future<void> play() async {', 'Future<void> _pauseFromSystem');
      final callAt = play.indexOf("what: 'sesi yang dipulihkan'");
      expect(callAt, greaterThan(-1),
          reason: "panggilan bangun-ulang 'sesi yang dipulihkan' harus ada");
      final callWindow = play.substring(callAt - 200, callAt);
      expect(callWindow, contains('_buildOrNotify('),
          reason:
              'bangun-ulang resume harus menyalurkan lewat corong yang '
              'memuat gain — bukan pembangunan menyamping');
    });

    test('jumpTo mencapai corong lewat _buildOrNotify juga', () {
      final body = bodyBetween(
          'Future<void> jumpTo(TrackKey k, {bool preserveSleepTimer = false}) {',
          'Future<void> setAutoplaySession');
      expect(body, contains('_buildOrNotify('));
    });
  });

  group('disiplin tetangga tidak berubah oleh sisipan', () {
    test('_gainFactor tetap memotong ke 1.0 saat saklar mati', () {
      final factor =
          bodyBetween('double _gainFactor(Track? t) {', 'void _rampMasterVolume');
      expect(factor, contains('if (!normalizationOn || t == null) return 1.0;'),
          reason:
              'gerbang saklar adalah satu-satunya pembaca keadaan mati — '
              'cache yang terisi oleh _gainFor tidak boleh menghidupkan '
              'gain saat saklar mati');
      expect(factor, contains('return _gainCache[t.key] ?? 1.0;'));
    });

    test('crossfade: _xfPlayCurrent tetap meng-await _gainFor lebih dulu',
        () {
      final xf = bodyBetween(
          'Future<void> _xfPlayCurrent(', 'Future<void> _xfPreload');
      expect(xf, contains('await _gainFor(t);'),
          reason:
              'jalur crossfade tidak melewati _buildSource; disiplin '
              'muat-lalu-terapkannya sendiri tidak boleh berubah');
    });

    test('rampa crossfade tetap membaca _gainFactor kedua trek', () {
      expect(src, contains('_gainFactor(engine.current)'));
      expect(src, contains('_gainFactor(next)'));
    });

    test('kemajuan alami _onIndexChanged mempertahankan panggilannya', () {
      final idx = bodyBetween(
          'void _onIndexChanged(int sourceIndex)', 'void _syncEngineTo');
      expect(count(idx, 'unawaited(_gainFor(t).then((_) => _applyVolume()));'),
          2,
          reason:
              'cabang pulih-riwayat + cabang ganti-kunci alami tetap '
              'memuat gain trek baru — sisipan corong tidak menggantikan '
              'jalur alami, hanya menutup jalur perintah');
    });
  });
}
