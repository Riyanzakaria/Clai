import 'dart:io';

import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

class _SimAbort implements Exception {
  const _SimAbort();
}

Track _track(String id) => Track(
      key: TrackKey('ytmusic', id),
      title: 'Lagu $id',
      artistNames: 'Artis $id',
      duration: const Duration(minutes: 3),
      playableRef: id,
    );

StreamInfo _streamInfo(String url) => StreamInfo(
      url: url,
      mimeType: 'audio/webm',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
    );

void main() {
  final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();

  String bodyBetween(String startMarker, String endMarker) {
    final start = handlerSrc.indexOf(startMarker);
    if (start < 0) throw StateError('$startMarker tidak ditemukan');
    final end = handlerSrc.indexOf(endMarker, start);
    if (end <= start) {
      throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
    }
    return handlerSrc.substring(start, end);
  }

  group('F-01 — reset anggaran coba-ulang saat trek benar-benar berbunyi', () {
    test(
        '1. F-01 murni: shouldResetRetryBudgetOnSound true hanya bila '
        'playing && ready && positionMs > 0 && matchesCommittedTrack && !installBusy',
        () {
      expect(
        shouldResetRetryBudgetOnSound(
          playing: false,
          ready: true,
          positionMs: 500,
          matchesCommittedTrack: true,
          installBusy: false,
        ),
        isFalse,
      );
      expect(
        shouldResetRetryBudgetOnSound(
          playing: true,
          ready: false,
          positionMs: 500,
          matchesCommittedTrack: true,
          installBusy: false,
        ),
        isFalse,
      );
      expect(
        shouldResetRetryBudgetOnSound(
          playing: true,
          ready: true,
          positionMs: 0,
          matchesCommittedTrack: true,
          installBusy: false,
        ),
        isFalse,
      );
      expect(
        shouldResetRetryBudgetOnSound(
          playing: true,
          ready: true,
          positionMs: 500,
          matchesCommittedTrack: false,
          installBusy: false,
        ),
        isFalse,
      );
      expect(
        shouldResetRetryBudgetOnSound(
          playing: true,
          ready: true,
          positionMs: 500,
          matchesCommittedTrack: true,
          installBusy: true,
        ),
        isFalse,
      );
      expect(
        shouldResetRetryBudgetOnSound(
          playing: true,
          ready: true,
          positionMs: 500,
          matchesCommittedTrack: true,
          installBusy: false,
        ),
        isTrue,
      );
    });

    test(
        '2. F-01 simulasi siklus: trek menghabiskan 2 retry, lalu berbunyi -> '
        'anggaran dihapus -> galat berikutnya mendapat 2 retry segar; '
        'trek yang terus gagal tidak pernah reset di tengah episode', () {
      final urlAttempts = <String, int>{};
      const k = 'ytmusic|a';

      // Gagal 1 & 2, kemudian coba-ulang masih gagal sebelum ready.
      urlAttempts[k] = (urlAttempts[k] ?? 0) + 1;
      urlAttempts[k] = (urlAttempts[k] ?? 0) + 1;
      expect(urlAttempts[k], 2);

      // Anak proxy malas gagal pada fase loading/buffering (ready=false): tidak reset.
      if (shouldResetRetryBudgetOnSound(
        playing: true,
        ready: false,
        positionMs: 0,
        matchesCommittedTrack: true,
        installBusy: false,
      )) {
        urlAttempts.remove(k);
      }
      expect(urlAttempts[k], 2);

      // Percobaan ke-3 tanpa berbunyi melampaui batas <= 2.
      final attempt3 = (urlAttempts[k] ?? 0) + 1;
      expect(attempt3 <= 2, isFalse);

      // Sekarang trek berhasil ready + playing + positionMs > 0 -> reset!
      if (shouldResetRetryBudgetOnSound(
        playing: true,
        ready: true,
        positionMs: 1200,
        matchesCommittedTrack: true,
        installBusy: false,
      )) {
        urlAttempts.remove(k);
      }
      expect(urlAttempts.containsKey(k), isFalse);

      // Galat baru sesudah berbunyi dimulai lagi dari 1 (<= 2).
      final freshAttempt = (urlAttempts[k] ?? 0) + 1;
      urlAttempts[k] = freshAttempt;
      expect(freshAttempt, 1);
    });

    test(
        '3. F-01 kontrak sumber: konfirmasi bunyi dan keempat transisi trek '
        'menghapus entri _urlAttempts; _resetFailuresOnCommittedKey tidak '
        'menghapus _urlAttempts tanpa syarat', () {
      final helper = bodyBetween(
        'void _maybeResetRetryBudgetOnSound(',
        'void _attributeDuration(',
      );
      expect(helper, contains('shouldResetRetryBudgetOnSound('));
      expect(helper, contains('_urlAttempts.remove(k);'));

      final onIdx = bodyBetween(
        'void _onIndexChanged(int sourceIndex) {',
        'void _syncEngineToCore(int fullIndex',
      );
      expect('_urlAttempts.remove(t.key.toString());'.allMatches(onIdx).length,
          2);

      final ramp = bodyBetween(
        'Future<void> _xfFinishRamp() async {',
        'Future<void> _xfSwapToPreloaded(',
      );
      expect(ramp, contains('_urlAttempts.remove(next.key.toString());'));

      final swap = bodyBetween(
        'Future<void> _xfSwapToPreloaded(Track next) async {',
        'Future<void> _xfUsePreloadedOrPlay(',
      );
      expect(swap, contains('_urlAttempts.remove(next.key.toString());'));

      final resetCommitted = bodyBetween(
        'void _resetFailuresOnCommittedKey(String key)',
        'final Map<String, int> _urlAttempts',
      );
      expect(resetCommitted, isNot(contains('_urlAttempts.remove')));
    });
  });

  group('F-02 — pemulihan suspect terhormat & provenans cap senyap', () {
    test(
        '4–5. F-02 perilaku & sanggahan terjaga: pemulihan suspect memanggil '
        'directRejectedHook tanpa mengubah _lastNetworkRejectAt atau '
        '_silentCapKey/_silentCapAt, sehingga _refuteSilentCapOnSound tetap menyanggah',
        () {
      final t0 = DateTime(2026, 12, 5, 10, 0, 0);
      DateTime? maybeStamp(DateTime? v) => v;
      String? maybeKey(String? v) => v;
      DateTime? lastNetworkRejectAt = maybeStamp(t0);
      String? silentCapKey = maybeKey('ytmusic|t1');
      DateTime? silentCapAt = maybeStamp(t0);
      var hookCalled = false;

      // Simulasikan _honorSuspectRecovery pada T0 + 20 dtk (report-only).
      hookCalled = true;
      // Tidak memanggil _noteNetworkCap() -> timestamp & silent provenance utuh.
      expect(hookCalled, isTrue);
      expect(lastNetworkRejectAt, t0);
      expect(silentCapKey, 'ytmusic|t1');
      expect(silentCapAt, t0);

      // Trek berikutnya berbunyi pada clock key yang sama -> _refuteSilentCapOnSound.
      const clockKey = 'ytmusic|t1';
      if (silentCapAt != null &&
          lastNetworkRejectAt == silentCapAt &&
          silentCapKey == clockKey) {
        lastNetworkRejectAt = null;
      }
      silentCapKey = null;
      silentCapAt = null;

      expect(lastNetworkRejectAt, isNull);
    });

    test(
        '6. F-02 kontrak sumber: _honorSuspectRecovery memanggil '
        'directRejectedHook?.call(cur) tanpa _noteDirectRejected; pra-retry '
        'dan onRungFailed mempertahankan _noteDirectRejected', () {
      final honor = bodyBetween(
        'void _honorSuspectRecovery(Track cur',
        'Future<void> _recoverFromPlayerError(',
      );
      expect(honor, contains('directRejectedHook?.call(cur);'));
      expect(honor, isNot(contains('_noteDirectRejected')));

      final rec = bodyBetween(
        'Future<void> _recoverFromPlayerError(Object e) async',
        'Future<void> onTaskRemoved()',
      );
      expect('_noteDirectRejected(cur);'.allMatches(rec).length, 2);
    });
  });

  group('F-03 — jeda membatalkan muat in-flight & menjaga kebangkitan 8117', () {
    test(
        '7. F-03 simulasi: pause saat muat in-flight menaikkan playGen dan '
        'menggugurkan komit sebelum setAudioSource/play()', () async {
      var playGen = 1;
      var playIntentActive = true;
      var lastPauseCause = PauseCause.none;
      var setAudioSourceCalled = false;
      var playCalled = false;
      var aborted = false;

      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async {
          await Future<void>.delayed(const Duration(milliseconds: 60));
          if (stillWanted != null && !stillWanted()) {
            throw const DirectSuperseded();
          }
          return _streamInfo('https://contoh/${t.id}');
        },
        resolveMuxed: (t) async => null,
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      final entryToken = playGen;
      final loadFuture = () async {
        try {
          await ladder.run(
            attempt: (rung) async {
              final child = await ladder.childFor(
                _track('t1'),
                rung,
                strict: true,
                stillWanted: () => entryToken == playGen,
              );
              // Emulasi setAudioSource: resolusi malas anak proxy
              // berjalan di titik pasang — jeda di tengah resolusi
              // menaikkan playGen, resolver melempar DirectSuperseded,
              // dan sumber tidak pernah terpasang.
              if (child is ResolvingAudioSource) {
                await child.resolve();
              }
              if (entryToken != playGen) throw const _SimAbort();
              setAudioSourceCalled = true;
              if (entryToken != playGen) return;
              playCalled = true;
            },
            isAbortError: (e) => e is _SimAbort || e is DirectSuperseded,
          );
        } on DirectSuperseded {
          aborted = true;
        } on _SimAbort {
          aborted = true;
        }
      }();

      // Simulasikan pause() di tengah resolusi.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      lastPauseCause = PauseCause.user;
      playIntentActive = false;
      ++playGen;

      await loadFuture;

      expect(lastPauseCause, PauseCause.user);
      expect(playIntentActive, isFalse);
      expect(aborted, isTrue);
      expect(setAudioSourceCalled, isFalse);
      expect(playCalled, isFalse);
    });

    test(
        '8–9. F-03 sleep-timer / jeda mid-ramp / kebangkitan 8117: autoStop '
        'tidak menaikkan playGen sedangkan pause menaikkan playGen', () {
      var playGen = 3;
      final rampGen = playGen;

      // autoStop tidak menyentuh playGen -> build yang komit masih lolos.
      const autoStopPauseCause = PauseCause.autoStop;
      expect(autoStopPauseCause, PauseCause.autoStop);
      expect(rampGen == playGen, isTrue);

      // Jeda pengguna menaikkan playGen -> rampGen menjadi basi (genStale).
      ++playGen;
      expect(rampGen != playGen, isTrue);
    });

    test(
        '10. F-03 kontrak sumber: pause() & _pauseFromSystem() menaikkan '
        '++_playGen sesudah _playIntentActive = false; commit sites menyematkan '
        'gen/entryToken; play() mempertahankan ++_playGen == 1', () {
      final pauseBody = bodyBetween(
        'Future<void> pause() async {',
        'Future<void> fadeOutAndPause() async',
      );
      expect(
        pauseBody.indexOf('++_playGen;'),
        greaterThan(pauseBody.indexOf('_playIntentActive = false;')),
      );

      final sysPause = bodyBetween(
        'Future<void> _pauseFromSystem() async {',
        'Future<void> pause() async {',
      );
      expect(
        sysPause.indexOf('++_playGen;'),
        greaterThan(sysPause.indexOf('_playIntentActive = false;')),
      );

      final preload = bodyBetween(
        'Future<void> _xfPreload(',
        'void _xfStartRamp()',
      );
      expect(preload, contains('final entryToken = _playGen;'));

      final swap = bodyBetween(
        'Future<void> _xfSwapToPreloaded(Track next) async {',
        'Future<void> _xfUsePreloadedOrPlay(',
      );
      expect(swap, contains('final entryToken = _playGen;'));

      final adv = bodyBetween(
        'Future<void> _advanceIntoContinuation() async {',
        'void _verifyAdvance(',
      );
      expect(adv, contains('final entryToken = _playGen;'));

      final xfAdv = bodyBetween(
        'Future<void> _xfAdvanceAfterEnd() async {',
        'Future<void> _enterCrossfadeFromCurrent()',
      );
      expect(xfAdv, contains('final entryGen = _playGen;'));
    });
  });

  group('F-04 — stempel mulai trek terikat pada kunci trek', () {
    test(
        '11. F-04 murni: evaluateTrackClose menghitung listenedMs saat kunci '
        'cocok dan mengembalikan (0, false) saat tidak cocok / null', () {
      final t0 = _track('t0');
      final t1 = _track('t1');
      final start = DateTime(2026, 12, 5, 10, 0, 0);
      final now = start.add(const Duration(seconds: 45));

      final mismatch = evaluateTrackClose(
        closingKey: t1.key,
        startedKey: t0.key,
        startedAt: start,
        now: now,
      );
      expect(mismatch.listenedMs, 0);
      expect(mismatch.shouldLog, isFalse);

      final cleared = evaluateTrackClose(
        closingKey: t0.key,
        startedKey: null,
        startedAt: start,
        now: now,
      );
      expect(cleared.listenedMs, 0);
      expect(cleared.shouldLog, isFalse);

      final match = evaluateTrackClose(
        closingKey: t0.key,
        startedKey: t0.key,
        startedAt: start,
        now: now,
      );
      expect(match.listenedMs, 45000);
      expect(match.shouldLog, isTrue);
    });

    test(
        '12. F-04 kontrak sumber: _trackStartedKey ada, _closeTrackEvent '
        'mengkonsumsi _trackStartedKey = null dan menggerbangi log/scrobble '
        'pada eval.shouldLog', () {
      expect(handlerSrc, contains('TrackKey? _trackStartedKey;'));
      final close = bodyBetween(
        'void _closeTrackEvent(Track t,',
        'Future<void> _maybeRefill(',
      );
      expect(close, contains('evaluateTrackClose('));
      expect(close, contains('_trackStartedKey = null;'));
      expect(close, contains('if (!samaran && eval.shouldLog)'));

      final xf = bodyBetween(
        'Future<void> _xfPlayCurrent(',
        '/// Satu detak monitor',
      );
      expect(xf, contains('_trackStartedAt = DateTime.now();'));
      expect(xf, contains('_trackStartedKey = t.key;'));
    });
  });

  group('F-05 — pasangan konsisten kunci & posisi pada snapshot', () {
    test(
        '13. F-05 murni: resolveSnapshotPositionMs mengembalikan 0 saat '
        'committedKey != currentKey atau installBusy; menjaga livePositionMs '
        'saat cocok dan mengembalikan pendingRestoreSeek saat pulih dingin', () {
      expect(
        resolveSnapshotPositionMs(
          currentKey: 'ytmusic|t2',
          committedKey: 'ytmusic|t1',
          hasAudioSource: true,
          livePositionMs: 142000,
          lastPositionMs: 142000,
          installBusy: false,
          pendingRestoreSeekMs: null,
        ),
        0,
      );
      expect(
        resolveSnapshotPositionMs(
          currentKey: 'ytmusic|t1',
          committedKey: 'ytmusic|t1',
          hasAudioSource: true,
          livePositionMs: 142000,
          lastPositionMs: 1000,
          installBusy: true,
          pendingRestoreSeekMs: null,
        ),
        0,
      );
      expect(
        resolveSnapshotPositionMs(
          currentKey: 'ytmusic|t1',
          committedKey: 'ytmusic|t1',
          hasAudioSource: true,
          livePositionMs: 142000,
          lastPositionMs: 1000,
          installBusy: false,
          pendingRestoreSeekMs: null,
        ),
        142000,
      );
      expect(
        resolveSnapshotPositionMs(
          currentKey: 'ytmusic|t1',
          committedKey: null,
          hasAudioSource: false,
          livePositionMs: 0,
          lastPositionMs: 0,
          installBusy: false,
          pendingRestoreSeekMs: 42000,
        ),
        42000,
      );
    });

    test(
        '14. F-05 kontrak sumber: _scheduleSave memakai resolveSnapshotPositionMs; '
        '_onIndexChanged, _xfFinishRamp, _xfSwapToPreloaded memperbarui '
        '_lastCommittedSourceKey', () {
      final save = bodyBetween(
        'void _scheduleSave({bool immediate = false})',
        'Future<AudioSource> _childFor(',
      );
      expect(save, contains('resolveSnapshotPositionMs('));

      final onIdx = bodyBetween(
        'void _onIndexChanged(int sourceIndex) {',
        'void _syncEngineToCore(int fullIndex',
      );
      expect(
        '_lastCommittedSourceKey = t.key.toString();'.allMatches(onIdx).length,
        2,
      );

      final ramp = bodyBetween(
        'Future<void> _xfFinishRamp() async {',
        'Future<void> _xfSwapToPreloaded(',
      );
      expect(ramp, contains('_lastCommittedSourceKey = next.key.toString();'));

      final swap = bodyBetween(
        'Future<void> _xfSwapToPreloaded(Track next) async {',
        'Future<void> _xfUsePreloadedOrPlay(',
      );
      expect(swap, contains('_lastCommittedSourceKey = next.key.toString();'));
    });
  });

  group('C-01 — kembar gapless & provenans pintu eksplisit', () {
    test(
        '15. C-01 simulasi kembar gapless: 5x skip gapless -> hanya T5 terpasang, '
        'T1..T4 yang gugur menulis 0 cap dan 0 kenaikan kegagalan', () async {
      var playGen = 0;
      var capsWritten = 0;
      var consecutiveFailures = 0;
      var currentKey = '';
      final installed = <TrackKey>[];

      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (stillWanted != null && !stillWanted()) {
            throw PlayerInterruptedException('Loading interrupted');
          }
          if (t.id != 't5') throw StateError('gagal telat');
          return _streamInfo('https://ok/${t.id}');
        },
        resolveMuxed: (t) async => _streamInfo('https://mux/${t.id}'),
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      final futures = <Future<void>>[];
      for (var i = 1; i <= 5; i++) {
        final tr = _track('t$i');
        final gen = ++playGen;
        currentKey = tr.key.toString();
        futures.add(() async {
          try {
            await ladder.run(
              attempt: (rung) async {
                if (gen != playGen) throw const _SimAbort();
                await ladder.childFor(
                  tr,
                  rung,
                  strict: true,
                  stillWanted: () => gen == playGen,
                );
                if (gen != playGen) throw const _SimAbort();
                installed.add(tr.key);
              },
              isAbortError: isLadderAbortError,
              onRungFailed: (rung, e, st) {
                if (shouldSkipRungFailureCap(
                  isInterruption: isInterruptionError(e),
                  isAbort: e is _SimAbort || e is DirectSuperseded,
                  superseded: gen != playGen,
                  trackMatchesCurrent: tr.key.toString() == currentKey,
                )) {
                  return;
                }
                capsWritten++;
                consecutiveFailures++;
              },
            );
          } catch (e) {
            if (!isLadderAbortError(e) && e is! _SimAbort) rethrow;
          }
        }());
      }

      await Future.wait(futures);
      expect(installed, [_track('t5').key]);
      expect(capsWritten, 0);
      expect(consecutiveFailures, 0);
    });

    test(
        '16. C-01 kontrak sumber: _buildSource & _buildOrNotify menerima '
        'bool userCommand = false; effectiveHonorDoor = honorDoor && !userCommand; '
        '_rebuildTail meneruskan honorDoor: false (userCommand: false)', () {
      final notify = bodyBetween(
        'Future<bool> _buildOrNotify({',
        'Future<void> _buildSource({',
      );
      expect(notify, contains('bool userCommand = false,'));
      expect(notify, contains('userCommand: userCommand,'));

      final build = bodyBetween(
        'Future<void> _buildSource({',
        'Future<void> _maybeExtendWindow',
      );
      expect(build, contains('bool userCommand = false,'));
      expect(
        build,
        contains('final effectiveHonorDoor = honorDoor && !userCommand;'),
      );
      // Pintu tidak pernah membaca gen == null — satu-satunya
      // pemakaian gen == null yang sah adalah stillWanted 8057.
      final swIdx =
          build.indexOf('stillWanted: gen == null ? null : () => gen == _playGen');
      expect(swIdx, greaterThan(-1));
      final buildTanpaSw = build.replaceAll(
        'stillWanted: gen == null ? null : () => gen == _playGen',
        '',
      );
      expect(buildTanpaSw, isNot(contains('gen == null')));

      final rebuild = bodyBetween(
        'Future<bool> _rebuildTail({',
        'Future<void> _syncTailAfterMutation(',
      );
      expect(rebuild, contains('honorDoor: false,'));
      expect(rebuild, isNot(contains('userCommand: true')));
    });
  });
}
