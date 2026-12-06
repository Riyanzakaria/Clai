import 'package:clai/domain/models.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:flutter_test/flutter_test.dart';

/// Ronde 8098 (butir 3 bedah adaptif) — SATU coba-ulang anak adaptif
/// dengan resolusi segar. Bedah membuktikan kegagalan anak adaptif
/// mengelompok menurut WAKTU (kelas transien: 403 tepi / reset /
/// timeout sesaat), bukan menurut trek atau URL — tetapi tangga lama
/// menyerah pada kegagalan pertama dan mendemosi anak adaptif,
/// padahal SATU resolusi segar sering langsung sehat. Tes ini
/// mengunci kontrak coba-ulangnya di tingkat tangga:
///
///  - tepat SATU coba-ulang per run, hanya untuk anak adaptif;
///  - penyiap dipanggil DI ANTARA kegagalan dan percobaan kedua
///    (di sanalah cache dibuang — urutan inilah yang membuat
///    percobaan kedua memakai resolusi SEGAR, bukan URL yang sama);
///  - sukses coba-ulang = kemenangan adaptif biasa: tanpa catatan
///    kegagalan anak yang dicoba-ulang;
///  - gugur coba-ulang = alur lama persis: onRungFailed SATU kali
///    dengan galat TERAKHIR, demosi terhitung seperti biasa;
///  - galat kelas BATAL tidak pernah dicoba-ulang.
///
/// Ronde 8099 (penyesuaian semantik SAH, rancangan §3): coba-ulang
/// tetap terikat pada anak adaptif URI — anak proxy yang kini dicoba
/// PERTAMA tidak mendapat coba-ulang tingkat tangga (ia sudah
/// mencoba-ulang
/// internal di dalam sumbernya). Skenario di berkas ini karenanya
/// selalu melewati anak proxy yang gugur lebih dulu; catatan
/// kegagalan & demosi milik anak proxy adalah catatan yang SAH dan
/// terpisah dari kontrak coba-ulang anak adaptif URI.
class _Batal implements Exception {
  const _Batal();
  @override
  String toString() => '_Batal';
}

void main() {
  StreamInfo info(String url) => StreamInfo(
      url: url,
      mimeType: 'audio/webm',
      expiresAt: DateTime.now().add(const Duration(hours: 1)));

  LoadLadder ladder({void Function(int toRung)? onDemoted}) => LoadLadder(
        resolveAdaptive: (t, {stillWanted}) async =>
            info('https://contoh/adaptif'),
        resolveMuxed: (t) async => info('https://contoh/muxed'),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: (t) => false,
        onDemoted: onDemoted,
      );

  test(
      'anak adaptif URI gugur sekali → penyiap dipanggil di antara dua '
      'percobaan → coba-ulang menang: anak URI tanpa catatan gugur; '
      'demosi yang tercatat hanya milik anak proxy', () async {
    final demoted = <int>[];
    final l = ladder(onDemoted: demoted.add);
    final events = <String>[];
    var adaptiveCalls = 0;
    Object? preparedWith;
    final won = await l.run(
      attempt: (rung) async {
        // Ronde 8099: anak proxy dicoba pertama dan gugur (catatannya
        // sah); skenario coba-ulang bermain di anak adaptif URI.
        if (rung == LoadLadder.rungAdaptiveProxy) {
          events.add('proxy-1');
          throw StateError('proxy-gugur');
        }
        if (rung == LoadLadder.rungAdaptiveUri) {
          adaptiveCalls++;
          events.add('adaptif-$adaptiveCalls');
          if (adaptiveCalls == 1) throw StateError('gugur-transien');
        }
      },
      onRungFailed: (rung, e, st) => events.add('gagal-$rung'),
      prepareAdaptiveRetry: (e, st) async {
        preparedWith = e;
        events.add('penyiap');
        return true;
      },
    );
    expect(won, LoadLadder.rungAdaptiveUri);
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    // Urutan membuktikan resolusi segar: penyiap (buang cache) duduk
    // DI ANTARA kegagalan pertama dan percobaan kedua anak adaptif
    // URI. Kegagalan anak proxy dicatat sekali (gagal-0) SEBELUM itu.
    expect(events, ['proxy-1', 'gagal-0', 'adaptif-1', 'penyiap', 'adaptif-2']);
    expect(preparedWith, isA<StateError>());
    expect((preparedWith! as StateError).message, 'gugur-transien');
    // Ronde 8099: demosi yang tercatat adalah demosi anak PROXY
    // (pemenang lengket memang meninggalkan anak utama yang gugur);
    // coba-ulang tetap mencegah demosi ke muxed dan mencegah catatan
    // gugur anak adaptif URI — itulah kontrak 8098 yang dipertahankan.
    expect(demoted, [LoadLadder.rungAdaptiveUri],
        reason: 'demosi tercatat = milik anak proxy yang gugur lebih '
            'dulu; bukan demosi ke muxed akibat kegagalan anak URI');
  });

  test(
      'coba-ulang ikut gugur → onRungFailed untuk anak adaptif URI '
      'SATU kali dengan galat TERAKHIR, demosi seperti alur lama',
      () async {
    final demoted = <int>[];
    final l = ladder(onDemoted: demoted.add);
    final failures = <(int, Object)>[];
    var adaptiveCalls = 0;
    var prepareCalls = 0;
    final won = await l.run(
      attempt: (rung) async {
        if (rung == LoadLadder.rungAdaptiveProxy) {
          throw StateError('proxy-gugur');
        }
        if (rung == LoadLadder.rungAdaptiveUri) {
          adaptiveCalls++;
          throw StateError('gugur-$adaptiveCalls');
        }
      },
      onRungFailed: (rung, e, st) => failures.add((rung, e)),
      prepareAdaptiveRetry: (e, st) async {
        prepareCalls++;
        return true;
      },
    );
    expect(won, LoadLadder.rungMuxedUri);
    expect(adaptiveCalls, 2, reason: 'tepat satu coba-ulang, bukan dua');
    expect(prepareCalls, 1);
    final uriFailures =
        failures.where((f) => f.$1 == LoadLadder.rungAdaptiveUri).toList();
    expect(uriFailures, hasLength(1),
        reason: 'anak adaptif URI dinyatakan gugur sekali saja per run');
    expect((uriFailures.single.$2 as StateError).message, 'gugur-2',
        reason: 'galat yang dicatat adalah galat coba-ulang (terakhir)');
    expect(
        failures.where((f) => f.$1 == LoadLadder.rungAdaptiveProxy),
        hasLength(1),
        reason: 'kegagalan anak proxy dicatat sekali, terpisah');
    expect(demoted, [LoadLadder.rungMuxedUri],
        reason: 'demosi terhitung persis seperti tanpa coba-ulang');
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
  });

  test('penyiap menolak (false) → tidak ada percobaan kedua; alur lama',
      () async {
    final l = ladder();
    var adaptiveCalls = 0;
    final failureRungs = <int>[];
    final won = await l.run(
      attempt: (rung) async {
        if (rung == LoadLadder.rungAdaptiveProxy) {
          throw StateError('proxy-gugur');
        }
        if (rung == LoadLadder.rungAdaptiveUri) {
          adaptiveCalls++;
          throw StateError('gugur');
        }
      },
      onRungFailed: (rung, e, st) => failureRungs.add(rung),
      prepareAdaptiveRetry: (e, st) async => false,
    );
    expect(won, LoadLadder.rungMuxedUri);
    expect(adaptiveCalls, 1);
    // Ronde 8099: dua catatan gugur — anak proxy & anak adaptif URI
    // (dulu satu, karena adaptif URI dicoba pertama).
    expect(failureRungs,
        [LoadLadder.rungAdaptiveProxy, LoadLadder.rungAdaptiveUri]);
  });

  test('penyiap MELEMPAR → dianggap menolak; tangga tidak mati karenanya',
      () async {
    final l = ladder();
    var adaptiveCalls = 0;
    final won = await l.run(
      attempt: (rung) async {
        if (rung == LoadLadder.rungAdaptiveProxy) {
          throw StateError('proxy-gugur');
        }
        if (rung == LoadLadder.rungAdaptiveUri) {
          adaptiveCalls++;
          throw StateError('gugur');
        }
      },
      prepareAdaptiveRetry: (e, st) async =>
          throw StateError('penyiap rusak'),
    );
    expect(won, LoadLadder.rungMuxedUri);
    expect(adaptiveCalls, 1);
  });

  test(
      'galat BATAL pada percobaan pertama: dilempar seketika, penyiap '
      'tidak dipanggil, anak lain tidak dicoba', () async {
    final l = ladder();
    var prepareCalls = 0;
    final attempted = <int>[];
    await expectLater(
      l.run(
        attempt: (rung) async {
          attempted.add(rung);
          throw const _Batal();
        },
        isAbortError: (e) => e is _Batal,
        prepareAdaptiveRetry: (e, st) async {
          prepareCalls++;
          return true;
        },
      ),
      throwsA(isA<_Batal>()),
    );
    expect(prepareCalls, 0);
    // Ronde 8099: percobaan pertama kini anak proxy adaptif.
    expect(attempted, [LoadLadder.rungAdaptiveProxy]);
  });

  test(
      'galat BATAL pada COBA-ULANG: dilempar seketika, onRungFailed '
      'tidak dipanggil untuk anak adaptif URI', () async {
    final l = ladder();
    var adaptiveCalls = 0;
    final failures = <int>[];
    await expectLater(
      l.run(
        attempt: (rung) async {
          if (rung == LoadLadder.rungAdaptiveProxy) {
            throw StateError('proxy-gugur');
          }
          if (rung == LoadLadder.rungAdaptiveUri) {
            adaptiveCalls++;
            if (adaptiveCalls == 1) throw StateError('gugur');
            throw const _Batal();
          }
        },
        isAbortError: (e) => e is _Batal,
        onRungFailed: (rung, e, st) => failures.add(rung),
        prepareAdaptiveRetry: (e, st) async => true,
      ),
      throwsA(isA<_Batal>()),
    );
    expect(adaptiveCalls, 2);
    // Ronde 8099: satu-satunya catatan adalah kegagalan BIASA anak
    // proxy sebelumnya; kelas BATAL pada coba-ulang tetap bukan
    // kegagalan anak — anak adaptif URI tidak dicatat.
    expect(failures, [LoadLadder.rungAdaptiveProxy],
        reason: 'BATAL pada coba-ulang tidak dicatat untuk anak URI');
  });

  test(
      'kegagalan anak proxy & anak muxed TIDAK memicu penyiap: dalam '
      'satu run penyiap hanya dipanggil untuk anak adaptif URI',
      () async {
    final l = ladder();
    var prepareCalls = 0;
    // Ronde 8099 (penyesuaian semantik sah): dulu anak proxy adalah
    // penyelamat terakhir sehingga run selalu berakhir menang di
    // sana; kini ia dicoba pertama. Agar seluruh tangga terjelajahi,
    // ketiga anak dibuat gugur — yang dikunci tetap sama: penyiap
    // menembak TEPAT sekali, hanya untuk anak adaptif URI, walau
    // anak proxy gugur sebelum dan anak muxed gugur sesudahnya.
    await expectLater(
      l.run(
        attempt: (rung) async {
          throw StateError('gugur-$rung');
        },
        prepareAdaptiveRetry: (e, st) async {
          prepareCalls++;
          return true;
        },
      ),
      throwsA(predicate(
          (e) => e.toString().contains('gugur-${LoadLadder.rungMuxedUri}'))),
    );
    expect(prepareCalls, 1,
        reason: 'proxy gugur (tanpa penyiap), adaptif URI gugur '
            '(penyiap 1×, coba-ulang ikut gugur), muxed gugur (tanpa '
            'penyiap) — total tetap 1');
  });

  test('anggaran coba-ulang per run: run berikutnya mendapat jatah baru',
      () async {
    final l = ladder();
    var prepareCalls = 0;
    var failAll = false;
    Future<int> load() => l.run(
          attempt: (rung) async {
            if (failAll ||
                rung == LoadLadder.rungAdaptiveProxy ||
                rung == LoadLadder.rungAdaptiveUri) {
              throw StateError('gugur');
            }
          },
          prepareAdaptiveRetry: (e, st) async {
            prepareCalls++;
            return true;
          },
        );
    await load(); // demosi ke muxed (adaptif URI gugur 2× dalam run ini)
    expect(prepareCalls, 1);
    // Run-run berikutnya di anak ter-demosi: masa percobaan 8093 pada
    // kemenangan ke-5 mencoba adaptif lagi — dan run ITU pun membawa
    // jatah coba-ulangnya sendiri.
    for (var i = 0; i < 5; i++) {
      await load();
    }
    // Ronde 8099: urutan run percobaan dari lengket muxed adalah
    // [proxy, muxed, adaptif URI] (rotasi rancangan §2) — agar run
    // percobaan mencapai anak adaptif URI, muxed dibuat ikut gugur
    // pada run ini; run berakhir gagal total, lengket tidak bergerak.
    failAll = true;
    await expectLater(load(), throwsStateError);
    expect(prepareCalls, 2,
        reason: 'satu coba-ulang per run, termasuk run masa percobaan');
    expect(l.stickyRung, LoadLadder.rungMuxedUri);
  });

  test(
      'masa percobaan 8093 + coba-ulang: coba-ulang menyelamatkan '
      'adaptif URI (lengket di URI); anak utama pulih pada masa '
      'percobaan ambang ganda berikutnya', () async {
    // Ronde 8099 (penyesuaian semantik sah, rancangan §2): pada 8098
    // kemenangan coba-ulang di run masa percobaan = pulih PENUH,
    // karena anak adaptif URI adalah anak utama. Kini anak utama
    // adalah proxy: kemenangan di adaptif URI pada run percobaan
    // memulihkan FORMAT (lengket pindah ke URI) tetapi masa
    // percobaan dianggap BELUM pulih — ambang berganda — dan anak
    // utama baru dipulihkan oleh masa percobaan berikutnya.
    // Pementasan: demosi diarahkan ke anak adaptif URI (proxy gugur,
    // URI menang), karena dari lengket muxed urutan run percobaan
    // adalah [proxy, muxed, URI] — muxed yang sehat akan menang
    // sebelum anak URI tercapai, dan skenario coba-ulangnya tidak
    // bermain. Dari lengket URI, urutan percobaan [proxy, URI, …]
    // mencapai anak URI tepat sesudah anak utama.
    final l = ladder();
    var proxyDown = true;
    var failFirstUriOnly = false;
    var uriCallsInRun = 0;
    var proxyAttempts = 0;
    Future<int> load() => l.run(
          attempt: (rung) async {
            if (rung == LoadLadder.rungAdaptiveProxy) {
              proxyAttempts++;
              if (proxyDown) throw StateError('403 proxy');
            }
            if (rung == LoadLadder.rungAdaptiveUri) {
              uriCallsInRun++;
              if (failFirstUriOnly && uriCallsInRun == 1) {
                throw StateError('transien');
              }
            }
          },
          prepareAdaptiveRetry: (e, st) async => true,
        );

    await load(); // proxy gugur, URI menang → demosi ke adaptif URI
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri);
    for (var i = 0; i < 5; i++) {
      await load(); // 5 kemenangan URI → ambang percobaan tercapai
    }
    // Masa percobaan: anak utama (proxy) MASIH gugur; adaptif URI
    // gugur transien sekali, coba-ulang segar menang.
    failFirstUriOnly = true;
    uriCallsInRun = 0;
    expect(await load(), LoadLadder.rungAdaptiveUri);
    expect(l.stickyRung, LoadLadder.rungAdaptiveUri,
        reason: 'format adaptif pulih lewat angkutan kedua');
    expect(proxyAttempts, 2,
        reason: 'anak utama dicoba pada run demosi + run percobaan');
    // Ambang kini GANDA (10) karena masa percobaan sebelumnya tidak
    // memulihkan anak utama: 5 kemenangan di adaptif URI BELUM
    // memicu masa percobaan baru (anak utama tidak dicoba).
    proxyDown = false;
    failFirstUriOnly = false;
    for (var i = 0; i < 5; i++) {
      await load();
    }
    expect(proxyAttempts, 2,
        reason: 'masa percobaan belum datang pada ambang awal — '
            'backoff ganda berlaku sesudah kemenangan URI di run '
            'percobaan');
    // 5 kemenangan lagi memenuhi ambang 10 → run berikutnya masa
    // percobaan: anak utama (kini sehat) dicoba dan menang → pulih.
    for (var i = 0; i < 5; i++) {
      await load();
    }
    expect(await load(), LoadLadder.rungAdaptiveProxy);
    expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
    expect(proxyAttempts, 3);
  });

  test(
      'tanpa penyiap (pemanggil lama): perilaku tangga persis seperti '
      'sebelum ronde ini', () async {
    final l = ladder();
    var adaptiveCalls = 0;
    final failures = <int>[];
    final won = await l.run(
      attempt: (rung) async {
        if (rung == LoadLadder.rungAdaptiveProxy) {
          throw StateError('proxy-gugur');
        }
        if (rung == LoadLadder.rungAdaptiveUri) {
          adaptiveCalls++;
          throw StateError('gugur');
        }
      },
      onRungFailed: (rung, e, st) => failures.add(rung),
    );
    expect(won, LoadLadder.rungMuxedUri);
    expect(adaptiveCalls, 1);
    // Ronde 8099: tanpa penyiap, kegagalan tercatat untuk kedua anak
    // adaptif yang gugur (dulu hanya anak adaptif URI yang dicoba
    // lebih dulu).
    expect(failures,
        [LoadLadder.rungAdaptiveProxy, LoadLadder.rungAdaptiveUri]);
  });
}
