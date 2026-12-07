// Formasi penerimaan tenggat langkah pemulihan, di atas platform
// palsu yang setia-ExoPlayer (lihat formasi_bangku_harness.dart):
// langkah pemulihan yang menggantung ditinggalkan pada tenggatnya
// dan dihitung sebagai kegagalan trek yang dicoba — sesi tidak
// pernah menggantung tanpa pengawas — dan penyelesaian yang tiba
// terlambat dari langkah yang sudah ditinggalkan tidak merebut
// sesi yang sudah berjalan di trek lain.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18751;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  test(
    'dua langkah menggantung berurutan di crossfade: masing-masing '
    'ditinggalkan pada tenggat suspect dan dihitung sekali',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final tracks = [bt('r6g'), bt('r6a'), bt('r6b'), bt('r6z')];
        s.provider.modes['r6a'] = BenchMode.hang;
        s.provider.modes['r6b'] = BenchMode.hang;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R6'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'r6z',
            label: 'sesi berakhir di trek sehat sesudah dua gantung',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: 'langkah yang menggantung harus ditinggalkan pada '
              'tenggatnya, bukan menahan sesi\n${tap.dump()}',
        );
        tap.drain();
        final fire = tap.ofKind('loading-abadi');
        expect(fire, isNotEmpty);
        expect(
          DateTime.now().difference(fire.first.at).inSeconds,
          lessThanOrEqualTo(40),
          reason: 'dari tembakan pertama ke pendaratan harus terbatas '
              'oleh tenggat langkah (6 dtk suspect per langkah)',
        );
        for (final h in ['r6a', 'r6b']) {
          expect(
            tap.ofKindWith('player-error-xf', 'Lagu $h').length,
            1,
            reason: '$h dihitung tepat sekali\n${tap.dump()}',
          );
        }
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'penyelesaian terlambat dari langkah yang ditinggalkan tidak '
    'merebut sesi',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(1);
        final tracks = [
          bt('s6g'),
          bt('s6h'),
          bt('s6s'),
          // Trek sehat terakhir sengaja panjang: jendela pengamatan
          // penyelesaian terlambat (14 dtk) harus menemukannya masih
          // berbunyi, bukan sudah tamat secara alami.
          bt('s6z', secs: 120),
        ];
        s.provider.modes['s6h'] = BenchMode.hang;
        s.provider.modes['s6s'] = BenchMode.slow;
        s.provider.slowDelays['s6s'] = const Duration(seconds: 12);
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi R6b'));
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 's6z',
            label: 'sesi mendarat di trek sehat melewati trek lambat',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: 'langkah lambat harus ditinggalkan pada tenggatnya\n'
              '${tap.dump()}',
        );
        // Resolusi s6s selesai ±12 dtk sesudah langkahnya dimulai —
        // tunggu melewati titik itu, lalu pastikan sesi tidak
        // berpindah dan tidak dihitung ulang.
        await Future<void>.delayed(const Duration(seconds: 14));
        tap.drain();
        expect(
          s.handler.engine.current?.id,
          's6z',
          reason: 'penyelesaian terlambat tidak boleh merebut sesi\n'
              '${tap.dump()}',
        );
        expect(world.playingNow, isTrue);
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu s6s').length,
          1,
          reason: 'trek lambat dihitung tepat sekali\n${tap.dump()}',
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
