import 'dart:math' as math;

import '../domain/models.dart';
import '../services/local_files.dart';

/// Matematika normalisasi dari metadata (Ronde 8103, C2) — MURNI,
/// diuji unit. Rumah bersama bagi handler (penerapan gain) dan
/// estimator (gerbang lingkup): tidak mengimpor keduanya, jadi
/// tidak ada siklus.
///
/// Semantik sumber (pola rujukan Metrolist/Auralys terkoreksi):
/// `perceptualLoudnessDb` adalah kenyaringan terukur trek dalam
/// LUFS (absolut); `loudnessDb` relatif terhadap rujukan −7 LUFS.

/// Target kenyaringan normalisasi metadata (LUFS): trek katalog
/// ditarik ke sekitar angka ini. Bawaan BALANCED pada pola
/// rujukan — menyisakan ruang kepala agar potongan menjadi pekerja
/// utama, sesuai sifat jalur volume Clai yang atenuasi-relatif
/// (vonis audit T4, bukti-kresek-2).
const kNormalizationTargetLufs = -14.0;

/// Rujukan bidang `loudnessDb` sumber: nilai itu relatif terhadap
/// −7 LUFS, jadi kenyaringan absolutnya = loudnessDb + rujukan ini.
const kLoudnessDbReferenceLufs = -7.0;

/// Jepit gain metadata (dB): potongan maks −15 dB, naik maks +3 dB.
/// Asimetris disengaja — metadata tidak membawa true-peak, jadi
/// boost besar tidak bisa dibuktikan aman dari clipping.
const kMetadataGainMinDb = -15.0;
const kMetadataGainMaxDb = 3.0;

/// Kenyaringan terukur satu trek (LUFS) dari metadata sumber.
/// `perceptualLoudnessDb` selalu menang; `loudnessDb` dikonversi
/// lewat rujukannya. Null bila keduanya absen — trek itu tidak
/// punya data dan TIDAK dinormalisasi (jujur absen, bukan tebakan).
double? measuredLufsFromMetadata({
  double? loudnessDb,
  double? perceptualLoudnessDb,
}) {
  if (perceptualLoudnessDb != null) return perceptualLoudnessDb;
  if (loudnessDb != null) return loudnessDb + kLoudnessDbReferenceLufs;
  return null;
}

/// Faktor gain linear dari kenyaringan terukur: target − terukur,
/// dijepit [kMetadataGainMinDb, kMetadataGainMaxDb]. Null bila
/// [measuredLufs] null.
double? gainFromMetadataLoudness(double? measuredLufs) {
  if (measuredLufs == null) return null;
  final gainDb = (kNormalizationTargetLufs - measuredLufs)
      .clamp(kMetadataGainMinDb, kMetadataGainMaxDb);
  return math.pow(10, gainDb / 20).toDouble();
}

/// Faktor gain metadata untuk satu catatan format: null bila
/// catatan null atau tak membawa loudness.
double? metadataGainFor(StreamInfo? info) {
  if (info == null) return null;
  return gainFromMetadataLoudness(measuredLufsFromMetadata(
    loudnessDb: info.loudnessDb,
    perceptualLoudnessDb: info.perceptualLoudnessDb,
  ));
}

/// Apakah kenyaringan kunci ini boleh DIUKUR dari RMS Visualizer:
/// hanya berkas lokal. Trek katalog memakai metadata sumber —
/// mengukurnya dari RMS adalah akar gain bias lintas-trek pada
/// utang audit T4.
bool loudnessMeasurableFor(TrackKey key) =>
    key.providerId == LocalFilesService.providerId;
