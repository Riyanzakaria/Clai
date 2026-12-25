import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

/// Uraian galat LENGKAP untuk log insiden & Diagnostik Putar (v4.1).
///
/// Bukti perangkat v4: log hanya memuat `"(0) Source error"` — kode generik ExoPlayer
/// tanpa sebab di bawahnya — sehingga putaran perbaikan terbang buta. Fungsi ini membongkar
/// rantai yang tersedia di sisi Dart: PlayerException (kode + pesan + indeks sumber),
/// PlatformException (kode + pesan + details mentah dari ExoPlayer/Android),
/// DioException (jenis + status HTTP + potongan badan respons), SocketException,
/// TimeoutException — ditutup 3 baris pertama tumpukan bila diberikan.
/// Nama terbaca untuk kode galat pemutar (v4.2).
///
/// just_audio Android mengirim DUA keluarga kode (dibaca dari AudioPlayer.java 0.10.6):
/// jalur ExoPlaybackException lama mengirim `type` (0–4), jalur PlaybackException media3
/// mengirim `errorCode` (seri 1000–6000). PlayerException(0, "Source error") yang selama
/// ini buta adalah keluarga pertama: TYPE_SOURCE — kesalahan di lapisan sumber data,
/// yang sebab fisiknya (kode HTTP dsb.) hanya ada di logcat proses (lihat Diagnostik
/// Putar langkah "natif↳"). Null bila kode tak dikenal.
String? exoErrorCodeName(int code) => switch (code) {
      0 => 'ExoPlaybackException.TYPE_SOURCE',
      1 => 'ExoPlaybackException.TYPE_RENDERER',
      2 => 'ExoPlaybackException.TYPE_UNEXPECTED',
      3 => 'ExoPlaybackException.TYPE_REMOTE',
      4 => 'ExoPlaybackException.TYPE_OUT_OF_MEMORY',
      1000 => 'ERROR_CODE_UNSPECIFIED',
      1001 => 'ERROR_CODE_REMOTE_ERROR',
      1002 => 'ERROR_CODE_BEHIND_LIVE_WINDOW',
      1003 => 'ERROR_CODE_TIMEOUT',
      1004 => 'ERROR_CODE_FAILED_RUNTIME_CHECK',
      2000 => 'ERROR_CODE_IO_UNSPECIFIED',
      2001 => 'ERROR_CODE_IO_NETWORK_CONNECTION_FAILED',
      2002 => 'ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT',
      2003 => 'ERROR_CODE_IO_INVALID_HTTP_CONTENT_TYPE',
      2004 => 'ERROR_CODE_IO_BAD_HTTP_STATUS',
      2005 => 'ERROR_CODE_IO_FILE_NOT_FOUND',
      2006 => 'ERROR_CODE_IO_NO_PERMISSION',
      2007 => 'ERROR_CODE_IO_CLEARTEXT_NOT_PERMITTED',
      2008 => 'ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE',
      3001 => 'ERROR_CODE_PARSING_CONTAINER_MALFORMED',
      3002 => 'ERROR_CODE_PARSING_MANIFEST_MALFORMED',
      3003 => 'ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED',
      3004 => 'ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED',
      4001 => 'ERROR_CODE_DECODER_INIT_FAILED',
      4002 => 'ERROR_CODE_DECODER_QUERY_FAILED',
      4003 => 'ERROR_CODE_DECODING_FAILED',
      4004 => 'ERROR_CODE_DECODING_FORMAT_UNSUPPORTED',
      4005 => 'ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES',
      4006 => 'ERROR_CODE_DECODING_RESOURCES_RECLAIMED',
      5001 => 'ERROR_CODE_AUDIO_TRACK_INIT_FAILED',
      5002 => 'ERROR_CODE_AUDIO_TRACK_WRITE_FAILED',
      6000 => 'ERROR_CODE_DRM_UNSPECIFIED',
      6001 => 'ERROR_CODE_DRM_SCHEME_UNSUPPORTED',
      6002 => 'ERROR_CODE_DRM_PROVISIONING_FAILED',
      6003 => 'ERROR_CODE_DRM_CONTENT_ERROR',
      6004 => 'ERROR_CODE_DRM_LICENSE_ACQUISITION_FAILED',
      6005 => 'ERROR_CODE_DRM_DISALLOWED_OPERATION',
      6006 => 'ERROR_CODE_DRM_SYSTEM_ERROR',
      6007 => 'ERROR_CODE_DRM_DEVICE_REVOKED',
      6008 => 'ERROR_CODE_DRM_LICENSE_EXPIRED',
      _ => null,
    };

final _media3CodePattern = RegExp(r'media3=(\d+)');

/// Ekstrak kode galat Media3 dari [e] (mis. `media3=3003` di segmen natif
/// [PlayerException], atau `e.code` sendiri bila sudah >= 1000). Null bila tak ada.
int? extractMedia3ErrorCode(Object e) {
  if (e is PlayerException) {
    final msg = e.message;
    if (msg != null) {
      final m = _media3CodePattern.firstMatch(msg);
      if (m != null) return int.tryParse(m.group(1)!);
    }
    if (e.code >= 1000) return e.code;
  }
  return null;
}

/// Apakah [e] menandakan gangguan transport/timeout jaringan (bukan penolakan
/// format/izin dari server): Socket/Timeout/HttpException, Dio timeout/koneksi,
/// Media3 2001/2002/1003, atau aliran byte macet.
bool isTransportOrTimeoutError(Object e) {
  if (e is TimeoutException || e is SocketException || e is HttpException) {
    return true;
  }
  if (e is DioException) {
    return e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.connectionError;
  }
  final code = extractMedia3ErrorCode(e);
  if (code == 1003 || code == 2001 || code == 2002) return true;
  final s = e is PlayerException ? (e.message ?? '') : e.toString();
  return s.contains('aliran byte macet') ||
      s.contains('SocketException') ||
      s.contains('TimeoutException') ||
      s.contains('HttpException') ||
      s.contains('ERROR_CODE_TIMEOUT') ||
      s.contains('ERROR_CODE_IO_NETWORK_CONNECTION_FAILED') ||
      s.contains('ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT');
}

/// Apakah [e] termasuk kelas galat kegagalan rentang-tengah / seek pasca-komit
/// pada trek yang sudah berbunyi: gagal urai kontainer/manifes (Media3
/// 3001..3004), posisi baca keluar jangkauan (2008), penolakan rentang tengah
/// dari proxy lokal (2004 HTTP 500 dari [ResolvingAudioSource]), atau pesan urai
/// kontainer ExoPlayer (`contentIsMalformed=true`, `ParserException`, dll.).
/// Apakah [e] menandakan status HTTP 500 (media3=2004 atau pesan HTTP 500).
bool isHttp500Error(Object e) {
  final msg = e is PlayerException ? (e.message ?? '') : e.toString();
  return msg.contains('HTTP 500') ||
      msg.contains('Response code: 500') ||
      msg.contains('status=500');
}

/// Apakah [e] menandakan ketiadaan aliran muxed pada [LoadLadder.childFor]
/// mode strict (bukan gangguan jaringan).
bool isMuxedUnavailableError(Object e) =>
    e is StateError && e.message.contains('aliran muxed tidak tersedia');

/// Apakah [e] adalah penolakan spesifik-lagu / katalog / format (bukan gangguan
/// jaringan global): ketiadaan muxed, wilayah tidak tersedia, HTTP 403/404/410/416
/// konten tertentu, atau galat urai/kontainer Media3 (3001..3004, 2003, 2005, 2008).
/// Dipakai oleh onRungFailed agar satu lagu rusak tidak menyalakan cap jaringan
/// global 60 dtk yang memotong lagu sehat berikutnya di pintu.
bool isTrackSpecificRejectionError(Object e) {
  if (isTransportOrTimeoutError(e)) return false;
  if (isMuxedUnavailableError(e)) return true;
  if (e.runtimeType.toString() == 'RegionUnavailableException') return true;
  final code = extractMedia3ErrorCode(e);
  if (code != null) {
    if (code >= 3001 && code <= 3004) return true;
    if (code == 2003 || code == 2005 || code == 2008) return true;
  }
  final s = e is PlayerException ? (e.message ?? '') : e.toString();
  if (code == 2004 || s.contains('ERROR_CODE_IO_BAD_HTTP_STATUS')) {
    return s.contains('HTTP 403') ||
        s.contains('Response code: 403') ||
        s.contains('HTTP 404') ||
        s.contains('Response code: 404') ||
        s.contains('HTTP 410') ||
        s.contains('Response code: 410') ||
        s.contains('HTTP 416') ||
        s.contains('Response code: 416');
  }
  return s.contains('ditolak pada rentang tengah') ||
      s.contains('ditolak setelah byte utama disajikan') ||
      s.contains('ERROR_CODE_PARSING_CONTAINER') ||
      s.contains('ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE') ||
      s.contains('ERROR_CODE_IO_FILE_NOT_FOUND') ||
      s.contains('contentIsMalformed=true') ||
      s.contains('ParserException') ||
      s.contains('UnrecognizedInputFormatException');
}

bool isMidStreamRecoverableError(Object e) {
  final code = extractMedia3ErrorCode(e);
  if (code != null) {
    if (code >= 3001 && code <= 3004) return true;
    if (code == 2008) return true;
    if (code == 2004 && isHttp500Error(e)) return true;
  }
  final s = e is PlayerException ? (e.message ?? '') : e.toString();
  return s.contains('ERROR_CODE_PARSING_CONTAINER') ||
      s.contains('ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE') ||
      s.contains('contentIsMalformed=true') ||
      s.contains('ParserException') ||
      s.contains('UnrecognizedInputFormatException') ||
      s.contains('ditolak pada rentang tengah') ||
      s.contains('ditolak setelah byte utama disajikan') ||
      s.contains('EOFException');
}

/// Segmen sebab NATIF dari pesan PlayerException (Ronde 8098).
///
/// Tambalan Clai atas just_audio yang di-vendor
/// (`third_party/just_audio/PATCHES.md`) menambahkan segmen
/// `natif: media3=<kode> (<nama>), sebab=<rantai penyebab>` di AKHIR
/// pesan galat pemain — satu-satunya jalur yang membawa kode media3
/// (keluarga 2004 ERROR_CODE_IO_*) dan penyebab fisiknya (status HTTP
/// untuk InvalidResponseCodeException, dsb.) menyeberang ke Dart;
/// stok upstream hanya mengirim kode keluarga lama + "Source error"
/// sehingga 42 entri historis tangga-muat-gagal identik dan buta.
/// Fungsi ini mengekstrak segmen itu apa adanya untuk dicatat sebagai
/// bidang tersendiri di log insiden. Null bila galat bukan
/// PlayerException atau pesannya tidak membawa segmen natif (galat
/// dari jalur non-pemain, atau build tanpa tambalan) — pemanggil
/// mencatat ketiadaannya secara eksplisit, tidak mengarang sebab.
String? extractNativeCause(Object e) {
  if (e is! PlayerException) return null;
  final msg = e.message;
  if (msg == null) return null;
  final i = msg.indexOf('natif: ');
  if (i < 0) return null;
  final seg = msg.substring(i).trim();
  return seg.isEmpty ? null : seg;
}

/// Uraian galat PEMUTAR yang digali lebih dalam (v4.2, untuk Diagnostik Putar):
/// PlatformException ditampilkan dengan details MENTAH apa adanya (rantai natif
/// ExoPlayer yang sempat dikirim platform), PlayerException dengan nama kodenya.
String describePlayerError(Object e, [StackTrace? st]) {
  if (e is PlatformException) {
    final b = StringBuffer(
        'PlatformException(code=${e.code}, message=${e.message ?? '-'}, details=${_rawDetails(e.details)})');
    if (st != null) {
      final lines = st.toString().split('\n').where((l) => l.trim().isNotEmpty).take(3).toList();
      if (lines.isNotEmpty) b.write('\n  tumpukan: ${lines.join(' | ')}');
    }
    return b.toString();
  }
  return describeError(e, st);
}

String _rawDetails(Object? d) {
  if (d == null) return '-';
  if (d is Map) {
    return '{${d.entries.map((en) => '${en.key}: ${en.value}').join(', ')}}';
  }
  return d.toString();
}

/// Galat "muat disela muat yang lebih baru" (v4.3) — perilaku NORMAL, bukan insiden.
///
/// Bukti perangkat v4.2: log insiden pemilik memuat `tangga-muat-gagal` /
/// `build-source-gagal` untuk "sesi yang dipulihkan" berisi
/// `PlayerInterruptedException: Connection aborted`. Itu just_audio membatalkan
/// setAudioSource yang sedang berjalan karena pemuatan yang lebih baru datang —
/// persis yang diharapkan saat pengguna/restorasi mengganti sumber dengan cepat.
/// Memperlakukan interupsi sebagai kegagalan sungguhan mencemari log insiden dan
/// mengaburkan kegagalan asli, jadi pemanggil WAJIB melewatinya diam-diam.
bool isInterruptionError(Object e) {
  if (e is PlayerInterruptedException) return true;
  // PlatformException/PlayerException pembungkus: kenali dari teksnya.
  final s = e.toString();
  return s.contains('PlayerInterruptedException') || s.contains('Loading interrupted');
}

String describeError(Object e, [StackTrace? st]) {
  final b = StringBuffer();
  if (e is PlayerException) {
    final name = exoErrorCodeName(e.code);
    b.write('PlayerException(code=${e.code}${name != null ? ' ($name)' : ''}, message=${e.message ?? '-'}, index=${e.index ?? '-'})');
  } else if (e is PlatformException) {
    b.write('PlatformException(code=${e.code}, message=${e.message ?? '-'}, details=${e.details})');
  } else if (e is DioException) {
    b.write('DioException(type=${e.type.name}, status=${e.response?.statusCode ?? '-'}, message=${e.message ?? '-'})');
    final data = e.response?.data;
    if (data != null) {
      var s = data.toString().replaceAll(RegExp(r'\s+'), ' ');
      if (s.length > 200) s = '${s.substring(0, 200)}…';
      b.write(' body=$s');
    }
    if (e.error != null) b.write(' sebab=${e.error}');
  } else if (e is SocketException) {
    b.write('SocketException(${e.message}, address=${e.address?.address ?? '-'}, osError=${e.osError?.message ?? '-'})');
  } else if (e is TimeoutException) {
    b.write('TimeoutException(${e.message ?? 'batas waktu terlampaui'}, durasi=${e.duration ?? '-'})');
  } else {
    b.write('${e.runtimeType}: $e');
  }
  if (st != null) {
    final lines = st.toString().split('\n').where((l) => l.trim().isNotEmpty).take(3).toList();
    if (lines.isNotEmpty) b.write('\n  tumpukan: ${lines.join(' | ')}');
  }
  return b.toString();
}
