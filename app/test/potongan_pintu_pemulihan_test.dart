import 'dart:io';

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
        expect(branch, contains('if (isDoorCut)'));
        expect(
          branch.indexOf('if (isDoorCut)'),
          lessThan(branch.indexOf('_consecutiveFailures++;')),
        );
        expect(branch, contains('_consecutiveDoorCuts++;'));
        expect(branch, contains('if (_consecutiveDoorCuts >= 8)'));
      }
      expect(crossfade, contains('await _xfSkipNext();'));
      expect(gapless, contains('await skipToNext();'));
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
