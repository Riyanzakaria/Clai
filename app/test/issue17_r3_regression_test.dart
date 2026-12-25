import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final src = File('lib/player/audio_handler.dart').readAsStringSync();

  String bodyBetween(String startMarker, String endMarker) {
    final start = src.indexOf(startMarker);
    if (start < 0) throw StateError('$startMarker not found');
    final end = src.indexOf(endMarker, start);
    if (end <= start) {
      throw StateError('$endMarker not found after $startMarker');
    }
    return src.substring(start, end);
  }

  int count(String haystack, String needle) =>
      haystack.split(needle).length - 1;

  group('Issue #17 R3 — window extension serialization & atomic commit', () {
    test('window extension shares re-entrancy guard and consistency checks',
        () {
      expect(src, contains('bool _extendingWindow = false;'));
      expect(src, contains('bool _extendPendingWindow = false;'));
      expect(src, contains('bool _extendPendingQueue = false;'));
      expect(src, contains('int? _extendPendingQueueGen;'));

      final maybeExt = bodyBetween(
        'Future<void> _maybeExtendWindow(int currentFullIndex) async {',
        'int get _currentFullIndex {',
      );
      expect(maybeExt, contains('if (_extendingWindow) {'));
      expect(maybeExt, contains('_extendPendingWindow = true;'));
      expect(maybeExt, contains('await _appendWindowTracks('));

      final extQueue = bodyBetween(
        'Future<void> _extendSourceToQueue({int? gen}) async {',
        'Future<void> _appendWindowTracks(',
      );
      expect(extQueue, contains('if (_extendingWindow) {'));
      expect(extQueue, contains('_extendPendingQueue = true;'));
      expect(extQueue, contains('_extendPendingQueueGen = gen;'));
      expect(extQueue, contains('await _appendWindowTracks('));

      final append = bodyBetween(
        'Future<void> _appendWindowTracks(',
        '// ---------------- jalur crossfade',
      );
      expect(append, contains('_extendingWindow = true;'));
      expect(append, contains('_extendingWindow = false;'));
      expect(append, contains('_drainPendingWindowExtend();'));
      expect(append, contains('_stopped'));
      expect(append, contains('_xfMode'));
      expect(append, contains('!identical(_source, src)'));
      expect(append, contains('entryGen != _playGen'));
      expect(append, contains('_surgicalApplying'));
      expect(append, contains('_tailMutVersion != mutBefore'));
      expect(append, contains('fullNow[lastIdxNow + 1].key != t.key'));
    });

    test('_buildSource commits live window fields strictly after supersede checks',
        () {
      final build = bodyBetween(
        'Future<void> _buildSource({',
        'Future<void> _maybeExtendWindow',
      );
      final localIdx =
          build.indexOf('final nextSource = ConcatenatingAudioSource(');
      final logIdx = build.indexOf('pembangunan gugur di titik komit', localIdx);
      final staleIdx = build.indexOf('_isStaleBuild(gen, entryToken, window.first)', localIdx);
      final sourceAssignIdx = build.indexOf('_source = nextSource;', localIdx);
      final tracksAssignIdx = build.indexOf('_sourceTracks = window;', localIdx);
      final skipClearIdx = build.indexOf('_skipTargets.clear();', localIdx);
      final bookResetIdx = build.indexOf('_lastBookSourceIndex = -1;', localIdx);
      final setSourceIdx = build.indexOf('await _player.setAudioSource(', localIdx);

      expect(localIdx, greaterThan(-1));
      expect(logIdx, greaterThan(localIdx));
      expect(staleIdx, greaterThan(logIdx));
      expect(sourceAssignIdx, greaterThan(staleIdx));
      expect(tracksAssignIdx, greaterThan(sourceAssignIdx));
      expect(skipClearIdx, greaterThan(tracksAssignIdx));
      expect(bookResetIdx, greaterThan(skipClearIdx));
      expect(setSourceIdx, greaterThan(bookResetIdx));

      final commitSeg = build.substring(staleIdx, setSourceIdx);
      expect(commitSeg, isNot(contains('await ')));
      expect(count(build, 'gen != _playGen'), 4);
    });

    test('trySyncTailSurgical re-checks source identity after each await', () {
      final surgical = bodyBetween(
        'Future<bool> _trySyncTailSurgical(',
        'Future<void> removeFromQueue(',
      );
      final removeAt = surgical.indexOf('await src.removeAt(targetIdx);');
      final removeTrack = surgical.indexOf('_sourceTracks.removeAt(targetIdx);');
      expect(
        surgical.indexOf('!identical(_source, src)', removeAt),
        allOf(greaterThan(removeAt), lessThan(removeTrack)),
      );
      final insertAt =
          surgical.indexOf('await src.insert(targetIdx, children[e.tailIndex]!);');
      final insertTrack =
          surgical.indexOf('_sourceTracks.insert(targetIdx, e.track);');
      expect(
        surgical.indexOf('!identical(_source, src)', insertAt),
        allOf(greaterThan(insertAt), lessThan(insertTrack)),
      );
    });

    test('concurrent window extension simulation never duplicates glf_1',
        () async {
      final full = ['glf_0', 'glf_1', 'glf_2', 'glf_3'];
      final sourceTracks = ['glf_0'];
      var extending = false;
      var pending = false;

      Future<void> maybeExtend(int currentFullIndex) async {
        if (extending) {
          pending = true;
          return;
        }
        final lastIdx = full.indexOf(sourceTracks.last);
        final loadedEnd = lastIdx + 1;
        if (currentFullIndex >= loadedEnd - 5 && loadedEnd < full.length) {
          final more = full.sublist(loadedEnd);
          extending = true;
          try {
            for (final t in more) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              final lastNow = full.indexOf(sourceTracks.last);
              if (lastNow + 1 >= full.length || full[lastNow + 1] != t) {
                return;
              }
              if (sourceTracks.contains(t)) return;
              sourceTracks.add(t);
            }
          } finally {
            extending = false;
            if (pending) {
              pending = false;
              await maybeExtend(0);
            }
          }
        }
      }

      await Future.wait([
        maybeExtend(0),
        maybeExtend(0),
        maybeExtend(0),
      ]);

      expect(sourceTracks, ['glf_0', 'glf_1', 'glf_2', 'glf_3']);
      expect(extending, isFalse);
      expect(pending, isFalse);
    });

    test('superseded single-track build leaves newer window & book index intact',
        () async {
      var playGen = 1;
      var currentTrack = 'gmr_d';
      var sourceTracks = ['gmr_c', 'gmr_d'];
      var lastBookSourceIndex = 0;

      Future<bool> buildSingleTrack(String track, int gen) async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (gen != playGen || track != currentTrack) {
          return false;
        }
        sourceTracks = [track];
        lastBookSourceIndex = -1;
        return true;
      }

      final staleBuild = buildSingleTrack('gmr_d', 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      playGen = 2;
      currentTrack = 'gmr_c';
      sourceTracks = ['gmr_c', 'gmr_d'];
      lastBookSourceIndex = 0;

      expect(await staleBuild, isFalse);
      expect(sourceTracks, ['gmr_c', 'gmr_d']);
      expect(lastBookSourceIndex, 0);
    });
  });
}
