import 'dart:io';

import 'package:clai/domain/models.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/ytmusic/direct_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// Ronde 8059 — cadangan tangga untuk Crossfade (keputusan pemilik
/// 2026-11-13 11:27; perubahan semantik ).
///
/// Akar terbukti 2026-11-11: saat resolusi DIRECT segar BERHASIL tetapi
/// ambil byte pemain ditolak 403 (badai jendela), mode Crossfade senyap
/// total — _xfPlayCurrent/_xfPreload memasang sumber dari SATU anak
/// tangga tanpa cadangan tingkat pemain, sedang Gapless bertahan lewat
/// tangga + proxy + muxed-nya.
///
/// Perbaikan yang dikunci di sini:
/// (1) galat sumber tingkat pemain pada trek masuk Crossfade → tangga
///     dinaiki (komposisi childFor ketat + run yang sama persis dengan
///     yang dipakai _xfPlayCurrent/_xfPreload) dan trek tetap bunyi
///     dari anak cadangan;
/// (2) niat yang tergantikan di tengah panjat → kelas BATAL
///     (DirectSuperseded / cek kehendak) menghentikan panjat seketika:
///     tidak ada anak lain yang dicoba, trek lama tidak terpasang;
/// (3) jalur sehat tidak berubah: satu percobaan di anak adaptif,
///     resolver muxed tidak tersentuh.
///
/// Handler konkret tidak bisa dibangun di unit test (konstruktornya
/// menyentuh kanal platform — kendala yang sama dicatat suite 8054/
/// 8055/8057), jadi paruh perilaku diuji pada JAHITAN tangga yang
/// dipakai handler, dan paruh kabel diverifikasi pada sumber handler
/// dengan pola sapuan yang sama seperti putar_pulih_8057_test.
class _Abort implements Exception {
  const _Abort();
}

void main() {
  const track = Track(
      key: TrackKey('ytmusic', 'x'),
      title: 'Uji',
      artistNames: 'A',
      playableRef: 'x');
  StreamInfo info(String url) => StreamInfo(
      url: url,
      mimeType: 'audio/webm',
      expiresAt: DateTime.now().add(const Duration(hours: 1)));

  LoadLadder ladder({
    Future<StreamInfo> Function(Track, {bool Function()? stillWanted})?
        adaptive,
    Future<StreamInfo?> Function(Track)? muxed,
  }) =>
      LoadLadder(
        resolveAdaptive: adaptive ??
            (t, {stillWanted}) async => info('https://contoh/adaptif'),
        resolveMuxed: muxed ?? (t) async => info('https://contoh/muxed'),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: (t) => false,
      );

  group('komposisi panjat crossfade (childFor ketat + run)', () {
    test(
        '(1) sumber langsung ditolak pemain (403) → cadangan muxed terpasang, trek bunyi',
        () async {
      final l = ladder();
      final installed = <AudioSource>[];
      // Pemain tiruan: menolak sumber langsung di tingkat pemain
      // (resolusi sukses, ambil byte 403 — pola badai 2026-11-11),
      // menerima anak muxed.
      // Ronde 8099: sumber langsung yang dicoba pertama kini anak
      // PROXY — penolakannya di tingkat pemain berarti utama ditolak
      // sesudah coba-ulang internal DAN cadangan di dalam sumber
      // ikut tak tersaji; dimodelkan sebagai penolakan pasang
      // sumbernya, lalu anak URI adaptif ditolak seperti sebelumnya.
      Future<void> install(AudioSource child) async {
        if (child is ResolvingAudioSource) {
          throw StateError('PlayerException (403) source error');
        }
        if (child is UriAudioSource &&
            child.uri.toString() == 'https://contoh/adaptif') {
          throw StateError('PlayerException (403) source error');
        }
        installed.add(child);
      }

      final winner = await l.run(
        attempt: (rung) async {
          final child = await l.childFor(track, rung, strict: true);
          await install(child);
        },
        isAbortError: (e) => e is _Abort || e is DirectSuperseded,
      );
      expect(winner, LoadLadder.rungMuxedUri);
      expect(installed, hasLength(1));
      expect((installed.single as UriAudioSource).uri.toString(),
          'https://contoh/muxed');
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy,
          reason: 'kemenangan muxed tidak boleh lengket lintas trek');
    });

    test(
        '(1b) anak proxy — kini percobaan pertama — terpasang saat '
        'pemain menolak anak URI', () async {
      // Ronde 8099: peran anak proxy berbalik dari penyelamat terakhir
      // menjadi percobaan pertama; yang dikunci tetap sama: sebuah
      // ResolvingAudioSource yang terpasang & menang saat anak URI
      // tidak bisa dipakai (muxed tak tersedia, URI ditolak pemain).
      final l = ladder(muxed: (t) async => null); // muxed tak tersedia
      final installed = <AudioSource>[];
      Future<void> install(AudioSource child) async {
        if (child is UriAudioSource) {
          throw StateError('PlayerException (403) source error');
        }
        installed.add(child);
      }

      final winner = await l.run(
        attempt: (rung) async {
          final child = await l.childFor(track, rung, strict: true);
          await install(child);
        },
        isAbortError: (e) => e is _Abort || e is DirectSuperseded,
      );
      expect(winner, LoadLadder.rungAdaptiveProxy);
      expect(installed.single, isA<ResolvingAudioSource>());
    });

    test(
        '(2) niat tergantikan sebelum resolusi jalan → DirectSuperseded menghentikan panjat',
        () async {
      var wanted = false;
      var muxedCalls = 0;
      final l = ladder(
        // Resolver DIRECT nyata membuang pekerjaan yang sudah
        // dikalahkan dari antrean resolusi (Ronde 8054).
        adaptive: (t, {stillWanted}) async {
          if (stillWanted != null && !stillWanted()) {
            throw const DirectSuperseded();
          }
          return info('https://contoh/adaptif');
        },
        muxed: (t) async {
          muxedCalls++;
          return info('https://contoh/muxed');
        },
      );
      // Ronde 8099 (pementasan dua fase): resolusi adaptif yang
      // melempar DirectSuperseded kini tinggal di anak adaptif URI —
      // anak proxy yang dicoba pertama tidak me-resolusi saat bangun.
      // Fase 1 (niat berlaku): anak proxy dibuat gugur saat muat,
      // adaptif URI menang → lengket di adaptif URI. Fase 2 (niat
      // sudah tergantikan SEBELUM resolusi jalan): run mulai dari
      // adaptif URI dan DirectSuperseded menghentikan panjat —
      // seluruh asersi asli uji ini dipertahankan pada fase 2.
      wanted = true;
      await l.run(
        attempt: (rung) async {
          if (rung == LoadLadder.rungAdaptiveProxy) {
            throw StateError('anak proxy gugur saat muat');
          }
          await l.childFor(track, rung,
              strict: true, stillWanted: () => wanted);
        },
        isAbortError: (e) => e is _Abort || e is DirectSuperseded,
      );
      expect(l.stickyRung, LoadLadder.rungAdaptiveUri);

      wanted = false;
      var rungFailedCalls = 0;
      await expectLater(
        l.run(
          attempt: (rung) async {
            await l.childFor(track, rung,
                strict: true, stillWanted: () => wanted);
          },
          isAbortError: (e) => e is _Abort || e is DirectSuperseded,
          onRungFailed: (rung, e, st) => rungFailedCalls++,
        ),
        throwsA(isA<DirectSuperseded>()),
      );
      expect(muxedCalls, 0, reason: 'anak berikutnya tidak boleh dicoba');
      expect(rungFailedCalls, 0,
          reason: 'kelas BATAL bukan kegagalan anak tangga');
      expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    });

    test(
        '(2b) niat tergantikan DI TENGAH panjat (sesudah anak pertama gugur) → panjat berhenti, tak ada yang terpasang',
        () async {
      var wanted = true;
      final tried = <int>[];
      final l = ladder();
      await expectLater(
        l.run(
          attempt: (rung) async {
            tried.add(rung);
            await l.childFor(track, rung, strict: true);
            // Pemasangan anak pertama ditolak pemain DAN pada saat yang
            // sama niat pengguna sudah berpindah (ketukan lebih baru).
            // Ronde 8099: anak pertama kini anak proxy; anak kedua
            // (adaptif URI) mencapai titik komit dan panjat berhenti.
            if (rung == LoadLadder.rungAdaptiveProxy) {
              wanted = false;
              throw StateError('PlayerException (403) source error');
            }
            if (!wanted) throw const _Abort(); // titik komit _xfPlayCurrent
            // (trek lama tidak boleh terpasang)
          },
          isAbortError: (e) => e is _Abort || e is DirectSuperseded,
        ),
        throwsA(isA<_Abort>()),
      );
      expect(tried, [LoadLadder.rungAdaptiveProxy, LoadLadder.rungAdaptiveUri],
          reason: 'panjat berhenti tepat di titik komit anak kedua');
    });

    test(
        '(3) jalur sehat: satu percobaan (anak proxy), muxed tak '
        'tersentuh, lengket diam', () async {
      // Ronde 8099: jalur sehat kini memasang anak PROXY pada
      // percobaan pertama (itulah promosinya); resolusi adaptifnya
      // malas sehingga resolver muxed tetap tak tersentuh.
      var muxedCalls = 0;
      final l = ladder(muxed: (t) async {
        muxedCalls++;
        return info('https://contoh/muxed');
      });
      final tried = <int>[];
      final installed = <AudioSource>[];
      final winner = await l.run(
        attempt: (rung) async {
          tried.add(rung);
          final child = await l.childFor(track, rung, strict: true);
          installed.add(child);
        },
        isAbortError: (e) => e is _Abort || e is DirectSuperseded,
      );
      expect(winner, LoadLadder.rungAdaptiveProxy);
      expect(tried, [LoadLadder.rungAdaptiveProxy]);
      expect(muxedCalls, 0);
      expect(installed.single, isA<ResolvingAudioSource>());
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
    });
  });

  group('kabel sumber handler (sapuan)', () {
    final src = File('lib/player/audio_handler.dart').readAsStringSync();

    String bodyBetween(String startMarker, String endMarker) {
      final start = src.indexOf(startMarker);
      if (start < 0) throw StateError('$startMarker tidak ditemukan');
      final end = src.indexOf(endMarker, start);
      if (end <= start) {
        throw StateError('$endMarker tidak ditemukan sesudah $startMarker');
      }
      return src.substring(start, end);
    }

    test('_xfPlayCurrent menaiki tangga dengan penjaga generasi penuh', () {
      final body = bodyBetween(
          'Future<void> _xfPlayCurrent(', '/// Satu detak monitor');
      expect(body, contains('_ladder.run('));
      expect(body, contains('isAbortError: isLadderAbortError'));
      expect(body, contains("'crossfade-tangga-gagal'"));
      expect(body, contains('on DirectSuperseded'));
      expect(body, contains('on _Superseded'));
      // Penjaga pasca-pasang 8054 tetap utuh sesudah panjat.
      expect(body,
          contains('if (superseded()) return; // ketukan lebih baru tiba saat memasang'));
      // Ronde C4 Paket C Butir 2 (menggantikan kunci lama
      // 'await _activePlayer.play();'): string lama itu mengunci
      // perilaku yang TERBUKTI cacat di bangku 8108 Butir 9a —
      // Future play() just_audio dari keadaan belum berputar baru
      // selesai saat jeda/berhenti/tamat, jadi kait potong hening
      // di ekor _xfPlayCurrent tertahan sepanjang trek pada ketuk
      // langsung crossfade (F1b utuh 37.210 ms). Kontrak yang sah
      // kini: play() dipanggil TANPA await (pola Paket A) dengan
      // galat dicatat 'putar-gagal', dan kait potong hening berdiri
      // SESUDAH pemanggilan itu di ekor fungsi yang sama.
      expect(body, isNot(contains('await _activePlayer.play();')),
          reason: 'meng-await play() menahan kait potong hening '
              'sepanjang trek (bangku 8108 Butir 9a)');
      expect(body, contains('_activePlayer.play()'));
      expect(body, contains("'putar-gagal'"));
      final playAt = body.indexOf('_activePlayer.play()');
      final silenceAt =
          body.indexOf('unawaited(_silenceOnTrackStarted(t));');
      expect(silenceAt, greaterThan(playAt),
          reason: 'kait potong hening tetap di ekor, sesudah play() '
              'dipanggil — kini tanpa tertahan await');
    });

    test('_xfPreload menaiki tangga & menandai degradasi dari anak pemenang',
        () {
      final body =
          bodyBetween('Future<void> _xfPreload(', 'void _xfStartRamp()');
      expect(body, contains('_ladder.run('));
      expect(body, contains('_xfPreloadDegraded ='));
      // Ronde 8093: penanda degradasi kini mengecualikan kemenangan masa
      // percobaan tangga — preload yang memulihkan pemenang lengket ke
      // anak adaptif menang di anak TERBAIK, bukan terdegradasi.
      expect(
          body,
          contains(
              'wonRung != firstRung && !_ladder.lastRunRecoveredToAdaptive'),
          reason: 'kemenangan masa percobaan bukan degradasi');
      expect(body, contains("'crossfade-preload-degradasi'"));
      expect(body, contains('on _Superseded'),
          reason: 'kepala basi di tengah panjat bukan kegagalan preload');
    });

    test('ramp tidak pernah dimulai untuk preload terdegradasi', () {
      final tick = bodyBetween('void _xfTick() {', 'Future<void> _xfPreload(');
      expect(tick, contains('if (remaining.inMilliseconds <= rampMs && !_xfPreloadDegraded)'));
      final ramp =
          bodyBetween('void _xfStartRamp() {', 'Future<void> _xfFinishRamp()');
      expect(ramp, contains('_xfPreloadDegraded'));
    });

    test('_onPlayerError: galat bukan-sumber tidak memicu pemulihan', () {
      final body = bodyBetween(
          'Future<void> _onPlayerError(', 'Future<void> onTaskRemoved');
      final idxInterruption =
          body.indexOf('if (_stopped || isInterruptionError(e)) return;');
      final idxCauseInterruption =
          body.indexOf('if (isInterruptionError(attr?.cause ?? e)) return;');
      final idxXf = body.indexOf('if (_xfMode) {');
      expect(idxInterruption, greaterThanOrEqualTo(0));
      expect(idxCauseInterruption, greaterThan(idxInterruption));
      expect(idxXf, greaterThan(idxCauseInterruption),
          reason: 'saringan interupsi mendahului semua cabang pemulihan');
      // Coba-ulang crossfade tetap lewat _xfPlayCurrent (yang kini
      // menaiki tangga di dalamnya; sejak 8116 dengan honorDoor: false
      // — bangun pemulihan tidak dipotong di pintu tangga). Sejak
      // amendemen pintu (F1) coba-ulang ini dibungkus tenggat
      // langkah pemulihan (.timeout(stepDeadline)) — pengawasan
      // langkah milik pemulihan; target panggil dan semantik
      // honorDoor: false tidak berubah.
      expect(
        body,
        matches(
          RegExp(
            r'await _xfPlayCurrent\(\s*cur,\s*honorDoor:\s*false,\s*'
            r'autoplay:\s*resumePlayback,?\s*\)\.timeout\(stepDeadline\);',
          ),
        ),
      );
    });
  });
}
