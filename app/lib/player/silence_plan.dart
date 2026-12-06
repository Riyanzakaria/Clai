import 'dart:convert';
import 'dart:typed_data';

/// Rencana potong hening (Ronde C4) — logika MURNI, teruji unit.
///
/// DIBUAT UNTUK: memutuskan daerah hening mana yang aman dipotong dari
/// satu trek. LOGIKA: deteksi atas larik jendela RMS dBFS per 100 ms
/// (dari dekode natif) dengan ambang + durasi minimum per kepekaan,
/// bantalan yang mempertahankan serangan bunyi, dan pagar penolakan;
/// ajaran pengguna yang ada selalu menang mutlak atas deteksi.
/// HASIL: daftar daerah [mulaiMs, selesaiMs] berkind kepala/tengah/ekor
/// yang dijalankan mesin potong sebagai lompat posisi.

enum SilenceKind { head, middle, tail }

class SilenceRegion {
  final int startMs;
  final int endMs;
  final SilenceKind kind;
  const SilenceRegion({
    required this.startMs,
    required this.endMs,
    required this.kind,
  });

  int get lengthMs => endMs - startMs;

  Map<String, Object?> toJson() => {'s': startMs, 'e': endMs, 'k': kind.name};

  static SilenceRegion? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final s = raw['s'];
    final e = raw['e'];
    final k = raw['k'];
    if (s is! num || e is! num || k is! String) return null;
    final kind = SilenceKind.values.asNameMap()[k];
    if (kind == null) return null;
    final start = s.toInt();
    final end = e.toInt();
    if (start < 0 || end <= start) return null;
    return SilenceRegion(startMs: start, endMs: end, kind: kind);
  }

  @override
  bool operator ==(Object other) =>
      other is SilenceRegion &&
      other.startMs == startMs &&
      other.endMs == endMs &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(startMs, endMs, kind);

  @override
  String toString() => 'SilenceRegion($kind $startMs-$endMs)';
}

enum SilenceSensitivity { low, medium, high }

extension SilenceSensitivityParams on SilenceSensitivity {
  double get thresholdDb => switch (this) {
    SilenceSensitivity.low => -50,
    SilenceSensitivity.medium => -45,
    SilenceSensitivity.high => -40,
  };

  int get minSilenceMs => switch (this) {
    SilenceSensitivity.low => 2500,
    SilenceSensitivity.medium => 1500,
    SilenceSensitivity.high => 1000,
  };

  String get prefValue => name;

  static SilenceSensitivity fromPref(String? v) =>
      SilenceSensitivity.values.asNameMap()[v] ?? SilenceSensitivity.medium;
}

/// Hasil deteksi: [rejectedReason] terisi (dan [regions] kosong) bila
/// rencana ditolak pagar keselamatan.
class SilenceDetection {
  final List<SilenceRegion> regions;
  final String? rejectedReason;
  const SilenceDetection(this.regions, this.rejectedReason);
  bool get rejected => rejectedReason != null;
  int get totalCutMs => regions.fold(0, (a, r) => a + r.lengthMs);
}

/// Bantalan yang dipertahankan (RANCANG §2).
const int kSilenceHeadPadMs = 200;
const int kSilenceTailPadMs = 200;
const int kSilenceMiddlePadMs = 150;
const int kSilenceMiddleMinEffectiveMs = 400;
const double kSilenceMaxCutFraction = 0.40;
const int kSilenceWindowMs = 100;

/// Deteksi daerah potong dari larik jendela dBFS per 100 ms.
///
/// Rentang hening = jendela berurutan ≤ ambang, dengan toleransi SATU
/// jendela liar di atas ambang di tengah rentang (dropout dekode) —
/// jendela liar di tepi rentang tidak memperpanjang rentang.
SilenceDetection detectSilencePlan(
  List<double> windowsDb,
  SilenceSensitivity sensitivity,
) {
  final n = windowsDb.length;
  if (n == 0) return const SilenceDetection([], 'berkas kosong');
  final durationMs = n * kSilenceWindowMs;
  final threshold = sensitivity.thresholdDb;
  final silent = [for (final db in windowsDb) db <= threshold];

  // Rentang hening mentah [awalIdx, akhirIdxInklusif].
  final ranges = <(int, int)>[];
  var i = 0;
  while (i < n) {
    if (!silent[i]) {
      i++;
      continue;
    }
    var last = i;
    var wildUsed = false;
    var j = i + 1;
    while (j < n) {
      if (silent[j]) {
        last = j;
        j++;
        continue;
      }
      // Satu jendela liar ditoleransi HANYA bila sesudahnya hening lagi.
      if (!wildUsed && j + 1 < n && silent[j + 1]) {
        wildUsed = true;
        j++;
        continue;
      }
      break;
    }
    ranges.add((i, last));
    i = last + 1;
  }

  // Seluruh trek hening → ditolak (kemungkinan berkas rusak/dekoder nol).
  if (ranges.length == 1 && ranges.first.$1 == 0 && ranges.first.$2 == n - 1) {
    return const SilenceDetection([], 'seluruh trek hening');
  }

  final regions = <SilenceRegion>[];
  for (final (start, last) in ranges) {
    final rangeMs = (last - start + 1) * kSilenceWindowMs;
    if (rangeMs < sensitivity.minSilenceMs) continue;
    if (start == 0) {
      // Kepala: potong berhenti 200 ms SEBELUM bunyi pertama.
      final firstSoundMs = (last + 1) * kSilenceWindowMs;
      final end = firstSoundMs - kSilenceHeadPadMs;
      if (end > 0) {
        regions.add(
          SilenceRegion(startMs: 0, endMs: end, kind: SilenceKind.head),
        );
      }
    } else if (last == n - 1) {
      // Ekor: potong mulai 200 ms SESUDAH bunyi terakhir.
      final lastSoundMs = start * kSilenceWindowMs;
      final begin = lastSoundMs + kSilenceTailPadMs;
      if (begin < durationMs) {
        regions.add(
          SilenceRegion(
            startMs: begin,
            endMs: durationMs,
            kind: SilenceKind.tail,
          ),
        );
      }
    } else {
      // Tengah: 150 ms dipertahankan di kedua sisi; sisa efektif
      // < 400 ms tidak dipotong.
      final s = start * kSilenceWindowMs + kSilenceMiddlePadMs;
      final e = (last + 1) * kSilenceWindowMs - kSilenceMiddlePadMs;
      if (e - s >= kSilenceMiddleMinEffectiveMs) {
        regions.add(
          SilenceRegion(startMs: s, endMs: e, kind: SilenceKind.middle),
        );
      }
    }
  }

  final total = regions.fold(0, (a, r) => a + r.lengthMs);
  if (total > kSilenceMaxCutFraction * durationMs) {
    return const SilenceDetection([], 'total potong melebihi 40% durasi');
  }
  return SilenceDetection(regions, null);
}

// ---------- kuantisasi jendela (DB v12: int8 dB per 100 ms) ----------

/// Jepit dB ke int8 dalam rentang [-96, 0].
int quantizeWindowDb(double db) {
  if (db.isNaN) return -96;
  final r = db.round();
  if (r < -96) return -96;
  if (r > 0) return 0;
  return r;
}

/// Larik jendela dB → blob byte int8 bertanda (dua komplemen per byte).
Uint8List encodeWindowsDb(List<double> windowsDb) {
  final out = Uint8List(windowsDb.length);
  for (var i = 0; i < windowsDb.length; i++) {
    out[i] = quantizeWindowDb(windowsDb[i]) & 0xFF;
  }
  return out;
}

/// Blob byte int8 → larik jendela dB (pulang-pergi persis untuk nilai
/// yang sudah terkuantisasi).
List<double> decodeWindowsDb(Uint8List bytes) {
  return [for (final b in bytes) (b > 127 ? b - 256 : b).toDouble()];
}

// ---------- resolusi ajaran (aturan mutlak RANCANG §4) ----------

class EffectiveSilencePlan {
  final List<SilenceRegion> regions;

  /// 'otomatis' | 'ajaran' | 'bebas' | 'rusak' | 'kosong'
  final String source;
  final bool teachingCorrupted;
  const EffectiveSilencePlan(
    this.regions,
    this.source, {
    this.teachingCorrupted = false,
  });
}

/// Resolusi rencana efektif: ajaran ada → ajaran menang mutlak
/// (bebas = kosong; manual = persis daerahnya); ajaran rusak →
/// KOSONG + penanda rusak (TIDAK PERNAH jatuh ke otomatis); tanpa
/// ajaran → rencana otomatis.
EffectiveSilencePlan resolveEffectivePlan({
  required String? teachingMode,
  required String? teachingRegionsJson,
  required List<SilenceRegion> autoRegions,
}) {
  if (teachingMode == null) {
    return EffectiveSilencePlan(
      autoRegions,
      autoRegions.isEmpty ? 'kosong' : 'otomatis',
    );
  }
  if (teachingMode == 'bebas') {
    return const EffectiveSilencePlan([], 'bebas');
  }
  if (teachingMode == 'manual') {
    try {
      final raw = jsonDecode(teachingRegionsJson ?? '[]');
      if (raw is! List) {
        return const EffectiveSilencePlan([], 'rusak', teachingCorrupted: true);
      }
      final regions = <SilenceRegion>[];
      for (final e in raw) {
        final r = SilenceRegion.tryFromJson(e);
        if (r == null) {
          return const EffectiveSilencePlan(
            [],
            'rusak',
            teachingCorrupted: true,
          );
        }
        regions.add(r);
      }
      return EffectiveSilencePlan(regions, 'ajaran');
    } catch (_) {
      return const EffectiveSilencePlan([], 'rusak', teachingCorrupted: true);
    }
  }
  // Mode tak dikenal = ajaran rusak.
  return const EffectiveSilencePlan([], 'rusak', teachingCorrupted: true);
}

String encodeRegionsJson(List<SilenceRegion> regions) =>
    jsonEncode([for (final r in regions) r.toJson()]);

// ---------- predikat pemantau (RANCANG §3) ----------

/// Potong tengah/ekor menembak HANYA bila posisi MELINTAS masuk daerah
/// karena diputar: posisi sebelumnya sebelum awal daerah, posisi kini
/// di dalam daerah, dan jarak tempuh posisi sebanding waktu berlalu
/// (lompatan yang jauh lebih besar = seek pengguna — hanya menyelaraskan
/// pelacak, tidak menembak). Posisi yang sudah di dalam daerah sejak
/// awal (prevMs ≥ awal) tidak pernah menembak.
bool silenceCrossingFires({
  required int prevMs,
  required int nowMs,
  required int elapsedMs,
  required SilenceRegion region,
}) {
  if (prevMs >= region.startMs) return false;
  if (nowMs < region.startMs || nowMs >= region.endMs) return false;
  final travelled = nowMs - prevMs;
  // Toleransi 600 ms di atas waktu berlalu untuk jitter timer/pemain.
  if (travelled > elapsedMs + 600) return false;
  return true;
}
