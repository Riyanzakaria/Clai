// Formasi Amendemen-2b (W1–W2) — bukti dua cacat D-A yang
// independen dari garpu ekonomi badai:
//
//  W1 (kedua mode): larik [pembuka sehat, satu trek gagal-cepat,
//     pengikut sehat] — pengikut terpotong di pintu oleh cap asli
//     segar trek gagal. Sesudah perbaikan cacat (i), tiap
//     pengikut terpotong TEPAT sekali (peristiwa pintu ×1 dan
//     baris 'pemulihan-potong' ×1 per kunci), total potongan ==
//     jumlah pengikut, dan tidak ada lilitan: pembuka/trek asli
//     tidak pernah dilayani ulang.
//  W2 (gapless): bentuk pendek N2 — potret terminal
//     'potongan-akhir-antrean' membaca hitungan yang benar
//     (potongan=2, asli=1); cacat (ii) membuat cabang
//     indeks-mundur me-reset penghitung di tengah pemulihan
//     sehingga potret membaca asli=0.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18755;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  Future<void> w1({
    required BenchSession s,
    required LogTap tap,
    required String p,
    required String genuineKind,
  }) async {
    final tracks = [
      bt('${p}g'),
      bt('${p}f'),
      bt('${p}a', secs: 60),
      bt('${p}b', secs: 60),
      bt('${p}c', secs: 60),
    ];
    s.provider.modes['${p}f'] = BenchMode.fail;
    unawaited(s.handler
        .playTracks(tracks, 0, kind: 'search', label: 'Formasi W1-$p'));
    expect(
      await waitFor(
        () => tap.has('potongan-akhir-antrean'),
        label: 'W1-$p keadaan akhir antrean tercapai',
        timeout: const Duration(seconds: 150),
      ),
      isTrue,
      reason: 'larik harus berakhir di keadaan akhir antrean\n'
          '${tap.dump()}',
    );
    tap.drain();
    for (final id in ['${p}a', '${p}b', '${p}c']) {
      expect(
        tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu $id').length,
        1,
        reason: 'pengikut $id terpotong tepat sekali — peristiwa '
            'potong ganda adalah cacat (i)\n${tap.dump()}',
      );
      expect(
        tap.ofKindWith('pemulihan-potong', 'Lagu $id').length,
        1,
        reason: 'kiriman potongan $id tercatat tepat sekali '
            'dengan kind keluarganya\n${tap.dump()}',
      );
    }
    expect(
      tap.countKind('tangga-dipotong-di-pintu'),
      3,
      reason: 'total potongan == jumlah pengikut: tidak ada '
          'potongan duplikat dan tidak ada lilitan yang melayani '
          'ulang trek awal\n${tap.dump()}',
    );
    expect(
      tap.ofKindWith(genuineKind, 'Lagu ${p}f').length,
      1,
      reason: 'trek gagal-cepat dihitung asli tepat sekali\n'
          '${tap.dump()}',
    );
    expect(
      tap.ofKindWith(genuineKind, 'Lagu ${p}g'),
      isEmpty,
      reason: 'pembuka sehat tidak pernah dihitung gagal — '
          'lilitan akan melayaninya ulang sebagai kandidat\n'
          '${tap.dump()}',
    );
    expect(
      tap.ofKindWith('potongan-akhir-antrean', 'potongan=3').length,
      1,
      reason: 'potret terminal membaca tiga potongan\n${tap.dump()}',
    );
    expect(
      tap.ofKindWith('potongan-akhir-antrean', 'asli=1').length,
      1,
      reason: 'potret terminal membaca satu kegagalan asli\n'
          '${tap.dump()}',
    );
    expect(tap.has('berhenti-otomatis'), isFalse,
        reason: 'larik potongan berakhir di terminal antrean, '
            'bukan berhenti-otomatis');
  }

  test(
    'W1 crossfade: pengikut terpotong tepat sekali per trek, '
    'tanpa lilitan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        await w1(s: s, tap: tap, p: 'w1', genuineKind: 'player-error-xf');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'W1 gapless: pengikut terpotong tepat sekali per trek, '
    'tanpa lilitan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await w1(s: s, tap: tap, p: 'v1', genuineKind: 'player-error');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'W2 gapless: potret terminal membaca potongan=2 asli=1 '
    '(penghitung tidak direset cabang indeks-mundur)',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('w2g'),
          bt('w2f'),
          bt('w2a', secs: 60),
          bt('w2b', secs: 60),
        ];
        s.provider.modes['w2f'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi W2'));
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'W2 keadaan akhir antrean tercapai',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'larik pendek harus berakhir di keadaan akhir '
              'antrean\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('potongan-akhir-antrean', 'potongan=2').length,
          1,
          reason: 'potret terminal membaca dua potongan\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('potongan-akhir-antrean', 'asli=1').length,
          1,
          reason: 'potret terminal membaca satu kegagalan asli — '
              'cacat (ii) membuatnya terbaca asli=0\n${tap.dump()}',
        );
        for (final id in ['w2a', 'w2b']) {
          expect(
            tap.ofKindWith('pemulihan-potong', 'Lagu $id').length,
            1,
            reason: 'kiriman potongan $id tercatat tepat sekali\n'
                '${tap.dump()}',
          );
        }
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );
}
