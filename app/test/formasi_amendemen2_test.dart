// Formasi Amendemen-2 (N2–N4) — kelanjutan gerbang Pintu KTR-027,
// di atas platform palsu yang sama dengan formasi R.
//
//  N2 (gapless, Faset 2): dua kematian instan berurutan membuka
//     badai — kematian pertama teratribusi TEPAT sekali oleh
//     episode koherensi yang terkunci ke kuncinya (tidak macet,
//     tidak hilang); sesudahnya badai berjalan menurut ekonomi
//     terminal (vonis pemilik produk 7 Des): pengikut terpotong,
//     sesi berakhir di keadaan akhir antrean, dan penggerak
//     percobaan menghidupkan trek sehat terakhir.
//  N3 (crossfade, Faset 3 + Amendemen-2b D-B): kepala fail-fast
//     diserahterimakan ke ekonomi pemulihan — dihitung TEPAT
//     sekali (saluran peristiwa tidak dihitung), cap jaringan
//     asli lahir, notis gagal-siapkan ditekan, sesi mendarat di
//     trek sehat. N3-G adalah padanan gapless-nya.
//  N3b (gapless, Amendemen-2b §2.4): kepala menggantung —
//     penyiapan platform menetap sebagai GAGAL ±10 dtk (batas
//     model bangku D-C), tangga lanjut ke hang tahap-resolver,
//     jadi future PEMANGGIL tetap tertunda; kepala dihitung
//     tepat sekali oleh pengawas dan penerus sehatnya nol
//     kegagalan (tunggu penetapan menagih ke trek terjepit).
//  N4 (crossfade, Faset 4): leg beku R5 terisolasi — trek akhir
//     lahir dari potongan pintu; pengawas beku menembak lebih dulu
//     pun atribusinya dialihkan penjaga bersama ke keadaan akhir
//     antrean (bukan kegagalan asli pemain-beku), lalu pendorong
//     masa percobaan mencoba trek itu secara asli dalam batasnya.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18753;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);

  setUpAll(world.startAll);
  tearDownAll(world.stopAll);

  Future<void> toCrossfade(BenchSession s) async {
    await s.handler.setTransitionMode('crossfade');
    await s.handler.setCrossfadeSecs(1);
  }

  test(
    'N2 gapless: kematian instan pertama teratribusi sekali, '
    'pengikut terpotong, percobaan menghidupkan trek sehat',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('n2g'),
          bt('n2a'),
          bt('n2b'),
          bt('n2z', secs: 60),
        ];
        s.provider.modes['n2a'] = BenchMode.fail;
        s.provider.modes['n2b'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi N2'));
        // n2g (4 dtk) berakhir alami; n2a mati instan begitu
        // gilirannya tiba. Episode koherensi yang terkunci ke
        // kunci n2a menembak untuk n2a sendiri (bukan warisan
        // episode trek lain) dan atribusinya TIDAK hilang di
        // cabang coba-lagi pemulihan (Item A). Sesudahnya ekonomi
        // terminal: n2b dan n2z terpotong di bawah cap segar, sesi
        // berakhir di keadaan akhir antrean, dan penggerak
        // percobaan mencoba n2z secara asli — sesi hidup lagi.
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'N2 keadaan akhir antrean tercapai',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'badai harus berakhir di keadaan akhir antrean\n'
              '${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error', 'Lagu n2a').length,
          1,
          reason: 'kematian pertama teratribusi tepat sekali\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('player-error', 'Lagu n2b').length,
          0,
          reason: 'kematian kedua tidak pernah dicoba secara asli '
              'di ekonomi terminal — ia terpotong, bukan terhitung\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu n2b').length,
          1,
          reason: 'pengikut pertama terpotong tepat sekali\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('tangga-dipotong-di-pintu', 'Lagu n2z').length,
          1,
          reason: 'trek ekor terpotong tepat sekali\n${tap.dump()}',
        );
        final terminal = tap.ofKind('potongan-akhir-antrean');
        expect(terminal.length, 1);
        expect(terminal.single.detail, contains('potongan=2'),
            reason: 'potret terminal membaca dua potongan');
        expect(terminal.single.detail, contains('asli=1'),
            reason: 'potret terminal membaca satu kegagalan asli');
        expect(tap.has('berhenti-otomatis'), isFalse,
            reason: 'badai cap tanpa spanduk berhenti-otomatis');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'n2z',
            label: 'N2 percobaan menghidupkan n2z',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'penggerak percobaan harus mencoba trek tertahan '
              'secara asli dan sesi hidup lagi\n${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue,
            reason: 'kebangkitan percobaan terkomit');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 420)),
  );

  test(
    'N3 crossfade: kepala fail-fast melahirkan cap asli dan '
    'dihitung tepat sekali (saluran ganda tidak menggandakan)',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('n3f'),
          bt('n3u1', secs: 6),
          bt('n3u2', secs: 6),
          bt('n3u3', secs: 6),
          bt('n3u4', secs: 6),
        ];
        s.provider.modes['n3f'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi N3'));
        // Mesin badai harus menuntaskan sesi ke trek sehat yang
        // berbunyi (langsung, lewat potongan, atau lewat masa
        // percobaan sesudah keadaan akhir antrean).
        expect(
          await waitFor(
            () =>
                world.playingNow &&
                (s.handler.engine.current?.id ?? '').startsWith('n3u'),
            label: 'N3 sesi berbunyi di trek sehat',
            timeout: const Duration(seconds: 240),
          ),
          isTrue,
          reason: 'sesi harus pulih ke trek sehat sesudah kepala '
              'gagal\n${tap.dump()}',
        );
        tap.drain();
        // Kelahiran cap asli terlihat dari bukti pintu: evaluasi
        // pintu mencatat cap asli, atau trek sehat dipotong di
        // pintu oleh cap yang sama.
        final capEvidence =
            tap.ofKindWith('pintu-ditolak', 'capJenis=asli').length;
        final cuts = tap.countKind('tangga-dipotong-di-pintu');
        expect(
          capEvidence + cuts,
          greaterThanOrEqualTo(1),
          reason: 'kegagalan kepala pada fake hibrida melahirkan '
              'cap jaringan asli yang terlihat di gerbang pintu\n'
              '${tap.dump()}',
        );
        // Leg negatif §1.4: kegagalan awal diserahkan DUA saluran
        // (future load melempar + peristiwa kode galat) — yang
        // dihitung tetap tepat satu kegagalan asli.
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu n3f').length,
          1,
          reason: 'kegagalan kepala dihitung tepat sekali walau '
              'diserahkan dua saluran\n${tap.dump()}',
        );
        // Amendemen-2b (D-B, §1.6): notis gagal-siapkan milik
        // perintah ditekan — pemulihan yang mengambil alih yang
        // memiliki hasil terlihat; satu-satunya notis trek adalah
        // lompatan-tak-terputar dari blok penghitungan.
        expect(
          s.noticesWith("Couldn't prepare playback"),
          0,
          reason: 'notis gagal-siapkan tidak boleh terbit di '
              'jalur serah-terima\n${tap.dump()}',
        );
        expect(
          s.noticesWith('Skipping'),
          1,
          reason: 'tepat satu notis lompatan untuk kepala yang '
              'gagal\n${tap.dump()}',
        );
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 420)),
  );

  test(
    'N3-G gapless: kepala fail-fast diserahterimakan — dihitung '
    'tepat sekali, tanpa kiriman pengawas, sesi mendarat sehat',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('n3gf'),
          bt('n3gz', secs: 30),
        ];
        s.provider.modes['n3gf'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi N3-G'));
        expect(
          await waitFor(
            () =>
                world.playingNow && s.handler.engine.current?.id == 'n3gz',
            label: 'N3-G sesi mendarat di n3gz dan berbunyi',
            timeout: const Duration(seconds: 120),
          ),
          isTrue,
          reason: 'kepala gapless yang gagal-cepat harus '
              'diserahterimakan ke pemulihan, bukan kematian '
              'senyap rekonsiliasi\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('build-source-gagal', 'Lagu n3gf').length,
          greaterThanOrEqualTo(1),
          reason: 'kegagalan bangun kepala tercatat di situs '
              'bangunnya\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('player-error', 'Lagu n3gf').length,
          1,
          reason: 'kepala dihitung tepat sekali oleh blok '
              'penghitungan pemulihan\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('loading-abadi', 'Lagu n3gf'),
          isEmpty,
          reason: 'pengawas loading tidak boleh mengirim kegagalan '
              'kedua untuk kepala yang sama\n${tap.dump()}',
        );
        expect(
          tap.ofKindWith('pemain-beku', 'Lagu n3gf'),
          isEmpty,
          reason: 'pengawas beku tidak boleh mengirim kegagalan '
              'kedua untuk kepala yang sama\n${tap.dump()}',
        );
        expect(
          s.noticesWith("Couldn't prepare playback"),
          0,
          reason: 'notis gagal-siapkan ditekan di jalur '
              'serah-terima\n${tap.dump()}',
        );
        expect(
          s.noticesWith('Skipping'),
          1,
          reason: 'tepat satu notis lompatan untuk kepala\n'
              '${tap.dump()}',
        );
        expect(tap.has('berhenti-otomatis'), isFalse,
            reason: 'satu kegagalan tidak mengunci sesi');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 240)),
  );

  test(
    'N3b gapless: kepala menggantung — future pemanggil tetap '
    'tertunda, kepala dihitung sekali, penerus nol kegagalan',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        final tracks = [
          bt('n3h'),
          bt('n3z', secs: 30),
        ];
        s.provider.modes['n3h'] = BenchMode.hang;
        var callerDone = false;
        unawaited(
          s.handler
              .playTracks(tracks, 0, kind: 'search', label: 'Formasi N3b')
              .then(
                (_) => callerDone = true,
                onError: (Object e, StackTrace st) => callerDone = true,
              ),
        );
        // Delapan detik pertama future pemanggil harus tetap
        // tertunda. Sesudah ±10 dtk penyiapan platform menetap
        // sebagai gagal (batas model bangku Amendemen-2b §2.2),
        // tetapi tangga lanjut ke hang tahap-resolver — future
        // pemanggil tidak pernah kembali di seluruh formasi ini.
        for (var i = 0; i < 4; i++) {
          await Future<void>.delayed(const Duration(seconds: 2));
          expect(callerDone, isFalse,
              reason: 'future pemanggil kepala menggantung '
                  'diselesaikan terlalu dini (pemeriksaan '
                  'ke-${i + 1})');
        }
        expect(
          await waitFor(
            () => tap.ofKindWith('player-error', 'Lagu n3h').isNotEmpty,
            label: 'N3b n3h dihitung pengawas upaya',
            timeout: const Duration(seconds: 90),
          ),
          isTrue,
          reason: 'trek menggantung harus dihitung pengawas upaya '
              'pengendali\n${tap.dump()}',
        );
        tap.drain();
        expect(
          tap.ofKindWith('player-error', 'Lagu n3h').length,
          1,
          reason: 'trek menggantung dihitung tepat sekali\n'
              '${tap.dump()}',
        );
        // Amendemen-2b (§2.4): penerus yang sehat TIDAK mewarisi
        // kegagalan apa pun dari kepala yang menggantung —
        // tunggu penetapan pemasangan menagih timeout ke trek
        // yang terjepit, bukan ke penerusnya.
        expect(
          tap.ofKindWith('player-error', 'Lagu n3z'),
          isEmpty,
          reason: 'penerus sehat tidak boleh dihitung gagal '
              'karena kepala yang menggantung\n${tap.dump()}',
        );
        expect(callerDone, isFalse,
            reason: 'future pemanggil tetap tertunda — tangga '
                'lanjut ke hang tahap-resolver sesudah penyiapan '
                'platform menetap gagal');
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'n3z',
            label: 'N3b sesi mendarat di n3z dan berbunyi',
            timeout: const Duration(seconds: 90),
          ),
          isTrue,
          reason: 'pemulihan harus mendaratkan trek sehat\n'
              '${tap.dump()}',
        );
        expect(tap.has('berhenti-otomatis'), isFalse);
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );

  test(
    'N4 crossfade: leg beku trek lahir-potongan — atribusi pengawas '
    'beku dialihkan ke keadaan akhir antrean',
    () async {
      final tap = LogTap()..start();
      final s = await world.openSession();
      try {
        await toCrossfade(s);
        final tracks = [
          bt('n4g'),
          bt('n4f'),
          bt('n4a'),
          bt('n4b'),
          bt('n4c'),
          bt('n4d'),
          bt('n4e', secs: 60),
        ];
        s.provider.modes['n4f'] = BenchMode.fail;
        unawaited(s.handler
            .playTracks(tracks, 0, kind: 'search', label: 'Formasi N4'));
        expect(
          await waitFor(
            () => tap.has('potongan-akhir-antrean'),
            label: 'N4 keadaan akhir antrean tercapai',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'trek akhir lahir-potongan harus tiba di keadaan '
              'akhir antrean\n${tap.dump()}',
        );
        tap.drain();
        // Asersi pembeda Faset 4: pengawas beku TIDAK menghitung
        // kegagalan asli pemain-beku atas trek yang tidak pernah
        // dicoba, dari sumber pengawas mana pun.
        expect(
          tap.ofKindWith('pemain-beku', 'Lagu n4e'),
          isEmpty,
          reason: 'atribusi beku atas trek lahir-potongan harus '
              'dialihkan penjaga bersama, bukan dihitung asli\n'
              '${tap.dump()}',
        );
        expect(
          tap.ofKindWith('player-error-xf', 'Lagu n4e'),
          isEmpty,
          reason: 'tidak ada kegagalan asli untuk trek sisa\n'
              '${tap.dump()}',
        );
        // Amendemen-2b (D-D): kiriman potongan yang dialihkan itu
        // tercatat dengan kind keluarganya — tepat satu baris
        // 'pemulihan-potong' untuk trek sisa.
        expect(
          tap.ofKindWith('pemulihan-potong', 'Lagu n4e').length,
          1,
          reason: 'kiriman potongan trek sisa harus tercatat '
              'sebagai pemulihan-potong tepat sekali\n${tap.dump()}',
        );
        expect(tap.has('berhenti-otomatis'), isFalse,
            reason: 'keadaan akhir antrean bukan berhenti-otomatis');
        expect(
          s.noticesWith('Queue finished'),
          1,
          reason: 'pemberitahuan akhir antrean tepat sekali',
        );
        expect(
          s.handler.lastPauseCause.name,
          'autoStop',
          reason: 'terminal tercatat sebagai episode autoStop '
              'tanpa spanduk (perpanjangan masa percobaan F3)',
        );
        expect(s.handler.engine.current?.id, 'n4e');
        // Pendorong masa percobaan lalu mencoba trek sisa secara
        // asli di dalam batasnya — treknya sehat, sesi hidup lagi.
        expect(
          await waitFor(
            () => world.playingNow && s.handler.engine.current?.id == 'n4e',
            label: 'N4 masa percobaan menghidupkan trek sisa',
            timeout: const Duration(seconds: 150),
          ),
          isTrue,
          reason: 'masa percobaan harus mencoba trek sisa secara '
              'asli\n${tap.dump()}',
        );
        tap.drain();
        expect(tap.has('niat-dipulihkan-komit'), isTrue,
            reason: 'kebangkitan masa percobaan terkomit');
      } finally {
        tap.stop();
        await s.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 480)),
  );
}
