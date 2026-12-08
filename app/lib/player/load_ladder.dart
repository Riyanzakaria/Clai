import 'dart:async';

import 'package:just_audio/just_audio.dart';

import '../domain/models.dart';
import 'loading_watchdog.dart';
import 'resolving_audio_source.dart';

/// Tangga strategi muat (v4.2) — jawaban atas vonis Diagnostik Putar v4.1 di perangkat.
///
/// Bukti perangkat (2026-10-23): resolusi (A) dan unduh range mentah (B) SEHAT dari HP,
/// tetapi ExoPlayer gagal memuat dengan PlayerException(0, "Source error") BAIK lewat
/// setUrl polos (C) maupun jalur proxy aplikasi (D) — dan pesan Dart-nya tidak memuat
/// sebab natif. Karena konfigurasi muat yang belum teruji masih ada, pemuatan kini
/// menaiki TANGGA tiga anak, per trek, maju saat setAudioSource gagal.
///
/// Ronde 8099 — PROMOSI PROXY (opsi (2) bedah adaptif; keputusan
/// pemilik 28 Nov 2026; rancangan terkunci di
/// builds/bukti-ronde-8099/RANCANG-8099.md). Urutan anak sejak ronde
/// ini (nomor anak = urutan prioritas percobaan; konstanta dinomori
/// ulang agar nomor yang tampil di log Diagnosis jujur):
///
///   Anak 1 — ResolvingAudioSource (PROXY ADAPTIF): resolusi adaptif
///            malas; ambilan selalu terbatas ≤1 MiB; 403/429 dicoba
///            ulang ≤3× per jendela sebelum vonis; penolakan utama
///            beralih lengket ke cadangan muxed di dalam sumber yang
///            sama. Inilah satu-satunya anak yang dirancang tahan
///            penolakan transien — kelas kegagalan yang terbukti
///            tersisa dari bedah (jendela HTTP 403 tepi yang bertahan
///            lebih lama dari satu resolusi segar, log HP 28 Nov
///            12:20–12:21) — jadi ia kini menjadi percobaan adaptif
///            PERTAMA, bukan jaring terakhir.
///   Anak 2 — AudioSource.uri ADAPTIF + header (UA pasangan penerbit
///            URL + Referer music.youtube.com): angkutan kedua untuk
///            format adaptif yang sama. Karena laporan penolakan anak
///            proxy membuang cache trek & menandai sesi basi sebelum
///            anak ini dibangun, resolusinya adalah resolusi SEGAR —
///            manfaat khas coba-ulang 8098 sampai ke trek kepala
///            lewat anak ini (lihat catatan coba-ulang di [run]).
///   Anak 3 — AudioSource.uri MUXED itag 18 + header sama: penurunan
///            FORMAT terakhir. Format progresif ini terbukti (probe
///            PC dart:io, putaran v4.1) menerima pola Range TERBUKA
///            ExoPlayer (GET penuh 200, range terbuka 206, start>0
///            206).
///
/// (Urutan v4.2–8098 adalah URI adaptif → URI muxed → proxy; bedah
/// adaptif §3d membuktikan proxy hampir tidak pernah menjadi yang
/// berbunyi dalam urutan itu, karena URI muxed selalu menang lebih
/// dulu sesudah anak adaptif URI gugur.)
///
/// Anak yang pertama berhasil menjadi PEMENANG LENGKET sesi: trek berikutnya mulai dari
/// anak itu (urutan percobaan = rotasi mulai dari pemenang, ketiga anak tetap dicoba
/// sebelum satu lagu dinyatakan gagal). Setiap kegagalan anak dicatat pemanggil ke log
/// insiden dengan rantai galat lengkap.
///
/// Ronde 8093 — MASA PERCOBAAN (memutus "tangga pemenang lengket", dossier
/// REPRO 23 Nov 2026): kelengketan di atas pernah menjadi kebuntuan — sesudah
/// SATU 403, pemenang pindah ke muxed dan anak adaptif tidak pernah dicoba
/// lagi, sebab satu-satunya jalan pulih lama (onRecovered resolver DIRECT)
/// mensyaratkan direct-ok untuk trek korban persis, yang mustahil terjadi
/// selama tak ada pemuatan melewati resolveAdaptive. Kini tangga menghitung
/// kemenangan di anak ter-demosi; sesudah [probeInitialThreshold] kemenangan
/// beruntun, SATU pemuatan berikutnya menjadi masa percobaan: anak adaptif
/// dicoba pertama (anak lain menyusul seperti biasa). Berhasil → lengket
/// kembali ke adaptif penuh dan hitungan direset. Gagal → hitungan direset
/// dan ambang percobaan DIGANDAKAN (5→10→20→40, dibatasi
/// [probeMaxThreshold]) — sumber yang sungguh mati tidak dihajar, dan tidak
/// ada loop: percobaan berikutnya menunggu ambang baru terpenuhi penuh.
/// Backoff dipilih berbasis HITUNGAN muatan, bukan jam dinding: tangga ini
/// murni digerakkan peristiwa run(), dan yang menyembuhkan 403 adalah
/// resolusi yang dicoba lagi (sesi minter disegarkan resolver pada resolusi
/// pertama sesudah ditandai basi), bukan waktu yang berlalu.
///
/// Ronde 8099: "anak adaptif" untuk seluruh pembukuan masa percobaan
/// di atas kini adalah [rungAdaptiveProxy] — percobaan adaptif
/// pertama & target pulih. Anak adaptif URI adalah angkutan adaptif
/// kedua: kemenangan di sana memulihkan FORMAT, tetapi masa
/// percobaan hanya dianggap pulih bila anak utama yang menang
/// (pertanyaan masa percobaan adalah kesehatan angkutan utama).
class LoadLadder {
  /// Anak 1 (Ronde 8099): proxy adaptif — percobaan adaptif pertama.
  static const int rungAdaptiveProxy = 0;

  /// Anak 2: URI adaptif + header — angkutan kedua format adaptif.
  static const int rungAdaptiveUri = 1;

  /// Anak 3: URI muxed itag 18 + header — penurunan format terakhir.
  static const int rungMuxedUri = 2;
  static const int rungCount = 3;

  /// Kemenangan beruntun di anak ter-demosi yang memicu masa percobaan
  /// pertama (Ronde 8093).
  static const int probeInitialThreshold = 5;

  /// Batas atas ambang masa percobaan sesudah penggandaan beruntun.
  static const int probeMaxThreshold = 40;

  /// Header pasangan aliran googlevideo: UA klien ANDROID penerbit URL + Referer asal.
  static const Map<String, String> streamHeaders = {
    'User-Agent': ResolvingAudioSource.playerUserAgent,
    'Referer': 'https://music.youtube.com/',
  };

  /// Header untuk SATU info aliran: pasangan UA–URL dihormati — info yang
  /// membawa [StreamInfo.userAgent] sendiri (jalur DIRECT-1) diambil
  /// dengan UA penerbitnya, info lain dengan UA bawaan di atas.
  static Map<String, String> headersFor(StreamInfo info) => {
        ...streamHeaders,
        if (info.userAgent != null) 'User-Agent': info.userAgent!,
      };

  static String rungLabel(int rung) => switch (rung) {
        rungAdaptiveProxy => 'proxy adaptif (ResolvingAudioSource)',
        rungAdaptiveUri => 'URI adaptif + header',
        rungMuxedUri => 'URI muxed (itag 18) + header',
        _ => 'anak $rung',
      };

  /// Resolusi URL adaptif (provider) — juga dipakai anak proxy sebagai resolusi malasnya.
  /// [stillWanted] diteruskan dari [childFor]: pemeriksaan kehendak yang
  /// dinilai ulang tepat sebelum resolusi berat dieksekusi (Ronde 8054).
  final Future<StreamInfo> Function(Track track,
      {bool Function()? stillWanted}) resolveAdaptive;

  /// Resolusi URL muxed cadangan (provider) — null bila tak tersedia.
  final Future<StreamInfo?> Function(Track track) resolveMuxed;

  /// Tag sumber (MediaItem) untuk trek.
  final Object? Function(Track track) tagFor;

  /// Apakah trek diputar dari berkas lokal (melewati tangga seluruhnya).
  final bool Function(Track track) isLocal;

  /// Berkas unduhan untuk trek (F2 Batch 2): bila ada, trek diputar dari
  /// berkas ini tanpa menyentuh tangga — berlaku juga di mode offline.
  final String? Function(Track track)? localFileFor;

  /// Kabel pemulihan penolakan (Tahap 3): dipanggil anak proxy saat URL
  /// adaptif sebuah trek ditolak edge (403 sesudah coba-ulang) dan proxy
  /// beralih ke cadangan muxed — resolver menyegarkan sesi/mengecualikan
  /// trek dari laporan ini.
  final void Function(Track track)? onAdaptiveRejected;

  /// Ronde 8093: tangga ter-demosi — pemenang lengket berpindah dari anak
  /// adaptif ke anak [toRung] lewat satu kemenangan [run]. (Demosi lewat
  /// [advance] tidak lewat sini; situs panggilnya mencatat sendiri.)
  final void Function(int toRung)? onDemoted;

  /// Ronde 8093: satu [run] menjadi masa percobaan — anak adaptif akan
  /// dicoba pertama sesudah [afterWins] kemenangan beruntun di anak
  /// ter-demosi [demotedRung].
  final void Function(int demotedRung, int afterWins)? onProbe;

  /// Ronde 8093: pemenang lengket kembali ke anak adaptif dari anak
  /// [fromRung] di dalam [run] (masa percobaan berhasil atau kemenangan
  /// rotasi alami). Pemulihan lewat [resetSticky] eksternal tidak lewat
  /// sini — jalurnya mencatat sendiri.
  final void Function(int fromRung)? onRecoveredToAdaptive;

  /// Ronde 8097: laporan format SAJIAN anak proxy — diteruskan ke
  /// setiap [ResolvingAudioSource] yang dibangun tangga ini. Anak
  /// proxy menentukan formatnya saat menyajikan byte, bukan saat
  /// dibangun; laporan ini adalah kebenaran saji yang dipakai
  /// penanda kualitas untuk mengikat label ke anak yang berbunyi.
  final void Function(Track track, StreamInfo info)? onProxyServing;

  int _sticky = rungAdaptiveProxy;

  /// Ronde 8093: kemenangan beruntun di pemenang lengket ter-demosi sejak
  /// demosi / masa percobaan gagal terakhir.
  int _probeWins = 0;

  /// Ronde 8093: ambang masa percobaan berjalan (digandakan tiap
  /// percobaan gagal, direset ke [probeInitialThreshold] tiap pulih).
  int _probeThreshold = probeInitialThreshold;

  bool _lastRunRecoveredToAdaptive = false;

  LoadLadder({
    required this.resolveAdaptive,
    required this.resolveMuxed,
    required this.tagFor,
    required this.isLocal,
    this.localFileFor,
    this.onAdaptiveRejected,
    this.onDemoted,
    this.onProbe,
    this.onRecoveredToAdaptive,
    this.onProxyServing,
  });

  /// Anak tangga pemenang sesi saat ini — titik mulai setiap pemuatan berikutnya.
  int get stickyRung => _sticky;

  /// Urutan percobaan satu pemuatan: rotasi mulai dari pemenang lengket.
  List<int> orderForAttempt() =>
      [for (var i = 0; i < rungCount; i++) (_sticky + i) % rungCount];

  /// Apakah [run] terakhir mengembalikan pemenang lengket ke anak adaptif
  /// dari anak ter-demosi (Ronde 8093) — diatur ulang di awal tiap [run].
  /// Dipakai situs preload crossfade: kemenangan masa percobaan BUKAN
  /// degradasi (anak yang menang adalah anak terbaik).
  bool get lastRunRecoveredToAdaptive => _lastRunRecoveredToAdaptive;

  /// Majukan pemenang lengket satu anak (dipakai jalur galat putar per trek).
  /// Ronde 8099: kenaikan bergerak searah prioritas baru (proxy →
  /// adaptif URI → muxed → proxy).
  int advance() {
    _sticky = (_sticky + 1) % rungCount;
    // Ronde 8093: pindah anak = hitungan masa percobaan mulai dari anak
    // baru; kembali penuh ke adaptif = keadaan percobaan bersih. Ambang
    // berjalan TIDAK direset oleh perpindahan antar anak bukan-adaptif —
    // backoff yang sudah berjalan tidak hilang karena demosi bertambah.
    // (Ronde 8099: "adaptif" di sini = anak utama rungAdaptiveProxy.)
    if (_sticky == rungAdaptiveProxy) {
      _resetProbe();
    } else {
      _probeWins = 0;
    }
    return _sticky;
  }

  /// Demosikan pemenang lengket langsung ke anak muxed ([rungMuxedUri]):
  /// dipakai pemulihan galat rentang-tengah pasca-komit agar lagu yang
  /// sudah berbunyi di jalur adaptif dibangun ulang langsung sebagai sumber muxed.
  int demoteToMuxed() {
    _sticky = rungMuxedUri;
    _probeWins = 0;
    return _sticky;
  }

  /// Kembalikan pemenang lengket ke anak adaptif (Tahap 3): dipanggil
  /// saat resolver DIRECT terbukti pulih sesudah penolakan — tanpa ini,
  /// SATU 403 transien saat muat mendemosi jalur adaptif untuk seluruh
  /// sesi proses, padahal resolver sudah sehat lagi.
  /// (Ronde 8099: anak adaptif tujuan = rungAdaptiveProxy.)
  void resetSticky() {
    _sticky = rungAdaptiveProxy;
    _resetProbe();
  }

  void _resetProbe() {
    _probeWins = 0;
    _probeThreshold = probeInitialThreshold;
  }

  void _failProbe() {
    _probeWins = 0;
    final doubled = _probeThreshold * 2;
    _probeThreshold =
        doubled > probeMaxThreshold ? probeMaxThreshold : doubled;
  }

  /// Bookkeeping kelengketan sesudah satu kemenangan [run] di anak [to]
  /// (pemenang sebelumnya [from]); [probing] = run ini masa percobaan.
  /// Ronde 8099: anak yang dibandingkan sebagai "adaptif" adalah
  /// [rungAdaptiveProxy]. Kemenangan masa percobaan di anak adaptif
  /// URI (angkutan kedua) jatuh ke cabang [probing] di bawah —
  /// format pulih, tetapi masa percobaan belum dianggap pulih
  /// (angkanya: hitungan reset + ambang ganda), persis perlakuan
  /// lama atas kemenangan bukan-adaptif-utama pada run percobaan.
  void _afterWin(int from, int to, {required bool probing}) {
    if (to == rungAdaptiveProxy) {
      if (from != rungAdaptiveProxy) {
        _lastRunRecoveredToAdaptive = true;
        onRecoveredToAdaptive?.call(from);
      }
      _resetProbe();
      return;
    }
    if (probing) {
      // Masa percobaan gugur di anak adaptif utama dan anak lain yang
      // menang: kembali ter-demosi dengan backoff berganda, tanpa loop.
      _failProbe();
      return;
    }
    if (to != from) {
      // Pindah anak bukan-adaptif-utama: hitungan mulai dari anak baru.
      _probeWins = 0;
      if (from == rungAdaptiveProxy) onDemoted?.call(to);
      return;
    }
    // Menang lagi di pemenang lengket ter-demosi yang sama.
    _probeWins++;
  }

  /// Jalankan satu pemuatan menaiki tangga: [attempt] membangun & memasang sumber
  /// untuk anak yang diberikan dan MELEMPAR bila pemasangan gagal. Berhenti di anak
  /// pertama yang berhasil (anak itu menjadi pemenang lengket) dan mengembalikan
  /// nomornya; melempar galat anak terakhir bila ketiga anak gugur.
  ///
  /// [isAbortError] (Ronde 8054): kelas galat BATAL — pembangunan yang sudah
  /// dikalahkan perintah putar lebih baru. Galat kelas ini BUKAN kegagalan
  /// anak tangga: dilempar ulang seketika tanpa menaiki anak berikutnya dan
  /// tanpa memanggil [onRungFailed]. (Sebelumnya pembangunan yang kalah
  /// tetap membakar resolusi muxed + anak proxy sebelum mati, memperpanjang
  /// antrean di belakang ketukan terbaru.)
  ///
  /// [prepareAdaptiveRetry] (Ronde 8098, butir 3 bedah adaptif): penyiap
  /// SATU coba-ulang anak adaptif dengan resolusi segar. Dipanggil saat
  /// percobaan anak adaptif gugur (bukan galat BATAL), paling banyak
  /// SATU kali per run; mengembalikan true berarti tangga mencoba anak
  /// adaptif SEKALI lagi sebelum maju ke anak berikutnya — penyiap
  /// bertanggung jawab membuang cache trek yang dibangun (agar
  /// percobaan kedua sungguh memakai resolusi baru, bukan URL yang
  /// sama) dan mencatat peristiwanya. Anak adaptif hanya dinyatakan
  /// gugur — dan [onRungFailed] hanya dipanggil, dengan galat TERAKHIR
  /// — sesudah coba-ulang ikut gugur; penghitungan demosi & masa
  /// percobaan 8093 berjalan persis seperti tanpa coba-ulang.
  /// Galat BATAL pada coba-ulang juga dilempar ulang seketika.
  /// Penyiap yang melempar dianggap menolak (tangga lanjut biasa).
  ///
  /// Ronde 8099: coba-ulang ini SENGAJA tetap terikat pada anak
  /// adaptif URI ([rungAdaptiveUri]), BUKAN anak utama baru
  /// ([rungAdaptiveProxy]). Anak proxy sudah menginternalisasi kelas
  /// coba-ulang yang sama di dalam sumbernya (403/429 ≤3× per
  /// jendela + fallback internal); coba-ulang tingkat tangga di
  /// atasnya akan menjalankan ulang seluruh tumpukan itu — penumpukan
  /// coba-ulang yang dilarang rancangan ronde ini
  /// (builds/bukti-ronde-8099/RANCANG-8099.md §3, termasuk anggaran
  /// permintaan worst-case per pembangunan di sana).
  Future<int> run({
    required Future<void> Function(int rung) attempt,
    void Function(int rung, Object error, StackTrace stackTrace)? onRungFailed,
    bool Function(Object error)? isAbortError,
    Future<bool> Function(Object error, StackTrace stackTrace)?
        prepareAdaptiveRetry,
  }) async {
    _lastRunRecoveredToAdaptive = false;
    // Ronde 8093: masa percobaan — tangga ter-demosi yang sudah menang
    // _probeThreshold kali beruntun di anak lengketnya mencoba anak
    // adaptif SEKALI di depan pada pemuatan ini; anak-anak lain menyusul
    // dalam rotasi pemenang seperti biasa.
    // (Ronde 8099: anak adaptif yang dicoba di depan = rungAdaptiveProxy.)
    final probing =
        _sticky != rungAdaptiveProxy && _probeWins >= _probeThreshold;
    final order = probing
        ? [
            rungAdaptiveProxy,
            ...orderForAttempt().where((r) => r != rungAdaptiveProxy),
          ]
        : orderForAttempt();
    if (probing) onProbe?.call(_sticky, _probeWins);
    Object? lastError;
    StackTrace? lastStack;
    // Ronde 8098: coba-ulang adaptif segar hanya SATU kali per run.
    // Ronde 8099: terikat pada anak adaptif URI (rungAdaptiveUri) di
    // posisi mana pun ia muncul dalam urutan percobaan — anak proxy
    // tidak diberi coba-ulang tingkat tangga (lihat dok run di atas).
    var adaptiveRetryUsed = false;
    for (final rung in order) {
      try {
        await attempt(rung);
        final from = _sticky;
        _sticky = rung;
        _afterWin(from, rung, probing: probing);
        return rung;
      } catch (e, st) {
        if (isAbortError?.call(e) ?? false) {
          // Galat kelas BATAL bukan bukti kesehatan anak mana pun: masa
          // percobaan TIDAK terhitung gagal — ia tetap bersenjata untuk
          // pemuatan berikutnya yang sungguh berjalan.
          Error.throwWithStackTrace(e, st);
        }
        // Ronde 8098: sebelum anak adaptif dinyatakan gugur, beri
        // penyiap kesempatan menyiapkan SATU coba-ulang resolusi
        // segar (kelas kegagalannya transien menurut bedah adaptif:
        // mengelompok menurut waktu, bukan menurut trek/URL).
        if (rung == rungAdaptiveUri &&
            prepareAdaptiveRetry != null &&
            !adaptiveRetryUsed) {
          adaptiveRetryUsed = true;
          var prepared = false;
          try {
            prepared = await prepareAdaptiveRetry(e, st);
          } catch (_) {
            // Penyiap yang gagal menyiapkan bukan kegagalan anak:
            // tangga melanjutkan alur gugur biasa dengan galat asal.
            prepared = false;
          }
          if (prepared) {
            try {
              await attempt(rung);
              final from = _sticky;
              _sticky = rung;
              _afterWin(from, rung, probing: probing);
              return rung;
            } catch (e2, st2) {
              if (isAbortError?.call(e2) ?? false) {
                Error.throwWithStackTrace(e2, st2);
              }
              // Coba-ulang ikut gugur: anak adaptif BARU dinyatakan
              // gugur sekarang, dengan galat coba-ulang sebagai
              // galat anaknya; tangga maju seperti biasa.
              lastError = e2;
              lastStack = st2;
              onRungFailed?.call(rung, e2, st2);
              continue;
            }
          }
        }
        lastError = e;
        lastStack = st;
        onRungFailed?.call(rung, e, st);
      }
    }
    // Semua anak gugur pada run masa percobaan: percobaan tetap terhitung
    // gagal (anak adaptif sungguh dicoba dan gugur) — backoff berganda.
    if (probing) _failProbe();
    Error.throwWithStackTrace(
        lastError ?? StateError('tangga muat kosong'), lastStack ?? StackTrace.current);
  }

  /// Bangun anak sumber untuk [t] pada anak tangga [rung].
  ///
  /// [strict] = trek yang menentukan keberhasilan pemasangan (trek awal jendela /
  /// subjek diagnostik): kegagalan resolusinya DILEMPAR agar tangga melihat anak ini
  /// gugur dan maju. Non-ketat (trek lanjutan jendela): kegagalan resolusi menurun
  /// diam-diam ke anak proxy untuk trek itu saja, agar satu trek buruk tidak membunuh
  /// seluruh jendela — kegagalannya akan muncul saat trek itu sendiri dimainkan
  /// (dan jalur galat putar menaikkan tangga untuknya).
  /// [stillWanted] (Ronde 8054): diteruskan ke resolusi adaptif agar
  /// pekerjaan pembangunan yang sudah dikalahkan bisa dibuang dari antrean
  /// resolusi sebelum dieksekusi. Anak proxy TIDAK menerimanya: resolusinya
  /// malas (saat byte benar-benar diambil trek itu sedang dimainkan).
  /// [onChildFormat] (Ronde 8097): laporan format anak yang dibangun
  /// — dipanggil TEPAT SEKALI pada setiap jalan kembali yang berhasil:
  /// info resolusi untuk anak URI adaptif/muxed; null untuk anak
  /// proxy (formatnya ditentukan saat menyajikan, dilaporkan lewat
  /// [onProxyServing]) dan untuk anak berkas/lokal (bukan aliran).
  /// Jalan yang MELEMPAR (anak ketat gugur) tidak melaporkan —
  /// percobaan itu mati dan catatannya tidak boleh hidup. Pemanggil
  /// (handler) mengumpulkan laporan per percobaan dan hanya mengomit
  /// milik percobaan yang MENANG ke buku format pemenang.
  Future<AudioSource> childFor(Track t, int rung,
      {bool strict = false,
      bool Function()? stillWanted,
      void Function(StreamInfo? info)? onChildFormat}) async {
    final downloaded = localFileFor?.call(t);
    if (downloaded != null) {
      onChildFormat?.call(null);
      return AudioSource.uri(Uri.file(downloaded), tag: tagFor(t));
    }
    if (isLocal(t)) {
      onChildFormat?.call(null);
      return AudioSource.uri(Uri.parse(t.playableRef), tag: tagFor(t));
    }
    switch (rung) {
      case rungAdaptiveUri:
        try {
          final resolving = resolveAdaptive(t, stillWanted: stillWanted);
          final info = await (strict
              ? resolving
              : resolving.timeout(LoadingWatchdog.suspectThreshold));
          onChildFormat?.call(info);
          return AudioSource.uri(Uri.parse(info.url),
              headers: headersFor(info), tag: tagFor(t));
        } catch (e) {
          if (strict) rethrow;
          onChildFormat?.call(null);
          return _proxyChild(t, stillWanted: stillWanted);
        }
      case rungMuxedUri:
        StreamInfo? info;
        Object? muxError;
        try {
          final resolving = resolveMuxed(t);
          info = await (strict
              ? resolving
              : resolving.timeout(LoadingWatchdog.suspectThreshold));
        } catch (e) {
          muxError = e;
        }
        if (info != null) {
          onChildFormat?.call(info);
          return AudioSource.uri(Uri.parse(info.url),
              headers: headersFor(info), tag: tagFor(t));
        }
        if (strict) {
          throw StateError('aliran muxed tidak tersedia untuk "${t.title}"'
              '${muxError != null ? ': $muxError' : ''}');
        }
        onChildFormat?.call(null);
        return _proxyChild(t, stillWanted: stillWanted);
      default: // rungAdaptiveProxy — anak proxy tidak pernah melempar
        // saat bangun (resolusinya malas); kegagalannya muncul saat muat.
        onChildFormat?.call(null);
        return _proxyChild(t, stillWanted: stillWanted);
    }
  }

  AudioSource _proxyChild(Track t, {bool Function()? stillWanted}) =>
      ResolvingAudioSource(
        t,
        () => resolveAdaptive(t, stillWanted: stillWanted),
        resolveFallback: () => resolveMuxed(t),
        tag: tagFor(t),
        onPrimaryRejected:
            onAdaptiveRejected == null ? null : () => onAdaptiveRejected!(t),
        onServingFormat: onProxyServing == null
            ? null
            : (info) => onProxyServing!(t, info),
      );
}
