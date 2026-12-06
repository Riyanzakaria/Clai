import 'dart:convert';

/// AutoEQ (Ronde C3) — logika MURNI, teruji unit.
///
/// DIBUAT UNTUK: menyeimbangkan warna suara tiap trek secara otomatis
/// tanpa pengguna menyentuh slider. LOGIKA: gain tiap pita = selisih
/// energi pita itu (dB, dari analisis natif per pita pada lintasan
/// dekode yang sama dengan analisis hening) menuju rata-rata spektrum
/// trek itu sendiri, dijepit ±600 mB (±6 dB) dan dibulatkan ke
/// kelipatan 10 mB; resolusi kurva efektif mengikuti RANCANG-C3 §6 —
/// induk mati → mati; auto menyala + kurva segar + frekuensi cocok →
/// otomatis; selain itu → manual. HASIL: spektrum antar-trek lebih
/// rata, kenyaringan tidak diganggu (urusan C2 tetap di volume), dan
/// pengguna selalu bisa mengambil alih secara manual.

/// Batas jepit gain AutoEQ (RANCANG-C3 §3): ±6 dB dalam millibel.
const int kAutoEqMaxGainMb = 600;

/// Langkah pembulatan gain AutoEQ (RANCANG-C3 §3): kelipatan 10 mB.
const int kAutoEqStepMb = 10;

/// Hitung gain per pita dari energi pita [bandDb] (dB per pita).
///
/// Sasaran = rata-rata [bandDb]; gain_b = jepit(sasaran − bandDb_b,
/// −600, +600) mB, dibulatkan ke kelipatan 10 mB terdekat.
/// Daftar kosong → daftar kosong.
List<int> computeAutoEqGainsMb(List<double> bandDb) {
  if (bandDb.isEmpty) return const [];
  final target = bandDb.reduce((a, b) => a + b) / bandDb.length;
  return [
    for (final db in bandDb)
      () {
        final rawMb = (target - db) * 100;
        final clamped = rawMb.clamp(
          -kAutoEqMaxGainMb.toDouble(),
          kAutoEqMaxGainMb.toDouble(),
        );
        final rounded = (clamped / kAutoEqStepMb).round() * kAutoEqStepMb;
        return rounded.clamp(-kAutoEqMaxGainMb, kAutoEqMaxGainMb);
      }(),
  ];
}

/// Kurva AutoEQ tersimpan untuk satu trek: gain per pita (mB) bersama
/// daftar frekuensi tengah (Hz) yang dipakai saat kurva dihitung —
/// kurva hanya sah untuk perangkat dengan daftar frekuensi yang
/// persis sama (RANCANG-C3 §3/§5).
class AutoEqCurve {
  final List<int> gainsMb;
  final List<int> freqsHz;
  const AutoEqCurve({required this.gainsMb, required this.freqsHz});

  /// Nama statis sesuai brief B2; delegasi ke [computeAutoEqGainsMb].
  static List<int> computeGainsMb(List<double> bandDb) =>
      computeAutoEqGainsMb(bandDb);

  Map<String, Object?> toJson() => {'gains': gainsMb, 'freqs': freqsHz};

  String toJsonString() => jsonEncode(toJson());

  static AutoEqCurve? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final g = raw['gains'];
    final f = raw['freqs'];
    if (g is! List || f is! List) return null;
    if (g.length != f.length) return null;
    final gains = <int>[];
    final freqs = <int>[];
    for (final e in g) {
      if (e is! num) return null;
      gains.add(e.toInt());
    }
    for (final e in f) {
      if (e is! num) return null;
      freqs.add(e.toInt());
    }
    return AutoEqCurve(gainsMb: gains, freqsHz: freqs);
  }

  static AutoEqCurve? tryFromJsonString(String? s) {
    if (s == null || s.isEmpty) return null;
    try {
      return tryFromJson(jsonDecode(s));
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is AutoEqCurve &&
      _intListEquals(other.gainsMb, gainsMb) &&
      _intListEquals(other.freqsHz, freqsHz);

  @override
  int get hashCode => Object.hash(Object.hashAll(gainsMb), Object.hashAll(freqsHz));

  @override
  String toString() => 'AutoEqCurve(gains: $gainsMb, freqs: $freqsHz)';
}

bool _intListEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Sumber kurva efektif hasil resolusi (RANCANG-C3 §6).
enum AutoEqSource { mati, otomatis, manual }

/// Hasil resolusi: tuple yang dikirim ke sesi (preset perangkat /
/// bandLevels) + sumbernya.
class AutoEqResolution {
  final int preset;
  final List<int> bandLevels;
  final AutoEqSource source;
  const AutoEqResolution({
    required this.preset,
    required this.bandLevels,
    required this.source,
  });
}

/// Resolusi kurva efektif untuk trek yang berbunyi (RANCANG-C3 §6):
///
/// 1. Saklar induk EQ mati → [AutoEqSource.mati] (pemanggil tidak
///    menerapkan apa pun; perilaku pra-C3 utuh).
/// 2. Auto menyala DAN [curve] ada DAN daftar frekuensinya persis
///    sama dengan [currentFreqsHz] → [AutoEqSource.otomatis]
///    (preset −1 + bandLevels = gain kurva).
/// 3. Selain itu → [AutoEqSource.manual] (keadaan manual tersimpan
///    persis seperti pra-C3).
///
/// Kesegaran sidik berkas kurva dinilai PEMANGGIL: kurva basi harus
/// diteruskan sebagai null. Resolver hanya menilai kecocokan
/// frekuensi (daftar persis sama, urutan termasuk).
class AutoEqResolver {
  static AutoEqResolution resolve({
    required bool masterEnabled,
    required bool autoEnabled,
    required AutoEqCurve? curve,
    required List<int> currentFreqsHz,
    required int manualPreset,
    required List<int> manualBands,
  }) {
    if (!masterEnabled) {
      return AutoEqResolution(
        preset: manualPreset,
        bandLevels: manualBands,
        source: AutoEqSource.mati,
      );
    }
    if (autoEnabled &&
        curve != null &&
        curve.gainsMb.isNotEmpty &&
        _intListEquals(curve.freqsHz, currentFreqsHz)) {
      return AutoEqResolution(
        preset: -1,
        bandLevels: curve.gainsMb,
        source: AutoEqSource.otomatis,
      );
    }
    return AutoEqResolution(
      preset: manualPreset,
      bandLevels: manualBands,
      source: AutoEqSource.manual,
    );
  }
}
