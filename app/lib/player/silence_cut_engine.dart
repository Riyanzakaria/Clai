import '../domain/models.dart';
import 'silence_plan.dart';

/// Mesin potong hening berjalan (Ronde C4) — keadaan per trek berjalan
/// yang digerakkan handler.
///
/// DIBUAT UNTUK: menjalankan rencana potong sebagai lompat posisi di
/// atas mesin putar yang ada. LOGIKA: rencana diindeks per TrackKey;
/// kepala diterapkan sekali per instans trek; daerah tengah/ekor hanya
/// menembak pada lintas-masuk oleh putar (predikat murni di
/// silence_plan); galat berulang (≥3 satu sesi) mematikan mesin sampai
/// aplikasi dibuka lagi. HASIL: potongan yang konsisten dan gagal-aman
/// — mesin ini tidak pernah menghentikan musik.
class SilenceCutEngine {
  TrackKey? key;
  Track? track;
  List<SilenceRegion> regions = const [];
  String source = 'kosong';

  /// Kepala sudah diterapkan untuk instans trek berjalan ini.
  bool headApplied = false;

  /// Daerah tengah/ekor yang sudah ditembak untuk instans ini (satu
  /// daerah tidak menembak dua kali walau posisi berputar di tepinya).
  final Set<int> firedRegionStarts = {};

  /// Awal ekor yang log `potong-hening` crossfade-nya sudah diterbitkan
  /// untuk instans ini (Paket C Butir 3). SENGAJA terpisah dari
  /// [firedRegionStarts]: penanda itu milik predikat lintas-masuk
  /// [feed] — memakainya untuk log crossfade akan membungkam jalur
  /// gapless pada instans yang sama secara keliru (ramp bisa dibatalkan
  /// lewat [_xfCancelPreload] di handler, atau mode berganti, dan ekor
  /// saat itu tetap harus bisa menembak lewat seek gapless). Penanda
  /// ini hanya menggerbangi emisi log crossfade, tidak pernah dibaca
  /// [feed].
  final Set<int> xfTailLoggedStarts = {};

  int errorCount = 0;
  bool disabledByErrors = false;

  int? _prevMs;
  DateTime? _prevAt;

  bool get active => !disabledByErrors && regions.isNotEmpty;

  SilenceRegion? get headRegion {
    for (final r in regions) {
      if (r.kind == SilenceKind.head) return r;
    }
    return null;
  }

  SilenceRegion? get tailRegion {
    for (final r in regions) {
      if (r.kind == SilenceKind.tail) return r;
    }
    return null;
  }

  /// Pasang rencana untuk trek berjalan baru; pelacak posisi direset
  /// (instans baru — kepala boleh menembak lagi).
  void install(Track t, List<SilenceRegion> plan, String planSource) {
    key = t.key;
    track = t;
    regions = plan;
    source = planSource;
    headApplied = false;
    firedRegionStarts.clear();
    xfTailLoggedStarts.clear();
    _prevMs = null;
    _prevAt = null;
  }

  void clear() {
    key = null;
    track = null;
    regions = const [];
    source = 'kosong';
    headApplied = false;
    firedRegionStarts.clear();
    xfTailLoggedStarts.clear();
    _prevMs = null;
    _prevAt = null;
  }

  /// Klaim emisi log `potong-hening` ekor untuk jalur crossfade
  /// (Paket C Butir 3): mengembalikan baris log berformat PERSIS
  /// jalur gapless (`"<judul>": tail <mulai>-<selesai> ms (<sumber>)`)
  /// tepat sekali per instans trek, atau null bila tidak ada emisi.
  ///
  /// Emisi hanya sah bila rencana aktif punya ekor DAN akhir efektif
  /// sungguh lebih awal dari durasi mentah ([rawDurationMs]) — ekor
  /// yang awalnya >= durasi mentah tidak memendekkan apa pun, jadi
  /// klaim null di sana TIDAK menandai penanda (durasi mentah yang
  /// lebih panjang pada detak lain tetap bisa mengklaim). Panggilan
  /// kedua untuk instans yang sama mengembalikan null. Keputusan ini
  /// murni keadaan mesin: kapan memanggilnya (hanya pada komitmen
  /// ramp berbasis akhir efektif) adalah keputusan handler.
  String? claimCrossfadeTailLog(int rawDurationMs) {
    if (!active) return null;
    final tail = tailRegion;
    final t = track;
    if (tail == null || t == null) return null;
    if (tail.startMs >= rawDurationMs) return null;
    if (!xfTailLoggedStarts.add(tail.startMs)) return null;
    return '"${t.title}": tail ${tail.startMs}-${tail.endMs} ms ($source)';
  }

  /// Catat galat aksi mesin; true bila mesin kini mati (≥3 galat sesi).
  bool registerError() {
    errorCount++;
    if (errorCount >= 3) disabledByErrors = true;
    return disabledByErrors;
  }

  /// Selaraskan pelacak posisi tanpa menilai (dipakai sesudah seek
  /// pengguna / seek mesin sendiri / ganti trek).
  void syncPosition(int posMs) {
    _prevMs = posMs;
    _prevAt = DateTime.now();
  }

  /// Satu sampel pemantau (200 ms). Mengembalikan daerah yang harus
  /// dipotong sekarang, atau null. Pelacak selalu maju.
  SilenceRegion? feed(int posMs) {
    final prev = _prevMs;
    final prevAt = _prevAt;
    _prevMs = posMs;
    _prevAt = DateTime.now();
    if (prev == null || prevAt == null || !active) return null;
    final elapsed = DateTime.now().difference(prevAt).inMilliseconds;
    for (final r in regions) {
      if (r.kind == SilenceKind.head) continue;
      if (firedRegionStarts.contains(r.startMs)) continue;
      if (silenceCrossingFires(
        prevMs: prev,
        nowMs: posMs,
        elapsedMs: elapsed,
        region: r,
      )) {
        return r;
      }
    }
    return null;
  }
}
