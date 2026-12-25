import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:clai/player/loading_watchdog.dart';
import 'package:clai/player/session_coherence.dart';
import 'package:clai/services/direct_stream_service.dart';

/// Ronde Bedah Koherensi Sesi: tes pengunci Paket A–D.
/// Unit logika murni untuk watchdog; kontrak sumber untuk
/// pengawatan handler (pola ronde sebelumnya).
void main() {
  final t0 = DateTime(2026, 12, 4, 12, 0, 0);

  group('A1 — koherensi tidak menghukum pemulihan/crossfade', () {
    CoherenceFault feed(SessionCoherenceWatchdog w, int s,
            {bool recovery = false, bool xf = false, bool other = false}) =>
        w.feed(
          intentPlaying: true,
          hasSource: true,
          processingIdle: true,
          positionMs: 42000,
          now: t0.add(Duration(seconds: s)),
          recoveryInProgress: recovery,
          xfBusy: xf,
          otherPlayerSounding: other,
        );

    test('recoveryInProgress 60 dtk idle beku → none; sesudah sinyal '
        'mati episode mulai dari nol', () {
      final w = SessionCoherenceWatchdog();
      for (var s = 0; s <= 60; s += 10) {
        expect(feed(w, s, recovery: true), CoherenceFault.none,
            reason: 'detik $s');
      }
      // Sinyal mati di 61: episode BARU mulai — belum boleh tembak.
      expect(feed(w, 61), CoherenceFault.none);
      expect(feed(w, 70), CoherenceFault.none);
      expect(feed(w, 72), CoherenceFault.stuckIdle);
    });

    test('xfBusy dan otherPlayerSounding juga menangguhkan', () {
      final w = SessionCoherenceWatchdog();
      expect(feed(w, 0, xf: true), CoherenceFault.none);
      expect(feed(w, 30, xf: true), CoherenceFault.none);
      expect(feed(w, 60, other: true), CoherenceFault.none);
      expect(feed(w, 90, other: true), CoherenceFault.none);
    });
  });

  group('B4 — pengawas beku-jeda (frozenPaused)', () {
    CoherenceFault feed(SessionCoherenceWatchdog w, int s,
            {bool intentActive = true,
            bool loading = false,
            int pos = 7000}) =>
        w.feed(
          intentPlaying: false,
          hasSource: true,
          processingIdle: !loading,
          positionMs: pos,
          now: t0.add(Duration(seconds: s)),
          playIntentActive: intentActive,
          processingLoadingOrBuffering: loading,
        );

    test('niat aktif + beku 16 dtk → frozenPaused tepat sekali', () {
      final w = SessionCoherenceWatchdog();
      expect(feed(w, 0), CoherenceFault.none);
      expect(feed(w, 15), CoherenceFault.none);
      expect(feed(w, 16), CoherenceFault.frozenPaused);
      expect(feed(w, 17), CoherenceFault.none);
      expect(feed(w, 120), CoherenceFault.none);
    });

    test('niat mati → none walau 360 dtk', () {
      final w = SessionCoherenceWatchdog();
      for (var s = 0; s <= 360; s += 30) {
        expect(feed(w, s, intentActive: false), CoherenceFault.none,
            reason: 'detik $s');
      }
    });

    test('loading/buffering → none walau 360 dtk', () {
      final w = SessionCoherenceWatchdog();
      for (var s = 0; s <= 360; s += 30) {
        expect(feed(w, s, loading: true), CoherenceFault.none,
            reason: 'detik $s');
      }
    });

    test('posisi maju mereset episode beku', () {
      final w = SessionCoherenceWatchdog();
      expect(feed(w, 0), CoherenceFault.none);
      expect(feed(w, 14), CoherenceFault.none);
      expect(feed(w, 15, pos: 8000), CoherenceFault.none);
      expect(feed(w, 30, pos: 8000), CoherenceFault.none);
      expect(feed(w, 31, pos: 8000), CoherenceFault.frozenPaused);
    });
  });

  group('C2 — LoadingWatchdog fail-fast networkSuspect', () {
    LoadingStage feed(LoadingWatchdog w, int s, {bool suspect = false}) =>
        w.feed(
          intentToPlay: true,
          loadingOrBuffering: true,
          positionMs: 0,
          bufferedPositionMs: 0,
          now: t0.add(Duration(seconds: s)),
          networkSuspect: suspect,
        );

    test('suspect → fire ±6 dtk, eskalasi ±6 dtk lagi', () {
      final w = LoadingWatchdog();
      expect(feed(w, 0, suspect: true), LoadingStage.none);
      expect(feed(w, 6, suspect: true), LoadingStage.none);
      expect(feed(w, 7, suspect: true), LoadingStage.fire);
      expect(feed(w, 13, suspect: true), LoadingStage.none);
      expect(feed(w, 14, suspect: true), LoadingStage.escalated);
    });

    test('tidak suspect → tetap 25 dtk', () {
      final w = LoadingWatchdog();
      expect(feed(w, 0), LoadingStage.none);
      expect(feed(w, 7), LoadingStage.none);
      expect(feed(w, 24), LoadingStage.none);
      expect(feed(w, 26), LoadingStage.fire);
    });

    test('suspect tiba di tengah episode → episode memendek', () {
      final w = LoadingWatchdog();
      expect(feed(w, 0), LoadingStage.none);
      expect(feed(w, 20), LoadingStage.none);
      expect(feed(w, 21, suspect: true), LoadingStage.fire);
    });
  });

  group('Niat — umpan loading digerakkan niat-putar (8114)', () {
    LoadingStage feedN(LoadingWatchdog w, int s,
            {bool intent = true,
            bool suspect = false,
            int pos = 0,
            int buf = 0}) =>
        w.feed(
          intentToPlay: intent,
          loadingOrBuffering: true,
          positionMs: pos,
          bufferedPositionMs: buf,
          now: t0.add(Duration(seconds: s)),
          networkSuspect: suspect,
        );

    test('intent mati + loading 30 dtk → tidak pernah fire', () {
      final w = LoadingWatchdog();
      expect(feedN(w, 0, intent: false, suspect: true),
          LoadingStage.none);
      expect(feedN(w, 10, intent: false, suspect: true),
          LoadingStage.none);
      expect(feedN(w, 20, intent: false, suspect: true),
          LoadingStage.none);
      expect(feedN(w, 31, intent: false, suspect: true),
          LoadingStage.none);
    });

    test('intent hidup + suspect → fire >6 dtk, eskalasi +6 dtk',
        () {
      final w = LoadingWatchdog();
      expect(feedN(w, 0, suspect: true), LoadingStage.none);
      expect(feedN(w, 6, suspect: true), LoadingStage.none);
      expect(feedN(w, 7, suspect: true), LoadingStage.fire);
      expect(feedN(w, 13, suspect: true), LoadingStage.none);
      expect(feedN(w, 14, suspect: true), LoadingStage.escalated);
    });

    test('intent hidup + non-suspect → fire >25 dtk', () {
      final w = LoadingWatchdog();
      expect(feedN(w, 0), LoadingStage.none);
      expect(feedN(w, 7), LoadingStage.none);
      expect(feedN(w, 24), LoadingStage.none);
      expect(feedN(w, 26), LoadingStage.fire);
    });

    test('intent mati di tengah episode → reset; lahir lagi → '
        'episode baru', () {
      final w = LoadingWatchdog();
      expect(feedN(w, 0, suspect: true), LoadingStage.none);
      expect(feedN(w, 5, suspect: true), LoadingStage.none);
      expect(feedN(w, 6, intent: false, suspect: true),
          LoadingStage.none);
      expect(feedN(w, 7, suspect: true), LoadingStage.none);
      // Jangkar episode = sampel tak-berubah terakhir (s=6, sampel
      // non-niat) — semantik kelas yang terkunci sejak Ronde 8092
      // (lihat ronde_8092_lompat_test.dart: ambang diukur dari
      // sampel jeda terakhir). Koreksi koordinator atas aritmetika
      // brief: fire jatuh di s=13 (13-6=7 > 6), bukan s=14.
      expect(feedN(w, 12, suspect: true), LoadingStage.none);
      expect(feedN(w, 13, suspect: true), LoadingStage.fire);
    });

    test('kemajuan sesudah fire membatalkan eskalasi', () {
      final w = LoadingWatchdog();
      expect(feedN(w, 0, suspect: true), LoadingStage.none);
      expect(feedN(w, 7, suspect: true), LoadingStage.fire);
      expect(feedN(w, 8, suspect: true, pos: 100), LoadingStage.none);
      expect(feedN(w, 14, suspect: true, pos: 100),
          LoadingStage.none);
    });
  });

  group('Kontrak sumber — pengawatan handler', () {
    final src = File('lib/player/audio_handler.dart').readAsStringSync();
    final localSrc = File('lib/ui/local_screen.dart').readAsStringSync();
    final sheetSrc = File('lib/ui/player_sheet.dart').readAsStringSync();

    test('A1: tik koherensi mengumpan tiga sinyal jendela sah', () {
      expect(src, contains('recoveryInProgress: _recoveryOrPendingOwnsCurrentGen'));
      expect(src, contains('xfBusy: _xfRamping || _xfInstallBusy'));
      expect(src, contains('otherPlayerSounding: _idlePlayer.playing'));
      expect(
        src,
        contains(
          'bool get _recoveryOwnsCurrentGen =>\n'
          '      _recovering && isCurrentGenOwner(_activeRecoveryGen, _playGen);',
        ),
      );
      expect(
        src,
        contains(
          'bool get _recoveryOrPendingOwnsCurrentGen =>\n'
          '      _recoveryOwnsCurrentGen ||\n'
          '      (_recoveryPending && isCurrentGenOwner(_recoveryPendingGen, _playGen));',
        ),
      );
      expect(src, contains('int? _advanceRecoveryGeneration(int? expectedGen)'));
      expect(
        src,
        contains('_recoveryPendingGen != null && _recoveryPendingGen != _playGen'),
      );
    });

    test('A2: galat susulan berkunci + gugur tercatat', () {
      expect(src, contains('_recoveryPendingKey'));
      expect(src, contains("'galat-susulan-gugur'"));
      expect(src, contains('_recoverySuccessKey'));
    });

    test('A3/A4: penjaga komit ramp + tukar', () {
      expect(src, contains("'crossfade-komit-dibatalkan'"));
      expect(src, contains('_xfRampIncomingKey'));
      expect(src, contains('_xfRampGen'));
    });

    test('B1a: local_screen resolusi kunci, bukan indexOf objek', () {
      expect(localSrc, contains('indexWhere((x) => x.key == t.key)'));
      expect(localSrc, isNot(contains('tracks.indexOf(t)')));
    });

    test('B1b: playTracks menolak indeks negatif + resolusi offline', () {
      expect(src, contains("'playtracks-indeks-tidak-sah'"));
      expect(src, contains('l10n.noticeTrackNotFound'));
      expect(src, contains('playable.indexWhere((t) => t.key == chosenKey)'));
    });

    test('B2: _xfPlayCurrent menyematkan pemain/generasi + finally', () {
      expect(src, contains('final player = _activePlayer;'));
      expect(src, contains('final pinnedGen = _playGen;'));
      expect(src, contains('} finally {'));
      // _sourceBuiltThisProcess TIDAK lagi disetel sebelum setAudioSource
      // di dalam attempt _xfPlayCurrent.
      final xfStart = src.indexOf('Future<void> _xfPlayCurrent(');
      final xfEnd = src.indexOf('void _xfTick()', xfStart);
      final body = src.substring(xfStart, xfEnd);
      final flagIdx = body.indexOf('_sourceBuiltThisProcess = true;');
      final setIdx = body.indexOf('player.setAudioSource(');
      expect(setIdx, greaterThan(0));
      expect(flagIdx, greaterThan(setIdx));
    });

    test('B3: pause() membatalkan ramp sebelum menjeda', () {
      final start = src.indexOf('Future<void> pause() async');
      final end = src.indexOf('fadeOutAndPause', start);
      final body = src.substring(start, end);
      expect(body, contains('if (_xfRamping) _xfCancelPreload();'));
    });

    test('B5: setiap penetapan sebab jeda mematikan niat putar', () {
      final lines = src.split('\n');
      var checked = 0;
      for (var i = 0; i < lines.length; i++) {
        final m = RegExp(r'^(\s*)_lastPauseCause = PauseCause\.(\w+);')
            .firstMatch(lines[i]);
        if (m == null) continue;
        if (m.group(2) == 'none') continue; // di _notePlayIntent
        checked++;
        expect(lines[i + 1], contains('_playIntentActive = false;'),
            reason: 'baris ${i + 1}');
      }
      expect(
        checked,
        8, // system/user, autoStop x2, potong-run x1, probation x2, akhir-antrean-potongan x1 (F3)
      );
      expect(src, contains('_playIntentActive = true;'));
      final stopStart = src.indexOf(
        'Future<void> _stopAfterDoorCutRun(String jalur) async {',
      );
      final recoveryStart =
          src.indexOf('Future<void> _recoverFromPlayerError(Object e) async');
      expect(stopStart, greaterThanOrEqualTo(0));
      expect(recoveryStart, greaterThan(stopStart));
      final stopAfterCuts = src.substring(stopStart, recoveryStart);
      expect(stopAfterCuts, contains('_lastPauseCause = PauseCause.autoStop;'));
      expect(stopAfterCuts, contains('_playIntentActive = false;'));
      for (final doorStart in [
        src.indexOf('if (isDoorCut)', recoveryStart),
        src.lastIndexOf('if (isDoorCut)'),
      ]) {
        final branchEnd = src.indexOf('} else {', doorStart);
        final probation = src.substring(doorStart, branchEnd);
        expect(probation, contains('if (probationAttempt)'));
        expect(probation, contains('_lastPauseCause = PauseCause.autoStop;'));
        expect(probation, contains('_playIntentActive = false;'));
      }
    });

    test('C1: cap jaringan di pembungkus + onRungFailed', () {
      expect(src, contains('void _noteDirectRejected(Track track)'));
      expect('_noteDirectRejected('.allMatches(src).length,
          greaterThanOrEqualTo(6));
      // Ronde Fase Tangga (8116, T3): cap kini distempel lewat corong
      // _noteNetworkCap di situs yang sama (pembungkus + onRungFailed);
      // penugasan langsungnya dikunci tepat 2 oleh tes grup Tangga #5.
      expect('_noteNetworkCap();'.allMatches(src).length,
          greaterThanOrEqualTo(4));
    });

    test('C2/C4: getter networkSuspect + slot status player_sheet', () {
      expect(src, contains('bool get networkSuspect'));
      expect(sheetSrc, contains('handler.networkSuspect'));
      expect(sheetSrc, contains('playerNetworkTrouble'));
    });

    test('C3: umpan loading ditangguhkan selama kepemilikan pemulihan aktif', () {
      expect(src, contains('if (_recoveryOwnsCurrentGen) _loadingWatchdog.reset();'));
    });

    test('D: status-pemain dari stream terbitan, bukan playerStateStream',
        () {
      final psStart = src.indexOf('p.playerStateStream.listen');
      final psEnd = src.indexOf('});', psStart);
      expect(src.substring(psStart, psEnd), isNot(contains('status-pemain')));
      final pubStart = src.indexOf('playbackState.listen');
      expect(pubStart, greaterThan(0));
      final pubSeg = src.substring(pubStart, pubStart + 700);
      expect(pubSeg, contains("'status-pemain'"));
      expect(pubSeg, contains('kunci='));
    });

    test('Niat-putar 8114: umpan loading digerakkan niat + getter '
        'loadInFlight + slot sheet', () {
      expect(src,
          contains('intentToPlay: p.playing || _playIntentActive'));
      expect(src, contains('bool get loadInFlight'));
      expect(sheetSrc, contains('handler.loadInFlight'));
    });
  });

  group('Pemulihan — vonis suspect dihormati, cap saat sinyal, string tampil (8115)', () {
    final handlerSrc = File('lib/player/audio_handler.dart').readAsStringSync();
    final serviceSrc =
        File('lib/services/direct_stream_service.dart').readAsStringSync();
    final bootstrapSrc = File('lib/bootstrap.dart').readAsStringSync();
    final sheetSrc = File('lib/ui/player_sheet.dart').readAsStringSync();

    test('sebab jaringan membuktikan jaringan', () {
      for (final cause in const [
        DirectFailCause.context,
        DirectFailCause.resolution,
        DirectFailCause.rejected,
        DirectFailCause.timeout,
        DirectFailCause.unknown,
      ]) {
        expect(directCauseProvesNetwork(cause), isTrue, reason: cause.name);
      }
    });

    test('noFormat, gerbang, dan sebab WebView lokal tidak membuktikan jaringan', () {
      for (final cause in const [
        DirectFailCause.noFormat,
        DirectFailCause.disabled,
        DirectFailCause.demoted,
        DirectFailCause.excluded,
        DirectFailCause.engine,
        DirectFailCause.session,
        DirectFailCause.solver,
        DirectFailCause.minter,
      ]) {
        expect(directCauseProvesNetwork(cause), isFalse, reason: cause.name);
      }
    });

    test('layanan memanggil onProvenRejection dari _recordFailure', () {
      expect(serviceSrc, contains('onProvenRejection'));
      expect(serviceSrc, contains('directCauseProvesNetwork(cause)'));
    });

    test('cap disetel dari sinyal resolver', () {
      expect(handlerSrc, contains('void noteNetworkRejection()'));
      expect(bootstrapSrc, contains('onProvenRejection'));
    });

    test('pemulihan menghormati suspect di kedua cabang', () {
      expect(handlerSrc, contains('pemulihan-tanpa-tangga'));
      expect('!suspectHonored'.allMatches(handlerSrc).length,
          greaterThanOrEqualTo(2));
    });

    test('slot status dipersenjatai keadaan suspect-macet', () {
      expect(handlerSrc, contains('bool get loadSuspectStalled'));
      expect(sheetSrc, contains('handler.loadSuspectStalled'));
      expect(sheetSrc, contains('statusExtraLoading'));
      expect(sheetSrc, contains('statusNetworkSuspect'));
      expect(sheetSrc, contains('statusNetworkLabel'));
    });
  });

  group('Tangga — jam upaya, cap senyap, potong pintu (8116)', () {
    final watchdogSrc =
        File('lib/player/loading_watchdog.dart').readAsStringSync();
    final handlerSrc =
        File('lib/player/audio_handler.dart').readAsStringSync();

    test('1. AttemptClock murni: silence & age maju; event reset silence '
        'tetapi bukan age dan pin tetap', () {
      final c = AttemptClock();
      c.start('k1', t0, positionMs: 1200, bufferedPositionMs: 3400);
      expect(c.isActive, isTrue);
      expect(c.silence(t0.add(const Duration(seconds: 4))),
          const Duration(seconds: 4));
      expect(c.age(t0.add(const Duration(seconds: 4))),
          const Duration(seconds: 4));

      c.event(t0.add(const Duration(seconds: 4)));
      expect(c.silence(t0.add(const Duration(seconds: 7))),
          const Duration(seconds: 3));
      expect(c.age(t0.add(const Duration(seconds: 7))),
          const Duration(seconds: 7));
      expect(c.pinnedPositionMs, 1200);
      expect(c.pinnedBufferedMs, 3400);

      c.repin(positionMs: 0, bufferedPositionMs: 500);
      expect(c.pinnedPositionMs, 0);
      expect(c.pinnedBufferedMs, 500);
    });

    test('2. AttemptClock murni: start kunci sama = event saja; '
        'kunci berbeda = mulai baru', () {
      final c = AttemptClock();
      c.start('k1', t0, positionMs: 500, bufferedPositionMs: 1500);
      c.start(
        'k1',
        t0.add(const Duration(seconds: 3)),
        positionMs: 9999,
        bufferedPositionMs: 8888,
      );
      expect(c.startedAt, t0);
      expect(c.lastEventAt, t0.add(const Duration(seconds: 3)));
      expect(c.pinnedPositionMs, 500);
      expect(c.pinnedBufferedMs, 1500);

      final t5 = t0.add(const Duration(seconds: 5));
      c.start('k2', t5, positionMs: 42, bufferedPositionMs: 84);
      expect(c.key, 'k2');
      expect(c.startedAt, t5);
      expect(c.lastEventAt, t5);
      expect(c.pinnedPositionMs, 42);
      expect(c.pinnedBufferedMs, 84);
    });

    test('3. AttemptClock murni: stop membersihkan semua; event pada jam '
        'mati tidak berpengaruh', () {
      final c = AttemptClock();
      c.start('k1', t0, positionMs: 700, bufferedPositionMs: 900);
      c.stop();
      expect(c.isActive, isFalse);
      expect(c.key, isNull);
      expect(c.startedAt, isNull);
      expect(c.lastEventAt, isNull);
      expect(c.pinnedPositionMs, 0);
      expect(c.pinnedBufferedMs, 0);
      expect(c.silence(t0.add(const Duration(seconds: 10))), isNull);
      expect(c.age(t0.add(const Duration(seconds: 10))), isNull);

      c.event(t0.add(const Duration(seconds: 12)));
      expect(c.isActive, isFalse);
      expect(c.lastEventAt, isNull);
      expect(c.silence(t0.add(const Duration(seconds: 15))), isNull);

      c.repin(positionMs: 250, bufferedPositionMs: 400);
      expect(c.pinnedPositionMs, 0);
      expect(c.pinnedBufferedMs, 0);
    });

    test('4. Kontrak sumber jam: class AttemptClock + tepat 3 '
        '_attemptClock.start(', () {
      expect(watchdogSrc, contains('class AttemptClock'));
      expect('_attemptClock.start('.allMatches(handlerSrc).length, 3);
    });

    test('5. Kontrak sumber cap: _noteNetworkCap, _publishSilentCap, '
        'cap-umur-upaya, cap-senyap-gugur, dan tepat 2 penugasan DateTime.now()',
        () {
      expect(handlerSrc, contains('void _noteNetworkCap()'));
      expect(handlerSrc, contains('void _publishSilentCap()'));
      expect(handlerSrc, contains("'cap-umur-upaya'"));
      expect(handlerSrc, contains("'cap-senyap-gugur'"));
      expect(
        '_lastNetworkRejectAt = DateTime.now();'.allMatches(handlerSrc).length,
        2,
      );
    });

    test('6. Kontrak sumber potong pintu: _SuspectDoorCut, 2x log pintu, '
        'tangkap _SuspectDoorCut, dan 2x honorDoor: false', () {
      expect(handlerSrc, contains('class _SuspectDoorCut'));
      expect(
        'tangga-dipotong-di-pintu'.allMatches(handlerSrc).length,
        2,
      );
      final notifyStart = handlerSrc.indexOf('Future<bool> _buildOrNotify(');
      final notifyEnd =
          handlerSrc.indexOf('Future<void> _buildSource(', notifyStart);
      expect(notifyStart, greaterThanOrEqualTo(0));
      expect(notifyEnd, greaterThan(notifyStart));
      final notifyBody = handlerSrc.substring(notifyStart, notifyEnd);
      expect(notifyBody, contains('e is _SuspectDoorCut'));
      expect('honorDoor: false'.allMatches(handlerSrc).length, 2);
    });

    test('7. Kontrak sumber stamp niat: _lastIntentStampAt = DateTime.now(); '
        'di dalam badan _notePlayIntent', () {
      final start = handlerSrc.indexOf('void _notePlayIntent()');
      final end =
          handlerSrc.indexOf('void _resetFailuresOnCommittedKey(', start);
      expect(start, greaterThanOrEqualTo(0));
      expect(end, greaterThan(start));
      final body = handlerSrc.substring(start, end);
      expect(body, contains('_lastIntentStampAt = DateTime.now();'));
    });
  });

  group('Pintu 8117 — penyalaan kembali niat terbantah komit', () {
    final handlerSrc =
        File('lib/player/audio_handler.dart').readAsStringSync();

    String resetWindow() {
      final start = handlerSrc.indexOf('void _resetFailuresOnCommittedKey(');
      expect(start, greaterThanOrEqualTo(0));
      final end =
          start + 1600 <= handlerSrc.length ? start + 1600 : handlerSrc.length;
      return handlerSrc.substring(start, end);
    }

    test('niat dinyalakan di dua titik biasa dan satu percobaan terkunci', () {
      expect('_playIntentActive = true;'.allMatches(handlerSrc).length, 3);
      final noteStart = handlerSrc.indexOf('void _notePlayIntent()');
      final resetStart =
          handlerSrc.indexOf('void _resetFailuresOnCommittedKey(', noteStart);
      expect(noteStart, greaterThanOrEqualTo(0));
      expect(resetStart, greaterThan(noteStart));
      final noteBody = handlerSrc.substring(noteStart, resetStart);
      expect(noteBody, contains('_playIntentActive = true;'));

      final win = resetWindow();
      final commitIdx = win.indexOf('_lastCommittedSourceKey = key;');
      final intentIdx = win.indexOf('_playIntentActive = true;');
      expect(commitIdx, greaterThan(0));
      expect(intentIdx, greaterThan(commitIdx));
      final probationStart = handlerSrc.indexOf(
        'Future<void> _driveAutoStopProbation() async {',
      );
      final probationEnd = handlerSrc.indexOf(
        'void _scheduleRefillRetry()',
        probationStart,
      );
      final probation =
          handlerSrc.substring(probationStart, probationEnd);
      expect(probation, contains('_lastPauseCause != PauseCause.autoStop'));
      expect(probation, contains('_probationAttempts >= 3'));
      expect(
        '_playIntentActive = true;'.allMatches(probation).length,
        1,
        reason: 'satu-satunya titik ketiga berada di pengemudi auto-stop',
      );
    });

    test('gerbang penyalaan kembali: autoStop + kunci trek berjalan', () {
      final win = resetWindow();
      expect(win, contains('_lastPauseCause == PauseCause.autoStop'));
      expect(win, contains('key == engine.current?.key.toString()'));
      final causeIdx = win.indexOf('_lastPauseCause = PauseCause.none;');
      final intentIdx = win.indexOf('_playIntentActive = true;');
      expect(causeIdx, greaterThan(0));
      expect(intentIdx, greaterThan(causeIdx));
      expect(win, contains('niat-dipulihkan-komit'));
    });

    test('stempel niat hanya ditulis _notePlayIntent & pemulihan autoStop B-19',
        () {
      expect(
        '_lastIntentStampAt = DateTime.now();'.allMatches(handlerSrc).length,
        2,
      );
      expect(resetWindow(), contains('_lastIntentStampAt = DateTime.now();'));
    });

    test('kontrak deklarasi menyebut penyalaan kembali', () {
      final start = handlerSrc.indexOf('Ronde Bedah Sesi');
      final end = handlerSrc.indexOf('bool _playIntentActive = false;');
      expect(start, greaterThanOrEqualTo(0));
      expect(end, greaterThan(start));
      final doc = handlerSrc.substring(start, end);
      expect(doc, contains('_resetFailuresOnCommittedKey'));
      expect(doc, contains('niat-dipulihkan-komit'));
    });
  });
}
