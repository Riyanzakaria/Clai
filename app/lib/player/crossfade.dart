import 'dart:math' as math;

/// Matematika transisi audio (F2, ADR-002) — murni & teruji.
///
/// Crossfade memakai kurva equal-power (cosinus/sinus): pada tengah transisi
/// kedua lagu masing-masing berbunyi pada 0,707 (≈ −3 dB), sehingga kenyaringan
/// gabungan tetap rata — crossfade linear (0,5 + 0,5) justru terdengar menciut
/// di tengah karena daya gabungan turun.
({double outgoing, double incoming}) crossfadeVolumes(double t) {
  final c = t.clamp(0.0, 1.0);
  return (
    outgoing: math.cos(c * math.pi / 2),
    incoming: math.sin(c * math.pi / 2),
  );
}

/// Perataan gain normalisasi: interpolasi linear dari [from] ke [to] selama
/// [duration]; di luar rentang dijepit ke ujung (tanpa klik volume).
double smoothGain(double from, double to, Duration elapsed, Duration duration) {
  if (duration <= Duration.zero) return to;
  final t = (elapsed.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  return from + (to - from) * t;
}

/// Jeda transisi gapless (ms): dari peristiwa completed trek lama sampai
/// indeks pemutar berpindah ke trek baru. Diukur di handler & dicatat ke log
/// insiden — gerbang PRD ≤ 50 ms dibuktikan angka, bukan perasaan.
int? transitionGapMs(DateTime? completedAt, DateTime nextStartedAt) {
  if (completedAt == null) return null;
  return nextStartedAt.difference(completedAt).inMilliseconds;
}

/// Keputusan COBA-ULANG preload crossfade (Ronde 8105, B-P1 — murni).
///
/// Bukti bangku 8105 §2: preload WIRO gagal sekali di jendela gangguan
/// (403/pesawat) dan TAK PERNAH dicoba lagi sebelum batas — kunci gagal
/// (`_xfPreloadFailedKey`) hanya dibersihkan `_xfPlayCurrent` sesudah
/// batas, jadi satu percobaan per kepala. Aturannya: coba ulang HANYA
/// bila kepala yang gagal MASIH kepala saat ini, anggaran percobaan
/// belum habis (maks [maxRetries] coba-ulang per kepala), sudah cukup
/// lama sejak kegagalan terakhir ([retryDelayMs] — resolusi butuh waktu
/// dan badai 403 transien sembuh dengan jeda), DAN sisa waktu masih
/// cukup untuk ramp ([rampMs] + 2 dtk — coba-ulang yang tiba sesudah
/// jendela ramp tak lagi berguna; jalur cadangan yang menangani).
/// Percobaan PERTAMA bukan urusan predikat ini (gerbangnya di _xfTick:
/// sisa ≤ ramp + 10 dtk dan kunci gagal bukan kepala ini).
bool preloadRetryDue({
  required Object? failedKey,
  required Object headKey,
  required int retryCount,
  required int? msSinceFailure,
  required int remainingMs,
  required int rampMs,
  int maxRetries = 3,
  int retryDelayMs = 4000,
}) {
  if (failedKey != headKey) return false;
  if (retryCount >= maxRetries) return false;
  if (msSinceFailure == null || msSinceFailure < retryDelayMs) return false;
  if (remainingMs < rampMs + 2000) return false;
  return true;
}

/// Keputusan PANASKAN resolusi kepala gapless berikut (Ronde 8105,
/// B-P3 — murni).
///
/// Bukti bangku 8105 §3: anak malas WIRO gagal resolusi saat disisipkan
/// di pemadaman, batas maju ke anak yang belum siap, pemain diam 28 dtk
/// lalu lewati. Anak malas hanya teresolusi saat diminta byte (batas) —
/// jadi saat sisa trek berjalan ≤ [warmWindowMs], resolusi kepala
/// berikut dipanaskan lebih awal (dan dicoba lagi terjadwal bila gagal,
/// disiplin yang sama dengan B-P1). Aturannya: hanya di jendela
/// pemanas, hanya bila belum ada pemanas yang segar berhasil
/// ([successFreshMs] — resolusi yang baru berhasil tak perlu diulang),
/// anggaran percobaan belum habis, dan jeda antar percobaan cukup
/// ([retryDelayMs]). Percobaan yang sedang berjalan ditahan pemanggil
/// (bukan predikat ini).
bool gaplessPrewarmDue({
  required int retryCount,
  required int? msSinceLastAttempt,
  required int? msSinceLastSuccess,
  required int remainingMs,
  int maxRetries = 3,
  int retryDelayMs = 4000,
  int warmWindowMs = 20000,
  int successFreshMs = 30000,
}) {
  if (remainingMs <= 0 || remainingMs > warmWindowMs) return false;
  if (msSinceLastSuccess != null && msSinceLastSuccess < successFreshMs) {
    return false;
  }
  if (retryCount >= maxRetries) return false;
  if (msSinceLastAttempt != null && msSinceLastAttempt < retryDelayMs) {
    return false;
  }
  return true;
}
