import 'dart:io';

import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/queue_engine.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:flutter_test/flutter_test.dart';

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
  group('Grup 1 — predikat murni burst, atribusi, & kebersihan cap', () {
    test(
        'shouldSkipRungFailureCap: true untuk interupsi, abort, superseded, '
        'atau trek non-current; false hanya untuk muat aktif sah', () {
      expect(
        shouldSkipRungFailureCap(
          isInterruption: true,
          isAbort: false,
          superseded: false,
          trackMatchesCurrent: true,
        ),
        isTrue,
      );
      expect(
        shouldSkipRungFailureCap(
          isInterruption: false,
          isAbort: true,
          superseded: false,
          trackMatchesCurrent: true,
        ),
        isTrue,
      );
      expect(
        shouldSkipRungFailureCap(
          isInterruption: false,
          isAbort: false,
          superseded: true,
          trackMatchesCurrent: true,
        ),
        isTrue,
      );
      expect(
        shouldSkipRungFailureCap(
          isInterruption: false,
          isAbort: false,
          superseded: false,
          trackMatchesCurrent: false,
        ),
        isTrue,
      );
      expect(
        shouldSkipRungFailureCap(
          isInterruption: false,
          isAbort: false,
          superseded: false,
          trackMatchesCurrent: true,
        ),
        isFalse,
      );
    });

    test(
        'isAttributedLoadSuperseded: gugur bila producingKey != currentKey, '
        'errorGen != currentGen, atau currentKey == null', () {
      expect(
        isAttributedLoadSuperseded(
          producingKey: 'ytmusic|t1',
          currentKey: 'ytmusic|t5',
          errorGen: 5,
          currentGen: 5,
        ),
        isTrue,
      );
      expect(
        isAttributedLoadSuperseded(
          producingKey: 'ytmusic|t5',
          currentKey: 'ytmusic|t5',
          errorGen: 2,
          currentGen: 5,
        ),
        isTrue,
      );
      expect(
        isAttributedLoadSuperseded(
          producingKey: 'ytmusic|t5',
          currentKey: null,
          errorGen: 5,
          currentGen: 5,
        ),
        isTrue,
      );
      expect(
        isAttributedLoadSuperseded(
          producingKey: 'ytmusic|t5',
          currentKey: 'ytmusic|t5',
          errorGen: 5,
          currentGen: 5,
        ),
        isFalse,
      );
    });

    test(
        'kebijakan pintu & akuntansi: perintah pengguna (gen != null) tidak '
        'pernah dipotong di pintu; pemulihan (gen == null) tetap memotong', () {
      bool effectiveDoor({required bool honorDoor, required int? gen}) =>
          honorDoor && gen == null;

      expect(effectiveDoor(honorDoor: true, gen: 1), isFalse);
      expect(effectiveDoor(honorDoor: true, gen: 42), isFalse);
      expect(effectiveDoor(honorDoor: true, gen: null), isTrue);
      expect(effectiveDoor(honorDoor: false, gen: null), isFalse);
    });
  });

  group('Grup 2 — simulasi async cermin bangku (QueueEngine + LoadLadder)', () {
    test(
        '(1) 5x/200ms skip burst crossfade -> trek akhir T5 berbunyi, '
        'T1..T4 tidak pernah terpasang', () async {
      final tracks = [for (var i = 0; i <= 5; i++) _track('t$i')];
      final engine = QueueEngine()
        ..playContext(
          PlayContext(kind: 'album', label: 'Burst', tracks: tracks),
          0,
        );

      var playGen = 0;
      final installedKeys = <TrackKey>[];
      final abortedKeys = <TrackKey>[];
      final futures = <Future<void>>[];

      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (stillWanted != null && !stillWanted()) {
            throw const DirectSuperseded();
          }
          return _streamInfo('https://contoh/${t.id}');
        },
        resolveMuxed: (t) async => _streamInfo('https://mux/${t.id}'),
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      for (var i = 0; i < 5; i++) {
        final gen = ++playGen;
        final next = engine.takeNextForCrossfade(manualSkip: true)!;
        futures.add(() async {
          try {
            await ladder.run(
              attempt: (rung) async {
                if (gen != playGen) throw const _SimAbort();
                final child = await ladder.childFor(
                  next,
                  rung,
                  strict: true,
                  stillWanted: () => gen == playGen,
                );
                // Emulasi setAudioSource handler: anak proxy malas —
                // resolusinya berjalan di titik pasang ini, dan
                // stillWanted diperiksa sumber saat resolusi.
                if (child is ResolvingAudioSource) {
                  await child.resolve();
                }
                if (gen != playGen) throw const _SimAbort();
                installedKeys.add(next.key);
              },
              isAbortError: (e) => e is _SimAbort || e is DirectSuperseded,
            );
          } on DirectSuperseded {
            abortedKeys.add(next.key);
          } on _SimAbort {
            abortedKeys.add(next.key);
          }
        }());
        if (i < 4) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }

      await Future.wait(futures);

      expect(playGen, 5);
      expect(engine.current?.key, tracks[5].key);
      expect(installedKeys, [tracks[5].key]);
      expect(
        abortedKeys.toSet(),
        {tracks[1].key, tracks[2].key, tracks[3].key, tracks[4].key},
      );
    });

    test(
        '(2) galat basi dari T1..T4 yang dilewati menghasilkan 0 '
        'noticeSkippedUnplayable dan 0 kenaikan consecutiveFailures', () {
      final currentKey = _track('t5').key.toString();
      const currentGen = 5;
      var consecutiveFailures = 0;
      final notices = <String>[];
      final droppedLogs = <String>[];

      void recover(String producingKey, int errorGen) {
        if (isAttributedLoadSuperseded(
          producingKey: producingKey,
          currentKey: currentKey,
          errorGen: errorGen,
          currentGen: currentGen,
        )) {
          droppedLogs.add('galat-terkalahkan-gugur:$producingKey@$errorGen');
          return;
        }
        consecutiveFailures++;
        notices.add('lewati:$producingKey');
      }

      for (var i = 1; i <= 4; i++) {
        recover(_track('t$i').key.toString(), i);
      }

      expect(notices, isEmpty);
      expect(consecutiveFailures, 0);
      expect(droppedLogs, hasLength(4));
    });

    test(
        '(3) cap sah tertulis sebelum rentetan skip mendarat -> trek tujuan '
        'T5 TIDAK dipotong di pintu', () async {
      final t1 = _track('t1');
      final t5 = _track('t5');
      var capWritten = false;
      final doorCutEvents = <TrackKey>[];
      final mounted = <TrackKey>[];

      // T1 gagal saat masih aktif -> cap ditulis sah.
      final skipCap = shouldSkipRungFailureCap(
        isInterruption: false,
        isAbort: false,
        superseded: false,
        trackMatchesCurrent: true,
      );
      if (!skipCap) capWritten = true;
      expect(capWritten, isTrue);

      // Skip pengguna membawa gen != null -> effectiveHonorDoor == false.
      int? skipGen = int.tryParse('5');
      final effectiveHonorDoor = skipGen == null;
      if (effectiveHonorDoor && capWritten) {
        doorCutEvents.add(t5.key);
      } else {
        final ladder = LoadLadder(
          resolveAdaptive: (t, {stillWanted}) async =>
              _streamInfo('https://ok/${t.id}'),
          resolveMuxed: (t) async => null,
          tagFor: (t) => t.id,
          isLocal: (_) => false,
        );
        await ladder.run(
          attempt: (rung) async {
            await ladder.childFor(t5, rung, strict: true);
            mounted.add(t5.key);
          },
          isAbortError: (e) => e is _SimAbort,
        );
      }

      expect(doorCutEvents, isEmpty);
      expect(mounted, [t5.key]);
      expect(t1.key, isNot(t5.key));
    });

    test(
        '(4) badai jaringan mati jalur pemulihan (gen == null) tetap memotong '
        'di pintu pada T2 & T3 dan berakhir di autoStop', () {
      var consecutiveFailures = 0;
      var autoStopped = false;
      final doorCuts = <TrackKey>[];
      const capActive = true;

      void runRecoveryStep(Track t, {required int? gen}) {
        final effectiveHonorDoor = gen == null;
        if (effectiveHonorDoor && capActive) {
          doorCuts.add(t.key);
        }
        consecutiveFailures++;
        if (consecutiveFailures >= 3) {
          autoStopped = true;
        }
      }

      // T1 gagal nyata saat gen = 1 -> _consecutiveFailures = 1, lalu _xfSkipNext(gen: null).
      consecutiveFailures = 1;
      runRecoveryStep(_track('t2'), gen: null);
      runRecoveryStep(_track('t3'), gen: null);

      expect(doorCuts, [_track('t2').key, _track('t3').key]);
      expect(consecutiveFailures, 3);
      expect(autoStopped, isTrue);
    });

    test(
        '(5) kebersihan cap LoadLadder.run: muat terkalahkan menulis 0 cap; '
        'muat aktif yang gagal menulis cap', () async {
      var capsWritten = 0;
      var superseded = false;
      var currentKey = 'ytmusic|t1';
      var muxedCalls = 0;

      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async {
          superseded = true;
          currentKey = 'ytmusic|t2';
          throw StateError('kegagalan jaringan non-abort');
        },
        resolveMuxed: (t) async {
          muxedCalls++;
          return _streamInfo('https://mux/${t.id}');
        },
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      final t1 = _track('t1');
      await expectLater(
        () => ladder.run(
          attempt: (rung) async {
            if (superseded) throw const _SimAbort();
            final child = await ladder.childFor(
              t1,
              rung,
              strict: true,
              stillWanted: () => !superseded,
            );
            // Emulasi setAudioSource: resolusi malas anak proxy
            // berjalan di titik pasang — di sinilah galat resolver
            // (yang menandai superseded) sungguh muncul ke tangga.
            if (child is ResolvingAudioSource) {
              await child.resolve();
            }
          },
          isAbortError: (e) => e is _SimAbort || e is DirectSuperseded,
          onRungFailed: (rung, e, st) {
            if (shouldSkipRungFailureCap(
              isInterruption: isInterruptionError(e),
              isAbort: e is _SimAbort || e is DirectSuperseded,
              superseded: superseded,
              trackMatchesCurrent: t1.key.toString() == currentKey,
            )) {
              return;
            }
            capsWritten++;
          },
        ),
        throwsA(isA<_SimAbort>()),
      );

      expect(capsWritten, 0);
      expect(muxedCalls, 0);

      // Kini muat aktif (tidak superseded, current cocok) gagal di semua rung.
      final failingLadder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async =>
            throw StateError('gagal adaptif'),
        resolveMuxed: (t) async => throw StateError('gagal muxed'),
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );
      final t2 = _track('t2');
      await expectLater(
        () => failingLadder.run(
          attempt: (rung) async {
            final child =
                await failingLadder.childFor(t2, rung, strict: true);
            // Emulasi setAudioSource: resolusi malas anak proxy
            // berjalan di titik pasang — galat resolvernya muncul
            // ke tangga di sini, bukan saat childFor.
            if (child is ResolvingAudioSource) {
              await child.resolve();
            }
          },
          isAbortError: (e) => e is _SimAbort || e is DirectSuperseded,
          onRungFailed: (rung, e, st) {
            if (shouldSkipRungFailureCap(
              isInterruption: isInterruptionError(e),
              isAbort: e is _SimAbort || e is DirectSuperseded,
              superseded: false,
              trackMatchesCurrent: true,
            )) {
              return;
            }
            capsWritten++;
          },
        ),
        throwsA(isA<StateError>()),
      );
      expect(capsWritten, greaterThan(0));
    });

    test('LoadLadder._proxyChild meneruskan stillWanted ke resolveAdaptive',
        () async {
      bool? observedWanted;
      final ladder = LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async {
          observedWanted = stillWanted?.call();
          return _streamInfo('https://proxy/${t.id}');
        },
        resolveMuxed: (t) async => null,
        tagFor: (t) => t.id,
        isLocal: (_) => false,
      );

      final child = await ladder.childFor(
        _track('p1'),
        LoadLadder.rungAdaptiveProxy,
        stillWanted: () => false,
      );
      expect(child, isA<ResolvingAudioSource>());
      await (child as ResolvingAudioSource).resolve();
      expect(observedWanted, isFalse);
    });
  });

  group('Grup 3 — kontrak kabel sumber (audio_handler.dart & load_ladder.dart)',
      () {
    final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();
    final ladderSrc = File('lib/player/load_ladder.dart').readAsStringSync();

    String bodyBetween(String src, String startMarker, String endMarker) {
      final start = src.indexOf(startMarker);
      if (start < 0) throw StateError('$startMarker tidak ditemukan');
      final end = src.indexOf(endMarker, start);
      if (end <= start) {
        throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
      }
      return src.substring(start, end);
    }

    test(
        'skipToNext mengklaim ++_playGen sebelum if (_xfMode) dan memanggil '
        '_xfSkipNextCore(gen: gen); _xfSkipNext meneruskan tenggat langkah opt-in ke _xfSkipNextCore; _xfSkipPrevious riwayat mengklaim ++_playGen',
        () {
      final skip = bodyBetween(
        handlerSrc,
        'Future<void> skipToNext() async',
        'Future<void> skipToPrevious() async',
      );
      final claimAt = skip.indexOf('final gen = ++_playGen;');
      final xfAt = skip.indexOf('if (_xfMode)');
      expect(claimAt, greaterThanOrEqualTo(0));
      expect(xfAt, greaterThan(claimAt));
      expect(skip, contains('_xfSkipNextCore(gen: gen)'));
      // Amendemen pintu (F1): _xfSkipNext kini membawa parameter
      // stepDeadline opt-in yang diteruskan ke _xfSkipNextCore —
      // jalur panggil publik tanpa tenggat (lewati pengguna)
      // berperilaku sama seperti sebelumnya (tenggat null = tanpa
      // timeout); hanya pemulihan yang mengisinya.
      expect(
        handlerSrc,
        contains('Future<void> _xfSkipNext({Duration? stepDeadline}) async {\n    await _xfSkipNextCore(stepDeadline: stepDeadline);'),
      );
      final xfPrev = bodyBetween(
        handlerSrc,
        'Future<void> _xfSkipPrevious() async',
        '// ---------------- perintah publik',
      );
      expect(xfPrev, contains('final gen = ++_playGen;'));
      expect(xfPrev, contains('_xfCancelPreload();'));
      // Issue #17: _xfSkipPrevious meneruskan allowAutoplay (serasi _xfSkipNextCore)
      // agar PauseCause.user / system tetap dihormati saat mundur lewat riwayat.
      expect(
        xfPrev,
        contains('_xfPlayCurrent(target, gen: gen, autoplay: allowAutoplay)'),
      );
    });

    test(
        '_xfPlayCurrent: superseded() di atas, effectiveHonorDoor, stillWanted, '
        '_playerOwners sebelum setAudioSource, dan guard onRungFailed', () {
      final xf = bodyBetween(
        handlerSrc,
        'Future<void> _xfPlayCurrent(',
        '/// Satu detak monitor',
      );
      expect(
        xf.indexOf('if (superseded()) return;'),
        lessThan(xf.indexOf('_shouldCutLadderAtDoor')),
      );
      expect(xf, contains('final effectiveHonorDoor = honorDoor && gen == null;'));
      expect(xf, contains('stillWanted: () => !superseded(),'));
      final ownerIdx = xf.indexOf('_playerOwners[player] =');
      final loadWrapperIdx = xf.indexOf('await _runPlayerLoad(');
      final setSourceIdx = xf.indexOf('player.setAudioSource(');
      expect(ownerIdx, greaterThanOrEqualTo(0));
      expect(loadWrapperIdx, greaterThan(ownerIdx));
      expect(setSourceIdx, greaterThan(loadWrapperIdx));
      final failedIdx = xf.indexOf('onRungFailed:');
      final guardIdx = xf.indexOf('shouldSkipRungFailureCap(', failedIdx);
      final capIdx = xf.indexOf('_noteNetworkCap();', failedIdx);
      expect(guardIdx, greaterThan(failedIdx));
      expect(capIdx, greaterThan(guardIdx));
    });

    test(
        '_buildSource & _xfPreload onRungFailed menjaga pembatalan sebelum '
        '_noteNetworkCap; _noteDirectRejected memeriksa engine.current?.key', () {
      final build = bodyBetween(
        handlerSrc,
        'Future<void> _buildSource({',
        'Future<void> _maybeExtendWindow',
      );
      final bFail = build.indexOf('onRungFailed:');
      expect(
        build.indexOf('shouldSkipRungFailureCap(', bFail),
        lessThan(build.indexOf('_noteNetworkCap();', bFail)),
      );
      final preload = bodyBetween(
        handlerSrc,
        'Future<void> _xfPreload(',
        'void _xfStartRamp()',
      );
      final pFail = preload.indexOf('onRungFailed:');
      expect(preload.indexOf('_noteNetworkCap()', pFail), -1);

      final direct = bodyBetween(
        handlerSrc,
        'void _noteDirectRejected(Track track)',
        'void noteNetworkRejection()',
      );
      expect(
        direct,
        contains('if (track.key == engine.current?.key) _noteNetworkCap();'),
      );
    });

    test('LoadLadder._proxyChild meneruskan stillWanted ke resolveAdaptive', () {
      final proxy = bodyBetween(
        ladderSrc,
        'AudioSource _proxyChild(',
        '\n}',
      );
      expect(proxy, contains('stillWanted'));
      expect(proxy, contains('resolveAdaptive(t, stillWanted: stillWanted)'));
    });

    test(
        '_onPlayerError & _recoverFromPlayerError memakai _AttributedError, '
        '_playerOwners, isAttributedLoadSuperseded, dan log galat-terkalahkan-gugur',
        () {
      final onErr = bodyBetween(
        handlerSrc,
        'Future<void> _onPlayerError(Object e) async',
        'Future<void> _recoverFromPlayerError(Object e) async',
      );
      expect(onErr, contains('_shouldDropAttributedError(attr)'));
      expect(onErr, contains("'galat-terkalahkan-gugur'"));
      expect(onErr, contains('_recoveryPendingGen'));
      expect(onErr, contains('_recoveryPendingDoorCut'));
      expect(onErr, contains('_recoveryPendingUserCommand'));

      final rec = bodyBetween(
        handlerSrc,
        'Future<void> _recoverFromPlayerError(Object e) async',
        'Future<void> onTaskRemoved()',
      );
      expect(rec, contains('_shouldDropAttributedError(attr)'));
      expect(rec, contains("'galat-terkalahkan-gugur'"));
      expect(rec, contains('describeError(rawError)'));
    });

    test(
        'perintah tertolak tidak mencuri generasi: klaim ++_playGen jumpTo '
        'sesudah penjaga offline & probe keberadaan; klaim playTracks '
        'sesudah semua pengembalian penolakan, tepat sebelum _notePlayIntent',
        () {
      final jump = bodyBetween(
        handlerSrc,
        'Future<void> jumpTo(',
        'Future<void> setAutoplaySession(',
      );
      final jumpClaim = jump.indexOf('final gen = ++_playGen;');
      expect(jumpClaim, greaterThanOrEqualTo(0));
      // Penolakan offline mendahului klaim.
      expect(jump.indexOf('noticeOfflineNotDownloaded'), lessThan(jumpClaim));
      // Probe keberadaan target mendahului klaim.
      expect(
        jump.indexOf('engine.fullQueue.any((t) => t.key == k)'),
        lessThan(jumpClaim),
      );
      // Klaim mendahului mutasi engine.
      expect(jumpClaim, lessThan(jump.indexOf('final target = engine.jumpTo(k);')));

      final play = bodyBetween(
        handlerSrc,
        'Future<void> playTracks(',
        'Future<void> startRadio(',
      );
      // Kepala metode bebas klaim (klaim hidup di dalam closure).
      final head = play.substring(0, play.indexOf('return _runPlay('));
      expect(head.contains('++_playGen'), isFalse);
      final playClaim = play.indexOf('final gen = ++_playGen;');
      expect(playClaim, greaterThanOrEqualTo(0));
      // Semua pengembalian penolakan mendahului klaim.
      expect(play.indexOf('if (tracks.isEmpty) return;'), lessThan(playClaim));
      expect(play.indexOf('noticeOfflineNonePlayable'), lessThan(playClaim));
      expect(play.indexOf('playtracks-indeks-dijepit'), lessThan(playClaim));
      // Klaim tepat sebelum _notePlayIntent, bersama recordAttempt.
      final intentAt = play.indexOf('_notePlayIntent();');
      expect(playClaim, lessThan(intentAt));
      expect(
        play.indexOf('GateMetrics.instance.recordAttempt();'),
        lessThan(intentAt),
      );
      expect(
        play.indexOf('GateMetrics.instance.recordAttempt();'),
        greaterThan(playClaim),
      );
    });
  });
}
