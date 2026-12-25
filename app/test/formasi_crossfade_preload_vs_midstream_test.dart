// Formasi bangku — Crossfade Preload vs Pemulihan Rentang Tengah:
// Saat lagu berjalan berada pada sisa <= ramp + 10 dtk (sehingga _xfPreload
// untuk lagu berikutnya sedang berjalan di _idlePlayer) lalu lagu berjalan
// menabrak galat rentang tengah pada _playGen yang sama:
//  - _xfPreload wajib gugur seketika (stillWanted() -> false) karena
//    _recoveryOrPendingOwnsCurrentGen menyala, tidak menyita kunci resolver
//    maupun menimpa _idlePlayer di tengah pemulihan;
//  - lagu berjalan pulih bersih di posisinya tanpa dibajak _xfStartRamp dan
//    tanpa skip.
import 'dart:async';

import 'package:clai/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18789;

class _PreloadVsMidStreamProvider extends BenchProvider {
  _PreloadVsMidStreamProvider(
    super.mediaPort, {
    required this.nextId,
    required this.preloadStarted,
    required this.preloadGate,
  });

  final String nextId;
  final Completer<void> preloadStarted;
  final Completer<void> preloadGate;
  bool sawPreloadCancelledDuringRecovery = false;

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (track.id == nextId) {
      if (!preloadStarted.isCompleted) preloadStarted.complete();
      final watcher = Timer.periodic(const Duration(milliseconds: 25), (t) {
        if (stillWanted != null && !stillWanted()) {
          sawPreloadCancelledDuringRecovery = true;
          t.cancel();
        }
      });
      try {
        await preloadGate.future;
      } finally {
        watcher.cancel();
      }
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  test(
    '(crossfade): _xfPreload gugur seketika saat pemulihan rentang-tengah dimulai pada _playGen yang sama',
    () async {
      const id1 = 'xf11_cur';
      const id2 = 'xf11_next';
      final preloadStarted = Completer<void>();
      final preloadGate = Completer<void>();
      final prov = _PreloadVsMidStreamProvider(
        _port,
        nextId: id2,
        preloadStarted: preloadStarted,
        preloadGate: preloadGate,
      );
      final tap = LogTap()..start();
      final s = await world.openSession(providerOverride: prov);
      try {
        await s.handler.setTransitionMode('crossfade');
        await s.handler.setCrossfadeSecs(2);

        // Durasi 70 dtk; seek ke 61 dtk -> sisa 9 dtk <= ramp(2)+10 dtk ->
        // _xfTick langsung memulai _xfPreload(id2).
        await s.handler.playTracks(
          [bt(id1, secs: 70), bt(id2, secs: 60)],
          0,
          kind: 'search',
          label: 'CrossfadePreload',
        );
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == id1,
            label: 'lagu 1 berbunyi sebelum seek 61 dtk',
            timeout: const Duration(seconds: 12),
          ),
          isTrue,
          reason: tap.dump(),
        );

        await s.handler.seek(const Duration(seconds: 61));
        await preloadStarted.future.timeout(const Duration(seconds: 5));

        // Tepat saat _xfPreload(id2) sedang berjalan, lagu 1 kena HTTP 500
        // rentang tengah (media3=2004).
        world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
          failAfter: Duration(seconds: 61),
          errorCode: 2004,
          errorMessage:
              'Source error | natif: media3=2004 (ERROR_CODE_IO_BAD_HTTP_STATUS), sebab=HTTP 500',
          once: true,
        );

        expect(
          await waitFor(
            () =>
                tap.has('tangga-demosi-rentang') &&
                world.playingNow &&
                s.handler.engine.current?.id == id1,
            label: 'lagu 1 pulih rentang-tengah tanpa dibajak preload/ramp',
            timeout: const Duration(seconds: 12),
          ),
          isTrue,
          reason: tap.dump(),
        );

        // Lepas gate preload: stillWanted() pada preload harus sudah false
        // (gugur bersih, tidak menyita resolver atau menimpa _idlePlayer).
        if (!preloadGate.isCompleted) preloadGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(
          prov.sawPreloadCancelledDuringRecovery,
          isTrue,
          reason: 'stillWanted() pada _xfPreload harus berubah false saat pemulihan rentang-tengah aktif',
        );
        expect(tap.countKind('crossfade-mulai'), 0, reason: tap.dump());
        expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
        expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
      } finally {
        if (!preloadGate.isCompleted) preloadGate.complete();
        tap.stop();
        await s.close();
      }
    },
  );
}
