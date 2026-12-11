import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:just_audio/just_audio.dart';

import '../domain/models.dart';

/// Sumber audio MALAS (v4: resolusi per-trek; v4.1: kontrak proxy & penolakan googlevideo).
///
/// AUDIT v4.1 terhadap kontrak StreamAudioSource just_audio 0.10.6 (dibaca dari sumbernya,
/// _proxyHandlerForSource) — cacat yang ditemukan & diperbaiki di berkas ini:
///
/// 1. PERMINTAAN PERTAMA PASTI DITOLAK. ExoPlayer selalu meminta dengan Range TERBUKA
///    (`bytes=0-`); versi lama meneruskannya apa adanya ke googlevideo. Probe PC 2026-10-23
///    (python + dart:io, tumpukan HTTP yang sama dengan aplikasi): range terbuka & GET
///    tanpa Range pada URL audio adaptif → **HTTP 403**; yang lolos hanya range TERBATAS.
///    Karena itu request() kini SELALU membatasi jendela ambil (maks [maxChunkBytes]).
/// 2. LEDAKAN NULL DI PROXY. Bila ExoPlayer mengirim Range dan respons sumber ber-offset
///    != null, proxy menghitung `offset + contentLength! - 1` — contentLength null membuat
///    handler proxy runtuh DI LUAR try/catch-nya → soket mati → ExoPlayer "(0) Source
///    error" (persis insiden perangkat v4). [planResponse] menjamin: contentLength null
///    ⇒ offset null (proxy mengambil cabang 200 yang aman).
/// 3. MATEMATIKA RANGE DARI HEADER, BUKAN HARAPAN. Panjang kini diturunkan dari
///    Content-Range upstream yang sebenarnya (start/end/total terurai), bukan dari
///    Content-Length saja — termasuk kasus server memotong jendela & kasus 200
///    (Range diabaikan: byte dilewati agar posisi cocok, bila panjangnya diketahui).
/// 4. CADANGAN MUXED SEKALI PER SUMBER. Bila URL adaptif tetap ditolak (403/416/5xx)
///    pada permintaan PERTAMA sumber ini, sumber beralih permanen ke URL progresif
///    (itag 18 — terbukti melayani semua pola range) sebelum satu byte pun disajikan,
///    agar byte satu trek tidak pernah tercampur dari dua berkas berbeda.
/// 5. COBA-ULANG SEBELUM VONIS (Tahap 3). 403/429 pada URL utama dicoba ulang
///    dengan jeda (maks 3 percobaan per jendela) SEBELUM cadangan diambil —
///    403 transien sembuh pada URL yang sama (pelajaran MWEB sumber yang
///    dibedah di studi Tahap 1 + pola drain E3). Pengambilan memakai
///    pasangan UA–URL info (StreamInfo.userAgent; jalur DIRECT-1 membawa
///    UA penerbitnya). Peralihan ke cadangan dilaporkan lewat
///    onPrimaryRejected agar resolver menyegarkan sesi/mengecualikan trek.

// StreamAudioSource ditandai @experimental oleh just_audio, tetapi inilah API resmi
// sumber malasnya — dipakai sadar penuh (satu-satunya jalan resolusi per-trek).
// ignore: experimental_member_use
class ResolvingAudioSource extends StreamAudioSource {
  final Track track;
  final Future<StreamInfo> Function() resolve;

  /// Resolusi URL cadangan (muxed) — null bila provider tak punya.
  final Future<StreamInfo?> Function()? resolveFallback;

  /// Pengambil byte (dapat disuntik untuk uji).
  late final RangeFetcher fetcher;

  /// Laporan penolakan (Tahap 3): dipanggil SATU kali saat URL utama
  /// ditolak edge (403/429 sesudah coba-ulang) dan sumber beralih ke
  /// cadangan muxed. Resolver memakai laporan ini untuk menyegarkan
  /// sesi / mengecualikan trek.
  final void Function()? onPrimaryRejected;

  /// Laporan format SAJIAN (Ronde 8097): dipanggil dari [request]
  /// sesudah satu ambilan BERHASIL, hanya saat info yang benar-benar
  /// disajikan BERUBAH (sajian pertama, dan peralihan ke cadangan).
  /// Inilah kebenaran yang mengikat penanda kualitas Player ke anak
  /// yang berbunyi: anak proxy tidak menentukan formatnya saat
  /// dibangun, melainkan saat byte pertama mengalir — dan bisa
  /// berganti di tengah jalan hanya lewat peralihan fallback di
  /// sini. Ambilan yang gagal tidak melaporkan apa pun.
  final void Function(StreamInfo info)? onServingFormat;

  /// Kunci identitas sajian terakhir yang sudah dilaporkan
  /// (itag|url) — penanda perubahan untuk [onServingFormat].
  String? _servingReportedKey;

  /// Jeda coba-ulang jendela yang ditolak 403/429 sebelum vonis
  /// (pelajaran MWEB upstream: 403 transien sembuh dengan jeda + coba
  /// lagi pada URL yang sama — jangan ulangi dosa memperlakukan 403
  /// pertama sebagai kematian). Dapat di-nol-kan di uji.
  List<Duration> retryDelays = const [
    Duration(milliseconds: 350),
    Duration(milliseconds: 900),
  ];

  /// Batas satu jendela ambil upstream (byte) — lihat cacat 1.
  static const int maxChunkBytes = 1048576;

  /// UA keluarga klien ANDROID — pasangan URL yang diterbitkan klien itu.
  static const String playerUserAgent =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 14; in_ID; Pixel 8) gzip';

  StreamInfo? _primary;
  Future<StreamInfo>? _primaryInFlight;
  StreamInfo? _fallback;
  Future<StreamInfo?>? _fallbackFuture;
  bool _onFallback = false;
  bool _hasServedPrimaryBytes = false;
  bool _primaryRejectionReported = false;
  int? _knownTotal;

  /// Pengambil opsional berend inklusif opsional (`null` = rentang terbuka / GET penuh).
  final OpenRangeFetcher? openFetcher;
  final bool _hasCustomFetcher;

  /// Apakah sumber ini sudah beralih ke cadangan muxed (untuk laporan diagnostik).
  bool get fallbackActive => _onFallback;

  /// Apakah sumber ini sudah pernah menyajikan byte dari aliran utama.
  bool get hasServedPrimaryBytes => _hasServedPrimaryBytes;

  ResolvingAudioSource(
    this.track,
    this.resolve, {
    super.tag,
    this.resolveFallback,
    RangeFetcher? fetcher,
    this.openFetcher,
    this.onPrimaryRejected,
    this.onServingFormat,
  }) : _hasCustomFetcher = fetcher != null {
    this.fetcher = fetcher ?? _defaultFetch;
  }

  Future<FetchedBytes> _defaultFetch(Uri uri,
          {required int start, required int endInclusive}) =>
      fetchHttpRange(uri, start: start, endInclusive: endInclusive);

  /// Satu HttpClient bersama: pooling koneksi ke googlevideo antar permintaan range.
  static final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 10);

  /// Pengambil byte bawaan (dart:io — tumpukan yang sama di perangkat & uji desktop).
  /// [userAgent] = pasangan UA–URL info yang sedang diambil (jalur
  /// DIRECT-1 membawa UA penerbitnya); null = UA bawaan keluarga ANDROID.
  /// Bila [endInclusive] null: [start] == 0 mengirim GET penuh tanpa Range,
  /// [start] > 0 mengirim Range terbuka (`bytes=<start>-`) untuk jalur muxed.
  static Future<FetchedBytes> fetchHttpRange(Uri uri,
      {required int start,
      int? endInclusive,
      String? userAgent,
      Duration chunkTimeout = const Duration(seconds: 15)}) async {
    final req = await _client.getUrl(uri);
    req.headers.set(HttpHeaders.userAgentHeader, userAgent ?? playerUserAgent);
    if (endInclusive != null) {
      // Range terbatas (inklusif di kedua ujung, per semantik header HTTP).
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$endInclusive');
    } else if (start > 0) {
      // Range terbuka untuk aliran progresif setelah fallback muxed.
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-');
    }
    final res = await req.close().timeout(const Duration(seconds: 20));
    return FetchedBytes(
      statusCode: res.statusCode,
      contentLength: res.contentLength,
      contentRange: res.headers.value(HttpHeaders.contentRangeHeader),
      contentType: res.headers.contentType?.mimeType,
      body: enforceChunkInactivityTimeout(res, timeout: chunkTimeout),
    );
  }

  static bool _isSuccessStatus(int statusCode) =>
      statusCode == HttpStatus.ok || statusCode == HttpStatus.partialContent;

  @override
  // ignore: experimental_member_use
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final rangeRequested = start != null || end != null;
    final reqStart = start ?? 0;

    late StreamInfo info;
    late FetchedBytes attempt;

    if (_onFallback) {
      info = _fallback!;
      attempt = await _fetchFallback(info, reqStart, end);
    } else {
      info = await _primaryInfo();
      if (_onFallback) {
        info = _fallback!;
        attempt = await _fetchFallback(info, reqStart, end);
      } else {
        attempt = await _fetchPrimaryWithRetry(info, reqStart, end);
        if (_onFallback && _fallback != null) {
          // Permintaan serentak lain sudah memicu fallback sebelum byte utama
          // disajikan; buang hasil utama agar kedua berkas tak bercampur.
          unawaited(attempt.body.drain<void>().catchError((_) {}));
          info = _fallback!;
          attempt = await _fetchFallback(info, reqStart, end);
        } else if (!_isSuccessStatus(attempt.statusCode)) {
          unawaited(attempt.body.drain<void>().catchError((_) {}));
          // Invarian byte-0: peralihan ke cadangan muxed hanya sah pada byte 0
          // sebelum SATU byte pun dari aliran utama disajikan. Penolakan di
          // reqStart > 0 atau sesudah byte utama mengalir tidak boleh menyambung
          // berkas cadangan ke aliran utama.
          final canFallback = reqStart == 0 &&
              !_hasServedPrimaryBytes &&
              resolveFallback != null;
          if (!canFallback) {
            throw Exception(
              'aliran "${track.title}" ditolak pada rentang tengah '
              '(HTTP ${attempt.statusCode}, start=$reqStart)',
            );
          }
          final fb = await _resolveFallbackOnce();
          if (fb == null) {
            if (_hasServedPrimaryBytes) {
              throw Exception(
                'aliran "${track.title}" ditolak setelah byte utama disajikan '
                '(HTTP ${attempt.statusCode}, start=$reqStart)',
              );
            }
            throw Exception(
              'aliran "${track.title}" ditolak sumber (HTTP ${attempt.statusCode})',
            );
          }
          info = fb;
          attempt = await _fetchFallback(info, reqStart, end);
        }
      }
    }

    if (!_isSuccessStatus(attempt.statusCode)) {
      unawaited(attempt.body.drain<void>().catchError((_) {}));
      throw Exception(
        'aliran "${track.title}" ditolak sumber (HTTP ${attempt.statusCode})',
      );
    }

    if (!_onFallback) {
      _hasServedPrimaryBytes = true;
    }

    // Ronde 8097: ambilan berhasil — [info] kini adalah format yang
    // benar-benar menyajikan byte (utama, atau cadangan sesudah
    // peralihan di atas). Laporkan ke penanda kualitas hanya saat
    // sajiannya berubah; permintaan rentang berikutnya pada sajian
    // yang sama tidak melaporkan ulang.
    final servingKey = '${info.itag}|${info.url}';
    if (_servingReportedKey != servingKey) {
      _servingReportedKey = servingKey;
      onServingFormat?.call(info);
    }
    final plan = planResponse(
      rangeRequested: rangeRequested,
      reqStart: reqStart,
      statusCode: attempt.statusCode,
      fetchedContentLength: attempt.contentLength,
      contentRange: attempt.contentRange,
      knownSourceLength: _knownTotal,
    );
    if (plan.sourceLength != null) _knownTotal = plan.sourceLength;
    var stream = attempt.body;
    if (plan.skipBytes > 0) stream = skipBytes(stream, plan.skipBytes);
    // ignore: experimental_member_use
    return StreamAudioResponse(
      rangeRequestsSupported: plan.rangeRequestsSupported,
      sourceLength: plan.sourceLength,
      contentLength: plan.contentLength,
      offset: plan.offset,
      contentType: attempt.contentType ?? info.mimeType,
      stream: stream,
    );
  }

  Future<StreamInfo> _primaryInfo() {
    final existing = _primary;
    if (existing != null) return Future.value(existing);
    return _primaryInFlight ??= () async {
      try {
        final info = await resolve();
        _primary = info;
        return info;
      } finally {
        _primaryInFlight = null;
      }
    }();
  }

  Future<StreamInfo?> _resolveFallbackOnce() {
    if (_hasServedPrimaryBytes) return Future.value(null);
    return _fallbackFuture ??= () async {
      if (_hasServedPrimaryBytes) return null;
      final fb = await resolveFallback?.call();
      if (fb == null || _hasServedPrimaryBytes) return null;
      _fallback = fb;
      _onFallback = true;
      _knownTotal = null;
      if (!_primaryRejectionReported) {
        _primaryRejectionReported = true;
        onPrimaryRejected?.call();
      }
      return fb;
    }();
  }

  Future<FetchedBytes> _fetchBounded(StreamInfo info, int reqStart, int? end) {
    final w = fetchWindow(reqStart, end, knownTotal: _knownTotal);
    final uri = Uri.parse(info.url);
    if (!_hasCustomFetcher && openFetcher == null) {
      return fetchHttpRange(
        uri,
        start: w.start,
        endInclusive: w.endInclusive,
        userAgent: info.userAgent,
      );
    }
    return fetcher(uri, start: w.start, endInclusive: w.endInclusive);
  }

  Future<FetchedBytes> _fetchFallback(StreamInfo info, int reqStart, int? end) {
    final uri = Uri.parse(info.url);
    int? boundedEnd() {
      if (end == null) return null;
      final cap = _knownTotal != null ? math.min(end, _knownTotal!) : end;
      return math.max(reqStart, cap - 1);
    }

    final open = openFetcher;
    if (open != null) {
      return open(uri, start: reqStart, endInclusive: boundedEnd());
    }
    if (!_hasCustomFetcher) {
      // Cadangan muxed: permintaan terbuka (end == null) tidak dipotong ke
      // jendela 1 MiB; permintaan terbatas tetap dibatasi.
      return fetchHttpRange(
        uri,
        start: reqStart,
        endInclusive: boundedEnd(),
        userAgent: info.userAgent,
      );
    }
    final endInclusive = end != null
        ? boundedEnd()!
        : (_knownTotal != null
            ? math.max(reqStart, _knownTotal! - 1)
            : fetchWindow(reqStart, end, knownTotal: _knownTotal).endInclusive);
    return fetcher(uri, start: reqStart, endInclusive: endInclusive);
  }

  /// Ambil jendela dari URL UTAMA dengan coba-ulang sebelum vonis:
  /// status 403/429 dicoba lagi pada URL yang sama sesudah jeda
  /// [retryDelays] (403 transien adalah pelajaran MWEB upstream dan pola
  /// drain E3 Tahap 2: ≤3 percobaan per jendela). Status lain langsung
  /// dikembalikan ke pemanggil (yang memutuskan fallback).
  Future<FetchedBytes> _fetchPrimaryWithRetry(
      StreamInfo info, int reqStart, int? end) async {
    var attempt = await _fetchBounded(info, reqStart, end);
    var i = 0;
    while ((attempt.statusCode == HttpStatus.forbidden ||
            attempt.statusCode == 429) &&
        i < retryDelays.length) {
      unawaited(attempt.body.drain<void>().catchError((_) {}));
      final delay = retryDelays[i++];
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      attempt = await _fetchBounded(info, reqStart, end);
    }
    return attempt;
  }
}

/// Hasil satu ambilan HTTP mentah (dapat dipalsukan di uji).
class FetchedBytes {
  final int statusCode;
  final int contentLength; // -1 = tak dinyatakan (chunked), semantik dart:io
  final String? contentRange;
  final String? contentType;
  final Stream<List<int>> body;
  const FetchedBytes({
    required this.statusCode,
    required this.contentLength,
    required this.body,
    this.contentRange,
    this.contentType,
  });
}

typedef RangeFetcher = Future<FetchedBytes> Function(Uri uri,
    {required int start, required int endInclusive});

typedef OpenRangeFetcher = Future<FetchedBytes> Function(Uri uri,
    {required int start, required int? endInclusive});

/// Jendela ambil upstream untuk satu request(): selalu terbatas, ditambatkan ke
/// total yang sudah diketahui bila ada. [end] mengikuti kontrak just_audio (eksklusif).
({int start, int endInclusive}) fetchWindow(int start, int? end, {int? knownTotal}) {
  var endEx = end ?? (start + ResolvingAudioSource.maxChunkBytes);
  endEx = math.min(endEx, start + ResolvingAudioSource.maxChunkBytes);
  if (endEx <= start) endEx = start + 1; // jendela minimal 1 byte
  if (knownTotal != null) endEx = math.min(endEx, knownTotal);
  return (start: start, endInclusive: endEx - 1);
}

/// Urai Content-Range: `bytes <start>-<end>/<total|*>`. Null bila tak terbaca.
({int start, int end, int? total})? parseContentRange(String? header) {
  if (header == null) return null;
  final m = RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(header);
  if (m == null) return null;
  return (
    start: int.parse(m.group(1)!),
    end: int.parse(m.group(2)!),
    total: m.group(3) == '*' ? null : int.parse(m.group(3)!),
  );
}

/// Rencana respons yang AMAN terhadap kontrak proxy just_audio (murni — diuji).
class PlannedResponse {
  final int? offset;
  final int? sourceLength;
  final int? contentLength;

  /// Byte awal yang harus dilewati pemanggil dari aliran (kasus 200 + start>0).
  final int skipBytes;
  final bool rangeRequestsSupported;
  const PlannedResponse({
    required this.offset,
    required this.sourceLength,
    required this.contentLength,
    required this.skipBytes,
    required this.rangeRequestsSupported,
  });
}

PlannedResponse planResponse({
  required bool rangeRequested,
  required int reqStart,
  required int statusCode,
  required int fetchedContentLength,
  required String? contentRange,
  required int? knownSourceLength,
}) {
  final cr = statusCode == HttpStatus.partialContent ? parseContentRange(contentRange) : null;
  if (statusCode == HttpStatus.partialContent) {
    final offset = cr?.start ?? reqStart;
    final sourceLength = cr?.total ?? knownSourceLength ??
        (fetchedContentLength >= 0 ? offset + fetchedContentLength : null);
    int? contentLength = fetchedContentLength >= 0
        ? fetchedContentLength
        : (cr != null ? cr.end - cr.start + 1 : (sourceLength != null ? sourceLength - offset : null));
    if (contentLength != null && contentLength < 0) contentLength = null;
    if (rangeRequested && contentLength == null) {
      // Jaminan anti-ledakan proxy: tanpa panjang pasti, offset WAJIB null.
      return PlannedResponse(
          offset: null, sourceLength: null, contentLength: null,
          skipBytes: 0, rangeRequestsSupported: false);
    }
    return PlannedResponse(
        offset: offset, sourceLength: sourceLength, contentLength: contentLength,
        skipBytes: 0, rangeRequestsSupported: true);
  }
  // 200: server mengabaikan Range & mengirim seluruh berkas dari byte 0.
  if (rangeRequested && reqStart > 0) {
    if (fetchedContentLength > reqStart) {
      // Lewati byte agar aliran mulai tepat di posisi yang diminta.
      return PlannedResponse(
          offset: reqStart, sourceLength: fetchedContentLength,
          contentLength: fetchedContentLength - reqStart,
          skipBytes: reqStart, rangeRequestsSupported: true);
    }
    if (fetchedContentLength >= 0) {
      // Posisi diminta di luar berkas: aliran kosong yang jujur.
      return PlannedResponse(
          offset: reqStart, sourceLength: fetchedContentLength, contentLength: 0,
          skipBytes: fetchedContentLength, rangeRequestsSupported: true);
    }
    // Panjang tak diketahui: jangan lewati apa pun, offset null (cabang 200 aman);
    // ExoPlayer memperlakukan 200 sebagai berkas penuh dari 0.
    return PlannedResponse(
        offset: null, sourceLength: null, contentLength: null,
        skipBytes: 0, rangeRequestsSupported: false);
  }
  return PlannedResponse(
      offset: 0,
      sourceLength: fetchedContentLength >= 0 ? fetchedContentLength : knownSourceLength,
      contentLength: fetchedContentLength >= 0 ? fetchedContentLength : null,
      skipBytes: 0, rangeRequestsSupported: true);
}

/// Lewati [count] byte pertama dari aliran (perpotongan chunk aman).
Stream<List<int>> skipBytes(Stream<List<int>> source, int count) async* {
  var remaining = count;
  await for (final chunk in source) {
    if (remaining <= 0) {
      yield chunk;
    } else if (chunk.length <= remaining) {
      remaining -= chunk.length;
    } else {
      yield chunk.sublist(remaining);
      remaining = 0;
    }
  }
}

/// Terapkan timeout inaktivitas antar-chunk pada aliran byte HTTP agar soket
/// yang membisu setelah header 200/206 tidak menahan proxy lokal tanpa batas.
Stream<List<int>> enforceChunkInactivityTimeout(
  Stream<List<int>> source, {
  Duration timeout = const Duration(seconds: 15),
}) =>
    source.timeout(
      timeout,
      onTimeout: (sink) {
        sink.addError(
          TimeoutException(
            'aliran byte macet >${timeout.inSeconds} dtk',
            timeout,
          ),
        );
        sink.close();
      },
    );

void unawaited(Future<void> f) {
  f.catchError((_) => null);
}
