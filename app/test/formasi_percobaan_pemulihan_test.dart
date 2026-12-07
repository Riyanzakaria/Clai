// Formasi penerimaan percobaan pemulihan terjadwal (probation) dan
// keadaan akhir antrean, di atas platform palsu yang setia-ExoPlayer
// (lihat formasi_bangku_harness.dart): badai cap berakhir di
// keadaan akhir antrean (episode autoStop tanpa spanduk — ekonomi
// terminal, vonis pemilik produk 7 Des); trek tertahan yang belum
// pernah dicoba lalu dicoba lagi secara asli oleh penggerak
// percobaan dalam batasnya — hidup lagi bila treknya sehat,
// mengunci lagi dengan bersih (gagalBeruntun=1) bila tidak.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18749;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  test(
    'crossfade berakhir di terminal lalu trek sehat yang terdampar '
    'dicoba terjadwal: sesi hidup lagi',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final tracks = [
          bt('r3g'),
          bt('r3a'),
          bt('r3b'),
          bt('r3c'),
          bt('r3z', secs: 60),
        ];
        for (final f in ['r3a', 'r3b', 'r3c']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R3'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): badai ini
        // berakhir di keadaan akhir antrean (episode autoStop
        // tanpa spanduk), bukan kunci berhenti-otomatis — trek
        // sehat r3z terpotong sebagai pengikut dan menjadi trek
        // tertahan yang dicoba penggerak percobaan.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(
          tap.has('berhenti-otomatis'),
          isFalse,
          reason: 'badai cap tidak memancarkan spanduk '
              'berhenti-otomatis\n${tap.dump()}',
        );
        expect(
          await waitFor(
            () =>
                world.playingNow && s.handler.engine.current?.id == 'r3z',
            label: 'percobaan terjadwal menghidupkan r3z',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek sehat yang terdampar oleh terminal harus '
              'dicoba secara asli oleh percobaan terjadwal\n'
              '${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue);
        expect(s.handler.lastPauseCause.name, 'none');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 420)),
  );

  test(
    'crossfade terkunci dan kandidat percobaan sungguh gagal: '
    'mengunci lagi dengan bersih, satu kegagalan per percobaan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final tracks = [
          bt('n3g'),
          bt('n3a'),
          bt('n3b'),
          bt('n3c'),
          bt('n3z'),
        ];
        for (final f in ['n3a', 'n3b', 'n3c', 'n3z']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R3-neg'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): badai
        // berakhir di keadaan akhir antrean dulu; SATU-SATUNYA
        // berhenti-otomatis di formasi ini adalah kunci-ulang
        // sesudah percobaan terjadwal atas trek tertahan sungguh
        // gagal secara asli.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(
          await waitFor(
            () => tap.countKind('berhenti-otomatis') >= 1,
            label: 'kunci ulang sesudah percobaan gagal',
            timeout: const Duration(seconds: 240),
          ),
          isTrue,
          reason: 'percobaan terjadwal atas trek yang sungguh gagal '
              'harus mengunci lagi tepat sekali\n${tap.dump()}',
        );
        tap.drain();
        final stops = tap.ofKind('berhenti-otomatis');
        expect(stops.length, 1);
        expect(stops.single.detail, contains('gagalBeruntun=1'));
        expect(world.playingNow, isFalse);
        expect(s.handler.lastPauseCause.name, 'autoStop');
        // Jeda percobaan berikutnya 120 dtk: dalam 30 dtk berikutnya
        // tidak boleh ada kunci ketiga maupun bunyi.
        final before = tap.countKind('berhenti-otomatis');
        await Future<void>.delayed(const Duration(seconds: 30));
        tap.drain();
        expect(tap.countKind('berhenti-otomatis'), before);
        expect(world.playingNow, isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 420)),
  );

  test(
    'larik potongan menghabiskan antrean di trek yang belum dicoba: '
    'keadaan akhir antrean, lalu percobaan terjadwal mencobanya',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final tracks = [
          bt('r5g'),
          bt('r5f'),
          bt('r5a'),
          bt('r5b'),
          bt('r5c'),
          bt('r5d'),
          bt('r5e', secs: 60),
        ];
        s.provider.modes['r5f'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R5'));
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'keadaan akhir antrean untuk trek sisa potongan',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek yang lahir dari potongan dan tidak pernah '
              'dicoba harus masuk keadaan akhir antrean, bukan '
              'dihukum sebagai kegagalan\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.has('berhenti-otomatis'),
          isFalse,
          reason: 'tidak ada kegagalan di larik ini\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu r5e').length,
          0,
          reason: 'trek sisa potongan tidak boleh diatribusi '
              'kegagalan asli\n${tap.dump()}',
        );
        // Amendemen-2b (D-D): kiriman potongan yang sama tercatat
        // dengan kind keluarganya — tepat satu baris
        // 'pemulihan-potong' untuk trek sisa.
        expect(
          tap.ofKindWith('pemulihan-potong', 'Lagu r5e').length,
          1,
          reason: 'kiriman potongan trek sisa harus tercatat '
              'sebagai pemulihan-potong tepat sekali\n${tap.dump()}',
        );
        expect(
          s.noticesWith('Queue finished'),
          1,
          reason: 'pemberitahuan akhir antrean tepat sekali per '
              'episode (Item C)',
        );
        expect(s.handler.lastPauseCause.name, 'autoStop');
        expect(s.handler.engine.current?.id, 'r5e');
        // Percobaan terjadwal mencobanya secara asli: treknya sehat,
        // jadi sesi hidup lagi di trek itu.
        expect(
          await waitFor(
            () =>
                world.playingNow && s.handler.engine.current?.id == 'r5e',
            label: 'percobaan terjadwal menghidupkan trek sisa potongan',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'percobaan terjadwal harus mencoba trek sisa '
              'potongan secara asli\n${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue);
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 480)),
  );

  test(
    'sesi terkunci: isi ulang otonom tidak berjalan selama kunci, '
    'antrean tidak tumbuh',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final sessionIds = {'r8g', 'r8a', 'r8b', 'r8c', 'r8d', 'r8e'};
        final tracks = [
          bt('r8g'),
          bt('r8a'),
          bt('r8b'),
          bt('r8c'),
          bt('r8d'),
          bt('r8e'),
        ];
        for (final f in ['r8a', 'r8b', 'r8c', 'r8d', 'r8e']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R8'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): sesi
        // berakhir di keadaan akhir antrean — semua pengikut
        // terpotong dan terkonsumsi, antrean efektif kosong.
        // Maksud formasi ini tidak berubah: selama episode
        // autoStop itu, isi ulang otonom tidak boleh berjalan,
        // antrean tidak boleh tumbuh, dan tidak ada trek asing
        // yang ditarik masuk (percobaan terjadwal atas trek
        // tertahan adalah jalur sesi sendiri, bukan isi ulang).
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: tap.dump(),
        );
        final queueAtLatch = s.handler.engine.effectiveQueue.length;
        expect(queueAtLatch, 0,
            reason: 'semua pengikut terkonsumsi oleh larik potongan');
        final foreignAtLatch = s.provider.resolveCalls
            .where((id) => !sessionIds.contains(id))
            .length;
        // Dua tik isi-ulang (20 dtk) penuh selama terkunci.
        await Future<void>.delayed(const Duration(seconds: 45));
        tap.drain();
        expect(
          tap.countKind('autoplay-isi-ulang'),
          0,
          reason: 'isi ulang tidak boleh berjalan selama episode '
              'autoStop keadaan akhir antrean\n${tap.dump()}',
        );
        expect(
          s.handler.engine.effectiveQueue.length,
          lessThanOrEqualTo(queueAtLatch),
          reason: 'antrean tidak boleh tumbuh selama terkunci',
        );
        expect(
          s.provider.resolveCalls
              .where((id) => !sessionIds.contains(id))
              .length,
          foreignAtLatch,
          reason: 'tidak ada trek asing yang ditarik masuk',
        );
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'gapless terkunci dan kandidat percobaan sungguh gagal: '
    'mengunci lagi dengan bersih',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('b9g'),
          bt('b9a'),
          bt('b9b'),
          bt('b9c'),
          bt('b9z'),
        ];
        for (final f in ['b9a', 'b9b', 'b9c', 'b9z']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R9b'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): badai
        // gapless berakhir di keadaan akhir antrean dulu;
        // SATU-SATUNYA berhenti-otomatis adalah kunci-ulang
        // sesudah percobaan terjadwal atas trek tertahan sungguh
        // gagal secara asli.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi gapless berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 180),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(
          await waitFor(
            () => tap.countKind('berhenti-otomatis') >= 1,
            label: 'kunci ulang gapless sesudah percobaan gagal',
            timeout: const Duration(seconds: 300),
          ),
          isTrue,
          reason: 'percobaan gapless atas trek yang sungguh gagal '
              'harus mengunci lagi tepat sekali\n${tap.dump()}',
        );
        tap.drain();
        final stops = tap.ofKind('berhenti-otomatis');
        expect(stops.length, 1);
        expect(stops.single.detail, contains('gagalBeruntun=1'));
        expect(stops.single.detail, contains('jalur=gapless'));
        expect(world.playingNow, isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 480)),
  );

  test(
    'gapless berakhir di terminal lalu trek sehat yang terdampar '
    'dicoba terjadwal: sesi hidup lagi',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('c9g'),
          bt('c9a'),
          bt('c9b'),
          bt('c9c'),
          bt('c9z', secs: 60),
        ];
        for (final f in ['c9a', 'c9b', 'c9c']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R9c'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): sesi
        // berakhir di keadaan akhir antrean, bukan kunci
        // berhenti-otomatis; trek sehat c9z adalah trek tertahan
        // yang dicoba penggerak percobaan.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi gapless berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 180),
          ),
          isTrue,
          reason: tap.dump(),
        );
        expect(
          tap.has('berhenti-otomatis'),
          isFalse,
          reason: 'badai cap tidak memancarkan spanduk '
              'berhenti-otomatis\n${tap.dump()}',
        );
        expect(
          await waitFor(
            () =>
                world.playingNow && s.handler.engine.current?.id == 'c9z',
            label: 'percobaan terjadwal menghidupkan c9z',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek sehat yang terdampar harus dicoba secara '
              'asli oleh percobaan terjadwal\n${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue);
        expect(s.handler.lastPauseCause.name, 'none');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 420)),
  );
}
