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

  // Ronde 8099: pemalsu "adaptif mati" melempar untuk KEDUA anak
  // adaptif (proxy & URI); yang dibuktikan dicoba-lagi/dipulihkan
  // adalah anak utama (proxy adaptif).
  bool adaptiveRung(int rung) =>
      rung == LoadLadder.rungAdaptiveProxy ||
      rung == LoadLadder.rungAdaptiveUri;

  test(
      'REPRO kebuntuan: sesudah demosi ke muxed, anak adaptif dicoba lagi '
      'dalam sesi yang sama dan tangga pulih penuh', () async {
    final l = ladder();
    var adaptiveDown = true;
    final attempted = <int>[];
    Future<int> load() => l.run(attempt: (rung) async {
          attempted.add(rung);
          if (adaptiveRung(rung) && adaptiveDown) {
            throw StateError('403 jendela');
          }
        });

    // Pemuatan pertama: kedua anak adaptif gugur (403), muxed menang → demosi.
    expect(await load(), LoadLadder.rungMuxedUri);
    expect(l.stickyRung, LoadLadder.rungMuxedUri);

    // Sumber adaptif sebenarnya sudah sehat lagi (sesi disegarkan dsb).
    adaptiveDown = false;
    attempted.clear();

    // 30 pemuatan berikutnya: tanpa masa percobaan, anak adaptif TIDAK
    // PERNAH dicoba lagi dan lengket tetap di muxed selamanya (kebuntuan
    // dossier). Dengan perbaikan: anak adaptif utama dicoba lagi dan menang.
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
      'anti-thrash: adaptif sungguh mati → percobaan ulang terbatas '
      '(jadwal backoff), pemuatan tetap sehat via muxed', () async {
    final l = ladder();
    var adaptiveAttempts = 0;
    Future<int> load() => l.run(attempt: (rung) async {
          // Ronde 8099: yang dihitung adalah percobaan anak adaptif
          // UTAMA (proxy); kedua angkutan adaptif sama-sama gugur agar
          // muxed yang menang (syarat demosi di urutan baru).
          if (rung == LoadLadder.rungAdaptiveProxy) {
            adaptiveAttempts++;
          }
          if (adaptiveRung(rung)) {
            throw StateError('403 jendela');
          }
        });

    // 100 pemuatan: yang pertama mendemosi (1 percobaan adaptif utama),
    // lalu masa percobaan pada kemenangan ke-5, 10, 20, 40 (backoff
    // ganda, batas 40) → total percobaan adaptif utama sesudah demosi ≤ 4.
    for (var i = 0; i < 100; i++) {
      expect(await load(), LoadLadder.rungMuxedUri);
    }
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
    expect(adaptiveAttempts, 5,
        reason: 'percobaan adaptif harus tepat 1 (demosi) + 4 (masa '
            'percobaan terjadwal 5/10/20/40) dalam 100 pemuatan; dapat '
            '$adaptiveAttempts');
  });

  test(
      'bentuk urutan masa percobaan: adaptif sekali di depan, lalu '
      'rotasi pemenang seperti tangga biasa', () async {
    final l = ladder();
    var adaptiveDown = true;
    final attempted = <int>[];
    Future<int> load() => l.run(attempt: (rung) async {
          attempted.add(rung);
          if (adaptiveRung(rung) && adaptiveDown) {
            throw StateError('403 jendela');
          }
        });

    await load(); // demosi ke muxed
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
    // 5 kemenangan di muxed memenuhi ambang awal → run berikutnya percobaan.
    for (var i = 0; i < 5; i++) {
      await load();
    }
    attempted.clear();
    // Percobaan: adaptif utama gugur lagi → jatuh ke pemenang (muxed)
    // pada run yang sama; adaptif utama dicoba tepat SATU kali, di depan.
    // (Ronde 8099: anak yang di depan pada run percobaan = proxy adaptif.)
    expect(await load(), LoadLadder.rungMuxedUri);
    expect(attempted, [LoadLadder.rungAdaptiveProxy, LoadLadder.rungMuxedUri]);
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
  });

  test(
      'pemulihan mereset backoff: demosi kedua mendapat ambang awal lagi, '
      'bukan ambang ganda warisan', () async {
    final l = ladder();
    var adaptiveDown = true;
    var adaptiveAttempts = 0;
    Future<int> load() => l.run(attempt: (rung) async {
          // Ronde 8099: hitungan & target pulih = anak adaptif utama
          // (proxy); kedua angkutan adaptif gugur saat adaptiveDown.
          if (rung == LoadLadder.rungAdaptiveProxy) {
            adaptiveAttempts++;
          }
          if (adaptiveRung(rung) && adaptiveDown) {
            throw StateError('403 jendela');
          }
        });

    await load(); // demosi (percobaan adaptif #1)
    // Biarkan DUA masa percobaan gagal (ambang 5 lalu 10) agar backoff
    // terbukti sudah berganda sebelum pemulihan.
    for (var i = 0; i < 5; i++) {
      await load();
    }
    await load(); // percobaan #2 gugur → ambang jadi 10
    for (var i = 0; i < 10; i++) {
      await load();
    }
    await load(); // percobaan #3 gugur → ambang jadi 20
    expect(adaptiveAttempts, 3);

    // Adaptif pulih: masa percobaan berikutnya (sesudah 20 kemenangan)
    // berhasil → tangga kembali ke adaptif.
    adaptiveDown = false;
    for (var i = 0; i < 20; i++) {
      await load();
    }
    await load(); // percobaan #4 menang
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
    expect(adaptiveAttempts, 4);

    // Demosi KEDUA: masa percobaan harus datang sesudah ambang AWAL (5
    // kemenangan), bukan 40 (ganda warisan bila backoff tidak direset).
    adaptiveDown = true;
    await load(); // demosi kedua (percobaan adaptif #5)
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
    adaptiveDown = false;
    final before = adaptiveAttempts;
    for (var i = 0; i < 5; i++) {
      await load();
    }
    await load(); // run ke-6 sesudah demosi = masa percobaan bila ambang 5
    expect(adaptiveAttempts, before + 1,
        reason: 'masa percobaan demosi kedua tidak datang pada ambang '
            'awal — backoff warisan tidak direset oleh pemulihan');
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
  });
}
