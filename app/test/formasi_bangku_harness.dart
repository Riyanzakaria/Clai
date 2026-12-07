// Bangku formasi pemulihan: platform palsu yang setia pada bentuk
// ExoPlayer pada titik-titik yang menentukan perilaku pemulihan.
//
//  - load() memasang sumber + indeks dan memancarkan buffering,
//    lalu future-nya MENETAP bersama penyiapan anak AWAL (model
//    hibrida, Amendemen-2 §3 — persis kontrak prepareResult
//    native): berhasil → ready + LoadResponse (durasi dari tag);
//    gagal → peristiwa idle + kode galat DULU, lalu future melempar
//    PlatformException. Penyiapan awal yang MENGGANTUNG menetap
//    sebagai GAGAL sesudah batas model bangku 10 dtk
//    (Amendemen-2b §2.2 — meniru batas baca HTTP ExoPlayer atas
//    permintaan proxy: di perangkat penyiapan yang menggantung
//    pada akhirnya gagal, bukan menggantung selamanya). Hang
//    tahap-RESOLVER (anak tangga ketat childFor, upaya XF ketat,
//    prewarm) tetap tidak pernah selesai menurut rancangan —
//    tahap itu future sisi-aplikasi yang diawasi jam upaya /
//    tenggat langkah pemulihan.
//    Anak berikutnya disiapkan lewat peristiwa saja: berhasil →
//    ready; gagal → idle + kode galat (persis PlaybackException
//    ExoPlayer); menggantung → senyap, keadaan tetap buffering.
//  - Anak proxy disiapkan lewat GET sungguhan ke proxy just_audio;
//    resolver yang melempar di dalam request() dijawab HTTP >= 400
//    oleh proxy = penyiapan gagal; resolver yang menggantung membuat
//    GET tidak pernah selesai = penyiapan senyap.
//  - seek() mengakui segera dan menyiapkan secara asinkron, seperti
//    ExoPlayer: future seek tidak menunggu penyiapan anak tujuan.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/l10n/app_localizations_en.dart';
import 'package:clai/l10n/l10n.dart';
import 'package:clai/player/audio_handler.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/player/similarity.dart';
import 'package:clai/services/observability.dart';

enum BenchMode { ok, hang, fail, slow }

Track bt(String id, {int secs = 4}) => Track(
      key: TrackKey('ytmusic', id),
      title: 'Lagu $id',
      artistNames: 'Artis $id',
      duration: Duration(seconds: secs),
      playableRef: id,
    );

void bsay(String msg) =>
    // ignore: avoid_print
    print('[bangku ${DateTime.now().toIso8601String()}] $msg');

class BenchProvider implements MusicProvider {
  BenchProvider(this.mediaPort);
  final int mediaPort;
  final Map<String, BenchMode> modes = {};
  final Map<String, Duration> slowDelays = {};
  final List<String> resolveCalls = [];

  BenchMode modeOf(Track t) => modes[t.id] ?? BenchMode.ok;

  StreamInfo _info(Track t) => StreamInfo(
        url: 'http://127.0.0.1:$mediaPort/media/${t.id}',
        mimeType: 'audio/mp4',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  @override
  String get id => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  Future<SearchResults> search(String query) async => const SearchResults();
  @override
  Future<List<String>> searchSuggestions(String query) async => const [];
  @override
  Future<ContentPage> getAlbum(String albumId) async =>
      ContentPage(kind: 'album', id: albumId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getPlaylist(String playlistId) async =>
      ContentPage(kind: 'playlist', id: playlistId, title: 'x', tracks: const []);
  @override
  Future<ContentPage> getArtist(String artistId) async =>
      ContentPage(kind: 'artist', id: artistId, title: 'x', tracks: const []);
  @override
  Future<List<Track>> getRelated(Track seed) async => const [];
  @override
  Future<List<Track>> getSameArtist(Track seed) async => const [];
  @override
  Future<List<Artist>> getSimilarArtists(Track seed) async => const [];
  @override
  Future<List<Track>> getSameGenre(Track seed) async => const [];
  @override
  Future<StreamInfo> resolveStream(Track track, StreamQuality quality,
      {bool Function()? stillWanted}) {
    resolveCalls.add(track.id);
    switch (modeOf(track)) {
      case BenchMode.hang:
        return Completer<StreamInfo>().future;
      case BenchMode.fail:
        return Future.error(StateError('resolver menolak ${track.id}'));
      case BenchMode.slow:
        return Future.delayed(
          slowDelays[track.id] ?? const Duration(seconds: 12),
          () => _info(track),
        );
      case BenchMode.ok:
        return Future.value(_info(track));
    }
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) {
    switch (modeOf(track)) {
      case BenchMode.hang:
        return Completer<StreamInfo?>().future;
      case BenchMode.fail:
        return Future.error(StateError('muxed menolak ${track.id}'));
      case BenchMode.slow:
        return Future.delayed(
          slowDelays[track.id] ?? const Duration(seconds: 12),
          () => _info(track),
        );
      case BenchMode.ok:
        return Future.value(_info(track));
    }
  }
}

class BenchSimilarity implements SimilaritySource {
  @override
  Future<List<Track>> sameArtist(Track seed) async => const [];
  @override
  Future<List<Track>> related(Track seed) async => const [];
  @override
  Future<List<Artist>> similarArtists(Track seed) async => const [];
  @override
  Future<List<Track>> artistTopTracks(String artistId) async => const [];
  @override
  Future<List<Track>> sameGenre(Track seed) async => const [];
}

class _MediaServer {
  _MediaServer(this.port);
  final int port;
  static const int totalBytes = 256 * 1024;
  HttpServer? _server;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _server!.listen((req) async {
      try {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        var start = 0;
        var end = totalBytes - 1;
        if (range != null) {
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          if (m != null) {
            start = int.parse(m.group(1)!);
            if (m.group(2)!.isNotEmpty) end = int.parse(m.group(2)!);
            if (end >= totalBytes) end = totalBytes - 1;
            if (start >= totalBytes) start = totalBytes - 1;
          }
        }
        final len = end - start + 1;
        req.response.statusCode =
            range != null ? HttpStatus.partialContent : HttpStatus.ok;
        if (range != null) {
          req.response.headers.set(
              HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalBytes');
        }
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp4');
        req.response.contentLength = len;
        req.response.add(Uint8List(len));
        await req.response.close();
      } catch (_) {
        try {
          await req.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> stop() async {
    await _server?.close(force: true);
  }
}

class FakePlatform extends JustAudioPlatform {
  FakePlatform(this.mediaPort);
  final int mediaPort;
  final List<FakePlayer> instances = [];

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = FakePlayer(request.id, mediaPort);
    instances.add(p);
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
          DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
          DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class FakePlayer extends AudioPlayerPlatform {
  FakePlayer(super.id, this.mediaPort);

  final int mediaPort;
  final _eventCtl = StreamController<PlaybackEventMessage>.broadcast();
  final _dataCtl = StreamController<PlayerDataMessage>.broadcast();

  /// Amendemen-2b (§2.2): batas model bangku untuk penyiapan
  /// anak awal di [load] — orde besarnya meniru timeout baca
  /// data-source ExoPlayer (±8 dtk) dengan margin agar mesin
  /// pengawas 6 dtk (tersangka) dan tenggat langkah 6 dtk tetap
  /// terbukti menembak LEBIH DULU dari penetapan platform ini.
  /// Konstanta model bangku, BUKAN ambang produk.
  static const _loadPrepareTimeout = Duration(seconds: 10);

  List<AudioSourceMessage> children = [];
  int currentIndex = 0;
  Duration position = Duration.zero;
  bool playing = false;
  bool playWhenReady = false;
  bool prepared = false;
  bool disposed = false;
  Timer? _ticker;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      _eventCtl.stream;
  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _dataCtl.stream;

  static Duration? _tagDuration(Object? tag) {
    if (tag is Map && tag['duration'] is int) {
      return Duration(milliseconds: tag['duration'] as int);
    }
    if (tag is MediaItem) return tag.duration;
    return null;
  }

  Duration get _childDuration {
    if (currentIndex < 0 || currentIndex >= children.length) {
      return const Duration(seconds: 4);
    }
    final child = children[currentIndex];
    if (child is UriAudioSourceMessage) {
      final d = _tagDuration(child.tag);
      if (d != null) return d;
    }
    return const Duration(seconds: 4);
  }

  void _emitEvent(ProcessingStateMessage state) {
    if (disposed || _eventCtl.isClosed) return;
    _eventCtl.add(PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition:
          state == ProcessingStateMessage.ready ? _childDuration : position,
      duration: _childDuration,
      icyMetadata: null,
      currentIndex: currentIndex,
      androidAudioSessionId: 42,
    ));
  }

  /// Kegagalan penyiapan asinkron ala ExoPlayer: keadaan idle + kode
  /// galat pada indeks anak yang gugur — bukan membeku di loading.
  void _emitErrorEvent(int index) {
    if (disposed || _eventCtl.isClosed) return;
    _eventCtl.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.idle,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: _childDuration,
      icyMetadata: null,
      currentIndex: index,
      androidAudioSessionId: 42,
      errorCode: 1001,
      errorMessage: 'penyiapan anak $index gagal',
    ));
  }

  void _emitData() {
    if (disposed || _dataCtl.isClosed) return;
    _dataCtl.add(PlayerDataMessage(playing: playing, volume: 1.0, speed: 1.0));
  }

  /// Penyiapan anak [index]. Anak proxy disiapkan lewat GET sungguhan
  /// ke proxy just_audio; status HTTP >= 400 (resolver melempar di
  /// dalam request()) = penyiapan GAGAL → lempar StateError.
  Future<void> _prepare(int index) async {
    if (index < 0 || index >= children.length) {
      prepared = true;
      return;
    }
    prepared = false;
    final child = children[index];
    Uri? uri;
    if (child is UriAudioSourceMessage) uri = Uri.tryParse(child.uri);
    if (uri != null &&
        uri.scheme == 'http' &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
        uri.port != mediaPort) {
      final client = HttpClient();
      try {
        final req = await client.getUrl(uri);
        final res = await req.close();
        await res.drain<void>();
        if (res.statusCode >= 400) {
          throw StateError(
              'penyiapan anak $index ditolak proxy (HTTP ${res.statusCode})');
        }
      } finally {
        client.close(force: true);
      }
    }
    prepared = true;
  }

  /// Penyiapan asinkron: berhasil → ready (+ putar bila diminta);
  /// gagal → idle + kode galat; menggantung → senyap selamanya.
  void _prepareAsync(int index) {
    unawaited(_prepare(index).then((_) {
      if (disposed) return;
      _emitEvent(ProcessingStateMessage.ready);
      if (playWhenReady) {
        playing = true;
        _emitData();
        _ensureTicker();
      }
    }).catchError((Object e) {
      bsay('  [pemain $id] penyiapan anak $index GAGAL: $e '
          '— idle + kode galat');
      prepared = false;
      playing = false;
      _emitData();
      _emitErrorEvent(index);
    }));
  }

  void _ensureTicker() {
    _ticker ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (disposed || !playing || !prepared) return;
      position += const Duration(milliseconds: 100);
      if (position >= _childDuration) {
        _onChildEnded();
      } else {
        _emitEvent(ProcessingStateMessage.ready);
      }
    });
  }

  void _onChildEnded() {
    if (currentIndex + 1 < children.length) {
      currentIndex++;
      position = Duration.zero;
      playing = false;
      _emitData();
      _emitEvent(ProcessingStateMessage.loading);
      _prepareAsync(currentIndex);
    } else {
      playing = false;
      playWhenReady = false;
      position = _childDuration;
      _emitData();
      _emitEvent(ProcessingStateMessage.completed);
    }
  }

  static List<AudioSourceMessage> _flatten(AudioSourceMessage msg) {
    if (msg is ConcatenatingAudioSourceMessage) {
      return [for (final c in msg.children) ..._flatten(c)];
    }
    return [msg];
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    children = _flatten(request.audioSourceMessage);
    currentIndex = request.initialIndex ?? 0;
    position = request.initialPosition ?? Duration.zero;
    prepared = false;
    _emitEvent(ProcessingStateMessage.buffering);
    // Model hibrida setia perangkat (Amendemen-2 §3): future load()
    // menetap bersama penyiapan anak AWAL — sukses → ready +
    // LoadResponse; gagal → peristiwa galat DULU (urutan native:
    // siaran peristiwa mendahului penyelesaian future), lalu lempar
    // PlatformException agar konversi PlatformException →
    // PlayerException di _load just_audio berjalan persis seperti
    // di perangkat. Penyiapan awal yang menggantung menetap
    // sebagai GAGAL sesudah _loadPrepareTimeout (Amendemen-2b
    // §2.2): di perangkat, penyiapan yang menggantung pada
    // akhirnya gagal oleh timeout baca ExoPlayer — ketakterbatasan
    // hang fake di tahap ini mengubah penundaan device yang
    // terbatas menjadi kematian permanen. Jalur pengirimannya
    // persis cabang gagal di bawah. Penyiapan anak awal hanya
    // berjalan di sini; _prepareAsync tetap khusus target
    // maju/seek yang hasilnya peristiwa saja (model hang anak
    // malas F0 tidak dibuka kembali).
    final initialIndex = currentIndex;
    try {
      await _prepare(initialIndex).timeout(
        _loadPrepareTimeout,
        onTimeout: () => throw StateError(
            'penyiapan anak $initialIndex melewati batas model '
            'bangku ${_loadPrepareTimeout.inSeconds} dtk'),
      );
    } catch (e) {
      _emitErrorEvent(initialIndex);
      throw PlatformException(
        code: '1001',
        message: 'penyiapan anak $initialIndex gagal: $e',
        details: {'index': initialIndex},
      );
    }
    if (disposed) return LoadResponse(duration: _childDuration);
    _emitEvent(ProcessingStateMessage.ready);
    if (playWhenReady) {
      playing = true;
      _emitData();
      _ensureTicker();
    }
    return LoadResponse(duration: _childDuration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    playWhenReady = true;
    if (prepared && !disposed) {
      playing = true;
      _emitData();
      _emitEvent(ProcessingStateMessage.ready);
      _ensureTicker();
    }
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    playWhenReady = false;
    playing = false;
    _emitData();
    _emitEvent(ProcessingStateMessage.ready);
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (request.index != null && request.index != currentIndex) {
      currentIndex = request.index!;
      position = request.position ?? Duration.zero;
      playing = false;
      _emitData();
      _emitEvent(ProcessingStateMessage.loading);
      // Setia ExoPlayer: seek diakui segera; penyiapan berjalan
      // asinkron dan kegagalannya tiba sebagai peristiwa galat.
      _prepareAsync(currentIndex);
      return SeekResponse();
    }
    position = request.position ?? position;
    _emitEvent(ProcessingStateMessage.ready);
    return SeekResponse();
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    disposed = true;
    playing = false;
    _ticker?.cancel();
    return DisposeResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    final at = request.index.clamp(0, children.length);
    children.insertAll(at, [for (final c in request.children) ..._flatten(c)]);
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    if (request.startIndex >= 0 && request.endIndex <= children.length) {
      children.removeRange(request.startIndex, request.endIndex);
    }
    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
      ConcatenatingMoveRequest request) async {
    if (request.currentIndex >= 0 &&
        request.currentIndex < children.length &&
        request.newIndex >= 0 &&
        request.newIndex <= children.length) {
      final c = children.removeAt(request.currentIndex);
      children.insert(request.newIndex, c);
    }
    return ConcatenatingMoveResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
          SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(
          SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();
  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();
  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) async =>
          SetAutomaticallyWaitsToMinimizeStallingResponse();
  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) async =>
          SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse();
  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) async =>
      SetPreferredPeakBitRateResponse();
  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) async =>
      SetAllowsExternalPlaybackResponse();
  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest request) async =>
      SetAndroidAudioAttributesResponse();
  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(
          AudioEffectSetEnabledRequest request) async =>
      AudioEffectSetEnabledResponse();
  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      androidLoudnessEnhancerSetTargetGain(
              AndroidLoudnessEnhancerSetTargetGainRequest request) async =>
          AndroidLoudnessEnhancerSetTargetGainResponse();
  @override
  Future<SetWebCrossOriginResponse> setWebCrossOrigin(
          SetWebCrossOriginRequest request) async =>
      SetWebCrossOriginResponse();
  @override
  Future<SetWebSinkIdResponse> setWebSinkId(SetWebSinkIdRequest request) async =>
      SetWebSinkIdResponse();
}

class LogTap {
  final List<({DateTime at, String kind, String detail})> collected = [];
  final Set<String> _seen = {};
  Timer? _timer;

  void start() {
    Observability.instance.entries.clear();
    _timer = Timer.periodic(const Duration(milliseconds: 150), (_) => drain());
  }

  void drain() {
    for (final e in Observability.instance.entries) {
      final k = '${e.at.microsecondsSinceEpoch}|${e.kind}|${e.detail}';
      if (_seen.add(k)) collected.add(e);
    }
  }

  void stop() {
    _timer?.cancel();
    drain();
  }

  List<({DateTime at, String kind, String detail})> ofKind(String kind) =>
      collected.where((e) => e.kind == kind).toList();

  bool has(String kind) => collected.any((e) => e.kind == kind);

  int countKind(String kind) => ofKind(kind).length;

  /// Entri [kind] yang detailnya menyebut [needle] (judul trek, kunci,
  /// atau fragmen lain).
  List<({DateTime at, String kind, String detail})> ofKindWith(
          String kind, String needle) =>
      ofKind(kind).where((e) => e.detail.contains(needle)).toList();

  String dump() {
    final b = StringBuffer();
    for (final e in collected) {
      b.writeln(
          '${e.at.toIso8601String()} [${e.kind}] ${e.detail.replaceAll('\n', ' ⏎ ')}');
    }
    return b.toString();
  }
}

Future<bool> waitFor(bool Function() cond,
    {required String label,
    Duration timeout = const Duration(seconds: 60)}) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < timeout) {
    if (cond()) {
      bsay('TERCAPAI: $label (${sw.elapsed.inMilliseconds} ms)');
      return true;
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  bsay('TIMEOUT: $label');
  return false;
}

class BenchSession {
  BenchSession(this.db, this.handler, this.provider, this.dir);
  final AppDb db;
  final ClaiAudioHandler handler;
  final BenchProvider provider;
  final Directory dir;
  final List<String> notices = [];
  StreamSubscription<String>? _noticeSub;

  void listenNotices() {
    _noticeSub = handler.notices.stream.listen(notices.add);
  }

  int noticesWith(String needle) =>
      notices.where((n) => n.contains(needle)).length;

  Future<void> close() async {
    await _noticeSub?.cancel();
    try {
      await handler.stop();
    } catch (_) {}
    // Beri waktu pekerjaan yang sudah terlanjur berjalan (pemulihan /
    // eskalasi pengawas yang diluncurkan tik terakhir) untuk selesai
    // selagi basis data masih terbuka — menutup basis data di tengah
    // pekerjaan itu melempar galat asinkron yang bukan milik formasi.
    await Future<void>.delayed(const Duration(seconds: 8));
    await db.close();
  }
}

class BenchWorld {
  BenchWorld(this.mediaPort);
  final int mediaPort;
  late final _MediaServer _server = _MediaServer(mediaPort);
  late final FakePlatform platform = FakePlatform(mediaPort);
  JustAudioPlatform? _original;
  int _instanceBase = 0;

  Future<void> startAll() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    HttpOverrides.global = null;
    // Asersi notis formasi ditulis terhadap redaksi Inggris
    // ("Queue finished", "Skipping …", "Couldn't prepare
    // playback") — tanpa ini, l10n non-UI jatuh ke Bahasa
    // Indonesia dan asersi itu gagal/vakum tergantung urutan
    // proses. Tetapkan Inggris secara deterministik untuk
    // seluruh bangku.
    setCurrentL10n(AppLocalizationsEn());
    await _server.start();
    _original = JustAudioPlatform.instance;
    JustAudioPlatform.instance = platform;
  }

  Future<void> stopAll() async {
    if (_original != null) JustAudioPlatform.instance = _original!;
    await _server.stop();
  }

  /// Pemain yang berbunyi di antara instans yang lahir sejak sesi
  /// terakhir dibuka (mengabaikan sisa sesi sebelumnya).
  bool get playingNow => platform.instances
      .skip(_instanceBase)
      .any((p) => !p.disposed && p.playing);

  Future<BenchSession> openSession() async {
    _instanceBase = platform.instances.length;
    final dir = await Directory.systemTemp.createTemp('formasibangku');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => dir.path,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.audio_session'),
      (call) async => null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.ryanheise.android_audio_manager'),
      (call) async => null,
    );
    final db = AppDb();
    await db.openAt('${dir.path}/t.db');
    final provider = BenchProvider(mediaPort);
    final handler = ClaiAudioHandler(
      db: db,
      provider: provider,
      similaritySource: BenchSimilarity(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 900));
    final session = BenchSession(db, handler, provider, dir);
    session.listenNotices();
    return session;
  }
}
