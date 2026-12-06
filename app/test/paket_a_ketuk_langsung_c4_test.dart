// Paket A (Ronde C4) — Potong hening tengah tidak menembak pada jalur ketuk langsung.
//
// Akar terbukti (kode handler + kontrak just_audio):
// `playTracks` menetapkan `engine.current = F2` secara sinkron lewat
// `engine.playContext`, sehingga penjaga ganti-kunci `_onIndexChanged`
// (`engine.current?.key != t.key`) melewati pemasangan C4 dan jalur ketuk
// langsung bergantung penuh pada kait ekor `_buildSource`. Di `_buildSource`,
// `if (autoplay) await _player.play();` berada SEBELUM
// `unawaited(_silenceOnTrackStarted(silenceHead))`. Di `just_audio`
// (`AudioPlayer.play()` / `AudioPlayer.java`), `Future` dari `play()` baru
// selesai saat playback dijeda, dihentikan, atau tamat (`STATE_ENDED`) —
// hanya selesai seketika bila pemain sudah berstatus `playing`. Maka ketika
// F2 diketuk dari keadaan JEDA trek lain, `_buildSource` tertahan di
// `await _player.play()` sepanjang durasi F2 (24,2 dtk) dan
// `_silenceOnTrackStarted(F2)` tidak pernah berjalan selama F2 berbunyi.
//
// Karena `ClaiAudioHandler.playTracks` memanggil `setAudioSource`/`play` pada
// platform channel `just_audio` + `AudioSession` (kendala yang sama dicatat
// `putar_pulih_8057_test`, `transisi_8104_test`, `ronde_8103_temuan_1_test`),
// pengujian ini mengunci di dua lapis:
// (1) Kontrak kabel sumber `_buildSource` dan `_onIndexChanged` di
//     `lib/player/audio_handler.dart` (memastikan `_player.play()` tidak
//     di-await di `_buildSource` sehingga `_silenceOnTrackStarted` langsung
//     terpanggil pada jalur ketuk langsung, dan jalur gapless tetap utuh).
// (2) Perilaku runtime `SilenceAnalyzer.effectivePlan` + `SilenceCutEngine`
//     pada potret F2 sesudah jeda trek lain (`middle 10150-13850 ms`).
import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/silence_cut_engine.dart';
import 'package:clai/player/silence_plan.dart';
import 'package:clai/services/silence_analyzer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

  group('Paket A — kontrak kabel sumber _buildSource vs jalur gapless', () {
    final build = bodyBetween(
      'Future<void> _buildSource({',
      'Future<void> _maybeExtendWindow',
    );

    test('_buildSource tidak meng-await _player.play() sebelum pasang C4', () {
      expect(
        build,
        isNot(contains('await _player.play()')),
        reason:
            'AudioPlayer.play() baru selesai saat jeda/tamat; meng-await-nya '
            'menahan _silenceOnTrackStarted sepanjang durasi lagu saat diketuk '
            'dari keadaan jeda',
      );
      expect(build, contains('_player.play()'));
      expect(build, contains('unawaited(_silenceOnTrackStarted(silenceHead));'));
      final playAt = build.indexOf('_player.play()');
      final silenceAt = build.indexOf(
        'unawaited(_silenceOnTrackStarted(silenceHead));',
      );
      expect(playAt, greaterThan(-1));
      expect(silenceAt, greaterThan(playAt));
    });

    test('jalur gapless _onIndexChanged mempertahankan kait C4 tanpa regresi', () {
      final onIdx = bodyBetween(
        'void _onIndexChanged(int sourceIndex)',
        'void _syncEngineTo',
      );
      expect(
        'unawaited(_silenceOnTrackStarted(t));'.allMatches(onIdx).length,
        2,
        reason: 'cabang pulih-riwayat + cabang maju-alami tetap memasang C4',
      );
    });
  });

  group('Paket A — mesin potong F2 menembak 10150-13850 ms sesudah jeda lain', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test(
      'rencana F2 terpasang dari DB dan lintas-masuk 10150-13850 ms menembak',
      () async {
        final dir = await Directory.systemTemp.createTemp('paket_a_c4');
        final db = AppDb();
        await db.openAt('${dir.path}/t.db');
        try {
          const f3 = Track(
            key: TrackKey('local', '1000000299'),
            title: 'c4-f3-tanpa-hening',
            artistNames: 'Fixture',
            duration: Duration(seconds: 30),
            playableRef: '/nonexistent/c4-f3.wav',
          );
          const f2 = Track(
            key: TrackKey('local', '1000000298'),
            title: 'c4-f2-hening-tengah',
            artistNames: 'Fixture',
            duration: Duration(seconds: 24),
            playableRef: '/nonexistent/c4-f2.wav',
          );

          // Fixture F2 identik dengan bangku Butir 2: hening 10,0-14,0 dtk
          // pada trek 24 dtk → 1 daerah middle 10150-13850 ms.
          final f2Windows = List<double>.filled(240, -25);
          for (var i = 100; i < 140; i++) {
            f2Windows[i] = -90;
          }
          await db.saveTrackSilence(
            f2.key,
            durationMs: 24000,
            windows: encodeWindowsDb(f2Windows),
            fileSize: 0,
            fileMtime: 0,
          );

          final engine = SilenceCutEngine();
          // Keadaan awal: F3 dijeda di 14.795 ms.
          engine.install(f3, const [], 'kosong');
          engine.syncPosition(14795);

          // Ketuk langsung F2: _silenceOnTrackStarted memuat effectivePlan
          // lalu memasang F2 ke SilenceCutEngine.
          final analyzer = SilenceAnalyzer(db);
          final res = await analyzer.effectivePlan(
            f2,
            f2.playableRef,
            SilenceSensitivity.medium,
          );
          expect(res.analysisState, 'ada');
          expect(res.plan.source, 'otomatis');
          expect(res.plan.regions, [
            const SilenceRegion(
              startMs: 10150,
              endMs: 13850,
              kind: SilenceKind.middle,
            ),
          ]);

          engine.install(f2, res.plan.regions, res.plan.source);
          expect(engine.active, isTrue);

          SilenceRegion? fired;
          for (var pos = 0; pos <= 14000; pos += 200) {
            final hit = engine.feed(pos);
            if (hit != null) {
              fired = hit;
              break;
            }
          }
          expect(
            fired,
            const SilenceRegion(
              startMs: 10150,
              endMs: 13850,
              kind: SilenceKind.middle,
            ),
          );
        } finally {
          await db.close();
          if (await dir.exists()) await dir.delete(recursive: true);
        }
      },
    );
  });
}
