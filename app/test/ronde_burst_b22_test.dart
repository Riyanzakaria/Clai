import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:flutter_test/flutter_test.dart';

Track _track(String id) => Track(
      key: TrackKey('local', id),
      title: 'Lagu $id',
      artistNames: 'Artis $id',
      duration: const Duration(minutes: 3),
      playableRef: id,
    );

/// Cermin pengejar handler (_runGaplessChase) di atas [GaplessSkipAnchor]
/// asli: seek absolut ke indeks jendela jangkar dengan latensi terbang
/// [flightMs] pada jam manual — indeks terbukukan berpindah hanya saat
/// seek mendarat (diproses oleh [elapseMs]). Antrean efektif cermin =
/// trek sesudah indeks terbukukan — hubungan yang sama seperti handler
/// sesudah _onIndexChanged menyelaraskan mesin pada setiap pendaratan.
class _ChaseSim {
  _ChaseSim({required this.window, required this.flightMs, this.booked = 0});

  final List<Track> window;
  final int flightMs;
  int booked;
  int playGen = 0;
  final GaplessSkipAnchor anchor = GaplessSkipAnchor();
  bool chaseRunning = false;
  final List<int> seekTargets = [];
  int _nowMs = 0;
  int? _pendingIndex;
  int _pendingLandMs = -1;

  /// Satu ketukan Next: kemajuan jangkar sinkron + klaim generasi,
  /// persis urutan skipToNext (kemajuan → klaim → tendang pengejar).
  ({Track? target, bool wasValid, bool pastEnd}) tapNext() {
    final adv = anchor.advance(
      validGen: playGen,
      stampGen: playGen + 1,
      windowNow: window,
      bookedIndex: booked,
      effectiveQueue: window.sublist(booked + 1),
      resumeOnCreate: false,
    );
    playGen++;
    if (adv.target != null && anchor.windowIndex >= 0) _kick();
    return adv;
  }

  /// Majukan jam; setiap seek yang jatuh tempo mendarat PADA WAKTU
  /// jatuhnya (seek lanjutan pengejar dihitung dari momen mendarat,
  /// bukan dari akhir jendela elapse) dan pengejar melangkah lagi —
  /// persis loop handler sesudah seek selesai.
  void elapseMs(int ms) {
    final target = _nowMs + ms;
    while (_pendingIndex != null && _pendingLandMs <= target) {
      _nowMs = _pendingLandMs;
      booked = _pendingIndex!;
      _pendingIndex = null;
      _chaseStep();
    }
    _nowMs = target;
  }

  void _kick() {
    if (chaseRunning) return;
    chaseRunning = true;
    _chaseStep();
  }

  /// Satu langkah loop pengejar: terbitkan seek ke indeks jangkar, atau
  /// berhenti (jangkar invalid / di luar jendela / sudah tercapai).
  void _chaseStep() {
    if (!chaseRunning) return;
    if (!anchor.isValidForChase(currentGen: playGen, windowNow: window)) {
      chaseRunning = false;
      return;
    }
    final wIdx = anchor.windowIndex;
    if (wIdx < 0) {
      chaseRunning = false;
      return;
    }
    if (booked >= wIdx) {
      anchor.clear();
      chaseRunning = false;
      return;
    }
    seekTargets.add(wIdx);
    _pendingIndex = wIdx;
    _pendingLandMs = _nowMs + flightMs;
  }
}

void main() {
  group('B-22 — GaplessSkipAnchor (aritmetika murni)', () {
    test('ketukan tunggal dari indeks terbukukan menarget jendela +1', () {
      final window = [for (var i = 0; i < 8; i++) _track('t$i')];
      final anchor = GaplessSkipAnchor();
      final adv = anchor.advance(
        validGen: 0,
        stampGen: 1,
        windowNow: window,
        bookedIndex: 2,
        effectiveQueue: window.sublist(3),
        resumeOnCreate: false,
      );
      expect(adv.target?.key, window[3].key);
      expect(adv.wasValid, isFalse);
      expect(adv.pastEnd, isFalse);
      expect(anchor.windowIndex, 3);
      expect(anchor.queuePos, 0);
      expect(anchor.gen, 1);
    });

    test(
        'burst 5 ketukan tanpa pendaratan menumpuk tepat 5 langkah '
        '(cacat lama: ketukan ke-2..5 menarget transisi yang sama)', () {
      final window = [for (var i = 0; i < 8; i++) _track('t$i')];
      final anchor = GaplessSkipAnchor();
      var gen = 0;
      final targets = <TrackKey>[];
      for (var i = 0; i < 5; i++) {
        final adv = anchor.advance(
          validGen: gen,
          stampGen: gen + 1,
          windowNow: window,
          bookedIndex: 0,
          effectiveQueue: window.sublist(1),
          resumeOnCreate: false,
        );
        gen++;
        expect(adv.pastEnd, isFalse);
        targets.add(adv.target!.key);
      }
      expect(targets, [for (var i = 1; i <= 5; i++) window[i].key]);
      expect(anchor.windowIndex, 5);
    });

    test(
        'pendaratan di tengah burst menyusul jangkar: ketukan berikutnya '
        'tetap memimpin dari jangkar, dan sesudah jangkar tercapai basis '
        'kembali ke indeks terbukukan', () {
      final window = [for (var i = 0; i < 9; i++) _track('t$i')];
      final anchor = GaplessSkipAnchor();
      var gen = 0;
      Track? step(int booked) {
        final adv = anchor.advance(
          validGen: gen,
          stampGen: gen + 1,
          windowNow: window,
          bookedIndex: booked,
          effectiveQueue: window.sublist(booked + 1),
          resumeOnCreate: false,
        );
        gen++;
        return adv.target;
      }

      expect(step(0)?.key, window[1].key);
      expect(step(0)?.key, window[2].key);
      expect(step(0)?.key, window[3].key);
      // Pendaratan parsial ke 2 (belum mencapai jangkar 3): basis tetap jangkar.
      expect(step(2)?.key, window[4].key);
      // Pendaratan mencapai jangkar (4): jangkar gugur, basis = terbukukan.
      expect(step(4)?.key, window[5].key);
    });

    test(
        'mentok di trek terakhir: pastEnd true dan jangkar tidak berubah; '
        'ketukan pertama di trek terakhir juga pastEnd tanpa jangkar', () {
      final window = [for (var i = 0; i < 4; i++) _track('t$i')];
      final anchor = GaplessSkipAnchor();
      var adv = anchor.advance(
        validGen: 0,
        stampGen: 1,
        windowNow: window,
        bookedIndex: 2,
        effectiveQueue: window.sublist(3),
        resumeOnCreate: false,
      );
      expect(adv.target?.key, window[3].key);
      adv = anchor.advance(
        validGen: 1,
        stampGen: 2,
        windowNow: window,
        bookedIndex: 2,
        effectiveQueue: window.sublist(3),
        resumeOnCreate: false,
      );
      expect(adv.pastEnd, isTrue);
      expect(adv.target, isNull);
      expect(adv.wasValid, isTrue);
      expect(anchor.key, window[3].key);
      expect(anchor.windowIndex, 3);
      // Ketukan mentok mencap ulang gen jangkar: ketukan mentok
      // berikutnya tetap sah (bukan basi) dan tetap pastEnd — ia
      // tidak berbalik menarget trek jangkar dari indeks terbukukan.
      expect(anchor.gen, 2);
      adv = anchor.advance(
        validGen: 2,
        stampGen: 3,
        windowNow: window,
        bookedIndex: 2,
        effectiveQueue: window.sublist(3),
        resumeOnCreate: false,
      );
      expect(adv.pastEnd, isTrue);
      expect(adv.wasValid, isTrue);
      expect(anchor.gen, 3);

      final fresh = GaplessSkipAnchor();
      final adv2 = fresh.advance(
        validGen: 0,
        stampGen: 1,
        windowNow: window,
        bookedIndex: 3,
        effectiveQueue: const [],
        resumeOnCreate: false,
      );
      expect(adv2.pastEnd, isTrue);
      expect(adv2.wasValid, isFalse);
      expect(fresh.isSet, isFalse);
    });

    test(
        'target melewati tepi jendela: jangkar keluar jendela memakai '
        'posisi antrean, lalu ketukan berikutnya melangkah dari sana',
        () {
      final all = [for (var i = 0; i < 8; i++) _track('t$i')];
      final window = all.sublist(0, 4); // jendela hanya memuat t0..t3
      final anchor = GaplessSkipAnchor();
      var gen = 0;
      Track? step() {
        final adv = anchor.advance(
          validGen: gen,
          stampGen: gen + 1,
          windowNow: window,
          bookedIndex: 1,
          effectiveQueue: all.sublist(2), // antrean efektif sesudah t1
          resumeOnCreate: false,
        );
        gen++;
        return adv.target;
      }

      expect(step()?.key, all[2].key);
      expect(anchor.windowIndex, 2);
      expect(step()?.key, all[3].key);
      expect(anchor.windowIndex, 3);
      // Tepi jendela: target berikutnya di luar jendela.
      expect(step()?.key, all[4].key);
      expect(anchor.windowIndex, -1);
      expect(anchor.queuePos, 2);
      // Basis jangkar luar jendela: penerus antrean berikutnya.
      expect(step()?.key, all[5].key);
      expect(anchor.queuePos, 3);
    });

    test(
        'invalidasi: klaim generasi asing, daftar jendela terganti, dan '
        'isi jendela bergeser sama-sama menggugurkan jangkar', () {
      final window = [for (var i = 0; i < 6; i++) _track('t$i')];
      GaplessSkipAnchor seeded() {
        final a = GaplessSkipAnchor();
        a.advance(
          validGen: 0,
          stampGen: 1,
          windowNow: window,
          bookedIndex: 0,
          effectiveQueue: window.sublist(1),
          resumeOnCreate: false,
        );
        return a;
      }

      // Generasi asing mengklaim (jumpTo/jeda/dll): basis kembali ke terbukukan.
      var adv = seeded().advance(
        validGen: 99,
        stampGen: 100,
        windowNow: window,
        bookedIndex: 0,
        effectiveQueue: window.sublist(1),
        resumeOnCreate: false,
      );
      expect(adv.wasValid, isFalse);
      expect(adv.target?.key, window[1].key);

      // Jendela dibangun ulang (objek daftar baru, isi sama): gugur.
      adv = seeded().advance(
        validGen: 1,
        stampGen: 2,
        windowNow: List<Track>.of(window),
        bookedIndex: 0,
        effectiveQueue: window.sublist(1),
        resumeOnCreate: false,
      );
      expect(adv.wasValid, isFalse);
      expect(adv.target?.key, window[1].key);

      // Jendela bergeser isinya (identitas daftar berubah): gugur.
      final shifted = List<Track>.of(window);
      shifted[1] = _track('lain');
      final a3 = seeded();
      adv = a3.advance(
        validGen: 1,
        stampGen: 2,
        windowNow: shifted,
        bookedIndex: 0,
        effectiveQueue: shifted.sublist(1),
        resumeOnCreate: false,
      );
      expect(adv.wasValid, isFalse);
    });

    test('isValidForChase: segar true; clear/generasi/jendela lain false',
        () {
      final window = [for (var i = 0; i < 6; i++) _track('t$i')];
      final anchor = GaplessSkipAnchor();
      anchor.advance(
        validGen: 0,
        stampGen: 1,
        windowNow: window,
        bookedIndex: 0,
        effectiveQueue: window.sublist(1),
        resumeOnCreate: true,
      );
      expect(
        anchor.isValidForChase(currentGen: 1, windowNow: window),
        isTrue,
      );
      expect(
        anchor.isValidForChase(currentGen: 2, windowNow: window),
        isFalse,
      );
      expect(
        anchor.isValidForChase(
          currentGen: 1,
          windowNow: List<Track>.of(window),
        ),
        isFalse,
      );
      expect(anchor.resume, isTrue);
      anchor.clear();
      expect(anchor.isSet, isFalse);
      expect(
        anchor.isValidForChase(currentGen: 1, windowNow: window),
        isFalse,
      );
    });

    test('basis tak terpetakan (booked -1, tanpa jangkar): jalur warisan',
        () {
      final anchor = GaplessSkipAnchor();
      final adv = anchor.advance(
        validGen: 0,
        stampGen: 1,
        windowNow: const [],
        bookedIndex: -1,
        effectiveQueue: const [],
        resumeOnCreate: false,
      );
      expect(adv.target, isNull);
      expect(adv.wasValid, isFalse);
      expect(adv.pastEnd, isFalse);
      expect(anchor.isSet, isFalse);
    });
  });

  group('B-22 — formasi burst (cermin pengejar, jam manual)', () {
    test(
        'lokal: 5 ketukan @150 ms, seek terbang 400 ms -> maju tepat 5, '
        'target seek monoton menyatu [1, 3, 5]', () {
      final tracks = [for (var i = 0; i < 10; i++) _track('t$i')];
      final sim = _ChaseSim(window: tracks, flightMs: 400);
      for (var i = 0; i < 5; i++) {
        sim.tapNext();
        sim.elapseMs(150);
      }
      sim.elapseMs(3000);
      expect(sim.booked, 5);
      expect(sim.seekTargets, [1, 3, 5]);
      expect(sim.anchor.isSet, isFalse);
    });

    test(
        'online: 6 ketukan @1 dtk, seek terbang 1,8 dtk -> maju tepat 6',
        () {
      final tracks = [for (var i = 0; i < 12; i++) _track('t$i')];
      final sim = _ChaseSim(window: tracks, flightMs: 1800);
      for (var i = 0; i < 6; i++) {
        sim.tapNext();
        sim.elapseMs(1000);
      }
      sim.elapseMs(8000);
      expect(sim.booked, 6);
      // Target seek tidak pernah mundur dan tidak pernah mengulang
      // transisi yang sama (inti cacat B-22).
      for (var i = 1; i < sim.seekTargets.length; i++) {
        expect(sim.seekTargets[i], greaterThan(sim.seekTargets[i - 1]));
      }
      expect(sim.seekTargets.last, 6);
    });

    test(
        'ujung antrean: burst berhenti tepat di trek terakhir, ketukan '
        'lebih melaporkan pastEnd dan pengejaran tetap mendarat', () {
      final tracks = [for (var i = 0; i < 6; i++) _track('t$i')];
      final sim = _ChaseSim(window: tracks, flightMs: 300, booked: 3);
      final results = <({Track? target, bool wasValid, bool pastEnd})>[];
      for (var i = 0; i < 5; i++) {
        results.add(sim.tapNext());
        sim.elapseMs(150);
      }
      sim.elapseMs(2000);
      expect(results[0].target?.key, tracks[4].key);
      expect(results[1].target?.key, tracks[5].key);
      expect(results[2].pastEnd, isTrue);
      expect(results[3].pastEnd, isTrue);
      expect(results[4].pastEnd, isTrue);
      expect(sim.booked, 5);
    });

    test(
        'perintah Mundur (clear jangkar) menghentikan pengejaran; '
        'ketukan Next sesudahnya berjangkar dari posisi terbukukan', () {
      final tracks = [for (var i = 0; i < 10; i++) _track('t$i')];
      final sim = _ChaseSim(window: tracks, flightMs: 500);
      sim.tapNext();
      sim.tapNext();
      sim.tapNext();
      // Seek pertama (ke 1) mendarat di 500 ms, pengejar lanjut ke
      // jangkar terakhir (3) dan mendarat di 1000 ms.
      sim.elapseMs(1000);
      expect(sim.booked, 3);
      expect(sim.seekTargets, [1, 3]);
      expect(sim.anchor.isSet, isFalse);
      // Burst baru sesudah mendarat: basis = terbukukan.
      final adv = sim.tapNext();
      expect(adv.target?.key, tracks[4].key);
      // Mundur di tengah terbang: jangkar dibersihkan (skipToPrevious).
      sim.anchor.clear();
      sim.elapseMs(2000);
      // Seek yang sudah terlanjur terbang boleh mendarat, tetapi
      // pengejar tidak menerbitkan seek baru sesudah clear.
      expect(sim.seekTargets, [1, 3, 4]);
      expect(sim.chaseRunning, isFalse);
    });
  });

  group('B-22 — kontrak kabel sumber (audio_handler.dart)', () {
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

    test(
        'skipToNext: kemajuan jangkar sinkron SEBELUM _logPerintahLompat '
        'dan klaim; log memakai target jangkar; tepat satu klaim ++_playGen',
        () {
      final body = bodyBetween(
        'Future<void> skipToNext() async',
        'Future<void> skipToPrevious() async',
      );
      final advAt = body.indexOf('_glAnchor.advance(');
      final logAt = body.lastIndexOf('_logPerintahLompat(');
      final claimAt = body.indexOf('final gen = ++_playGen;');
      expect(advAt, greaterThanOrEqualTo(0));
      expect(logAt, greaterThan(advAt));
      expect(claimAt, greaterThan(logAt));
      expect(body, contains('glTarget.title'));
      expect('++_playGen'.allMatches(body).length, 1);
    });

    test(
        'pengejar memakai seek absolut berindeks jangkar dan berhenti '
        'pada invalidasi; skipToPrevious membersihkan jangkar', () {
      final chase = bodyBetween(
        'Future<void> _runGaplessChase() async',
        'Future<void> skipToNext() async',
      );
      expect(chase, contains('_glAnchor.isValidForChase('));
      expect(
        chase,
        contains('await _player.seek(Duration.zero, index: wIdx);'),
      );
      expect(chase, contains('_skipTargets.record(key, DateTime.now());'));
      final prev = bodyBetween(
        'Future<void> skipToPrevious() async',
        'Future<void> _previousViaHistoryCore',
      );
      expect(prev, contains('_glAnchor.clear();'));
    });

    test(
        'rute skipToNext: target dalam jendela -> _verifyAdvance + '
        '_kickGaplessChase; target luar jendela -> jalan kaki takeNext '
        'sampai kunci jangkar di blok ekor', () {
      final body = bodyBetween(
        'Future<void> skipToNext() async',
        'Future<void> skipToPrevious() async',
      );
      expect(
        body,
        contains(
            'if (!ignoreGlWindow && glTarget != null && _glAnchor.windowIndex >= 0)'));
      expect(body, contains('_kickGaplessChase();'));
      expect(
        body,
        contains('while (engine.current?.key != glTarget.key && steps < 64)'),
      );
      expect(body, contains('_glAnchor.clear();'));
    });
  });
}
