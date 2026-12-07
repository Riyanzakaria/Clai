/// Pengawas koherensi sesi (Ronde Bug Notifikasi, 2026-11-04) — logika murni.
///
/// Cacat yang dijaga: perintah putar menyalakan NIAT putar pada pemain yang
/// tidak punya sumber (atau sumbernya tak pernah meninggalkan keadaan idle),
/// sehingga niat itu menetap `playing=true / proses=idle` tanpa batas —
/// sesi media menerbitkan keadaan tak-koheren dan permukaan sistem (panel
/// notifikasi / dynamic island) hanya menampilkan notifikasi polos
/// "Clai sedang berjalan" tanpa metadata dan tanpa kontrol yang bekerja.
/// Terbukti di emulator dari dua pintu: (a) klik sesi media pada sesi
/// kosong, (b) pembangunan sumber sesi pulih yang gagal di semua anak
/// tangga lalu play() tetap memanggil play() pemain.
///
/// Dua bentuk ketidakkoherenan, masing-masing MELEDAK SEKALI per episode:
/// - [CoherenceFault.sourcelessIntent]: niat menyala, TIDAK ada sumber,
///   proses idle > [sourcelessThreshold]. Tidak ada jalan sah keadaan ini
///   sembuh sendiri — satu-satunya transisi sah dari "niat tanpa sumber"
///   adalah pembangunan sumber, dan pembangunan selalu mendahului niat.
/// - [CoherenceFault.stuckIdle]: niat menyala, sumber terpasang, tetapi
///   proses idle dan posisi membeku > [stuckIdleThreshold] — sumber mati
///   yang tidak pernah melempar galat (pengawas posisi macet D-09 hanya
///   menjaga keadaan `ready`, jadi bentuk ini lolos darinya).
enum CoherenceFault { none, sourcelessIntent, stuckIdle, frozenPaused }

class SessionCoherenceWatchdog {
  static const sourcelessThreshold = Duration(seconds: 4);
  static const stuckIdleThreshold = Duration(seconds: 10);

  /// Ronde Bedah Sesi: ambang beku-jeda — pemain
  /// bersumber, tidak berbunyi, posisi membeku, padahal niat putar
  /// pengguna masih aktif dan tidak ada sebab jeda yang tercatat.
  static const frozenPausedThreshold = Duration(seconds: 15);

  DateTime? _sourcelessSince;
  bool _sourcelessFired = false;
  DateTime? _idleSince;
  int? _idlePositionMs;
  bool _idleFired = false;
  DateTime? _frozenSince;
  int? _frozenPositionMs;
  bool _frozenFired = false;

  // Amendemen-2 (Faset 2): kunci pemilik akumulasi episode idle dan
  // beku. Episode berbasis posisi saja tidak bisa membedakan dua
  // trek berbeda yang sama-sama duduk di posisi yang sama (0):
  // trek mati kedua mewarisi episode trek pertama yang sudah
  // terpakai dan tidak pernah teratribusi. Bila umpan membawa
  // kunci trek yang berbeda dari kunci tersimpan, akumulasi milik
  // trek lama direset sebelum evaluasi tik ini. Pemanggil lama
  // tidak meneruskan kunci (null) → semantik warisan utuh.
  String? _idleKey;
  String? _frozenKey;

  /// Beri makan satu sampel (detak 1 detik dari handler). Kembalikan fault
  /// TEPAT SEKALI per episode; episode berakhir saat syaratnya berhenti
  /// terpenuhi (niat mati / sumber terpasang / proses bergerak / posisi maju).
  CoherenceFault feed({
    required bool intentPlaying,
    required bool hasSource,
    required bool processingIdle,
    required int positionMs,
    required DateTime now,
    // Ronde Bedah Sesi: selama pemulihan berjalan,
    // crossfade sibuk, atau pemain satunya sedang berbunyi, sesi
    // sedang DIPERBAIKI/dilayani — bukan ditinggal mati. Kedua
    // fault lama (dan beku-jeda) tidak menghitung; episode direset
    // penuh agar penghitungan mulai dari nol sesudah jendela itu.
    bool recoveryInProgress = false,
    bool xfBusy = false,
    bool otherPlayerSounding = false,
    // Ronde Bedah Sesi: niat putar eksplisit yang
    // belum dibatalkan sebab jeda apa pun + apakah proses sedang
    // loading/buffering (keadaan muat yang sah, bukan beku).
    bool playIntentActive = false,
    bool processingLoadingOrBuffering = false,
    bool loadInFlight = false,
    // Amendemen-2 (Faset 2): identitas trek terkomit saat ini.
    // Bila berbeda dari kunci pemilik akumulasi episode idle/beku,
    // akumulasi itu direset di awal umpan ini — episode adalah
    // milik trek, bukan milik posisi. Bawaan null = pemanggil
    // tidak mengunci episode (perilaku warisan byte-identik).
    String? trackKey,
  }) {
    if (trackKey != null) {
      if (_idleKey != null && _idleKey != trackKey) {
        _idleSince = null;
        _idlePositionMs = null;
        _idleFired = false;
      }
      if (_frozenKey != null && _frozenKey != trackKey) {
        _frozenSince = null;
        _frozenPositionMs = null;
        _frozenFired = false;
      }
      _idleKey = trackKey;
      _frozenKey = trackKey;
    }
    if (recoveryInProgress || xfBusy || otherPlayerSounding) {
      _resetEpisodes();
      return CoherenceFault.none;
    }
    // Cabang niat-tanpa-sumber.
    if (intentPlaying && !hasSource && processingIdle) {
      _sourcelessSince ??= now;
      if (!_sourcelessFired &&
          now.difference(_sourcelessSince!) > sourcelessThreshold) {
        _sourcelessFired = true;
        return CoherenceFault.sourcelessIntent;
      }
    } else {
      _sourcelessSince = null;
      _sourcelessFired = false;
    }
    // Cabang idle-macet-dengan-sumber.
    if (intentPlaying && hasSource && processingIdle) {
      if (_idlePositionMs != positionMs) {
        _idlePositionMs = positionMs;
        _idleSince = now;
        _idleFired = false;
      } else if (!_idleFired &&
          _idleSince != null &&
          now.difference(_idleSince!) > stuckIdleThreshold) {
        _idleFired = true;
        return CoherenceFault.stuckIdle;
      }
    } else {
      _idleSince = null;
      _idlePositionMs = null;
      _idleFired = false;
      _idleKey = null;
    }
    // Cabang beku-jeda: niat putar aktif, sumber ada,
    // pemain TIDAK berbunyi, proses bukan loading/buffering, dan
    // posisi membeku > [frozenPausedThreshold]. Sebab jeda apa pun
    // yang tercatat mematikan niat di handler (playIntentActive
    // false), jadi jeda sah tidak pernah sampai ke cabang ini.
    if (playIntentActive &&
        hasSource &&
        !intentPlaying &&
        !processingLoadingOrBuffering &&
        !loadInFlight) {
      if (_frozenPositionMs != positionMs) {
        _frozenPositionMs = positionMs;
        _frozenSince = now;
        _frozenFired = false;
      } else if (!_frozenFired &&
          _frozenSince != null &&
          now.difference(_frozenSince!) > frozenPausedThreshold) {
        _frozenFired = true;
        return CoherenceFault.frozenPaused;
      }
    } else {
      _frozenSince = null;
      _frozenPositionMs = null;
      _frozenFired = false;
      _frozenKey = null;
    }
    return CoherenceFault.none;
  }

  void _resetEpisodes() {
    _sourcelessSince = null;
    _sourcelessFired = false;
    _idleSince = null;
    _idlePositionMs = null;
    _idleFired = false;
    _idleKey = null;
    _frozenSince = null;
    _frozenPositionMs = null;
    _frozenFired = false;
    _frozenKey = null;
  }

  void reset() => _resetEpisodes();
}
