import 'package:clai/domain/models.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:flutter_test/flutter_test.dart';

/// Ronde 8093 — tangga pemenang lengket (dossier REPRO 23 Nov 2026 §4):
/// sesudah SATU kegagalan anak adaptif, pemenang lengket pindah ke muxed
/// dan TIDAK pernah kembali — jalan pulih lama (`onRecovered` service)
/// mensyaratkan direct-ok untuk trek korban persis, yang mustahil terjadi
/// selama tak ada pemuatan melewati anak adaptif. Tes ini mengunci
/// perbaikan masa-percobaan (probe): tangga HARUS mencoba anak adaptif
/// lagi di dalam sesi yang sama, dengan backoff hitungan kemenangan,
/// tanpa menghajar sumber yang sungguh mati.
///
/// Ronde 8099 (penyesuaian semantik SAH, rancangan §2): "anak adaptif"
/// untuk pembukuan masa percobaan kini adalah anak PROXY adaptif
/// (rungAdaptiveProxy) — percobaan adaptif pertama & target pulih.
/// Skenario "adaptif mati" di berkas ini karenanya dimodelkan sebagai
/// KEDUA angkutan adaptif gugur (proxy + URI): demosi ke muxed memang
/// baru terjadi bila keduanya gugur di bawah urutan baru. Ambang &
/// jadwal backoff yang dikunci TIDAK berubah (5/10/20/40).
void main() {
  StreamInfo info(String url) => StreamInfo(
      url: url,
      mimeType: 'audio/webm',
      expiresAt: DateTime.now().add(const Duration(hours: 1)));

  LoadLadder ladder() => LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async => info('https://contoh/adaptif'),
        resolveMuxed: (t) async => info('https://contoh/muxed'),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: (t) => false,
      );

  // Kemenangan muxed tidak lengket lintas trek; pembukuan masa percobaan
  // 5/10/20/40 berjalan antara anak audio-only sekunder (URI) dan utama (proxy).
  bool demotedAudioRung(int rung) => rung == LoadLadder.rungAdaptiveProxy;

  test(
      'REPRO kebuntuan: sesudah demosi ke anak audio sekunder, anak utama '
      'dicoba lagi dalam sesi yang sama dan tangga pulih penuh', () async {
    final l = ladder();
    var primaryDown = true;
    final attempted = <int>[];
    Future<int> load() => l.run(attempt: (rung) async {
          attempted.add(rung);
          if (demotedAudioRung(rung) && primaryDown) {
            throw StateError('403 jendela');
          }
        });

    // Pemuatan pertama: proxy gugur (403), adaptif URI menang → demosi.
    expect(await load(), LoadLadder.rungAdaptiveUri);
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);

    // Anak utama sudah sehat lagi.
    primaryDown = false;
    attempted.clear();

    // Masa percobaan mencoba lagi anak proxy utama dan memulihkan tangga.
    for (var i = 0; i < 30; i++) {
      await load();
    }
    expect(attempted, contains(LoadLadder.rungAdaptiveProxy),
        reason: 'anak adaptif utama tidak pernah dicoba lagi sesudah '
            'demosi — kebuntuan tangga lengket masih hidup');
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy,
        reason: 'tangga tidak pulih ke adaptif utama di dalam sesi yang sama');
  });

  test(
      'anti-thrash: anak utama sungguh mati → percobaan ulang terbatas '
      '(jadwal backoff), pemuatan tetap sehat via audio sekunder', () async {
    final l = ladder();
    var primaryAttempts = 0;
    Future<int> load() => l.run(attempt: (rung) async {
          if (rung == LoadLadder.rungAdaptiveProxy) {
            primaryAttempts++;
          }
          if (demotedAudioRung(rung)) {
            throw StateError('403 jendela');
          }
        });

    // 100 pemuatan: yang pertama mendemosi (1 percobaan utama), lalu masa
    // percobaan pada kemenangan ke-5, 10, 20, 40 → total percobaan = 5.
    for (var i = 0; i < 100; i++) {
      expect(await load(), LoadLadder.rungAdaptiveUri);
    }
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    expect(primaryAttempts, 5,
        reason: 'percobaan adaptif harus tepat 1 (demosi) + 4 (masa '
            'percobaan terjadwal 5/10/20/40) dalam 100 pemuatan; dapat '
            '$primaryAttempts');
  });

  test(
      'bentuk urutan masa percobaan: adaptif utama sekali di depan, lalu '
      'rotasi pemenang seperti tangga biasa', () async {
    final l = ladder();
    var primaryDown = true;
    final attempted = <int>[];
    Future<int> load() => l.run(attempt: (rung) async {
          attempted.add(rung);
          if (demotedAudioRung(rung) && primaryDown) {
            throw StateError('403 jendela');
          }
        });

    await load(); // demosi ke URI adaptif
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    for (var i = 0; i < 5; i++) {
      await load();
    }
    attempted.clear();
    expect(await load(), LoadLadder.rungAdaptiveUri);
    expect(attempted, [LoadLadder.rungAdaptiveProxy, LoadLadder.rungAdaptiveUri]);
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
  });

  test(
      'pemulihan mereset backoff: demosi kedua mendapat ambang awal lagi, '
      'bukan ambang ganda warisan', () async {
    final l = ladder();
    var primaryDown = true;
    var primaryAttempts = 0;
    Future<int> load() => l.run(attempt: (rung) async {
          if (rung == LoadLadder.rungAdaptiveProxy) {
            primaryAttempts++;
          }
          if (demotedAudioRung(rung) && primaryDown) {
            throw StateError('403 jendela');
          }
        });

    await load(); // demosi (percobaan #1)
    for (var i = 0; i < 5; i++) {
      await load();
    }
    await load(); // percobaan #2 gugur → ambang jadi 10
    for (var i = 0; i < 10; i++) {
      await load();
    }
    await load(); // percobaan #3 gugur → ambang jadi 20
    expect(primaryAttempts, 3);

    primaryDown = false;
    for (var i = 0; i < 20; i++) {
      await load();
    }
    await load(); // percobaan #4 menang
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
    expect(primaryAttempts, 4);

    // Demosi kedua: masa percobaan datang lagi pada ambang awal (5).
    primaryDown = true;
    await load();
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    primaryDown = false;
    final before = primaryAttempts;
    for (var i = 0; i < 5; i++) {
      await load();
    }
    await load();
    expect(primaryAttempts, before + 1,
        reason: 'masa percobaan demosi kedua tidak datang pada ambang '
            'awal — backoff warisan tidak direset oleh pemulihan');
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
  });
}
