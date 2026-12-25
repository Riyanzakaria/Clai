// Formasi bangku & unit — Reproduksi Log HP 23 Des 12:45
// ("direct-jatuh" -> "Kasih Aba Aba" ditolak HTTP 403 pada start=693762 di
// bawah 1 MiB + PlayerException media3=2000 EOFException):
//
// Kasus:
//  1. crossfade & gapless: DIRECT-1 jatuh & trek tanpa muxed; klien warisan #1
//     (ANDROID) ditolak HTTP 403 pada start=693762 (< 1 MiB) ->
//     refreshAdaptiveFor meneruskan rejectedUserAgent -> rotasi ke klien #2
//     (ANDROID_VR/IOS) pada itag sama -> tembus 693762 in-place
//     (proxy-segarkan-url) lalu seek 1:20 tunggu >= 5 dtk posisi terus jalan,
//     0 turun kualitas, 0 skip.
//  2. crossfade & gapless: PlayerException media3=2000 EOFException pada
//     rentang tengah -> dikenali isMidStreamRecoverableError &
//     isContainerOrRangeRejection -> pulih bersih di posisi tengah tanpa skip.
//  3. Unit murni: isMidStreamRecoverableError mengenali media3=2000
//     EOFException dan YtMusicProvider.orderLegacyClientNames memindahkan
//     ANDROID yang tertolak ke belakang (IOS & ANDROID_VR naik ke depan).
import 'dart:io';

import 'package:clai/core/error_describe.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:clai/providers/music_provider.dart';
import 'package:clai/providers/ytmusic/ytmusic_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

import 'formasi_bangku_harness.dart';

const int _port = 18788;
const String _androidVrUa =
    'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';

class _LegacyClientRotationProvider extends BenchProvider
    implements FreshResolution, TargetedFreshResolution {
  _LegacyClientRotationProvider(
    super.mediaPort, {
    required this.serverPort,
    required this.totalBytes,
    required this.guardedIds,
    required this.muxedAvailable,
  });

  final int serverPort;
  final int totalBytes;
  final Set<String> guardedIds;
  final bool muxedAvailable;
  final List<String?> receivedRejectedUas = [];

  StreamInfo _mkAndroid(Track t) => StreamInfo(
        url: 'http://127.0.0.1:$serverPort/android/${t.id}',
        mimeType: 'audio/mp4',
        itag: 140,
        codec: 'aac',
        bitrate: 128000,
        contentLength: totalBytes,
        userAgent: ResolvingAudioSource.playerUserAgent,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  StreamInfo _mkAndroidVr(Track t) => StreamInfo(
        url: 'http://127.0.0.1:$serverPort/android_vr/${t.id}',
        mimeType: 'audio/mp4',
        itag: 140,
        codec: 'aac',
        bitrate: 128000,
        contentLength: totalBytes,
        userAgent: _androidVrUa,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  @override
  Future<StreamInfo> resolveStream(
    Track track,
    StreamQuality quality, {
    bool Function()? stillWanted,
  }) async {
    if (guardedIds.contains(track.id)) {
      resolveCalls.add(track.id);
      return _mkAndroid(track);
    }
    return super.resolveStream(track, quality, stillWanted: stillWanted);
  }

  @override
  Future<StreamInfo> resolveStreamFresh(Track track, StreamQuality quality) =>
      resolveStreamFreshForItag(track, quality);

  @override
  Future<StreamInfo> resolveStreamFreshForItag(
    Track track,
    StreamQuality quality, {
    int? preferredItag,
    bool invalidateDirectSession = false,
    String? rejectedUserAgent,
  }) async {
    receivedRejectedUas.add(rejectedUserAgent);
    if (guardedIds.contains(track.id)) {
      // Simulasikan rotasi klien saat ANDROID ditolak: pindah ke ANDROID_VR.
      if (rejectedUserAgent == ResolvingAudioSource.playerUserAgent) {
        return _mkAndroidVr(track);
      }
      return _mkAndroid(track);
    }
    return super.resolveStream(track, quality);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallback(Track track) async {
    if (!muxedAvailable) return null;
    if (guardedIds.contains(track.id)) {
      return StreamInfo(
        url: 'http://127.0.0.1:$serverPort/muxed/${track.id}',
        mimeType: 'video/mp4',
        itag: 18,
        bitrate: 96000,
        contentLength: totalBytes,
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
    }
    return super.resolveMuxedFallback(track);
  }

  @override
  Future<StreamInfo?> resolveMuxedFallbackFresh(Track track) =>
      resolveMuxedFallback(track);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final world = BenchWorld(_port);
  late HttpServer realServer;
  const totalBytes = 3145728; // 3 MiB
  const rejectOffset = 693762; // persis start=693762 pada log HP 23 Des 12:45

  setUpAll(() async {
    await world.startAll();
    realServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    realServer.listen((req) async {
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final m = range == null
          ? null
          : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = m == null ? 0 : int.parse(m.group(1)!);
      final endStr = m?.group(2);
      final rawEnd = (endStr == null || endStr.isEmpty)
          ? totalBytes - 1
          : int.parse(endStr);
      final cappedEnd = rawEnd >= totalBytes ? totalBytes - 1 : rawEnd;

      // Klien ANDROID anonim menolak start >= 693762 (di bawah 1 MiB) dengan 403.
      if (req.uri.path.startsWith('/android/') && start >= rejectOffset) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      // Klien ANDROID_VR wajib memakai UA pasangannya sendiri.
      if (req.uri.path.startsWith('/android_vr/')) {
        final ua = req.headers.value(HttpHeaders.userAgentHeader);
        if (ua != _androidVrUa) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
      }

      final fill = req.uri.path.startsWith('/muxed/') ? 0xBB : 0xAA;
      final len = cappedEnd - start + 1;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$cappedEnd/$totalBytes',
      );
      req.response.contentLength = len;
      req.response.add(List.filled(len, fill));
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await realServer.close(force: true);
    await world.stopAll();
  });

  Future<void> toMode(BenchSession s, {required bool xf}) async {
    if (xf) {
      await s.handler.setTransitionMode('crossfade');
      await s.handler.setCrossfadeSecs(1);
    } else {
      await s.handler.setTransitionMode('gapless');
    }
  }

  Future<void> runClientRotationOn693762({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}kasih_aba_aba';
    final id2 = '${prefix}dj_saket_mangat_2';
    final prov = _LegacyClientRotationProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      muxedAvailable: false,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);
      world.platform.reopenProxyOnSeek = true;
      world.platform.proxyWindowReopenAt[id1] = const Duration(seconds: 2);

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'RotasiKlien',
      );
      expect(
        await waitFor(
          () =>
              tap.has('proxy-segarkan-url') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1,
          label: '$prefix: ANDROID 403 di >=693762 rotasi in-place ke ANDROID_VR',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(
        prov.receivedRejectedUas,
        contains(ResolvingAudioSource.playerUserAgent),
      );

      // Seek ke 1:20 dan tunggu >= 5 dtk -> posisi terus berjalan.
      await s.handler.seek(const Duration(minutes: 1, seconds: 20));
      expect(
        await waitFor(
          () =>
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 19),
          label: '$prefix: seek 1:20 mulus di klien rotasi ANDROID_VR',
          timeout: const Duration(seconds: 8),
        ),
        isTrue,
        reason: tap.dump(),
      );
      final posAfterSeek = s.handler.position;
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      tap.drain();
      expect(world.playingNow, isTrue, reason: tap.dump());
      expect(s.handler.engine.current?.id, id1, reason: tap.dump());
      expect(
        s.handler.position,
        greaterThanOrEqualTo(posAfterSeek + const Duration(seconds: 4)),
        reason:
            'posisi harus terus berjalan >= 4 dtk di 1:20 '
            '(awal=$posAfterSeek, kini=${s.handler.position})\n${tap.dump()}',
      );
      expect(tap.countKind('tangga-turun-kualitas'), 0, reason: tap.dump());
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  Future<void> runEof2000MidStreamRecovery({
    required bool xf,
    required String prefix,
  }) async {
    final id1 = '${prefix}kasih_eof';
    final id2 = '${prefix}next_eof';
    final prov = _LegacyClientRotationProvider(
      _port,
      serverPort: realServer.port,
      totalBytes: totalBytes,
      guardedIds: {id1},
      muxedAvailable: true,
    );
    final tap = LogTap()..start();
    final s = await world.openSession(providerOverride: prov);
    try {
      await toMode(s, xf: xf);

      await s.handler.playTracks(
        [bt(id1, secs: 210), bt(id2, secs: 180)],
        0,
        kind: 'search',
        label: 'Eof2000',
      );
      expect(
        await waitFor(
          () => world.playingNow && s.handler.engine.current?.id == id1,
          label: '$prefix: lagu berbunyi sebelum EOFException',
          timeout: const Duration(seconds: 12),
        ),
        isTrue,
        reason: tap.dump(),
      );

      await s.handler.seek(const Duration(minutes: 1, seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      world.platform.postReadyFailures[id1] = const PostReadyFailureSpec(
        failAfter: Duration(minutes: 1, seconds: 10),
        errorCode: 0,
        errorMessage:
            'Source error | natif: media3=2000 (ERROR_CODE_IO_UNSPECIFIED), sebab=EOFException',
        once: true,
      );

      expect(
        await waitFor(
          () =>
              tap.has('tangga-demosi-rentang') &&
              world.playingNow &&
              s.handler.engine.current?.id == id1 &&
              s.handler.position >= const Duration(minutes: 1, seconds: 9),
          label: '$prefix: media3=2000 EOFException pulih rentang-tengah di 1:10',
          timeout: const Duration(seconds: 14),
        ),
        isTrue,
        reason: tap.dump(),
      );
      expect(tap.countKind('berhenti-otomatis'), 0, reason: tap.dump());
      expect(s.noticesWith('Skipping'), 0, reason: tap.dump());
    } finally {
      tap.stop();
      await s.close();
    }
  }

  group('Formasi : Rotasi Klien Warisan & EOFException 2000', () {
    test(
      'Kasus 1 (crossfade): DIRECT jatuh + tanpa muxed + ANDROID 403 di 693762 -> rotasi ANDROID_VR -> play & seek 1:20 jalan >= 5 dtk',
      () => runClientRotationOn693762(xf: true, prefix: 'xf1_'),
    );
    test(
      'Kasus 1 (gapless): DIRECT jatuh + tanpa muxed + ANDROID 403 di 693762 -> rotasi ANDROID_VR -> play & seek 1:20 jalan >= 5 dtk',
      () => runClientRotationOn693762(xf: false, prefix: 'gp1_'),
    );
    test(
      'Kasus 2 (crossfade): media3=2000 EOFException rentang tengah pulih bersih tanpa skip',
      () => runEof2000MidStreamRecovery(xf: true, prefix: 'xf2_'),
    );
    test(
      'Kasus 2 (gapless): media3=2000 EOFException rentang tengah pulih bersih tanpa skip',
      () => runEof2000MidStreamRecovery(xf: false, prefix: 'gp2_'),
    );
  });

  group('Unit murni ', () {
    test('isMidStreamRecoverableError mengenali media3=2000 EOFException', () {
      final eof2000 = PlayerException(
        0,
        'Source error | natif: media3=2000 (ERROR_CODE_IO_UNSPECIFIED), sebab=EOFException',
        0,
      );
      expect(isMidStreamRecoverableError(eof2000), isTrue);
    });

    test('YtMusicProvider.orderLegacyClientNames memindahkan klien ANDROID tertolak ke belakang', () {
      final rotated = YtMusicProvider.orderLegacyClientNames(
        rejectedUserAgent: ResolvingAudioSource.playerUserAgent,
      );
      expect(rotated.first, 'IOS');
      expect(rotated[1], 'ANDROID_VR');
      expect(rotated.last, 'ANDROID');
    });
  });
}
