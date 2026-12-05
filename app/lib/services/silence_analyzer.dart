import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../domain/models.dart';
import '../player/autoeq_curve.dart';
import '../player/silence_plan.dart';
import 'observability.dart';

/// Layanan analisis hening (Ronde C4).
///
/// DIBUAT UNTUK: mengukur hening trek berberkas dengan dekode sungguhan
/// (kanal natif `clai/silence`: MediaExtractor + MediaCodec, RMS dBFS
/// per jendela 100 ms). LOGIKA: hasil dikuantisasi int8 dB dan disimpan
/// di DB v12 bersama sidik berkas (ukuran + mtime); sidik tak cocok →
/// analisis gugur dan trek tanpa potong sampai dianalisis ulang.
/// HASIL: rencana otomatis per trek dimuat handler TANPA dekode ulang —
/// mengubah kepekaan hanya menghitung ulang dari jendela tersimpan.
/// Kegagalan apa pun dicatat (`analisis-hening-gagal`) dan TIDAK PERNAH
/// dilempar ke jalur putar.
class SilenceAnalyzer {
  final AppDb db;
  SilenceAnalyzer(this.db);

  static const MethodChannel channel = MethodChannel('clai/silence');

  final Set<TrackKey> _inFlight = {};

  bool isAnalyzing(TrackKey k) => _inFlight.contains(k);

  /// Penjaga log `autoeq-tak-cukup-data`: maks sekali per trek per
  /// sesi proses (RANCANG-C3 §9).
  final Set<TrackKey> _autoEqNotEnoughLogged = {};

  /// Sidik berkas saat ini; null bila sumber bukan berkas yang bisa
  /// diperiksa (uri konten / berkas hilang) — dalam keadaan itu sidik
  /// tersimpan tidak bisa digugurkan oleh pemeriksaan ini.
  Future<({int size, int mtime})?> fingerprintOf(String source) async {
    if (source.startsWith('content://')) return null;
    try {
      final f = File(
        source.startsWith('file://') ? Uri.parse(source).path : source,
      );
      if (!await f.exists()) return null;
      final st = await f.stat();
      return (size: st.size, mtime: st.modified.millisecondsSinceEpoch);
    } catch (_) {
      return null;
    }
  }

  /// Analisis sah tersimpan untuk [track] atas [source]; null bila
  /// belum ada atau sidiknya sudah tidak cocok (berkas berubah).
  Future<({int durationMs, List<double> windowsDb, bool fingerprintStale})?>
  validAnalysis(Track track, String source) async {
    final row = await db.trackSilence(track.key);
    if (row == null) return null;
    final fp = await fingerprintOf(source);
    if (fp != null && row.fileSize != null && row.fileSize! > 0) {
      if (row.fileSize != fp.size || row.fileMtime != fp.mtime) {
        return (
          durationMs: row.durationMs ?? 0,
          windowsDb: const <double>[],
          fingerprintStale: true,
        );
      }
    }
    return (
      durationMs: row.durationMs ?? 0,
      windowsDb: decodeWindowsDb(row.windows),
      fingerprintStale: false,
    );
  }

  /// Kurva AutoEQ sah tersimpan untuk [track] atas [source]; null
  /// bila belum ada, rusak, atau sidik berkasnya sudah tidak cocok
  /// (berkas berubah → basi, dihitung ulang saat trek diputar).
  Future<AutoEqCurve?> validAutoEq(Track track, String source) async {
    final row = await db.trackAutoEq(track.key);
    if (row == null) return null;
    if (row.gainsMb.isEmpty || row.gainsMb.length != row.freqsHz.length) {
      return null;
    }
    final fp = await fingerprintOf(source);
    if (fp != null && row.fileSize != null && row.fileSize! > 0) {
      if (row.fileSize != fp.size || row.fileMtime != fp.mtime) return null;
    }
    return AutoEqCurve(gainsMb: row.gainsMb, freqsHz: row.freqsHz);
  }

  /// Jalankan analisis natif untuk trek berberkas dan simpan hasilnya.
  /// Mengembalikan true bila analisis tersimpan. Semua kegagalan
  /// dicatat dan mengembalikan false — pemanggil tidak perlu menjaga.
  ///
  /// Ronde C3: [bandFreqsHz] opsional — bila diberikan, diteruskan ke
  /// kanal dan respons `bandDb`-nya dihitung menjadi kurva AutoEQ
  /// yang disimpan dengan sidik berkas yang sama seperti baris
  /// hening. Tanpa argumen itu, kontrak C4 persis seperti sebelumnya.
  Future<bool> analyzeAndStore(
    Track track,
    String source, {
    List<int>? bandFreqsHz,
  }) async {
    if (_inFlight.contains(track.key)) return false;
    _inFlight.add(track.key);
    try {
      final raw = await channel.invokeMethod<Object?>('analyze', {
        'source': source,
        if (bandFreqsHz != null) 'bandFreqsHz': bandFreqsHz,
      });
      if (raw is! Map) {
        Observability.instance.log(
          'analisis-hening-gagal',
          '"${track.title}": hasil analisis tidak terbaca',
        );
        return false;
      }
      final durationMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
      final rawWindows = raw['windows'];
      if (rawWindows is! List || rawWindows.isEmpty) {
        Observability.instance.log(
          'analisis-hening-gagal',
          '"${track.title}": dekode tidak menghasilkan jendela bunyi',
        );
        return false;
      }
      final windowsDb = [for (final w in rawWindows) (w as num).toDouble()];
      final fp = await fingerprintOf(source);
      await db.saveTrackSilence(
        track.key,
        durationMs: durationMs > 0 ? durationMs : windowsDb.length * 100,
        windows: encodeWindowsDb(windowsDb),
        fileSize: fp?.size ?? 0,
        fileMtime: fp?.mtime ?? 0,
      );
      if (bandFreqsHz != null) {
        // Jalur pita gagal-aman: bandDb null (jendela isi < 10 atau
        // jalur FFT gagal di natif) TIDAK menggagalkan analisis
        // hening di atas — hanya dicatat sekali per trek per sesi.
        final rawBandDb = raw['bandDb'];
        if (rawBandDb is List && rawBandDb.isNotEmpty) {
          final bandDb = [for (final w in rawBandDb) (w as num).toDouble()];
          final gains = AutoEqCurve.computeGainsMb(bandDb);
          if (gains.length == bandFreqsHz.length) {
            await db.saveTrackAutoEq(
              track.key,
              gainsMb: gains,
              freqsHz: bandFreqsHz,
              fileSize: fp?.size ?? 0,
              fileMtime: fp?.mtime ?? 0,
            );
          } else {
            _logAutoEqNotEnough(track);
          }
        } else {
          _logAutoEqNotEnough(track);
        }
      }
      // Nilai keadaan analisis terhadap kepekaan berjalan dicatat oleh
      // pemuat rencana; di sini keberhasilan dekode + simpan dicatat
      // lewat deteksi Sedang sebagai potret baku.
      final det = detectSilencePlan(windowsDb, SilenceSensitivity.medium);
      if (det.rejected) {
        Observability.instance.log(
          'analisis-hening-gagal',
          '"${track.title}": rencana ditolak — ${det.rejectedReason}',
        );
      } else {
        Observability.instance.log(
          'analisis-hening',
          '"${track.title}": ${det.regions.length} daerah, '
              'total dipotong ${det.totalCutMs} ms (kepekaan Sedang)',
        );
      }
      return true;
    } on PlatformException catch (e) {
      Observability.instance.log(
        'analisis-hening-gagal',
        '"${track.title}": ${e.message ?? e.code}',
      );
      return false;
    } catch (e) {
      Observability.instance.log(
        'analisis-hening-gagal',
        '"${track.title}": $e',
      );
      return false;
    } finally {
      _inFlight.remove(track.key);
    }
  }

  void _logAutoEqNotEnough(Track track) {
    if (_autoEqNotEnoughLogged.add(track.key)) {
      Observability.instance.log(
        'autoeq-tak-cukup-data',
        '"${track.title}": data spektrum tidak cukup untuk kurva AutoEQ',
      );
    }
  }

  /// Ronde C3: pastikan kurva AutoEQ trek berberkas ada & segar.
  /// Bila belum ada/basi → satu lewatan gabungan (hening + pita)
  /// lewat [analyzeAndStore] dan keduanya disimpan; penjaga
  /// `_inFlight` yang sama dipakai ulang (satu analisis per kunci
  /// pada satu waktu). Mengembalikan true bila sesudah lewatan ini
  /// kurva segar tersedia. Kegagalan dicatat
  /// (`autoeq-analisis-gagal`) dan TIDAK PERNAH dilempar ke jalur
  /// putar.
  Future<bool> ensureAutoEq(
    Track track,
    String source,
    List<int> bandFreqsHz,
  ) async {
    try {
      if (await validAutoEq(track, source) != null) return true;
      final ok = await analyzeAndStore(
        track,
        source,
        bandFreqsHz: bandFreqsHz,
      );
      if (!ok) {
        Observability.instance.log(
          'autoeq-analisis-gagal',
          '"${track.title}": lewatan gabungan tidak menghasilkan analisis',
        );
        return false;
      }
      return await validAutoEq(track, source) != null;
    } catch (e) {
      Observability.instance.log(
        'autoeq-analisis-gagal',
        '"${track.title}": $e',
      );
      return false;
    }
  }

  /// Rencana efektif untuk handler: ajaran (bila ada) menang mutlak;
  /// selain itu deteksi dari jendela tersimpan pada [sensitivity].
  /// [analysisState] melaporkan keadaan jujur untuk lembar ajaran:
  /// 'ada' | 'belum' | 'basi' (sidik tak cocok).
  Future<
    ({EffectiveSilencePlan plan, String analysisState, List<double> windowsDb})
  >
  effectivePlan(
    Track track,
    String? source,
    SilenceSensitivity sensitivity,
  ) async {
    final teaching = await db.trackTeaching(track.key);
    var auto = const <SilenceRegion>[];
    var state = 'belum';
    var windows = const <double>[];
    if (source != null) {
      final valid = await validAnalysis(track, source);
      if (valid != null && valid.fingerprintStale) {
        state = 'basi';
      } else if (valid != null) {
        state = 'ada';
        windows = valid.windowsDb;
        final det = detectSilencePlan(windows, sensitivity);
        if (!det.rejected) auto = det.regions;
      }
    }
    final plan = resolveEffectivePlan(
      teachingMode: teaching?.mode,
      teachingRegionsJson: teaching?.regionsJson,
      autoRegions: auto,
    );
    return (plan: plan, analysisState: state, windowsDb: windows);
  }
}
