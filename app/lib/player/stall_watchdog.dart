/// Pengawas posisi macet (Blueprint 4.3, Sapuan D-09) — logika murni.
///
/// Aturan: pemutar mengaku SEDANG MEMUTAR, keadaan proses `ready` (di luar
/// buffering/loading), tetapi posisi tidak maju selama lebih dari
/// [stallThreshold] → aliran macet dan jalur pemulihan L-10 harus berjalan.
/// Sebelum sapuan, satu-satunya pemicu pemulihan adalah galat pemutar —
/// aliran yang menggantung senyap (koneksi mati di tengah tanpa galat)
/// membuat lagu "berputar" selamanya tanpa suara dan tanpa pemulihan.
class StallWatchdog {
  static const stallThreshold = Duration(seconds: 4);

  int? _lastPositionMs;
  DateTime? _lastAdvanceAt;
  bool _firedForStall = false;

  /// Beri makan satu sampel. Kembalikan true TEPAT SEKALI per episode macet
  /// (episode berakhir saat posisi maju lagi atau keadaan berubah).
  bool feed({
    required bool playing,
    required bool ready,
    required int positionMs,
    required DateTime now,
  }) {
    if (!playing || !ready) {
      _lastPositionMs = positionMs;
      _lastAdvanceAt = now;
      _firedForStall = false;
      return false;
    }
    if (_lastPositionMs == null || positionMs != _lastPositionMs) {
      _lastPositionMs = positionMs;
      _lastAdvanceAt = now;
      _firedForStall = false;
      return false;
    }
    if (_firedForStall) return false;
    final since = _lastAdvanceAt;
    if (since != null && now.difference(since) > stallThreshold) {
      _firedForStall = true;
      return true;
    }
    return false;
  }

  void reset() {
    _lastPositionMs = null;
    _lastAdvanceAt = null;
    _firedForStall = false;
  }
}

/// Keputusan refresh URL proaktif (PRD 5.4, Sapuan D-08) — murni.
///
/// Untuk trek hingga [maxAhead] posisi di depan trek berjalan: bila URL
/// tercache-nya tersisa valid kurang dari [threshold], segarkan SEKARANG
/// (buang cache + resolusi ulang) agar perpindahan lagu tidak membayar
/// resolusi di titik putar — sebelumnya penyegaran hanya reaktif sesudah
/// galat, persis di momen pengguna mendengar jeda.
bool shouldProactivelyRefresh(Duration? remaining, {int thresholdMinutes = 30}) {
  if (remaining == null) return false; // belum tercache: jalur normal yang mengurus
  if (remaining.isNegative) return false; // sudah kedaluwarsa: cachedStream menolaknya sendiri
  return remaining < Duration(minutes: thresholdMinutes);
}

/// Gerbang tembakan refresh proaktif (Ronde 8098, butir 4 bedah
/// adaptif) — murni. [shouldProactivelyRefresh] saja terbukti tidak
/// cukup: selama sisa hidup URL berada di bawah ambang tetapi cache
/// memori resolver masih melayani URL yang SAMA (ia hanya menolak
/// sisa <30 dtk), setiap detak pengawas (±20 dtk) menembak
/// "penyegaran" yang menulis ulang URL yang sama tanpa memperpanjang
/// hidup apa pun — badai refresh pada log bangku bedah (hitungan
/// sisa berjalan 6→2 menit, tembakan tidak berhenti).
///
/// Kini satu instans URL hanya boleh dicoba segarkan SATU kali:
/// [attemptedUrl] adalah URL yang terakhir sudah ditempatkan
/// percobaan penyegarannya oleh penjadwal. Pengecualian jendela
/// akhir: bila sisa hidup sudah ≤30 dtk (lantai layan cache memori),
/// resolusi ulang berikutnya SUNGGUH menghasilkan URL baru karena
/// cache memori menolak melayani instans lama — percobaan diizinkan
/// lagi, dan begitu URL baru tiba sisa hidupnya melompat jauh di
/// atas ambang sehingga gerbang sisa-hidup menutup sendiri.
bool shouldAttemptProactiveRefresh({
  required Duration? remaining,
  required String? currentUrl,
  required String? attemptedUrl,
  int thresholdMinutes = 30,
}) {
  if (!shouldProactivelyRefresh(remaining,
      thresholdMinutes: thresholdMinutes)) {
    return false;
  }
  if (currentUrl != null && attemptedUrl == currentUrl) {
    return remaining != null && remaining <= const Duration(seconds: 30);
  }
  return true;
}
