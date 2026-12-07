// Formasi Amendemen-2b (D-B, kelas perintah sekunder) — bukti
// per situs bahwa kegagalan tangga yang dihabiskan di KEPALA
// perintah enqueue/enqueueAll/jumpTo/restoreSleepSession
// diserahterimakan ke ekonomi pemulihan di kedua mode: kepala
// dihitung tepat sekali dengan kind asli mode itu, notis
// gagal-siapkan tidak terbit, dan sesi mendarat di trek sehat
// yang berbunyi atau di keadaan akhir yang koheren — bukan
// kematian senyap rekonsiliasi seperti sebelum perbaikan.
import 'dart:async';

import 'package:clai/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18757;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  void expectCountedOnce(
    LogTap tap,
    BenchSession s, {
    required String genuineKind,
    required String headId,
  }) {
    expect(
      tap.ofKindWith(genuineKind, 'Lagu $headId').length,
      1,
      reason: 'kepala $headId dihitung tepat sekali\n${tap.dump()}',
    );
    expect(
      s.noticesWith("Couldn't prepare playback"),
      0,
      reason: 'notis gagal-siapkan ditekan di jalur serah-terima\n'
          '${tap.dump()}',
    );
  }

  Future<void> expectLands(
    BenchSession s,
    String id, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    expect(
      await waitFor(
        () => world.playingNow && s.handler.engine.current?.id == id,
        label: 'sesi mendarat di $id dan berbunyi',
        timeout: timeout,
      ),
      isTrue,
      reason: 'sesi harus mendarat di trek sehat $id',
    );
  }

  // ---- enqueue (sesi diam; kepala tunggal) ----

  Future<void> enqueueLeg({required bool xf}) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final p = xf ? 'eqx' : 'eqg';
      final head = bt('${p}h');
      s.provider.modes['${p}h'] = BenchMode.fail;
      await s.handler.enqueue(head, next: true);
      // Kepala gagal dihitung, lalu kemajuan pemulihan mencapai
      // ujung antrean (tidak ada pengikut): keadaan akhir yang
      // koheren adalah terminal antrean-habis.
      expect(
        await waitFor(
          () => tap.has('potongan-akhir-antrean') ||
              s.noticesWith('Queue finished') > 0,
          label: 'enqueue $p: terminal koheren tercapai',
          timeout: const Duration(seconds: 120),
        ),
        isTrue,
        reason: 'kepala enqueue yang gagal harus berakhir di '
            'keadaan koheren, bukan kematian senyap\n${tap.dump()}',
      );
      tap.drain();
      expectCountedOnce(
        tap,
        s,
        genuineKind: xf ? 'player-error-xf' : 'player-error',
        headId: '${p}h',
      );
      expect(tap.has('berhenti-otomatis'), isFalse,
          reason: 'satu kegagalan tidak mengunci sesi');
    } finally {
      tap.stop();
      await s.close();
    }
  }

  test('D-B enqueue crossfade: kepala gagal diserahterimakan',
      () => enqueueLeg(xf: true),
      timeout: const Timeout(Duration(seconds: 300)));

  test('D-B enqueue gapless: kepala gagal diserahterimakan',
      () => enqueueLeg(xf: false),
      timeout: const Timeout(Duration(seconds: 300)));

  // ---- enqueueAll (kepala + pengikut sehat) ----

  Future<void> enqueueAllLeg({required bool xf}) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final p = xf ? 'eax' : 'eag';
      final head = bt('${p}h');
      final follower = bt('${p}z', secs: 30);
      s.provider.modes['${p}h'] = BenchMode.fail;
      await s.handler.enqueueAll([head, follower]);
      final kind0 = xf ? 'player-error-xf' : 'player-error';
      await waitFor(
        () => tap.ofKindWith(kind0, 'Lagu ${p}h').isNotEmpty,
        label: 'kepala ${p}h terhitung',
        timeout: const Duration(seconds: 60),
      );
      tap.drain();
      expectCountedOnce(
        tap,
        s,
        genuineKind: kind0,
        headId: '${p}h',
      );
      await expectLands(s, '${p}z');
      expect(
        s.noticesWith('Skipping'),
        1,
        reason: 'tepat satu notis lompatan untuk kepala\n'
            '${tap.dump()}',
      );
    } finally {
      tap.stop();
      await s.close();
    }
  }

  test('D-B enqueueAll crossfade: kepala gagal, sesi mendarat sehat',
      () => enqueueAllLeg(xf: true),
      timeout: const Timeout(Duration(seconds: 300)));

  test('D-B enqueueAll gapless: kepala gagal, sesi mendarat sehat',
      () => enqueueAllLeg(xf: false),
      timeout: const Timeout(Duration(seconds: 300)));

  // ---- jumpTo (lompatan pengguna eksplisit ke target gagal) ----

  Future<void> jumpToLeg({required bool xf}) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final p = xf ? 'jtx' : 'jtg';
      final opener = bt('${p}g', secs: 60);
      final target = bt('${p}f');
      final tail = bt('${p}z', secs: 30);
      s.provider.modes['${p}f'] = BenchMode.fail;
      unawaited(s.handler.playTracks(
        [opener, target, tail],
        0,
        kind: 'search',
        label: 'Formasi kepala jumpTo $p',
      ));
      await expectLands(s, '${p}g');
      await s.handler.jumpTo(target.key);
      await expectLands(s, '${p}z');
      tap.drain();
      expectCountedOnce(
        tap,
        s,
        genuineKind: xf ? 'player-error-xf' : 'player-error',
        headId: '${p}f',
      );
    } finally {
      tap.stop();
      await s.close();
    }
  }

  test('D-B jumpTo crossfade: target gagal diserahterimakan',
      () => jumpToLeg(xf: true),
      timeout: const Timeout(Duration(seconds: 300)));

  test('D-B jumpTo gapless: target gagal diserahterimakan',
      () => jumpToLeg(xf: false),
      timeout: const Timeout(Duration(seconds: 300)));

  // ---- restoreSleepSession (kepala pulih gagal) ----

  Future<void> restoreLeg({required bool xf}) async {
    final tap = LogTap()..start();
    final s = await world.openSession();
    try {
      if (xf) await toCrossfade(s);
      final p = xf ? 'rsx' : 'rsg';
      final head = bt('${p}h');
      final second = bt('${p}b', secs: 30);
      final third = bt('${p}c', secs: 30);
      s.provider.modes['${p}h'] = BenchMode.fail;
      await s.db.cacheTracks([head, second, third]);
      Map<String, Object?> ref(Track t) => {'p': t.providerId, 'i': t.id};
      final snap = <String, Object?>{
        'contextKind': 'search',
        'contextId': null,
        'contextLabel': 'Formasi kepala pulih $p',
        'seeds': [ref(head)],
        'manual': <Object?>[],
        'continuation': [ref(second), ref(third)],
        'autoplay': <Object?>[],
        'played': <Object?>[],
        'cyclePlayed': <Object?>[],
        'currentRef': '${head.providerId}|${head.id}',
        'positionMs': 0,
        'shuffle': 'off',
        'repeat': 'off',
        'autoplayEnabled': false,
      };
      await s.handler.restoreSleepSession(snap);
      final kind0 = xf ? 'player-error-xf' : 'player-error';
      await waitFor(
        () => tap.ofKindWith(kind0, 'Lagu ${p}h').isNotEmpty,
        label: 'kepala ${p}h terhitung',
        timeout: const Duration(seconds: 60),
      );
      tap.drain();
      expectCountedOnce(
        tap,
        s,
        genuineKind: kind0,
        headId: '${p}h',
      );
      // Ekonomi terminal (vonis pemilik produk 7 Des + amendemen-1
      // §3.3 yang diadopsi): pengikut kepala terpotong di bawah cap
      // segar dan sesi berakhir di keadaan akhir antrean; kandidat
      // percobaan PERTAMA menurut rancangan adalah trek tertahan
      // yang belum pernah dicoba — trek ekor ${p}c — jadi sesi
      // hidup lagi di sana, bukan di pengikut pertama.
      await expectLands(s, '${p}c',
          timeout: const Duration(seconds: 240));
      tap.drain();
      expect(tap.has('niat-dipulihkan-komit'), isTrue,
          reason: 'kebangkitan percobaan terkomit\n${tap.dump()}');
    } finally {
      tap.stop();
      await s.close();
    }
  }

  test('D-B restoreSleepSession crossfade: kepala pulih gagal '
      'diserahterimakan', () => restoreLeg(xf: true),
      timeout: const Timeout(Duration(seconds: 300)));

  test('D-B restoreSleepSession gapless: kepala pulih gagal '
      'diserahterimakan', () => restoreLeg(xf: false),
      timeout: const Timeout(Duration(seconds: 300)));
}
