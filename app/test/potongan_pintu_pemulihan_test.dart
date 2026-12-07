import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final handler = File('lib/player/audio_handler.dart').readAsStringSync();

  String bodyBetween(String start, String end) {
    final startAt = handler.indexOf(start);
    final endAt = handler.indexOf(end, startAt);
    if (startAt < 0 || endAt <= startAt) {
      throw StateError('Bagian $start tidak ditemukan');
    }
    return handler.substring(startAt, endAt);
  }

  final recovery = bodyBetween(
    'Future<void> _recoverFromPlayerError(Object e) async {',
    'Future<void> onTaskRemoved()',
  );
  final crossfade = recovery.substring(
    recovery.indexOf('if (_xfMode) {'),
    recovery.indexOf("Observability.instance.log(\n      'player-error'"),
  );
  final gapless = recovery.substring(
    recovery.indexOf("Observability.instance.log(\n      'player-error'"),
  );

  group('door-cut and auto-stop recovery contracts', () {
    test('both recovery branches account door cuts separately', () {
      for (final branch in [crossfade, gapless]) {
        final doorStart = branch.indexOf('if (isDoorCut)');
        final originalFailureStart = branch.indexOf('} else {', doorStart);
        expect(doorStart, greaterThanOrEqualTo(0));
        expect(originalFailureStart, greaterThan(doorStart));
        final doorBlock = branch.substring(doorStart, originalFailureStart);
        expect(doorBlock, isNot(contains('_consecutiveFailures++;')));
        expect(branch, contains('_consecutiveDoorCuts++;'));
        expect(branch, contains('if (_consecutiveDoorCuts >= 8)'));
      }
      // Kemajuan pemulihan kini milik pemulihan sendiri dan diawasi
      // tenggat langkah: crossfade lewat lompatan crossfade mode
      // pemulihan, gapless lewat bangun dari jangkar — bukan lagi
      // perintah lewati publik (yang merekonsiliasi kegagalan bangun
      // menjadi niat mati tanpa hitungan).
      expect(
        crossfade,
        contains('await _xfSkipNext(stepDeadline: stepDeadline);'),
      );
      expect(gapless, contains('await _gaplessAdvanceForRecovery('));
      expect(handler, contains('_stopAfterDoorCutRun(\'crossfade\')'));
      expect(handler, contains('_stopAfterDoorCutRun(\'gapless\')'));
      expect(
        handler,
        contains('sebab=potong-beruntun potongan=\$_consecutiveDoorCuts'),
      );
    });

    test('only original errors emit the unplayable notice and failure count', () {
      for (final branch in [crossfade, gapless]) {
        final originalFailure = branch.substring(
          branch.indexOf('} else {', branch.indexOf('if (isDoorCut)')),
        );
        expect(originalFailure, contains('_consecutiveFailures++;'));
        expect(originalFailure, contains('noticeSkippedUnplayable'));
      }
      expect(recovery, contains('if (!isDoorCut) GateMetrics.instance.recordFailure();'));
    });

    test('door provenance is track-local only for silent caps', () {
      final door = bodyBetween(
        'bool _shouldCutLadderAtDoor(',
        'bool get networkSuspect',
      );
      expect(door, contains('capIsOriginal'));
      expect(door, contains('capIsSilent'));
      expect(door, contains('_silentCapKey == subject.key.toString()'));
      expect(door, contains('capJenis='));
      expect(door, contains('capKunci='));
      expect(handler, contains('bool get networkSuspect'));
      final networkCap = bodyBetween(
        'void _noteNetworkCap() {',
        'void _noteDirectRejected(Track track)',
      );
      expect(networkCap, contains('_silentCapKey = null;'));
      expect(networkCap, contains('_silentCapAt = null;'));
    });

    test('silent cap is refuted only by sound on its own track', () {
      final capAt = DateTime(2026, 12, 6, 12);
      const owner = 'ytmusic:t3';
      expect(
        shouldRefuteSilentCapOnSound(
          lastNetworkRejectAt: capAt,
          silentCapAt: capAt,
          silentCapKey: owner,
          attemptKey: 'ytmusic:t4',
          currentKey: const TrackKey('ytmusic', 't4'),
        ),
        isFalse,
        reason: 'bunyi t4 tidak boleh menghapus cap senyap milik t3',
      );
      expect(
        shouldRefuteSilentCapOnSound(
          lastNetworkRejectAt: capAt,
          silentCapAt: capAt,
          silentCapKey: owner,
          attemptKey: owner,
          currentKey: const TrackKey('ytmusic', 't3'),
        ),
        isTrue,
        reason: 'bunyi t3 menggugurkan cap senyapnya sendiri',
      );
      expect(
        shouldRefuteSilentCapOnSound(
          lastNetworkRejectAt: capAt.add(const Duration(seconds: 1)),
          silentCapAt: capAt,
          silentCapKey: null,
          attemptKey: owner,
          currentKey: const TrackKey('ytmusic', 't3'),
        ),
        isFalse,
        reason: 'penolakan asli yang menyusul tetap menjadi cap sesi',
      );
      final refute = bodyBetween(
        'void _refuteSilentCapOnSound(Track cur, DateTime now) {',
        'bool _shouldCutLadderAtDoor(',
      );
      expect(refute, contains('if (!shouldRefuteSilentCapOnSound('));
      expect(refute, contains('_lastNetworkRejectAt = null;'));
      expect(
        refute.indexOf('return;'),
        lessThan(refute.indexOf('_lastNetworkRejectAt = null;')),
      );
    });

    test('gapless probation cut advances the key without autoplaying it', () {
      final doorStart = gapless.lastIndexOf('if (isDoorCut)');
      final doorEnd = gapless.indexOf('} else {', doorStart);
      expect(doorStart, greaterThanOrEqualTo(0));
      expect(doorEnd, greaterThan(doorStart));
      final doorBlock = gapless.substring(doorStart, doorEnd);
      expect(doorBlock, contains('_probationCutPending = true;'));
      expect(doorBlock, contains('_lastPauseCause = PauseCause.autoStop;'));
      expect(doorBlock, contains('_playIntentActive = false;'));
      expect(gapless, contains('await _gaplessAdvanceForRecovery('));

      final skip = bodyBetween(
        'Future<void> skipToNext() async {',
        'Future<void> skipToPrevious() async {',
      );
      expect(
        skip,
        contains('final wasPlaying = resumeAfterSkip ?? _player.playing;'),
      );
      expect(skip, contains('autoplay: wasPlaying'));
      expect(skip, contains('userCommand: true'));
    });

    test('auto-stop probation is bounded and refill is locked while stopped', () {
      final probation = bodyBetween(
        'Future<void> _driveAutoStopProbation() async {',
        'void _scheduleRefillRetry()',
      );
      final refill = bodyBetween(
        'Future<void> _maybeRefill({bool force = false}) async {',
        'Future<void> _driveAutoStopProbation()',
      );
      expect(probation, contains('Duration(seconds: 30)'));
      expect(probation, contains('Duration(seconds: 120)'));
      expect(probation, contains('_probationAttempts >= 3'));
      expect(probation, contains('_maybeRefill(force: true)'));
      expect(probation, contains('_xfPlayCurrent(candidate, gen: null)'));
      expect(probation, contains('engine.fullIndexOf(candidate.key)'));
      expect(probation, contains('autoplay: true'));
      expect(refill, contains('_lastPauseCause == PauseCause.autoStop && !force'));
      expect(handler, contains('unawaited(_driveAutoStopProbation());'));
    });
  });
}
