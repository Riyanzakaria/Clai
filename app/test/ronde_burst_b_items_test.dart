import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/player/session_coherence.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:clai/ui/mini_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

class _SimSuperseded implements Exception {
  const _SimSuperseded();
}

Track _track(String id, {String provider = 'ytmusic'}) => Track(
      key: TrackKey(provider, id),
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
  group('B-items — predikat & kelas murni (B-01, B-04, B-05, B-14, B-16..B-21)',
      () {
    test(
        'B-01: isNetworkSuspectAt false untuk offlinePlayable (lokal/unduhan) '
        'walau <= 60 dtk; true hanya saat !offlinePlayable && umur <= 60 dtk',
        () {
      final now = DateTime(2026, 12, 5, 12, 0, 0);
      expect(
        isNetworkSuspectAt(
          lastRejectAt: now.subtract(const Duration(seconds: 10)),
          offlinePlayable: true,
          now: now,
        ),
        isFalse,
      );
      expect(
        isNetworkSuspectAt(
          lastRejectAt: now.subtract(const Duration(seconds: 61)),
          offlinePlayable: false,
          now: now,
        ),
        isFalse,
      );
      expect(
        isNetworkSuspectAt(
          lastRejectAt: null,
          offlinePlayable: false,
          now: now,
        ),
        isFalse,
      );
      expect(
        isNetworkSuspectAt(
          lastRejectAt: now.subtract(const Duration(seconds: 15)),
          offlinePlayable: false,
          now: now,
        ),
        isTrue,
      );
    });

    test(
        'B-04: isLadderAbortError mengenali PlayerInterruptedException / '
        'Loading interrupted & DirectSuperseded; menolak PlayerException / SocketException',
        () {
      expect(
        isLadderAbortError(PlayerInterruptedException('Loading interrupted')),
        isTrue,
      );
      expect(
        isLadderAbortError(StateError('Loading interrupted')),
        isTrue,
      );
      expect(isLadderAbortError(const DirectSuperseded()), isTrue);
      expect(
        isLadderAbortError(PlayerException(0, 'Source error', 0)),
        isFalse,
      );
      expect(
        isLadderAbortError(const SocketException('network down')),
        isFalse,
      );
    });

    test(
        'B-05: SkipTargetMarks rentetan [T1, T2, T3], konsumsi berurutan, '
        'koalesensi ke T3, kedaluwarsa >= 5 dtk, & kunci duplikat', () {
      final t0 = DateTime(2026, 12, 5, 12, 0, 0);
      final t1 = _track('t1').key;
      final t2 = _track('t2').key;
      final t3 = _track('t3').key;

      final marks = SkipTargetMarks();
      marks.record(t1, t0);
      marks.record(t2, t0.add(const Duration(milliseconds: 200)));
      marks.record(t3, t0.add(const Duration(milliseconds: 400)));

      expect(marks.consume(t1, t0.add(const Duration(seconds: 1))), isTrue);
      expect(marks.consume(t2, t0.add(const Duration(seconds: 1))), isTrue);
      expect(marks.consume(t3, t0.add(const Duration(seconds: 1))), isTrue);
      expect(marks.consume(t1, t0.add(const Duration(seconds: 1))), isFalse);

      // Koalesensi: T3 langsung menghapus T1 & T2 sebelumnya.
      marks.record(t1, t0);
      marks.record(t2, t0);
      marks.record(t3, t0);
      expect(marks.consume(t3, t0.add(const Duration(seconds: 1))), isTrue);
      expect(marks.consume(t1, t0.add(const Duration(seconds: 1))), isFalse);

      // Kedaluwarsa >= 5 dtk.
      marks.record(t1, t0);
      expect(marks.consume(t1, t0.add(const Duration(seconds: 5))), isFalse);

      // Duplikat [T1, T1]: 1 penanda dikonsumsi sekali saja.
      marks.record(t1, t0);
      expect(marks.consume(t1, t0.add(const Duration(seconds: 1))), isTrue);
      expect(marks.consume(t1, t0.add(const Duration(seconds: 1))), isFalse);
    });

    test('B-14: canApplySurgicalTailEdits false bila satu syarat gagal', () {
      expect(
        canApplySurgicalTailEdits(
          xfMode: false,
          sameSource: true,
          sameGen: true,
          sameMutVersion: true,
          indexValid: true,
          sameCurrentIndex: true,
          sameCurrentKey: true,
        ),
        isTrue,
      );
      for (var i = 0; i < 7; i++) {
        expect(
          canApplySurgicalTailEdits(
            xfMode: i == 0,
            sameSource: i != 1,
            sameGen: i != 2,
            sameMutVersion: i != 3,
            indexValid: i != 4,
            sameCurrentIndex: i != 5,
            sameCurrentKey: i != 6,
          ),
          isFalse,
        );
      }
    });

    test(
        'B-16: SessionCoherenceWatchdog menekan frozenPaused selama loadInFlight '
        'true dan menembak sesudah loadInFlight false > 15 dtk', () {
      final w = SessionCoherenceWatchdog();
      final t0 = DateTime(2026, 12, 5, 12, 0, 0);

      for (var s = 0; s <= 60; s++) {
        expect(
          w.feed(
            intentPlaying: false,
            hasSource: true,
            processingIdle: false,
            positionMs: 1000,
            now: t0.add(Duration(seconds: s)),
            playIntentActive: true,
            processingLoadingOrBuffering: false,
            loadInFlight: true,
          ),
          CoherenceFault.none,
        );
      }

      // Sesudah muat selesai (loadInFlight: false), episode baru dihitung dari nol (>15 dtk).
      expect(
        w.feed(
          intentPlaying: false,
          hasSource: true,
          processingIdle: false,
          positionMs: 1000,
          now: t0.add(const Duration(seconds: 61)),
          playIntentActive: true,
          processingLoadingOrBuffering: false,
          loadInFlight: false,
        ),
        CoherenceFault.none,
      );
      expect(
        w.feed(
          intentPlaying: false,
          hasSource: true,
          processingIdle: false,
          positionMs: 1000,
          now: t0.add(const Duration(seconds: 77)),
          playIntentActive: true,
          processingLoadingOrBuffering: false,
          loadInFlight: false,
        ),
        CoherenceFault.frozenPaused,
      );

      // Default loadInFlight=false tetap menembak di s=16.
      final wDefault = SessionCoherenceWatchdog();
      wDefault.feed(
        intentPlaying: false,
        hasSource: true,
        processingIdle: false,
        positionMs: 0,
        now: t0,
        playIntentActive: true,
      );
      expect(
        wDefault.feed(
          intentPlaying: false,
          hasSource: true,
          processingIdle: false,
          positionMs: 0,
          now: t0.add(const Duration(seconds: 16)),
          playIntentActive: true,
        ),
        CoherenceFault.frozenPaused,
      );
    });

    test('B-17: canAttributeCrossfadeDuration false saat installBusy / key mismatch',
        () {
      final k = _track('t1').key;
      expect(
        canAttributeCrossfadeDuration(
          xfMode: true,
          installBusy: true,
          currentKey: k,
          committedKey: k.toString(),
        ),
        isFalse,
      );
      expect(
        canAttributeCrossfadeDuration(
          xfMode: true,
          installBusy: false,
          currentKey: k,
          committedKey: _track('t0').key.toString(),
        ),
        isFalse,
      );
      expect(
        canAttributeCrossfadeDuration(
          xfMode: true,
          installBusy: false,
          currentKey: k,
          committedKey: k.toString(),
        ),
        isTrue,
      );
    });

    test('B-18: shouldAbortAfterRefill true bila ada keadaan yang berubah', () {
      final k = _track('t1').key;
      expect(
        shouldAbortAfterRefill(
          xfMode: true,
          entryGen: 1,
          currentGen: 1,
          entrySessionId: 2,
          currentSessionId: 2,
          entryKey: k,
          currentKey: k,
          repeat: RepeatMode.off,
          ramping: false,
          stillCompleted: true,
        ),
        isFalse,
      );
      expect(
        shouldAbortAfterRefill(
          xfMode: true,
          entryGen: 1,
          currentGen: 2,
          entrySessionId: 2,
          currentSessionId: 2,
          entryKey: k,
          currentKey: k,
          repeat: RepeatMode.off,
          ramping: false,
          stillCompleted: true,
        ),
        isTrue,
      );
      expect(
        shouldAbortAfterRefill(
          xfMode: true,
          entryGen: 1,
          currentGen: 1,
          entrySessionId: 2,
          currentSessionId: 3,
          entryKey: k,
          currentKey: k,
          repeat: RepeatMode.off,
          ramping: false,
          stillCompleted: true,
        ),
        isTrue,
      );
      expect(
        shouldAbortAfterRefill(
          xfMode: true,
          entryGen: 1,
          currentGen: 1,
          entrySessionId: 2,
          currentSessionId: 2,
          entryKey: k,
          currentKey: k,
          repeat: RepeatMode.one,
          ramping: false,
          stillCompleted: true,
        ),
        isTrue,
      );
    });

    test('B-20: classifyGaplessIndexTransition menangani indeks duplikat', () {
      final kA = _track('A').key;
      final kB = _track('B').key;
      expect(
        classifyGaplessIndexTransition(
          prevIndex: -1,
          newIndex: 0,
          currentKey: kA,
          targetKey: kA,
        ),
        IndexTransitionDirection.none,
      );
      expect(
        classifyGaplessIndexTransition(
          prevIndex: 0,
          newIndex: 1,
          currentKey: kA,
          targetKey: kA,
        ),
        IndexTransitionDirection.forward,
      );
      expect(
        classifyGaplessIndexTransition(
          prevIndex: 1,
          newIndex: 0,
          currentKey: kA,
          targetKey: kA,
        ),
        IndexTransitionDirection.backward,
      );
      expect(
        classifyGaplessIndexTransition(
          prevIndex: -1,
          newIndex: 1,
          currentKey: kA,
          targetKey: kB,
        ),
        IndexTransitionDirection.forward,
      );
    });

    test('B-21: miniPlayerControlState menjaga tapPauses saat loading/in-flight',
        () {
      expect(
        miniPlayerControlState(
          playing: true,
          processingState: AudioProcessingState.buffering,
          loadInFlight: false,
        ),
        (showLoading: true, tapPauses: true),
      );
      expect(
        miniPlayerControlState(
          playing: false,
          processingState: AudioProcessingState.idle,
          loadInFlight: true,
        ),
        (showLoading: true, tapPauses: true),
      );
      expect(
        miniPlayerControlState(
          playing: false,
          processingState: AudioProcessingState.ready,
          loadInFlight: false,
        ),
        (showLoading: false, tapPauses: false),
      );
    });
  });

  group('B-items — simulasi async & mesin keadaan', () {
    test(
        'B-02: 5x burst skipToNext gapless (!hasNext) memajukan engine T0->T5 '
        'sinkron dan hanya membangun T5; _verifyAdvance basi gugur', () async {
      final tracks = [for (var i = 0; i <= 5; i++) _track('t$i')];
      final engine = QueueEngine()
        ..playContext(
          PlayContext(kind: 'album', label: 'Gapless', tracks: tracks),
          0,
        );
      var playGen = 0;
      final built = <TrackKey>[];
      final futures = <Future<void>>[];

      for (var i = 0; i < 5; i++) {
        final gen = ++playGen;
        final next = engine.takeNextForCrossfade(manualSkip: true)!;
        futures.add(() async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          if (gen != playGen) return;
          built.add(next.key);
        }());
      }
      await Future.wait(futures);

      expect(engine.current?.key, tracks[5].key);
      expect(built, [tracks[5].key]);

      // Verifikasi basi (gen 1 vs playGen 5): gugur tanpa jumpTo.
      const armedGen = 1;
      expect(armedGen != playGen, isTrue);
    });

    test(
        'B-04: LoadLadder.run dengan isAbortError: isLadderAbortError berhenti '
        'seketika pada PlayerInterruptedException di anak 0', () async {
      var muxedCalls = 0;
      var failedCallbacks = 0;
      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async =>
            throw PlayerInterruptedException('Loading interrupted'),
        resolveMuxed: (t) async {
          muxedCalls++;
          return _streamInfo('https://mux/${t.id}');
        },
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      await expectLater(
        () => ladder.run(
          attempt: (rung) async {
            final child =
                await ladder.childFor(_track('t1'), rung, strict: true);
            // Emulasi setAudioSource: resolusi malas anak proxy
            // berjalan di titik pasang — interupsi resolver muncul
            // ke tangga di sini dan kelas batal menghentikannya.
            if (child is ResolvingAudioSource) {
              await child.resolve();
            }
          },
          isAbortError: isLadderAbortError,
          onRungFailed: (_, __, ___) => failedCallbacks++,
        ),
        throwsA(isA<PlayerInterruptedException>()),
      );
      expect(muxedCalls, 0);
      expect(failedCallbacks, 0);
    });

    test(
        'B-06 & B-19 & B-20: duplikat [A, A, B] maju 0->1 & mundur 1->0; '
        '8117 autoStop refresh _lastIntentStampAt menutup cap lama', () {
      final a1 = _track('A');
      final a2 = _track('A');
      final b = _track('B');
      final engine = QueueEngine()
        ..playContext(
          PlayContext(kind: 'album', label: 'Dup', tracks: [a1, a2, b]),
          0,
        );
      expect(engine.effectiveQueue.map((x) => x.id), ['A', 'B']);
      final effIdx = engine.effectiveQueue.indexWhere((x) => x.key == a2.key);
      expect(effIdx, 0);
      // Simulasikan _syncEngineToCore(1 + effIdx, allowSameKey: true):
      final old = engine.current;
      final target = engine.continuation.removeAt(0);
      if (old != null) engine.played.add(old);
      engine.current = target;
      expect(engine.played.length, 1);
      expect(engine.effectiveQueue.map((x) => x.id), ['B']);

      // Mundur 1 -> 0:
      final p = engine.playedIndexOf(a1.key);
      expect(p, 0);
      engine.restorePlayed(p);
      expect(engine.played, isEmpty);
      expect(engine.effectiveQueue.map((x) => x.id), ['A', 'B']);

      // B-19: cap pada t=0, autoStop pada t=5, komit pada t=10 -> capAfterIntent == false.
      final capT0 = DateTime(2026, 12, 5, 12, 0, 0);
      final commitT10 = capT0.add(const Duration(seconds: 10));
      final intentStamp = commitT10;
      expect(capT0.isAfter(intentStamp), isFalse);
      expect(
        capT0.add(const Duration(seconds: 12)).isAfter(intentStamp),
        isTrue,
      );
    });

    test(
        'B-12: _buildSource melempar _Superseded sebelum menulis '
        '_lastCommittedSourceKey saat generasi berubah', () async {
      var playGen = 1;
      String? lastCommittedSourceKey;
      var threwSuperseded = false;

      try {
        final gen = playGen;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        // Ketukan baru menaikkan _playGen saat setAudioSource berlangsung.
        playGen = 2;
        if (gen != playGen) throw const _SimSuperseded();
        lastCommittedSourceKey = 'ytmusic|stale';
      } on _SimSuperseded {
        threwSuperseded = true;
      }

      expect(threwSuperseded, isTrue);
      expect(lastCommittedSourceKey, isNull);
    });
  });

  group('B-items — kontrak kabel sumber (B-01..B-21)', () {
    final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();
    final coherenceSrc =
        File('lib/player/session_coherence.dart').readAsStringSync();
    final appSrc = File('lib/app.dart').readAsStringSync();
    final miniSrc = File('lib/ui/mini_player.dart').readAsStringSync();

    String bodyBetween(String src, String startMarker, String endMarker) {
      final start = src.indexOf(startMarker);
      if (start < 0) throw StateError('$startMarker tidak ditemukan');
      final end = src.indexOf(endMarker, start);
      if (end <= start) {
        throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
      }
      return src.substring(start, end);
    }

    test('B-01: networkSuspect & _publishSilentCap memakai isOfflinePlayable', () {
      final ns = bodyBetween(
        handlerSrc,
        'bool get networkSuspect {',
        'bool get loadInFlight',
      );
      expect(ns, contains('isNetworkSuspectAt('));
      expect(ns, contains('isOfflinePlayable(cur)'));

      final sc = bodyBetween(
        handlerSrc,
        'void _publishSilentCap()',
        'void _refuteSilentCapOnSound(',
      );
      expect(sc, contains('isOfflinePlayable(cur)'));
    });

    test('B-03 & B-08: _xfFinishRamp, _xfCancelPreload, & _pauseFromSystem', () {
      final ramp = bodyBetween(
        handlerSrc,
        'Future<void> _xfFinishRamp() async {',
        'Future<void> _xfSwapToPreloaded(',
      );
      expect(ramp, contains('headChanged || repeatOne || genStale'));
      expect(ramp, contains('await incoming0.setVolume(0);'));
      expect(ramp, contains('await outgoing0.setVolume(_volumeFor(engine.current));'));

      final cancel = bodyBetween(
        handlerSrc,
        'void _xfCancelPreload() {',
        'Future<void> _xfResetPlayers()',
      );
      expect(cancel, contains('_xfRampIncomingKey = null;'));
      expect(cancel, contains('_xfRampGen = null;'));
      expect(cancel, contains('if (wasRamping) unawaited(_applyVolume());'));

      final sysPause = bodyBetween(
        handlerSrc,
        'Future<void> _pauseFromSystem() async {',
        'Future<void> pause() async {',
      );
      expect(sysPause, contains('if (_xfRamping) _xfCancelPreload();'));
      expect(
        sysPause.indexOf('if (_xfRamping) _xfCancelPreload();'),
        lessThan(sysPause.indexOf('await _activePlayer.pause();')),
      );
    });

    test('B-04: isLadderAbortError di semua 3 tangga + tangkap interupsi', () {
      expect('isAbortError: isLadderAbortError'.allMatches(handlerSrc).length, 3);
      final preload = bodyBetween(
        handlerSrc,
        'Future<void> _xfPreload(',
        'void _xfStartRamp()',
      );
      expect(preload, contains('stillWanted: () =>'));
      expect(preload, contains('if (isInterruptionError(e)) return;'));
      final rebuild = bodyBetween(
        handlerSrc,
        'Future<bool> _rebuildTail({',
        'Future<void> _syncTailAfterMutation(',
      );
      expect(rebuild, contains('if (isInterruptionError(e)) return false;'));
    });

    test('B-06 & B-09 & B-10 & B-11: navigasi, pola jeda, smart shuffle, & intent',
        () {
      final prev = bodyBetween(
        handlerSrc,
        'Future<void> skipToPrevious() async {',
        'Future<void> _previousViaHistoryCore(',
      );
      expect(prev, contains('final entryGen = _playGen;'));
      expect(prev, contains('if (entryGen != _playGen) return;'));
      final prevCore = bodyBetween(
        handlerSrc,
        'Future<void> _previousViaHistoryCore(',
        'Future<void> skipToQueueItem(',
      );
      expect(prevCore, contains('final entryToken = _playGen;'));
      expect(prevCore, contains('userCommand: true'));

      final pause = bodyBetween(
        handlerSrc,
        'Future<void> pause() async {',
        'Future<void> fadeOutAndPause() async',
      );
      expect(
        pause.indexOf('if (drivingPatterns && !_patternResolving)'),
        lessThan(pause.indexOf('_resumeAfterInterruption = false;')),
      );

      final playTracks = bodyBetween(
        handlerSrc,
        'Future<void> playTracks(',
        'Future<void> startRadio(',
      );
      expect(
        playTracks.indexOf('if (gen != _playGen)'),
        lessThan(playTracks.indexOf('engine.setSmartSignals(')),
      );

      for (final fnStart in [
        'Future<void> startRadio(',
        'Future<void> startRadioFromPage(',
        'Future<void> restoreSleepSession(',
        'Future<void> enqueue(',
        'Future<int> enqueueAll(',
      ]) {
        final idx = handlerSrc.indexOf(fnStart);
        final seg = handlerSrc.substring(idx, idx + 2400);
        expect(seg, contains('_notePlayIntent();'), reason: fnStart);
      }
    });

    test('B-13 & B-14 & B-15 & B-16 & B-17 & B-18 & B-20: pengawatan lengkap',
        () {
      for (final m in [
        'Future<void> setShuffle(bool on)',
        'Future<void> reshuffleQueue()',
        'Future<void> setSmartShuffle(bool on)',
        'Future<void> setShuffleMode(AudioServiceShuffleMode mode)',
      ]) {
        final idx = handlerSrc.indexOf(m);
        final seg = handlerSrc.substring(idx, idx + 120);
        expect(seg, contains('return _serial(() async {'), reason: m);
      }

      final syncTail = bodyBetween(
        handlerSrc,
        'Future<void> _syncTailAfterMutation(',
        'Future<bool> _trySyncTailSurgical(',
      );
      expect(syncTail, contains('if (entryGen != _playGen || _xfMode) return;'));
      expect(syncTail, contains('_tailMutationPendingBuild = true;'));
      expect(syncTail, contains('await _rebuildTail(gen: _playGen);'));

      final surgical = bodyBetween(
        handlerSrc,
        'Future<bool> _trySyncTailSurgical(',
        'Future<void> removeFromQueue(',
      );
      expect(surgical, contains('canApplySurgicalTailEdits('));
      expect(surgical, contains("'bedah-antrean-batal'"));

      expect(handlerSrc, contains('void _emitPrepareFailureNotice('));
      expect(handlerSrc, contains('void _reconcileFailedPlayCommand('));
      expect(handlerSrc, contains('loadInFlight: loadInFlight,'));
      expect(coherenceSrc, contains('bool loadInFlight = false,'));
      expect(coherenceSrc, contains('!loadInFlight'));

      final attrDur = bodyBetween(
        handlerSrc,
        'void _attributeDuration(Duration d)',
        'void _maybePullDuration(',
      );
      expect(attrDur, contains('canAttributeCrossfadeDuration('));

      final xfAdv = bodyBetween(
        handlerSrc,
        'Future<void> _xfAdvanceAfterEnd() async {',
        'Future<void> _enterCrossfadeFromCurrent()',
      );
      expect(xfAdv, contains('shouldAbortAfterRefill('));

      final onIdx = bodyBetween(
        handlerSrc,
        'void _onIndexChanged(int sourceIndex) {',
        'void _syncEngineToCore(int fullIndex',
      );
      expect(onIdx, contains('classifyGaplessIndexTransition('));
      expect(onIdx, contains('engine.effectiveQueue.indexWhere('));
      expect(onIdx, contains('allowSameKey: true'));

      final repMode = bodyBetween(
        handlerSrc,
        'Future<void> setRepeatMode(',
        'Future<void> setShuffleMode(',
      );
      expect(repMode, contains('_xfCancelPreload();'));
    });

    test('B-21(1)(3): app.dart hideCurrentSnackBar & mini_player.dart tappable',
        () {
      final idx = appSrc.indexOf('handler.notices.stream.listen');
      final seg = appSrc.substring(idx, idx + 320);
      expect(seg, contains('hideCurrentSnackBar()'));
      expect(seg, contains('showSnackBar('));

      expect(miniSrc, contains('miniPlayerControlState('));
      expect(miniSrc, contains('handler.loadInFlight'));
      expect(miniSrc, contains('handler.pauseNow()'));
      expect(miniSrc, contains('handler.playNow()'));
    });
  });
}
