// Formasi penerimaan pemulihan gapless di atas platform palsu yang
// setia-ExoPlayer (lihat formasi_bangku_harness.dart): kemajuan milik
// pemulihan harus mendaratkan trek sehat, menghitung trek gagal tepat
// sekali, dan tidak pernah mati senyap di trek yang menggantung.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18745;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  test(
    'ketuk langsung ke trek menggantung: pengawas mengatribusi, '
    'pemulihan mendaratkan trek sehat berikutnya',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('r1a'),
          bt('r1b'),
          bt('r1h'),
          bt('r1g'),
          bt('r1z'),
        ];
        s.provider.modes['r1h'] = BenchMode.hang;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R1'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r1a',
            label: 'r1a berbunyi',
            timeout: const Duration(seconds: 30),
          ),
          isTrue,
        );
        // Ketukan langsung pengguna ke trek yang menggantung.
        unawaited(s.handler
            .playTracks(tracks, 2, kind: 'search', label: 'Formasi R1'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r1g',
            label: 'pemulihan mendaratkan r1g berbunyi',
            timeout: const Duration(seconds: 60),
          ),
          isTrue,
          reason: 'sesudah trek menggantung diatribusi, kemajuan '
              'pemulihan harus mendaratkan trek sehat berikutnya\n'
              '${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error', 'Lagu r1h').length,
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
    timeout: const Timeout(Duration(seconds: 180)),
  );

  test(
    'badai gagal-cepat gapless: kegagalan pertama asli, pengikut '
    'terpotong sekali masing-masing, akhir di keadaan akhir antrean',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('r7g'),
          bt('r7a'),
          bt('r7b'),
          bt('r7c'),
          bt('r7z'),
        ];
        for (final f in ['r7a', 'r7b', 'r7c']) {
          s.provider.modes[f] = BenchMode.fail;
        }
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R7'));
        // Ekonomi terminal (vonis pemilik produk 7 Des), simetris
        // dengan R2 crossfade: kegagalan pertama asli; pengikut
        // terpotong tepat sekali di bawah cap segar; sesi berakhir
        // di keadaan akhir antrean tanpa spanduk berhenti-otomatis.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'keadaan akhir antrean badai gapless',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'badai cap gapless harus berakhir di keadaan '
              'akhir antrean\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error', 'Lagu r7a').length,
          1,
          reason: 'kegagalan pertama dicoba dan dihitung asli '
              'tepat sekali\n${tap.dump()}',
        );
        for (final f in ['r7b', 'r7c']) {
          expect(
            tap.ofKindWith('player-error', 'Lagu $f').length,
            0,
            reason: '$f terpotong di pintu sebelum pernah dicoba '
                '— tidak boleh terhitung asli\n${tap.dump()}',
          );
          expect(
            tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu $f').length,
            1,
            reason: '$f terpotong tepat sekali\n${tap.dump()}',
          );
          expect(
            tap.ofKindWith('pemulihan-potong', 'Lagu $f').length,
            1,
            reason: 'kiriman potongan $f tercatat tepat sekali\n'
                '${tap.dump()}',
          );
        }
        expect(
          tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu r7z').length,
          1,
          reason: 'trek ekor ikut terpotong tepat sekali\n'
              '${tap.dump()}',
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
    'trek menggantung di tengah antrean gapless: diatribusi sekali, '
    'mesin bergerak meninggalkannya',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [bt('r8g'), bt('r8h'), bt('r8z')];
        s.provider.modes['r8h'] = BenchMode.hang;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R7b'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r8z',
            label: 'mesin mendarat di r8z sesudah trek menggantung',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek menggantung tidak boleh menahan sesi selamanya\n'
              '${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error', 'Lagu r8h').length,
          1,
          reason: 'trek menggantung dihitung tepat sekali\n${tap.dump()}',
        );
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'maju alami ke trek menggantung: tembakan pada ambang umum 25 dtk, '
    'sesi berakhir benar lewat terminal dan percobaan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [bt('r0g'), bt('r0h'), bt('r0z')];
        s.provider.modes['r0h'] = BenchMode.hang;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R10'));
        expect(
          await waitFor(
            () => s.handler.engine.current?.id == 'r0h',
            label: 'maju alami mencapai trek menggantung',
            timeout: const Duration(seconds: 30),
          ),
          isTrue,
        );
        final hangSince = DateTime.now();
        expect(
          await waitFor(
            () => tap.has('loading-abadi'),
            label: 'pengawas loading menembak',
            timeout: const Duration(seconds: 60),
          ),
          isTrue,
          reason: 'maju alami tanpa cap suspect harus ditembak pada '
              'ambang umum\n${tap.dump()}',
        );
        tap.drain();
        final fire = tap.ofKind('loading-abadi').first;
        final macet = RegExp(r'macet (\d+) dtk').firstMatch(fire.detail);
        expect(macet, isNotNull, reason: fire.detail);
        expect(
          int.parse(macet!.group(1)!),
          greaterThanOrEqualTo(24),
          reason: 'ambang suspect 6 dtk tidak boleh berlaku untuk '
              'maju alami: ${fire.detail}',
        );
        expect(
          fire.at.difference(hangSince).inSeconds,
          greaterThanOrEqualTo(18),
          reason: 'tembakan terlalu dini untuk ambang umum',
        );
        // Koreksi kontrak oleh model bangku D-C (amendemen-2b):
        // penyiapan yang menggantung kini gugur sebagai kegagalan
        // tangga asli pada batas model 10 dtk — bukan lagi
        // menggantung sampai tenggat langkah — jadi cap asli lahir
        // dari coba ulang itu sendiri dan trek sehat berikutnya
        // terpotong menurut ekonomi terminal (vonis pemilik produk
        // 7 Des): sesi berakhir di keadaan akhir antrean, lalu
        // penggerak percobaan menghidupkan trek sehat itu secara
        // asli. Maksud formasi tetap: gantungan teratribusi sekali
        // dan sesi berakhir BENAR di trek sehat, tanpa kunci.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'sesi berakhir di keadaan akhir antrean',
            timeout: const Duration(seconds: 90),
          ),
          isTrue,
          reason: 'coba ulang yang menggantung harus berakhir '
              'terbatas, bukan dibiarkan\n${tap.dump()}',
        );
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r0z',
            label: 'percobaan menghidupkan trek sehat',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek sehat yang terpotong harus dicoba penggerak '
              'percobaan secara asli dan berbunyi\n${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue,
            reason: 'kebangkitan percobaan terkomit');
        expect(
          tap.ofKindWith('player-error', 'Lagu r0h').length,
          1,
          reason: 'trek menggantung dihitung tepat sekali\n${tap.dump()}',
        );
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );
}
