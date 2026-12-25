import 'dart:io';

import 'package:clai/player/crossfade.dart';
import 'package:clai/services/ambient_theme.dart';
import 'package:flutter_test/flutter_test.dart';

/// Ronde 8105 — perbaikan dua target dari vonis HP atas 8104
/// ("lagu kejeda, waveform mati, transisi ga jalan").
///
/// Bukti bangku 8105 (builds/bukti-ronde-8105/BANGKU.md §2–§4):
///
/// (B-XF) TERTANGKAP: dalam jendela gangguan (pesawat), preload WIRO
/// gagal sekali dan TAK PERNAH dicoba lagi sebelum batas; batas
/// jatuh ke jalur cadangan (panjat tangga penuh dalam keheningan,
/// loading-abadi 25 dtk) — kriteria ≥3 dtk terlampaui jauh. Kunci:
/// B-P1 coba-ulang preload terjadwal (maks 3/kepala, jeda ≥4 dtk,
/// sisa ≥ ramp+2 dtk) + B-P2 pakai preload yang sudah terpasang.
///
/// (B-GL) TERTANGKAP: dalam pemadaman yang menutupi penyisipan,
/// anak malas WIRO gagal resolusi, batas maju ke anak yang belum
/// siap, pemain diam ≈28 dtk lalu lewati — kriteria ≥3 dtk
/// terlampaui. Kunci: B-P3 panaskan resolusi kepala berikut saat
/// sisa ≤20 dtk (resolusi eager mengisi cache resolver yang sama
/// dengan yang dipakai anak malas nantinya).
///
/// (A) TIDAK TERTANGKAP → TERBUKTI-KODE: soak 61 menit, RMS total
/// naik monoton (755→2245→2720), penjaga tak pernah menembak
/// (jaga 0). Mekanisme waveform-mati yang TERBUKTI bukan kematian
/// RMS: durasi tak terkomit → feed dibuang durasi0 → ember kosong
/// (ei168 0 writes/7 menit, durasi "–"). Kunci: A-P1 detak per sesi,
/// A-P2 penegasan atomik visRestart, A-P3 log penegasan diperkaya,
/// A-P4 tegaskan sesudah pulih tangga, A-P5 durasi perekam fallback
/// ke durasi pemain berbunyi.
///
/// Handler konkret tidak bisa dibangun di unit test (konstruktor
/// menyentuh kanal platform — kendala yang sama dicatat suite
/// 8054/8055/8057/8104); yang dikunci di sini adalah PREDIKAT
/// MURNI + KONTRAK SUMBERNYA, pasangan bukti bangkunya.
void main() {
  final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();
  final appSrc = File('lib/app.dart').readAsStringSync();
  final fxSrc =
      File('lib/services/audio_fx_service.dart').readAsStringSync();
  final nativeSrc = File(
    'android/app/src/main/kotlin/com/riyanzakaria/clai/MainActivity.kt',
  ).readAsStringSync();
  final crossfadeSrc = File('lib/player/crossfade.dart').readAsStringSync();
  final themeSrc =
      File('lib/services/ambient_theme.dart').readAsStringSync();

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

  group('B-P1 — predikat coba-ulang preload (murni)', () {
    test('coba-ulang bila kepala masih kepala, anggaran ada, jeda & sisa cukup', () {
      expect(
        preloadRetryDue(
          failedKey: 'k1',
          headKey: 'k1',
          retryCount: 0,
          msSinceFailure: 5000,
          remainingMs: 12000,
          rampMs: 6000,
        ),
        isTrue,
      );
    });

    test('tidak coba-ulang bila kepala sudah berganti', () {
      expect(
        preloadRetryDue(
          failedKey: 'k1',
          headKey: 'k2',
          retryCount: 0,
          msSinceFailure: 5000,
          remainingMs: 12000,
          rampMs: 6000,
        ),
        isFalse,
      );
    });

    test('tidak coba-ulang bila anggaran habis (maks 3 per kepala)', () {
      expect(
        preloadRetryDue(
          failedKey: 'k1',
          headKey: 'k1',
          retryCount: 3,
          msSinceFailure: 5000,
          remainingMs: 12000,
          rampMs: 6000,
        ),
        isFalse,
      );
    });

    test('tidak coba-ulang bila kegagalan masih segar (<4 dtk)', () {
      expect(
        preloadRetryDue(
          failedKey: 'k1',
          headKey: 'k1',
          retryCount: 0,
          msSinceFailure: 2000,
          remainingMs: 12000,
          rampMs: 6000,
        ),
        isFalse,
      );
    });

    test('tidak coba-ulang bila sisa tak cukup untuk ramp+2 dtk', () {
      expect(
        preloadRetryDue(
          failedKey: 'k1',
          headKey: 'k1',
          retryCount: 0,
          msSinceFailure: 5000,
          remainingMs: 7000,
          rampMs: 6000,
        ),
        isFalse,
      );
    });
  });

  group('B-P3 — predikat pemanas gapless (murni)', () {
    test('panaskan dalam jendela 20 dtk tanpa sukses segar', () {
      expect(
        gaplessPrewarmDue(
          retryCount: 0,
          msSinceLastAttempt: null,
          msSinceLastSuccess: null,
          remainingMs: 15000,
        ),
        isTrue,
      );
    });

    test('tidak panaskan di luar jendela (>20 dtk atau sudah lewat)', () {
      expect(
        gaplessPrewarmDue(
          retryCount: 0,
          msSinceLastAttempt: null,
          msSinceLastSuccess: null,
          remainingMs: 25000,
        ),
        isFalse,
      );
      expect(
        gaplessPrewarmDue(
          retryCount: 0,
          msSinceLastAttempt: null,
          msSinceLastSuccess: null,
          remainingMs: 0,
        ),
        isFalse,
      );
    });

    test('tidak panaskan bila sukses terakhir masih segar (<30 dtk)', () {
      expect(
        gaplessPrewarmDue(
          retryCount: 0,
          msSinceLastAttempt: 40000,
          msSinceLastSuccess: 10000,
          remainingMs: 15000,
        ),
        isFalse,
      );
    });

    test('tidak panaskan bila anggaran habis atau percobaan masih segar', () {
      expect(
        gaplessPrewarmDue(
          retryCount: 3,
          msSinceLastAttempt: 40000,
          msSinceLastSuccess: null,
          remainingMs: 15000,
        ),
        isFalse,
      );
      expect(
        gaplessPrewarmDue(
          retryCount: 0,
          msSinceLastAttempt: 2000,
          msSinceLastSuccess: null,
          remainingMs: 15000,
        ),
        isFalse,
      );
    });
  });

  group('A-P1 — usia detak RMS sesi aktif (murni)', () {
    final now = DateTime(2026, 11, 30, 21, 0, 0);
    test('detak sesi aktif menang atas detak global yang lebih segar', () {
      expect(
        rmsHeartbeatAgeMs(
          bySession: {5: now.subtract(const Duration(seconds: 30))},
          activeSessionId: 5,
          fallbackLastRmsAt: now,
          now: now,
        ),
        30000,
      );
    });

    test('fallback ke global bila sesi aktif tak dikenal', () {
      expect(
        rmsHeartbeatAgeMs(
          bySession: {5: now.subtract(const Duration(seconds: 30))},
          activeSessionId: 9,
          fallbackLastRmsAt: now.subtract(const Duration(seconds: 2)),
          now: now,
        ),
        2000,
      );
    });

    test('null bila tak ada detak sama sekali', () {
      expect(
        rmsHeartbeatAgeMs(
          bySession: {},
          activeSessionId: null,
          fallbackLastRmsAt: null,
          now: now,
        ),
        isNull,
      );
    });
  });

  group('A-P1 — detak per sesi di handler + cangkang', () {
    test('noteRmsHeartbeat menerima sessionId dan menyimpan per sesi', () {
      expect(handlerSrc.contains('void noteRmsHeartbeat([int? sessionId])'),
          isTrue);
      expect(handlerSrc.contains('_lastRmsAtBySession'), isTrue);
      expect(
        handlerSrc.contains(
            'if (sessionId != null) _lastRmsAtBySession[sessionId] = now;'),
        isTrue,
      );
    });

    test('penjaga memakai usia detak sesi aktif, bukan detak global', () {
      final body = bodyOf(
        handlerSrc,
        'void _startVisWatchdog() {',
        'Future<void> setBreathVisWanted(bool want) async {',
      );
      final ageAt = body.indexOf('rmsHeartbeatAgeMs(');
      expect(ageAt, greaterThanOrEqualTo(0));
      expect(body.indexOf('activeSessionId: activeAudioSessionId'),
          greaterThan(ageAt));
      expect(body.indexOf('fallbackLastRmsAt: _lastRmsAt'),
          greaterThan(ageAt));
    });

    test('app.dart memanggil detak dengan sesi pemilik peristiwa', () {
      expect(appSrc.contains('handler.noteRmsHeartbeat(evSession);'), isTrue);
      expect(appSrc.contains('handler.noteRmsHeartbeat();'), isFalse);
    });
  });

  group('A-P2 — penegasan atomik visRestart', () {
    test('natif: visRestart melepas lalu membuat baru (bukan no-op-true)', () {
      final body = bodyOf(
        nativeSrc,
        'private fun visRestart(sessionId: Int): Boolean {',
        'private fun visStop(sessionId: Int) {',
      );
      expect(body.contains('visStop(sessionId)'), isTrue);
      expect(body.contains('return visStart(sessionId)'), isTrue);
      expect(body.contains('containsKey'), isFalse);
    });

    test('natif: cabang kanal visRestart memakai kontrak hasil visStart', () {
      final at = nativeSrc.indexOf('"visRestart" -> {');
      expect(at, greaterThanOrEqualTo(0));
      final window = nativeSrc.substring(at, at + 600);
      expect(window.contains('result.success(true)'), isTrue);
      expect(window.contains('result.error("vis-gagal"'), isTrue);
    });

    test('Dart: visRestart ada di service dan dipakai jalur forceRestart', () {
      expect(fxSrc.contains('Future<bool> visRestart(int sessionId)'), isTrue);
      expect(fxSrc.contains("'visRestart'"), isTrue);
      final body = bodyOf(
        handlerSrc,
        'Future<VisSyncResult> _syncVisualizerNow(',
        'Future<void> reassertVisualizer()',
      );
      final restartAt = body.indexOf('await _fx.visRestart(id)');
      expect(restartAt, greaterThanOrEqualTo(0));
      expect(body.indexOf('forceRestart'), lessThan(restartAt));
    });
  });

  group('A-P3 — log penegasan diperkaya', () {
    test('penjaga mencatat SESUDAH sync, dengan hasil per sesi + fxCounts', () {
      final body = bodyOf(
        handlerSrc,
        'void _startVisWatchdog() {',
        'Future<void> setBreathVisWanted(bool want) async {',
      );
      final syncAt = body.indexOf('_syncVisualizer(forceRestart: true)');
      expect(syncAt, greaterThanOrEqualTo(0));
      final after = body.substring(syncAt);
      expect(after.contains("'vis-jaga-ulang'"), isTrue);
      expect(after.contains('fxCounts()'), isTrue);
      expect(after.contains('mulai:'), isTrue);
      expect(after.contains('sesi sasaran'), isTrue);
      // Bukti urutan: log 'vis-jaga-ulang' HANYA muncul sesudah
      // pemanggilan _syncVisualizer di badan penjaga (bukan sebelumnya
      // seperti dulu) — dicek lewat `after` di atas.
    });

    test('detail penuh pada ke-1, tiap ke-10, atau saat hasil berubah', () {
      expect(handlerSrc.contains('_lastVisReassertSignature'), isTrue);
      expect(handlerSrc.contains('n == 1 ||'), isTrue);
      expect(handlerSrc.contains('n % 10 == 0'), isTrue);
    });
  });

  group('A-P4 — tegaskan sesudah pulih tangga', () {
    test('tiga situs pemulihan yang memasang ulang sumber menegaskannya', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _recoverFromPlayerError(Object e) async {',
        'Future<void> onTaskRemoved() async {',
      );
      final helperBody = bodyOf(
        handlerSrc,
        'Future<({bool done, int recoveryGen})> _tryGaplessSameTrackRebuild(',
        'Future<void> _recoverFromPlayerError(Object e) async {',
      );
      final hits = 'unawaited(reassertVisualizer());'.allMatches(body).length;
      expect(hits, 1,
          reason: 'cabang crossfade menegaskan ulang visualizer inline');
      expect(helperBody, contains('unawaited(reassertVisualizer());'),
          reason: 'helper rebuild gapless menegaskan ulang visualizer');
      expect('_tryGaplessSameTrackRebuild('.allMatches(body).length, 2,
          reason: 'dua cabang gapless memanggil helper tersebut');
    });
  });

  group('A-P5 — durasi perekam fallback ke durasi pemain berbunyi', () {
    test('getter soundingSingleDuration hanya mode crossfade', () {
      final at = handlerSrc.indexOf('Duration? get soundingSingleDuration');
      expect(at, greaterThanOrEqualTo(0));
      final window = handlerSrc.substring(at, at + 200);
      expect(window.contains('_xfMode ? _activePlayer.duration : null'),
          isTrue);
    });

    test('app.dart memakai fallback itu sesudah mediaItem', () {
      final at = appSrc.indexOf('handler.soundingSingleDuration');
      expect(at, greaterThanOrEqualTo(0));
      final window = appSrc.substring(at - 200, at + 50);
      expect(window.contains('handler.mediaItem.valueOrNull?.duration'),
          isTrue);
    });
  });

  group('B-P1 — coba-ulang preload terjadwal di _xfTick', () {
    test('cabang coba-ulang ada dengan log dan pemanggilan preload', () {
      final body = bodyOf(
        handlerSrc,
        'void _xfTick() {',
        'Future<void> _xfPreload(',
      );
      final retryAt = body.indexOf('preloadRetryDue(');
      expect(retryAt, greaterThanOrEqualTo(0));
      final window = body.substring(retryAt);
      expect(window.contains("'crossfade-preload-coba-lagi'"), isTrue);
      expect(window.contains('_xfPreloadRetryCount++'), isTrue);
      expect(window.contains('unawaited(_xfPreload(head))'), isTrue);
    });

    test('kegagalan mencatat waktu; _xfPlayCurrent membersihkan anggaran', () {
      expect(handlerSrc.contains('_xfPreloadFailedAt = DateTime.now();'),
          isTrue);
      final playBody = bodyOf(
        handlerSrc,
        'Future<void> _xfPlayCurrent(',
        '/// Satu detak monitor (200 ms)',
      );
      expect(playBody.contains('_xfPreloadFailedAt = null;'), isTrue);
      expect(playBody.contains('_xfPreloadRetryCount = 0;'), isTrue);
    });

    test('predikat retry dipakai dari crossfade.dart, bukan duplikat lokal', () {
      expect(crossfadeSrc.contains('bool preloadRetryDue({'), isTrue);
    });
  });

  group('B-P2 — pakai preload terpasang di _xfAdvanceAfterEnd', () {
    test('kedua cabang maju memakai _xfUsePreloadedOrPlay', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfAdvanceAfterEnd() async {',
        '/// Alih gapless → crossfade di batas lagu',
      );
      final hits = '_xfUsePreloadedOrPlay(next)'.allMatches(body).length;
      expect(hits, 2, reason: 'cabang antrean + cabang isi-ulang');
      expect(body.contains('await _xfPlayCurrent(next);'), isFalse);
    });

    test('_xfSwapToPreloaded menukar tanpa memasang ulang', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _xfSwapToPreloaded(Track next) async {',
        'Future<void> _xfUsePreloadedOrPlay(Track next) async {',
      );
      expect(body.contains('_startPlaybackAsync(incoming);'), isTrue);
      expect(body.contains('await outgoing.pause();'), isTrue);
      expect(body.contains('_xfActiveB = !_xfActiveB;'), isTrue);
      expect(body.contains('_xfPreloaded = null;'), isTrue);
      expect(body.contains('setAudioSource'), isFalse,
          reason: 'tukar tidak memasang ulang sumber');
      expect(body.contains("'crossfade-tukar-preload'"), isTrue);
    });
  });

  group('B-P3 — pemanas resolusi gapless', () {
    test('_gaplessPrewarm memakai resolusi eager anak adaptif', () {
      final body = bodyOf(
        handlerSrc,
        'Future<void> _gaplessPrewarm(Track head) async {',
        'Future<bool> _rebuildTail(',
      );
      expect(body.contains('LoadLadder.rungAdaptiveUri'), isTrue);
      expect(body.contains('strict: true'), isTrue);
      expect(body.contains("'gapless-prewarm'"), isTrue);
      expect(body.contains("'gapless-prewarm-gagal'"), isTrue);
      expect(body.contains('_rebuildTail'), isFalse,
          reason: 'pemanas tidak memasang ulang sumber');
    });

    test('pengait di tik stall memakai predikat + satu pemanas sekali waktu', () {
      final body = bodyOf(
        handlerSrc,
        '_stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {',
        '// Pengawas isi ulang (v4.4.2)',
      );
      final hookAt = body.indexOf('gaplessPrewarmDue(');
      expect(hookAt, greaterThanOrEqualTo(0));
      final window = body.substring(hookAt);
      expect(window.contains('unawaited(_gaplessPrewarm(head))'), isTrue);
      expect(body.contains("if (!_xfMode && p.playing)"), isTrue);
      expect(body.contains("_gaplessPrewarmInFlightKey == null"), isTrue);
    });

    test('predikat pemanas dipakai dari crossfade.dart, bukan duplikat lokal', () {
      expect(crossfadeSrc.contains('bool gaplessPrewarmDue({'), isTrue);
    });
  });

  group('A-P1 — predikat detak dipakai dari ambient_theme.dart', () {
    test('rmsHeartbeatAgeMs didefinisikan sekali di service theme', () {
      expect(themeSrc.contains('int? rmsHeartbeatAgeMs({'), isTrue);
    });
  });
}
