// Formasi penerimaan pemulihan crossfade di atas platform palsu yang
// setia-ExoPlayer (lihat formasi_bangku_harness.dart): kegagalan yang
// muncul di tengah kemajuan pemulihan dihitung oleh pemulihan itu
// sendiri — bukan oleh kontrak perintah. Badai cap berjalan menurut
// ekonomi terminal (vonis pemilik produk 7 Des): kegagalan pertama
// asli, pengikut terpotong tepat sekali, sesi berakhir di keadaan
// akhir antrean (episode autoStop tanpa spanduk) yang kemudian
// dicoba lagi oleh penggerak percobaan terjadwal.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18747;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  test(
    'badai gagal-cepat crossfade: kegagalan pertama asli, pengikut '
    'terpotong sekali masing-masing, akhir di keadaan akhir antrean',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('r2g'),
          bt('r2a'),
          bt('r2b'),
          bt('r2c'),
          bt('r2z'),
        ];
        for (final f in ['r2a', 'r2b', 'r2c']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R2'));
        // Ekonomi terminal (vonis pemilik produk 7 Des): kegagalan
        // pertama dihitung asli; cap asli segar yang lahir dari
        // upaya trek itu memotong setiap pengikut tepat sekali;
        // sesi berakhir di keadaan akhir antrean yang tercatat
        // sebagai episode autoStop — TANPA spanduk
        // berhenti-otomatis untuk badai cap.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'keadaan akhir antrean badai crossfade',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: 'badai cap harus berakhir di keadaan akhir '
              'antrean\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu r2a').length,
          1,
          reason: 'kegagalan pertama dicoba dan dihitung asli '
              'tepat sekali\n${tap.dump()}',
        );
        for (final f in ['r2b', 'r2c']) {
          expect(
            tap.ofKindWith('player-error-xf', 'Lagu $f').length,
            0,
            reason: '$f terpotong di pintu sebelum pernah dicoba — '
                'tidak boleh terhitung asli\n${tap.dump()}',
          );
          expect(
            tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu $f').length,
            1,
            reason: '$f terpotong tepat sekali\n${tap.dump()}',
          );
          expect(
            tap.ofKindWith('pemulihan-potong', 'Lagu $f').length,
            1,
            reason: 'kiriman potongan $f tercatat tepat sekali '
                'dengan kind keluarganya\n${tap.dump()}',
          );
        }
        expect(
          tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu r2z').length,
          1,
          reason: 'trek ekor ikut terpotong tepat sekali — pintu '
              'tidak tahu ia sehat\n${tap.dump()}',
        );
        final terminal = tap.ofKind('potongan-akhir-antrean');
        expect(terminal.length, 1);
        expect(terminal.single.detail, contains('potongan=3'),
            reason: 'potret terminal membaca tiga potongan');
        expect(terminal.single.detail, contains('asli=1'),
            reason: 'potret terminal membaca satu kegagalan asli');
        expect(
          tap.has('berhenti-otomatis'),
          isFalse,
          reason: 'badai cap tidak memancarkan spanduk '
              'berhenti-otomatis\n${tap.dump()}',
        );
        expect(
          tap.countKind('crossfade-putar-gagal'),
          0,
          reason: 'kegagalan kemajuan pemulihan tidak boleh masuk '
              'kontrak perintah\n${tap.dump()}',
        );
        expect(s.handler.lastPauseCause.name, 'autoStop');
        expect(world.playingNow, isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'satu gagal asli lalu delapan trek sehat terpotong di pintu: '
    'kunci potong-beruntun pada potongan kedelapan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('r4g'),
          bt('r4f'),
          for (var i = 1; i <= 8; i++) bt('r4u$i'),
        ];
        s.provider.modes['r4f'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R4'));
        expect(
          await waitFor(
            () => tap.has('berhenti-otomatis'),
            label: 'kunci potong-beruntun',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'delapan potongan beruntun harus mengunci sesi\n'
              '${tap.dump()}',
        );
        tap.drain();
        final stops = tap.ofKind('berhenti-otomatis');
        expect(stops.length, 1);
        expect(stops.single.detail, contains('sebab=potong-beruntun'));
        expect(stops.single.detail, contains('potongan=8'));
        expect(
          stops.single.detail,
          contains('asli=1'),
          reason: 'hanya kegagalan asli pertama yang boleh terhitung '
              'sebagai kegagalan asli\n${tap.dump()}',
        );
        expect(tap.countKind('tangga-dipotong-di-pintu'), 8);
        expect(s.handler.lastPauseCause.name, 'autoStop');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'trek menggantung di tengah antrean crossfade: dihitung sekali, '
    'trek sehat sesudahnya berbunyi semua',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('r9a'),
          bt('r9b'),
          bt('r9h'),
          bt('r9c'),
          bt('r9d'),
        ];
        s.provider.modes['r9h'] = BenchMode.hang;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R9a'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r9c',
            label: 'trek sesudah yang menggantung berbunyi',
            timeout: const Duration(seconds: 90),
          ),
          isTrue,
          reason: 'pemulihan harus melewati trek menggantung ke trek '
              'sehat\n${tap.dump()}',
        );
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r9d',
            label: 'trek terakhir berbunyi',
            timeout: const Duration(seconds: 60),
          ),
          isTrue,
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu r9h').length,
          1,
          reason: 'trek menggantung dihitung tepat sekali\n${tap.dump()}',
        );
        expect(tap.countKind('tangga-dipotong-di-pintu'), 0);
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );
}
