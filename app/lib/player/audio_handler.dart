import 'dart:async';
import '../l10n/l10n.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import '../core/artwork.dart';
import '../core/display_text.dart';
import '../core/error_describe.dart';
import '../data/app_db.dart';
import '../domain/models.dart';
import '../providers/music_provider.dart';
import '../providers/ytmusic/direct_types.dart';
import '../services/ambient_theme.dart';
import '../services/audio_fx_service.dart';
import '../services/gate_metrics.dart';
import '../services/observability.dart';
import '../services/silence_analyzer.dart';
import '../services/sys_channel.dart';
import 'crossfade.dart';
import 'format_win_book.dart';
import 'interruption_policy.dart';
import 'load_ladder.dart';
import 'loading_watchdog.dart';
import 'autoeq_curve.dart';
import 'loudness_gain.dart';
import 'queue_engine.dart';
import 'repeat_detector.dart';
import 'resolving_audio_source.dart' hide unawaited;
import 'similarity.dart';
import 'session_coherence.dart';
import 'session_fx_tracker.dart';
import 'silence_cut_engine.dart';
import 'silence_plan.dart';
import 'source_sync.dart';
import 'stall_watchdog.dart';
import 'test_tone.dart';

/// Pembangunan sumber yang dikalahkan perintah putar lebih baru (v4.4):
/// gugur diam-diam di titik komit — bukan galat, bukan insiden.
class _Superseded implements Exception {
  const _Superseded();
}

/// Ronde Fase Tangga (8116, T5): tangga dipotong di pintu karena vonis
/// suspect segar dari episode niat berjalan masih berlaku — bukan galat
/// bangun sumber; pernyataan gagal diantrekan ke mesin L-10.
class _SuspectDoorCut implements Exception {
  const _SuspectDoorCut();
}

/// Sebuah langkah pemulihan (coba ulang atau maju) ditinggalkan karena
/// melewati tenggat langkahnya: langkah itu tidak pernah selesai dan tidak
/// pernah gagal — pengawas langkah yang memutuskan, bukan pemutar.
class _RecoveryStepTimeout implements Exception {
  final String trackKey;
  const _RecoveryStepTimeout(this.trackKey);
}

/// Hasil satu kemajuan yang dimiliki mesin pemulihan (bukan perintah
/// pengguna): mendarat, gagal membangun, antrean habis, atau ditunda karena
/// potongan pintu yang sudah diantrekan ke mesin susulan.
enum _RecoveryAdvanceOutcome {
  landed,
  failed,
  queueEnded,
  deferredToDoorCut,
  aborted,
}

/// Pembungkus galat bermuatan provenans (trek penghasil, generasi, asal pintu)
/// agar pemulihan tidak menghukum trek baru atas galat trek yang sudah kalah.
class _AttributedError implements Exception {
  final Object cause;
  final String? trackKey;
  final int? gen;
  final bool isDoorCut;
  final bool userCommand;

  /// Penanda serah-terima kepala perintah —
  /// tangga trek ini BARU SAJA dihabiskan penuh oleh perintah
  /// kepala, jadi pemulihan melewati cabang coba-lagi dan cabang
  /// kemajuan-tangga (keduanya hanya akan membakar tangga yang
  /// sama) dan masuk langsung ke blok penghitungan kiriman
  /// pengawas. Hanya situs serah-terima yang menyetelnya.
  final bool ladderExhausted;
  const _AttributedError(
    this.cause, {
    required this.trackKey,
    required this.gen,
    this.isDoorCut = false,
    this.userCommand = false,
    this.ladderExhausted = false,
  });

  @override
  String toString() => cause.toString();
}

/// Penjaga kebersihan cap pada [onRungFailed]: lewati penulisan cap bila gagal
/// disebabkan interupsi, pembatalan, supersesi, atau trek tidak lagi aktif.
bool shouldSkipRungFailureCap({
  required bool isInterruption,
  required bool isAbort,
  required bool superseded,
  required bool trackMatchesCurrent,
}) => isInterruption || isAbort || superseded || !trackMatchesCurrent;

/// Penentu apakah galat bermuatan provenans berasal dari muat yang terkalahkan.
bool isAttributedLoadSuperseded({
  required String? producingKey,
  required String? currentKey,
  required int? errorGen,
  required int currentGen,
}) {
  if (currentKey == null) return true;
  if (producingKey != null && producingKey != currentKey) return true;
  if (errorGen != null && errorGen != currentGen) return true;
  return false;
}

/// Pengelompok kelas batal tangga muat: supersesi maupun interupsi pemain
/// menghentikan panjat anak tangga seketika.
bool isLadderAbortError(Object e) =>
    e is _Superseded || e is DirectSuperseded || isInterruptionError(e);

/// True when the active player is actively playing/loading/buffering the
/// committed door subject (idle/completed players are not sounding).
bool isDoorSubjectSounding({
  required bool playing,
  required ProcessingState processingState,
  required String? committedKey,
  required String subjectKey,
}) =>
    playing &&
    processingState != ProcessingState.idle &&
    processingState != ProcessingState.completed &&
    committedKey == subjectKey;

/// Penilai tutup buku trek berbasis kunci mulai agar trek yang dipotong pintu
/// atau tidak pernah mulai berbunyi tidak mewarisi durasi dengar trek lama.
({int listenedMs, bool shouldLog}) evaluateTrackClose({
  required TrackKey closingKey,
  required TrackKey? startedKey,
  required DateTime startedAt,
  required DateTime now,
}) {
  if (startedKey == null || startedKey != closingKey) {
    return const (listenedMs: 0, shouldLog: false);
  }
  final ms = now.difference(startedAt).inMilliseconds;
  return (listenedMs: ms < 0 ? 0 : ms, shouldLog: true);
}

/// Pemilih posisi snapshot sesi agar kunci trek dan posisinya selalu berasal
/// dari trek yang sama (mengembalikan 0 selama jendela pasang tak terkomit).
int resolveSnapshotPositionMs({
  required String? currentKey,
  required String? committedKey,
  required bool hasAudioSource,
  required int livePositionMs,
  required int lastPositionMs,
  required bool installBusy,
  required int? pendingRestoreSeekMs,
}) {
  if (currentKey == null) return 0;
  if (committedKey == null && pendingRestoreSeekMs != null) {
    return pendingRestoreSeekMs > 0 ? pendingRestoreSeekMs : 0;
  }
  if (committedKey != currentKey || installBusy) return 0;
  if (hasAudioSource && livePositionMs > 0) return livePositionMs;
  return lastPositionMs > 0 ? lastPositionMs : 0;
}

/// Penilai murni status suspect jaringan (mengecualikan trek lokal & unduhan).
bool isNetworkSuspectAt({
  required DateTime? lastRejectAt,
  required bool offlinePlayable,
  required DateTime now,
}) {
  if (lastRejectAt == null || offlinePlayable) return false;
  return now.difference(lastRejectAt) <= const Duration(seconds: 60);
}

bool shouldRefuteSilentCapOnSound({
  required DateTime? lastNetworkRejectAt,
  required DateTime? silentCapAt,
  required String? silentCapKey,
  required String? attemptKey,
  required TrackKey currentKey,
}) =>
    lastNetworkRejectAt != null &&
    lastNetworkRejectAt == silentCapAt &&
    silentCapKey != null &&
    silentCapKey == attemptKey &&
    silentCapKey == currentKey.toString();

/// Memilih target posisi pemulihan gagal rentang-tengah pasca-komit:
/// (a) seek pengguna terbaru bila segar;
/// (b) nilai tertinggi yang tepercaya antara [_lastSoundedPosition] (khusus
/// kunci episode terkomit) dan posisi hidup pemain HANYA saat pemutar masih
/// berada pada [ProcessingState.ready] (posisi mentah pada `idle`/`buffering`
/// diabaikan agar snapshot `1 md` dari `sendError` Android tidak menang);
/// (c) cadangan [_lastPosition] hanya jika tidak berasal dari event `idle`
/// pasca-komit, selainnya [Duration.zero].
@visibleForTesting
Duration resolveMidStreamRestorePosition({
  required String attemptKey,
  required Duration? recentUserSeekPos,
  required ProcessingState playerState,
  required Duration livePosition,
  required String? soundedKey,
  required Duration soundedPosition,
  required Duration fallbackLastPosition,
  required bool fallbackFromPostCommitIdle,
}) {
  if (recentUserSeekPos != null) return recentUserSeekPos;
  final trustedLive =
      playerState == ProcessingState.ready ? livePosition : Duration.zero;
  final trustedSounded =
      soundedKey == attemptKey ? soundedPosition : Duration.zero;
  final best = trustedLive > trustedSounded ? trustedLive : trustedSounded;
  if (best > Duration.zero) return best;
  if (!fallbackFromPostCommitIdle && fallbackLastPosition > Duration.zero) {
    return fallbackLastPosition;
  }
  return Duration.zero;
}

@visibleForTesting
bool shouldDeferSeek({
  required String? currentKey,
  required String? committedKey,
  required int playerLoadsInFlight,
  required bool xfMode,
  required bool xfInstallBusy,
  required int gaplessBuildsInFlight,
  required bool recovering,
  bool gaplessAnchorPending = false,
  bool playerLoading = false,
}) =>
    currentKey != committedKey ||
    playerLoadsInFlight > 0 ||
    (xfMode && xfInstallBusy) ||
    (!xfMode &&
        (gaplessBuildsInFlight > 0 ||
            gaplessAnchorPending ||
            playerLoading)) ||
    recovering;

@visibleForTesting
Duration effectiveTrackPosition({
  required Duration playerPosition,
  required String? currentKey,
  required String? committedKey,
  required int playerLoadsInFlight,
  required bool xfMode,
  required bool xfInstallBusy,
  required int gaplessBuildsInFlight,
  required String? pendingLoadSeekKey,
  required Duration? pendingLoadSeekPos,
  bool gaplessAnchorPending = false,
  bool playerLoading = false,
}) {
  if (currentKey != committedKey ||
      playerLoadsInFlight > 0 ||
      (xfMode && xfInstallBusy) ||
      (!xfMode &&
          (gaplessBuildsInFlight > 0 ||
              gaplessAnchorPending ||
              playerLoading))) {
    return (pendingLoadSeekKey == currentKey && pendingLoadSeekPos != null)
        ? pendingLoadSeekPos
        : Duration.zero;
  }
  return playerPosition;
}

@visibleForTesting
bool isCurrentGenOwner(int? ownerGen, int currentGen) =>
    ownerGen != null && ownerGen == currentGen;

@visibleForTesting
bool isDoorCutExemptForPreviouslyCommittedTrack({
  required String subjectKey,
  required String? committedKey,
  required String? lastRejectKey,
  required bool anchorBuildFailed,
}) =>
    committedKey != null &&
    subjectKey == committedKey &&
    lastRejectKey != null &&
    lastRejectKey != subjectKey &&
    !anchorBuildFailed;

/// Penyimpan FIFO penanda target skip gapless (berbatas 32 entri, umur < 5 dtk)
/// agar rentetan skip cepat tidak menimpa penanda lebih awal.
class SkipTargetMarks {
  static const Duration freshness = Duration(seconds: 5);
  static const int maxEntries = 32;
  final List<({TrackKey key, DateTime at})> _marks = [];

  void _prune(DateTime now) {
    _marks.removeWhere((m) => now.difference(m.at) >= freshness);
  }

  void record(TrackKey key, DateTime now) {
    _prune(now);
    if (_marks.length >= maxEntries) _marks.removeAt(0);
    _marks.add((key: key, at: now));
  }

  /// Konsumsi penanda tertua yang cocok beserta penanda terdahulu yang
  /// terlewati oleh koalesensi; kembalikan true bila cocok dengan skip perintah.
  bool consume(TrackKey arrivedKey, DateTime now) {
    _prune(now);
    final idx = _marks.indexWhere((m) => m.key == arrivedKey);
    if (idx < 0) return false;
    _marks.removeRange(0, idx + 1);
    return true;
  }

  void clear() => _marks.clear();
}

/// Jangkar skip gapless (B-22): target lompatan Next yang dimajukan
/// secara SINKRON oleh setiap ketukan, sebelum seek apa pun mendarat.
///
/// Akar cacat: cabang hasNext skipToNext menghitung tujuannya dari
/// engine.current / effectiveQueue.first — keduanya belum berpindah
/// selama seek sebelumnya masih terbang, jadi ketukan ke-2..N
/// menarget transisi yang sama dan tertelan (rentetan 5×@150 ms
/// hanya maju 2 trek; 6×@1 dtk hanya 1). Jangkar ini adalah padanan
/// gapless dari takeNextForCrossfade: keadaan logis yang maju di
/// titik ketuk, dikejar pemain secara asinkron.
///
/// Koordinat jangkar: kunci trek + indeksnya di daftar jendela
/// [_sourceTracks] (stabil selama jendela tidak dibangun ulang —
/// daftar hanya tumbuh di ekor) + posisinya di antrean efektif
/// (untuk target di luar jendela). Keabsahan terikat generasi putar
/// dan identitas objek daftar jendela: perintah lain yang mengklaim
/// generasi, atau bangun ulang jendela, membatalkan jangkar.
class GaplessSkipAnchor {
  TrackKey? key;
  int windowIndex = -1;
  int queuePos = -1;
  int gen = -1;
  List<Track>? window;
  bool resume = false;

  bool get isSet => key != null;

  void clear() {
    key = null;
    windowIndex = -1;
    queuePos = -1;
    gen = -1;
    window = null;
    resume = false;
  }

  /// Keabsahan di sisi pengejar: generasi & jendela yang sama, dan
  /// (bila di dalam jendela) kunci di indeks itu masih kunci jangkar.
  bool isValidForChase({
    required int currentGen,
    required List<Track> windowNow,
  }) {
    if (!isSet || gen != currentGen) return false;
    if (!identical(window, windowNow)) return false;
    if (windowIndex >= 0) {
      if (windowIndex >= windowNow.length) return false;
      if (windowNow[windowIndex].key != key) return false;
    }
    return true;
  }

  /// Majukan jangkar tepat satu ketukan. [validGen] adalah _playGen
  /// SEBELUM klaim ketukan ini (keabsahan jangkar lama); [stampGen]
  /// adalah generasi yang akan diklaim ketukan ini. Mengembalikan
  /// target baru; [pastEnd] true bila basis terpetakan tetapi tak
  /// ada trek sesudahnya (jangkar tak berubah); keduanya null/false
  /// bila basis tak terpetakan (pemanggil memakai jalur warisan).
  ({Track? target, bool wasValid, bool pastEnd}) advance({
    required int validGen,
    required int stampGen,
    required List<Track> windowNow,
    required int bookedIndex,
    required List<Track> effectiveQueue,
    required bool resumeOnCreate,
  }) {
    var valid = false;
    if (isSet && gen == validGen && identical(window, windowNow)) {
      if (windowIndex >= 0) {
        // Jangkar dalam jendela: gugur bila sudah tercapai/terlewati
        // (pendaratan alami menyusul) atau isinya bergeser.
        valid = windowIndex > bookedIndex &&
            windowIndex < windowNow.length &&
            windowNow[windowIndex].key == key;
      } else {
        // Jangkar luar jendela: posisi antreannya harus masih menunjuk
        // kunci yang sama dan belum menjadi trek berjalan.
        valid = queuePos >= 0 &&
            queuePos < effectiveQueue.length &&
            effectiveQueue[queuePos].key == key;
      }
    }
    final baseIndex = valid ? windowIndex : bookedIndex;
    if (!valid && bookedIndex < 0) {
      return (target: null, wasValid: false, pastEnd: false);
    }
    Track? target;
    var targetWindowIndex = -1;
    var targetQueuePos = -1;
    if (valid && windowIndex < 0) {
      // Basis jangkar luar jendela: penerusnya di antrean efektif.
      final succ = queuePos + 1;
      if (succ < effectiveQueue.length) {
        target = effectiveQueue[succ];
        targetQueuePos = succ;
      }
    } else if (baseIndex + 1 < windowNow.length) {
      targetWindowIndex = baseIndex + 1;
      target = windowNow[targetWindowIndex];
      targetQueuePos = targetWindowIndex - bookedIndex - 1;
    } else if (valid) {
      // Jangkar di tepi jendela: penerusnya di antrean efektif.
      // Posisi antrean dihitung ulang dari indeks terbukukan SAAT INI
      // (queuePos tercap bisa basi sesudah pendaratan di tengah burst).
      final succ = windowIndex - bookedIndex;
      if (succ >= 0 && succ < effectiveQueue.length) {
        target = effectiveQueue[succ];
        targetQueuePos = succ;
      }
    } else {
      // Basis trek berjalan: penerus pertamanya.
      if (effectiveQueue.isNotEmpty) {
        target = effectiveQueue.first;
        targetQueuePos = 0;
      }
    }
    if (target == null) {
      // Mentok: jangkar tak berubah — TETAPI gennya dicap ulang ke
      // ketukan ini. Ketukan mentok tetap mengklaim generasi di
      // pemanggil; tanpa cap ulang, ketukan berikutnya membaca
      // jangkar sebagai basi dan berbalik menarget trek jangkar itu
      // sendiri dari indeks terbukukan yang tertinggal.
      if (valid) gen = stampGen;
      return (target: null, wasValid: valid, pastEnd: true);
    }
    if (!valid) resume = resumeOnCreate;
    key = target.key;
    windowIndex = targetWindowIndex;
    queuePos = targetQueuePos;
    gen = stampGen;
    window = windowNow;
    return (target: target, wasValid: valid, pastEnd: false);
  }
}

/// Penentu keabsahan penerapan edit bedah ekor sesudah await resolusi anak.
bool canApplySurgicalTailEdits({
  required bool xfMode,
  required bool sameSource,
  required bool sameGen,
  required bool sameMutVersion,
  required bool indexValid,
  required bool sameCurrentIndex,
  required bool sameCurrentKey,
}) =>
    !xfMode &&
    sameSource &&
    sameGen &&
    sameMutVersion &&
    indexValid &&
    sameCurrentIndex &&
    sameCurrentKey;

/// Penjaga atribusi durasi mode crossfade agar durasi trek lama tidak menempel
/// ke trek baru selama jendela pemasangan.
bool canAttributeCrossfadeDuration({
  required bool xfMode,
  required bool installBusy,
  required TrackKey? currentKey,
  required String? committedKey,
}) =>
    xfMode &&
    !installBusy &&
    currentKey != null &&
    committedKey == currentKey.toString();

/// Penentu apakah [_xfAdvanceAfterEnd] harus gugur sesudah await isi ulang.
bool shouldAbortAfterRefill({
  required bool xfMode,
  required int entryGen,
  required int currentGen,
  required int entrySessionId,
  required int currentSessionId,
  required TrackKey? entryKey,
  required TrackKey? currentKey,
  required RepeatMode repeat,
  required bool ramping,
  required bool stillCompleted,
}) =>
    !xfMode ||
    entryGen != currentGen ||
    entrySessionId != currentSessionId ||
    entryKey == null ||
    currentKey != entryKey ||
    repeat == RepeatMode.one ||
    ramping ||
    !stillCompleted;

/// Arah perpindahan indeks gapless untuk membedakan transisi trek berkunci sama.
enum IndexTransitionDirection { none, forward, backward }

IndexTransitionDirection classifyGaplessIndexTransition({
  required int prevIndex,
  required int newIndex,
  required TrackKey? currentKey,
  required TrackKey targetKey,
}) {
  if (prevIndex >= 0 && newIndex != prevIndex) {
    return newIndex > prevIndex
        ? IndexTransitionDirection.forward
        : IndexTransitionDirection.backward;
  }
  if (currentKey != null && currentKey != targetKey) {
    return IndexTransitionDirection.forward;
  }
  return IndexTransitionDirection.none;
}

/// Pemetaan mode acak engine → mode acak audio_service (satu-satunya
/// pemetaan; dipakai _transformState dan syncShuffleState). audio_service
/// hanya mengenal acak penuh / mati — pure dan smart sama-sama 'all';
/// pembeda pure-vs-smart hidup di engine & sakelar UI, bukan di status.
AudioServiceShuffleMode audioServiceShuffleMode(ShuffleMode mode) =>
    mode != ShuffleMode.off
    ? AudioServiceShuffleMode.all
    : AudioServiceShuffleMode.none;

/// Langkah Mundur gapless pada posisi ≤ 3 dtk (PRD 5.4 + Ronde 8055).
/// Urutan tetap: pendahulu DI JENDELA sumber selalu dipakai dulu (rantai
/// Maju/Mundur murni tidak berubah); bila jendela tidak memuatnya — sumber
/// dibangun ulang berjangkar di trek berjalan oleh ketuk-lompat, eskalasi
/// _verifyAdvance, bangun ekor, atau pulih sesi — Mundur jatuh ke RIWAYAT
/// SESI (engine.played), sumber yang sama dengan jalur crossfade; keduanya
/// kosong → ulang trek berjalan dari awal.
enum GaplessPreviousStep { windowPrevious, historyPrevious, restartCurrent }

GaplessPreviousStep gaplessPreviousStep({
  required bool hasPreviousInWindow,
  required bool hasSessionHistory,
}) => hasPreviousInWindow
    ? GaplessPreviousStep.windowPrevious
    : hasSessionHistory
    ? GaplessPreviousStep.historyPrevious
    : GaplessPreviousStep.restartCurrent;

/// Keputusan putar-balik sebelum putar (Ronde 8057): true HANYA pada
/// keadaan completed. just_audio/ExoPlayer MENGABAIKAN play() pada
/// keadaan completed — pemain tetap parkir di posisi == durasi dan
/// tekanan Putar menjadi no-op senyap. Pemulihannya adalah seek ke
/// awal SEBELUM play(). Trek terakhir antrean tidak pernah diselamatkan
/// peristiwa indeks-berikutnya, dan _onPlaybackCompleted hanya memajukan
/// bila ada sambungan/Putar Otomatis — jadi tanpa putar-balik ini,
/// lagu terakhir yang selesai alami tidak bisa diputar lagi dari awal.
/// Keadaan lain (idle/loading/buffering/ready) TIDAK diputar-balik:
/// play() di sana sah melanjutkan dari posisi berjalan (jeda biasa).
bool shouldRewindBeforePlay(ProcessingState state) =>
    state == ProcessingState.completed;

/// Sebab jeda terakhir yang tercatat handler (Ronde 8092 D2, R8a).
/// [none] berarti niat terakhir adalah PUTAR (atau belum ada jeda):
/// perintah putar eksplisit menyetelnya kembali ke sini. Tanpa bidang
/// ini, jeda berhenti-otomatis tak terbedakan dari jeda pengguna —
/// akar D2 (BEDAH-D2 §3 butir 2).
enum PauseCause { none, user, system, autoStop, recovery }

/// Keputusan penjaga verifikasi lompat (Ronde 8092 D2, R8c): jeda
/// menghalangi verifikasi/eskalasi HANYA bila ia bukan tembakan
/// berhenti-otomatis. Jeda pengguna/sistem tetap raja (perilaku lama);
/// keadaan sesudah berhenti-otomatis BUKAN jeda sengaja — verifikasi
/// berjalan sebagaimana untuk niat-putar.
bool advanceVerifyBlockedByPause({
  required bool playing,
  required bool completed,
  required PauseCause cause,
}) => !playing && !completed && cause != PauseCause.autoStop;

/// Kumpulkan kunci trek dari peta snapshot secara DEFENSIF (Ronde Bug
/// Notifikasi): entri yang bukan Map atau tak punya 'p'/'i' String DILEWATI,
/// bukan melempar — satu entri cacat tidak boleh membunuh seluruh restorasi.
/// (Terbukti di emulator: entri manual tanpa 'i' membuat restore gagal dengan
/// TypeError di SETIAP start dingin, dan keadaan itu hanya sembuh oleh hapus
/// data — persis riwayat cacat notifikasi di HP pemilik.)
Set<TrackKey> collectSnapshotKeys(Map<String, Object?> snap) {
  final keys = <TrackKey>{};
  for (final section in [
    'seeds',
    'manual',
    'continuation',
    'autoplay',
    'played',
  ]) {
    final raw = snap[section];
    if (raw is! List) continue;
    for (final e in raw) {
      if (e is Map && e['p'] is String && e['i'] is String) {
        keys.add(TrackKey(e['p'] as String, e['i'] as String));
      }
    }
  }
  final cur = snap['currentRef'];
  if (cur is String && cur.contains('|')) {
    final parts = cur.split('|');
    final head = parts.first;
    final tail = parts.sublist(1).join('|');
    if (head.isNotEmpty && tail.isNotEmpty) keys.add(TrackKey(head, tail));
  }
  return keys;
}

/// Rantai pencatat pemasangan pada future
/// setAudioSource. Mendaftarkan future penetapan pemasangan
/// (sukses ATAU galat) di [registry] untuk [player] selama
/// pemasangan terbang; entri dibersihkan saat future-nya
/// menetap. Future yang dikembalikan menyelesaikan persis
/// seperti future asal — rantai tidak mengubah semantik
/// panggilan, dan teks panggilan yang ditunggu di situs
/// pemasangan tetap `await …setAudioSource(…)` itu sendiri.
extension _InstallTracking<T> on Future<T> {
  Future<T> trackedInstall(
    Map<AudioPlayer, Future<void>> registry,
    AudioPlayer player,
  ) {
    late final Future<void> settlement;
    settlement = then<void>(
      (_) {},
      onError: (Object e, StackTrace st) {},
    );
    registry[player] = settlement;
    return whenComplete(() {
      if (identical(registry[player], settlement)) {
        registry.remove(player);
      }
    });
  }
}

/// Turunkan satu tingkat kualitas audio-only: high → normal → low → null.
@visibleForTesting
StreamQuality? lowerAudioQuality(StreamQuality quality) => switch (quality) {
      StreamQuality.high => StreamQuality.normal,
      StreamQuality.normal => StreamQuality.low,
      StreamQuality.low => null,
    };

/// Anggaran pemulihan rentang-tengah per trek/posisi ():
/// mengizinkan hingga [maxRebuilds] pemulihan pada posisi berbeda (>= [samePositionWindow]
/// dari target sebelumnya), sambil tetap memutus loop pada posisi yang sama.
@visibleForTesting
bool canAttemptMidStreamRebuild({
  required int usedCount,
  required Duration? lastTarget,
  required Duration target,
  int maxRebuilds = 3,
  Duration samePositionWindow = const Duration(seconds: 5),
}) {
  if (usedCount >= maxRebuilds) return false;
  if (lastTarget != null &&
      (target - lastTarget).abs() < samePositionWindow) {
    return false;
  }
  return true;
}

/// Menentukan apakah seek pasca-pasang di [_xfPlayCurrent] redundan karena
/// `setAudioSource(..., initialPosition: loadedWithInitPos)` sudah mendarat
/// tepat pada sasaran seek yang sama.
@visibleForTesting
bool shouldSkipRedundantPostLoadSeek({
  required Duration targetSeek,
  required Duration loadedWithInitPos,
  required Duration playerPosition,
}) {
  if (loadedWithInitPos <= Duration.zero) return false;
  final sameAsLoaded =
      (targetSeek - loadedWithInitPos).abs() <= const Duration(milliseconds: 500);
  final playerNearTarget =
      (playerPosition - targetSeek).abs() <= const Duration(milliseconds: 1500);
  return sameAsLoaded && playerNearTarget;
}

/// Apakah [play] harus membangun ulang sumber alih-alih memanggil play()
/// pada pipa yang terjepit di loading/buffering atau mati di idle.
@visibleForTesting
bool shouldRebuildOnPlay({
  required bool hasAudioSource,
  required ProcessingState processingState,
  required bool playing,
  required bool committedMatchesCurrent,
  required bool installBusy,
  required bool wasAutoStopped,
  required bool prePlaySuspect,
  bool ramping = false,
}) {
  if (!hasAudioSource || processingState == ProcessingState.idle) return true;
  if (installBusy || ramping) return false;
  if (!committedMatchesCurrent || wasAutoStopped) return true;
  final wedgedLoading = processingState == ProcessingState.loading ||
      processingState == ProcessingState.buffering;
  return wedgedLoading && (!playing || prePlaySuspect);
}

/// Apakah skip gapless harus melewati jendela ConcatenatingAudioSource yang
/// sudah dibangun (menghindari anak ResolvingAudioSource yang basi/terjepit).
@visibleForTesting
bool shouldBypassGaplessWindowOnSkip({
  required bool targetIsXf,
  required bool switchingFromXf,
  required bool recoveryOwnsCurrentGen,
  required bool wasAutoStopped,
  required bool networkSuspect,
  required ProcessingState processingState,
  required bool playing,
  bool hasAudioSource = true,
}) =>
    targetIsXf ||
    switchingFromXf ||
    recoveryOwnsCurrentGen ||
    wasAutoStopped ||
    networkSuspect ||
    !hasAudioSource ||
    processingState == ProcessingState.idle ||
    ((processingState == ProcessingState.loading ||
            processingState == ProcessingState.buffering) &&
        !playing);

/// Satu-satunya pemilik player (L-01, L-14). UI tidak pernah menyentuh just_audio langsung.
/// Sumber audio = satu ConcatenatingAudioSource yang mencerminkan antrean mesin (Blueprint D-02),
/// dengan jendela materi ±60 trek di sekitar indeks berjalan agar antrean ratusan lagu tetap ringan.
class ClaiAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  final AppDb db;
  final MusicProvider provider;
  final SimilaritySource similaritySource;
  final AudioFxService _fx = AudioFxService();
  late final Future<void> _initialized;
  Future<void> get initialized => _initialized;

  /// Header aliran TIDAK lewat proxy lokal just_audio (v4.2, terbukti logcat emulator):
  /// dengan nilai bawaan (true), UriAudioSource ber-header disajikan lewat proxy HTTP
  /// cleartext di 127.0.0.1 — dan Android (targetSdk ≥ 28) memblokir cleartext bahkan
  /// ke loopback, sehingga ExoPlayer mati sebagai TYPE_SOURCE sebelum mengambil byte
  /// apa pun. false = header dikirim langsung oleh ExoPlayer (setUserAgent +
  /// setDefaultRequestProperties). Sumber aliran (anak tangga 3) tetap lewat proxy —
  /// kini diizinkan khusus loopback oleh res/xml/network_security_config.xml.
  static const bool useProxyForRequestHeaders = false;

  // handleInterruptions DIMATIKAN untuk kedua pemain (laporan riyan
  // 2026-10-24): just_audio punya kebijakan interupsi bawaan yang
  // melanjutkan putar sendiri saat fokus kembali (_playInterrupted) —
  // dan pause() eksternal TIDAK bisa membatalkannya karena pause()
  // just_audio kembali dini bila pemain sudah jeda. Kebijakan interupsi
  // Clai (matriks 2.2: hak lanjut hanya dari interupsi, jeda manual
  // lengket) harus menjadi pemilik tunggal lewat listener sesi di _init.
  final AudioPlayer _player = AudioPlayer(
    useProxyForRequestHeaders: useProxyForRequestHeaders,
    handleInterruptions: false,
  );

  /// Pemain kedua jalur crossfade : hanya satu pemain yang aktif
  /// berbunyi pada satu waktu di luar jendela ramp; pemain diam memegang
  /// trek berikutnya yang sudah dimuat (preload).
  final AudioPlayer _playerB = AudioPlayer(
    useProxyForRequestHeaders: useProxyForRequestHeaders,
    handleInterruptions: false,
  );

  /// True bila pemain B yang sedang memegang lagu berjalan (jalur crossfade).
  bool _xfActiveB = false;

  /// Pemain yang memegang lagu berjalan — di jalur gapless selalu [_player].
  AudioPlayer get _activePlayer => _xfActiveB ? _playerB : _player;
  AudioPlayer get _idlePlayer => _xfActiveB ? _player : _playerB;

  // ---------- F2 Batch 2: mode transisi ----------
  /// 'gapless' (bawaan) | 'crossfade'. Mode aktif; [pendingTransitionMode]
  /// adalah mode yang diminta saat lagu berjalan — berlaku di batas lagu,
  /// tidak pernah di tengah lagu.
  String transitionMode = 'gapless';
  String? pendingTransitionMode;
  double crossfadeSecs = 6;

  // ---------- Ronde C4: Potong Hening + Teach-Once ----------
  /// Saklar `silence.enabled` (bawaan MENYALA, RANCANG §5) dan
  /// kepekaan `silence.sensitivity` (bawaan Sedang). Dimuat bootstrap
  /// dari pref; diubah lewat [setSilenceEnabled]/[setSilenceSensitivity].
  bool silenceEnabled = true;
  SilenceSensitivity silenceSensitivity = SilenceSensitivity.medium;

  late final SilenceAnalyzer silenceAnalyzer = SilenceAnalyzer(db);

  // ---------- Ronde C3: AutoEQ ----------
  /// Saklar `audiofx.auto` (bawaan MATI, RANCANG-C3 §11.2). Dimuat
  /// bootstrap dari pref; diubah lewat [setAutoEqEnabled]. Kurva per
  /// trek tersimpan di DB v13 (`track_autoeq`) lewat analyzer yang
  /// sama dengan analisis hening.
  bool autoEqEnabled = false;

  Future<void> setAutoEqEnabled(bool on) async {
    autoEqEnabled = on;
    await db.setPref('audiofx.auto', on);
    // Terapkan ulang kurva efektif trek berbunyi ke kedua sesi.
    final cur = engine.current;
    if (cur != null) unawaited(_autoEqOnTrackStarted(cur));
  }

  final SilenceCutEngine _silenceEngine = SilenceCutEngine();
  Timer? _silenceTimer;
  final Set<TrackKey> _silencePlanLoading = {};

  /// Rencana berjalan mesin potong (untuk lembar ajaran & diagnostik).
  SilenceCutEngine get silenceEngine => _silenceEngine;

  /// Sumber berkas trek untuk analisis: unduhan lewat peta localPath,
  /// lokal lewat playableRef; aliran (tanpa berkas) → null.
  String? silenceSourceFor(Track t) =>
      downloadedPaths[t.key] ??
      (t.providerId == 'local' ? t.playableRef : null);

  Future<void> setSilenceEnabled(bool on) async {
    silenceEnabled = on;
    await db.setPref('silence.enabled', on);
    if (!on) {
      // Saklar mati membatalkan rencana trek berjalan seketika.
      _silenceEngine.clear();
      _silenceTimer?.cancel();
      _silenceTimer = null;
    } else {
      final cur = engine.current;
      if (cur != null) unawaited(_silenceOnTrackStarted(cur));
    }
  }

  Future<void> setSilenceSensitivity(SilenceSensitivity s) async {
    silenceSensitivity = s;
    await db.setPref('silence.sensitivity', s.prefValue);
    // Hitung ulang rencana trek berjalan dari jendela tersimpan —
    // tanpa dekode ulang (pemuatan rencana memang dari DB).
    final cur = engine.current;
    if (cur != null && silenceEnabled) {
      _silenceEngine.clear();
      unawaited(_silenceOnTrackStarted(cur, applyHead: false));
    }
  }

  /// Muat ulang rencana potong trek berjalan (dipakai lembar ajaran
  /// sesudah ajaran disimpan/diubah/dihapus). Kepala tidak diterapkan
  /// ulang — instans ini sudah berjalan.
  Future<void> refreshSilencePlan() async {
    if (!silenceEnabled) return;
    final cur = engine.current;
    if (cur == null) return;
    _silenceEngine.clear();
    await _silenceOnTrackStarted(cur, applyHead: false);
  }

  /// Muat rencana efektif untuk trek yang mulai berbunyi, picu
  /// analisis latar bila trek berberkas belum punya analisis sah,
  /// lalu terapkan potong kepala bila posisi masih di dalam kepala.
  Future<void> _silenceOnTrackStarted(Track t,
      {bool applyHead = true}) async {
    if (!silenceEnabled || _silenceEngine.disabledByErrors) return;
    if (_silencePlanLoading.contains(t.key)) return;
    _silencePlanLoading.add(t.key);
    try {
      final source = silenceSourceFor(t);
      var res = await silenceAnalyzer.effectivePlan(
          t, source, silenceSensitivity);
      if (res.analysisState == 'belum' && source != null) {
        // Trek berberkas tanpa analisis sah mulai diputar → analisis
        // dipicu (pemicu b RANCANG §1). Keputusan rancangan BARU
        // (Paket C Butir 1, menggantikan aturan RANCANG §1 "berlaku
        // mulai putaran berikutnya"): rencana yang selesai di tengah
        // putaran trek yang sama DIPASANG untuk instans berjalan di
        // bawah — daerah yang awalnya masih di depan diterapkan oleh
        // pemantau; kepala ditangani _silenceApplyHead (posisi masih
        // di dalam kepala → lompat maju ke akhir kepala; momen kepala
        // sudah lewat → ditandai terapan tanpa seek mundur).
        final ok = await silenceAnalyzer.analyzeAndStore(t, source);
        if (ok && engine.current?.key == t.key) {
          res = await silenceAnalyzer.effectivePlan(
              t, source, silenceSensitivity);
        }
      } else if (res.analysisState == 'basi' && source != null) {
        // Sidik tak cocok: analisis gugur; analisis ulang di latar,
        // selama itu trek TANPA potong.
        unawaited(silenceAnalyzer.analyzeAndStore(t, source));
        res = (
          plan: const EffectiveSilencePlan([], 'kosong'),
          analysisState: res.analysisState,
          windowsDb: res.windowsDb
        );
      }
      if (engine.current?.key != t.key) return;
      if (!silenceEnabled) return;
      _silenceEngine.install(t, res.plan.regions, res.plan.source);
      _ensureSilenceMonitor();
      if (applyHead) await _silenceApplyHead(t);
    } catch (e) {
      _silenceRegisterError('muat-rencana', t, e);
    } finally {
      _silencePlanLoading.remove(t.key);
    }
  }

  /// Potong kepala: seek ke titik potong sekali per instans trek,
  /// hanya bila posisi kini masih sebelum titik potong.
  Future<void> _silenceApplyHead(Track t) async {
    final head = _silenceEngine.headRegion;
    if (head == null || _silenceEngine.headApplied) return;
    if (_silenceEngine.key != t.key) return;
    try {
      final pos = _activePlayer.position.inMilliseconds;
      if (pos >= head.endMs) {
        _silenceEngine.headApplied = true;
        return;
      }
      _silenceEngine.headApplied = true;
      await _activePlayer.seek(Duration(milliseconds: head.endMs));
      _silenceEngine.syncPosition(head.endMs);
      Observability.instance.log(
        'potong-hening',
        '"${t.title}": kepala ${head.startMs}-${head.endMs} ms '
            '(${_silenceEngine.source})',
      );
    } catch (e) {
      _silenceRegisterError('kepala', t, e);
    }
  }

  void _ensureSilenceMonitor() {
    _silenceTimer ??= Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => _silenceTick(),
    );
  }

  void _silenceRegisterError(String tahap, Track? t, Object e) {
    final dead = _silenceEngine.registerError();
    Observability.instance.log(
      'potong-hening-gagal',
      '"${t?.title}": $tahap — $e'
          '${dead ? ' — mesin potong mati sesi ini (3 galat)' : ''}',
    );
    if (dead) {
      _silenceEngine.clear();
      _silenceTimer?.cancel();
      _silenceTimer = null;
    }
  }

  /// Satu detak pemantau potong (200 ms): daerah tengah menembak seek
  /// ke akhir daerah; daerah ekor pada mode gapless menembak seek ke
  /// akhir durasi. Mode crossfade tidak menembak ekor di sini —
  /// monitor crossfade memakai akhir efektif (lihat _xfTick).
  void _silenceTick() {
    if (!silenceEnabled || !_silenceEngine.active) return;
    if (_xfRamping) return; // tanpa aksi potong selama ramp
    final p = _activePlayer;
    if (!p.playing) {
      _silenceEngine.syncPosition(p.position.inMilliseconds);
      return;
    }
    final t = engine.current;
    if (t == null || _silenceEngine.key != t.key) return;
    final region = _silenceEngine.feed(p.position.inMilliseconds);
    if (region == null) return;
    _silenceEngine.firedRegionStarts.add(region.startMs);
    if (region.kind == SilenceKind.tail && _xfMode) return;
    // Pagar buffer untuk target aliran: target belum ter-buffer →
    // lewatkan sekali ini + catat (tidak ada jeda paksa).
    final targetMs = region.kind == SilenceKind.tail
        ? (p.duration?.inMilliseconds ?? region.endMs)
        : region.endMs;
    if (silenceSourceFor(t) == null &&
        p.bufferedPosition.inMilliseconds < targetMs) {
      Observability.instance.log(
        'potong-hening',
        '"${t.title}": ${region.kind.name} ${region.startMs}-${region.endMs} ms '
            'dilewatkan — target belum ter-buffer (${_silenceEngine.source})',
      );
      return;
    }
    unawaited(() async {
      try {
        await p.seek(Duration(milliseconds: targetMs));
        _silenceEngine.syncPosition(targetMs);
        Observability.instance.log(
          'potong-hening',
          '"${t.title}": ${region.kind.name} ${region.startMs}-${region.endMs} ms '
              '(${_silenceEngine.source})',
        );
      } catch (e) {
        _silenceRegisterError(region.kind.name, t, e);
      }
    }());
  }

  /// Akhir efektif trek berjalan untuk monitor crossfade: awal ekor
  /// potong (bila rencana trek berjalan punya ekor), selain itu durasi
  /// pemain apa adanya.
  Duration _silenceEffectiveDuration(Duration raw) {
    if (!silenceEnabled || !_silenceEngine.active) return raw;
    if (_silenceEngine.key != engine.current?.key) return raw;
    final tail = _silenceEngine.tailRegion;
    if (tail == null) return raw;
    final eff = Duration(milliseconds: tail.startMs);
    return eff < raw ? eff : raw;
  }

  bool get _xfMode =>
      transitionMode == 'crossfade' && pendingTransitionMode != 'gapless';

  /// Keadaan monitor crossfade: trek berikutnya yang sudah dimuat di pemain
  /// diam + status ramp yang sedang berjalan.
  Track? _xfPreloaded;

  /// Ronde 8059 (keputusan pemilik 2026-11-13, perubahan semantik
  /// ): preload trek ini hanya berhasil di anak tangga CADANGAN
  /// (sumber langsungnya gagal di tingkat pemain) → transisinya
  /// terdegradasi menjadi potong biasa: ramp TIDAK dijalankan untuknya;
  /// trek mulai lewat _xfPlayCurrent di akhir trek berjalan (yang juga
  /// menaiki tangga). Ramp untuk trek sehat tidak berubah sama sekali.
  bool _xfPreloadDegraded = false;
  bool _xfRamping = false;

  /// Ronde 8104 (X1): cap waktu mulai jendela pemasangan trek crossfade
  /// ([_xfPlayCurrent] berjalan). Selama jendela ini kunci engine sudah
  /// beralih ke trek baru tetapi pemain aktif masih memegang posisi/
  /// durasi trek lama (keadaan completed) sampai sumber baru terpasang —
  /// sampel detektor ulang dari jendela ini adalah pasangan racun
  /// (kunci baru, posisi/durasi lama) yang mempersenjatai lalu menembak
  /// semu (bukti bangku id 1836–1838; semalam id 850). [_repeatTick]
  /// menahan umpan + mereset detektor selama cap ini segar; cap kedaluwarsa
  /// sendiri sesudah 60 dtk agar jendela yang clear-nya terlewat (galat
  /// tangga terlempar keluar) tidak melumpuhkan detektor selamanya.
  DateTime? _xfInstallSince;
  int? _xfInstallGen;

  bool get _xfInstallBusy {
    final since = _xfInstallSince;
    if (since == null) return false;
    if (DateTime.now().difference(since).inSeconds >= 60) {
      _xfInstallSince = null;
      _xfInstallGen = null;
      return false;
    }
    return true;
  }
  DateTime _xfRampStart = DateTime.fromMillisecondsSinceEpoch(0);

  /// Ronde Bedah Sesi: kunci trek masuk + generasi
  /// perintah saat ramp MULAI — komit ramp/tukar dibatalkan bila
  /// generasi sudah berganti atau kuncinya bukan lagi yang dipasang
  /// ramp itu.
  TrackKey? _xfRampIncomingKey;
  int? _xfRampGen;
  double _xfRampSecs = 6;
  Timer? _xfMonitorTimer;
  Timer? _xfRampTimer;
  TrackKey? _xfPreloadFailedKey;

  /// Ronde 8105 (B-P1): kapan preload kepala ini terakhir gagal +
  /// berapa kali sudah dicoba ulang — disiplin coba-ulang terjadwal
  /// (maks 3 per kepala, jeda ≥4 dtk; lihat [preloadRetryDue]).
  /// Penghitung direset saat kepala gagal BERGANTI; dibersihkan
  /// bersama kunci gagal oleh _xfPlayCurrent.
  DateTime? _xfPreloadFailedAt;
  int _xfPreloadRetryCount = 0;

  /// Kunci trek yang preload-nya SEDANG berjalan. Tanpa penjaga ini,
  /// _xfTick (200 mdtk) menembakkan preload baru untuk kepala yang sama
  /// selagi yang lama belum selesai — mereka saling membatalkan di
  /// pemutar idle dan membanjiri log (temuan uji emulator F2B2).
  TrackKey? _xfPreloadInFlightKey;
  int _xfPreloadGen = 0;

  // ---------- F2 Batch 2: volume master + normalisasi ----------
  /// Faktor volume master (1.0 normal; 0.35 saat ducking interupsi).
  double _masterVolume = 1.0;

  /// Faktor pudar tidur (1.0 normal → 0 saat timer tidur memudar). Dikalikan
  /// di _volumeFor & ramp crossfade agar pudar tidak tertimpa transisi.
  double _sleepFade = 1.0;

  // ---------- F2.5: peredupan tidur di bentang akhir ----------
  /// Rampa peredupan aktif: faktor diturunkan halus (smoothstep) dari 1 ke
  /// 0 selama jendela akhir timer — lewat faktor [_sleepFade] yang sama,
  /// sehingga rukun dengan volume master, normalisasi, dan crossfade
  /// (semua jalur menerapkan faktor ini secara multiplikatif).
  Timer? _sleepFadeTimer;
  DateTime? _sleepFadeRampStart;
  Duration _sleepFadeRampWindow = Duration.zero;
  bool _sleepFaded = false;
  TrackKey? _sleepSongFadeKey;

  /// Kait F2.5 (disambung app.dart): true saat timer tidur mode akhir-lagu
  /// sedang terpasang — memicu peredupan di bentang akhir trek berjalan.
  bool Function()? sleepEndOfSongArmed;

  /// Mulai rampa peredupan selama [window] menuju nol.
  void beginSleepFade(Duration window) {
    _sleepFadeTimer?.cancel();
    _sleepFadeTimer = null;
    if (window <= Duration.zero) {
      _sleepFade = 0;
      _sleepFaded = true;
      unawaited(_applyVolume());
      return;
    }
    _sleepFadeRampStart = DateTime.now();
    _sleepFadeRampWindow = window;
    _sleepFaded = false;
    Observability.instance.log(
      'tidur-pudar-mulai',
      'jendela ${window.inMilliseconds} ms',
    );
    var lastLoggedStep = -1;
    DateTime? notPlayingSince;
    _sleepFadeTimer = Timer.periodic(const Duration(milliseconds: 200), (t) {
      if (!_activePlayer.playing) {
        // Jeda sesaat bisa berarti transisi antar-lagu di dalam jendela
        // pudar — beri tenggang 2 detik sebelum menyimpulkan pengguna
        // mengambil alih. Jeda manual yang menetap tetap membatalkan
        // peredupan dan memulihkan faktor (putaran berikutnya tak senyap).
        notPlayingSince ??= DateTime.now();
        final since = notPlayingSince!;
        if (DateTime.now().difference(since) > const Duration(seconds: 2)) {
          t.cancel();
          _sleepFadeTimer = null;
          _sleepFade = 1.0;
          _sleepFaded = false;
          unawaited(_applyVolume());
          Observability.instance.log(
            'tidur-pudar-batal',
            'jeda menetap di tengah rampa',
          );
        }
        return;
      }
      notPlayingSince = null;
      final elapsed = DateTime.now().difference(_sleepFadeRampStart!);
      final x = (elapsed.inMilliseconds / _sleepFadeRampWindow.inMilliseconds)
          .clamp(0.0, 1.0);
      final smooth = x * x * (3 - 2 * x); // smoothstep: awal & akhir lembut
      _sleepFade = 1 - smooth;
      unawaited(_applyVolume());
      final step = (x * 4).floor();
      if (step != lastLoggedStep) {
        lastLoggedStep = step;
        Observability.instance.log(
          'tidur-pudar',
          'faktor ${_sleepFade.toStringAsFixed(2)}',
        );
      }
      if (x >= 1) {
        t.cancel();
        _sleepFadeTimer = null;
        _sleepFade = 0;
        _sleepFaded = true;
        unawaited(_applyVolume());
        Observability.instance.log('tidur-pudar-selesai', 'faktor 0.00');
      }
    });
  }

  /// Batalkan peredupan tidur apa pun yang berjalan & pulihkan volume.
  void cancelSleepFade() {
    _sleepFadeTimer?.cancel();
    _sleepFadeTimer = null;
    _sleepFaded = false;
    _sleepSongFadeKey = null;
    if (_sleepFade != 1.0) {
      _sleepFade = 1.0;
      unawaited(_applyVolume());
    }
  }

  /// Peredupan akhir-lagu untuk mode akhir-lagu: dipanggil dari aliran
  /// posisi pemain aktif; murah (gerbang bool + kunci trek) dan hanya
  /// menyala sekali per trek saat sisa trek memasuki jendela akhir.
  void _maybeSleepSongEndFade(Duration pos) {
    if (_sleepFadeTimer != null || _sleepFaded) return;
    if (!(sleepEndOfSongArmed?.call() ?? false)) return;
    final cur = engine.current;
    if (cur == null || _sleepSongFadeKey == cur.key) return;
    final dur = _activePlayer.duration ?? cur.duration;
    if (dur == null || dur <= Duration.zero) return;
    final remaining = dur - pos;
    if (remaining <= Duration.zero || remaining > const Duration(seconds: 30)) {
      return;
    }
    _sleepSongFadeKey = cur.key;
    beginSleepFade(remaining);
  }

  /// Bendera penekanan TINDAKAN detektor Ronde 8087 (keputusan 6
  /// PROGRES): fade akhir-lagu trek berjalan sedang aktif ⇔ timer rampa
  /// peredupan hidup ([_sleepFadeTimer] != null), faktor sudah turun
  /// ([_sleepFade] < 1.0), DAN timer tidur yang terpasang adalah mode
  /// akhir-lagu ([sleepEndOfSongArmed] — kait app.dart memeriksa
  /// SleepService.active.mode == 'endOfSong'). Selama bendera ini
  /// menyala, keputusan detektor tetap DICATAT tetapi lompatan
  /// pemulihannya DITEKAN: peredupan akhir-lagu adalah keadaan sah
  /// yang akan diakhiri handler timer tidur sendiri.
  bool get _sleepSongEndFadeActive =>
      _sleepFadeTimer != null &&
      _sleepFade < 1.0 &&
      (sleepEndOfSongArmed?.call() ?? false);

  /// Satu tik detektor ulang-trek-sama (500 md, Ronde 8087): baca pemain
  /// aktif apa adanya lalu umpan ke [RepeatDetector]. Kunci dari
  /// engine.current; indeks periode hanya ada di jalur gapless
  /// (crossfade: null — detektor buta-mode menurut konstruksi).
  void _repeatTick() {
    final cur = engine.current;
    if (cur == null) {
      _repeatDetector.reset();
      return;
    }
    // Ronde 8104 (X1): jendela pemasangan crossfade — sampel pemain
    // belum menggambarkan trek berjalan (lihat [_xfInstallSince]);
    // tahan umpan dan bersihkan persenjataan apa pun agar tembakan
    // semu tidak membuang trek yang baru mulai.
    if (_xfMode && _xfInstallBusy) {
      _repeatDetector.reset();
      return;
    }
    final p = _activePlayer;
    if (_currentGenGaplessBuildsInFlight == 0) {
      _recordSoundedSampleIfEligible(p, p.position, cur.key.toString());
    }
    final decision = _repeatDetector.feed(
      key: cur.key.toString(),
      periodIndex: _xfMode ? null : p.currentIndex,
      positionMs: p.position.inMilliseconds,
      durationMs: (p.duration ?? cur.duration)?.inMilliseconds,
      playing: p.playing,
      completed: p.processingState == ProcessingState.completed,
      loopOne: engine.repeat == RepeatMode.one || p.loopMode == LoopMode.one,
      now: DateTime.now(),
    );
    if (decision == RepeatDecision.none) return;
    final target = engine.effectiveQueue.isNotEmpty
        ? engine.effectiveQueue.first
        : null;
    if (decision == RepeatDecision.park &&
        p.processingState == ProcessingState.completed &&
        (target == null || target.key == cur.key) &&
        !engine.needsAutoplayRefill) {
      return;
    }
    final tanda = decision == RepeatDecision.repeat ? 'ulang' : 'parkir';
    final mode = _xfMode ? 'crossfade' : 'gapless';
    final windowIndex = _xfMode ? _currentFullIndex : p.currentIndex;
    final suppressed = _sleepSongEndFadeActive;
    // Log ditulis pada SETIAP tembakan (keputusan 5) — termasuk saat
    // tindakannya ditekan fade akhir-lagu; yang ditekan hanya
    // lompatannya, bukan buktinya.
    Observability.instance.log(
      'ulang-trek-sama',
      'tanda=$tanda "${cur.title}" kunci=${cur.key} mode=$mode '
          'konteks=${engine.context?.label ?? '-'} indeksJendela=$windowIndex '
          'target=${target?.key} '
          '${suppressed ? 'tindakan ditekan: fade akhir-lagu aktif' : 'pemulihan jumpTo'}',
    );
    if (suppressed) return;
    // Aturan target (keputusan 5): hanya lompat bila target ada DAN
    // kuncinya ≠ kunci berjalan; tanpa target sah tidak ada lompatan
    // paksa ke mana pun — log di atas tetap berdiri sebagai bukti.
    if (target == null || target.key == cur.key) return;
    unawaited(_recoverRepeat(target.key));
  }

  /// Pemulihan detektor: primitif yang sama dengan eskalasi penjaga —
  /// jumpTo penuh (terbukti menyembuhkan keadaan periode hilang
  /// seketika) + play; timer tidur tidak pernah dibatalkan detektor.
  Future<void> _recoverRepeat(TrackKey targetKey) async {
    try {
      await jumpTo(targetKey, preserveSleepTimer: true);
      _startPlaybackAsync(_activePlayer);
    } catch (_) {
      /* kegagalan pemulihan tercatat lewat tembakan berikutnya */
    }
  }

  /// Log instrumentasi `akhir-alami` (Ronde 8087, keputusan 8): satu
  /// baris per sambungan alami agar kegagalan berikutnya menamai
  /// jalurnya sendiri.
  void _logAkhirAlami(TrackKey? fromKey, TrackKey? toKey, String jalur) {
    if (fromKey == null || toKey == null) return;
    Observability.instance.log(
      'akhir-alami',
      'dari=$fromKey ke=$toKey jalur=$jalur '
          'mode=${_xfMode ? 'crossfade' : 'gapless'}',
    );
  }

  /// Kait F2: MEMILIH putaran/trek baru secara manual (membatalkan
  /// timer tidur aktif) & akhir lagu alami. Navigasi trek
  /// Berikutnya/Sebelumnya memakai kait terpisah [onManualTrackSkip]
  /// yang TIDAK membatalkan timer aktif (Ronde 8063).
  VoidCallback? onManualPlayAction;
  VoidCallback? onManualTrackSkip;
  VoidCallback? onNaturalTrackEnd;

  /// Faktor volume berkendara (1.0 normal): Volume Ikut Kecepatan menggerakkan
  /// faktor ini di antara titik berhenti & titik tercepat pengguna — plafon
  /// pengguna tidak pernah dilampaui karena layanan menghitung di rentang itu.
  double _drivingVolume = 1.0;

  /// Pola tekan satu tombol (PRD 5.14 A skema ii): bila nyala, play()/pause()
  /// dari tombol media tidak langsung beraksi — hitungan tekan dalam 500 ms
  /// menentukan aksi (1 = putar/jeda, 2 = berikutnya, 3+ = sebelumnya).
  bool drivingPatterns = false;
  int _patternCount = 0;
  Timer? _patternTimer;
  bool _patternResolving = false;

  Future<void> setDrivingVolume(double v) async {
    _drivingVolume = v.clamp(0.0, 1.0);
    await _applyVolume();
  }

  void _patternPress() {
    _patternCount++;
    _patternTimer?.cancel();
    _patternTimer = Timer(const Duration(milliseconds: 500), () async {
      final n = _patternCount;
      _patternCount = 0;
      _patternResolving = true;
      try {
        if (n == 1) {
          if (_activePlayer.playing) {
            await pause();
          } else {
            await play();
          }
        } else if (n == 2) {
          await skipToNext();
        } else if (n >= 3) {
          await skipToPrevious();
        }
      } finally {
        _patternResolving = false;
      }
    });
  }

  /// Normalisasi menyala: volume tiap lagu dikali gain per-lagunya.
  bool normalizationOn = false;

  /// Kait cangkang (Ronde 8103, C2): dipanggil saat kebutuhan
  /// Visualizer dari konsumen normalisasi berubah menjadi BUTUH —
  /// yaitu saklar nyala dan trek LOKAL sedang berbunyi (satu-satunya
  /// keadaan di mana normalisasi masih mengukur lewat Visualizer).
  /// Cangkang menyambungkannya ke aliran permintaan izin mikrofon
  /// malasnya; kebijakan izin tetap milik cangkang, handler hanya
  /// menyatakan kebutuhan. Trek katalog tidak pernah memicu kait
  /// ini — normalisasinya dari metadata, tanpa mikrofon.
  void Function()? onMicForVisualizerWanted;

  /// Nilai want Visualizer-normalisasi terakhir yang ditegakkan
  /// (penjaga flip [_refreshNormalizationVisWant]): sinkronisasi
  /// sesi hanya berjalan saat want BERUBAH, bukan tiap ganti trek.
  bool? _normVisWant;

  /// Napas ambien (U1) meminta Visualizer: konsumen KEDUA aliran RMS.
  /// Ditulis cangkang aplikasi dari keadaan tema (tema hidup && napas
  /// hidup && bukan Kurangi Efek). Visualizer menyala bila normalisasi
  /// ATAU napas membutuhkannya — satu Visualizer, dua konsumen
  /// (perbaikan ronde Player F3; sebelumnya napas menumpang sakelar
  /// normalisasi sehingga mati biner di keadaan bawaannya yang mati).
  bool breathVisWanted = false;

  /// Perekam waveform ukur meminta Visualizer: konsumen KETIGA
  /// aliran RMS (Sisipan G-1, 2026-11-10). Ditulis cangkang aplikasi
  /// dari kelengkapan data trek berjalan — menyala hanya selama data
  /// trek itu BELUM lengkap terukur; trek penuh tidak membakar
  /// Visualizer. Tanpa suara ini, waveform kelaparan permanen pada
  /// keadaan bawaan (normalisasi mati + napas mati): bukti perangkat
  /// pemilik atas 8039, waveform berhenti di ±23% ember.
  bool waveformVisWanted = false;

  /// Apakah Visualizer dibutuhkan sesi mana pun saat ini.
  /// Ronde 8103 (C2): suara konsumen normalisasi bukan lagi saklar
  /// itu sendiri — hanya "saklar nyala DAN trek lokal berbunyi"
  /// (predikat [normalizationWantsVisualizer]); trek katalog
  /// dinormalisasi dari metadata dan tidak menyalakan Visualizer.
  bool get _visNeeded => visualizerNeeded(
    normalizationOn: normalizationWantsVisualizer(
      normalizationOn: normalizationOn,
      currentProviderId: engine.current?.providerId,
    ),
    breathWanted: breathVisWanted,
    waveformWanted: waveformVisWanted,
  );

  /// Tegakkan ulang suara Visualizer-normalisasi untuk trek yang
  /// berbunyi saat ini (Ronde 8103): hanya bekerja saat want
  /// BERUBAH (penjaga flip) — menyalakan kait izin cangkang saat
  /// want naik, dan menyelaraskan sesi lewat rantai terserialisasi
  /// yang sama. Dipanggil dari corong ganti-trek & setNormalization.
  void _refreshNormalizationVisWant() {
    final want = normalizationWantsVisualizer(
      normalizationOn: normalizationOn,
      currentProviderId: engine.current?.providerId,
    );
    if (_normVisWant == want) return;
    _normVisWant = want;
    if (want) onMicForVisualizerWanted?.call();
    unawaited(_syncVisualizer());
  }

  /// Rantai serialisasi sinkronisasi Visualizer (Ronde 8050):
  /// semua jalur yang menyentuh keadaan Visualizer — gerbang
  /// konsumen dari cangkang, kemunculan sesi baru, penjaga
  /// kesehatan — masuk SATU antrean futures. Sebelumnya tiap jalur
  /// memanggil mulai/berhenti secara asinkron bebas; dua sinkronisasi
  /// yang tumpang tindih (gerbang berayun saat ganti trek + sesi
  /// muncul bersamaan) bisa saling mendahului dan meninggalkan
  /// Visualizer berhenti padahal gerbang menyala — rantai ukur mati
  /// tanpa satu pun galat. Kini kebutuhan dibaca ulang pada saat
  /// giliran eksekusi tiba, bukan pada saat panggilan dibuat.
  Future<void> _visSyncChain = Future<void>.value();

  /// Selaraskan Visualizer semua sesi dengan kebutuhan konsumen
  /// ([_visNeeded]): nyala → mulai di setiap sesi hidup (kegagalan
  /// tercatat), mati → berhenti di semuanya. [forceRestart] (dari
  /// penjaga kesehatan) menghentikan dulu lalu memulai lagi —
  /// obat untuk Visualizer yang menempel tetapi berhenti mengalir
  /// di perangkat.
  Future<VisSyncResult> _syncVisualizer({bool forceRestart = false}) {
    final run = _visSyncChain.then(
      (_) => _syncVisualizerNow(forceRestart: forceRestart),
    );
    _visSyncChain = run.then((_) {}).catchError((_) {});
    return run;
  }

  /// Hasil satu putaran sinkronisasi Visualizer (Ronde 8105, A-P2/A-P3):
  /// sesi mana yang berhasil dimulai/dihentikan — bukti penegasan,
  /// bukan sekadar "sudah dipanggil".
  /// Kunci kegagalan mulai Visualizer terakhir yang SUDAH dicatat
  /// (Ronde 8064): kegagalan yang sama persis (sesi + alasan) tidak
  /// dicatat berulang — dalam keadaan izin mikrofon tertolak,
  /// penjaga menegaskan ulang tiap ±20 detik dan setiap penegasan
  /// menulis entri yang sama, membanjiri Log insiden (retensi 200)
  /// dan mengubur insiden lain. Kegagalan BERBEDA atau keberhasilan
  /// sesudah gagal tetap tercatat lewat kunci yang berubah/terhapus.
  String? _lastVisFailKey;

  Future<VisSyncResult> _syncVisualizerNow(
      {bool forceRestart = false}) async {
    final on = _visNeeded;
    final started = <int>[];
    final failed = <int>[];
    final stopped = <int>[];
    for (final id in audioSessionIds) {
      if (id == null) continue;
      if (on) {
        // Ronde 8105 (A-P2): penegasan atomik — lepas+buat+aktifkan
        // dalam SATU panggilan kanal (visRestart), bukan stop lalu
        // start terpisah dengan celah await di antaranya. visStart
        // natif dulu no-op-true bila sesi sudah di peta (bedah A-K2):
        // "berhasil" semu itu yang membuat penjaga mengira rantai
        // pulih padahal Visualizer-nya tak pernah dibuat ulang.
        final ok = forceRestart
            ? await _fx.visRestart(id)
            : await _fx.visStart(id);
        if (!ok) {
          failed.add(id);
          final failKey = '$id|${_fx.lastVisError ?? ''}';
          if (failKey != _lastVisFailKey) {
            _lastVisFailKey = failKey;
            Observability.instance.log(
              'vis-gagal-mulai',
              'sesi $id (gerbang konsumen): ${_fx.lastVisError ?? 'alasan tak terbaca'}',
            );
          }
        } else {
          started.add(id);
          if (_lastVisFailKey != null &&
              _lastVisFailKey!.startsWith('$id|')) {
            _lastVisFailKey = null;
          }
        }
      } else {
        await _fx.visStop(id);
        stopped.add(id);
      }
    }
    return VisSyncResult(
        started: started, failed: failed, stopped: stopped);
  }

  /// Tegaskan ulang Visualizer dari luar handler (Ronde 8064):
  /// dipakai cangkang sesudah izin mikrofon diberikan, agar rantai
  /// ukur pulih SEKETIKA — tanpa menunggu penjaga (±20 detik) dan
  /// tanpa ganti trek. Inilah jalan pulih mandiri untuk keadaan
  /// izin yang baru terpasang di tengah sesi.
  Future<void> reassertVisualizer() => _syncVisualizer(forceRestart: true);

  // ---- Penjaga kesehatan Visualizer (Ronde 8050) ----
  /// Detak peristiwa RMS terakhir (diberi makan cangkang dari
  /// pendengar alirannya — sumber yang sama dengan perekam).
  DateTime? _lastRmsAt;

  /// Ronde 8105 (A-P1): detak RMS PER SESI. Detak global di atas
  /// tidak bisa membedakan "sesi yang berbunyi mati" dari "sesi diam
  /// masih berdetak" — dua Visualizer hidup bersamaan (crossfade) dan
  /// sesi preload/idle yang berdetak menyegarkan detak global padahal
  /// sesi berbunyi sudah berhenti mengalir (bedah A-K1; bangku 8105 §4:
  /// RMS "lain" 238–1285 peristiwa berdampingan dengan "aktif").
  /// Penjaga kini menilai usia detak SESI AKTIF saja (lihat
  /// [rmsHeartbeatAgeMs]); detak global tinggal sebagai cadangan bila
  /// sesi aktif tak dikenal.
  final Map<int, DateTime> _lastRmsAtBySession = {};

  /// Penegasan ulang terakhir oleh penjaga (untuk jeda pendinginan).
  DateTime? _lastVisReassertAt;

  /// Berapa kali penjaga menegaskan ulang sesi ini — terbaca di
  /// Diagnostik Putar (ekor baris "Waveform:") & Log insiden
  /// ('vis-jaga-ulang'), agar perilaku perangkat terbukti dari angka.
  int visReassertCount = 0;

  /// Tanda tangan hasil penegasan terakhir (untuk "detail penuh bila
  /// hasil berubah" — Ronde 8105, A-P3).
  String? _lastVisReassertSignature;

  Timer? _visWatchdogTimer;

  /// Catat satu detak RMS (dipanggil cangkang per peristiwa).
  /// [sessionId] = sesi pemilik peristiwa (null bila tak dikenal —
  /// dicatat ke detak global saja).
  void noteRmsHeartbeat([int? sessionId]) {
    final now = DateTime.now();
    _lastRmsAt = now;
    if (sessionId != null) _lastRmsAtBySession[sessionId] = now;
  }

  /// Nyalakan penjaga berkala: selama gerbang menyatakan Visualizer
  /// dibutuhkan dan pemain berbunyi tetapi RMS diam melewati ambang
  /// predikat [visWatchdogDue], tegaskan ulang (berhenti → mulai)
  /// lewat jalur terserialisasi yang sama. Rantai yang mati
  /// diam-diam di perangkat kini menyembuhkan dirinya dalam
  /// ±15–20 detik putar, bukan pada pemasangan build berikutnya.
  void _startVisWatchdog() {
    _visWatchdogTimer?.cancel();
    _visWatchdogTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final now = DateTime.now();
      // Ronde 8105 (A-P1): usia detak dihitung dari SESI AKTIF saja —
      // detak sesi lain tidak boleh menutupi kematian sesi berbunyi.
      final msSinceLastRms = rmsHeartbeatAgeMs(
        bySession: _lastRmsAtBySession,
        activeSessionId: activeAudioSessionId,
        fallbackLastRmsAt: _lastRmsAt,
        now: now,
      );
      final due = visWatchdogDue(
        needed: _visNeeded,
        playing: _player.playing || _playerB.playing,
        msSinceLastRms: msSinceLastRms,
        msSinceLastReassert: _lastVisReassertAt == null
            ? null
            : now.difference(_lastVisReassertAt!).inMilliseconds,
      );
      if (!due) return;
      _lastVisReassertAt = now;
      visReassertCount++;
      final n = visReassertCount;
      // Ronde 8105 (A-P3): penegasan dicatat SESUDAH ia berjalan,
      // dengan hasil per sesi + fxCounts — bukan sebelumnya tanpa
      // bukti. Detail penuh pada penegasan ke-1, tiap ke-10, atau
      // saat hasil berubah; selain itu baris ringkas.
      unawaited(_syncVisualizer(forceRestart: true).then((r) async {
        final counts = await _fx.fxCounts();
        final signature =
            'mulai:${r.started.join(',')}|gagal:${r.failed.join(',')}';
        final fullDetail = n == 1 ||
            n % 10 == 0 ||
            signature != _lastVisReassertSignature;
        _lastVisReassertSignature = signature;
        final target = activeAudioSessionId;
        if (fullDetail) {
          Observability.instance.log(
            'vis-jaga-ulang',
            'RMS sesi aktif diam padahal gerbang butuh & pemain berbunyi — '
                'Visualizer ditegaskan ulang (ke-$n, sesi sasaran $target): '
                'mulai [${r.started.join(', ')}] gagal [${r.failed.join(', ')}] '
                'fxCounts=$counts',
          );
        } else {
          Observability.instance.log(
            'vis-jaga-ulang',
            'ditegaskan ulang (ke-$n, sesi sasaran $target): '
                'mulai ${r.started.length} gagal ${r.failed.length}',
          );
        }
      }));
    });
  }

  /// Konsumen napas berubah (dari cangkang): hitung ulang kebutuhan
  /// Visualizer. Tanpa perubahan keadaan, tidak ada kerja kanal.
  Future<void> setBreathVisWanted(bool want) async {
    if (breathVisWanted == want) return;
    breathVisWanted = want;
    await _syncVisualizer();
  }

  /// Konsumen waveform berubah (dari cangkang): pola yang sama
  /// persis dengan napas (Sisipan G-1).
  Future<void> setWaveformVisWanted(bool want) async {
    if (waveformVisWanted == want) return;
    waveformVisWanted = want;
    await _syncVisualizer();
  }

  /// Cache gain per-lagu (1.0 = netral) + override diagnostik sementara.
  final Map<TrackKey, double> _gainCache = {};
  double? _probeGain;
  TrackKey? _probeKey;

  /// Kunci katalog yang ketiadaan data loudness-nya sudah dicatat
  /// sesi ini (Ronde 8103): log `normalisasi-tanpa-data` terbit
  /// sekali per kunci per sesi, bukan tiap muat gain.
  final Set<TrackKey> _noLoudnessLogged = {};

  /// Volume yang sedang diterapkan pemain aktif (diagnostik & bukti uji).
  double get appliedVolume => _activePlayer.volume;

  /// Jeda transisi gapless terakhir (ms) — null bila belum pernah terukur.
  int? lastTransitionGapMs;
  DateTime? _completedAt;

  /// Faktor gain murni untuk [t] (tanpa master): 1.0 bila normalisasi mati.
  double _gainFactor(Track? t) {
    if (!normalizationOn || t == null) return 1.0;
    if (_probeKey == t.key && _probeGain != null) return _probeGain!;
    return _gainCache[t.key] ?? 1.0;
  }

  /// D-33: gerakkan _masterVolume ke [to] lewat rampa 300 ms (10 langkah ×
  /// 30 ms) — bukan lompatan seketika. Saat ramp crossfade berjalan, volume
  /// dikelola ramp itu sendiri: tetapkan langsung seperti perilaku lama.
  void _rampMasterVolume({required double to}) {
    _duckRampTimer?.cancel();
    if (_xfRamping) {
      _masterVolume = to;
      return;
    }
    final from = _masterVolume;
    if (from == to) return;
    var step = 0;
    _duckRampTimer = Timer.periodic(const Duration(milliseconds: 30), (t) {
      step++;
      _masterVolume = from + (to - from) * (step / 10);
      if (step >= 10) {
        _masterVolume = to;
        t.cancel();
      }
      if (!_xfRamping) unawaited(_applyVolume());
    });
  }

  /// Volume efektif untuk [t]: master × gain (bila normalisasi menyala).
  double _volumeFor(Track? t) =>
      (_masterVolume * _sleepFade * _drivingVolume * _gainFactor(t)).clamp(
        0.0,
        1.0,
      );
  Future<void> _applyVolume() async {
    final cur = engine.current;
    final v = _volumeFor(cur);
    await _activePlayer.setVolume(v);
    if (_xfMode) await _idlePlayer.setVolume(0);
  }

  /// Muat gain trek ke cache (netral bila belum tercatat).
  ///
  /// Berkas lokal: dari `track_gains` (hasil ukur estimator) —
  /// kontrak F2 utuh. Trek katalog (Ronde 8103, C2): dari METADATA
  /// loudness, dengan urutan sumber (1) catatan buku format pemenang
  /// sesi ini, (2) baris unduhan permanen, (3) baris stream_formats
  /// yang belum kedaluwarsa. Tak ada di mana pun → 1.0 dan dicatat
  /// sekali per sesi: trek itu tidak dinormalisasi (jujur absen —
  /// katalog TIDAK PERNAH jatuh ke pengukuran RMS).
  Future<double> _gainFor(Track t) async {
    final cached = _gainCache[t.key];
    if (cached != null) return cached;
    if (loudnessMeasurableFor(t.key)) {
      final g = await db.trackGain(t.key) ?? 1.0;
      _gainCache[t.key] = g;
      return g;
    }
    var gain = metadataGainFor(_formatBook[t.key]);
    if (gain == null) {
      final dl = await db.downloadLoudness(t.key);
      if (dl != null) {
        gain = gainFromMetadataLoudness(measuredLufsFromMetadata(
          loudnessDb: dl.loudnessDb,
          perceptualLoudnessDb: dl.perceptualLoudnessDb,
        ));
      }
    }
    if (gain == null) {
      for (final f in await db.cachedStreamFormats(t.key)) {
        gain = metadataGainFor(f);
        if (gain != null) break;
      }
    }
    if (gain == null) {
      _gainCache[t.key] = 1.0;
      if (_noLoudnessLogged.add(t.key)) {
        Observability.instance.log(
          'normalisasi-tanpa-data',
          '${t.key} "${t.title}": metadata loudness tidak ada di '
              'buku/DB — trek berbunyi tanpa normalisasi',
        );
      }
      return 1.0;
    }
    _gainCache[t.key] = gain;
    return gain;
  }

  /// Sinkronkan cache gain katalog dari keadaan buku format
  /// SESUDAH sebuah komit (Ronde 8103, C2): gain mengikuti disiplin
  /// titik-menang yang sama dengan penanda format — corong komit
  /// memanggil ini untuk kunci yang disentuhnya, dan nilai dibaca
  /// dari catatan yang kini tampil di buku (untuk kunci yang sedang
  /// berbunyi, aturan 8100 menjamin catatan itu milik instans yang
  /// berbunyi, bukan instans lain berkunci sama). Catatan tanpa
  /// loudness tidak menyentuh cache: loudness adalah sifat trek —
  /// nilai yang sudah dikenal dari resolusi mana pun tetap sah.
  void _syncCatalogGainFromBook(TrackKey key) {
    if (loudnessMeasurableFor(key)) return; // lokal: milik estimator
    final info = _formatBook[key];
    final gain = metadataGainFor(info);
    if (gain == null) return;
    if (_gainCache[key] == gain) return;
    _gainCache[key] = gain;
    final measured = measuredLufsFromMetadata(
      loudnessDb: info!.loudnessDb,
      perceptualLoudnessDb: info.perceptualLoudnessDb,
    );
    Observability.instance.log(
      'normalisasi-gain',
      '$key metadata terukur=${measured?.toStringAsFixed(1)} LUFS '
          'faktor=${gain.toStringAsFixed(3)}',
    );
  }

  /// Probe diagnostik: paksa gain trek berjalan sementara (TIDAK disimpan) —
  /// dipakai layar Diagnostik Putar untuk membuktikan tahap gain bekerja.
  Future<void> probeNormalizationGain(double gain) async {
    final cur = engine.current;
    if (cur == null) return;
    _probeKey = cur.key;
    _probeGain = gain.clamp(0.0, 2.0);
    await _applyVolume();
  }

  void clearNormalizationProbe() {
    _probeKey = null;
    _probeGain = null;
  }

  /// Ganti mode transisi . Mengembalikan true bila berlaku mulai
  /// lagu berikutnya (ada lagu berjalan), false bila berlaku seketika.
  Future<bool> setTransitionMode(String mode) async {
    if (mode != 'gapless' && mode != 'crossfade') return false;
    await db.setPref('playback.transition', mode);
    if (engine.current == null || !_activePlayer.playing) {
      transitionMode = mode;
      pendingTransitionMode = null;
      return false;
    }
    if (mode == transitionMode) {
      pendingTransitionMode = null;
      return false;
    }
    pendingTransitionMode = mode;
    return true;
  }

  /// Durasi crossfade (detik, 1–12) — berlaku mulai transisi berikutnya.
  Future<void> setCrossfadeSecs(double secs) async {
    crossfadeSecs = secs.clamp(1, 12);
    await db.setPref('playback.crossfadeSecs', crossfadeSecs);
  }

  Future<void> setNormalization(bool on) async {
    normalizationOn = on;
    await db.setPref('playback.normalization', on);
    await _applyVolume();
    // Visualizer mengikuti GERBANG KONSUMEN (bukan sakelar ini saja):
    // mati di sini tidak memadamkannya bila napas masih membutuhkannya,
    // dan menyala di sini tidak perlu tahu siapa lagi yang memakai.
    // Ronde 8103: suara konsumen normalisasi sendiri dinilai ulang —
    // ia hanya berbunyi bila trek lokal sedang berbunyi.
    _refreshNormalizationVisWant();
  }

  /// Gain hasil ukur Visualizer untuk [key] (dipakai mulai putaran berikutnya).
  void noteGainMeasured(TrackKey key, double gain) {
    _gainCache[key] = gain;
  }

  /// ID sesi audio kedua pemain (null bila belum pernah berbunyi).
  List<int?> get audioSessionIds => [
    _player.androidAudioSessionId,
    _playerB.androidAudioSessionId,
  ];

  /// ID sesi pemain yang SEDANG berbunyi (untuk atribusi peristiwa RMS
  /// per sesi — peristiwa Visualizer membawa sessionId-nya sendiri).
  int? get activeAudioSessionId => _activePlayer.androidAudioSessionId;

  /// Durasi pemain yang sedang berbunyi, bila ia memegang SATU sumber
  /// (mode crossfade) — cadangan perekam waveform saat durasi metadata
  /// trek tak diketahui (Ronde 8105, A-P5). Bukti bangku §4: ei168
  /// berbunyi 7 menit dengan durasi "–" (metadata null) → perekam
  /// membuang SEMUA feed sebagai durasi0 → 0 writes → waveform datar;
  /// pemainnya sendiri SUDAH tahu durasi begitu sumber terpasang.
  /// Mode gapless TIDAK memakai ini: pemainnya memegang gabungan dan
  /// durasinya total, bukan per trek (perekam tetap memakai metadata).
  Duration? get soundingSingleDuration =>
      _xfMode ? _activePlayer.duration : null;

  /// Kunci trek yang benar-benar dimuat pemain berbunyi pada indeks
  /// berjalannya — "trek berbunyi" versi PEMAIN, pembanding jujur bagi
  /// engine.current versi antrean (Ronde Perbaikan Waveform Perangkat:
  /// atribusi umpan RMS harus bisa dibuktikan sama/berbeda dari layar
  /// Diagnostik). Jalur gapless: indeks sumber gabungan → [_sourceTracks].
  /// Jalur crossfade: pemain aktif memegang trek pada [_currentFullIndex].
  TrackKey? get soundingKey {
    if (_xfMode) {
      final q = engine.fullQueue;
      if (_currentFullIndex < 0 || _currentFullIndex >= q.length) return null;
      return q[_currentFullIndex].key;
    }
    final idx = _activePlayer.currentIndex;
    if (idx == null || idx < 0 || idx >= _sourceTracks.length) return null;
    return _sourceTracks[idx].key;
  }

  /// Terapkan setelan EQ tersimpan ke satu sesi (dipanggil saat sesi baru muncul).
  /// Ronde C3: kini pembungkus tipis di atas [_applyEffectiveEqToSession]
  /// — resolusi untuk trek berbunyi saat ini. Dengan AutoEQ mati,
  /// perilaku persis pra-C3.
  Future<void> _applyEqToSession(int sessionId) =>
      _applyEffectiveEqToSession(sessionId);

  /// Trek untuk kunci [key] dari antrean penuh (null bila tak ada).
  Track? _trackForKey(TrackKey? key) {
    if (key == null) return null;
    final cur = engine.current;
    if (cur != null && cur.key == key) return cur;
    for (final t in engine.fullQueue) {
      if (t.key == key) return t;
    }
    return null;
  }

  /// Terapkan kurva EFEKTIF (resolusi [AutoEqResolver], RANCANG-C3
  /// §6/§7) untuk [track] (bawaan: trek berbunyi saat ini) ke satu
  /// sesi. Induk mati → tidak menerapkan apa pun (perilaku pra-C3).
  /// Auto menyala + kurva segar + frekuensi cocok → kurva otomatis
  /// (dijepit ke rentang perangkat sesi ini); selain itu manual.
  /// Semua kegagalan tertangkap & tercatat — jalur AutoEQ tidak
  /// pernah menahan atau menghentikan putar.
  Future<void> _applyEffectiveEqToSession(
    int sessionId, {
    Track? track,
  }) async {
    try {
      final enabled = await db.pref<bool>('audiofx.enabled') ?? false;
      if (!enabled) return;
      final preset = await db.pref<int>('audiofx.preset') ?? -1;
      final bandsRaw = await db.pref<List>('audiofx.bands');
      final bands = bandsRaw == null
          ? <int>[]
          : bandsRaw.map((e) => (e as num).toInt()).toList();
      var effPreset = preset;
      var effBands = bands;
      if (autoEqEnabled) {
        final t = track ?? _trackForKey(soundingKey) ?? engine.current;
        if (t != null) {
          final info = await _fx.eqInfo(sessionId);
          if (info != null) {
            AutoEqCurve? curve;
            final src = silenceSourceFor(t);
            if (src != null) {
              curve = await silenceAnalyzer.validAutoEq(t, src);
            }
            final res = AutoEqResolver.resolve(
              masterEnabled: true,
              autoEnabled: true,
              curve: curve,
              currentFreqsHz: info.centerFreqHz,
              manualPreset: preset,
              manualBands: bands,
            );
            if (res.source == AutoEqSource.otomatis) {
              effPreset = res.preset;
              effBands = [
                for (final g in res.bandLevels)
                  g.clamp(info.minLevel, info.maxLevel),
              ];
            }
          }
        }
      }
      final ok = await _fx.eqApply(
        sessionId: sessionId,
        enabled: true,
        preset: effPreset,
        bandLevels: effBands,
      );
      if (!ok) {
        // Dulu kegagalan ini senyap total (F2 Batch 2.1): kini tercatat agar
        // "EQ tidak jalan" di perangkat nyata punya bukti, bukan tebakan.
        Observability.instance.log(
          'eq-terapkan-gagal',
          'sesi $sessionId — Equalizer menolak dibuat/diterapkan pada sesi pemain.',
        );
      }
    } catch (e) {
      Observability.instance.log(
        'eq-terapkan-gagal',
        'sesi $sessionId — penerapan kurva efektif gagal: $e',
      );
    }
  }

  /// Kait AutoEQ pada titik komit trek (titik-titik yang sama dengan
  /// `_silenceOnTrackStarted`, RANCANG-C3 §6/§7):
  /// - terapkan kurva efektif trek ini — jalur langsung/gapless ke
  ///   KEDUA sesi; pramuat crossfade ([idleOnly]) HANYA ke sesi
  ///   pemain diam, sesi aktif tidak disentuh;
  /// - bila auto menyala, kurva belum ada/basi, dan sumber berkas
  ///   ada → picu `ensureAutoEq` di latar dengan frekuensi dari
  ///   `eqInfo` sesi hidup mana pun (tak ada sesi/info → putaran
  ///   ini dilewati).
  /// Gagal-aman total: pengecualian tertangkap & tercatat.
  Future<void> _autoEqOnTrackStarted(Track t, {bool idleOnly = false}) async {
    try {
      if (idleOnly) {
        final idleId = _idlePlayer.androidAudioSessionId;
        if (idleId != null) {
          await _applyEffectiveEqToSession(idleId, track: t);
        }
      } else {
        for (final id in audioSessionIds) {
          if (id != null) await _applyEffectiveEqToSession(id, track: t);
        }
      }
      if (!autoEqEnabled || idleOnly) return;
      final source = silenceSourceFor(t);
      if (source == null) return;
      if (await silenceAnalyzer.validAutoEq(t, source) != null) return;
      EqInfo? info;
      for (final id in audioSessionIds) {
        if (id == null) continue;
        info = await _fx.eqInfo(id);
        if (info != null) break;
      }
      if (info == null) return;
      unawaited(_autoEqEnsureAndApply(t, source, info.centerFreqHz));
    } catch (e) {
      Observability.instance.log(
        'autoeq-analisis-gagal',
        '"${t.title}": kait AutoEQ gagal — $e',
      );
    }
  }

  /// Kelanjutan latar [_autoEqOnTrackStarted]: sesudah kurva selesai
  /// dihitung untuk trek yang MASIH berbunyi dan auto menyala,
  /// terapkan ke sesi yang sedang berbunyi (crossfade: sesi aktif
  /// saja; selain itu kedua sesi) + log `autoeq-diterapkan`
  /// (preseden Paket C C4, RANCANG-C3 §6).
  Future<void> _autoEqEnsureAndApply(
    Track t,
    String source,
    List<int> freqsHz,
  ) async {
    try {
      final ok = await silenceAnalyzer.ensureAutoEq(t, source, freqsHz);
      if (!ok || !autoEqEnabled) return;
      if (engine.current?.key != t.key) return;
      if (_xfMode) {
        final id = _activePlayer.androidAudioSessionId;
        if (id != null) await _applyEffectiveEqToSession(id, track: t);
      } else {
        for (final id in audioSessionIds) {
          if (id != null) await _applyEffectiveEqToSession(id, track: t);
        }
      }
      Observability.instance.log(
        'autoeq-diterapkan',
        '"${t.title}": kurva AutoEQ diterapkan di tengah putaran',
      );
    } catch (e) {
      Observability.instance.log(
        'autoeq-analisis-gagal',
        '"${t.title}": penerapan kurva tengah-putaran gagal — $e',
      );
    }
  }

  /// Pelacak sesi per pemain untuk higiene efek (Ronde Kresek): memutuskan
  /// sesi lama mana yang efeknya harus dilepas saat session-id berganti.
  final _fxTracker = SessionFxTracker();

  final _sessionAppearances = StreamController<int>.broadcast();

  /// Sesi audio pemain yang baru muncul (untuk UI yang menunggu sesi,
  /// mis. seksi EQ di Pengaturan).
  Stream<int> get audioSessionAppearances => _sessionAppearances.stream;
  final QueueEngine engine = QueueEngine();

  StreamQuality quality = StreamQuality.normal;
  bool autoResume = true;

  // ---------- Sapuan Kepatuhan pra-1.0.0 ----------
  /// D-03: mode hemat data (PRD 5.13). Saat aktif, kualitas EFEKTIF selalu
  /// Rendah — apa pun pilihan pengguna — dan pilihan Tinggi dicegah di
  /// jaringan seluler (penjaga di Pengaturan + kualitas efektif di sini).
  bool dataSaverOn = false;

  /// Jenis jaringan terakhir yang diketahui ('wifi'|'mobile'|…) untuk
  /// keputusan hemat data; diperbarui malas lewat SysChannel.
  String _networkKind = 'unknown';
  String get networkKind => _networkKind;
  Future<void> refreshNetworkKind() async {
    _networkKind = await SysChannel.networkType();
  }

  /// Kualitas yang benar-benar dipakai resolusi aliran.
  StreamQuality get effectiveQuality =>
      dataSaverOn ? StreamQuality.low : quality;

  final Map<TrackKey, StreamQuality> _trackQualityOverride = {};

  /// Kualitas efektif per trek dengan menghormati penurunan kualitas
  /// audio-only untuk trek berjalan dan mode hemat data.
  StreamQuality effectiveQualityFor(TrackKey key) =>
      dataSaverOn ? StreamQuality.low : (_trackQualityOverride[key] ?? quality);

  final Map<TrackKey,
      ({int? statusCode, bool isTransportError, int reqStart, DateTime at})>
      _lastProxyWindowFailure = {};

  /// Galat resolusi terakhir per trek agar onRungFailed anak proxy tetap
  /// mengenali penolakan spesifik-lagu (mis. RegionUnavailableException)
  /// meski proxy loopback just_audio membungkusnya sebagai HTTP 500.
  final Map<TrackKey, ({Object error, DateTime at})> _lastTrackResolveError = {};

  bool _isTrackSpecificRungFailure(TrackKey? key, int rung, Object e) {
    if (isTrackSpecificRejectionError(e)) return true;
    if (key == null || rung != LoadLadder.rungAdaptiveProxy) return false;
    final now = DateTime.now();
    final resolveErr = _lastTrackResolveError[key];
    if (resolveErr != null &&
        now.difference(resolveErr.at) <= const Duration(seconds: 5) &&
        isTrackSpecificRejectionError(resolveErr.error)) {
      return true;
    }
    final wf = _lastProxyWindowFailure[key];
    if (wf != null &&
        now.difference(wf.at) <= const Duration(seconds: 5) &&
        !wf.isTransportError &&
        (wf.statusCode == 403 ||
            wf.statusCode == 404 ||
            wf.statusCode == 410 ||
            wf.statusCode == 416)) {
      return true;
    }
    return false;
  }

  StreamQuality? _stepDownAudioQualityForTrack(TrackKey key) {
    if (dataSaverOn) return null;
    final next = lowerAudioQuality(effectiveQualityFor(key));
    if (next == null) return null;
    _trackQualityOverride[key] = next;
    return next;
  }

  /// D-33: perilaku saat fokus audio menyusut sebagian (duck). 'duck' =
  /// volume diturunkan (bawaan); 'pause' = jeda penuh dengan hak lanjut
  /// otomatis, seperti interupsi tipe jeda. Setelan PRD 5.13.
  bool duckLowersVolume = true;
  Timer? _duckRampTimer;

  /// D-32: keadaan suka trek berjalan untuk kontrol notifikasi + kait
  /// sakelarnya (dipasang app dari LibraryController).
  bool notificationLiked = false;
  VoidCallback? onToggleLikeRequest;
  void setNotificationLiked(bool liked) {
    if (notificationLiked == liked) return;
    notificationLiked = liked;
    final e = _lastPlaybackEvent;
    if (e != null) playbackState.add(_transformState(e, _activePlayer));
  }

  /// Buku format PEMENANG (Ronde 8097, menggantikan peta "resolusi
  /// terakhir" 8096): isinya hanya ditulis pada titik komit — laporan
  /// anak milik percobaan tangga yang MENANG, anak yang terpasang
  /// langsung ke sumber hidup, dan format sajian nyata anak proxy.
  /// Resolusi semata (termasuk milik percobaan yang gugur) tidak
  /// pernah menyentuhnya; lihat builds/bukti-ronde-8097/BEDAH.md.
  final FormatWinBook _formatBook = FormatWinBook();

  /// Ronde 8100: indeks sumber terakhir yang ditangani
  /// _onIndexChanged — dasar mendeteksi transisi MAJU (instans
  /// baru mulai berbunyi) untuk promosi catatan tertunda buku
  /// format. Direset ke -1 setiap bangun sumber penuh terkomit.
  int _lastBookSourceIndex = -1;

  /// Asal resolusi terakhir per trek (Tahap 3): true = jalur DIRECT-1 —
  /// dasar keputusan memanggil [directRejectedHook] pada galat putar.
  final Map<TrackKey, bool> _resolvedDirect = {};

  /// Label penanda kualitas aktual trek berjalan (Ronde 8096,
  /// pengikatan diperbaiki 8097): `<Codec> · <kbps> kbps` dari format
  /// anak yang benar-benar menang/berbunyi; null bila formatnya
  /// belum ditentukan (penanda disembunyikan).
  String? get currentFormatLabel {
    final cur = engine.current;
    if (cur == null) return null;
    return currentFormatLabelFor(cur.key);
  }

  /// Label penanda untuk kunci tertentu — dipakai getter berjalan
  /// dan catatan diagnosis format-tercatat.
  String? currentFormatLabelFor(TrackKey key) => formatLabelForPlayback(
        downloaded: downloadedPaths.containsKey(key),
        downloadFormat: downloadedFormats[key],
        streamInfo: _formatBook[key],
      );

  /// Komit laporan format milik SATU percobaan tangga yang MENANG
  /// (Ronde 8097): [records] dikumpulkan pemanggil dari
  /// `LoadLadder.childFor(onChildFormat:)` selama percobaan itu
  /// berjalan dan hanya diteruskan ke sini sesudah `LoadLadder.run`
  /// kembali dengan sukses — percobaan yang gugur tidak menyentuh
  /// label sama sekali. Nilai null pada sebuah kunci = anak
  /// terpasangnya proxy/berkas/lokal: catatan lama kunci itu
  /// dibuang (label bersembunyi sampai kebenaran baru terkomit).
  /// Ronde 8099: [servingEpochAtStart] = potret epoch sajian buku
  /// saat percobaan mulai — sajian yang tiba SELAMA percobaan
  /// (anak proxy menyajikan di tengah setAudioSource) tidak ikut
  /// terhapus oleh catatan null percobaan itu sendiri.
  /// Ronde 8100: [replacesSoundingChild] meneruskan sifat
  /// pembangunan pemilik catatan ke buku — pembangunan yang
  /// TIDAK mengganti anak yang sedang berbunyi (sisipan anak /
  /// preload crossfade) tidak boleh menghapus/menimpa catatan
  /// kunci yang sedang berbunyi dengan catatan instans lain
  /// berkunci sama; buku menyimpannya tertunda (lihat
  /// FormatWinBook.commitAttempt & _promotePendingFor).
  /// Log format-tercatat terbit di sini, hanya saat label sebuah
  /// kunci berubah — mencatat format yang MENANG.
  void _commitAttemptFormats(
      Map<TrackKey, StreamInfo?> records, String source,
      {int? servingEpochAtStart, bool replacesSoundingChild = true}) {
    if (records.isEmpty) return;
    final before = <TrackKey, String?>{
      for (final k in records.keys) k: currentFormatLabelFor(k),
    };
    _formatBook.commitAttempt(records,
        servingEpochAtStart: servingEpochAtStart,
        replacesSoundingChild: replacesSoundingChild,
        soundingKey: replacesSoundingChild ? null : engine.current?.key,
        source: source);
    for (final key in records.keys) {
      // Ronde 8103 (C2): gain katalog ikut berkomit di titik menang
      // yang sama — dibaca dari keadaan buku sesudah komit ini.
      _syncCatalogGainFromBook(key);
      final now = currentFormatLabelFor(key);
      if (now == before[key]) continue;
      _formatChanges.add(key);
      final info = _formatBook[key];
      Observability.instance.log(
        'format-tercatat',
        '$source $key itag=${info?.itag} codec=${info?.codec} '
            'bitrate=${info?.bitrate} label=$now',
      );
    }
  }

  /// Komit format yang benar-benar DISAJIKAN anak proxy untuk
  /// treknya (Ronde 8097, dari ResolvingAudioSource.onServingFormat
  /// lewat LoadLadder.onProxyServing): kebenaran saji — info utama
  /// saat byte utama mengalir, info cadangan sesudah fallback —
  /// yang menimpa catatan bangun apa pun untuk kunci itu.
  void _commitServingFormat(Track t, StreamInfo info) {
    _resolvedDirect[t.key] = info.viaDirectPath;
    final before = currentFormatLabelFor(t.key);
    _formatBook.commitServing(t.key, info);
    // Ronde 8103 (C2): sajian proxy adalah kebenaran yang berbunyi —
    // gain katalog ikut tersinkron dari catatan sajian ini.
    _syncCatalogGainFromBook(t.key);
    final now = currentFormatLabelFor(t.key);
    if (now == before) return;
    _formatChanges.add(t.key);
    Observability.instance.log(
      'format-tercatat',
      'proxy-saji ${t.key} itag=${info.itag} codec=${info.codec} '
          'bitrate=${info.bitrate} label=$now',
    );
  }

  /// Ronde 8100: promosikan catatan tertunda untuk [key] — dipakai
  /// corong pergantian instans (transisi indeks maju gapless &
  /// selesai ramp crossfade) tepat saat instans berikutnya
  /// berkunci itu mulai berbunyi. Log format-tercatat terbit
  /// dengan sumber ASAL catatan yang dipromosikan (pembangunan
  /// yang menghasilkannya), hanya saat label berubah — pola yang
  /// sama dengan dua pintu komit lain.
  void _promotePendingFor(TrackKey key) {
    final before = currentFormatLabelFor(key);
    final origin = _formatBook.promotePending(key);
    if (origin == null) return;
    // Ronde 8103 (C2): catatan yang dipromosikan adalah milik
    // instans yang kini berbunyi — gainnya ikut menjadi yang sah.
    _syncCatalogGainFromBook(key);
    final now = currentFormatLabelFor(key);
    if (now == before) return;
    _formatChanges.add(key);
    final info = _formatBook[key];
    Observability.instance.log(
      'format-tercatat',
      '$origin $key itag=${info?.itag} codec=${info?.codec} '
          'bitrate=${info?.bitrate} label=$now',
    );
  }

  bool get _canRefreshSkipIntent =>
      _activePlayer.playing ||
      _playIntentActive ||
      _lastPauseCause == PauseCause.autoStop;

  void _refreshIntentOnActiveSkip() {
    if (_canRefreshSkipIntent) {
      _notePlayIntent();
    }
  }

  String? _pendingLoadSeekKey;
  Duration? _pendingLoadSeekPos;

  void _clearPendingLoadSeek() {
    _pendingLoadSeekKey = null;
    _pendingLoadSeekPos = null;
  }

  String? get _activeSeekTargetKey {
    if (!_xfMode && _glAnchor.isSet && _glAnchor.gen == _playGen) {
      return _glAnchor.key?.toString() ?? engine.current?.key.toString();
    }
    return engine.current?.key.toString();
  }

  void _maybeApplyPendingLoadSeek(AudioPlayer p, String keyStr) {
    if (_pendingLoadSeekKey != keyStr || _pendingLoadSeekPos == null) return;
    if (p.processingState != ProcessingState.ready) return;
    final targetSeek = _pendingLoadSeekPos!;
    _clearPendingLoadSeek();
    if ((p.position - targetSeek).abs() > const Duration(milliseconds: 500)) {
      unawaited(p.seek(targetSeek).catchError((_) {}));
      _lastPosition = targetSeek;
    }
    _healthyBaselinePos =
        targetSeek > Duration.zero ? targetSeek : Duration.zero;
    _seedCommittedPosition(keyStr, targetSeek);
  }

  bool _shouldDeferSeek(String? curKey) => shouldDeferSeek(
    currentKey: curKey,
    committedKey: _lastCommittedSourceKey,
    playerLoadsInFlight: _playerLoadsInFlight[_activePlayer] ?? 0,
    xfMode: _xfMode,
    xfInstallBusy: _xfInstallBusy,
    gaplessBuildsInFlight: _currentGenGaplessBuildsInFlight,
    recovering: _recoveryOwnsCurrentGen,
    gaplessAnchorPending:
        !_xfMode && _glAnchor.isSet && _glAnchor.gen == _playGen,
    playerLoading:
        !_xfMode && _activePlayer.processingState == ProcessingState.loading,
  );

  Duration _effectiveCurrentTrackPosition() => effectiveTrackPosition(
    playerPosition: _activePlayer.position,
    currentKey: engine.current?.key.toString(),
    committedKey: _lastCommittedSourceKey,
    playerLoadsInFlight: _playerLoadsInFlight[_activePlayer] ?? 0,
    xfMode: _xfMode,
    xfInstallBusy: _xfInstallBusy,
    gaplessBuildsInFlight: _currentGenGaplessBuildsInFlight,
    pendingLoadSeekKey: _pendingLoadSeekKey,
    pendingLoadSeekPos: _pendingLoadSeekPos,
    gaplessAnchorPending:
        !_xfMode && _glAnchor.isSet && _glAnchor.gen == _playGen,
    playerLoading:
        !_xfMode && _activePlayer.processingState == ProcessingState.loading,
  );

  void _startPlaybackAsync(AudioPlayer player) {
    unawaited(
      player.play().catchError((Object e, StackTrace st) {
        if (isInterruptionError(e)) return;
        Observability.instance.log('putar-gagal', describeError(e, st));
      }),
    );
  }

  /// Sinkronkan generasi pemilik pemutar ketika perintah keluar dini pada
  /// batas/penolakan tanpa mengganti sumber terkomit, agar p.errorStream
  /// milik trek yang masih berjalan tidak gugur palsu sebagai usang.
  void _refreshCommittedOwnerGen() {
    final p = _activePlayer;
    final curKey = engine.current?.key.toString();
    if (curKey == null || curKey != _lastCommittedSourceKey) return;
    if ((_playerLoadsInFlight[p] ?? 0) > 0) return;
    final owner = _playerOwners[p];
    if (owner != null && owner.trackKey == curKey && owner.gen != _playGen) {
      _playerOwners[p] = (trackKey: curKey, gen: _playGen);
    }
  }

  /// B-01: cap waktu niat putar pengguna (ketuk) untuk sampel ketuk→bunyi.
  DateTime? _playIntentAt;
  PlaybackEvent? _lastPlaybackEvent;

  /// Keadaan `playing` terakhir yang tercatat instrumentasi regresi
  /// interupsi (untuk mencatat hanya flip-nya, bukan setiap emisi).
  bool? _lastPlayingLogged;

  /// D-09: pengawas posisi macet + timernya.
  final StallWatchdog _stallWatchdog = StallWatchdog();
  Timer? _stallTimer;

  /// Ronde 8087: detektor ulang-trek-sama + parkir (logika murni di
  /// repeat_detector.dart) + tik umpannya. Tik periodik — BUKAN aliran
  /// posisi — karena aliran posisi bisa berhenti mengalir tepat saat
  /// parkir/completed, keadaan yang justru harus dideteksi.
  final RepeatDetector _repeatDetector = RepeatDetector();
  Timer? _repeatTimer;

  /// Pengawas koherensi sesi (Ronde Bug Notifikasi): niat putar tanpa
  /// sumber / idle macet — diberi makan dari detak 1 detik yang sama.
  final SessionCoherenceWatchdog _coherence = SessionCoherenceWatchdog();

  /// Ronde 8092 (F4): pengawas loading-abadi — playing + loading/
  /// buffering tanpa kemajuan posisi/buffer selama 25 dtk.
  final LoadingWatchdog _loadingWatchdog = LoadingWatchdog();

  /// Hak lanjut-otomatis pasca-interupsi (matriks interupsi 2.2; laporan
  /// riyan 2026-10-24): hanya lahir bila interupsi sistem menjeda putaran
  /// yang SEDANG berbunyi. Jeda manual pengguna bersifat lengket dan
  /// membatalkan hak ini — lihat pause() dan interruption_policy.dart.
  bool _resumeAfterInterruption = false;
  DateTime? _interruptionPausedAt;

  // ---------- F2 Batch 2: unduhan & mode offline ----------
  /// Kunci → path berkas unduhan (diisi DownloadService lewat bootstrap).
  Map<TrackKey, String> downloadedPaths = {};

  /// Kunci → format aktual berkas unduhan (Ronde 8096; diisi
  /// DownloadService lewat bootstrap, sejajar [downloadedPaths]).
  Map<TrackKey, ({String? codec, int? bitrate})> downloadedFormats = {};

  /// Mode offline: hanya unduhan & file lokal yang boleh diputar/diantrekan.
  bool offlineMode = false;

  /// Sumber trek terunduh untuk isi ulang offline (diisi DownloadService).
  Future<List<Track>> Function()? offlineRefillSource;

  /// Dapat diputar tanpa jaringan: file lokal perangkat atau sudah terunduh.
  bool isOfflinePlayable(Track t) =>
      t.providerId == 'local' || downloadedPaths.containsKey(t.key);

  /// Kunci yang bisa diputar offline di seluruh sesi berjalan (dipakai filter).
  Set<TrackKey> get _offlinePlayableKeys {
    final out = downloadedPaths.keys.toSet();
    for (final t in engine.fullQueue) {
      if (t.providerId == 'local') out.add(t.key);
    }
    return out;
  }

  /// Menyalakan/mematikan mode offline. Menyalakan = menyaring antrean berjalan
  /// (lagu yang sedang berbunyi tidak dipotong); mematikan = antrean kembali
  /// menerima lagu streaming pada konteks berikutnya.
  Future<void> setOfflineMode(bool on) async {
    offlineMode = on;
    await db.setPref('offline.enabled', on);
    if (on) {
      final removed = engine.retainOffline(_offlinePlayableKeys);
      _tailMutVersion++;
      await _syncTailAfterMutation('saring offline');
      _emitQueue();
      if (removed > 0) {
        notices.add(l10n.noticeOfflineHidden(removed));
      }
    } else {
      _emitQueue();
    }
  }

  /// Isi ulang Putar Otomatis saat offline (L-11): HANYA dari trek terunduh,
  /// artis benih dulu, sisanya apa saja — dan SELALU berlabel terbatas di UI
  /// (QueueScreen membaca handler.offlineMode). Tidak pernah menyentuh jaringan.
  Future<void> _offlineRefill() async {
    final source = offlineRefillSource;
    if (source == null) return;
    final downloaded = await source();
    final queued = engine.fullQueue.map((t) => t.key).toSet();
    // Ronde 8074: pengecualian selera berlaku di jalur offline juga —
    // dan TIDAK ikut dilonggarkan saat kolam habis (pengecualian adalah
    // keputusan pengguna, bukan sinyal sesi).
    final exclTracks = await db.tasteExcludedTrackKeys();
    final exclArtists = {
      for (final byline in await db.tasteExcludedArtistBylines())
        AutoplayGate.primaryArtistKey(byline),
    };
    bool tasteExcluded(Track t) =>
        exclTracks.contains(t.key) ||
        exclArtists.contains(AutoplayGate.primaryArtistKey(t.artistNames));
    // Temuan vonis 2008 #4 berlaku juga di jalur offline: riwayat sesi
    // dikecualikan lebih dulu; pelonggaran hanya bila kolam unduhan habis.
    final playedKeys = engine.played.map((t) => t.key).toSet();
    var pool = downloaded
        .where(
          (t) =>
              !queued.contains(t.key) &&
              !engine.skippedKeys.contains(t.key) &&
              !playedKeys.contains(t.key) &&
              !tasteExcluded(t),
        )
        .toList();
    if (pool.isEmpty && playedKeys.isNotEmpty) {
      pool = downloaded
          .where(
            (t) =>
                !queued.contains(t.key) &&
                !engine.skippedKeys.contains(t.key) &&
                !tasteExcluded(t),
          )
          .toList();
      if (pool.isNotEmpty) {
        Observability.instance.log(
          'autoplay-isi-ulang',
          'offline: PELONGGARAN riwayat (kolam unduhan habis)',
        );
      }
    }
    final seedArtist = engine.seeds.isEmpty
        ? null
        : engine.seeds.first.artistNames
              .split(RegExp(r'[,&]'))
              .first
              .trim()
              .toLowerCase();
    pool.sort((a, b) {
      final aSame =
          seedArtist != null &&
          a.artistNames.toLowerCase().contains(seedArtist);
      final bSame =
          seedArtist != null &&
          b.artistNames.toLowerCase().contains(seedArtist);
      return (bSame ? 1 : 0).compareTo(aSame ? 1 : 0);
    });
    final batch = pool.take(15).toList();
    if (batch.isNotEmpty) {
      // Ronde 8066: mode cerdas menyala → batch yang baru mendarat diurut
      // cerdas di ekornya saja (antrean yang sudah ada tidak digeser).
      // Ronde 8075: mode Jujur (pure) melakukan hal yang sama dengan
      // Fisher–Yates + tahan-ulang siklus.
      final tailFrom = engine.autoplay.length;
      engine.appendAutoplay(batch);
      if (engine.shuffle == ShuffleMode.smart) {
        engine.smartOrderAutoplayTail(tailFrom);
      } else if (engine.shuffle == ShuffleMode.pure) {
        engine.honestOrderAutoplayTail(tailFrom);
      }
      _tailMutVersion++;
      await _extendSourceToQueue();
      if (!_xfMode &&
          _activePlayer.processingState == ProcessingState.completed &&
          engine.autoplayActive &&
          engine.effectiveQueue.isNotEmpty) {
        await _advanceIntoContinuation();
      }
    } else {
      engine.autoplayRefillFailed = true;
    }
    _emitQueue();
  }

  /// D-03: sakelar mode hemat data — kualitas efektif berubah seketika
  /// untuk resolusi berikutnya; trek berjalan tidak dipotong.
  Future<void> setDataSaver(bool on) async {
    dataSaverOn = on;
    await db.setPref('playback.dataSaver', on);
    if (on) unawaited(refreshNetworkKind());
  }

  /// Ronde 8098 (butir 4 bedah adaptif): instans URL yang sudah
  /// ditempatkan SATU percobaan refresh proaktif oleh penjadwal
  /// (kunci trek → URL). Badai lama: selama sisa hidup <30 mnt,
  /// detak pengawas menembak tiap ±20 dtk dan "penyegarannya"
  /// menulis ulang URL yang sama dari cache memori tanpa
  /// memperpanjang hidupnya. Kini instans yang sama tidak ditembak
  /// dua kali (lihat shouldAttemptProactiveRefresh).
  final Map<String, String> _proactiveRefreshAttempted = {};

  /// D-08 (PRD 5.4): refresh URL proaktif — untuk hingga 2 trek terdepan
  /// sesudah trek berjalan, bila URL tercache-nya tersisa <30 menit,
  /// segarkan di latar (buang entri + resolusi ulang ke cache) agar
  /// perpindahan tidak membayar resolusi di titik putar.
  Future<void> _proactiveRefresh() async {
    if (_stopped ||
        offlineMode ||
        _xfMode ||
        networkSuspect ||
        _recoveryOrPendingOwnsCurrentGen) {
      return;
    }
    final upcoming = engine.effectiveQueue.take(2).toList();
    for (final t in upcoming) {
      if (t.providerId == 'local' || downloadedPaths.containsKey(t.key))
        continue;
      try {
        final cached = await db.cachedStream(t.key);
        final remaining = await db.streamCacheRemaining(t.key);
        // Ronde 8098: gerbang instans — lewati diam-diam bila instans
        // URL ini sudah pernah dicoba segarkan (menembak ulang tidak
        // memperpanjang hidupnya; cache memori melayani URL yang sama).
        if (!shouldAttemptProactiveRefresh(
          remaining: remaining,
          currentUrl: cached?.url,
          attemptedUrl: _proactiveRefreshAttempted[t.key.toString()],
        )) {
          continue;
        }
        await db.clearStreamCacheFor(t.key);
        final info = await provider.resolveStream(t, effectiveQuality);
        _proactiveRefreshAttempted[t.key.toString()] = info.url;
        if (cached != null && info.url == cached.url) {
          // Penyegaran semu (bedah adaptif): URL hasil resolusi ulang
          // IDENTIK dengan yang dibuang — tidak ada hidup yang
          // diperpanjang, jadi tidak dicatat sebagai penyegaran.
          // Instansnya sudah tertandai di atas; detak berikutnya
          // melewatinya sampai URL-nya sungguh berganti.
          continue;
        }
        Observability.instance.log(
          'refresh-proaktif',
          '"${t.title}": URL disegarkan di latar (sisa ${remaining?.inMinutes} mnt)',
        );
      } catch (e) {
        // Gagal segar di latar BUKAN insiden keras: jalur reaktif L-10 tetap
        // menjadi jaring pengaman saat trek itu benar-benar diputar.
        Observability.instance.log(
          'refresh-proaktif-gagal',
          '"${t.title}": $e',
        );
      }
    }
  }

  /// D-15: pulihkan sesi Lanjut Besok dari snapshot antrean PENUH
  /// (konteks + antrean + riwayat + posisi), lalu putar. Pasangan simpan
  /// ada di app.dart (kait SleepService.onFire).
  Future<void> restoreSleepSession(Map<String, Object?> snap) async {
    final entryGen = _playGen;
    final keys = collectSnapshotKeys(snap);
    if (keys.isEmpty) return;
    final tracks = await db.tracksByKeys(keys.toList());
    final byKey = {for (final t in tracks) t.key: t};
    final liked = await db.likedKeys();
    final counts = await db.playCounts();
    final autoplayPref = await db.pref<bool>('playback.autoplay');
    if (entryGen != _playGen) return;
    final prev = engine.current;
    if (prev != null) _closeTrackEvent(prev, completed: false);
    // Ronde 8067: sinyal selera dimuat sebelum restore — alasan yang
    // sama seperti _restoreSession (restore warisan mode cerdas
    // menerapkan urutan di dalam engine.restore).
    engine.setSmartSignals(
      likedKeys: liked,
      playCounts: counts,
    );
    engine.restore(snap, byKey);
    _lastCommittedSourceKey = null;
    _lastCommittedTrack = null;
    // D-07 berlaku juga di sini: pref global menimpa snapshot.
    if (autoplayPref != null) {
      engine.autoplayEnabled = autoplayPref;
      if (!autoplayPref) engine.clearAutoplay();
    }
    // D-07 untuk mode acak (Ronde 8075): pref menimpa mode snapshot.
    await _reconcileShufflePrefsAfterRestore();
    _tailMutVersion++;
    if (entryGen != _playGen) return;
    // Butir D: terbitkan mode acak hasil pulih sekarang juga (pemutaran
    // yang menyusul memang menerbitkan lewat peristiwa pemain, tetapi
    // Player bisa dibuka sebelum peristiwa pertama tiba).
    syncShuffleState();
    final savedPosMs = (snap['positionMs'] as num?)?.toInt() ?? 0;
    if (savedPosMs > 0) {
      _pendingRestoreSeek = Duration(milliseconds: savedPosMs);
      _lastPosition = _pendingRestoreSeek!;
    }
    final cur = engine.current;
    if (cur == null) return;
    _notePlayIntent();
    mediaItem.add(_toMediaItem(cur));
    _emitQueue();
    final gen = ++_playGen;
    if (_xfMode) {
      var xfOk = false;
      try {
        await _xfPlayCurrent(cur, gen: gen);
        xfOk = true;
      } catch (e, st) {
        _routeXfCommandHeadFailure(
          e,
          st,
          what: '"${cur.title}"',
          attempted: cur,
          gen: gen,
        );
      }
      if (gen != _playGen || !xfOk) return;
      if (_trackStartedKey != cur.key &&
          _lastCommittedSourceKey == cur.key.toString()) {
        _stampTrackStarted(cur.key);
      }
    } else {
      Object? buildFailure;
      final built = await _buildOrNotify(
        fromFullIndex: 0,
        autoplay: true,
        what: '"${cur.title}"',
        gen: gen,
        firstOnly: true,
        userCommand: true,
        notifyPrepareFailure: false,
        onBuildFailed: (e) => buildFailure = e,
      );
      if (gen != _playGen) return;
      if (!built && buildFailure != null) {
        _handOffCommandHeadFailure(buildFailure!, attempted: cur, gen: gen);
        return;
      }
      if (!built) {
        _reconcileFailedPlayCommand(attempted: cur);
        return;
      }
      _stampTrackStarted(cur.key);
      final seek = _pendingRestoreSeek;
      if (seek != null && seek > Duration.zero) {
        try {
          await _player.seek(seek);
        } catch (_) {}
      }
      _pendingRestoreSeek = null;
      unawaited(_extendSourceToQueue(gen: gen));
    }
    _emitQueue();
    unawaited(_maybeRefill());
  }

  /// Sinkronkan mode acak engine ke playbackState terbit (Ronde Putusan
  /// Desain butir D — temuan vonis pemilik atas build 2009): baris kontrol
  /// Player membaca engine.shuffle LEWAT StreamBuilder playbackState,
  /// yang hanya membangun ulang saat peristiwa playbackState BARU tiba.
  /// Jalur yang menetapkan engine.shuffle tanpa peristiwa pemain —
  /// setSmartShuffle (sakelar Antrian/Pengaturan), pemulihan sesi &
  /// Lanjut Besok, pref boot di bootstrap — WAJIB memanggil ini; kalau
  /// tidak, ikon acak Player yang sedang terbuka basi sampai Player
  /// ditutup/dibuka atau lagu berganti. (Arah sebaliknya terasa seketika
  /// karena setShuffleMode memang menerbitkan status.) Murni sinkronisasi
  /// status terbit — perilaku mode tidak berubah sama sekali.
  void syncShuffleState() {
    playbackState.add(
      playbackState.value.copyWith(
        shuffleMode: audioServiceShuffleMode(engine.shuffle),
      ),
    );
  }

  /// Ronde 8075 — doktrin D-07 untuk mode acak: sesudah restore sesi
  /// (start dingin ATAU Brankas/Lanjut Besok), pref global acak adalah
  /// sumber kebenaran, sama seperti Putar Otomatis. Tanpa ini,
  /// memulihkan sesi yang tersimpan dengan mode berbeda membiarkan
  /// pref dan mesin berbeda pendapat: baris Pengaturan (berbasis
  /// pref) berbohong terhadap kartu Antrean (berbasis mesin) — temuan
  /// perburuan bug ronde 8075. Pref menyala → lapisan pref diterapkan
  /// di atas urutan sesi yang dipulihkan (apply* menanam potret dari
  /// urutan itu bila belum ada); pref mati → acak dipaksa mati penuh;
  /// kedua pref belum pernah ditulis (pemasangan warisan) → mode
  /// snapshot dibiarkan apa adanya. Sinyal selera sudah dimuat kedua
  /// pemanggil sebelum restore mesin.
  Future<void> _reconcileShufflePrefsAfterRestore() async {
    final smartPref = await db.pref<bool>('playback.smartShuffle');
    final shufflePref = await db.pref<bool>('playback.shuffle');
    if (smartPref == null && shufflePref == null) return;
    if (smartPref == true) {
      if (engine.shuffle != ShuffleMode.smart) {
        engine.shuffle = ShuffleMode.smart;
        engine.applySmartShuffle();
      }
    } else if (shufflePref == true) {
      if (engine.shuffle == ShuffleMode.smart) {
        engine.restoreSmartShuffleOrder();
        engine.shuffle = ShuffleMode.pure;
        engine.applyHonestShuffle();
      } else if (engine.shuffle == ShuffleMode.off) {
        engine.shuffle = ShuffleMode.pure;
        engine.applyHonestShuffle();
      }
    } else {
      // Tak ada pref yang menyala dan setidaknya satu eksplisit mati:
      // snapshot sesi asing tidak boleh menyalakan acak.
      if (engine.shuffle != ShuffleMode.off) {
        engine.shuffle = ShuffleMode.off;
        engine.restoreSmartShuffleOrder();
      }
    }
  }

  /// Sakelar utama panel Acak gabungan (Ronde 8075): menyalakan
  /// menerapkan lapisan yang dipilih pengguna — fondasi Jujur saja,
  /// atau Jujur + Cerdas bila pref cerdas menyala; mematikan
  /// mengembalikan urutan alami pra-acak dari potret dan mematikan
  /// kedua lapisan. Jahitan 8066/8067 dipertahankan persis: keadaan
  /// dipancarkan (syncShuffleState + _emitQueue) SEBELUM bedah ekor
  /// sumber diawait, dan kegagalan bedah dicatat sebagai insiden —
  /// tidak pernah menyamar sebagai sakelar mati.
  Future<void> setShuffle(bool on) {
    return _serial(() async {
      if (on) {
        final smart = await db.pref<bool>('playback.smartShuffle') ?? false;
        if (smart) {
          final liked = await db.likedKeys();
          final counts = await db.playCounts();
          engine.setSmartSignals(likedKeys: liked, playCounts: counts);
          engine.shuffle = ShuffleMode.smart;
          engine.applySmartShuffle();
        } else {
          engine.shuffle = ShuffleMode.pure;
          engine.applyHonestShuffle();
        }
      } else {
        engine.shuffle = ShuffleMode.off;
        engine.restoreSmartShuffleOrder();
      }
      _tailMutVersion++;
      if (_xfMode &&
          _xfPreloaded != null &&
          !_xfRamping &&
          _xfHead?.key != _xfPreloaded!.key) {
        _xfCancelPreload();
      }
      await db.setPref('playback.shuffle', on);
      if (!on) await db.setPref('playback.smartShuffle', false);
      syncShuffleState();
      _emitQueue();
      try {
        await _syncTailAfterMutation(on ? 'acak menyala' : 'acak mati');
      } catch (e) {
        Observability.instance.log('acak-sinkron-gagal', '$e');
      }
    });
  }

  /// Acak-ulang sekali ketuk dari panel (Ronde 8075): sisa antrean
  /// diurutkan ulang menurut lapisan aktif tanpa mengganti lagu
  /// berjalan; potret urutan alami tidak dibuang, jadi OFF sesudahnya
  /// tetap memulihkan urutan asli sesi.
  Future<void> reshuffleQueue() {
    return _serial(() async {
      if (engine.shuffle == ShuffleMode.off) return;
      if (engine.shuffle == ShuffleMode.smart) {
        final liked = await db.likedKeys();
        final counts = await db.playCounts();
        engine.setSmartSignals(likedKeys: liked, playCounts: counts);
      }
      engine.reshuffleUpcoming();
      _tailMutVersion++;
      if (_xfMode &&
          _xfPreloaded != null &&
          !_xfRamping &&
          _xfHead?.key != _xfPreloaded!.key) {
        _xfCancelPreload();
      }
      syncShuffleState();
      _emitQueue();
      try {
        await _syncTailAfterMutation('acak ulang panel');
      } catch (e) {
        Observability.instance.log('acak-sinkron-gagal', '$e');
      }
    });
  }

  /// Smart Shuffle (F2) — sejak Ronde 8075: sakelar ACAK CERDAS di
  /// dalam panel Acak gabungan (lapisan di atas fondasi Jujur).
  /// Menyalakan menaikkan mode ke cerdas dan langsung mengurut ulang
  /// antrean efektif berjalan (sekaligus menyalakan Acak utama bila
  /// ia mati — lapisan tidak mungkin hidup tanpa fondasinya).
  /// Mematikan TIDAK lagi mematikan acak: mode turun kembali ke
  /// fondasi Jujur (urutan dipulihkan ke alami dari potret, lalu
  /// fondasi diterapkan di atasnya). Mematikan ACAK SEPENUHNYA adalah
  /// pekerjaan sakelar utama (setShuffle / tombol Player), yang
  /// memulihkan urutan alami persis seperti jaminan 8066/8067.
  ///
  /// Ronde 8066 — AKAR CACAT sakelar no-op: versi lama berhenti di
  /// _emitQueue (tampilan) dan TIDAK PERNAH menyinkronkan sumber gabungan,
  /// padahal setiap mutasi antrean lain lewat _syncTailAfterMutation.
  /// Akibatnya urutan putar sebenarnya tetap urutan lama, dan rekonsiliasi
  /// indeks berbasis kunci (_onIndexChanged → _syncEngineTo) diam-diam
  /// mengonsumsi trek mesin yang mendahului trek yang sungguh berbunyi
  /// dalam urutan baru. Kini kedua arah sakelar menyinkronkan ekor sumber.
  ///
  /// Ronde 8067 — vonis HP atas 8066 ("masih belum berfungsi, respons
  /// tombol lambat"): tiga pengetatan di sini. (1) Sinyal selera hanya
  /// diambil saat MENYALAKAN — arah turun tidak lagi membayar dua kueri
  /// DB sebelum sakelar terasa. (2) Arah turun memulihkan urutan kapan
  /// pun potret ada, TANPA pagar mode — keadaan terbawa (potret
  /// tertanam tetapi flag sudah berubah lewat jalur lain) membuat
  /// pagar lama melewatkan pemulihan seluruhnya. (3) Keadaan mesin
  /// baru DIPANCARKAN (syncShuffleState + _emitQueue) sebelum bedah
  /// ekor sumber yang lambat diawait — saklar panel menggambar ulang
  /// dari queueStream, jadi ketukan terasa seketika; bedah ekor
  /// menyusul dan menyatu ke urutan mesin yang sama.
  Future<void> setSmartShuffle(bool on) {
    return _serial(() async {
      if (on) {
        final liked = await db.likedKeys();
        final counts = await db.playCounts();
        engine.setSmartSignals(likedKeys: liked, playCounts: counts);
        engine.shuffle = ShuffleMode.smart;
        engine.applySmartShuffle();
      } else {
        engine.restoreSmartShuffleOrder();
        if (engine.shuffle != ShuffleMode.off) {
          engine.shuffle = ShuffleMode.pure;
          engine.applyHonestShuffle();
        }
      }
      _tailMutVersion++;
      if (_xfMode &&
          _xfPreloaded != null &&
          !_xfRamping &&
          _xfHead?.key != _xfPreloaded!.key) {
        _xfCancelPreload();
      }
      await db.setPref('playback.smartShuffle', on);
      if (on) await db.setPref('playback.shuffle', true);
      syncShuffleState();
      _emitQueue();
      try {
        await _syncTailAfterMutation(
          on ? 'acak cerdas menyala' : 'acak cerdas turun ke jujur',
        );
      } catch (e) {
        // Keadaan + UI sudah terbit di atas — kegagalan bedah sumber
        // TIDAK boleh lagi menyamar sebagai sakelar mati (vonis HP
        // 20 Nov: lembar Antrean membeku total karena semua penerbitan
        // menunggu bedah ini). Catat sebagai insiden agar terbaca di
        // Diagnostik perangkat; sumber menyusul sembuh lewat mutasi
        // antrean berikutnya / bangun ulang ekor.
        Observability.instance.log('acak-sinkron-gagal', '$e');
      }
    });
  }

  ConcatenatingAudioSource? _source;
  List<Track> _sourceTracks =
      []; // trek yang saat ini termuat di _source (jendela)
  // (dulu: _windowStart — dihapus v4.3; pemetaan indeks kini lewat kunci trek
  // potret jendela karena fullQueue bergeser saat seksi terkonsumsi.)
  bool _extendingWindow = false;
  bool _extendPendingWindow = false;
  bool _extendPendingQueue = false;
  int? _extendPendingQueueGen;

  int _consecutiveFailures = 0;
  int _consecutiveDoorCuts = 0;

  /// Kunci trek yang potongan pintunya melahirkan trek aktif saat ini:
  /// kemajuan pemulihan memindahkan trek aktif KE trek yang terpotong, jadi
  /// keadaan muat trek itu sesudahnya bukan episode muat baru — tembakan
  /// pengawas loading atas kuncinya adalah sisa potongan, bukan macet muat.
  /// Ditandai saat penghitungan potongan, dibersihkan oleh komit apa pun,
  /// oleh niat putar baru, oleh galat asli atas trek aktif, dan oleh awal
  /// percobaan tangga yang asli atas trek yang sama.
  String? _doorCutCurrentKey;

  /// Kunci-kunci yang SUDAH terpotong
  /// di episode berjalan. Kemajuan pemulihan tidak pernah
  /// membangun kandidat yang kuncinya ada di himpunan ini — ia
  /// mengonsumsinya dan melompat ke kandidat berikut — sehingga
  /// peristiwa potong ganda atas trek yang sama mustahil menurut
  /// konstruksi, apa pun jalur pasokannya (lilitan siklus
  /// penyeleksi maupun pasokan-ulang restorePlayed). Ditambah di
  /// blok penghitungan potongan kedua cabang mode; dibersihkan
  /// persis di tempat kedua penghitung sah di-reset: kait komit
  /// [_resetFailuresOnCommittedKey], [_notePlayIntent], cabang
  /// berhenti-otomatis, [_stopAfterDoorCutRun], dan keadaan akhir
  /// antrean — BUKAN di cabang indeks _onIndexChanged.
  final Set<String> _doorCutKeysThisEpisode = {};
  DateTime? _autoStopAt;
  int _probationAttempts = 0;
  DateTime? _probationLastAt;
  bool _probationActive = false;
  String? _probationCandidateKey;
  bool _probationCutPending = false;

  /// Kaki kebangkitan terminal: trek tertahan
  /// yang melahirkan keadaan akhir antrean potongan — kandidat
  /// fallback penggerak percobaan. Dicatat oleh
  /// [_enterDoorCutQueueEndedTerminal] saat terminal berjalan;
  /// penggerak mengonsumsinya (membersihkannya) saat ia
  /// menggunakannya, agar trek yang sama tidak dicoba ulang
  /// sebagai fallback pada upaya berikutnya. Dibersihkan juga
  /// oleh niat putar baru dan oleh komit trek itu sendiri.
  Track? _doorCutTerminalTrack;

  /// Ronde 8092 D2 (R8a): sebab jeda terakhir — ditulis di setiap
  /// pintu jeda (pause()=user, _pauseFromSystem()=system, cabang
  /// berhenti-otomatis=autoStop) dan dibersihkan ke
  /// [PauseCause.none] oleh setiap pintu putar eksplisit lewat
  /// [_notePlayIntent].
  PauseCause _lastPauseCause = PauseCause.none;

  /// Ronde Bedah Sesi: niat putar eksplisit yang
  /// masih hidup — true di [_notePlayIntent], false di SETIAP
  /// penetapan [_lastPauseCause] (jeda pengguna/sistem/berhenti-
  /// otomatis). Pengawas beku-jeda hanya boleh menembak bila niat
  /// ini aktif DAN sebab jeda masih none.
  ///
  /// Ronde Pintu (8117): satu pengecualian penyalaan kembali —
  /// [_resetFailuresOnCommittedKey] menyalakan niat lagi (tanpa
  /// stempel baru) bila komit sumber trek berjalan membantah
  /// berhenti-otomatis; sebab user/system tidak pernah dibantah
  /// oleh komit. Log buktinya: 'niat-dipulihkan-komit'.
  bool _playIntentActive = false;

  /// Sebab jeda terakhir (untuk diagnosis/tes; penulisnya hanya
  /// pintu-pintu jeda & putar di handler ini).
  PauseCause get lastPauseCause => _lastPauseCause;

  bool get autoStoppedQueueEnded =>
      _lastPauseCause == PauseCause.autoStop && _doorCutTerminalTrack != null;

  @visibleForTesting
  bool get playIntentActive => _playIntentActive;

  /// Ronde 8092 D2 (R7d): kunci trek sumber terakhir yang TERKOMIT
  /// (setAudioSource berhasil) — titik reset terpusat penghitung
  /// gagal beruntun ada di [_resetFailuresOnCommittedKey].
  String? _lastCommittedSourceKey;
  /// Key whose committed source must prove healthy playback before clearing
  /// an active consecutive-failure or door-cut streak.
  String? _pendingStreakResetKey;
  Duration _healthyBaselinePos = Duration.zero;
  bool _stopped = false;
  Track? _lastCommittedTrack;
  final Map<AudioPlayer, ({String trackKey, int gen})> _playerOwners = {};

  bool _shouldClearStreakOnCommit(String key) {
    if (_consecutiveFailures == 0 && _consecutiveDoorCuts == 0) {
      _pendingStreakResetKey = null;
      return true;
    }
    _pendingStreakResetKey = key;
    return false;
  }

  void _confirmHealthyPlaybackForKey(String key) {
    if (_probationActive && _probationCandidateKey == key) {
      _probationAttempts = 0;
      _probationLastAt = null;
      _probationActive = false;
      _probationCandidateKey = null;
    }
    if (key == _lastCommittedSourceKey) {
      _lastNetworkRejectAt = null;
      _lastNetworkRejectKey = null;
      _silentCapKey = null;
      _silentCapAt = null;
      _urlAttempts.remove(key);
      _ladderAdvances.remove(key);
      _lastProxyWindowFailure.removeWhere((k, _) => k.toString() == key);
    }
    if (_pendingStreakResetKey != key) return;
    _pendingStreakResetKey = null;
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
  }

  /// Penetapan pemasangan per pemain — future
  /// penetapan (sukses ATAU galat) dari setAudioSource terakhir
  /// yang masih terbang pada pemain itu, dicatat oleh
  /// trackedInstall di situs tunggu gapless [_buildSource].
  /// Kemajuan pemulihan gapless menunggu penetapan ini sebelum
  /// bergerak (lihat [_awaitInstallSettlement]): load PERTAMA
  /// sesudah aktivasi berjalan di dalam inisialisasi aktivasi
  /// just_audio, jadi setAudioSource berikutnya mengantre di
  /// belakangnya dan tidak pernah mencapai platform selama yang
  /// pertama tertunda. Situs crossfade sengaja TIDAK dicatat:
  /// terbukti di bangku bahwa antrean pemain keluar bukan
  /// mekanismenya di mode itu.
  final Map<AudioPlayer, Future<void>> _installInFlight = {};
  final Map<AudioPlayer, int> _playerLoadsInFlight = {};

  void _decrementPlayerLoad(AudioPlayer player) {
    final n = _playerLoadsInFlight[player] ?? 0;
    if (n <= 1) {
      _playerLoadsInFlight.remove(player);
    } else {
      _playerLoadsInFlight[player] = n - 1;
    }
  }

  void _finishPlayerLoad(AudioPlayer player, {required bool failed}) {
    if (failed) {
      unawaited(
        Future<void>.delayed(Duration.zero, () {
          _decrementPlayerLoad(player);
        }),
      );
    } else {
      _decrementPlayerLoad(player);
    }
  }

  /// Marks a player's load future as pending so asynchronous errorStream
  /// events emitted by the same load() failure are not double-counted.
  Future<T> _runPlayerLoad<T>(
    AudioPlayer player,
    Future<T> Function() fn,
  ) async {
    _playerLoadsInFlight[player] = (_playerLoadsInFlight[player] ?? 0) + 1;
    var failed = false;
    try {
      return await fn();
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      _finishPlayerLoad(player, failed: failed);
    }
  }

  void _dispatchPlayerStreamError(AudioPlayer p, Object e) {
    if (p != _activePlayer) return;
    if ((_playerLoadsInFlight[p] ?? 0) > 0) return;
    final owner = _playerOwners[p];
    _onPlayerError(
      _AttributedError(
        e,
        trackKey: owner?.trackKey,
        gen: owner?.gen,
      ),
    );
  }

  /// Ronde 8092 D2 (R8b): perintah putar eksplisit = episode baru —
  /// niat putar dicatat (sebab-jeda dibersihkan) dan penghitung
  /// gagal beruntun episode lama TIDAK diwariskan.
  void _notePlayIntent() {
    _stopped = false;
    _ensureRuntimeTimers();
    _lastPauseCause = PauseCause.none;
    _playIntentActive = true;
    _lastIntentStampAt = DateTime.now();
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _autoStopAt = null;
    _probationAttempts = 0;
    _probationLastAt = null;
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _probationCutPending = false;
    _doorCutCurrentKey = null;
    _doorCutKeysThisEpisode.clear();
    _doorCutTerminalTrack = null;
    _urlAttempts.clear();
    _ladderAdvances.clear();
    _anchorBuildFailedKeys.clear();
    _trackQualityOverride.clear();
    _lastProxyWindowFailure.clear();
    _lastTrackResolveError.clear();
    _soundedCommittedKey = null;
    _lastSoundedPosition = Duration.zero;
    _lastSoundedAt = null;
    _lastPositionFromPostCommitIdle = false;
    _clearUserSeekTrack();
    _midStreamRebuildBudget.clear();
    _recoveringMidStreamKey = null;
    _lastSeekResetKey = null;
  }

  /// Ronde 8092 D2 (R7d): reset terpusat penghitung gagal beruntun
  /// pada titik komit penggantian sumber — hanya bila kunci yang
  /// terkomit BERBEDA dari kunci terkomit sebelumnya. Jatuh-balik
  /// pemulihan untuk trek yang SAMA (bangun ulang berjangkar kunci
  /// yang sama) tidak me-reset: itulah yang dihitung penghitung ini.
  void _resetFailuresOnCommittedKey(String key) {
    // Ronde Bedah Sesi: komit sumber selama pemulihan
    // berjalan = bukti pemulihan untuk kunci ini berhasil.
    if (_recovering) _recoverySuccessKey = key;
    // Komit apa pun membersihkan tanda trek-lahir-dari-potongan: sumber
    // yang terkomit adalah episode muat yang asli.
    _doorCutCurrentKey = null;
    _doorCutKeysThisEpisode.clear();
    if (_doorCutTerminalTrack?.key.toString() == key) {
      _doorCutTerminalTrack = null;
    }
    if (_lastCommittedSourceKey != key) {
      if (_shouldClearStreakOnCommit(key)) {
        _consecutiveFailures = 0;
        _consecutiveDoorCuts = 0;
      }
    }
    _lastCommittedSourceKey = key;
    if (engine.current?.key.toString() == key) {
      _lastCommittedTrack = engine.current;
    }
    // Ronde Pintu (8117): berhenti-otomatis menutup EPISODE gagal,
    // bukan sesi — bila mesin sendiri mengembalikan trek berjalan
    // ke sumber terkomit sesudahnya, premis pembersihan niatnya
    // terbantah oleh komit ini, jadi niat dipulihkan di titik
    // bantahannya. Ronde B-19: stempel niat ikut disegarkan di sini
    // agar cap lama pra-berhenti-otomatis tidak memicu potong pintu.
    if (_lastPauseCause == PauseCause.autoStop &&
        !_probationCutPending &&
        key == engine.current?.key.toString()) {
      _lastPauseCause = PauseCause.none;
      _playIntentActive = true;
      _lastIntentStampAt = DateTime.now();
      Observability.instance.log(
        'niat-dipulihkan-komit',
        'kunci=$key — sesi berkomit lagi sesudah berhenti-otomatis; '
            'niat putar dan stempel niat dipulihkan',
      );
    }
    if (_probationCutPending) _probationCutPending = false;
    _resetSeekTrackingOnCommittedKey(key);
  }
  static const int _maxSameTrackRecoveries = 3;
  final Map<String, int> _urlAttempts = {};
  final Map<String, int> _ladderAdvances = {};

  void _resetTrackRetryBudget(Track? track) {
    if (track == null) return;
    final k = track.key.toString();
    _urlAttempts.remove(k);
    _ladderAdvances.remove(k);
    _anchorBuildFailedKeys.remove(k);
    _trackQualityOverride.remove(track.key);
    _lastProxyWindowFailure.remove(track.key);
    _lastTrackResolveError.remove(track.key);
  }

  Future<void> _clearTrackCachesForRetry(TrackKey key) async {
    await db.clearStreamCacheFor(key);
    final p = provider;
    if (p case final MuxedCacheInvalidator inv) {
      inv.clearMuxedCacheFor(key);
    }
    if (p case final DirectCacheInvalidator inv) {
      inv.clearDirectCacheFor(key);
    }
  }

  /// Ronde 8092 D1 (R1): penjaga reentri pemulihan L-10 — selagi satu
  /// pemulihan berjalan, panggilan konkuren TIDAK berjalan bersamaan;
  /// ia hanya menandai tertunda dan SATU panggilan susulan dijalankan
  /// sesudah yang berjalan selesai (untuk keadaan trek saat itu).
  bool _recovering = false;
  bool _recoveryPending = false;
  int? _activeRecoveryGen;

  bool get _recoveryOwnsCurrentGen =>
      _recovering && isCurrentGenOwner(_activeRecoveryGen, _playGen);

  bool get _recoveryOrPendingOwnsCurrentGen =>
      _recoveryOwnsCurrentGen ||
      (_recoveryPending && isCurrentGenOwner(_recoveryPendingGen, _playGen));

  /// Ronde Bedah Sesi: kunci trek penghasil galat
  /// tertunda D1 + kunci yang pemulihannya BERKOMIT sukses selama
  /// pemulihan berjalan (dicatat di titik komit sumber tunggal
  /// [_resetFailuresOnCommittedKey]). Galat tertunda GUGUR bila
  /// kunci berjalan sudah berbeda atau komit sukses untuk kunci
  /// penghasilnya sudah terjadi — satu galat fisik tidak boleh
  /// terhitung dua kali.
  String? _recoveryPendingKey;
  int? _recoveryPendingGen;
  Object? _recoveryPendingError;
  bool _recoveryPendingDoorCut = false;
  bool _recoveryPendingUserCommand = false;
  bool _recoveryPendingLadderExhausted = false;
  String? _recoverySuccessKey;

  void _clearPendingRecoveryFields() {
    _recoveryPendingKey = null;
    _recoveryPendingGen = null;
    _recoveryPendingError = null;
    _recoveryPendingDoorCut = false;
    _recoveryPendingUserCommand = false;
    _recoveryPendingLadderExhausted = false;
  }

  /// Ronde 8092 D1 (R2): kunci trek yang bangun-ulang berjangkarnya
  /// sudah gugur total di tangga (anak ketat indeks 0 gugur) pada
  /// episode galat ini — jangkar beracun: bangun berikutnya untuk
  /// trek yang sama tidak dicoba lagi, jalur lewati yang berlaku.
  /// Dibersihkan saat trek itu benar-benar berganti/berbunyi (lihat
  /// _onIndexChanged) atau bangunnya berhasil.
  final Set<String> _anchorBuildFailedKeys = {};

  /// Ronde 8105 (B-P3): keadaan pemanas resolusi gapless — kepala
  /// berikut dipanaskan (resolusi eager) saat sisa trek berjalan
  /// ≤20 dtk, agar batas tidak membayar resolusi di titik putar.
  /// Satu pemanas pada satu waktu; kegagalan dicoba lagi terjadwal
  /// (maks 3/kepala, jeda ≥4 dtk; lihat [gaplessPrewarmDue]).
  /// Sukses yang segar (<30 dtk) tidak dipanaskan ulang.
  TrackKey? _gaplessPrewarmInFlightKey;
  TrackKey? _gaplessPrewarmFailedKey;
  TrackKey? _gaplessPrewarmLastSuccessKey;
  DateTime? _gaplessPrewarmLastAttemptAt;
  DateTime? _gaplessPrewarmLastSuccessAt;
  int _gaplessPrewarmRetryCount = 0;

  /// Tangga strategi muat: proxy adaptif → URI adaptif+header → URI muxed+header
  /// (Ronde 8099 — promosi proxy; sebelumnya v4.2: URI adaptif → URI muxed → proxy).
  /// Pemenang lengket per sesi; kegagalan setAudioSource/per-trek menaikkan tangga.
  late final LoadLadder _ladder = LoadLadder(
    resolveAdaptive: (t, {stillWanted}) async {
      try {
        final info = await provider.resolveStream(
          t,
          effectiveQualityFor(t.key),
          stillWanted: stillWanted,
        );
        _lastTrackResolveError.remove(t.key);
        _resolvedDirect[t.key] = info.viaDirectPath;
        // Ronde 8097: callback resolusi TIDAK lagi mencatat label
        // penanda — resolusi bukan pemutaran (bedah 8097).
        return info;
      } catch (e) {
        _lastTrackResolveError[t.key] = (error: e, at: DateTime.now());
        rethrow;
      }
    },
    // Ronde 8097: resolusi murni juga di sini — titik ini melayani
    // anak muxed-uri tangga DAN resolusi cadangan malas anak proxy;
    // keduanya melaporkan format anak lewat jalur komit masing-
    // masing (onChildFormat untuk anak URI, onServingFormat untuk
    // sajian proxy), bukan dari callback resolusi ini.
    resolveMuxed: (t) async {
      return provider.resolveMuxedFallback(t);
    },
    // Ronde 8097: sajian nyata anak proxy (utama atau cadangannya)
    // dikomit sebagai kebenaran format trek itu.
    onProxyServing: (t, info) => _commitServingFormat(t, info),
    onProxyWindowFailure: (t, statusCode, isTransportError, reqStart) {
      _lastProxyWindowFailure[t.key] = (
        statusCode: statusCode,
        isTransportError: isTransportError,
        reqStart: reqStart,
        at: DateTime.now(),
      );
    },
    refreshAdaptive: (t) async {
      final p = provider;
      final q = effectiveQualityFor(t.key);
      if (p case final FreshResolution fr) {
        return fr.resolveStreamFresh(t, q);
      }
      await db.clearStreamCacheFor(t.key);
      return p.resolveStream(t, q);
    },
    refreshAdaptiveFor: (t, failedInfo) async {
      final p = provider;
      final q = effectiveQualityFor(t.key);
      if (p case final TargetedFreshResolution tfr) {
        return tfr.resolveStreamFreshForItag(
          t,
          q,
          preferredItag: failedInfo.itag,
          invalidateDirectSession: failedInfo.viaDirectPath,
          rejectedUserAgent: failedInfo.viaDirectPath
              ? null
              : (failedInfo.userAgent ?? ResolvingAudioSource.playerUserAgent),
        );
      }
      if (p case final FreshResolution fr) {
        return fr.resolveStreamFresh(t, q);
      }
      await db.clearStreamCacheFor(t.key);
      return p.resolveStream(t, q);
    },
    onProxyRefreshed: (t, fresh, reqStart, statusCode) {
      _resolvedDirect[t.key] = fresh.viaDirectPath;
      Observability.instance.log(
        'proxy-segarkan-url',
        '"${t.title}" start=$reqStart dari HTTP $statusCode '
            '(itag=${fresh.itag ?? -1})',
      );
    },
    tagFor: _toMediaItem,
    isLocal: (t) => t.providerId == 'local',
    // F2 Batch 2: trek terunduh diputar dari berkas lokalnya (juga saat offline).
    localFileFor: (t) => downloadedPaths[t.key],
    // Tahap 3: penolakan URL adaptif oleh edge dilaporkan ke resolver
    // (kabel dipasang bootstrap ke layanan DIRECT-1).
    onAdaptiveRejected: (t) => _noteDirectRejected(t),
    // Ronde 8093: peristiwa masa percobaan tangga dicatat ke log insiden
    // agar demosi & pemulihan sesi terlihat di Diagnosis (sebelumnya
    // demosi lewat kemenangan tangga tidak punya catatan khusus — hanya
    // kegagalan per anak 'tangga-muat-gagal').
    onDemoted: (to) => Observability.instance.log(
      'tangga-demosi',
      'pemenang lengket turun ke anak ${to + 1} (${LoadLadder.rungLabel(to)}) — anak adaptif gugur saat muat; masa percobaan pulih akan mencoba lagi anak adaptif di dalam sesi ini',
    ),
    // Ronde 8099: anak 1 yang dicoba lagi / dituju pulih kini anak
    // proxy adaptif (rungAdaptiveProxy) — label diambil dari konstanta
    // anak utama, bukan anak adaptif URI.
    onProbe: (demotedRung, afterWins) => Observability.instance.log(
      'tangga-uji-pulih',
      'masa percobaan pulih: anak 1 (${LoadLadder.rungLabel(LoadLadder.rungAdaptiveProxy)}) dicoba lagi sesudah $afterWins muatan menang di anak ${demotedRung + 1} (${LoadLadder.rungLabel(demotedRung)})',
    ),
    onRecoveredToAdaptive: (from) => Observability.instance.log(
      'tangga-pulih',
      'pemenang lengket kembali ke anak 1 (${LoadLadder.rungLabel(LoadLadder.rungAdaptiveProxy)}) dari anak ${from + 1} (${LoadLadder.rungLabel(from)}) — jalur adaptif pulih di dalam sesi yang sama',
    ),
  );

  /// Kabel pemulihan DIRECT-1 (Tahap 3, dipasang bootstrap): dipanggil
  /// saat URL DIRECT sebuah trek ditolak edge — dari anak proxy tangga
  /// (sesudah coba-ulang jendelanya) dan dari jalur galat putar di bawah
  /// untuk anak URI (percobaan segar ≤2). Resolver menyegarkan sesi
  /// minter satu kali / mengecualikan trek dari laporan ini.
  void Function(Track track)? directRejectedHook;

  /// Ronde Bedah Sesi: cap kegagalan jaringan
  /// terbukti terakhir (penolakan DIRECT / anak tangga gugur).
  DateTime? _lastNetworkRejectAt;
  String? _lastNetworkRejectKey;

  /// Ronde Fase Tangga: jam upaya aktif,
  /// provenans cap senyap, cap waktu niat terakhir, dan sampel tik
  /// sebelumnya untuk mendeteksi kemajuan posisi/buffer pemain.
  final AttemptClock _attemptClock = AttemptClock();
  String? _silentCapKey;
  DateTime? _silentCapAt;
  DateTime? _lastIntentStampAt;
  int? _attemptTickLastPosMs;
  int? _attemptTickLastBufMs;

  /// Corong tunggal penyetel cap jaringan asli: membersihkan provenans
  /// cap senyap agar cap asli yang menyusul tidak ikut digugurkan bunyi.
  void _noteNetworkCap() {
    _lastNetworkRejectAt = DateTime.now();
    _lastNetworkRejectKey = engine.current?.key.toString();
    _silentCapKey = null;
    _silentCapAt = null;
  }

  /// Pembungkus tunggal situs panggil [directRejectedHook]: catat
  /// cap jaringan bila trek masih berjalan, lalu teruskan ke resolver.
  /// Penolakan dari konteks rentang-tengah/seek pasca-komit tidak menyetel
  /// cap jaringan maupun pengecualian 5 menit agar trek tidak meracuni diri.
  void _noteDirectRejected(Track track) {
    if (_isPostCommitMidStreamContext(track.key.toString())) return;
    if (track.key == engine.current?.key) _noteNetworkCap();
    directRejectedHook?.call(track);
  }

  /// Ronde Pemulihan: HANYA menyetel cap
  /// kegagalan jaringan pada saat sinyal penolakan terbukti di resolver;
  /// sengaja TIDAK memanggil [directRejectedHook] karena kail itu
  /// bersemantik "URL ditolak tepi saat dimuat" sedangkan resolver sudah
  /// mengetahui kegagalannya sendiri.
  void noteNetworkRejection() {
    _noteNetworkCap();
    _lastNetworkRejectKey = null;
  }

  /// Ronde Fase Tangga (8116, T3): menerbitkan cap sesi senyap bila upaya
  /// daring membisu melampaui ambang suspect tanpa satu pun penolakan
  /// yang kembali — keheningan total >6 dtk menjadi bukti jalur buntu.
  void _publishSilentCap() {
    if (_recovering || !_attemptClock.isActive) return;
    final cur = engine.current;
    if (cur == null ||
        cur.key.toString() != _attemptClock.key ||
        isOfflinePlayable(cur)) {
      return;
    }
    if (networkSuspect) return;
    final now = DateTime.now();
    final silence = _attemptClock.silence(now);
    if (silence == null || silence <= LoadingWatchdog.suspectThreshold) {
      return;
    }
    _lastNetworkRejectAt = DateTime.now();
    _lastNetworkRejectKey = _attemptClock.key;
    _silentCapKey = _attemptClock.key;
    _silentCapAt = _lastNetworkRejectAt;
    Observability.instance.log(
      'cap-umur-upaya',
      '"${cur.title}" senyap ${silence.inSeconds} dtk — cap sesi diterbitkan',
    );
  }

  /// Ronde Fase Tangga (8116, T3): bila upaya yang sempat menerbitkan cap
  /// senyap akhirnya berbunyi, gugurkan cap senyap itu agar sisa jendela
  /// 60 dtk tidak menghukum trek berikutnya.
  void _refuteSilentCapOnSound(Track cur, DateTime now) {
    if (!shouldRefuteSilentCapOnSound(
      lastNetworkRejectAt: _lastNetworkRejectAt,
      silentCapAt: _silentCapAt,
      silentCapKey: _silentCapKey,
      attemptKey: _attemptClock.key,
      currentKey: cur.key,
    )) {
      return;
    }
    _lastNetworkRejectAt = null;
    _lastNetworkRejectKey = null;
    _silentCapKey = null;
    _silentCapAt = null;
    final ageSec = _attemptClock.age(now)?.inSeconds ?? 0;
    Observability.instance.log(
      'cap-senyap-gugur',
      '"${cur.title}" berbunyi pada umur upaya $ageSec dtk — cap senyap digugurkan',
    );
  }

  /// Ronde Fase Tangga (8116, T5): gerbang potong pintu tangga — hanya
  /// memotong kelanjutan episode niat berjalan ketika vonis suspect segar
  /// lahir sesudah niat dan trek kepala belum berbunyi.
  bool _shouldCutLadderAtDoor(
    Track subject, {
    required bool honorDoor,
    String via = '?',
  }) {
    // Observabilitas insiden permanen (diputuskan RANCANG-PINTU,
    // 8117): keenam masukan pintu dinilai ke lokal (bacaan murni,
    // semantik persis seperti rantai return awal sebelumnya);
    // penolakan saat cap jaringan ADA dicatat satu baris
    // `pintu-ditolak` berisi seluruh masukan agar masukan yang
    // salah terlihat dari bukti.
    final capAt = _lastNetworkRejectAt;
    final intentAt = _lastIntentStampAt;
    final capIsSilent = capAt != null &&
        capAt == _silentCapAt &&
        _silentCapKey != null;
    final capIsOriginal = capAt != null && _silentCapKey == null;
    final subjectSuspect = capAt != null &&
        isNetworkSuspectAt(
          lastRejectAt: capAt,
          offlinePlayable: isOfflinePlayable(subject),
          now: DateTime.now(),
        );
    final doorSuspect = subjectSuspect &&
        (capIsOriginal ||
            (capIsSilent && _silentCapKey == subject.key.toString()));
    final capAfterIntent =
        capAt != null && intentAt != null && capAt.isAfter(intentAt);
    final isCurrent = subject.key == engine.current?.key;
    final subjectKey = subject.key.toString();
    final sounding = isDoorSubjectSounding(
      playing: _activePlayer.playing,
      processingState: _activePlayer.processingState,
      committedKey: _lastCommittedSourceKey,
      subjectKey: subjectKey,
    );
    final committedExempt = isDoorCutExemptForPreviouslyCommittedTrack(
      subjectKey: subjectKey,
      committedKey: _lastCommittedSourceKey,
      lastRejectKey: _lastNetworkRejectKey,
      anchorBuildFailed: _anchorBuildFailedKeys.contains(subjectKey),
    );
    final cut = honorDoor &&
        _playIntentActive &&
        doorSuspect &&
        capAfterIntent &&
        isCurrent &&
        !sounding &&
        !committedExempt;
    if (!cut && capAt != null) {
      final now = DateTime.now();
      Observability.instance.log(
        'pintu-ditolak',
        'via=$via honor=$honorDoor niat=$_playIntentActive '
            'suspect=$doorSuspect '
            'capJenis=${capIsSilent ? 'senyap' : 'asli'} '
            'capKunci=${capIsSilent ? _silentCapKey : '-'} '
            'rejectKunci=${_lastNetworkRejectKey ?? '-'} '
            'bebasTerkomit=$committedExempt '
            'capUmur=${now.difference(capAt).inSeconds}dtk '
            'capSesudahNiat=$capAfterIntent '
            'stempelNiat=${intentAt?.toIso8601String() ?? '-'} '
            'cap=${capAt.toIso8601String()} '
            'subjek=${subject.key} berjalan=${engine.current?.key} '
            'subjekBerjalan=$isCurrent '
            'pemainBunyi=${_activePlayer.playing} '
            'pemainState=${_activePlayer.processingState} '
            'terkomit=$_lastCommittedSourceKey '
            'terkomitSubjek=${_lastCommittedSourceKey == subjectKey} '
            'umurUpaya=${_attemptClock.age(now)?.inSeconds ?? -1}dtk '
            'senyapUpaya=${_attemptClock.silence(now)?.inSeconds ?? -1}dtk',
      );
    }
    return cut;
  }

  /// Ronde Bedah Sesi: jaringan dicurigai bila cap
  /// penolakan masih segar (≤60 dtk) dan trek berjalan tidak dapat
  /// diputar luring (bukan lokal maupun terunduh).
  bool get networkSuspect {
    final cur = engine.current;
    if (cur == null) return false;
    return isNetworkSuspectAt(
      lastRejectAt: _lastNetworkRejectAt,
      offlinePlayable: isOfflinePlayable(cur),
      now: DateTime.now(),
    );
  }

  /// Tenggat satu langkah pemulihan, dinilai saat langkah dimulai:
  /// ambang suspect (6 dtk) selama vonis jaringan dicurigai masih
  /// hidup, ambang umum (25 dtk) selain itu — nilai yang sama dengan
  /// yang dipakai pengawas loading untuk episode yang sama.
  Duration get _recoveryStepDeadline => networkSuspect
      ? LoadingWatchdog.suspectThreshold
      : LoadingWatchdog.loadingThreshold;

  int? _advanceRecoveryGeneration(int? expectedGen) {
    if (_stopped || (expectedGen != null && expectedGen != _playGen)) {
      return null;
    }
    final nextGen = ++_playGen;
    if (_recovering &&
        (expectedGen == null || _activeRecoveryGen == expectedGen)) {
      _activeRecoveryGen = nextGen;
    }
    return nextGen;
  }

  /// Langkah pemulihan yang ditinggalkan karena melewati tenggatnya
  /// dihitung sebagai kegagalan asli trek yang dicoba: generasi
  /// dinaikkan sekali agar sisa langkah yang terbengkalai gugur oleh
  /// pemeriksaan generasi yang sudah ada, lalu kegagalannya masuk
  /// lewat pintu pemulihan yang sama seperti galat pemutar.
  Future<void> _routeRecoveryStepTimeout(
    String attemptedKey, {
    int? expectedGen,
  }) async {
    final nextGen = _advanceRecoveryGeneration(expectedGen);
    if (nextGen == null) return;
    await _recoverFromPlayerError(
      _AttributedError(
        StateError('tenggat langkah pemulihan'),
        trackKey: attemptedKey,
        gen: nextGen,
      ),
    );
  }

  /// Kegagalan asli dari kemajuan milik pemulihan (bukan perintah
  /// pengguna): dihitung oleh pemulihan itu sendiri lewat pintu yang
  /// sama — generasi dinaikkan sekali agar sisa kemajuan yang gagal
  /// tidak bisa mendarat di atas penghitungan ini.
  Future<void> _routeRecoveryAdvanceFailure(
    Object error, {
    required String attemptedKey,
    int? expectedGen,
  }) async {
    final nextGen = _advanceRecoveryGeneration(expectedGen);
    if (nextGen == null) return;
    await _recoverFromPlayerError(
      _AttributedError(error, trackKey: attemptedKey, gen: nextGen),
    );
  }

  /// Bump generation when recovery itself timed out on a retry so the orphaned
  /// load cannot land later; returns null if already stopped or superseded.
  int? _supersedeTimedOutRecoveryAttempt(int expectedGen) =>
      _advanceRecoveryGeneration(expectedGen);

  void _resumeRecoveryPlayback() => _startPlaybackAsync(_player);

  /// Ronde Niat-Putar: muat trek berjalan
  /// sedang diperjuangkan mesin — niat putar hidup dan sumber trek
  /// berjalan belum terkomit (tangga/build masih membakar), walau
  /// pemain sendiri belum masuk loading/buffering. Dipakai umpan
  /// loading-watchdog dan slot status player_sheet: keduanya harus
  /// menganggap keadaan ini "sedang memuat", bukan diam.
  bool get loadInFlight =>
      _playIntentActive &&
      engine.current != null &&
      engine.current!.key.toString() != _lastCommittedSourceKey;

  /// Ronde Pemulihan: sesi menghendaki trek
  /// berbunyi, pemain diam, dan jaringan terbukti dicurigai — keadaan
  /// perjuangan yang harus dibicarakan slot status walau sumber sudah
  /// terkomit dan state terbitan idle.
  bool get loadSuspectStalled =>
      _playIntentActive &&
      !_activePlayer.playing &&
      engine.current != null &&
      networkSuspect;

  /// Tahap 3: resolver DIRECT terbukti pulih sesudah penolakan —
  /// kembalikan pemenang lengket tangga ke anak adaptif.
  void resetLadderToAdaptive() => _ladder.resetSticky();
  DateTime _trackStartedAt = DateTime.now();
  TrackKey? _trackStartedKey;
  Duration _lastPosition = Duration.zero;

  void _stampTrackStarted(TrackKey key) {
    _trackStartedAt = DateTime.now();
    _trackStartedKey = key;
  }

  bool _isStaleBuildGen(int? gen, int entryToken) =>
      _stopped || (gen != null && gen != _playGen) || entryToken != _playGen;

  bool _isStaleBuild(int? gen, int entryToken, Track? head) =>
      _isStaleBuildGen(gen, entryToken) ||
      (head != null && head.key != engine.current?.key);

  bool _shouldDropAttributedError(_AttributedError? attr) {
    if (attr == null) return false;
    if (attr.isDoorCut && attr.userCommand) return true;
    return isAttributedLoadSuperseded(
      producingKey: attr.trackKey,
      currentKey: engine.current?.key.toString(),
      errorGen: attr.gen,
      currentGen: _playGen,
    );
  }

  /// True when the committed current track dropped back to idle while play
  /// intent is active and no player load is in flight.
  bool _committedTrackDiedSilently(String key) {
    if (!_playIntentActive) return false;
    if (engine.current?.key.toString() != key) return false;
    final p = _activePlayer;
    if ((_playerLoadsInFlight[p] ?? 0) > 0) return false;
    return p.audioSource != null &&
        p.processingState == ProcessingState.idle;
  }

  void _emitPrepareFailureNotice(Object e, String what) {
    if (e is RegionUnavailableException) {
      notices.add(l10n.noticeRegionUnavailable);
    } else {
      notices.add(l10n.noticePrepareFail(what));
    }
  }

  void _reconcileFailedPlayCommand({required Track attempted}) {
    final p = _activePlayer;
    final activePlaying = p.playing &&
        p.processingState != ProcessingState.idle &&
        p.processingState != ProcessingState.completed;
    final sounding = _lastCommittedTrack;
    if (activePlaying && sounding != null && sounding.key != attempted.key) {
      mediaItem.add(_toMediaItem(sounding));
    }
    _playIntentActive = false;
    playbackState.add(_transformState(p.playbackEvent, p));
  }

  void _handleXfCommandFailure(
    Object e,
    StackTrace st, {
    required String what,
    required Track attempted,
    required int? gen,
  }) {
    if (isInterruptionError(e) ||
        e is _Superseded ||
        e is DirectSuperseded ||
        e is _SuspectDoorCut) {
      return;
    }
    if (gen != null && gen != _playGen) return;
    Observability.instance.log(
      'crossfade-putar-gagal',
      '$what: ${describeError(e, st)}',
    );
    _emitPrepareFailureNotice(e, what);
    _reconcileFailedPlayCommand(attempted: attempted);
  }

  /// Kelas galat senyap pada tangkapan kepala
  /// perintah — interupsi, supersesi, dan potongan pintu memang
  /// bukan kegagalan putar; kontrak perintah menanganinya tanpa
  /// penghitungan apa pun.
  bool _isSilentCommandFailure(Object e) =>
      isInterruptionError(e) ||
      e is _Superseded ||
      e is DirectSuperseded ||
      e is _SuspectDoorCut;

  /// Serah-terima kepala perintah. Galat
  /// kehabisan tangga dari sebuah perintah kepala (playTracks,
  /// radio, enqueue dari diam, jumpTo, sesi pulih) adalah SATU
  /// galat fisik yang sudah terbukti penuh — semua anak tangga
  /// dicoba dengan resolusi segar — jadi ia diubah menjadi
  /// episode ekonomi otonom lewat pintu pemulihan yang sama
  /// seperti kiriman pengawas: terhitung sekali atas trek kepala,
  /// pemulihan mengambil alih, sesi berlanjut secara koheren.
  /// [userCommand] SENGAJA false (bawaan): serah-terima adalah
  /// konversi hasil perintah menjadi episode otonom; menyetelnya
  /// true akan mengubah semantiknya kembali ke perintah (dan
  /// membuang kiriman potongan di penjaga pintu).
  void _handOffCommandHeadFailure(
    Object e, {
    required Track attempted,
    required int? gen,
  }) {
    unawaited(
      _onPlayerError(
        _AttributedError(
          e,
          trackKey: attempted.key.toString(),
          gen: gen,
          ladderExhausted: true,
        ),
      ),
    );
  }

  /// Perutean galat tangkapan kepala perintah
  /// crossfade — kelas senyap tetap ke kontrak perintah
  /// ([_handleXfCommandFailure], yang tidak berubah); galat kehabisan
  /// tangga diserahterimakan ke ekonomi pemulihan.
  void _routeXfCommandHeadFailure(
    Object e,
    StackTrace st, {
    required String what,
    required Track attempted,
    required int? gen,
  }) {
    if (_isSilentCommandFailure(e)) {
      _handleXfCommandFailure(
        e,
        st,
        what: what,
        attempted: attempted,
        gen: gen,
      );
      return;
    }
    _handOffCommandHeadFailure(e, attempted: attempted, gen: gen);
  }

  /// Penanda D-06: sumber trek berjalan SUDAH dibangun pada proses ini —
  /// membedakan "sesi dipulihkan dari penyimpanan" (sumber memang belum ada)
  /// dari keadaan xf sesaat; play() redundan di tengah putar tidak boleh
  /// membangun ulang trek dari posisi 0.
  bool _sourceBuiltThisProcess = false;

  /// D-06 (audit kepatuhan, L-16): posisi tersimpan sesi yang dipulihkan —
  /// diterapkan sebagai posisi awal saat sumber trek pulih pertama dibangun,
  /// lalu dibersihkan. Selama tertunda, emisi posisi nol dari pemutar yang
  /// belum bersumber TIDAK boleh menimpa _lastPosition (lihat listener).
  Duration? _pendingRestoreSeek;
  Timer? _saveTimer;
  Timer? _refillRetryTimer;
  Timer? _watchdogTimer;
  bool _refilling = false;
  bool _refillPending = false;
  bool _advancingFromCompleted = false;
  // Ronde 8092 (F3): target verifikasi lompatan yang dapat diganti +
  // timer tunggalnya (pengganti penjaga tunggal _advanceVerifyPending).
  final AdvanceVerifyTarget _verifyTarget = AdvanceVerifyTarget();
  Timer? _advanceVerifyTimer;
  TrackKey? _verifyFromTrackKey;
  TrackKey? _verifyToTrackKey;
  int? _verifyGen;
  Future<void> _chain = Future.value();
  int _gaplessBuildsInFlight = 0;
  int? _gaplessBuildGen;
  final Map<int, int> _gaplessBuildsByGen = {};

  int get _currentGenGaplessBuildsInFlight => _gaplessBuildsByGen[_playGen] ?? 0;
  bool _tailMutationPendingBuild = false;
  int _tailMutVersion = 0;
  bool _surgicalApplying = false;

  /// Ronde 8063 / B-05: penanda antrean target lompatan yang DIPERINTAH
  /// skipToNext agar rentetan skip cepat tidak menimpa penanda lebih awal.
  final SkipTargetMarks _skipTargets = SkipTargetMarks();

  /// B-22: jangkar skip gapless (target sinkron rentetan Next) dan
  /// penanda pengejar tunggal yang menyelaraskan pemain kepadanya.
  final GaplessSkipAnchor _glAnchor = GaplessSkipAnchor();
  bool _glChaseRunning = false;

  /// Token generasi perintah putar (cacat v4.4 — ketukan menumpuk): setiap
  /// perintah putar baru (playTracks/startRadio/jumpTo) menaikkan generasi.
  /// Pembangunan sumber dari generasi lama GUGUR di titik komit (sebelum
  /// setAudioSource & sebelum play) — ketukan cepat berakhir di ketukan
  /// terakhir tanpa antrean resolusi usang yang memutar lagu satu-satu.
  int _playGen = 0;

  /// Jalur putar "yang terbaru menang": perintah putar TIDAK mengantre di
  /// _serial (di sanalah ketukan menumpuk — tiap ketuk menunggu pembangunan
  /// sumber ketuk sebelumnya selesai penuh). Operasi antrean non-putar tetap
  /// di _serial. Galat dicatat, tidak dilempar ke pemanggil (kontrak lama).
  Future<void> _runPlay(Future<void> Function() op) async {
    try {
      await op();
    } catch (e, st) {
      if (isInterruptionError(e)) return;
      Observability.instance.log('perintah-putar-gagal', describeError(e, st));
    }
  }

  // ---------- kait F2 (dipasang bootstrap; semua opsional & gagal-aman) ----------
  /// Dipanggil saat satu trek selesai didengar (selesai alami / dilewati /
  /// diganti) beserta milidetik yang benar-benar didengar — bahan scrobble.
  void Function(Track track, int listenedMs, bool completed)? onListenFinished;

  /// Gerbang Mode Samaran (Ruang Kendali Selera, Ronde 8074): bila
  /// pemeriksa ini mengembalikan true, trek yang selesai TIDAK dicatat
  /// ke playback_events dan TIDAK di-scrobble — sesi samaran tidak
  /// meninggalkan jejak selera apa pun. Disambungkan dari TasteService
  /// lewat app.dart; null = samaran mati (perilaku lama persis).
  bool Function()? samaranCheck;

  /// Keadaan Samaran saat ini menurut [samaranCheck].
  bool get samaranOn => samaranCheck?.call() ?? false;

  /// Dipanggil saat trek BARU mulai (berdasarkan emisi mediaItem; dedupe per kunci).
  /// Kait trek-baru-mulai (F2): DAFTAR listener — bootstrap (ListenBrainz)
  /// & app (pengumuman berkendara) sama-sama menempel tanpa saling menimpa.
  final List<void Function(Track track)> trackStartedListeners = [];

  /// Pengaya sampul: kembalikan URL sampul cadangan untuk trek yang sampul
  /// utamanya kosong, atau null. Hasilnya ditempel lewat refreshCurrentArtwork.
  Future<String?> Function(Track track)? artworkEnricher;

  /// Tempel sampul pengayaan ke trek di mana pun ia muncul di antrean + DB,
  /// dan segarkan mediaItem bila ia yang sedang berjalan.
  Future<void> refreshCurrentArtwork(Track t, String url) async {
    if (!engine.noteArtwork(t.key, url)) return;
    final cur = engine.current;
    if (cur != null && cur.key == t.key) mediaItem.add(_toMediaItem(cur));
    unawaited(db.cacheTracks([t.copyWith(artworkUrl: url)]));
    _emitQueue();
  }

  /// Tempel hasil penyembuhan metadata (artis/sampul) ke trek di mana pun ia
  /// muncul di antrean + DB, dan segarkan mediaItem bila ia yang berjalan —
  /// pasangan umum dari [refreshCurrentArtwork] untuk lapisan penyembuhan.
  Future<void> refreshTrackMetadata(Track healed) async {
    if (!engine.noteMetadata(healed)) return;
    final cur = engine.current;
    if (cur != null && cur.key == healed.key) {
      mediaItem.add(_toMediaItem(cur));
    }
    unawaited(db.cacheTracks([healed]));
    _emitQueue();
  }

  /// Pemberitahuan jujur ke UI (snackbar): lagu dilewati, sumber terdegradasi, dsb.
  final StreamController<String> notices = StreamController<String>.broadcast();

  /// Berdenyut setiap antrean berubah (versi engine) untuk UI.
  final StreamController<QueueEngine> queueChanges =
      StreamController<QueueEngine>.broadcast();
  Stream<QueueEngine> get queueStream => queueChanges.stream;

  /// Berdenyut setiap identitas format sebuah trek TERKOMIT/berubah
  /// (Ronde 8096; titik komit diperbaiki 8097): penanda kualitas
  /// Player membaca ulang [currentFormatLabel] pada denyut ini —
  /// komit yang tiba sesudah trek mulai berbunyi (sajian anak
  /// proxy, peralihan fallback-nya) tetap sampai.
  final StreamController<TrackKey> _formatChanges =
      StreamController<TrackKey>.broadcast();
  Stream<TrackKey> get formatChanges => _formatChanges.stream;

  // Akses baca untuk UI (player tetap privat — L-01). Aliran digabung dari
  // kedua pemain: hanya pemain AKTIF yang diteruskan — saat crossfade
  // bertukar pemain, posisi/durasi/state mengikuti tanpa putus.
  final StreamController<Duration> _positionMerged =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationMerged =
      StreamController<Duration?>.broadcast();
  final StreamController<PlayerState> _playerStateMerged =
      StreamController<PlayerState>.broadcast();
  Stream<Duration> get positionStream => _positionMerged.stream;
  Stream<Duration?> get durationStream => _durationMerged.stream;
  Stream<PlayerState> get playerStateStream => _playerStateMerged.stream;
  bool get isPlaying => _activePlayer.playing;
  Duration get position => _activePlayer.position;

  /// Menyisipkan kembali trek (untuk Urungkan penghapusan antrean, Phase 2 F-03).
  Future<void> insertInQueue(String section, int index, Track t) {
    return _serial(() async {
      if (section == 'manual')
        engine.manual.insert(index.clamp(0, engine.manual.length), t);
      if (section == 'continuation')
        engine.continuation.insert(
          index.clamp(0, engine.continuation.length),
          t,
        );
      if (section == 'autoplay')
        engine.autoplay.insert(index.clamp(0, engine.autoplay.length), t);
      _tailMutVersion++;
      await _syncTailAfterMutation('urungkan hapus antrean', growTailBy: 1);
      _emitQueue();
    });
  }

  ClaiAudioHandler({
    required this.db,
    required this.provider,
    required this.similaritySource,
  }) {
    _initialized = _init().catchError((Object error, StackTrace stackTrace) {
      Observability.instance.log(
        'audio-handler-init-failed',
        '$error\n$stackTrace',
      );
    });
  }

  Future<T> _serial<T>(Future<T> Function() op) {
    final run = _chain.then((_) => op());
    _chain = run.then((_) {}, onError: (_) {});
    return run;
  }

  void _emitQueue() {
    queue.add(_mediaQueue());
    queueChanges.add(engine);
    _scheduleSave();
  }

  List<MediaItem> _mediaQueue() => engine.fullQueue.map(_toMediaItem).toList();

  MediaItem _toMediaItem(Track t) => MediaItem(
    id: '${t.providerId}|${t.id}',
    // Lapisan tampil sistem (mini player, Player, notifikasi media,
    // layar kunci) memakai teks bersih yang sama dengan baris lagu:
    // judul tanpa awalan kurung unggahan, artis tanpa metadata
    // tontonan (butir 3 poles, diperluas ke permukaan MediaItem
    // sesudah temuan emulator: mini player menampilkan
    // "… • 625M plays" mentah). Data trek tidak berubah.
    title: cleanDisplayTitle(t.title),
    artist: cleanDisplayArtist(t.artistNames),
    album: t.albumTitle,
    duration: t.duration,
    // v4.4: artUri sistem (notifikasi/layar kunci) cukup varian 544 —
    // permukaan tampil menulis ulang ukurannya sendiri dari URL ini.
    artUri: t.artworkUrl == null
        ? null
        : Uri.tryParse(artworkUrlForSize(t.artworkUrl, 544) ?? t.artworkUrl!),
    extras: {'providerId': t.providerId},
  );

  /// Terapkan setelan perilaku fokus (PRD 5.13) secara utuh: bendera
  /// kebijakan handler + konfigurasi sesi. Konfigurasi sesi menentukan
  /// apakah framework mengirim peristiwa CAN_DUCK sama sekali (lihat
  /// [willPauseWhenDuckedForFocusBehavior]). Permintaan fokus natif
  /// tersimpan selama dipegang: bila tidak ada yang berbunyi, fokus
  /// dilepas agar permintaan berikutnya dibangun dengan bendera baru;
  /// bila sedang berbunyi, bendera baru berlaku mulai pembangunan
  /// permintaan fokus berikutnya. Dipakai jalur Pengaturan; saat boot,
  /// [_init] membaca pref yang sama dan bootstrap menetapkan bidangnya.
  Future<void> applyFocusBehavior({required bool lowersVolume}) async {
    duckLowersVolume = lowersVolume;
    final session = await AudioSession.instance;
    await session.configure(
      AudioSessionConfiguration.music().copyWith(
        androidWillPauseWhenDucked: !lowersVolume,
      ),
    );
    if (!_player.playing && !_playerB.playing) {
      await session.setActive(false);
    }
  }

  Future<void> _init() async {
    final session = await AudioSession.instance;
    // Regresi interupsi (build 2012): konfigurasi sesi WAJIB menyatakan
    // willPauseWhenDucked mengikuti setelan perilaku fokus — tanpa
    // bendera itu framework tidak pernah mengirim peristiwa CAN_DUCK
    // (lihat willPauseWhenDuckedForFocusBehavior). AudioSessionConfiguration
    // .music() tidak memasangnya (null), jadi dipasang eksplisit di sini.
    final focusBehavior =
        await db.prefOrNull<String>('playback.focusBehavior');
    await session.configure(
      AudioSessionConfiguration.music().copyWith(
        androidWillPauseWhenDucked: willPauseWhenDuckedForFocusBehavior(
          focusBehavior,
        ),
      ),
    );
    session.interruptionEventStream.listen((e) {
      // Instrumentasi regresi interupsi (ronde 2012): SETIAP peristiwa yang
      // SAMPAI ke pendengar tercatat — ketiadaan entri ini saat fokus direbut
      // adalah bukti peristiwa tidak terkirim, bukan logika yang salah.
      Observability.instance.log(
        'interupsi',
        'begin=${e.begin} tipe=${e.type.name} '
            'setelan=${duckLowersVolume ? 'duck' : 'jeda'} '
            'playing=${_activePlayer.playing}',
      );
      if (e.begin) {
        switch (e.type) {
          case AudioInterruptionType.duck:
            // D-33: perilaku fokus adalah SETELAN (PRD 5.13) — 'pause'
            // memperlakukan duck persis seperti interupsi tipe jeda
            // (hak lanjut otomatis lahir hanya bila sedang berbunyi).
            if (!duckLowersVolume) {
              if (_activePlayer.playing) {
                _resumeAfterInterruption = true;
                _interruptionPausedAt = DateTime.now();
                unawaited(_pauseFromSystem());
              }
              break;
            }
            _duckRampTimer?.cancel();
            _masterVolume = 0.35;
            if (!_xfRamping) _applyVolume();
            break;
          case AudioInterruptionType.pause:
          case AudioInterruptionType.unknown:
            // Hak lanjut-otomatis HANYA lahir di sini: interupsi menjeda
            // putaran yang sedang berbunyi. Sudah jeda sebelumnya (manual
            // atau apa pun) → tidak ada hak, dan pelepasan fokus nanti
            // tidak boleh menghidupkan putar (cacat laporan riyan
            // 2026-10-24: jeda manual lalu buka/tutup aplikasi lain
            // membuat Clai berbunyi lagi).
            if (_activePlayer.playing) {
              _resumeAfterInterruption = true;
              _interruptionPausedAt = DateTime.now();
              unawaited(_pauseFromSystem());
            }
            break;
        }
      } else {
        switch (e.type) {
          case AudioInterruptionType.duck:
            if (!duckLowersVolume) {
              // Pasangan cabang 'pause' di bawah: konsumsi hak lanjut.
              final granted = _resumeAfterInterruption;
              final pausedAt = _interruptionPausedAt;
              _resumeAfterInterruption = false;
              _interruptionPausedAt = null;
              if (mayAutoResume(
                granted: granted,
                settingEnabled: autoResume,
                pausedAt: pausedAt,
                now: DateTime.now(),
              )) {
                unawaited(play());
              }
              break;
            }
            // D-33: pelepasan duck TIDAK lagi seketika — USER-FLOW §2.2
            // mewajibkan rampa ≥300 ms dari volume duck ke penuh.
            _rampMasterVolume(to: 1.0);
            break;
          case AudioInterruptionType.pause:
            // Konsumsi hak (satu kali pakai). Jeda manual yang terjadi
            // sesudah interupsi mulai sudah menghapus hak di pause().
            final granted = _resumeAfterInterruption;
            final pausedAt = _interruptionPausedAt;
            _resumeAfterInterruption = false;
            _interruptionPausedAt = null;
            if (mayAutoResume(
              granted: granted,
              settingEnabled: autoResume,
              pausedAt: pausedAt,
              now: DateTime.now(),
            )) {
              unawaited(play());
            }
            break;
          case AudioInterruptionType.unknown:
            break;
        }
      }
    });
    session.becomingNoisyEventStream.listen((_) {
      Observability.instance.log(
        'interupsi-noisy',
        'playing=${_activePlayer.playing}',
      );
      if (_activePlayer.playing) unawaited(_pauseFromSystem());
    });

    // Penjaga kesehatan Visualizer (Ronde 8050): rantai ukur yang
    // mati diam-diam di perangkat ditegaskan ulang dari sini.
    _startVisWatchdog();

    // F2 Batch 2: sesi audio baru (pemain mulai berbunyi) → terapkan EQ
    // tersimpan + mulai Visualizer bila ada konsumennya (gerbang tiga
    // konsumen: normalisasi / napas / perekam waveform — Sisipan G-1).
    // Ronde Kresek: sesi dilacak per pemain (SessionFxTracker). Bila id
    // BERGANTI, efek sesi lama WAJIB dilepas sebelum yang baru diterapkan —
    // sebelumnya Equalizer per sesi tidak pernah release() sehingga setiap
    // pergantian sesi meninggalkan instance yatim di sesi mati, dan
    // Visualizer lama tetap menempel. Kemunculan pertama + setiap
    // pergantian dicatat ke Log insiden bersama jumlah instance efek native
    // dan keadaan normalisasi/EQ, supaya perangkat nyata menghasilkan bukti
    // pembeda laju putaran sesi (di emulator id terbukti stabil lintas
    // ganti lagu; hanya berputar saat pemain dibuat ulang penuh).
    var fxSlot = 0;
    for (final p in [_player, _playerB]) {
      final slot = fxSlot++;
      p.androidAudioSessionIdStream.listen((id) async {
        if (id == null) return;
        _sessionAppearances.add(id);
        final decision = _fxTracker.onAppear(slot, id);
        final prev = decision.releasePrevious;
        Map<String, Object?>? countsBefore;
        if (prev != null) {
          countsBefore = await _fx.fxCounts();
          await _fx.eqRelease(prev);
          await _fx.visStop(prev);
        }
        await _applyEqToSession(id);
        // Visualizer lewat sinkronisasi terserialisasi yang sama
        // dengan jalur gerbang (Ronde 8050) — sesi baru otomatis
        // masuk cakupan keadaan terakhir; tidak ada lagi jalur mulai
        // terpisah yang bisa balapan meninggalkan sesi tanpa
        // Visualizer atau sebaliknya.
        await _syncVisualizer();
        if (decision.isFirst || prev != null) {
          final countsAfter = await _fx.fxCounts();
          final eqOn = await db.prefOrNull<bool>('audiofx.enabled') ?? false;
          final fxState =
              'normalisasi=${normalizationOn ? 'nyala' : 'mati'} '
              'napasVis=${breathVisWanted ? 'nyala' : 'mati'} '
              'gelombangVis=${waveformVisWanted ? 'nyala' : 'mati'} '
              'eq=${eqOn ? 'nyala' : 'mati'} fx=$countsAfter';
          if (prev != null) {
            Observability.instance.log(
              'sesi-audio-berganti',
              'pemain $slot: $prev -> $id; fxSebelum=$countsBefore; $fxState',
            );
          } else {
            Observability.instance.log(
              'sesi-audio-muncul',
              'pemain $slot: sesi $id; $fxState',
            );
          }
        }
      });
    }

    // Kait F2 di atas emisi mediaItem: trek-baru-mulai (dedupe per kunci —
    // emisi ulang mediaItem yang sama, mis. tempel durasi/sampul, tidak
    // memicu ulang) + pemicu pengayaan sampul bila trek berjalan tak bersampul.
    TrackKey? lastStartedKey;
    final enrichingKeys = <TrackKey>{};
    mediaItem.listen((item) {
      if (item == null) return;
      final parts = item.id.split('|');
      if (parts.length != 2) return;
      final key = TrackKey(parts[0], parts[1]);
      final enricher = artworkEnricher;
      if (enricher != null &&
          item.artUri == null &&
          !enrichingKeys.contains(key)) {
        final t = engine.current;
        if (t != null && t.key == key && t.artworkUrl == null) {
          enrichingKeys.add(key);
          unawaited(
            enricher(t)
                .then((url) {
                  if (url != null) return refreshCurrentArtwork(t, url);
                })
                .catchError((Object _) {})
                .whenComplete(() => enrichingKeys.remove(key)),
          );
        }
      }
      if (key == lastStartedKey) return;
      lastStartedKey = key;
      final t = engine.current;
      if (t != null && t.key == key) {
        for (final l in List.of(trackStartedListeners)) {
          try {
            l(t);
          } catch (_) {
            /* kait luar tidak menjatuhkan pemutar */
          }
        }
      }
    });

    // Kedua pemain didengar; hanya pemain AKTIF yang menggerakkan state
    // (pemain diam crossfade tidak boleh menggeser UI/state antrean).
    for (final p in [_player, _playerB]) {
      p.playbackEventStream.listen(
        (event) {
          if (p != _activePlayer) return;
          _lastPlaybackEvent = event;
          playbackState.add(_transformState(event, p));
          final idx = event.currentIndex;
          // Jalur gapless: indeks sumber gabungan menggerakkan engine.
          // Jalur crossfade: tidak ada sumber gabungan — indeks diabaikan.
          if (idx != null && !_xfMode) _onIndexChanged(idx);
          if (!_xfMode &&
              event.processingState == ProcessingState.ready &&
              (_playerLoadsInFlight[p] ?? 0) == 0 &&
              _currentGenGaplessBuildsInFlight == 0) {
            final curKey = engine.current?.key.toString();
            if (curKey != null && curKey == _lastCommittedSourceKey) {
              _maybeApplyPendingLoadSeek(p, curKey);
            }
          }
          // v4.4.2 (cacat-2): akhir trek ALAMI adalah peristiwa pemicu tersendiri.
          // Sebelumnya tidak ada kait di sini sama sekali — isi ulang hanya
          // terpicu oleh perintah putar / perubahan indeks / sakelar, sehingga
          // trek tunggal yang berakhir sebelum sambungan mendarat berhenti total
          // dan hanya Next manual atau siklus sakelar yang menghidupkannya lagi.
          if (event.processingState == ProcessingState.completed) {
            final completedKey = engine.current?.key.toString();
            if (completedKey != null) {
              _confirmHealthyPlaybackForKey(completedKey);
              _midStreamRebuildBudget.remove(completedKey);
            }
            _completedAt = DateTime.now();
            if (_xfMode) {
              unawaited(_xfAdvanceAfterEnd());
            } else {
              unawaited(_onPlaybackCompleted());
            }
          }
          // : bila ExoPlayer jatuh senyap ke idle dengan sumber masih
          // terpasang TEPAT sesudah ResolvingAudioSource menolak rentang tengah
          // (reqStart > 0), langsung picu pemulihan rentang-tengah tanpa
          // menunggu 10 dtk pengawas sesi-zombi.
          if (event.processingState == ProcessingState.idle &&
              !_stopped &&
              _playIntentActive &&
              _lastPauseCause == PauseCause.none &&
              (_playerLoadsInFlight[p] ?? 0) == 0 &&
              _currentGenGaplessBuildsInFlight == 0 &&
              !(_xfMode && _xfInstallBusy) &&
              !_recoveryOrPendingOwnsCurrentGen &&
              p.audioSource != null) {
            final cur = engine.current;
            final curKey = cur?.key.toString();
            if (cur != null &&
                curKey != null &&
                _isPostCommitMidStreamContext(curKey)) {
              final wf = _lastProxyWindowFailure[cur.key];
              if (wf != null &&
                  wf.reqStart > 0 &&
                  DateTime.now().difference(wf.at) <=
                      const Duration(seconds: 8)) {
                unawaited(
                  _onPlayerError(
                    _AttributedError(
                      StateError(
                        'aliran "${cur.title}" ditolak pada rentang tengah '
                        '(HTTP ${wf.statusCode ?? 0}, start=${wf.reqStart})',
                      ),
                      trackKey: curKey,
                      gen: _playGen,
                    ),
                  ),
                );
              }
            }
          }
        },
        onError: (Object e) => _dispatchPlayerStreamError(p, e),
      );

      // Post-load ExoPlayer errors surface on both errorStream and
      // playbackEventStream.onError; funnel both through
      // _dispatchPlayerStreamError which drops load-phase noise.
      p.errorStream.listen((e) => _dispatchPlayerStreamError(p, e));

      p.positionStream.listen((pos) {
        if (p != _activePlayer) return;
        // B-01: sampel ketuk→bunyi — posisi pertama yang bergerak sesudah
        // niat putar pengguna menutup sampel perintah itu.
        final intent = _playIntentAt;
        if (intent != null && pos > Duration.zero) {
          _playIntentAt = null;
          GateMetrics.instance.recordTapToSound(
            DateTime.now().difference(intent),
          );
        }
        if (p.audioSource != null) _sourceBuiltThisProcess = true;
        final curTrack = engine.current;
        final curKey = curTrack?.key.toString();
        if (p.playing &&
            p.processingState == ProcessingState.ready &&
            p.audioSource != null &&
            (_playerLoadsInFlight[p] ?? 0) == 0 &&
            _currentGenGaplessBuildsInFlight == 0 &&
            !(_xfMode && _xfInstallBusy) &&
            curKey != null &&
            curKey == _lastCommittedSourceKey &&
            pos - _healthyBaselinePos >= const Duration(seconds: 5)) {
          _confirmHealthyPlaybackForKey(curKey);
        }
        if (_attemptClock.isActive &&
            p.playing &&
            p.processingState == ProcessingState.ready &&
            p.audioSource != null &&
            (_playerLoadsInFlight[p] ?? 0) == 0 &&
            _currentGenGaplessBuildsInFlight == 0 &&
            !(_xfMode && _xfInstallBusy) &&
            curTrack != null &&
            curKey == _attemptClock.key &&
            curKey == _lastCommittedSourceKey &&
            pos.inMilliseconds != _attemptClock.pinnedPositionMs) {
          _refuteSilentCapOnSound(curTrack, DateTime.now());
          _attemptClock.stop();
        }
        // Do not let stale position ticks overwrite a pending build's reset position.
        if ((_pendingRestoreSeek == null || p.audioSource != null) &&
            _currentGenGaplessBuildsInFlight == 0 &&
            curKey != null &&
            curKey == _lastCommittedSourceKey) {
          final isIdlePostCommit = p.processingState == ProcessingState.idle;
          final suppressedIdleDrop = isIdlePostCommit &&
              _soundedCommittedKey == curKey &&
              _lastSoundedPosition > pos;
          if (!suppressedIdleDrop) {
            _lastPosition = pos;
            _lastPositionFromPostCommitIdle = isIdlePostCommit;
          }
          _recordSoundedSampleIfEligible(p, pos, curKey);
        }
        _positionMerged.add(pos);
        _maybePullDuration(pos);
        _maybeSleepSongEndFade(pos);
      });

      p.durationStream.listen((d) {
        if (p != _activePlayer) return;
        _durationMerged.add(d);
        _onPlayerDuration(d);
      });

      p.playerStateStream.listen((st) {
        if (p != _activePlayer) return;
        _playerStateMerged.add(st);
      });
    }

    // Ronde Bedah Sesi: pencatat 'status-pemain' kini
    // mendengar stream playbackState TERBITAN handler sendiri —
    // sumber yang sama dengan yang dikonsumsi media-session — bukan
    // playerStateStream per-pemain yang tersaring pemain-aktif-saat-
    // emisi (flip pemain masuk pra-flip terbuang permanen di pola
    // lama). Satu garis keturunan: catat saat playing berubah, isi
    // playing + proses + kunci trek berjalan.
    playbackState.listen((st) {
      if (st.playing != _lastPlayingLogged) {
        _lastPlayingLogged = st.playing;
        Observability.instance.log(
          'status-pemain',
          'playing=${st.playing} proses=${st.processingState.name} '
              'kunci=${engine.current?.key.toString() ?? '-'}',
        );
      }
    });

    // D-34: simpan berkala L-16 adalah 5 detik (Blueprint), pengawas macet,
    // koherensi, detektor ulang, dan isi ulang dimulai via _ensureRuntimeTimers.
    _ensureRuntimeTimers();
    await _restoreSession();
  }

  /// Hidupkan ulang seluruh timer pengawas/simpan jika mati oleh stop()
  /// atau belum dibangun (aman dipanggil berulang dari _init & _notePlayIntent).
  void _ensureRuntimeTimers() {
    if (_stopped) return;
    if (_visWatchdogTimer == null || !_visWatchdogTimer!.isActive) {
      _startVisWatchdog();
    }
    if (_saveTimer == null || !_saveTimer!.isActive) {
      _saveTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _scheduleSave(immediate: true),
      );
    }
    if (_repeatTimer == null || !_repeatTimer!.isActive) {
      _repeatTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _repeatTick(),
      );
    }
    if (_stallTimer == null || !_stallTimer!.isActive) {
      _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final p = _activePlayer;
        final stallSuspended =
            _recoveryOrPendingOwnsCurrentGen ||
            (_xfMode && (_xfInstallBusy || _xfRamping)) ||
            _currentGenGaplessBuildsInFlight > 0 ||
            p.audioSource == null;
        if (stallSuspended) _stallWatchdog.reset();
        final stalled = stallSuspended
            ? false
            : _stallWatchdog.feed(
                playing: p.playing,
                ready: p.processingState == ProcessingState.ready,
                positionMs: p.position.inMilliseconds,
                now: DateTime.now(),
              );
        if (stalled) {
          final cur = engine.current;
          Observability.instance.log(
            'stall-watchdog',
            '"${cur?.title}" posisi macet >4 dtk pada ${p.position.inMilliseconds} ms — pemulihan L-10',
          );
          unawaited(
            _onPlayerError(
              _AttributedError(
                StateError('posisi macet (watchdog)'),
                trackKey: cur?.key.toString(),
                gen: _playGen,
              ),
            ),
          );
        }
        final fault = _coherence.feed(
          intentPlaying: p.playing,
          hasSource: p.audioSource != null,
          processingIdle: p.processingState == ProcessingState.idle,
          positionMs: p.position.inMilliseconds,
          now: DateTime.now(),
          recoveryInProgress: _recoveryOrPendingOwnsCurrentGen,
          xfBusy: _xfRamping || _xfInstallBusy,
          otherPlayerSounding: _idlePlayer.playing,
          playIntentActive:
              _playIntentActive && _lastPauseCause == PauseCause.none,
          processingLoadingOrBuffering:
              p.processingState == ProcessingState.loading ||
              p.processingState == ProcessingState.buffering,
          loadInFlight: loadInFlight,
          trackKey: engine.current?.key.toString(),
        );
        if (fault == CoherenceFault.sourcelessIntent) {
          Observability.instance.log(
            'sesi-zombi',
            'niat putar tanpa sumber >4 dtk (trek berjalan: ${engine.current?.title ?? 'null'}) — niat dimatikan agar sesi media kembali koheren',
          );
          unawaited(p.stop());
        } else if (fault == CoherenceFault.frozenPaused) {
          final frozenCur = engine.current;
          if (frozenCur == null ||
              !_routeCutCurrentWatchdogAttribution(frozenCur)) {
            Observability.instance.log(
              'pemain-beku',
              '"${frozenCur?.title}" tidak berbunyi >15 dtk tanpa niat jeda (posisi ${p.position.inMilliseconds} ms) — pemulihan L-10',
            );
            unawaited(
              _onPlayerError(
                _AttributedError(
                  StateError('pemain beku tanpa niat jeda (pengawas beku-jeda)'),
                  trackKey: frozenCur?.key.toString(),
                  gen: _playGen,
                ),
              ),
            );
          }
        } else if (fault == CoherenceFault.stuckIdle) {
          final stuckCur = engine.current;
          if (stuckCur == null ||
              !_routeCutCurrentWatchdogAttribution(stuckCur)) {
            Observability.instance.log(
              'sesi-zombi',
              'proses idle macet >10 dtk dengan sumber terpasang ("${stuckCur?.title}") — pemulihan L-10',
            );
            unawaited(
              _onPlayerError(
                _AttributedError(
                  StateError('proses idle macet (pengawas koherensi sesi)'),
                  trackKey: stuckCur?.key.toString(),
                  gen: _playGen,
                ),
              ),
            );
          }
        }
        final attemptNow = DateTime.now();
        final posMs = p.position.inMilliseconds;
        final bufMs = p.bufferedPosition.inMilliseconds;
        final pairChanged =
            _attemptTickLastPosMs != null &&
            (posMs != _attemptTickLastPosMs || bufMs != _attemptTickLastBufMs);
        _attemptTickLastPosMs = posMs;
        _attemptTickLastBufMs = bufMs;
        if (pairChanged) {
          _attemptClock.event(attemptNow);
        }
        final attemptCur = engine.current;
        var soundedStop = false;
        if (_attemptClock.isActive) {
          if (attemptCur == null ||
              attemptCur.key.toString() != _attemptClock.key) {
            _attemptClock.stop();
          } else if (!_playIntentActive && !p.playing) {
            _attemptClock.stop();
          } else if (p.playing && posMs != _attemptClock.pinnedPositionMs) {
            _refuteSilentCapOnSound(attemptCur, attemptNow);
            _attemptClock.stop();
            soundedStop = true;
          } else if (p.processingState == ProcessingState.idle &&
              p.audioSource != null &&
              attemptCur.key.toString() == _lastCommittedSourceKey &&
              (_playerLoadsInFlight[p] ?? 0) == 0 &&
              _currentGenGaplessBuildsInFlight == 0 &&
              !(_xfMode && _xfInstallBusy)) {
            _attemptClock.stop();
          }
        }
        if (!soundedStop &&
            !_recoveryOwnsCurrentGen &&
            !_attemptClock.isActive &&
            loadInFlight &&
            _playIntentActive &&
            attemptCur != null) {
          _attemptClock.start(
            attemptCur.key.toString(),
            attemptNow,
            positionMs: posMs,
            bufferedPositionMs: bufMs,
          );
        }
        _publishSilentCap();
        final usePinnedFeed =
            _attemptClock.isActive &&
            !(p.playing && p.processingState == ProcessingState.ready);
        final feedPosMs =
            usePinnedFeed ? _attemptClock.pinnedPositionMs : posMs;
        final feedBufMs =
            usePinnedFeed ? _attemptClock.pinnedBufferedMs : bufMs;
        if (_recoveryOwnsCurrentGen) _loadingWatchdog.reset();
        final seekBufferingStall = attemptCur != null &&
            _hasRecentUserSeek(attemptCur.key.toString()) &&
            (p.processingState == ProcessingState.buffering ||
                p.processingState == ProcessingState.loading);
        final loadingStage = _recoveryOwnsCurrentGen
            ? LoadingStage.none
            : _loadingWatchdog.feed(
                intentToPlay: p.playing || _playIntentActive,
                loadingOrBuffering:
                    p.processingState == ProcessingState.loading ||
                    p.processingState == ProcessingState.buffering ||
                    loadInFlight,
                positionMs: feedPosMs,
                bufferedPositionMs: feedBufMs,
                now: attemptNow,
                networkSuspect: networkSuspect || seekBufferingStall,
              );
        final fireCur = engine.current;
        if (loadingStage != LoadingStage.none &&
            fireCur != null &&
            _routeCutCurrentWatchdogAttribution(fireCur)) {
          _loadingWatchdog.reset();
        } else if (loadingStage == LoadingStage.fire) {
          final cur = engine.current;
          final stuck = _loadingWatchdog.stuckDuration(DateTime.now());
          Observability.instance.log(
            'loading-abadi',
            '"${cur?.title}" proses=${p.processingState.name} posisi=${p.position.inMilliseconds} ms macet ${stuck?.inSeconds ?? LoadingWatchdog.loadingThreshold.inSeconds} dtk — pemulihan L-10',
          );
          unawaited(
            _onPlayerError(
              _AttributedError(
                StateError('loading abadi (watchdog loading)'),
                trackKey: cur?.key.toString(),
                gen: _playGen,
              ),
            ),
          );
        } else if (loadingStage == LoadingStage.escalated) {
          final cur = engine.current;
          Observability.instance.log(
            'loading-abadi-eskalasi',
            '"${cur?.title}" proses=${p.processingState.name} posisi=${p.position.inMilliseconds} ms tetap tanpa kemajuan sesudah tembakan loading-abadi — paksa maju ke trek berikutnya',
          );
          unawaited(_forceAdvanceAfterLoadingEscalation());
        }
        if (!_xfMode && p.playing) {
          if (!networkSuspect && !_recoveryOrPendingOwnsCurrentGen) {
            final head = _xfHead;
            final cur = engine.current;
            final dur = cur?.duration ?? p.duration;
            if (head != null &&
                head.providerId != 'local' &&
                dur != null &&
                dur > Duration.zero &&
                _gaplessPrewarmInFlightKey == null) {
              final remainingMs =
                  dur.inMilliseconds - p.position.inMilliseconds;
              final now = DateTime.now();
              if (gaplessPrewarmDue(
                retryCount: _gaplessPrewarmRetryCount,
                msSinceLastAttempt: _gaplessPrewarmLastAttemptAt == null
                    ? null
                    : now
                        .difference(_gaplessPrewarmLastAttemptAt!)
                        .inMilliseconds,
                msSinceLastSuccess:
                    _gaplessPrewarmLastSuccessKey == head.key &&
                            _gaplessPrewarmLastSuccessAt != null
                        ? now
                            .difference(_gaplessPrewarmLastSuccessAt!)
                            .inMilliseconds
                        : null,
                remainingMs: remainingMs,
              )) {
                if (_gaplessPrewarmFailedKey != null &&
                    _gaplessPrewarmFailedKey != head.key) {
                  _gaplessPrewarmRetryCount = 0;
                  _gaplessPrewarmFailedKey = null;
                }
                unawaited(_gaplessPrewarm(head));
              }
            }
          }
        }
      });
    }
    // Pengawas isi ulang (v4.4.2): pemicu berbasis peristiwa bisa terlewat
    // dalam interleaving async yang jarang (terbukti di emulator: sesi radio
    // berjalan menit-menit tanpa satu pun isi ulang mendarat). Selama sesi
    // aktif & kelaparan, pengawas memastikan isi ulang dicoba lagi — murah
    // karena needsAutoplayRefill false begitu sambungan cukup.
    if (_watchdogTimer == null || !_watchdogTimer!.isActive) {
      _watchdogTimer = Timer.periodic(const Duration(seconds: 20), (_) {
        if (!_refilling && engine.needsAutoplayRefill) unawaited(_maybeRefill());
        unawaited(_driveAutoStopProbation());
        unawaited(_proactiveRefresh());
      });
    }
    if (_xfMode) _ensureXfMonitor();
  }

  PlaybackState _transformState(PlaybackEvent e, AudioPlayer p) {
    return PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        p.playing ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
        // D-32 (PRD 5.6: suka dari mana saja, termasuk notifikasi/layar
        // kunci): kontrol kustom ke-4 — ikon & label mengikuti keadaan
        // suka trek berjalan; aksinya tiba sebagai customAction('toggleLike').
        MediaControl.custom(
          androidIcon: notificationLiked
              ? 'drawable/ic_clai_heart_fill'
              : 'drawable/ic_clai_heart',
          label: notificationLiked ? l10n.notifUnlike : l10n.notifLike,
          name: 'toggleLike',
        ),
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
        MediaAction.seekForward,
        MediaAction.seekBackward,
        MediaAction.custom,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: switch (e.processingState) {
        ProcessingState.idle =>
          !_stopped &&
                  _lastPauseCause == PauseCause.autoStop &&
                  engine.current != null
              ? AudioProcessingState.ready
              : AudioProcessingState.idle,
        ProcessingState.loading => AudioProcessingState.loading,
        ProcessingState.buffering => AudioProcessingState.buffering,
        ProcessingState.ready => AudioProcessingState.ready,
        ProcessingState.completed => AudioProcessingState.completed,
      },
      playing: p.playing,
      updatePosition: p.position,
      bufferedPosition: e.bufferedPosition,
      speed: p.speed,
      queueIndex: _xfMode
          ? (_currentFullIndex < 0 ? null : _currentFullIndex)
          : (e.currentIndex == null
                ? null
                : _fullIndexOfSource(e.currentIndex!)),
      repeatMode: switch (engine.repeat) {
        RepeatMode.off => AudioServiceRepeatMode.none,
        RepeatMode.all => AudioServiceRepeatMode.all,
        RepeatMode.one => AudioServiceRepeatMode.one,
      },
      shuffleMode: audioServiceShuffleMode(engine.shuffle),
    );
  }

  // ---------------- restorasi sesi (L-16) ----------------
  Future<void> _restoreSession() async {
    try {
      // Mode offline dibaca langsung dari DB (bukan dari bootstrap) agar
      // penyaringan sesi pulih tidak berlomba dengan urutan langkah boot.
      offlineMode = await db.pref<bool>('offline.enabled') ?? false;
      final snap = await db.loadQueueSnapshot();
      if (snap == null) return;
      final keys = collectSnapshotKeys(snap);
      final tracks = await db.tracksByKeys(keys.toList());
      // File lokal tidak ada di katalog tracks (provider 'local' menyimpan metadatanya sendiri di snapshot mendatang);
      // restorasi melewati kunci yang tak ditemukan dengan aman.
      final byKey = {for (final t in tracks) t.key: t};
      // Ronde 8067: restore warisan mode cerdas menerapkan urutan di
      // dalam engine.restore — muat sinyal selera SEBELUM itu. Jalur
      // boot tidak bisa mengandalkan langkah startupPrefs bootstrap
      // (berjalan SESUDAH handler dibuat dan _restoreSession ini).
      engine.setSmartSignals(
        likedKeys: await db.likedKeys(),
        playCounts: await db.playCounts(),
      );
      engine.restore(snap, byKey);
      // D-07 (audit kepatuhan): pref global Putar Otomatis adalah sumber
      // kebenaran — snapshot bisa basi (sakelar dimatikan lalu proses mati
      // sebelum simpan berkala sempat menulis), jadi pref yang dibaca
      // handler sendiri di sini menimpa nilai snapshot SEBELUM isi-ulang
      // mana pun sempat berjalan; mati = bagian autoplay ikut dibersihkan,
      // sama seperti setAutoplayGlobal.
      final autoplayPref = await db.pref<bool>('playback.autoplay');
      if (autoplayPref != null) {
        engine.autoplayEnabled = autoplayPref;
        if (!autoplayPref) engine.clearAutoplay();
      }
      // D-07 untuk mode acak (Ronde 8075): pref menimpa mode snapshot.
      await _reconcileShufflePrefsAfterRestore();
      _tailMutVersion++;
      // Jatuh-bersih (Ronde Bug Notifikasi): snapshot MENYATAKAN sesi
      // (currentRef dan/atau entri seksi) tetapi tak satu pun treknya ada
      // di katalog — sesi itu tidak akan pernah bisa dipulihkan, dan
      // menyimpannya hanya membuat setiap start mengulang kehampaan yang
      // sama. Buang snapshotnya: sesi mulai bersih, insiden tercatat.
      final snapHadContent =
          snap['currentRef'] is String ||
          [
            'seeds',
            'manual',
            'continuation',
            'autoplay',
          ].any((s) => snap[s] is List && (snap[s] as List).isNotEmpty);
      if (snapHadContent &&
          engine.current == null &&
          engine.fullQueue.isEmpty) {
        Observability.instance.log(
          'restore-gagal',
          'snapshot menyatakan sesi tetapi tak satu pun treknya ditemukan di katalog — snapshot dibuang agar start berikutnya bersih',
        );
        await db.deleteQueueSnapshot();
        return;
      }
      // D-06 (audit kepatuhan, L-16): positionMs selama ini disimpan tiap
      // ±15 dtk tetapi tak pernah dibaca — sesi pulih selalu mulai 0:00.
      // Terapkan dengan pagar kewajaran: abaikan bila melewati durasi trek
      // yang diketahui atau datanya tak konsisten.
      final savedPosMs = (snap['positionMs'] as num?)?.toInt() ?? 0;
      final restoredDur = engine.current?.duration;
      if (savedPosMs > 0 &&
          (restoredDur == null || savedPosMs < restoredDur.inMilliseconds)) {
        _pendingRestoreSeek = Duration(milliseconds: savedPosMs);
        _lastPosition = _pendingRestoreSeek!;
      }
      // D-34: volume tersimpan dipulihkan (snapshot lama tanpa kolom ini
      // dibiarkan pada bawaan 1.0).
      final savedVol = (snap['volume'] as num?)?.toDouble();
      if (savedVol != null) _masterVolume = savedVol.clamp(0.0, 1.0);
      if (offlineMode) {
        // Sesi pulih di mode offline: saring sisanya (lagu berjalan dipertahankan).
        engine.retainOffline(_offlinePlayableKeys);
      }
      if (engine.current != null) {
        mediaItem.add(_toMediaItem(engine.current!));
        _emitQueue();
      }
      // Butir D: shuffle dari snapshot harus terbit ke playbackState —
      // belum ada peristiwa pemain apa pun pada titik boot ini.
      syncShuffleState();
    } catch (e) {
      Observability.instance.log('restore-gagal', e.toString());
      // Snapshot beracun (galat BENTUK DATA, bukan galat DB/IO sesaat)
      // akan gagal identik di setiap start dingin — buang agar kegagalan
      // tidak menetap sampai pemilik menghapus data aplikasi.
      if (e is FormatException || e is TypeError) {
        try {
          await db.deleteQueueSnapshot();
        } catch (_) {
          /* pembuangan gagal: insiden di atas tetap jadi bukti */
        }
      }
    }
  }

  /// Durasi dari pemutar (v4.3, diperkeras sesudah bukti emulator): emisi
  /// durationStream dikorelasikan ke INDEKS pemutar → trek jendela
  /// [_sourceTracks], BUKAN ke "trek berjalan versi engine". Bukti: trek hasil
  /// sambungan otomatis ("Days", "What You Were") tidak pernah menerima total —
  /// emisinya tiba saat engine masih menunjuk trek sebelumnya, tertempel ke trek
  /// yang salah/lolos, dan tak pernah diulang untuk trek yang benar.
  void _onPlayerDuration(Duration? d) {
    if (d != null) _attributeDuration(d);
  }

  void _attributeDuration(Duration d) {
    if (d <= Duration.zero) return;
    final Track target;
    int? gaplessIdx;
    if (_xfMode) {
      final cur = engine.current;
      if (!canAttributeCrossfadeDuration(
        xfMode: true,
        installBusy: _xfInstallBusy,
        currentKey: cur?.key,
        committedKey: _lastCommittedSourceKey,
      )) {
        return;
      }
      target = cur!;
    } else {
      final idx = _activePlayer.currentIndex;
      if (idx == null || idx < 0 || idx >= _sourceTracks.length) return;
      gaplessIdx = idx;
      target = _sourceTracks[idx];
    }
    final known = target.duration;
    if (known != null && (known - d).abs() <= const Duration(seconds: 2))
      return;
    if (engine.noteDuration(target.key, d)) {
      if (gaplessIdx != null) {
        _sourceTracks[gaplessIdx] = target.copyWith(duration: d);
      }
      if (engine.current?.key == target.key) {
        final updated = engine.current!;
        mediaItem.add(_toMediaItem(updated));
        unawaited(db.cacheTracks([updated]));
      }
      _emitQueue();
    }
  }

  TrackKey? _durationPullKey;
  DateTime _durationPullAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Penarikan aktif: emisi durasi bisa terlewat saat transisi — pada posisi
  /// ≥ 2 dtk, bila trek berjalan belum berdurasi, tarik langsung dari pemutar
  /// (dijeda maks sekali per 6 dtk per trek).
  void _maybePullDuration(Duration pos) {
    final cur = engine.current;
    if (cur == null || cur.duration != null || pos < const Duration(seconds: 2))
      return;
    if (_xfMode &&
        !canAttributeCrossfadeDuration(
          xfMode: true,
          installBusy: _xfInstallBusy,
          currentKey: cur.key,
          committedKey: _lastCommittedSourceKey,
        )) {
      return;
    }
    final now = DateTime.now();
    if (_durationPullKey == cur.key &&
        now.difference(_durationPullAt) < const Duration(seconds: 6)) {
      return;
    }
    _durationPullKey = cur.key;
    _durationPullAt = now;
    final d = _activePlayer.duration;
    if (d != null) _attributeDuration(d);
  }

  void _scheduleSave({bool immediate = false}) {
    final cur = engine.current;
    if (cur == null) return;
    final p = _activePlayer;
    final posMs = resolveSnapshotPositionMs(
      currentKey: cur.key.toString(),
      committedKey: _lastCommittedSourceKey,
      hasAudioSource: p.audioSource != null,
      livePositionMs: p.position.inMilliseconds,
      lastPositionMs: _lastPosition.inMilliseconds,
      installBusy: _xfMode && _xfInstallBusy,
      pendingRestoreSeekMs: _pendingRestoreSeek?.inMilliseconds,
    );
    final snap = engine.snapshot(positionMs: posMs);
    // D-34: volume ikut disimpan L-16 (faktor volume aplikasi — satu-satunya
    // volume milik aplikasi; volume sistem adalah milik perangkat).
    snap['volume'] = _masterVolume;
    db.saveQueueSnapshot(snap).catchError((_) => null);
  }

  // ---------------- sumber audio (jendela) ----------------
  /// Anak sumber untuk trek lanjutan jendela: dibangun pada anak tangga pemenang
  /// lengket, non-ketat (kegagalan resolusi trek itu menurun ke proxy untuknya saja).
  /// Ronde 8097: laporan format anak dikomit SEKETIKA — anak ini
  /// terpasang langsung ke sumber yang hidup (perluasan jendela /
  /// sisip ekor bedah), jadi formatnya adalah format anak terpasang
  /// untuk trek itu sampai ada komit yang lebih baru.
  Future<AudioSource> _childFor(Track t, {bool Function()? stillWanted}) {
    // Ronde 8099: potret epoch sajian sebelum anak dibangun —
    // komit seketika anak ini tidak boleh menghapus sajian yang
    // tiba selama pembangunannya sendiri.
    final epochAtStart = _formatBook.servingEpoch;
    return _ladder.childFor(
      t,
      _ladder.effectiveRungFor(t.key),
      stillWanted: stillWanted,
      // Ronde 8100: sisipan ini TIDAK mengganti anak yang sedang
      // berbunyi — catatan untuk kunci yang sedang berbunyi
      // disimpan tertunda oleh buku, bukan diterapkan.
      onChildFormat: (info) => _commitAttemptFormats(
          {t.key: info}, 'anak-terpasang',
          servingEpochAtStart: epochAtStart,
          replacesSoundingChild: false),
    );
  }

  /// Jalur debug Diagnostik Putar: anak sumber PERSIS seperti yang dibangun handler
  /// untuk trek awal jendela (ketat, pada anak tangga pemenang lengket saat ini) —
  /// langkah D menguji jalur asli, bukan tiruannya.
  /// Ronde 8097: TANPA laporan format — uji Diagnostik tidak lagi
  /// mengubah penanda Player (bedah 8097 butir D4).
  Future<AudioSource> debugChildSource(Track t) =>
      _ladder.childFor(t, _ladder.effectiveRungFor(t.key), strict: true);

  /// Anak tangga yang sedang menjadi pemenang lengket (atau override muxed trek aktif).
  int get debugLoadRung => _ladder.effectiveRungFor(engine.current?.key);

  @visibleForTesting
  bool get crossfadeRampingForTest => _xfRamping;

  /// Pembangunan sumber yang JUJUR (matriks missing-states Phase 2): kegagalan tidak lagi
  /// ditelan diam-diam oleh rantai serial — dicatat & diberitahukan ke UI lewat [notices].
  /// Mengembalikan TRUE hanya bila pembangunan terkomit; pemanggil yang akan
  /// menyalakan putar WAJIB memeriksa ini (Ronde Bug Notifikasi): setAudioSource
  /// yang gagal dapat meninggalkan sumber RUSAK tetap terpasang di pemain,
  /// jadi `audioSource == null` BUKAN bukti kegagalan yang bisa diandalkan.
  /// Tunggu penetapan pemasangan yang sedang
  /// terbang pada [player], dibatasi [deadline] (bawaan: tenggat
  /// langkah pemulihan yang dinilai segar). Timeout dilempar
  /// sebagai [_RecoveryStepTimeout] yang ditagih ke [wedgedKey] —
  /// trek yang pemasangannya terjepit — tidak pernah ke penerus
  /// yang menunggu di belakangnya. Tanpa pemasangan terbang,
  /// kembali seketika.
  Future<void> _awaitInstallSettlement(
    AudioPlayer player, {
    required String wedgedKey,
    Duration? deadline,
  }) async {
    final settlement = _installInFlight[player];
    if (settlement == null) return;
    await settlement.timeout(
      deadline ?? _recoveryStepDeadline,
      onTimeout: () => throw _RecoveryStepTimeout(wedgedKey),
    );
  }

  Future<bool> _buildOrNotify({
    required int fromFullIndex,
    required bool autoplay,
    required String what,
    int? gen,
    bool firstOnly = false,
    bool userCommand = false,
    // Situs kepala perintah yang menyerahkan
    // kegagalannya ke ekonomi pemulihan butuh objek galatnya —
    // [onBuildFailed] dipanggil HANYA di cabang gagal-asli di
    // bawah (kelas senyap tidak memanggilnya), dan notis gagal
    // siapkan ditekan lewat [notifyPrepareFailure] karena
    // pemulihan yang mengambil alih yang memiliki hasil terlihat.
    void Function(Object error)? onBuildFailed,
    bool notifyPrepareFailure = true,
  }) async {
    try {
      await _buildSource(
        fromFullIndex: fromFullIndex,
        autoplay: autoplay,
        what: what,
        gen: gen,
        firstOnly: firstOnly,
        userCommand: userCommand,
      );
      return true;
    } catch (e, st) {
      // v4.3: muat yang disela muat lebih baru = perilaku normal, BUKAN insiden.
      if (isInterruptionError(e)) return false;
      // v4.4: pembangunan yang dikalahkan ketukan lebih baru juga normal.
      if (e is _Superseded) return false;
      // Ronde 8054: resolusi dibuang dari antrean DIRECT karena sudah
      // dikalahkan — juga normal, bukan insiden, bukan pemberitahuan.
      if (e is DirectSuperseded) return false;
      // Ronde Fase Tangga (8116, T5): tangga dipotong di pintu — mesin
      // L-10 yang diantrekan memiliki pernyataan gagal & notisnya; jangan
      // catat 'build-source-gagal' dan jangan tampilkan notis gagal siap.
      if (e is _SuspectDoorCut) return false;
      // v4.1: catat rantai galat LENGKAP (kode + pesan + sebab) — log v4 hanya memuat
      // "(0) Source error" generik sehingga sebab sebenarnya tak terlihat.
      Observability.instance.log(
        'build-source-gagal',
        '$what: ${describeError(e, st)}',
      );
      onBuildFailed?.call(e);
      if (notifyPrepareFailure) _emitPrepareFailureNotice(e, what);
      return false;
    }
  }

  /// Rincian galat anak tangga untuk log insiden (Ronde 8098, butir 1
  /// bedah adaptif): describeError penuh + bidang sebab natif
  /// tersendiri untuk galat pemain — diekstrak dari segmen natif yang
  /// ditanam tambalan just_audio (lihat extractNativeCause). Bila
  /// platform tidak mengirim segmen itu, ketiadaannya dicatat
  /// eksplisit ("tidak terkirim platform") — temuan itu sendiri
  /// bernilai di Diagnosis, dan tidak ada sebab yang dikarang.
  String _ladderFailureDetail(Object e, StackTrace st) {
    final base = describeError(e, st);
    if (e is! PlayerException) return base;
    return '$base · sebab natif: ${extractNativeCause(e) ?? 'tidak terkirim platform'}';
  }

  /// Membangun ulang sumber dari [fromFullIndex] (posisi & status putar dipertahankan).
  /// v4.2: pemasangan menaiki TANGGA MUAT — anak tangga yang gugur saat setAudioSource
  /// dicatat ke log insiden ('tangga-muat-gagal') lalu tangga maju; sumber hanya gagal
  /// setelah ketiga anak gugur (galat anak terakhir dilempar ke pemanggil).
  Future<void> _buildSource({
    required int fromFullIndex,
    required bool autoplay,
    String what = 'sumber',
    int? gen,
    bool firstOnly = false,
    bool honorDoor = true,
    bool userCommand = false,
  }) async {
    final entryToken = _playGen;
    if (_isStaleBuildGen(gen, entryToken)) throw const _Superseded();
    final full = engine.fullQueue;
    if (full.isEmpty) {
      _source = null;
      _sourceTracks = [];
      // Ronde 8100: tak ada sumber — simpanan tertunda tak lagi
      // punya instans pemilik; pelacak indeks mulai dari awal.
      _formatBook.clearPending();
      _lastBookSourceIndex = -1;
      return;
    }
    final buildGen = gen ?? entryToken;
    _gaplessBuildsInFlight++;
    _gaplessBuildsByGen[buildGen] = (_gaplessBuildsByGen[buildGen] ?? 0) + 1;
    _gaplessBuildGen = buildGen;
    try {
      final start = fromFullIndex.clamp(0, full.length - 1);
      // v4.4 (cacat ketukan menumpuk): perintah putar membangun jendela DUA TAHAP —
      // tahap 1 hanya trek awal (satu resolusi ketat) sehingga ketuk→bunyi cepat;
      // sisa jendela ditambahkan di latar oleh _extendSourceToQueue. Dulu seluruh
      // jendela (≤60 trek) diresolusi serial sebelum bunyi pertama.
      final end = (start + (firstOnly ? 1 : 60)).clamp(0, full.length);
      final window = full.sublist(start, end);
      final effectiveHonorDoor = honorDoor && !userCommand;
      if (_shouldCutLadderAtDoor(window.first,
          honorDoor: effectiveHonorDoor, via: 'gapless')) {
        final capAgeSec =
            DateTime.now().difference(_lastNetworkRejectAt!).inSeconds;
        Observability.instance.log(
          'tangga-dipotong-di-pintu',
          '"${window.first.title}" jalur=gapless (umur cap $capAgeSec dtk)',
        );
        unawaited(
          _onPlayerError(
            _AttributedError(
              StateError('tangga dipotong di pintu — vonis suspect segar'),
              trackKey: window.first.key.toString(),
              gen: gen ?? entryToken,
              isDoorCut: true,
              userCommand: userCommand,
            ),
          ),
        );
        throw const _SuspectDoorCut();
      }
      // Ronde 8097: laporan format dikumpulkan PER PERCOBAAN tangga;
      // hanya milik percobaan yang menang yang dikomit ke buku format
      // pemenang sesudah run() kembali (lihat _commitAttemptFormats).
      Map<TrackKey, StreamInfo?>? winningRecords;
      // Ronde 8099: potret epoch sajian milik percobaan yang sama
      // dengan winningRecords (diambil di awal closure percobaan).
      int? winningServingEpoch;
      // Ronde 8098: penyiapan coba-ulang adaptif segar melaporkan
      // penolakan DIRECT trek kepala (itu cara cache-nya dibuang);
      // onRungFailed pembangunan ini tidak boleh melaporkannya sekali
      // lagi — penghitungan tersangka/pengecualian resolver tetap
      // satu laporan per pembangunan, persis seperti sebelum ronde ini.
      var adaptiveRejectionReported = false;
      await _ladder.run(
        trackKey: window.first.key,
        attempt: (rung) async {
          if (_isStaleBuild(gen, entryToken, window.first)) {
            throw const _Superseded();
          }
          final headTrack = window.first;
          if (headTrack.key == engine.current?.key) {
            // Percobaan tangga yang asli atas trek ini membersihkan
            // tanda lahir-dari-potongan: episode muatnya kini asli.
            if (_doorCutCurrentKey == headTrack.key.toString()) {
              _doorCutCurrentKey = null;
            }
            final ap = _activePlayer;
            _attemptClock.start(
              headTrack.key.toString(),
              DateTime.now(),
              positionMs: ap.position.inMilliseconds,
              bufferedPositionMs: ap.bufferedPosition.inMilliseconds,
            );
          }
          final records = <TrackKey, StreamInfo?>{};
          winningRecords = records;
          winningServingEpoch = _formatBook.servingEpoch;
          final children = <AudioSource>[];
          for (var i = 0; i < window.length; i++) {
            // Ronde 8092 (F2): cek generasi DI TENGAH pembangunan —
            // pembangunan yang sudah dikalahkan berhenti di anak ini,
            // bukan sesudah seluruh jendela (hingga 60 anak) selesai.
            if (gen != null && gen != _playGen) {
              Observability.instance.log(
                'muat-dibatalkan-generasi',
                '$what: pembangunan dihentikan di anak ${i + 1}/${window.length} — generasi $gen kalah oleh $_playGen',
              );
              throw const _Superseded();
            }
            if (entryToken != _playGen) throw const _Superseded();
            // Trek awal jendela KETAT: ialah yang dimuat setAudioSource sekarang —
            // kegagalannya pada anak ini harus menggugurkan anak tangganya.
            // Ronde 8054: pembangunan bergenerasi meneruskan pemeriksaan
            // kehendaknya ke resolusi — pekerjaan yang sudah dikalahkan
            // dibuang dari antrean resolusi berseri sebelum dieksekusi,
            // bukan sesudah menghabiskan resolusi penuh.
            final childRung = i > 0 && rung == LoadLadder.rungMuxedUri
                ? _ladder.effectiveRungFor(window[i].key)
                : rung;
            children.add(
              await _ladder.childFor(
                window[i],
                childRung,
                strict: i == 0,
                stillWanted: gen == null ? null : () => gen == _playGen,
                onChildFormat: (info) => records[window[i].key] = info,
              ),
            );
          }
          final nextSource = ConcatenatingAudioSource(children: children);
          // Ronde 8092 D1 (R4): titik komit generasi ATOMIK — pemeriksaan
          // terakhir menempel TEPAT sebelum setAudioSource, tanpa await
          // di antaranya (penugasan di bawah sinkron), sehingga
          // pembangunan yang sudah kalah TIDAK sempat menimpa state hidup
          // maupun terpasang. Penjaga pasca-pasang di bawah tetap sebagai jaring kedua.
          if (gen != null && gen != _playGen) {
            // Ronde 8092 (F6): catat pembatalan di titik komit.
            Observability.instance.log(
              'muat-dibatalkan-generasi',
              '$what: pembangunan gugur di titik komit — generasi $gen kalah oleh $_playGen',
            );
            throw const _Superseded();
          }
          if (_isStaleBuild(gen, entryToken, window.first)) {
            throw const _Superseded();
          }
          _source = nextSource;
          _sourceTracks = window;
          _skipTargets.clear();
          _lastBookSourceIndex = -1;
          final pendingHeadKey = window.first.key.toString();
          if (_pendingLoadSeekKey == pendingHeadKey &&
              _pendingLoadSeekPos != null) {
            _lastPosition = _pendingLoadSeekPos!;
          }
          _playerOwners[_player] = (
            trackKey: pendingHeadKey,
            gen: gen ?? entryToken,
          );
          _playerLoadsInFlight[_player] =
              (_playerLoadsInFlight[_player] ?? 0) + 1;
          var loadFailed = false;
          try {
            await _player.setAudioSource(
              _source!,
              initialIndex: 0,
              initialPosition: _pendingRestoreSeek ?? _lastPosition,
              preload: true,
            ).trackedInstall(_installInFlight, _player);
          } catch (_) {
            loadFailed = true;
            rethrow;
          } finally {
            _finishPlayerLoad(_player, failed: loadFailed);
          }
          if (_isStaleBuild(gen, entryToken, window.first)) {
            Observability.instance.log(
              'muat-dibatalkan-generasi',
              '$what: pembangunan gugur sesudah setAudioSource — generasi $gen/$entryToken kalah oleh $_playGen',
            );
            throw const _Superseded();
          }
          _sourceBuiltThisProcess = true;
          // Ronde 8092 D2 (R7d): komit sumber untuk kunci BARU adalah
          // perpindahan trek terkomit — reset penghitung gagal beruntun
          // di titik tunggal ini (menutup jalur penggantian sumber:
          // jumpTo/eskalasi/bangun firstOnly yang dulu tak pernah
          // me-reset karena peristiwa indeks tak berganti kunci).
          _resetFailuresOnCommittedKey(window.first.key.toString());
          if (_attemptClock.isActive &&
              _attemptClock.key == window.first.key.toString()) {
            _attemptClock.repin(
              positionMs: (_pendingRestoreSeek ?? _lastPosition).inMilliseconds,
              bufferedPositionMs: _player.bufferedPosition.inMilliseconds,
            );
          }
          // _pendingRestoreSeek SENGAJA tidak dibersihkan di sini: konsumen
          // (play() sesi pulih) menindaklanjuti dengan seek eksplisit lalu
          // membersihkannya — initialPosition terbukti bisa terbuang senyap
          // untuk anak sumber proxy/resolving (D-06, bukti emulator).
        },
        // Ronde 8054 / B-04: galat kelas BATAL (pembangunan dikalahkan, resolusi
        // dibuang dari antrean, atau interupsi) menghentikan tangga seketika.
        isAbortError: isLadderAbortError,
        // Ronde 8098 (butir 3 bedah adaptif): SATU coba-ulang anak
        // adaptif dengan resolusi segar sebelum tangga maju/demosi.
        prepareAdaptiveRetry: (e, st) async {
          if (isInterruptionError(e)) return false;
          if (gen != null && gen != _playGen) return false;
          if (window.isEmpty) return false;
          final head = window.first;
          if (_isStaleBuild(gen, entryToken, head)) return false;
          if (_resolvedDirect[head.key] != true) return false;
          adaptiveRejectionReported = true;
          _noteDirectRejected(head);
          Observability.instance.log(
            'tangga-coba-ulang',
            'anak ${LoadLadder.rungAdaptiveUri + 1} (${LoadLadder.rungLabel(LoadLadder.rungAdaptiveUri)}) gugur saat muat untuk $what — cache "${head.title}" dibuang, SATU coba-ulang resolusi segar: ${_ladderFailureDetail(e, st)}',
          );
          return true;
        },
        onRungFailed: (rung, e, st) {
          final head = window.isEmpty ? null : window.first;
          if (shouldSkipRungFailureCap(
            isInterruption: isInterruptionError(e),
            isAbort: e is _Superseded || e is DirectSuperseded,
            superseded: _isStaleBuild(gen, entryToken, head),
            trackMatchesCurrent: head == null || head.key == engine.current?.key,
          )) {
            return;
          }
          // Ketiadaan aliran muxed adalah fakta katalog/format lokal,
          // dan penolakan pada konteks rentang-tengah/seek pasca-komit
          // (trek yang sudah berbunyi) bukan gangguan jaringan sesi —
          // jangan menodai networkSuspect agar lagu berikutnya tidak
          // terpotong di pintu (seragam dengan _noteDirectRejected).
          final isMidStreamCtx =
              head != null && _isPostCommitMidStreamContext(head.key.toString());
          if (isMuxedUnavailableError(e)) {
            if (head != null) _ladder.markMuxedUnavailable(head.key);
          } else if (!isMidStreamCtx &&
              !_isTrackSpecificRungFailure(head?.key, rung, e)) {
            // Ronde Bedah Sesi: anak tangga gugur (gangguan jaringan sejati) =
            // cap kegagalan jaringan untuk fail-fast loading.
            _noteNetworkCap();
          }
          _attemptClock.event(DateTime.now());
          if (rung == LoadLadder.rungAdaptiveUri && window.isNotEmpty) {
            final head = window.first;
            if (!adaptiveRejectionReported &&
                _resolvedDirect[head.key] == true) {
              _noteDirectRejected(head);
            }
          }
          Observability.instance.log(
            'tangga-muat-gagal',
            'anak ${rung + 1}/${LoadLadder.rungCount} (${LoadLadder.rungLabel(rung)}) untuk $what: ${_ladderFailureDetail(e, st)}',
          );
        },
      );
      // Ronde 8097: tangga punya pemenang — komit laporan format
      // milik percobaan pemenang itu ke buku format pemenang.
      final won = winningRecords;
      if (won != null) {
        _commitAttemptFormats(won, 'tangga',
            servingEpochAtStart: winningServingEpoch);
        _formatBook.clearPending();
        _lastBookSourceIndex = -1;
      }
      if (gen != null && gen != _playGen)
        return; // dikalahkan saat memasang: jangan putar
      if (_isStaleBuildGen(gen, entryToken)) return;
      // Perbaikan TEMUAN-8103-1 (Ronde 8103): muat gain trek yang
      // akan berbunyi dari SEMUA sumber SEBELUM volume diterapkan.
      final head = engine.current;
      if (head != null) await _gainFor(head);
      // Ronde 8103 (C2): sumber baru terkomit — terapkan volume untuk
      // trek kepala SEKARANG (gainnya baru saja disinkronkan corong
      // komit di atas).
      await _applyVolume();
      if (_isStaleBuildGen(gen, entryToken)) return;
      var appliedPos = _pendingRestoreSeek ?? Duration.zero;
      final headKeyStr = window.first.key.toString();
      if (_pendingLoadSeekKey == headKeyStr && _pendingLoadSeekPos != null) {
        final targetSeek = _pendingLoadSeekPos!;
        appliedPos = targetSeek;
        _clearPendingLoadSeek();
        if ((_player.position - targetSeek).abs() >
            const Duration(milliseconds: 500)) {
          try {
            await _player.seek(targetSeek);
          } catch (_) {}
          _lastPosition = targetSeek;
        }
        if (_isStaleBuildGen(gen, entryToken)) return;
      } else if (_pendingLoadSeekKey != headKeyStr) {
        _clearPendingLoadSeek();
      }
      final landedPos = _player.position > appliedPos
          ? _player.position
          : appliedPos;
      _healthyBaselinePos = landedPos;
      _seedCommittedPosition(headKeyStr, landedPos);
      _refreshNormalizationVisWant();
      if (_tailMutationPendingBuild) {
        _tailMutationPendingBuild = false;
        if (!firstOnly && _currentGenGaplessBuildsInFlight <= 1) {
          unawaited(_syncTailAfterMutation('mutasi-selama-muat'));
        }
      }
      if (autoplay) {
        // Ronde C4 (Paket A): AudioPlayer.play() di just_audio baru
        // menyelesaikan Future-nya saat jeda/berhenti/lagu tamat.
        unawaited(
          _player.play().catchError((Object e, StackTrace st) {
            if (isInterruptionError(e)) return;
            Observability.instance.log('putar-gagal', describeError(e, st));
          }),
        );
        final silenceHead = engine.current;
        if (silenceHead != null) {
          if (_trackStartedKey != silenceHead.key) {
            _stampTrackStarted(silenceHead.key);
          }
          unawaited(_silenceOnTrackStarted(silenceHead));
          unawaited(_autoEqOnTrackStarted(silenceHead));
        }
      }
    } finally {
      _gaplessBuildsInFlight--;
      final remainingGenBuilds = (_gaplessBuildsByGen[buildGen] ?? 1) - 1;
      if (remainingGenBuilds <= 0) {
        _gaplessBuildsByGen.remove(buildGen);
      } else {
        _gaplessBuildsByGen[buildGen] = remainingGenBuilds;
      }
      if (_gaplessBuildsInFlight == 0) {
        _gaplessBuildGen = null;
        _tailMutationPendingBuild = false;
      } else if (_gaplessBuildGen == buildGen && remainingGenBuilds <= 0) {
        _gaplessBuildGen = null;
      }
    }
  }

  /// Menyelaraskan jendela: bila indeks berjalan mendekati tepi, geser jendela tanpa menghentikan bunyi.
  Future<void> _maybeExtendWindow(int currentFullIndex) async {
    if (_stopped || _xfMode) return;
    if (_extendingWindow) {
      _extendPendingWindow = true;
      return;
    }
    if (currentFullIndex < 0) return;
    final src = _source;
    if (src == null || _sourceTracks.isEmpty) return;
    final entryGen = _playGen;
    final full = engine.fullQueue;
    // Ujung jendela dalam koordinat fullQueue SAAT INI — lewat kunci trek
    // terakhir jendela, bukan aritmetika _windowStart (lihat _onIndexChanged).
    final lastIdx = engine.fullIndexOf(_sourceTracks.last.key);
    if (lastIdx < 0) return;
    final loadedEnd = lastIdx + 1;
    if (currentFullIndex >= loadedEnd - 5 && loadedEnd < full.length) {
      final more = full.sublist(
        loadedEnd,
        (loadedEnd + 30).clamp(0, full.length),
      );
      await _appendWindowTracks(more, src: src, entryGen: entryGen);
    }
  }

  int get _currentFullIndex {
    final c = engine.current;
    if (c == null) return -1;
    return engine.fullQueue.indexWhere((t) => t.key == c.key);
  }

  /// Indeks fullQueue SAAT INI untuk indeks jendela pemutar (lewat kunci trek
  /// potret jendela — kekal benar walau seksi antrean terkonsumsi).
  int? _fullIndexOfSource(int sourceIndex) {
    if (sourceIndex < 0 || sourceIndex >= _sourceTracks.length) return null;
    final i = engine.fullIndexOf(_sourceTracks[sourceIndex].key);
    return i < 0 ? null : i;
  }

  void _onIndexChanged(int sourceIndex) {
    // Ukur jeda transisi gapless (F2): completed → indeks baru. Hanya sah
    // bila completed terjadi < 10 dtk lalu (lewat dari itu = peristiwa basi,
    // mis. pengguna menekan Next lama sesudah lagu selesai).
    if (_completedAt != null) {
      final gap = transitionGapMs(_completedAt, DateTime.now());
      _completedAt = null;
      if (gap != null && gap < 10000) {
        lastTransitionGapMs = gap;
        Observability.instance.log('transisi-gapless', '$gap ms');
      }
    }
    // v4.3 — AKAR CACAT UTAMA (terbukti dari log emulator dur-tarik/dur-atribusi):
    // indeks pemutar TIDAK BOLEH dipetakan lewat `_windowStart + indeks` ke
    // fullQueue yang hidup. _syncEngineTo membuang trek yang selesai dari
    // seksi-seksinya, sehingga fullQueue BERGESER di bawah jendela pemutar yang
    // tetap — sesudah ganti trek pertama, seluruh pemetaan meleset satu langkah:
    // engine menunjuk trek TETANGGA dari yang berbunyi (judul/sampul tertukar
    // satu langkah, durasi tak pernah mendarat di trek yang benar). Potret
    // jendela [_sourceTracks] tidak berubah; selaraskan engine ke trek itu
    // lewat kuncinya.
    if (sourceIndex < 0 || sourceIndex >= _sourceTracks.length) return;
    if (_recoveryOrPendingOwnsCurrentGen) return;
    final prevSourceIndex = _lastBookSourceIndex;
    // Ronde 8100: transisi indeks MAJU = instans baru mulai
    // berbunyi (termasuk kemajuan berkunci SAMA, yang melewati
    // penjaga perubahan-kunci di bawah) — promosikan catatan
    // tertunda milik instans itu agar label mengikuti instans
    // yang berbunyi. Transisi mundur tidak mempromosikan:
    // instans tujuannya sudah pernah berbunyi.
    if (sourceIndex > _lastBookSourceIndex) {
      _promotePendingFor(_sourceTracks[sourceIndex].key);
    }
    _lastBookSourceIndex = sourceIndex;
    final t = _sourceTracks[sourceIndex];
    final dir = classifyGaplessIndexTransition(
      prevIndex: prevSourceIndex,
      newIndex: sourceIndex,
      currentKey: engine.current?.key,
      targetKey: t.key,
    );
    if (dir != IndexTransitionDirection.none) {
      // Perpindahan alami / lewati oleh player: tutup buku trek sebelumnya.
      final prev = engine.current;
      final effIdx = dir == IndexTransitionDirection.forward
          ? engine.effectiveQueue.indexWhere((x) => x.key == t.key)
          : -1;
      if (dir == IndexTransitionDirection.backward || effIdx < 0) {
        // Di tengah episode pemulihan,
        // pemain tidak dapat bergerak mundur secara sah —
        // pemulihanlah yang memilikinya. Seluruh bookkeeping cabang
        // ini (restorePlayed, mediaItem, stempel, jangkar ulang,
        // reset penghitung) adalah derau dari sumber yang sedang
        // dibangun ulang di sekelilingnya; cabang kembali dini
        // (kepala pengukuran-jeda di atas sudah berjalan). Terbukti
        // di bangku: cabang ini me-reset kedua penghitung TANPA
        // SYARAT di tengah pemulihan dan mengjangkar-ulang trek
        // yang baru terhitung gagal, sehingga potret terminal
        // membaca asli=0.
        if (_recoveryOrPendingOwnsCurrentGen) return;
        // v4.4 (audit transport): gerak MUNDUR pemutar (Sebelumnya).
        final p = engine.playedIndexOf(t.key);
        if (p < 0) return;
        if (prev != null) _closeTrackEvent(prev, completed: false);
        engine.restorePlayed(p);
        _tailMutVersion++;
        final targetKeyStr = t.key.toString();
        if (_pendingLoadSeekKey != targetKeyStr) _clearPendingLoadSeek();
        mediaItem.add(_toMediaItem(t));
        _stampTrackStarted(t.key);
        _lastPosition = Duration.zero;
        _healthyBaselinePos = Duration.zero;
        _consecutiveFailures = 0;
        _consecutiveDoorCuts = 0;
        _pendingStreakResetKey = null;
        _lastCommittedSourceKey = targetKeyStr;
        _lastCommittedTrack = t;
        if (prev != null && prev.key != t.key) _resetTrackRetryBudget(prev);
        _trackQualityOverride.remove(t.key);
        _lastProxyWindowFailure.remove(t.key);
        _urlAttempts.remove(targetKeyStr);
        _ladderAdvances.remove(targetKeyStr);
        _anchorBuildFailedKeys.remove(targetKeyStr);
        _playerOwners[_player] = (trackKey: targetKeyStr, gen: _playGen);
        _emitQueue();
        _maybeApplyPendingLoadSeek(_player, targetKeyStr);
        // Ronde 8103 (C2): trek hasil pulih ini yang berbunyi —
        // gainnya yang berlaku, bukan gain trek yang ditinggalkan.
        unawaited(_gainFor(t).then((_) => _applyVolume()));
        _refreshNormalizationVisWant();
        // Ronde C4: trek hasil pulih riwayat mulai berbunyi — rencana
        // potong + kepala untuk instans ini.
        unawaited(_silenceOnTrackStarted(t));
        unawaited(_autoEqOnTrackStarted(t));
        final dNow = _activePlayer.duration;
        if (dNow != null) _attributeDuration(dNow);
        unawaited(_maybeRefill());
        return;
      }
      // Di tengah episode pemulihan,
      // transisi indeks MAJU pun tidak boleh menyelaraskan engine.
      // Bangun ulang milik pemulihan menukar potret jendela SEBELUM
      // pemasangannya berkomit, jadi peristiwa indeks dari sumber
      // lama terbaca lewat potret baru sebagai kemajuan hantu ke
      // trek berikutnya: engine terseret ke trek yang tidak pernah
      // dibangun pemulihan, trek itu "berbunyi", bangun pemulihan
      // kalah komit (_Superseded), dan kegagalan asli yang
      // disampaikan gugur di penjaga penghitungan — sesi terparkir
      // dengan jam upaya tertambat di trek mati. Selama episode,
      // pemulihanlah yang memiliki pemutar: kemajuannya sendiri
      // yang memindahkan engine lewat jalur bangunnya. (Cermin
      // gerbang cabang mundur di atas; penunjuk buku di kepala
      // fungsi ini tetap diperbarui agar klasifikasi sesudah
      // episode tetap benar.)
      if (_recoveryOrPendingOwnsCurrentGen) return;
      final fullIndex = 1 + effIdx;
      // Ronde 8063 / B-05: cocokkan dengan antrean target lompatan perintah.
      final fireNaturalEnd = !_skipTargets.consume(t.key, DateTime.now());
      if (prev != null) {
        _closeTrackEvent(prev,
            completed: true, fireNaturalEnd: fireNaturalEnd);
        // Ronde 8087 (keputusan 8i): hanya transisi maju ALAMI yang
        // dicatat — lompatan perintah (fireNaturalEnd false) bukan
        // akhir alami.
        if (fireNaturalEnd) _logAkhirAlami(prev.key, t.key, 'indeks');
      }
      // Selaraskan engine: lompat internal tanpa membuang manual (B-20 izinkan kunci sama).
      _syncEngineToCore(fullIndex, allowSameKey: true);
      final targetKeyStr = t.key.toString();
      if (_pendingLoadSeekKey != targetKeyStr) _clearPendingLoadSeek();
      mediaItem.add(_toMediaItem(t));
      _stampTrackStarted(t.key);
      _lastPosition = Duration.zero;
      _healthyBaselinePos = Duration.zero;
      // Reset penghitung, pembersihan
      // upaya/ajuan tangga untuk kunci masuk, dan jangkar ulang
      // terkomit HANYA berjalan di luar episode pemulihan. Di
      // tengah pemulihan peristiwa indeks tidak boleh menghapus
      // hitungan yang sedang diakumulasi episode itu; pintu
      // keluar episode tetap kait komit
      // _resetFailuresOnCommittedKey (gerbang ganti-kunci), dan
      // transisi indeks alami di luar pemulihan tidak terpengaruh
      // karena _recovering salah di sana.
      if (!_recoveryOrPendingOwnsCurrentGen) {
        _consecutiveFailures = 0;
        _consecutiveDoorCuts = 0;
        _pendingStreakResetKey = null;
        _lastCommittedSourceKey = targetKeyStr;
        _lastCommittedTrack = t;
        if (prev != null && prev.key != t.key) _resetTrackRetryBudget(prev);
        _trackQualityOverride.remove(t.key);
        _lastProxyWindowFailure.remove(t.key);
        _urlAttempts.remove(targetKeyStr);
        _ladderAdvances.remove(targetKeyStr);
      }
      // Ronde 8092 D1 (R2): trek ini benar-benar berganti/berbunyi —
      // episode galat jangkarnya selesai, penanda beracun dibersihkan.
      _anchorBuildFailedKeys.remove(targetKeyStr);
      _playerOwners[_player] = (trackKey: targetKeyStr, gen: _playGen);
      _emitQueue();
      _maybeApplyPendingLoadSeek(_player, targetKeyStr);
      // Ronde 8103 (C2): gain mengikuti trek yang BARU berbunyi —
      // muat sumber gainnya lalu terapkan.
      unawaited(_gainFor(t).then((_) => _applyVolume()));
      _refreshNormalizationVisWant();
      // Ronde C4: maju gapless ke trek baru — rencana potong + kepala
      // untuk instans trek pendatang.
      unawaited(_silenceOnTrackStarted(t));
      unawaited(_autoEqOnTrackStarted(t));
      // Durasi trek baru mungkin sudah diketahui pemutar saat transisi.
      final dNow = _activePlayer.duration;
      if (dNow != null) _attributeDuration(dNow);
      unawaited(_maybeRefill());
      // : batas lagu alami = momen alih mode gapless → crossfade.
      if (pendingTransitionMode == 'crossfade') {
        unawaited(_enterCrossfadeFromCurrent());
      }
    }
    unawaited(_maybeExtendWindow(_currentFullIndex));
  }

  /// Menyelaraskan engine.current ke posisi fullIndex dengan memangkas seksi-seksi secara konsisten.
  void _syncEngineToCore(int fullIndex, {bool allowSameKey = false}) {
    final full = engine.fullQueue;
    final target = full[fullIndex];
    // Konsumsi dari depan: semua sebelum target dibuang dari seksi asalnya.
    var remaining =
        fullIndex; // jumlah item sebelum target (termasuk current lama di 0)
    // full[0] adalah current lama; item 1..fullIndex-1 berasal dari manual/continuation/autoplay berurutan.
    var toSkip = remaining - 1; // lewati current lama
    if (toSkip > 0) {
      int take(List<Track> s) {
        final n = toSkip <= s.length ? toSkip : s.length;
        s.removeRange(0, n);
        toSkip -= n;
        return n;
      }

      take(engine.manual);
      if (toSkip > 0) take(engine.continuation);
      if (toSkip > 0) take(engine.autoplay);
    }
    if (engine.manual.isNotEmpty && engine.manual.first.key == target.key) {
      engine.manual.removeAt(0);
    } else if (engine.continuation.isNotEmpty &&
        engine.continuation.first.key == target.key) {
      engine.continuation.removeAt(0);
    } else if (engine.autoplay.isNotEmpty &&
        engine.autoplay.first.key == target.key) {
      engine.autoplay.removeAt(0);
    }
    // Current lama masuk riwayat sesi (audit v4.4) — bahan pemulihan gerak mundur.
    final old = engine.current;
    if (old != null && (allowSameKey || old.key != target.key)) {
      engine.played.add(old);
    }
    engine.current = target;
    _tailMutVersion++;
    // Siklus Jujur (Ronde 8075): jalur sinkron ini adalah pintu utama
    // perpindahan lagu di jalur gapless — catat lagu berjalan baru.
    engine.noteCycleCurrent();
  }

  void _closeTrackEvent(Track t,
      {required bool completed, bool fireNaturalEnd = true}) {
    final eval = evaluateTrackClose(
      closingKey: t.key,
      startedKey: _trackStartedKey,
      startedAt: _trackStartedAt,
      now: DateTime.now(),
    );
    _trackStartedKey = null;
    final listened = eval.listenedMs;
    final dur = t.duration?.inMilliseconds ?? 0;
    final done = completed && (dur == 0 || listened >= dur * 0.8);
    if (done) engine.noteCompleted(t);
    // Mode Samaran (Ronde 8074): pencatatan riwayat + scrobble dilompati
    // SELURUHNYA — dan trek yang belum pernah mulai berbunyi (F-04) tidak
    // mencemari riwayat atau scrobble dengan stempel waktu trek sebelumnya.
    final samaran = samaranOn;
    if (!samaran && eval.shouldLog) {
      db.logPlayback(
        t,
        listenedMs: listened,
        completed: done,
        contextKind: engine.context?.kind,
        contextId: engine.context?.id,
      );
      // Kait F2 (ListenBrainz): kegagalan kait tidak boleh mengganggu putar.
      final hook = onListenFinished;
      if (hook != null) {
        try {
          hook(t, listened, done);
        } catch (_) {
          /* layanan luar tidak menjatuhkan pemutar */
        }
      }
    }
    // Kait F2 (Lanjut Besok): hanya akhir ALAMI yang membangunkan timer
    // mode akhir-lagu — skip manual menutup trek dengan completed=false.
    if (completed) {
      _confirmHealthyPlaybackForKey(t.key.toString());
      _resetTrackRetryBudget(t);
      if (fireNaturalEnd) {
        try {
          onNaturalTrackEnd?.call();
        } catch (_) {}
      }
    }
  }

  // ---------------- isi ulang Putar Otomatis ----------------
  /// Status isi ulang diterbitkan ke engine (v4.3): layar Antrian menampilkan
  /// "menyiapkan" selama jaringan bekerja dan "gagal + coba lagi" bila batch
  /// kosong/lempar — sebelumnya jeda ini tak kasatmata sehingga daftar radio
  /// dilaporkan "tidak ada di mana pun". Kegagalan juga dicoba ulang otomatis
  /// sekali sesudah 25 dtk selama antrean masih membutuhkannya.
  Future<void> _maybeRefill({bool force = false}) async {
    if (_stopped) return;
    if (_lastPauseCause == PauseCause.autoStop && !force) return;
    if (_refilling) {
      // v4.4.2: permintaan yang datang saat isi ulang lain berjalan TIDAK
      // boleh hilang — dulu ia gugur diam-diam, dan bila yang berjalan itu
      // milik sesi lama, sesi baru tidak pernah terisi sama sekali (keadaan
      // "antrean kosong, tidak menyiapkan, tidak gagal" yang teramati di
      // emulator). Tandai tertunda; dijalankan ulang begitu yang berjalan usai.
      _refillPending = true;
      return;
    }
    if (!engine.autoplayActive) return;
    if (engine.current == null)
      return; // tak ada sesi berjalan: tak ada yang diisi
    if (!force && !engine.needsAutoplayRefill) return;
    _refilling = true;
    final sid = engine.sessionId;
    engine.autoplayPreparing = true;
    engine.autoplayRefillFailed = false;
    _emitQueue();
    // F2 mode offline (L-11): isi ulang HANYA dari unduhan — tanpa jaringan.
    if (offlineMode) {
      try {
        await _offlineRefill();
      } catch (e) {
        Observability.instance.log('autoplay-offline-gagal', e.toString());
        engine.autoplayRefillFailed = true;
      } finally {
        _refilling = false;
        engine.autoplayPreparing = false;
        _emitQueue();
        if (_refillPending) {
          _refillPending = false;
          if (engine.needsAutoplayRefill || engine.starvedAtEnd) {
            unawaited(_maybeRefill());
          }
        }
      }
      return;
    }
    try {
      // Temuan vonis 2008 #4: jalur isi ulang kini menerima sinyal
      // personal ASLI (dulu playCounts diteruskan kosong) dan mengecualikan
      // riwayat sesi dari kandidat — lihat buildRefillBatch.
      final ladder = SimilarityLadder(
        similaritySource,
        likedKeys: await db.likedKeys(),
        playCounts: await db.playCounts(),
        // Ronde 8074: pengecualian selera menyaring kandidat isi ulang.
        excludedKeys: await db.tasteExcludedTrackKeys(),
        excludedArtistKeys: {
          for (final byline in await db.tasteExcludedArtistBylines())
            AutoplayGate.primaryArtistKey(byline),
        },
      );
      final queued = engine.fullQueue.map((t) => t.key).toSet();
      final playedKeys = engine.played.map((t) => t.key).toSet();
      final refill = await buildRefillBatch(
        ladder,
        seeds: engine.refillSeeds(),
        queuedKeys: queued,
        playedKeys: playedKeys,
        sessionNegative: engine.skippedKeys,
        lastArtistNames: engine.fullQueue.isEmpty
            ? null
            : engine.fullQueue.last.artistNames,
      );
      final batch = refill.batch;
      if (batch.isNotEmpty) {
        Observability.instance.log(
          'autoplay-isi-ulang',
          'batch ${batch.length} trek; antre ${queued.length}, '
              'riwayat dikecualikan ${playedKeys.length}'
              '${refill.relaxed ? ', PELONGGARAN riwayat (kolam habis)' : ''}',
        );
      }
      if (sid != engine.sessionId) {
        // Konteks manual baru mulai di tengah isi ulang: batch ini dihitung
        // dari benih sesi LAMA — membuangnya adalah disiplin anti-drift,
        // bukan kegagalan. Sesi baru diisi oleh jalur tertunda di finally.
        Observability.instance.log(
          'autoplay-refill-basi',
          'sesi $sid → ${engine.sessionId}: batch ${batch.length} trek dibuang',
        );
      } else if (batch.isNotEmpty) {
        // Ronde 8066: mode cerdas menyala → batch yang baru mendarat
        // diurut cerdas di ekornya saja (antrean yang sudah ada tidak
        // digeser), sama seperti jalur isi ulang luring.
        // Ronde 8075: mode Jujur (pure) mengurutkan ekor batch dengan
        // Fisher–Yates + tahan-ulang siklus, simetris dengan cerdas.
        final tailFrom = engine.autoplay.length;
        engine.appendAutoplay(batch);
        if (engine.shuffle == ShuffleMode.smart) {
          engine.smartOrderAutoplayTail(tailFrom);
        } else if (engine.shuffle == ShuffleMode.pure) {
          engine.honestOrderAutoplayTail(tailFrom);
        }
        _tailMutVersion++;
        // Tambahkan anak sumber untuk item baru yang masuk jendela.
        await _extendSourceToQueue();
        // Cacat v4.4.2-2 (jalur terakhir): bila trek berjalan SUDAH selesai
        // alami selagi isi ulang ini terbang/mendarat, jendela yang
        // diperpanjang tidak membangunkan pemutar yang completed —
        // majukan di sini agar semua jalur pendaratan batch (pengait
        // completed, retry, isi ulang biasa) menghidupkan lagi putaran.
        if (!_xfMode &&
            _activePlayer.processingState == ProcessingState.completed &&
            engine.autoplayActive &&
            engine.effectiveQueue.isNotEmpty) {
          await _advanceIntoContinuation();
        }
      } else if (!_stopped) {
        engine.autoplayRefillFailed = true;
        _scheduleRefillRetry();
      }
    } catch (e) {
      if (_stopped) return;
      Observability.instance.log('autoplay-refill-gagal', e.toString());
      if (sid == engine.sessionId) {
        engine.autoplayRefillFailed = true;
        _scheduleRefillRetry();
      }
    } finally {
      _refilling = false;
      engine.autoplayPreparing = false;
      _emitQueue();
      if (!_stopped && _refillPending) {
        _refillPending = false;
        if (engine.needsAutoplayRefill || engine.starvedAtEnd) {
          unawaited(_maybeRefill());
        }
      }
    }
  }

  Future<void> _driveAutoStopProbation() async {
    if (_stopped ||
        _lastPauseCause != PauseCause.autoStop ||
        _probationActive ||
        _probationAttempts >= 3) {
      return;
    }
    const cooldowns = [
      Duration(seconds: 30),
      Duration(seconds: 120),
      Duration(seconds: 120),
    ];
    final autoStopAt = _autoStopAt;
    if (autoStopAt == null) return;
    final lastAt = _probationLastAt;
    final coolingFrom =
        lastAt != null && lastAt.isAfter(autoStopAt) ? lastAt : autoStopAt;
    final now = DateTime.now();
    if (now.difference(coolingFrom) < cooldowns[_probationAttempts]) return;

    Track? fallback;
    if (engine.effectiveQueue.isEmpty) {
      await _maybeRefill(force: true);
      if (_stopped ||
          _lastPauseCause != PauseCause.autoStop ||
          _probationAttempts >= 3) {
        return;
      }
      if (engine.effectiveQueue.isEmpty) {
        // Antrean kosong dan isi ulang tidak
        // menambah apa pun BUKAN akhir jalan penggerak — kandidat
        // fallback rancangan adalah trek tertahan yang melahirkan
        // keadaan akhir antrean (engine.current itu sendiri),
        // dicatat saat terminal berjalan. Tanpa catatan itu (atau
        // bila trek berjalan sudah berganti), penggerak berhenti
        // seperti sebelumnya.
        final stuck = _doorCutTerminalTrack;
        if (stuck == null || engine.current?.key != stuck.key) return;
        fallback = stuck;
      }
    }

    final previous = engine.current;
    final candidate = engine.effectiveQueue.isNotEmpty
        ? engine.takeNextForCrossfade(manualSkip: true)
        : fallback ?? engine.current;
    if (candidate == null) return;
    if (fallback != null) {
      // Fallback dikonsumsi tepat sekali per episode terminal:
      // upaya ini adalah percobaan aslinya; kegagalan aslinya
      // mengunci ulang lewat blok penghitungan dan upaya
      // berikutnya mengambil kandidat antrean seperti biasa.
      _doorCutTerminalTrack = null;
    }
    if (previous != null && previous.key != candidate.key) {
      _closeTrackEvent(previous, completed: false);
      _tailMutVersion++;
      mediaItem.add(_toMediaItem(candidate));
      _emitQueue();
    }

    final attemptAt = DateTime.now();
    _probationAttempts++;
    _probationLastAt = attemptAt;
    _probationActive = true;
    _probationCandidateKey = candidate.key.toString();
    _probationCutPending = false;
    _playIntentActive = true;
    _lastIntentStampAt = attemptAt;
    Observability.instance.log(
      'percobaan-pulih-otomatis',
      'upaya=$_probationAttempts kunci=${candidate.key} '
          'jalur=${_xfMode ? 'crossfade' : 'gapless'}',
    );

    if (_xfMode) {
      try {
        await _xfPlayCurrent(candidate, gen: null);
      } catch (e) {
        await _onPlayerError(
          _AttributedError(
            e,
            trackKey: candidate.key.toString(),
            gen: null,
          ),
        );
      }
      return;
    }

    final built = await _buildOrNotify(
      fromFullIndex: engine.fullIndexOf(candidate.key),
      autoplay: true,
      what: '"${candidate.title}"',
      gen: null,
    );
    if (!built &&
        _probationActive &&
        !_recovering &&
        !_recoveryPending) {
      await _onPlayerError(
        _AttributedError(
          StateError('pembangunan percobaan pemulihan gagal'),
          trackKey: candidate.key.toString(),
          gen: null,
        ),
      );
    }
  }

  void _scheduleRefillRetry() {
    _refillRetryTimer?.cancel();
    if (_stopped) return;
    _refillRetryTimer = Timer(const Duration(seconds: 25), () async {
      if (_stopped) return;
      if (engine.needsAutoplayRefill) await _maybeRefill();
      if (_stopped) return;
      // Isi ulang yang mendarat TERLAMBAT — sesudah trek terakhir terlanjur
      // selesai — tetap wajib menggerakkan pemutar dari keadaan completed
      // (cacat v4.4.2-2: menambah sumber ke pemutar completed tidak pernah
      // cukup; just_audio tidak melanjutkan dengan sendirinya).
      if (!_xfMode &&
          _activePlayer.processingState == ProcessingState.completed &&
          engine.autoplayActive &&
          engine.effectiveQueue.isNotEmpty) {
        await _advanceIntoContinuation();
      }
    });
  }

  /// Akhir trek alami (cacat v4.4.2-2, laporan pemilik 00:20): trek tunggal
  /// ber-Putar Otomatis berakhir → aplikasi diam di trek awal; pemilik harus
  /// menekan Next berulang kali atau mematikan-menyalakan sakelar. Jalur ini
  /// membuat akhir alami mengalir ke sambungan TANPA sentuhan: antrean mesin
  /// yang sudah punya sambungan diselaraskan ke jendela, antrean yang masih
  /// kosong diisi paksa lebih dulu lalu dilanjutkan.
  Future<void> _onPlaybackCompleted() async {
    final entryToken = _playGen;
    if (engine.repeat == RepeatMode.one)
      return; // Repeat-Satu: loop pemain menangani sendiri
    if (!engine.autoplayActive || engine.current == null) return;
    // Wilayah Repeat-Semua konteks banyak trek (L-09) bukan jalur cacat ini.
    if (engine.repeat == RepeatMode.all &&
        (engine.context?.tracks.length ?? 0) > 1)
      return;
    if (engine.effectiveQueue.isNotEmpty) {
      await _advanceIntoContinuation();
      return;
    }
    if (engine.starvedAtEnd) {
      await _maybeRefill(force: true);
      if (entryToken != _playGen) return;
      if (engine.effectiveQueue.isNotEmpty &&
          _player.processingState == ProcessingState.completed) {
        await _advanceIntoContinuation();
      }
    }
  }

  /// Memindahkan pemutar yang COMPLETED ke sambungan pertama antrean mesin:
  /// bangun ulang ekor dari trek berjalan (kini memuat sambungan), lompat,
  /// putar. Penjaga re-entransi mencegah lompatan ganda bila kait selesai
  /// dan jalur lain (retry / Next manual) berlomba di momen yang sama.
  Future<void> _advanceIntoContinuation() async {
    if (_advancingFromCompleted) return;
    _advancingFromCompleted = true;
    final entryToken = _playGen;
    final beforeKey = engine.current?.key;
    final nextKey = engine.effectiveQueue.isNotEmpty
        ? engine.effectiveQueue.first.key
        : null;
    try {
      // Ronde 8057: generasi BERJALAN diteruskan tanpa klaim baru —
      // lanjut otomatis adalah jalur mesin, bukan perintah pengguna,
      // jadi ia tidak boleh mengalahkan ketukan yang sedang terbang;
      // sebaliknya bila ketukan lebih baru datang di tengah bangun,
      // bangun ini gugur di titik komit dan jalur ini berhenti (perintah
      // pemenang yang memajukan putaran). firstOnly TIDAK dipakai:
      // bangun di sini justru harus memuat kepala sambungan ke jendela
      // agar seekToNext di bawah punya tujuan — jendela satu trek akan
      // memaksa jatuh ke jumpTo pada setiap akhir alami.
      if (!await _rebuildTail(gen: _playGen)) return;
      if (entryToken != _playGen) return;
      if (_player.hasNext) {
        await _player.seekToNext();
        if (entryToken != _playGen) return;
        _startPlaybackAsync(_player);
      } else if (engine.effectiveQueue.isNotEmpty) {
        await jumpTo(engine.effectiveQueue.first.key);
      }
      // Ronde 8087 (keputusan 8ii): lompatan sambungan berhasil.
      _logAkhirAlami(beforeKey, nextKey, 'completed');
    } catch (e) {
      Observability.instance.log('lanjut-otomatis-gagal', e.toString());
    } finally {
      _advancingFromCompleted = false;
    }
    if (entryToken != _playGen) return;
    // Verifikasi perpindahan (cacat vonis perangkat Tahap 3, lihat
    // _verifyAdvance): upaya maju di atas terbukti bisa hilang balapan.
    if (beforeKey != null && nextKey != null && nextKey != beforeKey) {
      _verifyAdvance(beforeKey, nextKey, 'lanjut-otomatis', gen: entryToken);
    }
  }

  /// Penjaga hasil upaya maju (Next manual & sambungan otomatis).
  ///
  /// Cacat terukur di emulator (build 6032, dua episode konteks trek
  /// tunggal dari Pencarian): sesudah trek sambungan-Pertama selesai
  /// secara alami — dan juga saat Next ditekan di tengah trek itu —
  /// upaya maju (bangun ulang ekor + seekToNext, atau seekToNext saja)
  /// hilang balapan dengan pemasangan sumber: pemutar menyiapkan ULANG
  /// trek yang sama dari ±0 dan antrean tak berpindah, tanpa satu pun
  /// catatan galat; trek yang sama lalu berputar ulang di setiap akhir
  /// alaminya. Mesin antrean, resolusi trek berikutnya, dan isi ulang
  /// semuanya terbukti sehat — yang gugur ialah perpindahan periodenya.
  /// jumpTo (bangun sumber penuh dari target) terbukti menyembuhkan
  /// keadaan ini seketika, jadi: bila 1,5 dtk sesudah upaya maju trek
  /// berjalan BELUM berpindah padahal putaran masih hidup (berbunyi
  /// atau completed), eskalasi ke jumpTo menuju target yang sama.
  /// Jeda pengguna yang disengaja (tak berbunyi & tak completed) tidak
  /// pernah dioverride.
  void _verifyAdvance(TrackKey fromKey, TrackKey toKey, String what, {int? gen}) {
    // Ronde 8092 (F3): target DAPAT DIGANTI — setiap panggilan
    // memperbarui target verifikasi ke lompatan TERAKHIR dan timer
    // di-reset, sehingga verifikasi jatuh 1,5 dtk sesudah upaya
    // terakhir (bukan pertama). Dulu penjaga tunggal membuang
    // panggilan berikutnya: dalam rentetan, lompatan ke-2+ tidak
    // pernah terverifikasi sama sekali.
    // Ronde 8092 D1 (R6): catat juga posisi pemain saat lompatan
    // dilakukan — pemeriksaan nanti membedakan "kunci berpindah"
    // dari "trek tujuan benar-benar termuat".
    final armedGen = gen ?? _playGen;
    _verifyTarget.update(
      from: fromKey.toString(),
      to: toKey.toString(),
      whatLabel: what,
      now: DateTime.now(),
      positionMs: _activePlayer.position.inMilliseconds,
    );
    _verifyFromTrackKey = fromKey;
    _verifyToTrackKey = toKey;
    _verifyGen = armedGen;
    _armAdvanceVerifyTimer(AdvanceVerifyTarget.delay, loadRecheck: false);
  }

  void _cancelAdvanceVerify() {
    _advanceVerifyTimer?.cancel();
    _advanceVerifyTimer = null;
    _verifyTarget.clear();
    _verifyFromTrackKey = null;
    _verifyToTrackKey = null;
    _verifyGen = null;
  }

  /// Ronde 8092 D1 (R6): persenjatai timer verifikasi lompat. Dengan
  /// [loadRecheck] true ini adalah pemeriksaan kemajuan muat susulan
  /// (satu kali per target, lihat _verifyTarget.tryArmLoadRecheck).
  void _armAdvanceVerifyTimer(Duration delay, {required bool loadRecheck}) {
    _advanceVerifyTimer?.cancel();
    _advanceVerifyTimer = Timer(delay, () async {
      final what = _verifyTarget.what;
      final fromKey = _verifyFromTrackKey;
      final toKey = _verifyToTrackKey;
      final armedGen = _verifyGen;
      final positionAtJumpMs = _verifyTarget.positionAtJumpMs ?? 0;
      if (!loadRecheck) {
        _verifyTarget.clear();
        _verifyFromTrackKey = null;
        _verifyToTrackKey = null;
        _verifyGen = null;
      }
      if (armedGen != null && armedGen != _playGen) {
        _verifyTarget.clear();
        _verifyFromTrackKey = null;
        _verifyToTrackKey = null;
        _verifyGen = null;
        return;
      }
      if (fromKey == null || toKey == null || what == null) return;
      // Ronde 8087 (keputusan 7): verifikasi membaca PEMAIN, bukan hanya
      // mesin — pengembalian buta `if (_xfMode) return;` DICABUT.
      // Kunci periode pemain dibaca lewat _sourceTracks[currentIndex]
      // (indeks valid saja); crossfade tak punya periode yang bisa
      // dibaca (playerKey null) sehingga jalurnya kunci mesin + cek
      // parkir pemain aktif. Tabel kebenaran: advanceVerified(...) di
      // repeat_detector.dart (murni, teruji unit).
      if (engine.current == null) return;
      // Ronde 8092 D2 (R8c): penjaga ini kini membaca SEBAB jeda,
      // bukan playing mentah — sesudah berhenti-otomatis, !playing
      // BUKAN jeda disengaja pengguna, jadi verifikasi/eskalasi
      // berjalan; jeda user/system tetap mengembalikan dini persis
      // seperti perilaku lama.
      if (advanceVerifyBlockedByPause(
        playing: _activePlayer.playing,
        completed:
            _activePlayer.processingState == ProcessingState.completed,
        cause: _lastPauseCause,
      )) {
        return; // jeda disengaja pengguna — jangan dioverride
      }
      String? playerKey;
      var playerParkedAtEnd = false;
      if (_xfMode) {
        final dur = _activePlayer.duration;
        if (dur != null && dur.inMilliseconds > 0) {
          playerParkedAtEnd =
              _activePlayer.position.inMilliseconds >=
              dur.inMilliseconds - RepeatDetector.parkToleranceMs;
        }
      } else {
        final idx = _activePlayer.currentIndex;
        if (idx != null && idx >= 0 && idx < _sourceTracks.length) {
          playerKey = _sourceTracks[idx].key.toString();
          if (_sourceTracks[idx].key == fromKey) {
            final dur = _activePlayer.duration ?? _sourceTracks[idx].duration;
            if (dur != null && dur.inMilliseconds > 0) {
              playerParkedAtEnd =
                  _activePlayer.position.inMilliseconds >=
                  dur.inMilliseconds - RepeatDetector.parkToleranceMs;
            }
          }
        }
      }
      final verified = advanceVerified(
        playerKey: playerKey,
        engineKey: engine.current?.key.toString(),
        fromKey: fromKey.toString(),
        playerParkedAtEnd: playerParkedAtEnd,
      );
      if (verified) {
        // Ronde 8092 D1 (R6): kunci berpindah saja TIDAK cukup —
        // bila kunci sudah di toKey tetapi trek tujuan belum
        // menunjukkan kemajuan muat (loading/buffering dan posisi
        // tidak melebihi posisi saat lompatan dilakukan), jangan
        // nyatakan terverifikasi.
        final keyAtTarget = playerKey == toKey.toString() ||
            engine.current?.key == toKey;
        final noLoadProgress = loadProgressStalled(
          keyAtTarget: keyAtTarget,
          loadingOrBuffering:
              _activePlayer.processingState == ProcessingState.loading ||
              _activePlayer.processingState == ProcessingState.buffering,
          positionMs: _activePlayer.position.inMilliseconds,
          positionAtJumpMs: positionAtJumpMs,
        );
        if (noLoadProgress && !loadRecheck) {
          // Persenjatai ulang verifikasi yang sama SATU kali.
          if (_verifyTarget.tryArmLoadRecheck() ||
              !_verifyTarget.loadRearmed) {
            _verifyTarget.fromKey = fromKey.toString();
            _verifyTarget.toKey = toKey.toString();
            _verifyTarget.what = what;
            _verifyTarget.lastAttemptAt = DateTime.now();
            _verifyTarget.positionAtJumpMs = positionAtJumpMs;
            _verifyTarget.loadRearmed = true;
            _verifyFromTrackKey = fromKey;
            _verifyToTrackKey = toKey;
            _armAdvanceVerifyTimer(
              AdvanceVerifyTarget.loadRecheckDelay,
              loadRecheck: true,
            );
            return;
          }
          return;
        }
        if (noLoadProgress && loadRecheck) {
          // Pemeriksaan kedua tetap tanpa kemajuan muat → eskalasi
          // dengan penanda muat (jatuh ke blok eskalasi di bawah).
          _verifyTarget.clear();
          _verifyFromTrackKey = null;
          _verifyToTrackKey = null;
          _verifyGen = null;
          Observability.instance.log(
            'eskalasi-lompat',
            '$what: kunci sudah di tujuan tetapi tanpa-kemajuan-muat pada pemeriksaan kedua — lompat paksa ke sambungan',
          );
          try {
            await jumpTo(toKey, preserveSleepTimer: true);
            _startPlaybackAsync(_activePlayer);
          } catch (_) {}
          return;
        }
        if (loadRecheck) {
          _verifyTarget.clear();
          _verifyFromTrackKey = null;
          _verifyToTrackKey = null;
          _verifyGen = null;
        }
        return; // sudah berpindah (versi pemain) + muat terbukti maju
      }
      if (loadRecheck) {
        _verifyTarget.clear();
        _verifyFromTrackKey = null;
        _verifyToTrackKey = null;
        _verifyGen = null;
      }
      Observability.instance.log(
        'eskalasi-lompat',
        '$what: trek tak berpindah 1,5 dtk sesudah upaya maju — lompat paksa ke sambungan',
      );
      try {
        // Eskalasi MEMPERBAIKI lompatan yang sudah diperintah — bukan
        // aksi memilih trek baru: timer tidur tidak boleh batal
        // karenanya (Ronde 8063).
        await jumpTo(toKey, preserveSleepTimer: true);
        _startPlaybackAsync(_activePlayer);
      } catch (_) {}
    });
  }

  /// Coba lagi isi ulang Putar Otomatis (tombol di layar Antrian, v4.3).
  Future<void> retryAutoplayRefill() => _maybeRefill(force: true);

  Future<void> _extendSourceToQueue({int? gen}) async {
    if (_stopped || _xfMode) return; // jalur crossfade tidak memakai sumber gabungan
    if (_extendingWindow) {
      _extendPendingQueue = true;
      _extendPendingQueueGen = gen;
      return;
    }
    final src = _source;
    if (src == null || _sourceTracks.isEmpty) return;
    final entryGen = gen ?? _playGen;
    if (gen != null && gen != _playGen) return;
    final full = engine.fullQueue;
    // Ujung jendela lewat kunci (lihat _onIndexChanged) — bukan _windowStart.
    final lastIdx = engine.fullIndexOf(_sourceTracks.last.key);
    if (lastIdx < 0) return;
    final loadedEnd = lastIdx + 1;
    if (loadedEnd < full.length && full.length - loadedEnd <= 60) {
      final more = full.sublist(loadedEnd);
      await _appendWindowTracks(more, src: src, entryGen: entryGen, gen: gen);
    }
  }

  Future<void> _appendWindowTracks(
    List<Track> more, {
    required ConcatenatingAudioSource src,
    required int entryGen,
    int? gen,
  }) async {
    if (more.isEmpty) return;
    _extendingWindow = true;
    try {
      for (final t in more) {
        final mutBefore = _tailMutVersion;
        if (_stopped ||
            _xfMode ||
            !identical(_source, src) ||
            entryGen != _playGen ||
            (gen != null && gen != _playGen)) {
          Observability.instance.log(
            'muat-dibatalkan-generasi',
            'perluasan jendela dihentikan — generasi ${gen ?? entryGen} kalah oleh $_playGen',
          );
          return;
        }
        try {
          final child = await _childFor(
            t,
            stillWanted: () =>
                !_stopped &&
                !_xfMode &&
                identical(_source, src) &&
                entryGen == _playGen &&
                (gen == null || gen == _playGen) &&
                _tailMutVersion == mutBefore,
          );
          if (_stopped ||
              _xfMode ||
              !identical(_source, src) ||
              entryGen != _playGen ||
              (gen != null && gen != _playGen) ||
              _surgicalApplying) {
            return;
          }
          final lastIdxNow = _sourceTracks.isEmpty
              ? -1
              : engine.fullIndexOf(_sourceTracks.last.key);
          final fullNow = engine.fullQueue;
          if (_tailMutVersion != mutBefore ||
              lastIdxNow < 0 ||
              lastIdxNow + 1 >= fullNow.length ||
              fullNow[lastIdxNow + 1].key != t.key ||
              (_sourceTracks.any((x) => x.key == t.key) &&
                  fullNow.where((x) => x.key == t.key).length == 1)) {
            return;
          }
          await src.add(child);
          if (_stopped || _xfMode || !identical(_source, src)) {
            return;
          }
          _sourceTracks.add(t);
        } catch (_) {
          break;
        }
      }
    } finally {
      _extendingWindow = false;
      _drainPendingWindowExtend();
    }
  }

  void _drainPendingWindowExtend() {
    if (_stopped || _xfMode) {
      _extendPendingQueue = false;
      _extendPendingQueueGen = null;
      _extendPendingWindow = false;
      return;
    }
    final runQueue = _extendPendingQueue;
    final pendingGen = _extendPendingQueueGen;
    final runWindow = _extendPendingWindow;
    _extendPendingQueue = false;
    _extendPendingQueueGen = null;
    _extendPendingWindow = false;
    if (runQueue && (pendingGen == null || pendingGen == _playGen)) {
      unawaited(_extendSourceToQueue(gen: pendingGen));
    }
    if (runWindow) {
      unawaited(_maybeExtendWindow(_currentFullIndex));
    }
  }

  // ---------------- jalur crossfade (F2, ) ----------------
  /// Kepala antrean efektif (null bila kosong).
  Track? get _xfHead =>
      engine.effectiveQueue.isEmpty ? null : engine.effectiveQueue.first;

  void _ensureXfMonitor() {
    if (_stopped) return;
    _xfMonitorTimer ??= Timer.periodic(
      const Duration(milliseconds: 200),
      (_) => _xfTick(),
    );
  }

  void _stopXfMonitor() {
    _xfMonitorTimer?.cancel();
    _xfMonitorTimer = null;
    _xfRampTimer?.cancel();
    _xfRampTimer = null;
    _xfRamping = false;
    _xfPreloaded = null;
    _xfPreloadDegraded = false;
  }

  /// Batalkan preload/ramp yang berjalan (kepala antrean berubah / perintah manual).
  void _xfCancelPreload() {
    _xfPreloadGen++;
    final wasRamping = _xfRamping;
    _xfRampTimer?.cancel();
    _xfRampTimer = null;
    _xfRamping = false;
    _xfRampIncomingKey = null;
    _xfRampGen = null;
    if (_xfPreloaded != null) {
      _idlePlayer.pause();
      _xfPreloaded = null;
      _xfPreloadDegraded = false;
    }
    if (wasRamping) unawaited(_applyVolume());
  }

  /// Hentikan pemain diam sepenuhnya (perintah manual membatalkan urutan crossfade).
  Future<void> _xfResetPlayers() async {
    _xfCancelPreload();
    try {
      await _idlePlayer.stop();
    } catch (_) {
      /* pemain diam memang boleh kosong */
    }
    _playerOwners.remove(_idlePlayer);
  }

  /// Memutar satu trek di pemain aktif (jalur crossfade): sumber tunggal,
  /// tanpa sumber gabungan. [initialPosition] dipakai handoff batas-mode.
  ///
  /// [gen] (Ronde 8054): generasi perintah putar pemanggil. Jalur ini dulu
  /// TIDAK punya titik komit generasi (jalur gapless punya, di _buildSource):
  /// invokasi yang resolusinya selesai belakangan tetap memasang sumber &
  /// berbunyi. Terbukti di emulator pada APK rilis: ketukan berurutan pada
  /// mode crossfade berbunyi satu-satu mengikuti urutan ketuk sampai
  /// ketukan terakhir — gejala persis laporan pemilik 2026-11-11. Kini
  /// generasi diperiksa ulang sesudah resolusi (sebelum menyentuh pemutar,
  /// pola yang sama dengan verifikasi ulang _xfPreload) dan sekali lagi
  /// tepat sebelum play() — tanpa jeda await di antara periksa & perintah,
  /// jadi tidak ada celah sela. Pemanggil internal tanpa generasi
  /// (lompat/ramp/handoff mode) perilakunya tidak berubah.
  Future<void> _xfPlayCurrent(
    Track t, {
    Duration initialPosition = Duration.zero,
    int? gen,
    bool honorDoor = true,
    bool autoplay = true,
  }) async {
    // Ronde Bedah Sesi + Change 4: pemain + generasi DISEMATKAN
    // di pintu masuk sebelum gerbang pintu maupun await pertama.
    final suppressProbationCutPlayback = _probationCutPending;
    final player = _activePlayer;
    final pinnedGen = _playGen;
    bool superseded() =>
        _stopped ||
        (gen != null && gen != _playGen) ||
        pinnedGen != _playGen ||
        player != _activePlayer ||
        t.key != engine.current?.key;
    if (superseded()) return;
    final effectiveHonorDoor = honorDoor && gen == null;
    if (_shouldCutLadderAtDoor(t,
        honorDoor: effectiveHonorDoor, via: 'crossfade')) {
      final capAgeSec =
          DateTime.now().difference(_lastNetworkRejectAt!).inSeconds;
      Observability.instance.log(
        'tangga-dipotong-di-pintu',
        '"${t.title}" jalur=crossfade (umur cap $capAgeSec dtk)',
      );
      unawaited(
        _onPlayerError(
          _AttributedError(
            StateError('tangga dipotong di pintu — vonis suspect segar'),
            trackKey: t.key.toString(),
            gen: pinnedGen,
            isDoorCut: true,
            userCommand: gen != null,
          ),
        ),
      );
      return;
    }
    final effectiveInitialPos = initialPosition > Duration.zero
        ? initialPosition
        : (_recovering &&
                _pendingRestoreSeek != null &&
                _pendingRestoreSeek! > Duration.zero &&
                _lastCommittedSourceKey == t.key.toString()
            ? _pendingRestoreSeek!
            : Duration.zero);
    // Ronde 8104 (X1): jendela pemasangan dibuka — detektor ulang
    // ditahan selama resolusi + pemasangan (lihat [_xfInstallSince]).
    _xfInstallSince = DateTime.now();
    _xfInstallGen = pinnedGen;
    try {
    await _xfResetPlayers();
    if (superseded()) return;
    _xfPreloadFailedKey = null;
    // Ronde 8105 (B-P1): anggaran coba-ulang ikut dibersihkan — trek
    // ini kini diputar, kegagalan preload-nya sudah lewat.
    _xfPreloadFailedAt = null;
    _xfPreloadRetryCount = 0;
    await _gainFor(t);
    if (superseded()) return;
    Map<TrackKey, StreamInfo?>? winningRecords;
    int? winningServingEpoch;
    var loadedWithInitPos = Duration.zero;
    try {
      await _ladder.run(
        trackKey: t.key,
        attempt: (rung) async {
          if (superseded()) throw const _Superseded();
          if (t.key == engine.current?.key) {
            // Percobaan tangga yang asli atas trek ini membersihkan
            // tanda lahir-dari-potongan: episode muatnya kini asli.
            if (_doorCutCurrentKey == t.key.toString()) {
              _doorCutCurrentKey = null;
            }
            final ap = _activePlayer;
            _attemptClock.start(
              t.key.toString(),
              DateTime.now(),
              positionMs: ap.position.inMilliseconds,
              bufferedPositionMs: ap.bufferedPosition.inMilliseconds,
            );
          }
          final records = <TrackKey, StreamInfo?>{};
          winningRecords = records;
          winningServingEpoch = _formatBook.servingEpoch;
          final child = await _ladder.childFor(
            t,
            rung,
            strict: true,
            stillWanted: () => !superseded(),
            onChildFormat: (info) => records[t.key] = info,
          );
          if (superseded()) throw const _Superseded(); // titik komit generasi
          _playerOwners[player] = (trackKey: t.key.toString(), gen: pinnedGen);
          final loadInitPos =
              (_pendingLoadSeekKey == t.key.toString() &&
                  _pendingLoadSeekPos != null)
              ? _pendingLoadSeekPos!
              : effectiveInitialPos;
          // Situs crossfade TIDAK dibungkus
          // trackedInstall — terbukti di bangku bahwa antrean
          // pemasangan pemain keluar bukan
          // mekanisme penyakitnya di mode ini, dan penantian
          // penyelesaiannya justru mengimpor perubahan keadaan
          // yang tidak ada di garis waktu perangkat. Hanya
          // situs gapless (_buildSource) yang terbungkus.
          await _runPlayerLoad(
            player,
            () => player.setAudioSource(
              child,
              initialPosition: loadInitPos,
            ),
          );
          loadedWithInitPos = loadInitPos;
          _sourceBuiltThisProcess = true;
        },
        isAbortError: isLadderAbortError,
        onRungFailed: (rung, e, st) {
          if (shouldSkipRungFailureCap(
            isInterruption: isInterruptionError(e),
            isAbort: e is _Superseded || e is DirectSuperseded,
            superseded: superseded(),
            trackMatchesCurrent: t.key == engine.current?.key,
          )) {
            return;
          }
          // Ketiadaan aliran muxed adalah fakta katalog/format lokal,
          // dan penolakan pada konteks rentang-tengah/seek pasca-komit
          // (trek yang sudah berbunyi) bukan gangguan jaringan sesi —
          // jangan menodai networkSuspect agar lagu berikutnya tidak
          // terpotong di pintu (seragam dengan _noteDirectRejected).
          final isMidStreamCtx = _isPostCommitMidStreamContext(t.key.toString());
          if (isMuxedUnavailableError(e)) {
            _ladder.markMuxedUnavailable(t.key);
          } else if (!isMidStreamCtx &&
              !_isTrackSpecificRungFailure(t.key, rung, e)) {
            // Ronde Bedah Sesi: anak tangga gugur (gangguan jaringan sejati) =
            // cap kegagalan jaringan untuk fail-fast loading.
            _noteNetworkCap();
          }
          _attemptClock.event(DateTime.now());
          if (rung == LoadLadder.rungAdaptiveUri &&
              _resolvedDirect[t.key] == true) {
            _noteDirectRejected(t);
          }
          Observability.instance.log(
            'crossfade-tangga-gagal',
            'anak ${rung + 1}/${LoadLadder.rungCount} (${LoadLadder.rungLabel(rung)}) untuk "${t.title}": ${_ladderFailureDetail(e, st)}',
          );
        },
      );
    } on DirectSuperseded {
      return; // dibuang dari antrean resolusi: sudah dikalahkan
    } on _Superseded {
      return; // dikalahkan sebelum menyentuh pemutar: senyap, bukan galat
    } catch (e) {
      if (isInterruptionError(e)) return;
      if (superseded()) return;
      rethrow;
    }
    // Ronde 8097: komit laporan format percobaan pemenang tangga.
    final wonXf = winningRecords;
    if (wonXf != null) {
      _commitAttemptFormats(wonXf, 'tangga',
          servingEpochAtStart: winningServingEpoch);
    }
    if (superseded()) return;
    _resetFailuresOnCommittedKey(t.key.toString());
    if (_attemptClock.isActive && _attemptClock.key == t.key.toString()) {
      _attemptClock.repin(
        positionMs: effectiveInitialPos.inMilliseconds,
        bufferedPositionMs: player.bufferedPosition.inMilliseconds,
      );
    }
    await player.setLoopMode(
      engine.repeat == RepeatMode.one ? LoopMode.one : LoopMode.off,
    );
    await _applyVolume();
    if (superseded()) return; // ketukan lebih baru tiba saat memasang
    final tKeyStr = t.key.toString();
    var appliedInitPos = effectiveInitialPos;
    if (_pendingLoadSeekKey == tKeyStr && _pendingLoadSeekPos != null) {
      final targetSeek = _pendingLoadSeekPos!;
      appliedInitPos = targetSeek;
      _clearPendingLoadSeek();
      if (!shouldSkipRedundantPostLoadSeek(
            targetSeek: targetSeek,
            loadedWithInitPos: loadedWithInitPos,
            playerPosition: player.position,
          ) &&
          (player.position - targetSeek).abs() >
              const Duration(milliseconds: 500)) {
        try {
          await player.seek(targetSeek);
        } catch (_) {}
      }
      if (superseded()) return;
    } else {
      if (_pendingLoadSeekKey != tKeyStr) _clearPendingLoadSeek();
      if (effectiveInitialPos > Duration.zero &&
          (player.position - effectiveInitialPos).abs() >
              const Duration(milliseconds: 1500)) {
        try {
          await player.seek(effectiveInitialPos);
        } catch (_) {}
        if (superseded()) return;
      }
    }
    final userPausedCommand =
        gen != null && _lastPauseCause == PauseCause.user && !_playIntentActive;
    if (!suppressProbationCutPlayback && autoplay && !userPausedCommand) {
      unawaited(
        _activePlayer.play().catchError((Object e, StackTrace st) {
          if (isInterruptionError(e)) return;
          Observability.instance.log('putar-gagal', describeError(e, st));
          if (!superseded() && _activePlayer == player) {
            _dispatchPlayerStreamError(player, e);
          }
        }),
      );
    } else if ((!autoplay || userPausedCommand) && _activePlayer.playing) {
      await _activePlayer.pause();
    }
    // Ronde 8103 (C2): trek ini yang berbunyi di jalur crossfade —
    // nilai ulang suara Visualizer-normalisasi untuk provider-nya.
    _refreshNormalizationVisWant();
    _trackStartedAt = DateTime.now();
    _trackStartedKey = t.key;
    final landedPos = player.position > appliedInitPos
        ? player.position
        : appliedInitPos;
    _lastPosition = landedPos;
    _lastPositionFromPostCommitIdle = false;
    _healthyBaselinePos = landedPos;
    _seedCommittedPosition(tKeyStr, landedPos);
    _sourceBuiltThisProcess = true;
    // Ronde 8104 (X1): sumber baru terpasang & berbunyi — jendela
    // pemasangan ditutup; sampel pemain kini sungguh milik trek ini.
    _xfInstallSince = null;
    _xfInstallGen = null;
    final dNow = _activePlayer.duration;
    if (dNow != null) _attributeDuration(dNow);
    _ensureXfMonitor();
    // Ronde C4: titik masuk pemain pendatang jalur crossfade
    // (_xfPlayCurrent) — rencana potong + kepala trek ini.
    unawaited(_silenceOnTrackStarted(t));
    unawaited(_autoEqOnTrackStarted(t));
    } finally {
      if (_xfInstallGen == pinnedGen) {
        _xfInstallSince = null;
        _xfInstallGen = null;
      }
    }
  }

  /// Satu detak monitor (200 ms): preload trek berikutnya lebih awal, lalu
  /// mulai ramp saat lagu berjalan mendekati akhir.
  void _xfTick() {
    if (!_xfMode || engine.current == null) return;
    final active = _activePlayer;
    if (!active.playing || _xfRamping) return;
    final durRaw = active.duration;
    if (durRaw == null || durRaw == Duration.zero) return;
    // Ronde C4: monitor crossfade memakai AKHIR EFEKTIF (awal ekor
    // potong trek berjalan) sebagai dasar hitung sisa ramp.
    final dur = _silenceEffectiveDuration(durRaw);
    final remaining = dur - active.position;
    // Kepala antrean berubah → preload lama batal (lagu itu tak lagi berikutnya).
    if (_xfPreloaded != null) {
      final head = _xfHead;
      if (head == null || head.key != _xfPreloaded!.key) _xfCancelPreload();
    }
    if (engine.repeat == RepeatMode.one) return; // loop ditangani pemutar
    final head = _xfHead;
    if (head == null) {
      if (engine.autoplayActive) unawaited(_maybeRefill());
      return;
    }
    final rampMs = (crossfadeSecs * 1000).round();
    if (_xfPreloaded == null) {
      if (networkSuspect || _recoveryOrPendingOwnsCurrentGen) return;
      // Preload 10 detik LEBIH AWAL dari jendela ramp: resolusi + buffering
      // butuh waktu; preload yang baru dimulai di batas ramp pasti telat.
      if (_xfPreloadFailedKey != head.key) {
        if (remaining.inMilliseconds <= rampMs + 10000) {
          unawaited(_xfPreload(head));
        }
      } else {
        // Ronde 8105 (B-P1): preload kepala ini PERNAH gagal — coba
        // lagi terjadwal (bukan sekali-seumur-hidup): badai 403
        // transien sembuh dengan jeda, dan batas tanpa preload =
        // panjat tangga penuh dalam keheningan (bangku 8105 §2: 25 dtk).
        // Anggaran & syarat di [preloadRetryDue] (maks 3/kepala,
        // ≥4 dtk sejak gagal, sisa ≥ ramp+2 dtk).
        final now = DateTime.now();
        if (preloadRetryDue(
          failedKey: _xfPreloadFailedKey,
          headKey: head.key,
          retryCount: _xfPreloadRetryCount,
          msSinceFailure: _xfPreloadFailedAt == null
              ? null
              : now.difference(_xfPreloadFailedAt!).inMilliseconds,
          remainingMs: remaining.inMilliseconds,
          rampMs: rampMs,
        )) {
          _xfPreloadFailedKey = null;
          _xfPreloadRetryCount++;
          Observability.instance.log(
            'crossfade-preload-coba-lagi',
            '"${head.title}": coba-ulang preload ke-$_xfPreloadRetryCount '
                '(sisa ${remaining.inMilliseconds} mdtk)',
          );
          unawaited(_xfPreload(head));
        }
      }
      return;
    }
    // Ronde 8059: preload terdegradasi (hanya selamat di anak cadangan)
    // TIDAK diramp — treknya mulai sebagai potong biasa lewat
    // _xfAdvanceAfterEnd → _xfPlayCurrent saat trek berjalan berakhir.
    if (remaining.inMilliseconds <= rampMs && !_xfPreloadDegraded) {
      _xfStartRamp();
      // Paket C Butir 3: ramp yang sungguh dimulai dari sisa berbasis
      // AKHIR EFEKTIF (dur < durRaw) berarti ekor trek berjalan
      // terpotong oleh transisi ini — terbitkan baris potong-hening
      // ekornya (format persis jalur gapless), sekali per instans.
      // Emisi hanya di titik komitmen ini: sesudah _xfStartRamp
      // terbukti berjalan (_xfRamping), bukan setiap detak, bukan
      // untuk preload terdegradasi (cabang ini sudah mengecualikannya),
      // bukan mode repeat-one (sudah kembali di atas). Klaim di mesin
      // yang memutuskan sekali-per-instans + sahnya ekor; kegagalan
      // klaim (null) tidak mengubah putar sama sekali.
      if (_xfRamping && dur < durRaw) {
        final tailLog =
            _silenceEngine.claimCrossfadeTailLog(durRaw.inMilliseconds);
        if (tailLog != null) {
          Observability.instance.log('potong-hening', tailLog);
        }
      }
    }
  }

  Future<void> _xfPreload(Track next) async {
    if (_stopped ||
        _xfPreloaded != null ||
        _xfRamping ||
        networkSuspect ||
        _recoveryOrPendingOwnsCurrentGen) {
      return;
    }
    if (_xfPreloadInFlightKey != null) return; // satu preload pada satu waktu
    final entryToken = _playGen;
    final preloadGen = _xfPreloadGen;
    bool preloadSuperseded() =>
        _stopped ||
        entryToken != _playGen ||
        preloadGen != _xfPreloadGen ||
        _xfHead?.key != next.key ||
        _recoveryOrPendingOwnsCurrentGen;
    _xfPreloadInFlightKey = next.key;
    try {
      await _gainFor(next);
      if (preloadSuperseded()) return;
      final firstRung = _ladder.effectiveRungFor(next.key);
      var wonRung = firstRung;
      Map<TrackKey, StreamInfo?>? winningRecords;
      int? winningServingEpoch;
      await _ladder.run(
        trackKey: next.key,
        attempt: (rung) async {
          if (preloadSuperseded()) {
            throw const _Superseded();
          }
          final records = <TrackKey, StreamInfo?>{};
          winningRecords = records;
          winningServingEpoch = _formatBook.servingEpoch;
          final child = await _ladder.childFor(
            next,
            rung,
            strict: true,
            stillWanted: () => !preloadSuperseded(),
            onChildFormat: (info) => records[next.key] = info,
          );
          if (preloadSuperseded()) {
            throw const _Superseded();
          }
          _playerOwners[_idlePlayer] = (
            trackKey: next.key.toString(),
            gen: entryToken,
          );
          await _runPlayerLoad(
            _idlePlayer,
            () => _idlePlayer.setAudioSource(child),
          );
          wonRung = rung;
        },
        isAbortError: isLadderAbortError,
        onRungFailed: (rung, e, st) {
          if (isInterruptionError(e) ||
              e is _Superseded ||
              e is DirectSuperseded ||
              preloadSuperseded()) {
            return;
          }
          Observability.instance.log(
            'crossfade-preload-tangga-gagal',
            'anak ${rung + 1}/${LoadLadder.rungCount} (${LoadLadder.rungLabel(rung)}) untuk "${next.title}": ${_ladderFailureDetail(e, st)}',
          );
        },
      );
      if (preloadSuperseded()) return;
      final wonPreload = winningRecords;
      if (wonPreload != null) {
        _commitAttemptFormats(wonPreload, 'preload',
            servingEpochAtStart: winningServingEpoch,
            replacesSoundingChild: false);
      }
      await _idlePlayer.setVolume(0);
      if (preloadSuperseded()) return;
      _xfPreloaded = next;
      unawaited(_autoEqOnTrackStarted(next, idleOnly: true));
      _xfPreloadDegraded =
          wonRung != firstRung && !_ladder.lastRunRecoveredToAdaptive;
      if (_xfPreloadDegraded) {
        Observability.instance.log(
          'crossfade-preload-degradasi',
          '"${next.title}": sumber langsung gagal di tingkat pemain; selamat di anak ${wonRung + 1} (${LoadLadder.rungLabel(wonRung)}) — transisi jadi potong biasa',
        );
      }
    } on _Superseded {
      return;
    } on DirectSuperseded {
      return;
    } catch (e) {
      if (isInterruptionError(e)) return;
      if (_xfPreloadFailedKey != next.key) _xfPreloadRetryCount = 0;
      _xfPreloadFailedKey = next.key;
      _xfPreloadFailedAt = DateTime.now();
      Observability.instance.log(
        'crossfade-preload-gagal',
        '"${next.title}": $e',
      );
    } finally {
      if (_xfPreloadInFlightKey == next.key) _xfPreloadInFlightKey = null;
    }
  }

  void _xfStartRamp() {
    final next = _xfPreloaded;
    // Ronde 8059: ramp tidak pernah dimulai untuk preload terdegradasi
    // (penjaga kedua sesudah _xfTick — situs panggil lain pun aman).
    if (next == null || _xfRamping || _xfPreloadDegraded) return;
    final active = _activePlayer;
    final dur = active.duration;
    if (dur == null || dur == Duration.zero) return;
    final remainingSecs = (dur - active.position).inMilliseconds / 1000.0;
    // Bila preload telat, ramp dipadatkan ke sisa waktu (min 0,5 dtk).
    _xfRampSecs = remainingSecs.clamp(0.5, crossfadeSecs);
    final gainOut = _gainFactor(engine.current);
    final gainIn = _gainFactor(next);
    final outgoing = active;
    final incoming = _idlePlayer;
    _xfRamping = true;
    _xfRampStart = DateTime.now();
    _xfRampIncomingKey = next.key;
    _xfRampGen = _playGen;
    incoming.setVolume(0);
    incoming.play();
    Observability.instance.log(
      'crossfade-mulai',
      '"${engine.current?.title}" → "${next.title}" (${_xfRampSecs.toStringAsFixed(1)} dtk)',
    );
    _xfRampTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final t =
          DateTime.now().difference(_xfRampStart).inMilliseconds /
          1000.0 /
          _xfRampSecs;
      if (t >= 1) {
        unawaited(_xfFinishRamp());
        return;
      }
      final v = crossfadeVolumes(t);
      outgoing.setVolume(
        _masterVolume * _sleepFade * _drivingVolume * gainOut * v.outgoing,
      );
      incoming.setVolume(
        _masterVolume * _sleepFade * _drivingVolume * gainIn * v.incoming,
      );
    });
  }

  /// Ronde 8106: siarkan ulang keadaan dari pemain aktif BARU
  /// sesudah penanda aktif dibalik di jalur komit crossfade.
  ///
  /// DIBUAT UNTUK: tombol putar/jeda (Player + mini-player)
  /// membaca playbackState handler — keadaan terbit harus
  /// selalu milik pemain yang sungguh berbunyi. LOGIKA:
  /// play milik pemain masuk terbuang pendengar peristiwa
  /// (saat itu ia masih pemain diam), pause milik pemain
  /// keluar disiarkan (saat itu ia masih aktif), lalu
  /// penanda dibalik tanpa peristiwa baru; pemain masuk
  /// yang sumbernya sudah terbuffer penuh bisa lama tak
  /// mengeluarkan peristiwa susulan, jadi siaran jeda itu
  /// menetap (temuan HP atas 8105; tertangkap di bangku
  /// 8106 §2.5: state terbit PAUSED ≥2,3 dtk di komit
  /// ramp sementara trek masuk berbunyi). Siaran ulang
  /// dari potret pemain aktif baru — pola yang sama
  /// dengan setNotificationLiked — menutup balapan itu
  /// secara deterministik. HASIL: sesudah tiap komit,
  /// keadaan terbit = keadaan pemain aktif sebenarnya.
  void _xfRebroadcastAfterFlip() {
    final p = _activePlayer;
    playbackState.add(_transformState(p.playbackEvent, p));
    Observability.instance.log(
      'transisi-siar-ulang',
      'pemain aktif baru: playing=${p.playing} '
          'proses=${p.processingState.name}',
    );
  }

  Future<void> _xfFinishRamp() async {
    _xfRampTimer?.cancel();
    _xfRampTimer = null;
    final next = _xfPreloaded;
    if (next == null) {
      _xfRamping = false;
      _xfRampIncomingKey = null;
      _xfRampGen = null;
      return;
    }
    // Penjaga terpadu komit ramp: kepala berubah,
    // RepeatMode.one, generasi berganti, kunci masuk salah, atau pemain masuk
    // mati — batalkan ramp, nolkan pemain masuk, dan pulihkan volume keluar.
    final incoming0 = _idlePlayer;
    final headChanged = _xfHead?.key != next.key;
    final repeatOne = engine.repeat == RepeatMode.one;
    final genStale = _xfRampGen != null && _xfRampGen != _playGen;
    final keyStale =
        _xfRampIncomingKey != null && _xfRampIncomingKey != next.key;
    final incomingDead =
        incoming0.processingState == ProcessingState.idle &&
        !incoming0.playing;
    if (headChanged || repeatOne || genStale || keyStale || incomingDead) {
      final outgoing0 = _activePlayer;
      await incoming0.pause();
      await incoming0.setVolume(0);
      _xfPreloaded = null;
      _xfPreloadDegraded = false;
      _xfRamping = false;
      _xfRampIncomingKey = null;
      _xfRampGen = null;
      await outgoing0.setVolume(_volumeFor(engine.current));
      Observability.instance.log(
        'crossfade-komit-dibatalkan',
        '"${next.title}": ${headChanged ? 'kepala antrean berubah di tengah ramp' : repeatOne ? 'mode ulang-satu aktif di tengah ramp' : genStale ? 'generasi perintah sudah berganti sejak ramp mulai' : keyStale ? 'kunci masuk bukan lagi yang dipasang ramp ini' : 'pemain masuk mati selama ramp (idle, tidak berbunyi)'} — ramp dibatalkan, trek keluar lanjut',
      );
      return;
    }
    final rampGen = _xfRampGen;
    _xfRampIncomingKey = null;
    _xfRampGen = null;
    final prev = engine.current;
    final outgoing = _activePlayer;
    final incoming = _idlePlayer;
    await incoming.setVolume(
      _masterVolume * _sleepFade * _drivingVolume * _gainFactor(next),
    );
    await outgoing.pause();
    if (rampGen != null && rampGen != _playGen) {
      await incoming.pause();
      await incoming.setVolume(0);
      await outgoing.setVolume(_volumeFor(engine.current));
      _xfPreloaded = null;
      _xfPreloadDegraded = false;
      _xfRamping = false;
      return;
    }
    _xfActiveB = !_xfActiveB;
    _playerOwners[_activePlayer] = (
      trackKey: next.key.toString(),
      gen: _playGen,
    );
    _xfRebroadcastAfterFlip();
    _xfPreloaded = null;
    _xfPreloadDegraded = false;
    _xfRamping = false;
    if (prev != null) _closeTrackEvent(prev, completed: true);
    final advanced = engine.takeNextForCrossfade();
    if (advanced == null || advanced.key != next.key) {
      Observability.instance.log(
        'crossfade-tukar-gagal',
        'kepala antrean berubah saat tukar',
      );
      return;
    }
    _tailMutVersion++;
    // Ronde 8100: instans preload kini sungguh berbunyi —
    // promosikan catatan tertundanya (bila ada).
    _promotePendingFor(next.key);
    // Ronde 8087 (keputusan 8iii): pertukaran ramp berhasil.
    _logAkhirAlami(prev?.key, next.key, 'crossfade');
    mediaItem.add(_toMediaItem(next));
    _stampTrackStarted(next.key);
    _lastPosition = Duration.zero;
    _healthyBaselinePos = Duration.zero;
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _lastCommittedSourceKey = next.key.toString();
    _lastCommittedTrack = next;
    _clearPendingLoadSeek();
    _resetSeekTrackingOnCommittedKey(next.key.toString());
    if (prev != null && prev.key != next.key) _resetTrackRetryBudget(prev);
    _urlAttempts.remove(next.key.toString());
    _ladderAdvances.remove(next.key.toString());
    _anchorBuildFailedKeys.remove(next.key.toString());
    _emitQueue();
    // Ronde 8103 (C2): trek masuk kini yang berbunyi — suara
    // Visualizer-normalisasi dinilai ulang untuk provider-nya
    // (gainnya sendiri sudah diterapkan ramp dari _gainFactor(next)
    // yang disinkronkan corong komit selama preload).
    _refreshNormalizationVisWant();
    // Ronde C4: tukar ramp selesai — trek pendatang kini berjalan;
    // rencana potong + kepala (posisi ramp masih bisa di dalam
    // kepala untuk kepala yang panjang).
    unawaited(_silenceOnTrackStarted(next));
    unawaited(_autoEqOnTrackStarted(next));
    unawaited(_maybeRefill());
    if (pendingTransitionMode == 'gapless') {
      await _enterGaplessFromCurrent();
    }
  }

  /// Tukar ke preload yang SUDAH TERPASANG sebagai potong biasa
  /// (Ronde 8105, B-P2).
  ///
  /// Bukti bangku 8105 §2: preload terdegradasi yang sudah terpasang
  /// DIBUANG di batas oleh _xfResetPlayers di dalam _xfPlayCurrent,
  /// lalu panjat tangga penuh diulang dalam keheningan — padahal
  /// sumbernya sudah siap di pemain diam. Tukar ini memindahkan
  /// pemain diam (yang memegang sumber) menjadi pemain aktif TANPA
  /// memasang ulang: volume penuh, putar, jeda pemain lama, balik
  /// penanda aktif, bersihkan preload. Ramp tetap TIDAK untuk preload
  /// terdegradasi (aturan lama — potong biasa memang jalurnya);
  /// preload sehat yang belum sempat ramp pun memakai potong ini
  /// bila batas sudah tiba (ramp yang telat lebih buruk dari potong
  /// tepat waktu). Pembukuan akhir meniru _xfFinishRamp — bedanya,
  /// _closeTrackEvent / takeNextForCrossfade / _logAkhirAlami /
  /// mediaItem / _emitQueue SUDAH dilakukan pemanggil di
  /// _xfAdvanceAfterEnd, jadi tidak diulang di sini.
  Future<void> _xfSwapToPreloaded(Track next) async {
    final entryToken = _playGen;
    if (entryToken != _playGen || engine.current?.key != next.key) {
      Observability.instance.log(
        'crossfade-komit-dibatalkan',
        '"${next.title}": kunci berjalan (${engine.current?.key}) bukan lagi kunci tukar ini — tukar dibatalkan',
      );
      return;
    }
    final incoming = _idlePlayer;
    if (incoming.processingState == ProcessingState.idle) {
      _xfPreloaded = null;
      _xfPreloadDegraded = false;
      Observability.instance.log(
        'crossfade-komit-dibatalkan',
        '"${next.title}": pemain preload mati (idle) — jatuh ke bangun sumber baru',
      );
      await _xfPlayCurrent(next);
      return;
    }
    final outgoing = _activePlayer;
    await incoming.setVolume(
      _masterVolume * _sleepFade * _drivingVolume * _gainFactor(next),
    );
    if (entryToken != _playGen || engine.current?.key != next.key) return;
    _startPlaybackAsync(incoming);
    await outgoing.pause();
    _xfActiveB = !_xfActiveB;
    _playerOwners[_activePlayer] = (
      trackKey: next.key.toString(),
      gen: _playGen,
    );
    _xfRebroadcastAfterFlip();
    final wasDegraded = _xfPreloadDegraded;
    _xfPreloaded = null;
    _xfPreloadDegraded = false;
    _promotePendingFor(next.key);
    _stampTrackStarted(next.key);
    _lastPosition = Duration.zero;
    _healthyBaselinePos = Duration.zero;
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _lastCommittedSourceKey = next.key.toString();
    _lastCommittedTrack = next;
    _clearPendingLoadSeek();
    _resetSeekTrackingOnCommittedKey(next.key.toString());
    _urlAttempts.remove(next.key.toString());
    _ladderAdvances.remove(next.key.toString());
    _anchorBuildFailedKeys.remove(next.key.toString());
    Observability.instance.log(
      'crossfade-tukar-preload',
      '"${next.title}": preload terpasang dipakai sebagai potong biasa'
          '${wasDegraded ? ' (terdegradasi — ramp tetap tidak)' : ''}',
    );
    _refreshNormalizationVisWant();
    // Ronde C4: tukar-preload selesai — rencana potong + kepala
    // untuk trek pendatang.
    unawaited(_silenceOnTrackStarted(next));
    unawaited(_autoEqOnTrackStarted(next));
    unawaited(_maybeRefill());
    if (pendingTransitionMode == 'gapless') {
      await _enterGaplessFromCurrent();
    }
  }

  /// Pakai preload terpasang bila ada untuk trek ini, atau putar lewat
  /// tangga penuh seperti biasa (Ronde 8105, B-P2).
  Future<void> _xfUsePreloadedOrPlay(Track next) async {
    if (_xfPreloaded != null && _xfPreloaded!.key == next.key) {
      await _xfSwapToPreloaded(next);
    } else {
      await _xfPlayCurrent(next);
    }
  }

  /// Cadangan akhir trek di jalur crossfade (preload gagal / antrean kosong
  /// saat akhir): lanjut segera tanpa ramp, atau isi ulang dulu bila autoplay.
  Future<void> _xfAdvanceAfterEnd() async {
    // Ronde 8104 (X1): ramp yang sedang berjalan MEMILIKI transisi ini.
    // Peristiwa completed pemain lama yang tiba di jendela ramp/flip
    // tidak boleh menjalankan jalur cadangan — pemasangan ulang trek
    // masuk oleh _xfPlayCurrent membunuh intro yang sedang berbunyi
    // (kejeda + intro mengulang dari 0, laporan pemilik; bukti log
    // semalam 847–851 dan maju-tiga-kali 1682–1688). _xfFinishRamp
    // menyelesaikan pertukarannya sendiri; completed berikutnya
    // (ramp sudah usai) diproses normal. Log ini membuat balapan
    // yang dulu senyap menjadi terhitung di build perbaikan.
    if (_xfRamping) {
      Observability.instance.log(
        'crossfade-ramp-memiliki-transisi',
        'completed pemain lama diabaikan: ramp aktif menuju '
            '"${_xfPreloaded?.title ?? '?'}"',
      );
      return;
    }
    if (engine.repeat == RepeatMode.one) return;
    final entryGen = _playGen;
    final sid = engine.sessionId;
    final prev = engine.current;
    if (engine.effectiveQueue.isNotEmpty) {
      if (prev != null) _closeTrackEvent(prev, completed: true);
      final next = engine.takeNextForCrossfade();
      if (next != null) {
        _tailMutVersion++;
        // Ronde 8087 (keputusan 8iii): benar-benar maju di jalur akhir.
        _logAkhirAlami(prev?.key, next.key, 'crossfade');
        mediaItem.add(_toMediaItem(next));
        _emitQueue();
        // Ronde 8105 (B-P2): preload terpasang dipakai, bukan dibuang.
        await _xfUsePreloadedOrPlay(next);
      }
      return;
    }
    if (engine.autoplayActive && engine.starvedAtEnd) {
      await _maybeRefill(force: true);
      if (shouldAbortAfterRefill(
        xfMode: _xfMode,
        entryGen: entryGen,
        currentGen: _playGen,
        entrySessionId: sid,
        currentSessionId: engine.sessionId,
        entryKey: prev?.key,
        currentKey: engine.current?.key,
        repeat: engine.repeat,
        ramping: _xfRamping,
        stillCompleted:
            _activePlayer.processingState == ProcessingState.completed,
      )) {
        return;
      }
      if (engine.effectiveQueue.isNotEmpty) {
        if (prev != null) _closeTrackEvent(prev, completed: true);
        final next = engine.takeNextForCrossfade();
        if (next != null) {
          _tailMutVersion++;
          // Ronde 8087 (keputusan 8iii): benar-benar maju sesudah isi ulang.
          _logAkhirAlami(prev?.key, next.key, 'crossfade');
          mediaItem.add(_toMediaItem(next));
          _emitQueue();
          // Ronde 8105 (B-P2): sama — preload terpasang dipakai.
          await _xfUsePreloadedOrPlay(next);
        }
      }
    }
  }

  /// Alih gapless → crossfade di batas lagu : lagu berjalan
  /// dilanjutkan di pemain A sebagai sumber tunggal (posisi dipertahankan).
  Future<void> _enterCrossfadeFromCurrent() async {
    final entryToken = _playGen;
    final cur = engine.current;
    if (cur == null) return;
    final pos = _player.position;
    final wasPlaying = _player.playing;
    transitionMode = 'crossfade';
    pendingTransitionMode = null;
    _xfActiveB = false;
    _sourceTracks = [];
    try {
      await _player.pause();
    } catch (_) {
      /* handoff tetap jalan */
    }
    if (entryToken != _playGen) return;
    await _xfPlayCurrent(cur, initialPosition: pos);
    if (entryToken != _playGen) return;
    if (!wasPlaying) await _activePlayer.pause();
  }

  /// Alih crossfade → gapless di batas lagu : sumber gabungan
  /// dibangun ulang dari lagu berjalan (posisi dipertahankan).
  Future<void> _enterGaplessFromCurrent() async {
    final pos = _activePlayer.position;
    final wasPlaying = _activePlayer.playing;
    transitionMode = 'gapless';
    pendingTransitionMode = null;
    _xfActiveB = false;
    _stopXfMonitor();
    _lastPosition = pos;
    final idx = _currentFullIndex;
    if (idx >= 0) {
      await _buildSource(
        fromFullIndex: idx,
        autoplay: wasPlaying,
        what: 'alih mode ke gapless',
      );
    }
  }

  /// Lompat Berikutnya di jalur crossfade: tanpa ramp (perintah manual =
  /// respons seketika); Repeat-Satu dilepas untuk lompatan eksplisit.
  /// Dengan [stepDeadline] (mode pemulihan), kegagalan tangga yang asli
  /// dilempar kembali ke pemulihan untuk dihitung di sana — kontrak
  /// perintah (pemberitahuan gagal-siapkan + rekonsiliasi) hanya
  /// berlaku untuk lompatan perintah.
  Future<void> _xfSkipNext({Duration? stepDeadline}) async {
    await _xfSkipNextCore(stepDeadline: stepDeadline);
  }

  Future<void> _xfSkipNextCore({int? gen, Duration? stepDeadline}) async {
    if (_stopped) return;
    final entryGen = gen ?? _playGen;
    final cur = engine.current;
    final effPos = _effectiveCurrentTrackPosition();
    if (cur != null &&
        effPos < const Duration(seconds: 30) &&
        effPos > const Duration(seconds: 3)) {
      engine.noteSkipped(cur);
    }
    _xfCancelPreload();
    // Tunggu penetapan pemasangan TIDAK
    // dipasang di jalur crossfade: terbukti di bangku bahwa
    // panggilan kontrol pada pemain yang terjepit aktivasi tetap
    // selesai dan pemasangan pemain sehat tidak ikut terjepit,
    // dan terbukti pula di bangku bahwa tunggu di sini merusak
    // ekonomi tenggat langkah (kemajuan yang menunggu penetapan
    // mengimpor reklasifikasi cap yang lahir dari penetapan itu,
    // sehingga pengikut dipotong di pintu alih-alih dicoba pada
    // tenggatnya). Antrean se-pemain di jalur ini diserap
    // tenggat langkah yang sudah ada; tunggu hanya berlaku di
    // kemajuan gapless, tempat penyakitnya terbukti.
    Track? next;
    if (stepDeadline != null) {
      // Seleksi mode
      // pemulihan — tidak pernah melilit, tidak pernah memilih
      // kunci yang sudah terpotong di episode ini. Isi-ulang
      // autoplay berjalan dulu (satu-satunya pasokan segar yang
      // sah); sesudah itu, antrean efektif kosong berarti
      // keadaan akhir antrean TANPA memanggil penyeleksi.
      // Kandidat terpotong dikonsumsi lalu dilompati; setiap
      // kandidat diambil tepat satu kali dan versi ekor naik per
      // pengambilan, jadi putaran ini selalu berakhir. Cabang
      // non-pemulihan di bawah tidak berubah sepatah kata pun —
      // lilitan siklus di sana adalah semantik transport
      // pengguna, bukan pemulihan.
      if (engine.effectiveQueue.isEmpty && engine.autoplayActive) {
        await _maybeRefill();
        if (_stopped || entryGen != _playGen) return;
      }
      while (next == null) {
        if (engine.effectiveQueue.isEmpty) break;
        final candidate = engine.takeNextForCrossfade(manualSkip: true);
        if (candidate == null) break;
        _tailMutVersion++;
        if (_doorCutKeysThisEpisode.contains(candidate.key.toString())) {
          Observability.instance.log(
            'kemajuan-lompati-terpotong',
            'kunci=${candidate.key} "${candidate.title}" — sudah '
                'terpotong di episode ini; kandidat dikonsumsi '
                'tanpa dibangun ulang (jalur=crossfade)',
          );
          continue;
        }
        next = candidate;
      }
    } else if (engine.effectiveQueue.isNotEmpty) {
      next = engine.takeNextForCrossfade(manualSkip: true);
      if (next != null) _tailMutVersion++;
    } else if (engine.autoplayActive) {
      await _maybeRefill();
      if (_stopped || entryGen != _playGen) return;
      next = engine.takeNextForCrossfade(manualSkip: true);
      if (next != null) _tailMutVersion++;
    } else {
      next = engine.takeNextForCrossfade(manualSkip: true);
      if (next != null) _tailMutVersion++;
    }
    if (next == null) {
      await _xfResetPlayers();
      if (_stopped || entryGen != _playGen) return;
      if (stepDeadline == null) _refreshCommittedOwnerGen();
      // Dalam kemajuan PEMULIHAN di episode yang memuat
      // potongan pintu, pemberitahuan akhir antrean dimiliki
      // keadaan akhir antrean yang akan berjalan lewat penjaga
      // pengawas atas trek lahir-potongan — memancarkannya di
      // sini juga membuatnya terbit dua kali untuk satu episode.
      // Episode asli murni (tanpa potongan) tetap berbicara di
      // sini, dan jalur lewati pengguna tidak berubah.
      if (!(stepDeadline != null && _doorCutKeysThisEpisode.isNotEmpty)) {
        if (stepDeadline != null) {
          await _endRecoveryQueue();
        } else {
          notices.add(l10n.noticeQueueEnded);
        }
      }
      return;
    }
    if (cur != null && cur.key != next.key) {
      _closeTrackEvent(cur, completed: false);
      _resetTrackRetryBudget(cur);
    }
    if (cur == null || cur.key != next.key) _resetTrackRetryBudget(next);
    final allowAutoplay = _canRefreshSkipIntent;
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final preSkipSuspect = networkSuspect;
    if (stepDeadline == null) _refreshIntentOnActiveSkip();
    _pendingRestoreSeek = null;
    _clearPendingLoadSeek();
    _lastPosition = Duration.zero;
    mediaItem.add(_toMediaItem(next));
    _emitQueue();
    if (stepDeadline == null && (wasAutoStopped || preSkipSuspect)) {
      await _clearTrackCachesForRetry(next.key);
      if (_stopped || entryGen != _playGen) return;
    }
    final nextKey = next.key.toString();
    if (stepDeadline != null) {
      // Mode pemulihan: langkah ini diawasi tenggatnya sendiri. Kelas
      // senyap (interupsi, supersesi, potongan pintu) tetap senyap —
      // potongan pintu mengalir lewat mesin susulan seperti biasa —
      // sedangkan kegagalan tangga yang asli dan tenggat yang lewat
      // dilempar ke pemulihan untuk dihitung di sana.
      try {
        await _xfPlayCurrent(next, gen: gen).timeout(
          stepDeadline,
          onTimeout: () => throw _RecoveryStepTimeout(nextKey),
        );
      } on _RecoveryStepTimeout {
        rethrow;
      } catch (e) {
        if (isInterruptionError(e) ||
            e is _Superseded ||
            e is DirectSuperseded ||
            e is _SuspectDoorCut) {
          return;
        }
        rethrow;
      }
      return;
    }
    try {
      await _xfPlayCurrent(next, gen: gen, autoplay: allowAutoplay);
    } catch (e, st) {
      _routeXfCommandHeadFailure(
        e,
        st,
        what: '"${next.title}"',
        attempted: next,
        gen: gen,
      );
    }
  }

  /// Lompat Sebelumnya di jalur crossfade: > 3 dtk → ulang dari awal;
  /// ≤ 3 dtk → trek riwayat sesi.
  Future<void> _xfSkipPrevious() async {
    if (_effectiveCurrentTrackPosition() > const Duration(seconds: 3)) {
      // Ronde 8087: restart trek berjalan = mulai-ulang sah.
      _repeatDetector.noteLegitRestart();
      if (engine.current != null) _refreshIntentOnActiveSkip();
      await seek(Duration.zero);
      return;
    }
    if (engine.played.isEmpty) {
      // Ronde 8087: restart trek berjalan = mulai-ulang sah.
      _repeatDetector.noteLegitRestart();
      final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
      final prePrevSuspect = networkSuspect;
      final allowAutoplay = _canRefreshSkipIntent;
      final cur = engine.current;
      if (cur != null) _refreshIntentOnActiveSkip();
      final curBusy = cur != null && _xfInstallBusy && _xfInstallGen == _playGen;
      final sourceDead = _activePlayer.audioSource == null ||
          _activePlayer.processingState == ProcessingState.idle;
      final wedged = (_activePlayer.processingState == ProcessingState.loading ||
              _activePlayer.processingState == ProcessingState.buffering) &&
          !_activePlayer.playing;
      if (!curBusy &&
          cur != null &&
          (wasAutoStopped || sourceDead || prePrevSuspect || wedged)) {
        final gen = ++_playGen;
        if (wasAutoStopped || prePrevSuspect || wedged) {
          await _clearTrackCachesForRetry(cur.key);
          if (gen != _playGen) return;
        }
        try {
          await _xfPlayCurrent(cur, gen: gen, autoplay: allowAutoplay);
        } catch (e, st) {
          _routeXfCommandHeadFailure(
            e,
            st,
            what: '"${cur.title}"',
            attempted: cur,
            gen: gen,
          );
        }
        return;
      }
      await seek(Duration.zero);
      if (!curBusy && wasAutoStopped && !_activePlayer.playing) {
        _startPlaybackAsync(_activePlayer);
      }
      return;
    }
    final gen = ++_playGen;
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final prePrevSuspect = networkSuspect;
    final allowAutoplay = _canRefreshSkipIntent;
    _refreshIntentOnActiveSkip();
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _xfCancelPreload();
    final prev = engine.current;
    engine.restorePlayed(engine.played.length - 1);
    _tailMutVersion++;
    final target = engine.current;
    if (target == null) return;
    if (prev != null && prev.key != target.key) _resetTrackRetryBudget(prev);
    if (prev == null || prev.key != target.key) _resetTrackRetryBudget(target);
    if (prev != null && prev.key != target.key)
      _closeTrackEvent(prev, completed: false);
    _pendingRestoreSeek = null;
    _lastPosition = Duration.zero;
    mediaItem.add(_toMediaItem(target));
    _emitQueue();
    if (wasAutoStopped || prePrevSuspect) {
      await _clearTrackCachesForRetry(target.key);
      if (gen != _playGen) return;
    }
    try {
      await _xfPlayCurrent(target, gen: gen, autoplay: allowAutoplay);
    } catch (e, st) {
      _routeXfCommandHeadFailure(
        e,
        st,
        what: '"${target.title}"',
        attempted: target,
        gen: gen,
      );
    }
  }

  // ---------------- perintah publik (dipanggil UI lewat provider) ----------------
  Future<void> playTracks(
    List<Track> tracks,
    int index, {
    required String kind,
    String? id,
    required String label,
  }) {
    return _runPlay(() async {
      // Kait F2 (Lanjut Besok): memilih putaran baru membatalkan timer
      // tidur yang masih berjalan — kecuali aksi resume (flag satu-kali
      // di layanan). Navigasi Berikutnya/Sebelumnya tidak lewat sini;
      // ia memakai kait khususnya sendiri dan tidak membatalkan timer.
      try {
        onManualPlayAction?.call();
      } catch (_) {}
      db
          .setPref('playback.everPlayed', true)
          .then(
            (_) {},
            onError: (_) {},
          ); // penanda kartu pengingat latar (v4.1)
      if (tracks.isEmpty) return;
      // Ronde Bedah Sesi: indeks negatif SELALU
      // berarti "trek yang diketuk tidak ditemukan" — memutar trek
      // 0 untuknya selalu salah. Batalkan + log + notis manusia.
      if (index < 0) {
        Observability.instance.log(
          'playtracks-indeks-tidak-sah',
          'indeks $index untuk "$label" — perintah putar dibatalkan',
        );
        notices.add(l10n.noticeTrackNotFound);
        return;
      }
      // F2 mode offline: konteks disaring ke lagu yang bisa diputar tanpa jaringan.
      var playable = tracks;
      if (offlineMode) {
        // Ronde Bedah Sesi: tangkap trek terpilih
        // SEBELUM saring — sesudah saring indeksnya bergeser
        // senyap; resolusi ulang berbasis kunci di daftar tersaring.
        final chosenKey = index < tracks.length ? tracks[index].key : null;
        playable = tracks.where(isOfflinePlayable).toList();
        if (playable.isEmpty) {
          notices.add(l10n.noticeOfflineNonePlayable);
          return;
        }
        if (playable.length < tracks.length) {
          notices.add(
            l10n.noticeOfflineSkipped(tracks.length - playable.length),
          );
        }
        if (chosenKey != null) {
          final resolved = playable.indexWhere((t) => t.key == chosenKey);
          if (resolved < 0) {
            Observability.instance.log(
              'playtracks-indeks-tidak-sah',
              'trek terpilih $chosenKey gugur oleh saringan offline untuk "$label" — perintah putar dibatalkan',
            );
            notices.add(l10n.noticeTrackNotFound);
            return;
          }
          index = resolved;
        }
      }
      tracks = playable;
      // : perintah putar manual = batas lagu — mode tertunda berlaku SEKARANG.
      if (pendingTransitionMode != null) {
        transitionMode = pendingTransitionMode!;
        pendingTransitionMode = null;
        if (!_xfMode) {
          _xfActiveB = false;
          _stopXfMonitor();
        } else {
          _sourceTracks = [];
        }
      }
      // Indeks tak sah (mis. daftar hasil diganti di bawah baris yang diketuk)
      // TIDAK boleh melempar di dalam rantai yang menelan galat — dulu gejalanya
      // "ketuk tidak berputar sama sekali" tanpa jejak. Jepit & catat.
      final safeIndex = index.clamp(0, tracks.length - 1);
      if (safeIndex != index) {
        Observability.instance.log(
          'playtracks-indeks-dijepit',
          'indeks $index dari ${tracks.length} trek → $safeIndex ("$label")',
        );
      }
      // Klaim generasi di titik penerimaan: semua pengembalian
      // penolakan di atas (daftar kosong, indeks tak sah, saringan
      // offline) tidak mencuri generasi dari perintah sah yang
      // masih memuat.
      final gen = ++_playGen;
      GateMetrics.instance.recordAttempt();
      _playIntentAt = DateTime.now();
      // Ronde 8092 D2 (R8a/R8b): perintah putar eksplisit — catat
      // niat putar & mulai episode gagal yang baru.
      _notePlayIntent();
      final prev = engine.current;
      // Ronde 8087: ketuk ulang trek yang SEDANG berjalan memulai
      // trek yang sama dari 0 secara sah — tandai detektor (perintah
      // ganti trek lain membersihkan episode lewat perubahan kunci).
      if (prev != null && prev.key == tracks[safeIndex].key) {
        _repeatDetector.noteLegitRestart();
      }
      if (prev != null) _closeTrackEvent(prev, completed: false);
      // Sinyal selera segar untuk konteks mode smart (B-10: cek generasi
      // sesudah DB await sebelum memutasi engine/mediaItem/queue).
      if (engine.shuffle == ShuffleMode.smart) {
        final liked = await db.likedKeys();
        final counts = await db.playCounts();
        if (gen != _playGen) {
          Observability.instance.log(
            'muat-dibatalkan-generasi',
            'playTracks "$label": kalah generasi $gen oleh $_playGen sesudah muat sinyal cerdas',
          );
          return;
        }
        engine.setSmartSignals(likedKeys: liked, playCounts: counts);
      }
      engine.playContext(
        PlayContext(kind: kind, id: id, label: label, tracks: tracks),
        safeIndex,
      );
      _tailMutVersion++;
      _pendingRestoreSeek = null; // konteks baru: seek pulih tak berlaku lagi
      _clearPendingLoadSeek();
      _lastPosition = Duration.zero;
      // Umpan balik seketika: judul/sampul mini player berubah pada ketukan ini,
      // sebelum resolusi selesai — bukan setelah antrean serial kosong.
      final cur = engine.current!;
      mediaItem.add(_toMediaItem(cur));
      _emitQueue();
      if (_xfMode) {
        var xfOk = false;
        try {
          await _xfPlayCurrent(engine.current!, gen: gen);
          xfOk = true;
        } catch (e, st) {
          _routeXfCommandHeadFailure(
            e,
            st,
            what: '"${cur.title}"',
            attempted: cur,
            gen: gen,
          );
        }
        if (gen != _playGen || !xfOk) return; // dikalahkan atau gagal
        if (_trackStartedKey != cur.key &&
            _lastCommittedSourceKey == cur.key.toString()) {
          _stampTrackStarted(cur.key);
        }
        _emitQueue();
        unawaited(_maybeRefill());
        return;
      }
      Object? buildFailure;
      final built = await _buildOrNotify(
        fromFullIndex: 0,
        autoplay: true,
        what: '"${cur.title}"',
        gen: gen,
        firstOnly: true,
        userCommand: true,
        notifyPrepareFailure: false,
        onBuildFailed: (e) => buildFailure = e,
      );
      if (gen != _playGen) return; // dikalahkan ketukan lebih baru
      if (!built && buildFailure != null) {
        // Kepala gagal-cepat diserahterimakan
        // ke ekonomi pemulihan — bukan kematian senyap rekonsiliasi.
        _handOffCommandHeadFailure(buildFailure!, attempted: cur, gen: gen);
        return;
      }
      if (!built) {
        _reconcileFailedPlayCommand(attempted: cur);
        return;
      }
      _stampTrackStarted(cur.key);
      _emitQueue();
      unawaited(_extendSourceToQueue(gen: gen)); // tahap 2 jendela: sisa trek di latar
      unawaited(_maybeRefill());
    });
  }

  Future<void> startRadio(Track seed) {
    final gen = ++_playGen;
    return _runPlay(() async {
      db.setPref('playback.everPlayed', true).then((_) {}, onError: (_) {});
      // : perintah putar manual = batas lagu.
      if (pendingTransitionMode != null) {
        transitionMode = pendingTransitionMode!;
        pendingTransitionMode = null;
        if (!_xfMode) {
          _xfActiveB = false;
          _stopXfMonitor();
        } else {
          _sourceTracks = [];
        }
      }
      final prev = engine.current;
      if (prev != null) _closeTrackEvent(prev, completed: false);
      _notePlayIntent();
      engine.playRadio(seed);
      _tailMutVersion++;
      _pendingRestoreSeek = null;
      _clearPendingLoadSeek();
      _lastPosition = Duration.zero;
      mediaItem.add(_toMediaItem(seed));
      _emitQueue();
      if (_xfMode) {
        var xfOk = false;
        try {
          await _xfPlayCurrent(seed, gen: gen);
          xfOk = true;
        } catch (e, st) {
          _routeXfCommandHeadFailure(
            e,
            st,
            what: 'radio "${seed.title}"',
            attempted: seed,
            gen: gen,
          );
        }
        if (gen != _playGen || !xfOk) return;
        if (_trackStartedKey != seed.key &&
            _lastCommittedSourceKey == seed.key.toString()) {
          _stampTrackStarted(seed.key);
        }
        _emitQueue();
        unawaited(_maybeRefill());
        return;
      }
      Object? buildFailure;
      final built = await _buildOrNotify(
        fromFullIndex: 0,
        autoplay: true,
        what: 'radio "${seed.title}"',
        gen: gen,
        firstOnly: true,
        userCommand: true,
        notifyPrepareFailure: false,
        onBuildFailed: (e) => buildFailure = e,
      );
      if (gen != _playGen) return;
      if (!built && buildFailure != null) {
        _handOffCommandHeadFailure(buildFailure!, attempted: seed, gen: gen);
        return;
      }
      if (!built) {
        _reconcileFailedPlayCommand(attempted: seed);
        return;
      }
      _stampTrackStarted(seed.key);
      _emitQueue();
      unawaited(_maybeRefill());
    });
  }

  /// Mulai sesi radio dari HALAMAN Radio (F2.5): item halaman yang diketuk
  /// menjadi trek yang diputar; jangkar benih sesi tetap lagu asal halaman
  /// (lihat QueueEngine.playRadioFromPage). Struktur meniru [startRadio].
  Future<void> startRadioFromPage(
    Track seed,
    List<Track> page,
    int startIndex,
  ) {
    final gen = ++_playGen;
    return _runPlay(() async {
      db.setPref('playback.everPlayed', true).then((_) {}, onError: (_) {});
      // : perintah putar manual = batas lagu.
      if (pendingTransitionMode != null) {
        transitionMode = pendingTransitionMode!;
        pendingTransitionMode = null;
        if (!_xfMode) {
          _xfActiveB = false;
          _stopXfMonitor();
        } else {
          _sourceTracks = [];
        }
      }
      final prev = engine.current;
      if (prev != null) _closeTrackEvent(prev, completed: false);
      _notePlayIntent();
      engine.playRadioFromPage(seed: seed, page: page, startIndex: startIndex);
      _tailMutVersion++;
      final current = engine.current ?? seed;
      _pendingRestoreSeek = null;
      _lastPosition = Duration.zero;
      mediaItem.add(_toMediaItem(current));
      _emitQueue();
      if (_xfMode) {
        var xfOk = false;
        try {
          await _xfPlayCurrent(current, gen: gen);
          xfOk = true;
        } catch (e, st) {
          _routeXfCommandHeadFailure(
            e,
            st,
            what: 'radio "${seed.title}"',
            attempted: current,
            gen: gen,
          );
        }
        if (gen != _playGen || !xfOk) return;
        if (_trackStartedKey != current.key &&
            _lastCommittedSourceKey == current.key.toString()) {
          _stampTrackStarted(current.key);
        }
        _emitQueue();
        unawaited(_maybeRefill());
        return;
      }
      Object? buildFailure;
      final built = await _buildOrNotify(
        fromFullIndex: 0,
        autoplay: true,
        what: 'radio "${seed.title}"',
        gen: gen,
        firstOnly: true,
        userCommand: true,
        notifyPrepareFailure: false,
        onBuildFailed: (e) => buildFailure = e,
      );
      if (gen != _playGen) return;
      if (!built && buildFailure != null) {
        _handOffCommandHeadFailure(
          buildFailure!,
          attempted: current,
          gen: gen,
        );
        return;
      }
      if (!built) {
        _reconcileFailedPlayCommand(attempted: current);
        return;
      }
      _stampTrackStarted(current.key);
      _emitQueue();
      unawaited(_maybeRefill());
    });
  }

  Future<void> enqueue(Track t, {required bool next}) {
    return _serial(() async {
      // Mode offline menolak lagu streaming masuk antrean (sumbernya takkan bisa dibangun).
      if (offlineMode && !isOfflinePlayable(t)) {
        notices.add(l10n.noticeOfflineNotDownloaded(t.title));
        return;
      }
      final wasIdle = engine.current == null;
      if (next) {
        engine.enqueueNext(t);
      } else {
        engine.enqueueLater(t);
      }
      if (wasIdle) {
        engine.current = t;
        engine.manual.remove(t);
        engine.noteCycleCurrent();
        _tailMutVersion++;
        _notePlayIntent();
        _pendingRestoreSeek = null;
        _lastPosition = Duration.zero;
        final gen = ++_playGen;
        mediaItem.add(_toMediaItem(t));
        _emitQueue();
        if (_xfMode) {
          var xfOk = false;
          try {
            await _xfPlayCurrent(t, gen: gen);
            xfOk = true;
          } catch (e, st) {
            _routeXfCommandHeadFailure(
              e,
              st,
              what: '"${t.title}"',
              attempted: t,
              gen: gen,
            );
          }
          if (gen != _playGen || !xfOk) return;
          if (_trackStartedKey != t.key &&
              _lastCommittedSourceKey == t.key.toString()) {
            _stampTrackStarted(t.key);
          }
        } else {
          Object? buildFailure;
          final built = await _buildOrNotify(
            fromFullIndex: 0,
            autoplay: true,
            what: '"${t.title}"',
            gen: gen,
            firstOnly: true,
            userCommand: true,
            notifyPrepareFailure: false,
            onBuildFailed: (e) => buildFailure = e,
          );
          if (gen != _playGen) return;
          if (!built && buildFailure != null) {
            _handOffCommandHeadFailure(buildFailure!, attempted: t, gen: gen);
            return;
          }
          if (!built) {
            _reconcileFailedPlayCommand(attempted: t);
            return;
          }
          _stampTrackStarted(t.key);
        }
      } else {
        _tailMutVersion++;
        if (_xfMode) {
          // Monitor crossfade membaca kepala antrean secara live — tak ada
          // sumber yang perlu dibangun ulang.
          _emitQueue();
        } else if (next) {
          // Sisipan Berikutnya mengubah urutan tepat sesudah current:
          // sisip bedah pada sumber yang hidup (temuan vonis #3) — trek
          // berjalan tidak disiapkan ulang.
          await _syncTailAfterMutation('putar berikutnya', growTailBy: 1);
        } else {
          await _extendSourceToQueue();
        }
      }
      _emitQueue();
    });
  }

  /// Tambah banyak ke ekor Berikutnya (Ronde Tambahan 2015, halaman
  /// Radio: "Tambah ke antrean" atas seluruh daftar bangkitan).
  Future<int> enqueueAll(List<Track> tracks) {
    return _serial(() async {
      var added = tracks;
      if (offlineMode) {
        added = tracks.where(isOfflinePlayable).toList();
        if (added.length != tracks.length) {
          notices.add(l10n.noticeOfflineSkipped(tracks.length - added.length));
        }
      }
      if (added.isEmpty) return 0;
      final wasIdle = engine.current == null;
      engine.enqueueAllLater(added);
      if (wasIdle) {
        final first = added.first;
        engine.current = first;
        engine.manual.remove(first);
        engine.noteCycleCurrent();
        _tailMutVersion++;
        _notePlayIntent();
        _pendingRestoreSeek = null;
        _lastPosition = Duration.zero;
        final gen = ++_playGen;
        mediaItem.add(_toMediaItem(first));
        _emitQueue();
        if (_xfMode) {
          var xfOk = false;
          try {
            await _xfPlayCurrent(first, gen: gen);
            xfOk = true;
          } catch (e, st) {
            _routeXfCommandHeadFailure(
              e,
              st,
              what: 'antrean massal "${first.title}"',
              attempted: first,
              gen: gen,
            );
          }
          if (gen != _playGen || !xfOk) return added.length;
          if (_trackStartedKey != first.key &&
              _lastCommittedSourceKey == first.key.toString()) {
            _stampTrackStarted(first.key);
          }
        } else {
          Object? buildFailure;
          final built = await _buildOrNotify(
            fromFullIndex: 0,
            autoplay: true,
            what: 'antrean massal "${first.title}"',
            gen: gen,
            firstOnly: true,
            userCommand: true,
            notifyPrepareFailure: false,
            onBuildFailed: (e) => buildFailure = e,
          );
          if (gen != _playGen) return added.length;
          if (!built && buildFailure != null) {
            _handOffCommandHeadFailure(
              buildFailure!,
              attempted: first,
              gen: gen,
            );
            return added.length;
          }
          if (!built) {
            _reconcileFailedPlayCommand(attempted: first);
            return added.length;
          }
          _stampTrackStarted(first.key);
          unawaited(_extendSourceToQueue(gen: gen));
        }
      } else if (_xfMode) {
        _tailMutVersion++;
        _emitQueue();
      } else {
        _tailMutVersion++;
        await _extendSourceToQueue();
      }
      _emitQueue();
      return added.length;
    });
  }

  /// Hapus massal mode pilih-banyak (Ronde Tambahan 2015): cabut semua
  /// item berkunci terpilih dari ketiga seksi antrean dalam SATU edit
  /// ekor bedah ([_syncTailAfterMutation]) — trek berjalan tidak pernah
  /// menjadi bagian edit (ia tidak hidup di seksi mana pun) sehingga
  /// pemutaran tidak terjeda. Item Putar Otomatis yang tercabut dicatat
  /// sebagai sinyal negatif sesi, sama seperti hapus geser (L-06).
  /// Mengembalikan jumlah item yang tercabut.
  Future<int> removeManyFromQueue({
    Set<TrackKey> manual = const {},
    Set<TrackKey> continuation = const {},
    Set<TrackKey> autoplay = const {},
  }) {
    return _serial(() async {
      var removed = 0;
      removed += engine.removeAllKeys(engine.manual, manual).length;
      removed += engine.removeAllKeys(engine.continuation, continuation).length;
      final autoRemoved = engine.removeAllKeys(engine.autoplay, autoplay);
      for (final t in autoRemoved) {
        engine.noteSkipped(t); // L-06, sama seperti hapus satu-satu
      }
      removed += autoRemoved.length;
      if (removed > 0) {
        _tailMutVersion++;
        await _syncTailAfterMutation('hapus massal dari antrean');
        _emitQueue();
      }
      return removed;
    });
  }

  /// "Putar Berikutnya" atas item yang SUDAH di antrean (Ronde Tambahan
  /// 2015): PINDAHKAN item ke kepala Berikutnya — bukan menyalinnya.
  Future<void> playNextQueued(String section, int index, TrackKey key) {
    return _serial(() async {
      final t = engine.extractQueued(section, index, key);
      if (t == null) return;
      engine.enqueueNext(t);
      _tailMutVersion++;
      await _syncTailAfterMutation('putar berikutnya dari antrean');
      _emitQueue();
    });
  }

  /// "Tambah ke Antrian" atas item yang SUDAH di antrean (Ronde Tambahan
  /// 2015): PINDAHKAN item ke ekor Berikutnya (semantik L-04 yang sama
  /// seperti dari konteks lain: ekor seksi pengguna).
  Future<void> sendQueuedToEnd(String section, int index, TrackKey key) {
    return _serial(() async {
      final t = engine.extractQueued(section, index, key);
      if (t == null) return;
      engine.enqueueLater(t);
      _tailMutVersion++;
      await _syncTailAfterMutation('pindah ke akhir antrean');
      _emitQueue();
    });
  }

  /// Bangun ulang ekor sumber dari trek berjalan (posisi & status putar
  /// dipertahankan). Mengembalikan TRUE bila pembangunan TERKOMIT, FALSE
  /// bila tidak ada yang dibangun (jalur crossfade / tak ada trek) atau
  /// pembangunan DIKALAHKAN perintah yang lebih baru di tengah jalan —
  /// pemanggil yang akan melanjutkan dengan seek/play di atas hasilnya
  /// WAJIB berhenti pada FALSE, karena sumber yang hidup saat itu sudah
  /// milik perintah pemenang, bukan miliknya.
  ///
  /// Ronde 8057: fungsi ini dulu TANPA generasi & TANPA firstOnly di
  /// semua situs panggil — penyakit yang sama dengan cabang pulih
  /// play(): jendela penuh (≤60 trek) diresolusi serial sebelum situs
  /// panggil boleh melanjutkan (itulah sebabnya Berikutnya terasa hanya
  /// merespons secara kumulatif), dan tanpa [gen] semua penjaga
  /// kalah-ganti _buildSource mati sehingga hasil bangun yang usang
  /// tetap terpasang menimpa apa pun yang dimulai pengguna selama
  /// menunggu. Kini [gen] diteruskan persis seperti situs pembangunan
  /// saudara (jumpTo/playTracks/restoreSleepSession): situs PERINTAH
  /// mengklaim generasi baru, situs otomatis/mutasi/pemulihan
  /// meneruskan generasi berjalan tanpa mengklaim (lihat tiap situs).
  /// Kelas BATAL (_Superseded/DirectSuperseded) ditelan menjadi FALSE
  /// di sini — dikalahkan bukan galat; galat pembangunan lain tetap
  /// DILEMPAR agar rantai jatuh-balik pemanggil (khususnya pemulihan
  /// galat putar) tidak berubah perilakunya.
  /// Panaskan resolusi kepala gapless berikut (Ronde 8105, B-P3).
  ///
  /// Bukti bangku 8105 §3: anak malas WIRO gagal resolusi saat
  /// disisipkan di pemadaman, batas maju ke anak yang belum siap,
  /// pemain diam 28 dtk lalu lewati — anak malas hanya teresolusi
  /// saat diminta byte (di batas). Pemanas ini memanggil resolusi
  /// EAGER anak adaptif (anak 2) lebih awal, mengisi cache resolver
  /// yang sama dengan yang dipakai anak malas nantinya — jadi saat
  /// batas tiba, anak itu tinggal memakai URL yang sudah siap.
  /// Bukan _rebuildTail: memasang ulang sumber akan mengganggu trek
  /// berjalan; bukan anak proxy: resolusinya malas (tak ada yang
  /// dipanaskan). Satu pemanas pada satu waktu; kegagalan dicoba
  /// lagi terjadwal oleh pengait (maks 3/kepala). Pemanas TIDAK
  /// menyelamatkan pemadaman sepanjang jendela (pemanas ikut gagal)
  /// — di situ yang menyelamatkan hanyalah lewati-kepala-tak-siap
  /// dengan cepat; itu tindak lanjut di luar ronde ini.
  Future<void> _gaplessPrewarm(Track head) async {
    if (_stopped || networkSuspect || _recoveryOrPendingOwnsCurrentGen) return;
    if (_gaplessPrewarmInFlightKey != null) return;
    _gaplessPrewarmInFlightKey = head.key;
    _gaplessPrewarmLastAttemptAt = DateTime.now();
    try {
      await _ladder.childFor(
        head,
        LoadLadder.rungAdaptiveUri,
        strict: true,
        stillWanted: () =>
            !_xfMode &&
            engine.current != null &&
            _xfHead?.key == head.key,
      );
      _gaplessPrewarmLastSuccessAt = DateTime.now();
      _gaplessPrewarmLastSuccessKey = head.key;
      _gaplessPrewarmRetryCount = 0;
      _gaplessPrewarmFailedKey = null;
      Observability.instance.log(
        'gapless-prewarm',
        '"${head.title}": resolusi kepala berikut dipanaskan '
            '(sisa trek berjalan ≤20 dtk)',
      );
    } catch (e) {
      // Kepala BERGANTI sejak kegagalan terakhir — anggaran segar
      // untuk kepala baru ini.
      if (_gaplessPrewarmFailedKey != head.key) {
        _gaplessPrewarmRetryCount = 0;
      }
      _gaplessPrewarmFailedKey = head.key;
      _gaplessPrewarmRetryCount++;
      Observability.instance.log(
        'gapless-prewarm-gagal',
        '"${head.title}": ${describeError(e)} '
            '(coba ke-$_gaplessPrewarmRetryCount)',
      );
    } finally {
      if (_gaplessPrewarmInFlightKey == head.key) {
        _gaplessPrewarmInFlightKey = null;
      }
    }
  }

  Future<bool> _rebuildTail({int? gen, bool firstOnly = false}) async {
    if (_xfMode) return false; // jalur crossfade tidak memakai sumber gabungan
    // Pertahankan trek berjalan & posisinya; sumber dibangun ulang dari current.
    final pos = _player.position;
    final wasPlaying = _player.playing;
    final idx = _currentFullIndex;
    if (idx < 0) return false;
    // Ronde 8092 D1 (R3): putus warisan posisi — posisi pemain hanya
    // disalin ke _lastPosition bila ia milik pemutaran nyata trek
    // berjalan. Pada keadaan idle/loading posisi yang dilaporkan
    // adalah sisa periode lama (di insiden D1: 69.348 ms milik trek
    // sebelumnya, diwariskan ke setiap sumber baru lewat
    // initialPosition di _buildSource), jadi untuk sumber baru
    // _lastPosition = Duration.zero pada keadaan itu. Jalur pulih
    // sesi (tidur/restore) tidak lewat sini — ia memakai
    // _pendingRestoreSeek-nya sendiri dan tidak terpengaruh.
    final rebuildState = _player.processingState;
    if (_pendingRestoreSeek != null) {
      _lastPosition = _pendingRestoreSeek!;
    } else if (rebuildState == ProcessingState.idle ||
        rebuildState == ProcessingState.loading) {
      _lastPosition = Duration.zero;
    } else {
      _lastPosition = pos;
    }
    try {
      await _buildSource(
        fromFullIndex: idx,
        autoplay: wasPlaying,
        what: 'bangun ulang ekor antrean',
        gen: gen,
        firstOnly: firstOnly,
        honorDoor: false,
      );
    } on _Superseded {
      return false; // dikalahkan di titik komit: sumber tidak terpasang
    } on DirectSuperseded {
      return false; // resolusi dibuang dari antrean: alasan yang sama
    } catch (e) {
      if (isInterruptionError(e)) return false;
      rethrow;
    }
    // _buildSource juga bisa kembali normal sesudah penjaga pasca-pasang
    // (generasi berubah SELAMA setAudioSource): sumber sempat terpasang
    // tetapi bukan lagi milik generasi ini — laporkan belum terkomit.
    if (gen != null && gen != _playGen) return false;
    return true;
  }

  Future<void> _syncTailAfterMutation(String what, {int growTailBy = 0}) async {
    if (_xfMode) return; // jalur crossfade tidak memakai sumber gabungan
    final entryGen = _playGen;
    if (!await _trySyncTailSurgical(what, growTailBy: growTailBy)) {
      if (entryGen != _playGen || _xfMode) return;
      if (_currentGenGaplessBuildsInFlight > 0) {
        _tailMutationPendingBuild = true;
        return;
      }
      await _rebuildTail(gen: _playGen);
    }
  }

  /// Terapkan rencana [planTailEdits] pada sumber yang hidup. Mengembalikan
  /// false (tanpa mengubah apa pun yang tak bisa dipulihkan) bila prasyarat
  /// petanya tidak terpenuhi — pemanggil lalu jatuh ke bangun ulang.
  Future<bool> _trySyncTailSurgical(String what, {int growTailBy = 0}) async {
    final src = _source;
    if (src == null || _sourceTracks.isEmpty) return false;
    final entryGen = _playGen;
    final mutBefore = _tailMutVersion;
    final curIdx = _player.currentIndex;
    if (curIdx == null || curIdx < 0 || curIdx >= _sourceTracks.length) {
      return false;
    }
    final cur = engine.current;
    if (cur == null || _sourceTracks[curIdx].key != cur.key) return false;
    final loadedTail = _sourceTracks.sublist(curIdx + 1);
    final eff = engine.effectiveQueue;
    var target = loadedTail.length + growTailBy;
    if (target > eff.length) target = eff.length;
    if (target < 0) target = 0;
    final desired = eff.sublist(0, target);
    final edits = planTailEdits(loadedTail, desired);
    if (edits.isEmpty) return true;
    final removes = edits.whereType<TailRemove>().toList()
      ..sort((a, b) => b.tailIndex.compareTo(a.tailIndex));
    final inserts = edits.whereType<TailInsert>().toList()
      ..sort((a, b) => a.tailIndex.compareTo(b.tailIndex));
    final posBefore = _player.position;
    final stateBefore = _player.processingState;
    try {
      final children = <int, AudioSource>{};
      for (final e in inserts) {
        children[e.tailIndex] = await _childFor(
          e.track,
          stillWanted: () =>
              !_xfMode &&
              identical(_source, src) &&
              entryGen == _playGen &&
              _player.currentIndex == curIdx,
        );
      }
      final idxNow = _player.currentIndex;
      final valid = canApplySurgicalTailEdits(
        xfMode: _xfMode,
        sameSource: identical(_source, src),
        sameGen: entryGen == _playGen,
        sameMutVersion: _tailMutVersion == mutBefore,
        indexValid: idxNow != null && idxNow >= 0 && idxNow < _sourceTracks.length,
        sameCurrentIndex: idxNow == curIdx,
        sameCurrentKey:
            idxNow != null &&
            idxNow >= 0 &&
            idxNow < _sourceTracks.length &&
            engine.current?.key == cur.key &&
            _sourceTracks[idxNow].key == cur.key,
      );
      if (!valid) {
        Observability.instance.log(
          'bedah-antrean-batal',
          '$what: keadaan berubah selama resolusi sisipan — jatuh ke bangun ulang',
        );
        return false;
      }
      _surgicalApplying = true;
      try {
        for (final e in removes) {
          final targetIdx = curIdx + 1 + e.tailIndex;
          if (_stopped ||
              _xfMode ||
              !identical(_source, src) ||
              entryGen != _playGen ||
              _tailMutVersion != mutBefore ||
              _player.currentIndex != curIdx ||
              targetIdx < 0 ||
              targetIdx >= _sourceTracks.length) {
            return false;
          }
          await src.removeAt(targetIdx);
          if (_stopped || _xfMode || !identical(_source, src)) return false;
          _sourceTracks.removeAt(targetIdx);
        }
        for (final e in inserts) {
          final targetIdx = curIdx + 1 + e.tailIndex;
          if (_stopped ||
              _xfMode ||
              !identical(_source, src) ||
              entryGen != _playGen ||
              _tailMutVersion != mutBefore ||
              _player.currentIndex != curIdx ||
              targetIdx < 0 ||
              targetIdx > _sourceTracks.length) {
            return false;
          }
          await src.insert(targetIdx, children[e.tailIndex]!);
          if (_stopped || _xfMode || !identical(_source, src)) return false;
          _sourceTracks.insert(targetIdx, e.track);
        }
      } finally {
        _surgicalApplying = false;
      }
    } catch (err) {
      Observability.instance.log(
        'bedah-antrean-gagal',
        '$what: $err — jatuh ke bangun ulang ekor',
      );
      return false;
    }
    Observability.instance.log(
      'bedah-antrean',
      '$what: ${removes.length} cabut, ${inserts.length} sisip; '
          'posisi ${posBefore.inMilliseconds}→${_player.position.inMilliseconds} ms; '
          'state $stateBefore→${_player.processingState}',
    );
    return true;
  }

  Future<void> removeFromQueue(String section, int index) {
    return _serial(() async {
      Track? removed;
      if (section == 'manual') removed = engine.removeAt(engine.manual, index);
      if (section == 'continuation')
        removed = engine.removeAt(engine.continuation, index);
      if (section == 'autoplay') {
        removed = engine.removeAt(engine.autoplay, index);
        if (removed != null)
          engine.noteSkipped(
            removed,
          ); // L-06: menghapus dari Putar Otomatis = sinyal negatif sesi
      }
      if (removed != null) {
        _tailMutVersion++;
        await _syncTailAfterMutation('hapus dari antrean');
        _emitQueue();
      }
    });
  }

  Future<void> moveInQueue(String section, int from, int to) {
    return _serial(() async {
      if (section == 'manual') engine.moveIn(engine.manual, from, to);
      if (section == 'continuation')
        engine.moveIn(engine.continuation, from, to);
      _tailMutVersion++;
      await _syncTailAfterMutation('geser antrean');
      _emitQueue();
    });
  }

  Future<void> clearQueue() {
    return _serial(() async {
      if (_xfMode) _xfCancelPreload(); // preload lama ikut terbuang
      engine.resetSessionToCurrent();
      _tailMutVersion++;
      await _syncTailAfterMutation('bersihkan antrean');
      _emitQueue();
      if (engine.current != null && engine.autoplayActive) {
        unawaited(_maybeRefill(force: true));
      }
    });
  }

  Future<void> jumpTo(TrackKey k, {bool preserveSleepTimer = false}) {
    // Lanjut otomatis internal (completed) bukan aksi manual — jangan
    // membatalkan timer tidur saat Putar Otomatis berpindah lagu sendiri.
    // Eskalasi _verifyAdvance juga bukan aksi memilih trek baru: ia
    // MEMPERBAIKI lompatan yang sudah diperintah (dipakai Next manual
    // maupun lanjut otomatis), jadi pemanggil itu menandai
    // [preserveSleepTimer] agar timer tidak batal secara tidak
    // langsung — untuk Next manual timer memang harus tetap hidup
    // (Ronde 8063). Lompatan langsung dari UI tetap aksi memilih
    // trek baru dan membatalkan timer seperti biasa.
    if (!preserveSleepTimer && !_advancingFromCompleted) {
      try {
        onManualPlayAction?.call();
      } catch (_) {}
    }
    return _runPlay(() async {
      final prev = engine.current;
      // Ronde 8087: jumpTo ke kunci trek yang SEDANG berjalan memulai
      // trek yang sama dari 0 secara sah — tandai detektor.
      if (prev != null && prev.key == k) {
        _repeatDetector.noteLegitRestart();
      }
      // Guard offline SEBELUM mutasi engine (jumpTo membuang item terdahulu —
      // menolak sesudahnya akan merusak sesi).
      if (offlineMode && prev?.key != k) {
        final probe = engine.fullQueue.where((t) => t.key == k).toList();
        if (probe.isNotEmpty && !isOfflinePlayable(probe.first)) {
          notices.add(l10n.noticeOfflineNotDownloaded(probe.first.title));
          return;
        }
      }
      // Perintah tertolak TIDAK boleh membatalkan pekerjaan sah yang
      // masih memuat: generasi putar baru diklaim hanya di titik
      // penerimaan — sesudah penjaga offline dan sesudah keberadaan
      // target dipastikan. Lompatan yang ditolak atau yang targetnya
      // tak ada tidak mencuri generasi dari muatan yang berjalan.
      if (!engine.fullQueue.any((t) => t.key == k)) return;
      final gen = ++_playGen;
      // : perintah putar manual = batas lagu.
      if (pendingTransitionMode != null) {
        transitionMode = pendingTransitionMode!;
        pendingTransitionMode = null;
        if (!_xfMode) {
          _xfActiveB = false;
          _stopXfMonitor();
        } else {
          _sourceTracks = [];
        }
      }
      final isExplicitUserJump = !_advancingFromCompleted;
      final target = engine.jumpTo(k);
      if (target == null) return;
      _tailMutVersion++;
      // Ronde 8092 D2 (R8a/R8b): lompatan yang berhasil terkomit ke
      // mesin = perintah putar eksplisit — niat putar dicatat dan
      // penghitung gagal episode lama direset di pintu ini (reset
      // komit sumber menyusul di _buildSource/_xfPlayCurrent).
      _notePlayIntent();
      if (prev != null && prev.key != target.key) {
        _closeTrackEvent(prev, completed: false);
      }
      _pendingRestoreSeek = null;
      _clearPendingLoadSeek();
      _lastPosition = Duration.zero;
      mediaItem.add(_toMediaItem(target));
      _emitQueue();
      if (_xfMode) {
        var xfOk = false;
        try {
          await _xfPlayCurrent(target, gen: gen);
          xfOk = true;
        } catch (e, st) {
          // Serah-terima hanya untuk lompatan
          // pengguna yang eksplisit (kepala perintah). Lompatan
          // dari penyelesaian trek adalah kemajuan otonom —
          // kontrak perintahnya berlaku seperti sebelumnya.
          if (isExplicitUserJump) {
            _routeXfCommandHeadFailure(
              e,
              st,
              what: '"${target.title}"',
              attempted: target,
              gen: gen,
            );
          } else {
            _handleXfCommandFailure(
              e,
              st,
              what: '"${target.title}"',
              attempted: target,
              gen: gen,
            );
          }
        }
        if (gen != _playGen || !xfOk) return;
        if (_trackStartedKey != target.key &&
            _lastCommittedSourceKey == target.key.toString()) {
          _stampTrackStarted(target.key);
        }
        _emitQueue();
        return;
      }
      Object? buildFailure;
      final built = await _buildOrNotify(
        fromFullIndex: _currentFullIndex,
        autoplay: true,
        what: '"${target.title}"',
        gen: gen,
        firstOnly: true,
        userCommand: isExplicitUserJump,
        notifyPrepareFailure: !isExplicitUserJump,
        onBuildFailed: (e) => buildFailure = e,
      );
      if (gen != _playGen) return;
      if (!built && isExplicitUserJump && buildFailure != null) {
        _handOffCommandHeadFailure(
          buildFailure!,
          attempted: target,
          gen: gen,
        );
        return;
      }
      if (!built) {
        _reconcileFailedPlayCommand(attempted: target);
        return;
      }
      _stampTrackStarted(target.key);
      _emitQueue();
      unawaited(_extendSourceToQueue(gen: gen));
    });
  }

  Future<void> setAutoplaySession(bool on) async {
    engine.autoplaySessionOn = on;
    if (!on) {
      engine.clearAutoplay();
      _tailMutVersion++;
      await _syncTailAfterMutation('putar otomatis sesi mati');
    }
    _emitQueue();
    if (on) unawaited(_maybeRefill(force: true));
  }

  Future<void> setAutoplayGlobal(bool on) async {
    engine.autoplayEnabled = on;
    await db.setPref('playback.autoplay', on);
    if (!on) {
      engine.clearAutoplay();
      _tailMutVersion++;
      await _syncTailAfterMutation('putar otomatis global mati');
    }
    _emitQueue();
    if (on) unawaited(_maybeRefill(force: true));
  }

  // ---------------- override audio_service ----------------
  /// Earcon (F2 Batch 2): bip pendek 880 Hz milik handler (L-01: handler
  /// satu-satunya pemilik just_audio — earcon memakai pemain ketiganya
  /// sendiri, bukan menyentuh pemain musik).
  AudioPlayer? _earconPlayer;

  Future<void> playEarcon() async {
    try {
      _earconPlayer ??= AudioPlayer(
        useProxyForRequestHeaders: useProxyForRequestHeaders,
      );
      await _earconPlayer!.setAudioSource(
        MemoryAudioSource(
          buildSineWav(milliseconds: 180, frequencyHz: 880, gain: 0.4),
        ),
      );
      await _earconPlayer!.setVolume(0.5);
      await _earconPlayer!.play();
    } catch (_) {
      /* earcon gagal: konfirmasi TTS tetap jalan */
    }
  }

  /// Putar/jeda LANGSUNG dari UI layar (melewati hitungan pola tekan —
  /// pola hanya untuk tombol media headset yang tak terbedakan sumbernya
  /// bila lewat play()/pause() biasa).
  Future<void> playNow() async {
    _patternResolving = true;
    try {
      await play();
    } finally {
      _patternResolving = false;
    }
  }

  Future<void> pauseNow() async {
    _patternResolving = true;
    try {
      await pause();
    } finally {
      _patternResolving = false;
    }
  }

  @override
  Future<void> play() async {
    // Instrumentasi regresi interupsi: siapa pun yang menghidupkan putar
    // tercatat dengan jejak panggil ringkas — lanjut-otomatis yang sah
    // (cabang akhir interupsi) dapat dibedakan dari penghidupan liar.
    Observability.instance.log(
      'main-putar',
      StackTrace.current.toString().split('\n').take(3).join(' <- '),
    );
    // Skema pola tekan (PRD 5.14 A ii): tekan tombol media dihitung dulu —
    // aksi diputuskan saat jendela 500 ms habis (lihat _patternPress).
    if (drivingPatterns && !_patternResolving) {
      _patternPress();
      return;
    }
    // Penjaga sesi kosong (Ronde Bug Notifikasi): perintah putar TANPA trek
    // berjalan — mis. klik sesi media dari kartu sistem yang hidup lebih
    // lama dari sesi aplikasi (pemulihan media sistem / sesi yang gagal
    // dipulihkan) — tidak boleh menyalakan niat putar pada pemain kosong:
    // niat itu menetap playing=true/proses=idle tanpa batas dan sesi media
    // tampil sebagai notifikasi polos "Clai sedang berjalan" tanpa metadata
    // & tanpa kontrol yang bekerja (terbukti emulator P2 + log HP pemilik
    // 2026-11-04: main-putar → playing=true proses=idle, jeda "null").
    if (engine.current == null) {
      Observability.instance.log(
        'main-putar-tanpa-sesi',
        'perintah putar diabaikan: tidak ada trek berjalan',
      );
      return;
    }
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final prePlaySuspect = networkSuspect;
    final prePlayCur = engine.current;
    final prePlayMidKey = prePlayCur?.key.toString();
    final prePlayMidTarget =
        prePlayMidKey != null && _isPostCommitMidStreamContext(prePlayMidKey)
            ? _midStreamRestoreTarget(prePlayMidKey)
            : (_lastCommittedSourceKey == prePlayMidKey &&
                    _activePlayer.position > Duration.zero
                ? _activePlayer.position
                : Duration.zero);
    // Ronde 8092 D2 (R8a/R8b): pintu putar publik — niat putar
    // dicatat & episode gagal direset (perintah eksplisit tidak
    // mewarisi hukuman berhenti-otomatis episode sebelumnya).
    _notePlayIntent();
    var entryToken = _playGen;
    if (_xfMode) {
      final cur = engine.current!;
      final active = _activePlayer;
      final needBuild = shouldRebuildOnPlay(
        hasAudioSource: active.audioSource != null,
        processingState: active.processingState,
        playing: active.playing,
        committedMatchesCurrent: _lastCommittedSourceKey == cur.key.toString(),
        installBusy: _xfInstallBusy && _xfInstallGen == _playGen,
        wasAutoStopped: wasAutoStopped,
        prePlaySuspect: prePlaySuspect,
        ramping: _xfRamping,
      );
      if (needBuild) {
        final curKeyStr = cur.key.toString();
        final deadMidStream =
            !wasAutoStopped &&
            _sourceBuiltThisProcess &&
            _lastCommittedSourceKey == curKeyStr;
        final seek = _pendingRestoreSeek ??
            (deadMidStream
                ? (prePlayMidTarget > Duration.zero
                    ? prePlayMidTarget
                    : _midStreamRestoreTarget(curKeyStr))
                : Duration.zero);
        if (deadMidStream || wasAutoStopped || prePlaySuspect) {
          await _clearTrackCachesForRetry(cur.key);
          if (entryToken != _playGen) return;
        }
        var xfOk = false;
        try {
          await _xfPlayCurrent(cur, initialPosition: seek, gen: entryToken);
          xfOk = true;
        } catch (e) {
          Observability.instance.log(
            'putar-gagal-tanpa-sumber',
            '"${cur.title}" (crossfade): ${describeError(e)}',
          );
          await db.clearStreamCacheFor(cur.key);
          _reconcileFailedPlayCommand(attempted: cur);
          return;
        }
        if (entryToken != _playGen || !xfOk) return;
        _pendingRestoreSeek = null;
        if (seek > Duration.zero &&
            (_activePlayer.position - seek).abs() >
                const Duration(milliseconds: 1500)) {
          try {
            await _activePlayer.seek(seek);
          } catch (_) {}
        }
        if (_trackStartedKey != cur.key &&
            _lastCommittedSourceKey == cur.key.toString()) {
          _stampTrackStarted(cur.key);
        }
      } else {
        final audible = _activePlayer;
        if (shouldRewindBeforePlay(audible.processingState)) {
          _repeatDetector.noteLegitRestart();
          try {
            await audible.seek(Duration.zero);
          } catch (_) {
            /* putar-balik gagal: play() tetap dicoba di bawah */
          }
          if (entryToken != _playGen) return;
        }
        if (_trackStartedKey != cur.key) _stampTrackStarted(cur.key);
        _startPlaybackAsync(audible);
      }
      return;
    }
    final pIdx = _player.currentIndex;
    final soundingKey =
        (pIdx != null && pIdx >= 0 && pIdx < _sourceTracks.length)
        ? _sourceTracks[pIdx].key
        : null;
    final gaplessNeedRebuild = shouldRebuildOnPlay(
      hasAudioSource: _player.audioSource != null,
      processingState: _player.processingState,
      playing: _player.playing,
      committedMatchesCurrent:
          soundingKey == engine.current!.key &&
          _lastCommittedSourceKey == engine.current!.key.toString(),
      installBusy: _currentGenGaplessBuildsInFlight > 0,
      wasAutoStopped: wasAutoStopped,
      prePlaySuspect: prePlaySuspect,
    );
    if ((gaplessNeedRebuild ||
            (soundingKey != engine.current!.key &&
                _currentGenGaplessBuildsInFlight == 0)) &&
        engine.current != null) {
      // Sumber kosong = batas lagu: mode tertunda boleh berlaku sekarang.
      if (pendingTransitionMode != null) {
        transitionMode = pendingTransitionMode!;
        pendingTransitionMode = null;
        if (_xfMode) {
          _sourceTracks = [];
          final cur = engine.current!;
          final seek = _pendingRestoreSeek ?? Duration.zero;
          var xfOk = false;
          try {
            await _xfPlayCurrent(cur, initialPosition: seek, gen: entryToken);
            xfOk = true;
          } catch (e) {
            Observability.instance.log(
              'putar-gagal-tanpa-sumber',
              '"${cur.title}" (crossfade, mode tertunda): ${describeError(e)}',
            );
            await db.clearStreamCacheFor(cur.key);
            _reconcileFailedPlayCommand(attempted: cur);
            return;
          }
          if (entryToken != _playGen || !xfOk) return;
          _pendingRestoreSeek = null;
          if (seek > Duration.zero &&
              (_activePlayer.position - seek).abs() >
                  const Duration(milliseconds: 1500)) {
            try {
              await _activePlayer.seek(seek);
            } catch (_) {}
          }
          if (_trackStartedKey != cur.key &&
              _lastCommittedSourceKey == cur.key.toString()) {
            _stampTrackStarted(cur.key);
          }
          return;
        }
      }
      final idx = _currentFullIndex;
      if (idx >= 0) {
        final cur = engine.current!;
        final curKeyStr = cur.key.toString();
        var setMidRestoreSeek = false;
        final canClearOnRebuild =
            (_sourceBuiltThisProcess && _lastCommittedSourceKey == curKeyStr) ||
            wasAutoStopped ||
            prePlaySuspect;
        if (gaplessNeedRebuild && canClearOnRebuild) {
          if (!wasAutoStopped &&
              _sourceBuiltThisProcess &&
              _lastCommittedSourceKey == curKeyStr) {
            final mid = prePlayMidTarget > Duration.zero
                ? prePlayMidTarget
                : _midStreamRestoreTarget(curKeyStr);
            if (_pendingRestoreSeek == null && mid > Duration.zero) {
              _pendingRestoreSeek = mid;
              _lastPosition = mid;
              setMidRestoreSeek = true;
            }
          }
          await _clearTrackCachesForRetry(cur.key);
          if (entryToken != _playGen) {
            if (setMidRestoreSeek) _pendingRestoreSeek = null;
            return;
          }
        }
        final gen = ++_playGen;
        entryToken = gen;
        final built = await _buildOrNotify(
          fromFullIndex: idx,
          autoplay: false,
          what: 'sesi yang dipulihkan',
          gen: gen,
          firstOnly: true,
          userCommand: true,
        );
        if (gen != _playGen) {
          if (setMidRestoreSeek) _pendingRestoreSeek = null;
          return;
        }
        if (!built) {
          if (setMidRestoreSeek) _pendingRestoreSeek = null;
          Observability.instance.log(
            'putar-gagal-tanpa-sumber',
            '"${engine.current!.title}": pembangunan sumber sesi pulih gagal total — niat putar tidak dinyalakan',
          );
          try {
            await _player.stop();
          } catch (_) {
            /* pemain memang belum tentu bersumber */
          }
          await db.clearStreamCacheFor(engine.current!.key);
          _reconcileFailedPlayCommand(attempted: engine.current!);
          return;
        }
        final seek = _pendingRestoreSeek;
        _pendingRestoreSeek = null;
        if (seek != null && seek > Duration.zero) {
          try {
            await _player.seek(seek);
          } catch (_) {
            /* posisi awal gagal: putar dari 0 */
          }
          _lastPosition = seek;
        }
        if (gen != _playGen) return;
        unawaited(_extendSourceToQueue(gen: gen));
      } else {
        Observability.instance.log(
          'putar-gagal-tanpa-sumber',
          '"${engine.current!.title}": trek berjalan di luar antrean — niat putar tidak dinyalakan',
        );
        return;
      }
    }
    if (shouldRewindBeforePlay(_player.processingState)) {
      _repeatDetector.noteLegitRestart();
      try {
        await _player.seek(Duration.zero);
      } catch (_) {
        /* putar-balik gagal: play() tetap dicoba di bawah */
      }
      if (entryToken != _playGen) return;
    }
    if (engine.current != null && _trackStartedKey != engine.current!.key) {
      _stampTrackStarted(engine.current!.key);
    }
    _startPlaybackAsync(_player);
  }

  /// Jeda dari SISTEM (interupsi fokus, perangkat audio terputus) — bukan
  /// kehendak pengguna: tidak menyentuh hak lanjut-otomatis, tidak dihitung
  /// pola tekan Mode Berkendara (interupsi harus menjeda seketika).
  Future<void> _pauseFromSystem() async {
    // Ronde 8092 D2 (R8a): sebab jeda sistem dicatat di pintunya.
    _lastPauseCause = PauseCause.system;
    _playIntentActive = false;
    ++_playGen;
    // Instrumentasi regresi interupsi: jeda sistem selalu tercatat agar
    // rantai peristiwa → jeda → (lanjut?) dapat diaudit dari log insiden.
    Observability.instance.log(
      'jeda-sistem',
      '"${engine.current?.title}" playingSebelum=${_activePlayer.playing}',
    );
    if (_xfRamping) _xfCancelPreload();
    await _activePlayer.pause();
    _scheduleSave(immediate: true);
  }

  @override
  Future<void> pause() async {
    if (drivingPatterns && !_patternResolving) {
      _patternPress();
      return;
    }
    // Jeda MANUAL (UI, notifikasi, tombol perangkat, perintah suara):
    // lengket — membatalkan hak lanjut-otomatis dari interupsi yang
    // sedang berjalan, dan tidak ada peristiwa pelepasan fokus yang boleh
    // menghidupkan putar sesudahnya (matriks interupsi 2.2).
    _resumeAfterInterruption = false;
    _interruptionPausedAt = null;
    // Ronde 8092 D2 (R8a): sebab jeda pengguna dicatat di pintunya.
    _lastPauseCause = PauseCause.user;
    _playIntentActive = false;
    ++_playGen;
    // Sumber yang sudah terkomit di pemutar aktif tetap milik pemiliknya
    // melewati kenaikan generasi jeda agar seek/galat pasca-jeda tak gugur.
    final curKey = engine.current?.key.toString();
    final activeOwner = _playerOwners[_activePlayer];
    if (curKey != null &&
        curKey == _lastCommittedSourceKey &&
        activeOwner?.trackKey == curKey) {
      _playerOwners[_activePlayer] = (trackKey: curKey, gen: _playGen);
    }
    Observability.instance.log(
      'jeda-manual',
      '"${engine.current?.title}" playingSebelum=${_activePlayer.playing}',
    );
    if (_xfRamping) _xfCancelPreload();
    await _activePlayer.pause();
    _scheduleSave(immediate: true);
  }

  /// Pudar tidur lalu jeda (USER-FLOW F-10). F2.5: jalur utama kini
  /// peredupan di bentang AKHIR timer ([beginSleepFade]) — saat timer
  /// berbunyi volume sudah nol, jadi di sini tinggal jeda + pulihkan
  /// faktor. Jalur warisan 30 detik tetap ada sebagai jaring pengaman
  /// bila berbunyi tanpa peredupan pendahulu (mis. durasi trek tak
  /// diketahui pada mode akhir-lagu). Faktor pudar selalu dipulihkan ke
  /// 1 agar putaran berikutnya bersuara penuh. Aman dipanggil saat tidak
  /// berbunyi (langsung jeda).
  Future<void> fadeOutAndPause() async {
    _sleepFadeTimer?.cancel();
    _sleepFadeTimer = null;
    if (_sleepFaded || _sleepFade <= 0.001) {
      _sleepFaded = false;
      await pause();
      _sleepFade = 1.0;
      await _applyVolume();
      return;
    }
    if (!_activePlayer.playing) {
      await pause();
      return;
    }
    if (_sleepFade < 0.999) {
      // Peredupan pendahulu sedang berjalan saat timer berbunyi lebih
      // dulu: selesaikan singkat (≤1,5 detik) dari nilai sekarang ke 0.
      final from = _sleepFade;
      for (var i = 1; i <= 5; i++) {
        _sleepFade = from * (1 - i / 5);
        await _applyVolume();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!_activePlayer.playing) break;
      }
      await pause();
      _sleepFade = 1.0;
      await _applyVolume();
      return;
    }
    for (var i = 1; i <= 30; i++) {
      _sleepFade = 1 - i / 30;
      await _applyVolume();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!_activePlayer.playing) break; // pengguna menjeda di tengah pudar
    }
    await pause();
    _sleepFade = 1.0;
    await _applyVolume();
  }

  /// D-32: aksi kustom notifikasi — sakelar suka trek berjalan, disambungkan
  /// app ke LibraryController lewat [onToggleLikeRequest].
  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == 'toggleLike') {
      try {
        onToggleLikeRequest?.call();
      } catch (_) {}
      return;
    }
    await super.customAction(name, extras);
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _playIntentActive = false;
    ++_playGen;
    _extendPendingWindow = false;
    _extendPendingQueue = false;
    _extendPendingQueueGen = null;
    _recoveryPending = false;
    _clearPendingRecoveryFields();
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _probationCutPending = false;
    _doorCutCurrentKey = null;
    _doorCutKeysThisEpisode.clear();
    _doorCutTerminalTrack = null;
    _coherence.reset();
    _loadingWatchdog.reset();
    _attemptClock.stop();
    _saveTimer?.cancel();
    _saveTimer = null;
    _refillRetryTimer?.cancel();
    _refillRetryTimer = null;
    _sleepFadeTimer?.cancel();
    _sleepFadeTimer = null;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _patternTimer?.cancel();
    _patternTimer = null;
    _visWatchdogTimer?.cancel();
    _visWatchdogTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _stallTimer?.cancel();
    _stallTimer = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
    _advanceVerifyTimer?.cancel();
    _advanceVerifyTimer = null;
    _duckRampTimer?.cancel();
    _duckRampTimer = null;
    _stopXfMonitor();
    await _player.stop();
    await _playerB.stop();
    // Ronde Kresek: handler berhenti = semua efek native dilepas (EQ +
    // Visualizer kedua pemain), jangan biarkan instance menempel ke sesi
    // pemain yang sudah berhenti.
    await _fx.fxReleaseAll();
    _fxTracker.clear();
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) {
    // Ronde 8087: seek pengguna pada trek yang sama adalah mulai-ulang
    // yang sah bagi detektor (keputusan 3b) — tandai SEBELUM seek-nya.
    _repeatDetector.noteLegitRestart();
    // Ronde C4: seek pengguna menang — pelacak pemantau potong hanya
    // diselaraskan ke posisi tujuan, tidak pernah menembak karenanya.
    _silenceEngine.syncPosition(position.inMilliseconds);
    // Batalkan ramp crossfade yang berjalan agar seek pengguna pada trek
    // aktif tidak lenyap ditelan tukar pemain di ujung ramp.
    if (_xfMode && _xfRamping) {
      _xfCancelPreload();
    }
    final targetKey = _activeSeekTargetKey;
    if (targetKey != null) {
      _recentUserSeekKey = targetKey;
      _recentUserSeekPos = position;
      _recentUserSeekAt = DateTime.now();
      final cur = engine.current;
      final p = _activePlayer;
      final loadBusy = (_playerLoadsInFlight[p] ?? 0) > 0 ||
          (_xfMode && _xfInstallBusy) ||
          (!_xfMode &&
              (_gaplessBuildsInFlight > 0 ||
                  _glAnchor.isSet ||
                  p.processingState == ProcessingState.loading)) ||
          _recovering;
      if (cur != null &&
          !loadBusy &&
          (p.audioSource == null || p.processingState == ProcessingState.idle)) {
        _clearPendingLoadSeek();
        return _wakeAndSeekFromIdle(cur, position);
      }
      if (_shouldDeferSeek(targetKey)) {
        _pendingLoadSeekKey = targetKey;
        _pendingLoadSeekPos = position;
        if (_recoveringMidStreamKey == targetKey ||
            (_recoveryOwnsCurrentGen && _pendingRestoreSeek != null)) {
          _pendingRestoreSeek = position;
          _lastPosition = position;
        }
        return Future<void>.value();
      }
      _healthyBaselinePos = position > Duration.zero ? position : Duration.zero;
      _clearPendingLoadSeek();
      if (_canRecordSoundedAnchor(_activePlayer, targetKey,
          requirePlaying: false)) {
        _soundedCommittedKey = targetKey;
        _lastSoundedPosition = position > Duration.zero ? position : Duration.zero;
        _lastSoundedAt = DateTime.now();
      }
    } else {
      _clearPendingLoadSeek();
    }
    return _activePlayer.seek(position);
  }

  /// : membangunkan sumber yang jatuh ke `idle` (atau belum punya
  /// `audioSource`) langsung pada posisi sasaran saat pengguna melakukan seek.
  Future<void> _wakeAndSeekFromIdle(Track cur, Duration position) async {
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final preSeekSuspect = networkSuspect;
    final shouldAutoplay = _playIntentActive || wasAutoStopped;
    if (shouldAutoplay) {
      _notePlayIntent();
    } else {
      _stopped = false;
      _ensureRuntimeTimers();
    }
    final gen = ++_playGen;
    _pendingRestoreSeek = position;
    _lastPosition = position;
    _lastPositionFromPostCommitIdle = false;
    _healthyBaselinePos = position > Duration.zero ? position : Duration.zero;
    if (wasAutoStopped || preSeekSuspect) {
      await _clearTrackCachesForRetry(cur.key);
      if (_stopped || gen != _playGen || engine.current?.key != cur.key) {
        if (gen == _playGen) _pendingRestoreSeek = null;
        return;
      }
    }
    Observability.instance.log(
      'seek-bangunkan-sumber',
      '"${cur.title}" posisi=${position.inMilliseconds} md '
          'jalur=${_xfMode ? 'crossfade' : 'gapless'} autoplay=$shouldAutoplay',
    );
    if (_xfMode) {
      try {
        await _xfPlayCurrent(
          cur,
          initialPosition: position,
          gen: gen,
          autoplay: shouldAutoplay,
        );
      } catch (e, st) {
        _routeXfCommandHeadFailure(
          e,
          st,
          what: '"${cur.title}"',
          attempted: cur,
          gen: gen,
        );
      } finally {
        if (gen == _playGen) _pendingRestoreSeek = null;
      }
      return;
    }
    final idx = _currentFullIndex;
    if (idx < 0) {
      _pendingRestoreSeek = null;
      return;
    }
    Object? buildFailure;
    final built = await _buildOrNotify(
      fromFullIndex: idx,
      autoplay: shouldAutoplay,
      what: '"${cur.title}"',
      gen: gen,
      firstOnly: true,
      userCommand: true,
      notifyPrepareFailure: false,
      onBuildFailed: (e) => buildFailure = e,
    );
    if (gen != _playGen) return;
    _pendingRestoreSeek = null;
    if (!built && buildFailure != null) {
      _handOffCommandHeadFailure(buildFailure!, attempted: cur, gen: gen);
      return;
    }
    if (!built) {
      _reconcileFailedPlayCommand(attempted: cur);
      return;
    }
    if (position > Duration.zero &&
        (_player.position - position).abs() >
            const Duration(milliseconds: 1500)) {
      try {
        await _player.seek(position);
      } catch (_) {}
      _lastPosition = position;
    }
    _stampTrackStarted(cur.key);
    unawaited(_extendSourceToQueue(gen: gen));
  }

  /// Ronde 8092 (F6): instrumentasi pintu skip — satu entri per
  /// perintah lompat + sampel ketuk→bunyi jalur skip. GateMetrics
  /// tidak membedakan asal sampel (satu ember bersama dengan
  /// playTracks), jadi pengisian _playIntentAt di sini memang
  /// mencampur sampel lompat ke ember yang sama — diterima apa
  /// adanya sesuai desain GateMetrics saat ini.
  void _logPerintahLompat(String arah, Track? asal, String tujuan) {
    _playIntentAt = DateTime.now();
    Observability.instance.log(
      'perintah-lompat',
      'arah=$arah jalur=${_xfMode ? 'crossfade' : 'gapless'} '
          'dari="${asal?.title}" (${asal?.key}) ke=$tujuan',
    );
  }

  /// B-22: nyalakan pengejar jangkar gapless (tunggal — panggilan saat
  /// pengejar hidup adalah no-op; ia membaca ulang jangkar tiap putaran).
  void _kickGaplessChase() {
    if (_glChaseRunning) return;
    _glChaseRunning = true;
    unawaited(_runGaplessChase());
  }

  /// Pengejar jangkar: seek ABSOLUT ke indeks jendela jangkar, lalu
  /// nilai ulang — jangkar bisa maju lagi selama seek terbang. Berhenti
  /// saat jangkar terinvalidasi (generasi/jendela berubah), target di
  /// luar jendela (blok ekor yang menangani), pemain mencapai/melewati
  /// jangkar, atau seek tak menghasilkan kemajuan tanpa ketukan baru
  /// (sisanya urusan eskalasi _verifyAdvance yang dipersenjatai ketukan).
  Future<void> _runGaplessChase() async {
    try {
      while (true) {
        if (_xfMode) return;
        if (!_glAnchor.isValidForChase(
          currentGen: _playGen,
          windowNow: _sourceTracks,
        )) {
          return;
        }
        final wIdx = _glAnchor.windowIndex;
        if (wIdx < 0) return;
        final booked = _lastBookSourceIndex;
        if (booked >= wIdx) {
          // Mendarat (atau terlewati oleh kemajuan alami): burst tuntas.
          final resume = _glAnchor.resume;
          _glAnchor.clear();
          if (resume && !_player.playing) _startPlaybackAsync(_player);
          return;
        }
        final key = _glAnchor.key!;
        final genAtSeek = _glAnchor.gen;
        _skipTargets.record(key, DateTime.now());
        try {
          await _player.seek(Duration.zero, index: wIdx);
        } catch (_) {
          return; // jaring pengaman: _verifyAdvance milik ketukan
        }
        if (_lastBookSourceIndex <= booked && _glAnchor.gen == genAtSeek) {
          await Future<void>.delayed(Duration.zero);
        }
        if (_lastBookSourceIndex <= booked && _glAnchor.gen == genAtSeek) {
          return; // tak ada kemajuan & tak ada ketukan baru
        }
      }
    } finally {
      _glChaseRunning = false;
    }
  }

  bool _hasEngineNextTarget() =>
      engine.current != null &&
      (engine.effectiveQueue.isNotEmpty ||
          (engine.repeat == RepeatMode.all &&
              (engine.context?.tracks.length ?? 0) > 1));

  @override
  Future<void> skipToNext() async {
    // Ronde 8063: navigasi trek di dalam sesi berjalan — timer tidur
    // aktif TIDAK dibatalkan (kait khusus navigasi; lihat
    // SleepService.handleManualTrackSkip).
    try {
      onManualTrackSkip?.call();
    } catch (_) {}
    final targetIsXf = pendingTransitionMode != null
        ? pendingTransitionMode == 'crossfade'
        : _xfMode;
    final switchingFromXf = pendingTransitionMode == 'gapless' && _xfMode;
    final wasAutoStoppedSkip = _lastPauseCause == PauseCause.autoStop;
    final preSkipSuspect = networkSuspect;
    final ignoreGlWindow = shouldBypassGaplessWindowOnSkip(
      targetIsXf: targetIsXf,
      switchingFromXf: switchingFromXf,
      recoveryOwnsCurrentGen: _recoveryOrPendingOwnsCurrentGen,
      wasAutoStopped: wasAutoStoppedSkip,
      networkSuspect: preSkipSuspect,
      processingState: _player.processingState,
      playing: _player.playing,
      hasAudioSource: _player.audioSource != null,
    );
    ({Track? target, bool wasValid, bool pastEnd})? glAdv;
    Track? glTarget;
    if (!ignoreGlWindow) {
      glAdv = _glAnchor.advance(
        validGen: _playGen,
        stampGen: _playGen + 1,
        windowNow: _sourceTracks,
        bookedIndex: _lastBookSourceIndex >= 0
            ? _lastBookSourceIndex
            : (_player.currentIndex ?? -1),
        effectiveQueue: engine.effectiveQueue,
        resumeOnCreate: false,
      );
      if (glAdv.target == null && !glAdv.wasValid) _glAnchor.clear();
      glTarget = glAdv.target;
      if (glAdv.pastEnd && glAdv.wasValid && engine.repeat != RepeatMode.all) {
        _glAnchor.gen = _playGen;
        if (engine.autoplayActive) {
          final entryGen = _playGen;
          await _maybeRefill();
          if (_stopped || entryGen != _playGen) return;
          glAdv = _glAnchor.advance(
            validGen: _playGen,
            stampGen: _playGen + 1,
            windowNow: _sourceTracks,
            bookedIndex: _lastBookSourceIndex >= 0
                ? _lastBookSourceIndex
                : (_player.currentIndex ?? -1),
            effectiveQueue: engine.effectiveQueue,
            resumeOnCreate: false,
          );
          if (glAdv.target == null && !glAdv.wasValid) _glAnchor.clear();
          glTarget = glAdv.target;
          if (glTarget == null && glAdv.wasValid) _glAnchor.gen = _playGen;
        }
        if (glTarget == null) {
          _logPerintahLompat(
            'next',
            engine.current,
            '(antrean efektif kosong)',
          );
          notices.add(l10n.noticeQueueEnded);
          return;
        }
      }
    }
    final glWrapDelegated =
        glAdv != null && glAdv.pastEnd && glAdv.wasValid && glTarget == null;
    final hasWindowNext =
        !ignoreGlWindow &&
        glTarget == null &&
        !glWrapDelegated &&
        _player.hasNext;
    if (!hasWindowNext && glTarget == null && !_hasEngineNextTarget()) {
      final canRefill =
          engine.autoplayActive &&
          (targetIsXf ||
              !(engine.repeat == RepeatMode.all &&
                  (engine.context?.tracks.length ?? 0) > 1));
      if (canRefill) {
        final entryGen = _playGen;
        await _maybeRefill();
        if (_stopped || entryGen != _playGen) return;
      }
      if (!_hasEngineNextTarget() &&
          (ignoreGlWindow || !_player.hasNext || glWrapDelegated)) {
        _logPerintahLompat('next', engine.current, '(antrean efektif kosong)');
        notices.add(l10n.noticeQueueEnded);
        return;
      }
    }
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    if (ignoreGlWindow && !targetIsXf) {
      _glAnchor.clear();
      _cancelAdvanceVerify();
    }
    // : perintah manual = batas lagu. Bila alih ke gapless, _player
    // menganggur (crossfade memakai pemain aktif lain) — catat status putar
    // agar sesudah lompat, putaran dipulihkan (tanpa ini Next berakhir sunyi).
    bool? resumeAfterSkip;
    if (pendingTransitionMode != null) {
      resumeAfterSkip = _activePlayer.playing;
      transitionMode = pendingTransitionMode!;
      pendingTransitionMode = null;
      if (!_xfMode) {
        _xfActiveB = false;
        _stopXfMonitor();
      }
    }
    if (!ignoreGlWindow &&
        glAdv != null &&
        !glAdv.wasValid &&
        glTarget != null &&
        resumeAfterSkip == true) {
      _glAnchor.resume = true;
    }
    // Ronde 8092 (F6): catat perintah lompat ini di pintunya.
    _logPerintahLompat(
      'next',
      engine.current,
      glTarget != null
          ? '"${glTarget.title}" (${glTarget.key})'
          : engine.effectiveQueue.isNotEmpty
              ? '"${engine.effectiveQueue.first.title}" (${engine.effectiveQueue.first.key})'
              : '(antrean efektif kosong)',
    );
    final gen = ++_playGen;
    if (!_xfMode && !ignoreGlWindow && _glAnchor.isSet) {
      _glAnchor.gen = gen;
    }
    if (_xfMode) {
      _sourceTracks = [];
      await _xfSkipNextCore(gen: gen);
      return;
    }
    final wasPlaying = resumeAfterSkip ?? _player.playing;
    final cur = engine.current;
    final curKey = cur?.key;
    final nextKey = engine.effectiveQueue.isNotEmpty
        ? engine.effectiveQueue.first.key
        : null;
    // Prev/next manual: skip < 30 dtk yang diinisiasi pengguna pada trek berjalan = sinyal negatif bila melompat.
    final effPos = _effectiveCurrentTrackPosition();
    if (cur != null &&
        effPos < const Duration(seconds: 30) &&
        effPos > const Duration(seconds: 3)) {
      engine.noteSkipped(cur);
    }
    if (engine.repeat == RepeatMode.one) {
      // Repeat-satu dilepas sementara untuk lompatan eksplisit.
      await _player.seek(Duration.zero);
      if (gen != _playGen) return;
    }
    if (!ignoreGlWindow && glTarget != null && _glAnchor.windowIndex >= 0) {
      // Target di dalam jendela: persenjatai verifikasi ke target
      // ketukan ini (target tergantikan per ketukan — jaring eskalasi
      // selalu menunjuk jangkar terakhir), lalu kejar secara asinkron.
      final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
      _refreshIntentOnActiveSkip();
      if (curKey != null && glTarget.key != curKey) {
        _verifyAdvance(curKey, glTarget.key, 'skip-manual', gen: gen);
      }
      _kickGaplessChase();
      if (wasAutoStopped && !_player.playing) _startPlaybackAsync(_player);
      return;
    }
    if (!ignoreGlWindow &&
        _player.hasNext &&
        glTarget == null &&
        !glWrapDelegated) {
      // Ronde 8063 / B-05: rekam target lompatan perintah pada antrean FIFO.
      final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
      _refreshIntentOnActiveSkip();
      if (nextKey != null) _skipTargets.record(nextKey, DateTime.now());
      await _player.seekToNext();
      if (gen != _playGen) return;
      if (curKey != null && nextKey != null && nextKey != curKey) {
        _verifyAdvance(curKey, nextKey, 'skip-manual', gen: gen);
      }
      if ((resumeAfterSkip == true || wasAutoStopped) && !_player.playing) {
        _startPlaybackAsync(_player);
      }
      return;
    }
    // B-02: saat !_player.hasNext, majukan mesin secara sinkron dalam urutan
    // tekan lalu bangun jendela firstOnly tepat di target — bebas antrean
    // _rebuildTail pada trek lama yang membuang N-1 ketukan saat rentetan.
    if (engine.effectiveQueue.isEmpty &&
        engine.autoplayActive &&
        !(engine.repeat == RepeatMode.all &&
            (engine.context?.tracks.length ?? 0) > 1)) {
      await _maybeRefill();
      if (gen != _playGen) return;
    }
    // B-22: target jangkar di luar jendela — jalan kaki sinkron sampai
    // kunci jangkar (bukan satu langkah), lalu jangkar selesai dipakai.
    // Jalan kaki yang berhenti dini (antrean berubah di tengah burst)
    // mendarat di posisi jalan kaki terakhir — degradasi yang jujur.
    Track? next;
    if (glTarget != null) {
      var steps = 0;
      while (engine.current?.key != glTarget.key && steps < 64) {
        if (engine.takeNextForCrossfade(manualSkip: true) == null) break;
        steps++;
      }
      _glAnchor.clear();
      next = steps > 0 ? engine.current : null;
    } else {
      next = engine.takeNextForCrossfade(manualSkip: true);
    }
    if (next != null) _tailMutVersion++;
    if (next == null) {
      _refreshCommittedOwnerGen();
      notices.add(l10n.noticeQueueEnded);
      return;
    }
    final activeSkip = _canRefreshSkipIntent;
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    _refreshIntentOnActiveSkip();
    if (cur != null && cur.key != next.key) {
      _closeTrackEvent(cur, completed: false);
      _resetTrackRetryBudget(cur);
    }
    if (cur == null || cur.key != next.key) _resetTrackRetryBudget(next);
    _pendingRestoreSeek = null;
    _clearPendingLoadSeek();
    _lastPosition = Duration.zero;
    mediaItem.add(_toMediaItem(next));
    _emitQueue();
    if (wasAutoStoppedSkip || preSkipSuspect) {
      await _clearTrackCachesForRetry(next.key);
      if (gen != _playGen) return;
    }
    Object? buildFailure;
    final built = await _buildOrNotify(
      fromFullIndex: _currentFullIndex,
      autoplay: wasPlaying || activeSkip,
      what: '"${next.title}"',
      gen: gen,
      firstOnly: true,
      userCommand: true,
      notifyPrepareFailure: !activeSkip,
      onBuildFailed: activeSkip ? (e) => buildFailure = e : null,
    );
    if (gen != _playGen) return;
    if (!built && activeSkip && buildFailure != null) {
      _handOffCommandHeadFailure(buildFailure!, attempted: next, gen: gen);
      return;
    }
    if (!built) {
      _reconcileFailedPlayCommand(attempted: next);
      return;
    }
    if (wasAutoStopped && !wasPlaying && !_player.playing) {
      _startPlaybackAsync(_player);
    }
    _stampTrackStarted(next.key);
    _emitQueue();
    unawaited(_extendSourceToQueue(gen: gen));
    unawaited(_maybeRefill());
  }

  @override
  Future<void> skipToPrevious() async {
    // Ronde 8063: navigasi trek di dalam sesi berjalan — timer tidur
    // aktif TIDAK dibatalkan (kait khusus navigasi; lihat
    // SleepService.handleManualTrackSkip).
    try {
      onManualTrackSkip?.call();
    } catch (_) {}
    final effectivePos = _effectiveCurrentTrackPosition();
    // B-22: perintah Mundur membatalkan jangkar Next & verifikasi maju tertunda.
    _glAnchor.clear();
    _cancelAdvanceVerify();
    _clearPendingLoadSeek();
    // : perintah manual = batas lagu (pemulihan putar seperti skipToNext).
    bool? resumeAfterSkip;
    if (pendingTransitionMode != null) {
      resumeAfterSkip = _activePlayer.playing;
      transitionMode = pendingTransitionMode!;
      pendingTransitionMode = null;
      if (!_xfMode) {
        _xfActiveB = false;
        _stopXfMonitor();
      } else {
        _sourceTracks = [];
      }
    }
    // Ronde 8092 (F6): catat perintah lompat ini di pintunya.
    final prevPosOver3 = effectivePos > const Duration(seconds: 3);
    String prevTujuan;
    if (prevPosOver3) {
      prevTujuan = 'ulang trek berjalan "${engine.current?.title}"';
    } else if (!_xfMode &&
        _player.hasPrevious &&
        (_player.currentIndex ?? 0) > 0 &&
        (_player.currentIndex ?? 0) <= _sourceTracks.length) {
      final pt = _sourceTracks[(_player.currentIndex ?? 1) - 1];
      prevTujuan = '"${pt.title}" (${pt.key}) [jendela]';
    } else if (engine.played.isNotEmpty) {
      final pt = engine.played.last;
      prevTujuan = '"${pt.title}" (${pt.key}) [riwayat]';
    } else {
      prevTujuan = 'ulang trek berjalan "${engine.current?.title}"';
    }
    _logPerintahLompat('previous', engine.current, prevTujuan);
    if (_xfMode) {
      _sourceTracks = [];
      await _xfSkipPrevious();
      return;
    }
    final entryGen = _playGen;
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final prePrevSuspect = networkSuspect;
    // Konvensi (PRD 5.4): > 3 dtk → ulang dari awal; ≤ 3 dtk → trek sebelumnya.
    if (effectivePos > const Duration(seconds: 3)) {
      // Ronde 8087: restart trek berjalan = mulai-ulang sah.
      _repeatDetector.noteLegitRestart();
      if (engine.current != null) _refreshIntentOnActiveSkip();
      await seek(Duration.zero);
    } else {
      final abortedRecovery =
          _recoveryOrPendingOwnsCurrentGen ||
          (_recoveringMidStreamKey != null &&
              _recoveringMidStreamKey == engine.current?.key.toString()) ||
          _currentGenGaplessBuildsInFlight > 0;
      final bypassWindow = shouldBypassGaplessWindowOnSkip(
        targetIsXf: false,
        switchingFromXf: false,
        recoveryOwnsCurrentGen: abortedRecovery,
        wasAutoStopped: wasAutoStopped,
        networkSuspect: prePrevSuspect,
        processingState: _player.processingState,
        playing: _player.playing,
        hasAudioSource: _player.audioSource != null,
      );
      switch (gaplessPreviousStep(
        hasPreviousInWindow: _player.hasPrevious,
        hasSessionHistory: engine.played.isNotEmpty,
      )) {
        case GaplessPreviousStep.windowPrevious:
          _probationActive = false;
          _probationCandidateKey = null;
          if (bypassWindow && engine.played.isNotEmpty) {
            await _previousViaHistoryCore(
              autoplay: resumeAfterSkip ?? _canRefreshSkipIntent,
            );
            return;
          }
          if (abortedRecovery) ++_playGen;
          if (bypassWindow) {
            final cur = engine.current;
            final allowAutoplay = resumeAfterSkip ?? _canRefreshSkipIntent;
            if (cur != null) {
              if (_canRefreshSkipIntent) _refreshIntentOnActiveSkip();
              final preGen = _playGen;
              await _clearTrackCachesForRetry(cur.key);
              if (preGen != _playGen) return;
              final gen = ++_playGen;
              Object? buildFailure;
              final built = await _buildOrNotify(
                fromFullIndex: _currentFullIndex,
                autoplay: allowAutoplay,
                what: '"${cur.title}"',
                gen: gen,
                firstOnly: true,
                userCommand: true,
                notifyPrepareFailure: false,
                onBuildFailed: (e) => buildFailure = e,
              );
              if (gen != _playGen) return;
              if (!built && buildFailure != null) {
                _handOffCommandHeadFailure(
                  buildFailure!,
                  attempted: cur,
                  gen: gen,
                );
              }
              return;
            }
          }
          if (engine.current != null) _refreshIntentOnActiveSkip();
          await _player.seekToPrevious();
          if (abortedRecovery) return;
        case GaplessPreviousStep.historyPrevious:
          _probationActive = false;
          _probationCandidateKey = null;
          await _previousViaHistoryCore(
            autoplay: resumeAfterSkip ?? _canRefreshSkipIntent,
          );
          return;
        case GaplessPreviousStep.restartCurrent:
          // Ronde 8087: restart trek berjalan = mulai-ulang sah.
          _repeatDetector.noteLegitRestart();
          final cur = engine.current;
          final allowAutoplay = _canRefreshSkipIntent;
          if (cur != null) _refreshIntentOnActiveSkip();
          final curBusy =
              cur != null &&
              _currentGenGaplessBuildsInFlight > 0;
          final sourceDead = _player.audioSource == null ||
              _player.processingState == ProcessingState.idle;
          if (!curBusy &&
              cur != null &&
              (wasAutoStopped || sourceDead || bypassWindow)) {
            if (wasAutoStopped || prePrevSuspect) {
              await _clearTrackCachesForRetry(cur.key);
              if (entryGen != _playGen) return;
            }
            final gen = ++_playGen;
            Object? buildFailure;
            final built = await _buildOrNotify(
              fromFullIndex: _currentFullIndex,
              autoplay: allowAutoplay,
              what: '"${cur.title}"',
              gen: gen,
              firstOnly: true,
              userCommand: true,
              notifyPrepareFailure: false,
              onBuildFailed: (e) => buildFailure = e,
            );
            if (gen != _playGen) return;
            if (!built && buildFailure != null) {
              _handOffCommandHeadFailure(
                buildFailure!,
                attempted: cur,
                gen: gen,
              );
            }
            return;
          }
          await seek(Duration.zero);
          if (curBusy) return;
      }
    }
    if (entryGen != _playGen) return;
    if ((resumeAfterSkip == true || wasAutoStopped) && !_player.playing) {
      _startPlaybackAsync(_player);
    }
  }

  /// Mundur gapless lewat riwayat sesi (Ronde 8055): dipakai saat trek yang
  /// baru saja didengar tidak lagi berada di jendela sumber berjalan.
  Future<void> _previousViaHistoryCore({bool autoplay = false}) async {
    final entryToken = _playGen;
    final target = engine.played.last;
    if (offlineMode && !isOfflinePlayable(target)) {
      await _player.seek(Duration.zero);
      if (autoplay && entryToken == _playGen && !_player.playing) {
        _startPlaybackAsync(_player);
      }
      return;
    }
    final activeSkip = _canRefreshSkipIntent || autoplay;
    final wasAutoStopped = _lastPauseCause == PauseCause.autoStop;
    final prePrevSuspect = networkSuspect;
    final gen = ++_playGen;
    if (activeSkip) _notePlayIntent();
    final prev = engine.current;
    engine.restorePlayed(engine.played.length - 1);
    _tailMutVersion++;
    final restored = engine.current;
    if (restored == null) {
      _refreshCommittedOwnerGen();
      return;
    }
    if (prev != null && prev.key != restored.key) {
      _closeTrackEvent(prev, completed: false);
    }
    _pendingRestoreSeek = null; // navigasi eksplisit: seek pulih batal
    _lastPosition = Duration.zero;
    mediaItem.add(_toMediaItem(restored));
    _emitQueue();
    if (wasAutoStopped || prePrevSuspect) {
      await _clearTrackCachesForRetry(restored.key);
      if (gen != _playGen) return;
    }
    Object? buildFailure;
    final built = await _buildOrNotify(
      fromFullIndex: _currentFullIndex,
      autoplay: autoplay,
      what: '"${restored.title}"',
      gen: gen,
      firstOnly: true,
      userCommand: true,
      notifyPrepareFailure: !activeSkip,
      onBuildFailed: activeSkip ? (e) => buildFailure = e : null,
    );
    if (gen != _playGen) return;
    if (!built && activeSkip && buildFailure != null) {
      _handOffCommandHeadFailure(
        buildFailure!,
        attempted: restored,
        gen: gen,
      );
      return;
    }
    if (!built) {
      _reconcileFailedPlayCommand(attempted: restored);
      return;
    }
    if (wasAutoStopped && !autoplay && !_player.playing) {
      _startPlaybackAsync(_player);
    }
    _stampTrackStarted(restored.key);
    _emitQueue();
    unawaited(_extendSourceToQueue(gen: gen));
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    _pendingRestoreSeek = null; // lompatan eksplisit: seek pulih batal
    final full = engine.fullQueue;
    if (index < 0 || index >= full.length) return;
    await jumpTo(full[index].key);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode mode) async {
    engine.repeat = switch (mode) {
      AudioServiceRepeatMode.one => RepeatMode.one,
      AudioServiceRepeatMode.all ||
      AudioServiceRepeatMode.group => RepeatMode.all,
      AudioServiceRepeatMode.none => RepeatMode.off,
    };
    await _activePlayer.setLoopMode(
      engine.repeat == RepeatMode.one ? LoopMode.one : LoopMode.off,
    );
    if (_xfMode && engine.repeat == RepeatMode.one && _xfRamping) {
      _xfCancelPreload();
      await _applyVolume();
    }
    playbackState.add(playbackState.value.copyWith(repeatMode: mode));
    _emitQueue();
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode mode) {
    return _serial(() async {
      // Kontrol sistem hanya mengenal acak/mati: mode smart dipertahankan bila
      // sistem meminta 'acak' (sakelar Acak Cerdas di panel yang mengelolanya).
      if (mode == AudioServiceShuffleMode.none) {
        if (engine.shuffle != ShuffleMode.off) {
          engine.shuffle = ShuffleMode.off;
          engine.restoreSmartShuffleOrder();
          _tailMutVersion++;
          if (_xfMode &&
              _xfPreloaded != null &&
              !_xfRamping &&
              _xfHead?.key != _xfPreloaded!.key) {
            _xfCancelPreload();
          }
          await db.setPref('playback.smartShuffle', false);
          await db.setPref('playback.shuffle', false);
          playbackState.add(playbackState.value.copyWith(shuffleMode: mode));
          _emitQueue();
          try {
            await _syncTailAfterMutation('acak mati dari tombol putar');
          } catch (e) {
            Observability.instance.log('acak-sinkron-gagal', '$e');
          }
          return;
        }
        engine.shuffle = ShuffleMode.off;
      } else if (engine.shuffle != ShuffleMode.smart) {
        if (engine.shuffle == ShuffleMode.off) {
          engine.shuffle = ShuffleMode.pure;
          engine.applyHonestShuffle();
          _tailMutVersion++;
          if (_xfMode &&
              _xfPreloaded != null &&
              !_xfRamping &&
              _xfHead?.key != _xfPreloaded!.key) {
            _xfCancelPreload();
          }
          await db.setPref('playback.shuffle', true);
          playbackState.add(playbackState.value.copyWith(shuffleMode: mode));
          _emitQueue();
          try {
            await _syncTailAfterMutation(
              'acak jujur menyala dari tombol putar',
            );
          } catch (e) {
            Observability.instance.log('acak-sinkron-gagal', '$e');
          }
          return;
        }
      }
      playbackState.add(playbackState.value.copyWith(shuffleMode: mode));
      _emitQueue();
    });
  }

  // ---------------- pemulihan L-10 ----------------
  /// Kemajuan milik pemulihan untuk mode gapless —
  /// padanan pemulihan dari lompatan crossfade, dibangun dari
  /// jangkar, BUKAN perintah pengguna: tidak menyatakan ulang niat,
  /// tidak menggerakkan jangkar lompatan, dan kegagalan bangunnya
  /// dikembalikan sebagai hasil agar pemulihan yang menghitungnya.
  /// (Perintah lewati publik merekonsiliasi kegagalan bangun menjadi
  /// niat mati tanpa hitungan apa pun — trek yang gagal di sana
  /// tidak pernah dihitung dan tidak pernah memicu berhenti-otomatis.)
  /// Dengan [stepDeadline], bangun yang menggantung ditinggalkan
  /// sebagai [_RecoveryStepTimeout] untuk dihitung pemanggil.
  Future<_RecoveryAdvanceOutcome> _gaplessAdvanceForRecovery({
    Duration? stepDeadline,
  }) async {
    if (_stopped) return _RecoveryAdvanceOutcome.aborted;
    final entryGen = _playGen;
    _glAnchor.clear();
    if (engine.effectiveQueue.isEmpty && engine.autoplayActive) {
      await _maybeRefill();
      if (_stopped || entryGen != _playGen) {
        return _RecoveryAdvanceOutcome.aborted;
      }
    }
    // Sebelum engine bergerak, tunggu
    // penetapan pemasangan yang sedang terbang pada pemain ini.
    // Tanpa tunggu ini, bangun penerus mengantre di belakang
    // pemasangan kepala yang terjepit di inisialisasi aktivasi
    // just_audio — tidak pernah mencapai platform — lalu tenggat
    // langkah menembak bangun yang tidak pernah berjalan dan
    // pengawas menghitung TREK SEHAT penerusnya. Timeout tunggu
    // ditagih ke trek yang pemasangannya terjepit (trek berjalan).
    final wedgedKey = engine.current?.key.toString();
    if (wedgedKey != null) {
      await _awaitInstallSettlement(
        _player,
        wedgedKey: wedgedKey,
        deadline: stepDeadline,
      );
      if (_stopped || entryGen != _playGen) {
        return _RecoveryAdvanceOutcome.aborted;
      }
    }
    final prev = engine.current;
    // Kemajuan tidak pernah
    // MELILIT dan tidak pernah membangun kunci yang sudah
    // terpotong di episode ini. Antrean efektif kosong → keadaan
    // akhir antrean TANPA memanggil penyeleksi (penyeleksilah
    // yang melilit tepat saat antrean efektif kosong). Kandidat
    // terpotong dikonsumsi lalu dilompati; setiap kandidat diambil
    // tepat satu kali dan versi ekor naik per pengambilan, jadi
    // putaran ini selalu berakhir.
    Track? next;
    while (true) {
      if (engine.effectiveQueue.isEmpty) break;
      final candidate = engine.takeNextForCrossfade(manualSkip: true);
      if (candidate == null) break;
      _tailMutVersion++;
      if (_doorCutKeysThisEpisode.contains(candidate.key.toString())) {
        Observability.instance.log(
          'kemajuan-lompati-terpotong',
          'kunci=${candidate.key} "${candidate.title}" — sudah '
              'terpotong di episode ini; kandidat dikonsumsi '
              'tanpa dibangun ulang (jalur=gapless)',
        );
        continue;
      }
      next = candidate;
      break;
    }
    if (next == null) {
      // In door-cut episodes, the end-of-queue notice is owned by the
      // terminal door-cut handler rather than this advance path.
      if (_doorCutKeysThisEpisode.isEmpty) {
        await _endRecoveryQueue();
      }
      return _RecoveryAdvanceOutcome.queueEnded;
    }
    final nextTrack = next;
    if (prev != null && prev.key != next.key) {
      _closeTrackEvent(prev, completed: false);
      _resetTrackRetryBudget(prev);
    }
    if (prev == null || prev.key != next.key) _resetTrackRetryBudget(next);
    _pendingRestoreSeek = null;
    _clearPendingLoadSeek();
    _lastPosition = Duration.zero;
    mediaItem.add(_toMediaItem(next));
    _emitQueue();
    final build = _buildOrNotify(
      fromFullIndex: engine.fullIndexOf(next.key),
      autoplay: true,
      what: '"${next.title}"',
      gen: null,
      firstOnly: true,
    );
    final built = stepDeadline == null
        ? await build
        : await build.timeout(
            stepDeadline,
            onTimeout: () => throw _RecoveryStepTimeout(nextTrack.key.toString()),
          );
    if (built) {
      _stampTrackStarted(next.key);
      _emitQueue();
      unawaited(_extendSourceToQueue(gen: null));
      return _RecoveryAdvanceOutcome.landed;
    }
    if (_recoveryPendingDoorCut) {
      // Bangun terpotong di pintu; potongannya sudah diantrekan ke
      // mesin susulan dan akan dihitung di sana — kemajuan ini tidak
      // boleh menghitungnya sebagai kegagalan asli.
      return _RecoveryAdvanceOutcome.deferredToDoorCut;
    }
    return _RecoveryAdvanceOutcome.failed;
  }

  Future<void> _endRecoveryQueue() async {
    _recoveryPending = false;
    _clearPendingRecoveryFields();
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _probationCutPending = false;
    ++_playGen;
    _playIntentActive = false;
    try {
      await _activePlayer.stop();
    } catch (_) {}
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _doorCutCurrentKey = null;
    _doorCutKeysThisEpisode.clear();
    notices.add(l10n.noticeQueueEnded);
  }

  /// true bila [cur] adalah trek lahir-dari-potongan dan atribusi
  /// pengawas untuknya sudah dialihkan: keadaan akhir antrean bila
  /// vonis tersangka masih hidup; coba-asli sekarang bila cap di
  /// balik kelahirannya sudah menua. Dipakai SEMUA sumber atribusi
  /// pengawas di tik ini (loading, beku-jeda, idle-macet) agar tidak
  /// ada sumber yang menghitung kegagalan asli atas trek yang tidak
  /// pernah dicoba.
  bool _routeCutCurrentWatchdogAttribution(Track cur) {
    if (_doorCutCurrentKey == null ||
        cur.key.toString() != _doorCutCurrentKey) {
      return false;
    }
    if (networkSuspect) {
      unawaited(_enterDoorCutQueueEndedTerminal(cur));
    } else {
      _doorCutCurrentKey = null;
      unawaited(_attemptStuckDoorCutTrack(cur));
    }
    return true;
  }

  /// Keadaan akhir antrean untuk trek yang lahir dari
  /// potongan pintu dan tidak pernah dicoba — antrean sesungguhnya
  /// habis di trek ini. Episode dicatat sebagai berhenti-otomatis
  /// agar penggerak percobaan terjadwal mencobanya secara asli dalam
  /// batas dan semantik capnya, TANPA pemberitahuan
  /// berhenti-otomatis dan tanpa log berhenti-otomatis: tidak ada
  /// kegagalan di sini, hanya antrean yang habis di trek yang belum
  /// pernah dicoba.
  void _broadcastAutoStopState([Track? cur]) {
    final t = cur ?? engine.current;
    if (t != null && mediaItem.valueOrNull?.id != t.key.toString()) {
      mediaItem.add(_toMediaItem(t));
    }
    playbackState.add(
      _transformState(_activePlayer.playbackEvent, _activePlayer),
    );
  }

  Future<void> _enterDoorCutQueueEndedTerminal(Track stuck) async {
    _recoveryPending = false;
    _clearPendingRecoveryFields();
    ++_playGen;
    _doorCutCurrentKey = null;
    // Kandidat fallback penggerak percobaan: trek tertahan
    // ini sendiri — satu-satunya trek yang belum pernah dicoba
    // saat antrean efektif kosong.
    _doorCutTerminalTrack = stuck;
    _lastPauseCause = PauseCause.autoStop;
    _playIntentActive = false;
    _autoStopAt = DateTime.now();
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _pendingRestoreSeek = null;
    _probationCutPending = false;
    Observability.instance.log(
      'potongan-akhir-antrean',
      'kunci=${stuck.key} "${stuck.title}" — trek lahir dari potongan '
          'pintu tidak pernah dicoba dan antrean habis di trek ini; '
          'keadaan akhir antrean, percobaan terjadwal yang akan '
          'mencobanya potongan=$_consecutiveDoorCuts '
          'asli=$_consecutiveFailures',
    );
    notices.add(l10n.noticeQueueEnded);
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _doorCutKeysThisEpisode.clear();
    try {
      await _activePlayer.stop();
    } catch (_) {}
    _broadcastAutoStopState(stuck);
  }

  /// Cap di balik potongan yang melahirkan trek aktif
  /// sudah menua — coba treknya secara asli lewat bangun otonom mode
  /// ini (pintu tidak dihormati: tidak ada cap segar yang tersisa).
  /// Tidak ditunggu dari tik dan tidak berjalan di bawah pemulihan:
  /// jam upaya dan pengawas loading mengawasinya seperti episode
  /// muat biasa, dan kegagalan aslinya masuk lewat pintu pemulihan.
  Future<void> _attemptStuckDoorCutTrack(Track stuck) async {
    if (engine.current?.key != stuck.key) return;
    try {
      if (_xfMode) {
        await _xfPlayCurrent(stuck, gen: null);
      } else {
        final built = await _buildOrNotify(
          fromFullIndex: engine.fullIndexOf(stuck.key),
          autoplay: true,
          what: '"${stuck.title}"',
          gen: null,
          firstOnly: true,
        );
        if (!built && !_recovering && !_recoveryPending) {
          unawaited(
            _onPlayerError(
              _AttributedError(
                StateError('percobaan trek sisa potongan gagal membangun'),
                trackKey: stuck.key.toString(),
                gen: null,
              ),
            ),
          );
        }
      }
    } catch (e) {
      if (!_recovering) {
        unawaited(
          _onPlayerError(
            _AttributedError(e, trackKey: stuck.key.toString(), gen: null),
          ),
        );
      }
    }
  }

  /// Ronde 8092 D1 (R5): eskalasi loading-abadi — paksa majukan ke
  /// trek berikutnya. Crossfade lewat mesin lewati yang sudah ada;
  /// gapless lewat kemajuan milik pemulihan (bangun dari jangkar),
  /// karena perintah lewati pengguna menyatakan ulang niat putar dan
  /// akan menghidupkan kembali trek yang macet. Eskalasi sendiri
  /// tidak menghitung kegagalan apa pun. Penghitung episode trek
  /// lama direset sesuai pola _onIndexChanged.
  Future<void> _forceAdvanceAfterLoadingEscalation() async {
    final cur = engine.current;
    if (cur != null) {
      final k = cur.key.toString();
      _urlAttempts.remove(k);
      _ladderAdvances.remove(k);
      _anchorBuildFailedKeys.remove(k);
    }
    _loadingWatchdog.reset();
    if (_xfMode) {
      try {
        await _xfSkipNext(stepDeadline: _recoveryStepDeadline);
      } on _RecoveryStepTimeout catch (t) {
        await _routeRecoveryStepTimeout(t.trackKey);
      } catch (e) {
        final nextKey = engine.current?.key.toString();
        if (nextKey != null &&
            !isLadderAbortError(e) &&
            e is! _SuspectDoorCut) {
          await _routeRecoveryAdvanceFailure(e, attemptedKey: nextKey);
        }
      }
    } else {
      await _gaplessAdvanceForRecovery();
    }
  }

  static const Duration _recentSeekWindow = Duration(seconds: 15);
  String? _soundedCommittedKey;
  Duration _lastSoundedPosition = Duration.zero;
  DateTime? _lastSoundedAt;
  bool _lastPositionFromPostCommitIdle = false;
  String? _recentUserSeekKey;
  Duration? _recentUserSeekPos;
  DateTime? _recentUserSeekAt;
  String? _recoveringMidStreamKey;
  final Map<String, ({int count, Duration? lastTarget})> _midStreamRebuildBudget = {};

  void _recordMidStreamRebuildAttempt(String key, Duration target) {
    final prev = _midStreamRebuildBudget[key];
    _midStreamRebuildBudget[key] = (
      count: (prev?.count ?? 0) + 1,
      lastTarget: target,
    );
  }

  @visibleForTesting
  Duration get debugLastSoundedPosition => _lastSoundedPosition;

  @visibleForTesting
  DateTime? get debugLastSoundedAt => _lastSoundedAt;

  bool _canRecordSoundedAnchor(
    AudioPlayer p,
    String? curKey, {
    bool requirePlaying = true,
  }) {
    if (curKey == null || curKey != _lastCommittedSourceKey) return false;
    if ((_playerLoadsInFlight[p] ?? 0) != 0) return false;
    if (_xfMode && _xfInstallBusy) return false;
    if (p.audioSource == null) return false;
    if (p.processingState != ProcessingState.ready) return false;
    if (requirePlaying && !p.playing) return false;
    return true;
  }

  void _seedCommittedPosition(String key, Duration pos) {
    if (pos <= Duration.zero) return;
    if (key != _lastCommittedSourceKey ||
        key != engine.current?.key.toString()) {
      return;
    }
    _lastPosition = pos;
    _lastPositionFromPostCommitIdle = false;
    _soundedCommittedKey = key;
    _lastSoundedPosition = pos;
    _lastSoundedAt = DateTime.now();
  }

  void _recordSoundedSampleIfEligible(
    AudioPlayer p,
    Duration pos,
    String? curKey,
  ) {
    if (pos <= Duration.zero) return;
    if (_pendingRestoreSeek != null && pos < _pendingRestoreSeek!) return;
    if (!_canRecordSoundedAnchor(p, curKey, requirePlaying: true)) return;
    if (_recentUserSeekKey == curKey &&
        _recentUserSeekAt != null &&
        _recentUserSeekPos != null &&
        DateTime.now().difference(_recentUserSeekAt!) <
            const Duration(milliseconds: 800) &&
        (pos - _recentUserSeekPos!).abs() > const Duration(seconds: 2)) {
      return;
    }
    _soundedCommittedKey = curKey;
    _lastSoundedPosition = pos;
    _lastSoundedAt = DateTime.now();
  }

  void _clearUserSeekTrack() {
    _recentUserSeekKey = null;
    _recentUserSeekPos = null;
    _recentUserSeekAt = null;
  }

  String? _lastSeekResetKey;

  void _resetSeekTrackingOnCommittedKey(String key) {
    if (_recoveringMidStreamKey == key) return;
    if (_lastSeekResetKey != key) {
      _lastSeekResetKey = key;
      _soundedCommittedKey = null;
      _lastSoundedPosition = Duration.zero;
      _lastSoundedAt = null;
      _lastPositionFromPostCommitIdle = false;
      if (_recentUserSeekKey != key) _clearUserSeekTrack();
      _midStreamRebuildBudget.removeWhere((k, _) => k != key);
    }
  }

  bool _hasRecentUserSeek(String key) {
    final at = _recentUserSeekAt;
    if (_recentUserSeekKey != key || at == null) return false;
    return DateTime.now().difference(at) <= _recentSeekWindow;
  }

  bool _isOfflineTrack(Track t) =>
      t.providerId == 'local' || downloadedPaths.containsKey(t.key);

  bool _isPostCommitMidStreamContext(String key) {
    if (_recoveringMidStreamKey == key) return true;
    if (key != _lastCommittedSourceKey) return false;
    return _soundedCommittedKey == key || _hasRecentUserSeek(key);
  }

  Duration _midStreamRestoreTarget(String attemptKey) {
    final p = _activePlayer;
    return resolveMidStreamRestorePosition(
      attemptKey: attemptKey,
      recentUserSeekPos:
          _hasRecentUserSeek(attemptKey) ? _recentUserSeekPos : null,
      playerState: p.processingState,
      livePosition: p.position,
      soundedKey: _soundedCommittedKey,
      soundedPosition: _lastSoundedPosition,
      fallbackLastPosition: _lastPosition,
      fallbackFromPostCommitIdle: _lastPositionFromPostCommitIdle,
    );
  }

  Future<({bool done, int recoveryGen, bool rebuildTimedOut})> _maybeRecoverMidStreamFailure({
    required Track cur,
    required Object rawError,
    required bool isDoorCut,
    required bool ladderExhausted,
    required int recoveryGen,
    required Duration stepDeadline,
  }) async {
    if (_stopped || isDoorCut || ladderExhausted || _isOfflineTrack(cur)) {
      return (done: false, recoveryGen: recoveryGen, rebuildTimedOut: false);
    }
    final attemptKey = cur.key.toString();
    if (!_isPostCommitMidStreamContext(attemptKey)) {
      return (done: false, recoveryGen: recoveryGen, rebuildTimedOut: false);
    }
    final errStr =
        rawError is PlayerException ? (rawError.message ?? '') : rawError.toString();
    final initialTarget = _midStreamRestoreTarget(attemptKey);
    final wfPeek = _lastProxyWindowFailure[cur.key];
    final hasRecentProxyRangeFail = wfPeek != null &&
        wfPeek.reqStart > 0 &&
        DateTime.now().difference(wfPeek.at) <= const Duration(seconds: 15);
    // & 7: saat trek pasca-komit gugur senyap ke idle (sesi-zombi /
    // proses idle macet), membeku (pemain beku), atau macet di loading
    // (loading abadi) pada konteks seek, pasca-penolakan rentang proxy, atau
    // menit 1 ke atas (>=45 dtk), perlakukan sebagai kegagalan rentang-tengah
    // agar langsung demosi ke anak muxed pada posisi sasaran — bukan jatuh
    // ke coba-ulang anak adaptif yang sama.
    final isWatchdogDrop = errStr.contains('loading abadi') ||
        errStr.contains('proses idle macet') ||
        errStr.contains('pemain beku');
    final isMidStreamWatchdogRecovery = isWatchdogDrop &&
        (_hasRecentUserSeek(attemptKey) ||
            hasRecentProxyRangeFail ||
            initialTarget >= const Duration(seconds: 45));
    if (!isMidStreamRecoverableError(rawError) && !isMidStreamWatchdogRecovery) {
      return (done: false, recoveryGen: recoveryGen, rebuildTimedOut: false);
    }

    final budget = _midStreamRebuildBudget[attemptKey];
    if (!canAttemptMidStreamRebuild(
      usedCount: budget?.count ?? 0,
      lastTarget: budget?.lastTarget,
      target: initialTarget,
    )) {
      return (done: false, recoveryGen: recoveryGen, rebuildTimedOut: false);
    }
    final shouldPlay = _activePlayer.playing ||
        (_playIntentActive && _lastPauseCause == PauseCause.none);
    final wf = _lastProxyWindowFailure.remove(cur.key);
    final code = extractMedia3ErrorCode(rawError);
    final isContainerOrRangeRejection =
        (code != null && ((code >= 3001 && code <= 3004) || code == 2008)) ||
        errStr.contains('ERROR_CODE_PARSING_CONTAINER') ||
        errStr.contains('ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE') ||
        errStr.contains('contentIsMalformed=true') ||
        errStr.contains('ParserException') ||
        errStr.contains('UnrecognizedInputFormatException') ||
        errStr.contains('ditolak pada rentang tengah') ||
        errStr.contains('ditolak setelah byte utama disajikan') ||
        errStr.contains('EOFException') ||
        errStr.contains('HTTP 403') ||
        errStr.contains('Response code: 403');
    final proxy403Rejection = wf != null &&
        !wf.isTransportError &&
        (wf.statusCode == 403 || wf.statusCode == 416);
    final isTransportFailure = !isContainerOrRangeRejection &&
        !proxy403Rejection &&
        !isMidStreamWatchdogRecovery &&
        (isTransportOrTimeoutError(rawError) || (wf?.isTransportError ?? false));

    final prevSoundedKey = _soundedCommittedKey;
    final prevSoundedPos = _lastSoundedPosition;
    final prevSoundedAt = _lastSoundedAt;
    var activeGen = recoveryGen;
    void restoreSoundedAnchorIfStillCurrent() {
      if (_soundedCommittedKey == null &&
          cur.key == engine.current?.key &&
          activeGen == _playGen) {
        _soundedCommittedKey = prevSoundedKey;
        _lastSoundedPosition = prevSoundedPos;
        _lastSoundedAt = prevSoundedAt;
      }
    }

    if (_xfMode) _xfCancelPreload();
    _recoveringMidStreamKey = attemptKey;
    _pendingRestoreSeek = initialTarget;
    _lastPosition = initialTarget;
    _lastPositionFromPostCommitIdle = false;
    _soundedCommittedKey = null;
    _lastSoundedPosition = Duration.zero;
    _lastSoundedAt = null;

    final nextQuality =
        isTransportFailure ? _stepDownAudioQualityForTrack(cur.key) : null;
    if (isTransportFailure && nextQuality != null) {
      _ladder.clearTrackMuxedOverride(cur.key);
      Observability.instance.log(
        'tangga-turun-kualitas',
        '"${cur.title}": kualitas audio-only turun ke ${nextQuality.name} '
            'setelah galat transport rentang tengah (${describeError(rawError)}); '
            'pulih ke posisi ${initialTarget.inMilliseconds} md',
      );
    } else {
      final fromRung = _ladder.effectiveRungFor(cur.key);
      if (fromRung != LoadLadder.rungMuxedUri) {
        var muxedAvailable = false;
        if (!_ladder.isMuxedUnavailable(cur.key)) {
          try {
            final muxInfo = await _ladder
                .resolveMuxed(cur)
                .timeout(LoadingWatchdog.suspectThreshold);
            muxedAvailable = muxInfo != null;
          } catch (_) {
            muxedAvailable = false;
          }
        }
        if (_stopped || cur.key != engine.current?.key || recoveryGen != _playGen) {
          _recoveringMidStreamKey = null;
          _pendingRestoreSeek = null;
          return (done: true, recoveryGen: recoveryGen, rebuildTimedOut: false);
        }
        if (muxedAvailable) {
          _recordMidStreamRebuildAttempt(attemptKey, initialTarget);
          _ladder.demoteToMuxedForTrack(cur.key);
          Observability.instance.log(
            'tangga-demosi-rentang',
            '"${cur.title}": anak ${fromRung + 1} (${LoadLadder.rungLabel(fromRung)}) → '
                'anak ${LoadLadder.rungMuxedUri + 1} (${LoadLadder.rungLabel(LoadLadder.rungMuxedUri)}) '
                'setelah galat rentang tengah (${describeError(rawError)}); '
                'pulih ke posisi ${initialTarget.inMilliseconds} md',
          );
        } else {
          _ladder.markMuxedUnavailable(cur.key);
          final wasDirect = _resolvedDirect[cur.key] == true;
          if (!wasDirect && (budget?.count ?? 0) == 0) {
            _recordMidStreamRebuildAttempt(attemptKey, initialTarget);
            Observability.instance.log(
              'tangga-naik-direct',
              '"${cur.title}": muxed tidak tersedia, bangun ulang kualitas sama '
                  '(${effectiveQualityFor(cur.key).name}) untuk naik ke DIRECT-1 '
                  'pada posisi ${initialTarget.inMilliseconds} md',
            );
          } else {
            final fallbackQuality = _stepDownAudioQualityForTrack(cur.key);
            if (fallbackQuality != null) {
              _recordMidStreamRebuildAttempt(attemptKey, initialTarget);
              Observability.instance.log(
                'tangga-turun-kualitas',
                '"${cur.title}": muxed tidak tersedia, kualitas audio-only turun ke '
                    '${fallbackQuality.name} setelah galat rentang tengah (${describeError(rawError)}); '
                    'pulih ke posisi ${initialTarget.inMilliseconds} md',
              );
            } else {
              _recordMidStreamRebuildAttempt(attemptKey, initialTarget);
              _recoveringMidStreamKey = null;
              _pendingRestoreSeek = null;
              restoreSoundedAnchorIfStillCurrent();
              return (done: false, recoveryGen: recoveryGen, rebuildTimedOut: false);
            }
          }
        }
      } else {
        _recordMidStreamRebuildAttempt(attemptKey, initialTarget);
        Observability.instance.log(
          'bangun-ulang-rentang',
          '"${cur.title}": bangun ulang bersih anak muxed di posisi '
              '${initialTarget.inMilliseconds} md (${describeError(rawError)})',
        );
      }
    }

    await _clearTrackCachesForRetry(cur.key);
    if (_stopped || cur.key != engine.current?.key || recoveryGen != _playGen) {
      _recoveringMidStreamKey = null;
      _pendingRestoreSeek = null;
      return (done: true, recoveryGen: recoveryGen, rebuildTimedOut: false);
    }

    try {
      final midDeadline = stepDeadline < const Duration(seconds: 8)
          ? stepDeadline
          : const Duration(seconds: 8);
      if (_xfMode) {
        await _xfPlayCurrent(
          cur,
          initialPosition: _pendingRestoreSeek ?? initialTarget,
          gen: activeGen,
          autoplay: shouldPlay,
        ).timeout(midDeadline);
      } else {
        final rebuilt =
            await _rebuildTail(gen: activeGen, firstOnly: true)
                .timeout(midDeadline);
        if (!rebuilt) {
          if (_stopped ||
              cur.key != engine.current?.key ||
              activeGen != _playGen) {
            return (done: true, recoveryGen: activeGen, rebuildTimedOut: false);
          }
          return (done: false, recoveryGen: activeGen, rebuildTimedOut: false);
        }
      }
      if (_stopped ||
          cur.key != engine.current?.key ||
          activeGen != _playGen) {
        return (done: true, recoveryGen: activeGen, rebuildTimedOut: false);
      }
      final target = _pendingRestoreSeek ?? initialTarget;
      final diff = (_activePlayer.position - target).abs();
      if (diff > const Duration(milliseconds: 1500)) {
        await _activePlayer.seek(target);
      }
      _healthyBaselinePos = _activePlayer.position > target
          ? _activePlayer.position
          : target;
      if (!_xfMode) {
        if (shouldPlay && !_player.playing) {
          _resumeRecoveryPlayback();
        } else if (!shouldPlay && _player.playing) {
          await _player.pause();
        }
        unawaited(_extendSourceToQueue(gen: activeGen));
      }
      unawaited(reassertVisualizer());
      return (done: true, recoveryGen: activeGen, rebuildTimedOut: false);
    } on TimeoutException {
      final nextGen = _supersedeTimedOutRecoveryAttempt(activeGen);
      if (nextGen == null || _stopped || cur.key != engine.current?.key) {
        return (done: true, recoveryGen: activeGen, rebuildTimedOut: true);
      }
      activeGen = nextGen;
      restoreSoundedAnchorIfStillCurrent();
      return (done: false, recoveryGen: activeGen, rebuildTimedOut: true);
    } catch (_) {
      if (_stopped || cur.key != engine.current?.key || activeGen != _playGen) {
        return (done: true, recoveryGen: activeGen, rebuildTimedOut: false);
      }
      restoreSoundedAnchorIfStillCurrent();
      return (done: false, recoveryGen: activeGen, rebuildTimedOut: false);
    } finally {
      if (_recoveringMidStreamKey == attemptKey) _recoveringMidStreamKey = null;
      if (activeGen == _playGen) _pendingRestoreSeek = null;
    }
  }

  Future<void> _stopAfterDoorCutRun(String jalur) async {
    _recoveryPending = false;
    _clearPendingRecoveryFields();
    ++_playGen;
    _lastPauseCause = PauseCause.autoStop;
    _playIntentActive = false;
    _autoStopAt = DateTime.now();
    _probationActive = false;
    _probationCandidateKey = null;
    _clearPendingLoadSeek();
    _pendingRestoreSeek = null;
    _probationCutPending = false;
    Observability.instance.log(
      'berhenti-otomatis',
      'sebab=potong-beruntun potongan=$_consecutiveDoorCuts '
          'asli=$_consecutiveFailures jalur=$jalur',
    );
    notices.add(l10n.noticeAutoStop);
    await _activePlayer.stop();
    _consecutiveFailures = 0;
    _consecutiveDoorCuts = 0;
    _pendingStreakResetKey = null;
    _healthyBaselinePos = Duration.zero;
    _doorCutKeysThisEpisode.clear();
    _broadcastAutoStopState();
  }

  /// Ronde 8092 D1 (R1): pintu masuk pemulihan terserial — penjaga
  /// reentri _recovering/_recoveryPending. Panggilan konkuren tidak
  /// berjalan bersamaan: ia menandai _recoveryPending dan kembali;
  /// sesudah pemulihan berjalan selesai, SATU panggilan susulan
  /// dijalankan untuk keadaan trek saat itu. Jalur berhenti-otomatis
  /// di dalam pemulihan membersihkan penanda tertunda (lihat badan
  /// pemulihan) agar tidak tertelan/dihidupkan lagi oleh penjaga.
  Future<void> _onPlayerError(Object e) async {
    if (_stopped || isInterruptionError(e)) return;
    final attr = e is _AttributedError ? e : null;
    if (isInterruptionError(attr?.cause ?? e)) return;
    if (_shouldDropAttributedError(attr)) {
      Observability.instance.log(
        'galat-terkalahkan-gugur',
        'kunci=${attr!.trackKey ?? '-'} berjalan=${engine.current?.key.toString() ?? '-'} genGalat=${attr.gen ?? -1} genBerjalan=$_playGen sumber=${attr.isDoorCut ? 'pintu' : 'aliran/pengawas'}',
      );
      return;
    }
    if (_recovering) {
      final incomingKey = attr?.trackKey ?? engine.current?.key.toString();
      // Replace stale pending fields if recovery moved to a newer gen or track
      // so a current-gen error isn't masked by an obsolete pending entry.
      final stalePendingGen =
          _recoveryPendingGen != null && _recoveryPendingGen != _playGen;
      if (stalePendingGen ||
          (incomingKey != null &&
              incomingKey == engine.current?.key.toString() &&
              _recoveryPendingKey != null &&
              _recoveryPendingKey != incomingKey)) {
        _clearPendingRecoveryFields();
      }
      _recoveryPending = true;
      // Ronde Bedah Sesi + Change 2: catat atribut trek
      // penghasil galat tertunda (yang pertama mencatat; tidak ditimpa).
      _recoveryPendingKey ??= incomingKey;
      _recoveryPendingGen ??= attr?.gen ?? _playGen;
      _recoveryPendingError ??= attr?.cause ?? e;
      _recoveryPendingDoorCut |= attr?.isDoorCut ?? false;
      _recoveryPendingUserCommand |= attr?.userCommand ?? false;
      _recoveryPendingLadderExhausted |= attr?.ladderExhausted ?? false;
      return;
    }
    _recovering = true;
    _activeRecoveryGen = _playGen;
    _recoverySuccessKey = null;
    try {
      await _recoverFromPlayerError(e);
      // Re-arm coherence watchdog so sub-tick retries that drop to idle at the
      // same position between 1s ticks still register as a fresh zombie episode.
      _coherence.reset();
    } finally {
      _recovering = false;
      _activeRecoveryGen = null;
      if (_recoveryPending) {
        _recoveryPending = false;
        final pendingKey = _recoveryPendingKey;
        final pendingGen = _recoveryPendingGen;
        final pendingError = _recoveryPendingError;
        final pendingDoorCut = _recoveryPendingDoorCut;
        final pendingUserCommand = _recoveryPendingUserCommand;
        final pendingLadderExhausted = _recoveryPendingLadderExhausted;
        _clearPendingRecoveryFields();
        final currentKey = engine.current?.key.toString();
        // Post-commit death that arrived while recovery was finishing must not be dropped as load-phase noise.
        final postCommitSilentDeath =
            pendingKey != null &&
            currentKey == pendingKey &&
            _recoverySuccessKey == pendingKey &&
            _committedTrackDiedSilently(pendingKey);
        if (!postCommitSilentDeath &&
            pendingKey != null &&
            (currentKey != pendingKey || _recoverySuccessKey == pendingKey)) {
          Observability.instance.log(
            'galat-susulan-gugur',
            'galat tertunda untuk kunci $pendingKey gugur: '
                '${currentKey != pendingKey ? 'kunci berjalan sudah berbeda ($currentKey)' : 'pemulihan kunci itu sudah berkomit sukses'}',
          );
        } else {
          unawaited(
            _onPlayerError(
              _AttributedError(
                pendingError ??
                    StateError('galat susulan tertunda (penjaga reentri D1)'),
                trackKey: pendingKey,
                gen: pendingGen,
                isDoorCut: pendingDoorCut,
                userCommand: pendingUserCommand,
                ladderExhausted: pendingLadderExhausted,
              ),
            ),
          );
        }
      } else {
        _clearPendingRecoveryFields();
      }
      _recoverySuccessKey = null;
    }
  }

  /// Ronde Pemulihan + F-02: segarkan sesi resolver
  /// DIRECT tanpa memperbarui cap jaringan agar jendela suspect tetap utuh.
  void _honorSuspectRecovery(Track cur, {required String jalur}) {
    final capAt = _lastNetworkRejectAt;
    final capAgeSec = capAt == null
        ? '-'
        : '${DateTime.now().difference(capAt).inSeconds} dtk';
    if (_resolvedDirect[cur.key] == true) directRejectedHook?.call(cur);
    Observability.instance.log(
      'pemulihan-tanpa-tangga',
      '"${cur.title}" jalur=$jalur · vonis suspect segar dihormati (umur cap $capAgeSec)',
    );
  }

  /// Rebuilds the gapless tail for same-track recovery, preserving [restorePos]
  /// when mid-stream. Returns done=true when recovery finished or aborted,
  /// otherwise done=false with the updated [recoveryGen].
  Future<({bool done, int recoveryGen})> _tryGaplessSameTrackRebuild({
    required Track cur,
    required String attemptKey,
    required int recoveryGen,
    required Duration stepDeadline,
    required bool midStream,
    required Duration restorePos,
    required bool resumePlayback,
  }) async {
    await _clearTrackCachesForRetry(cur.key);
    if (cur.key != engine.current?.key || recoveryGen != _playGen) {
      return (done: true, recoveryGen: recoveryGen);
    }
    if (midStream && restorePos > Duration.zero) {
      _pendingRestoreSeek = restorePos;
      _lastPosition = restorePos;
    }
    var rebuilt = false;
    try {
      rebuilt = await _rebuildTail(gen: _playGen, firstOnly: true)
          .timeout(stepDeadline);
      if (rebuilt &&
          !_stopped &&
          cur.key == engine.current?.key &&
          recoveryGen == _playGen &&
          midStream &&
          restorePos > Duration.zero &&
          (_player.position - restorePos).abs() >
              const Duration(milliseconds: 1500)) {
        try {
          await _player.seek(restorePos);
        } catch (_) {}
        _healthyBaselinePos = restorePos;
      }
    } on TimeoutException {
      final nextGen = _supersedeTimedOutRecoveryAttempt(recoveryGen);
      if (nextGen == null || cur.key != engine.current?.key) {
        return (done: true, recoveryGen: recoveryGen);
      }
      return (done: false, recoveryGen: nextGen);
    } catch (_) {
      if (cur.key != engine.current?.key || recoveryGen != _playGen) {
        return (done: true, recoveryGen: recoveryGen);
      }
      _anchorBuildFailedKeys.add(attemptKey);
    } finally {
      if (_recoveringMidStreamKey == null && recoveryGen == _playGen) {
        _pendingRestoreSeek = null;
      }
    }
    if (rebuilt) {
      if (_stopped ||
          cur.key != engine.current?.key ||
          recoveryGen != _playGen) {
        return (done: true, recoveryGen: recoveryGen);
      }
      _anchorBuildFailedKeys.remove(attemptKey);
      if (resumePlayback) {
        _resumeRecoveryPlayback();
      } else if (_player.playing) {
        await _player.pause();
      }
      unawaited(_extendSourceToQueue(gen: recoveryGen));
      unawaited(reassertVisualizer());
      return (done: true, recoveryGen: recoveryGen);
    }
    if (recoveryGen != _playGen) {
      return (done: true, recoveryGen: recoveryGen);
    }
    _anchorBuildFailedKeys.add(attemptKey);
    return (done: false, recoveryGen: recoveryGen);
  }

  Future<void> _recoverFromPlayerError(Object e) async {
    // v4.3: galat interupsi (muat disela) bukan kegagalan putar — diamkan.
    if (_stopped || isInterruptionError(e)) return;
    final attr = e is _AttributedError ? e : null;
    final rawError = attr?.cause ?? e;
    if (isInterruptionError(rawError)) return;
    final cur = engine.current;
    if (cur == null) return;
    if (_shouldDropAttributedError(attr)) {
      Observability.instance.log(
        'galat-terkalahkan-gugur',
        'kunci=${attr!.trackKey ?? '-'} berjalan=${cur.key} genGalat=${attr.gen ?? -1} genBerjalan=$_playGen sumber=${attr.isDoorCut ? 'pintu' : 'aliran/pengawas'}',
      );
      return;
    }
    var recoveryGen = _playGen;
    final isDoorCut = attr?.isDoorCut ?? false;
    // Kiriman serah-terima kepala perintah
    // melewati cabang coba-lagi dan cabang kemajuan-tangga —
    // tangganya baru saja dihabiskan penuh oleh perintah — dan
    // masuk langsung ke blok penghitungan di bawah.
    final ladderExhausted = attr?.ladderExhausted ?? false;
    final attemptKey = cur.key.toString();
    final probationAttempt =
        _probationActive && _probationCandidateKey == attemptKey;
    // Tenggat langkah dinilai saat pemulihan ini dimulai; coba ulang
    // dan kemajuan di bawah sama-sama diawasi tenggat ini. Pada konteks
    // rentang-tengah (mis. pasca-seek), batasi tenggat langkah maksimal
    // 8 dtk agar pemulihan tidak menyandera keadaan Loading selama 25 dtk
    // sementara pengawas loading tertahan oleh _recoveryOwnsCurrentGen.
    final rawStepDeadline = _recoveryStepDeadline;
    final stepDeadline = _isPostCommitMidStreamContext(attemptKey) &&
            rawStepDeadline > const Duration(seconds: 8)
        ? const Duration(seconds: 8)
        : rawStepDeadline;
    final midRes = await _maybeRecoverMidStreamFailure(
      cur: cur,
      rawError: rawError,
      isDoorCut: isDoorCut,
      ladderExhausted: ladderExhausted,
      recoveryGen: recoveryGen,
      stepDeadline: stepDeadline,
    );
    recoveryGen = midRes.recoveryGen;
    if (midRes.done) {
      return;
    }
    final isFirstGenuineError =
        !isDoorCut && (_urlAttempts[attemptKey] ?? 0) == 0;
    if (isFirstGenuineError) {
      if (!isDoorCut) GateMetrics.instance.recordFailure();
    }
    // Galat asli atas trek aktif membersihkan tanda
    // lahir-dari-potongan: episode trek ini kini asli.
    if (!isDoorCut) _doorCutCurrentKey = null;
    final midStream = _isPostCommitMidStreamContext(attemptKey);
    final restorePos =
        midStream ? _midStreamRestoreTarget(attemptKey) : Duration.zero;
    final resumePlayback = _activePlayer.playing ||
        (_playIntentActive && _lastPauseCause == PauseCause.none);
    if (_xfMode) {
      // Kiriman potongan mencatat kind
      // keluarganya ('pemulihan-potong'); kind asli eksklusif
      // untuk atribusi asli pada galat pertama episode trek.
      Observability.instance.log(
        isDoorCut
            ? 'pemulihan-potong'
            : (isFirstGenuineError ? 'player-error-xf' : 'pemulihan-coba-ulang'),
        isDoorCut
            ? '"${cur.title}": ${describeError(rawError)} mode=xf'
            : (isFirstGenuineError
                ? '${cur.title}: ${describeError(rawError)}'
                : '${cur.title}: ${describeError(rawError)} mode=xf'),
      );
      final attempts =
          isDoorCut ? 0 : (_urlAttempts[attemptKey] ?? 0) + 1;
      if (!isDoorCut) _urlAttempts[attemptKey] = attempts;
      final suspectHonored = networkSuspect;
      final midStreamFirstRetry = midStream && attempts == 1;
      final wf = _lastProxyWindowFailure.remove(cur.key);
      final isTransport =
          isTransportOrTimeoutError(rawError) || (wf?.isTransportError ?? false);
      final allowQualityStepDown = isTransport || isHttp500Error(rawError);
      final advances = _ladderAdvances[attemptKey] ?? 0;
      final canAdvance =
          attempts > 1 && advances < LoadLadder.rungCount - 1;
      if (!isDoorCut &&
          !midRes.rebuildTimedOut &&
          attempts <= _maxSameTrackRecoveries &&
          (attempts == 1 || canAdvance) &&
          !ladderExhausted &&
          (!suspectHonored || midStreamFirstRetry) &&
          cur.providerId != 'local') {
        final nextQuality = allowQualityStepDown
            ? _stepDownAudioQualityForTrack(cur.key)
            : null;
        if (nextQuality != null) {
          _ladder.clearTrackMuxedOverride(cur.key);
          Observability.instance.log(
            'tangga-turun-kualitas',
            '"${cur.title}": kualitas audio-only turun ke ${nextQuality.name} setelah '
                '${isTransport ? 'galat jaringan' : 'galat HTTP 500'} (upaya $attempts)',
          );
        } else if (canAdvance) {
          _ladderAdvances[attemptKey] = advances + 1;
          final from = _ladder.effectiveRungFor(cur.key);
          final to = _ladder.advance(trackKey: cur.key);
          Observability.instance.log(
            'tangga-muat-maju',
            '"${cur.title}": anak ${from + 1} (${LoadLadder.rungLabel(from)}) → anak ${to + 1} (${LoadLadder.rungLabel(to)}) setelah galat putar berulang',
          );
          notices.add(l10n.noticeTryingOtherPath(cur.title));
        }
        if (!isTransport && _resolvedDirect[cur.key] == true) _noteDirectRejected(cur);
        await _clearTrackCachesForRetry(cur.key);
        if (cur.key != engine.current?.key || recoveryGen != _playGen) return;
        if (midStream && restorePos > Duration.zero) {
          _pendingRestoreSeek = restorePos;
          _lastPosition = restorePos;
        }
        try {
          await _xfPlayCurrent(
            cur,
            honorDoor: false,
            autoplay: resumePlayback,
          ).timeout(stepDeadline);
          if (cur.key != engine.current?.key || recoveryGen != _playGen) return;
          unawaited(reassertVisualizer());
          return;
        } on TimeoutException {
          final nextGen = _supersedeTimedOutRecoveryAttempt(recoveryGen);
          if (nextGen == null || cur.key != engine.current?.key) return;
          recoveryGen = nextGen;
        } catch (_) {
          if (cur.key != engine.current?.key || recoveryGen != _playGen) return;
        } finally {
          if (_recoveringMidStreamKey == null && recoveryGen == _playGen) {
            _pendingRestoreSeek = null;
          }
        }
      }
      if (cur.key != engine.current?.key || recoveryGen != _playGen) return;
      if (isDoorCut) {
        _consecutiveDoorCuts++;
        // Trek aktif saat ini lahir dari potongan ini — tandai agar
        // pengawas loading tidak menghukum keheningannya nanti.
        _doorCutCurrentKey = attemptKey;
        _doorCutKeysThisEpisode.add(attemptKey);
        if (probationAttempt) {
          _probationActive = false;
          _probationCandidateKey = null;
          _lastPauseCause = PauseCause.autoStop;
          _playIntentActive = false;
          _probationCutPending = true;
        }
        if (_consecutiveDoorCuts >= 8) {
          await _stopAfterDoorCutRun('crossfade');
          return;
        }
      } else {
        if (suspectHonored) _honorSuspectRecovery(cur, jalur: 'crossfade');
        _consecutiveFailures++;
        _pendingStreakResetKey = null;
        notices.add(l10n.noticeSkippedUnplayable(cur.title));
        if (_consecutiveFailures >= 3 || probationAttempt) {
          _recoveryPending = false;
          _clearPendingRecoveryFields();
          _lastPauseCause = PauseCause.autoStop;
          _playIntentActive = false;
          _autoStopAt = DateTime.now();
          _probationActive = false;
          _probationCandidateKey = null;
          _clearPendingLoadSeek();
          _pendingRestoreSeek = null;
          Observability.instance.log(
            'berhenti-otomatis',
            'gagalBeruntun=$_consecutiveFailures trek="${cur.title}" '
                'kunci=${cur.key} jalur=crossfade',
          );
          notices.add(l10n.noticeAutoStop);
          await _activePlayer.stop();
          _consecutiveFailures = 0;
          _consecutiveDoorCuts = 0;
          _pendingStreakResetKey = null;
          _healthyBaselinePos = Duration.zero;
          _doorCutKeysThisEpisode.clear();
          _broadcastAutoStopState(cur);
          return;
        }
      }
      try {
        await _xfSkipNext(stepDeadline: stepDeadline);
      } on _RecoveryStepTimeout catch (rt) {
        await _routeRecoveryStepTimeout(
          rt.trackKey,
          expectedGen: recoveryGen,
        );
      } catch (e) {
        await _routeRecoveryAdvanceFailure(
          e,
          attemptedKey: engine.current?.key.toString() ?? attemptKey,
          expectedGen: recoveryGen,
        );
      }
      return;
    }
    // Sama seperti cabang crossfade di atas —
    // kiriman potongan mencatat 'pemulihan-potong', kind
    // 'player-error' eksklusif untuk atribusi asli. (Indentasi
    // panggilan log pada cabang else SENGAJA dipertahankan persis
    // seperti bentuk sebelumnya: kontrak sumber membelah badan
    // pemulihan ini pada literal panggilan itu.)
    if (isDoorCut) {
      Observability.instance.log(
        'pemulihan-potong',
        '"${cur.title}": ${describeError(rawError)} mode=gapless',
      );
    } else if (isFirstGenuineError) {
      Observability.instance.log(
      'player-error',
      '${cur.title}: ${describeError(rawError)}',
      );
    } else {
      Observability.instance.log(
        'pemulihan-coba-ulang',
        '${cur.title}: ${describeError(rawError)} mode=gapless',
      );
    }
    final attempts =
        isDoorCut ? 0 : (_urlAttempts[attemptKey] ?? 0) + 1;
    if (!isDoorCut) _urlAttempts[attemptKey] = attempts;
    final suspectHonored = networkSuspect;
    final midStreamFirstRetry = midStream && attempts == 1;
    final wf = _lastProxyWindowFailure.remove(cur.key);
    final isTransport =
        isTransportOrTimeoutError(rawError) || (wf?.isTransportError ?? false);
    final allowQualityStepDown = isTransport || isHttp500Error(rawError);
    final anchorPoisoned = _anchorBuildFailedKeys.contains(attemptKey);
    if (!isDoorCut &&
        !midRes.rebuildTimedOut &&
        attempts == 1 &&
        !ladderExhausted &&
        !anchorPoisoned &&
        (!suspectHonored || midStreamFirstRetry) &&
        cur.providerId != 'local') {
      final nextQuality = allowQualityStepDown
          ? _stepDownAudioQualityForTrack(cur.key)
          : null;
      if (nextQuality != null) {
        _ladder.clearTrackMuxedOverride(cur.key);
        Observability.instance.log(
          'tangga-turun-kualitas',
          '"${cur.title}": kualitas audio-only turun ke ${nextQuality.name} setelah '
              '${isTransport ? 'galat jaringan' : 'galat HTTP 500'} (upaya $attempts)',
        );
      }
      if (!isTransport && _resolvedDirect[cur.key] == true) _noteDirectRejected(cur);
      final res = await _tryGaplessSameTrackRebuild(
        cur: cur,
        attemptKey: attemptKey,
        recoveryGen: recoveryGen,
        stepDeadline: stepDeadline,
        midStream: midStream,
        restorePos: restorePos,
        resumePlayback: resumePlayback,
      );
      recoveryGen = res.recoveryGen;
      if (res.done) return;
    }
    final advances = _ladderAdvances[attemptKey] ?? 0;
    if (!isDoorCut &&
        !midRes.rebuildTimedOut &&
        attempts > 1 &&
        attempts <= _maxSameTrackRecoveries &&
        !ladderExhausted &&
        !anchorPoisoned &&
        !suspectHonored &&
        advances < LoadLadder.rungCount - 1 &&
        cur.providerId != 'local') {
      final nextQuality = allowQualityStepDown
          ? _stepDownAudioQualityForTrack(cur.key)
          : null;
      if (nextQuality != null) {
        _ladder.clearTrackMuxedOverride(cur.key);
        Observability.instance.log(
          'tangga-turun-kualitas',
          '"${cur.title}": kualitas audio-only turun ke ${nextQuality.name} setelah '
              '${isTransport ? 'galat jaringan' : 'galat HTTP 500'} (upaya $attempts)',
        );
      } else {
        _ladderAdvances[attemptKey] = advances + 1;
        final from = _ladder.effectiveRungFor(cur.key);
        final to = _ladder.advance(trackKey: cur.key);
        Observability.instance.log(
          'tangga-muat-maju',
          '"${cur.title}": anak ${from + 1} (${LoadLadder.rungLabel(from)}) → anak ${to + 1} (${LoadLadder.rungLabel(to)}) setelah galat putar berulang',
        );
        notices.add(l10n.noticeTryingOtherPath(cur.title));
      }
      final res = await _tryGaplessSameTrackRebuild(
        cur: cur,
        attemptKey: attemptKey,
        recoveryGen: recoveryGen,
        stepDeadline: stepDeadline,
        midStream: midStream,
        restorePos: restorePos,
        resumePlayback: resumePlayback,
      );
      recoveryGen = res.recoveryGen;
      if (res.done) return;
    }
    if (cur.key != engine.current?.key || recoveryGen != _playGen) return;
    if (isDoorCut) {
      _consecutiveDoorCuts++;
      // Trek aktif saat ini lahir dari potongan ini — tandai agar
      // pengawas loading tidak menghukum keheningannya nanti.
      _doorCutCurrentKey = attemptKey;
      _doorCutKeysThisEpisode.add(attemptKey);
      if (probationAttempt) {
        _probationActive = false;
        _probationCandidateKey = null;
        _lastPauseCause = PauseCause.autoStop;
        _playIntentActive = false;
        _probationCutPending = true;
      }
      if (_consecutiveDoorCuts >= 8) {
        await _stopAfterDoorCutRun('gapless');
        return;
      }
    } else {
      if (suspectHonored) _honorSuspectRecovery(cur, jalur: 'gapless');
      _consecutiveFailures++;
      _pendingStreakResetKey = null;
      notices.add(l10n.noticeSkippedUnplayable(cur.title));
      if (_consecutiveFailures >= 3 || probationAttempt) {
        _recoveryPending = false;
        _clearPendingRecoveryFields();
        _lastPauseCause = PauseCause.autoStop;
        _playIntentActive = false;
        _autoStopAt = DateTime.now();
        _probationActive = false;
        _probationCandidateKey = null;
        _clearPendingLoadSeek();
        _pendingRestoreSeek = null;
        Observability.instance.log(
          'berhenti-otomatis',
          'gagalBeruntun=$_consecutiveFailures trek="${cur.title}" '
              'kunci=${cur.key} jalur=gapless',
        );
        notices.add(l10n.noticeAutoStop);
        await _player.stop();
        _consecutiveFailures = 0;
        _consecutiveDoorCuts = 0;
        _pendingStreakResetKey = null;
        _healthyBaselinePos = Duration.zero;
        _doorCutKeysThisEpisode.clear();
        _broadcastAutoStopState(cur);
        return;
      }
    }
    try {
      final outcome = await _gaplessAdvanceForRecovery(
        stepDeadline: stepDeadline,
      );
      if (outcome == _RecoveryAdvanceOutcome.failed) {
        await _routeRecoveryAdvanceFailure(
          StateError('kemajuan pemulihan gapless gagal membangun'),
          attemptedKey: engine.current?.key.toString() ?? attemptKey,
          expectedGen: recoveryGen,
        );
      }
    } on _RecoveryStepTimeout catch (rt) {
      await _routeRecoveryStepTimeout(
        rt.trackKey,
        expectedGen: recoveryGen,
      );
    }
  }

  @override
  Future<void> onTaskRemoved() async {
    // Layanan tetap hidup saat aplikasi ditutup dari recents selama memutar (perilaku pemutar musik).
    if (!_activePlayer.playing) await stop();
  }
}

/// Hasil satu putaran sinkronisasi Visualizer (Ronde 8105, A-P2/A-P3).
class VisSyncResult {
  /// Sesi yang berhasil dimulai (atau sudah hidup & terverifikasi).
  final List<int> started;

  /// Sesi yang gagal dimulai (alasan di Log insiden 'vis-gagal-mulai').
  final List<int> failed;

  /// Sesi yang dihentikan (gerbang konsumen mati).
  final List<int> stopped;
  const VisSyncResult({
    required this.started,
    required this.failed,
    required this.stopped,
  });
}

void unawaited(Future<void> f) {
  f.catchError((_) => null);
}
