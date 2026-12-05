import 'package:clai/core/error_describe.dart';
import 'package:clai/player/stall_watchdog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// Ronde 8098 — butir 1 (instrumentasi sebab natif) & butir 4
/// (badai refresh proaktif) dari bedah adaptif.
void main() {
  group('extractNativeCause (butir 1) — segmen natif tambalan just_audio',
      () {
    // Bentuk pesan persis seperti yang dihasilkan tambalan
    // third_party/just_audio (PATCHES.md): pesan generik upstream +
    // " | natif: media3=<kode> (<nama>), sebab=<rantai>".
    const patchedMessage = 'Source error | natif: media3=2004 '
        '(ERROR_CODE_IO_BAD_HTTP_STATUS), sebab='
        'InvalidResponseCodeException(HTTP 403): Response code: 403 '
        '<- IOException: Unable to resolve host';

    test('segmen natif terekstrak utuh dari pesan bertambalan', () {
      final seg = extractNativeCause(PlayerException(0, patchedMessage, 0));
      expect(seg, isNotNull);
      expect(seg, contains('media3=2004'));
      expect(seg, contains('ERROR_CODE_IO_BAD_HTTP_STATUS'));
      expect(seg, contains('HTTP 403'));
      expect(seg, contains('InvalidResponseCodeException'));
    });

    test(
        'entri log insiden (describeError) kini memuat sebab natif — '
        'bukan lagi "(0) Source error" buta', () {
      final s = describeError(PlayerException(0, patchedMessage, 0));
      expect(s, contains('TYPE_SOURCE'));
      expect(s, contains('media3=2004'));
      expect(s, contains('ERROR_CODE_IO_BAD_HTTP_STATUS'));
      expect(s, contains('HTTP 403'));
    });

    test('penyebab reset/timeout terbedakan dari 403 lewat segmennya',
        () {
      const resetMessage = 'Source error | natif: media3=2001 '
          '(ERROR_CODE_IO_NETWORK_CONNECTION_FAILED), sebab='
          'UnknownHostException: Unable to resolve host "rr1.googlevideo.com"';
      final seg = extractNativeCause(PlayerException(0, resetMessage, 0));
      expect(seg, contains('media3=2001'));
      expect(seg, contains('ERROR_CODE_IO_NETWORK_CONNECTION_FAILED'));
      expect(seg, isNot(contains('HTTP 403')));
    });

    test('pesan stok tanpa tambalan → null (ketiadaan dicatat, bukan '
        'sebab karangan)', () {
      expect(
          extractNativeCause(PlayerException(0, 'Source error', 0)), isNull);
    });

    test('galat non-pemain & pesan null → null', () {
      expect(extractNativeCause(StateError('natif: media3=2004')), isNull);
      expect(extractNativeCause(PlayerException(0, null, 0)), isNull);
      expect(extractNativeCause(Exception('x')), isNull);
    });
  });

  group('shouldAttemptProactiveRefresh (butir 4) — badai refresh mati',
      () {
    const urlA = 'https://rr1.contoh/videoplayback?expire=1';
    const urlB = 'https://rr2.contoh/videoplayback?expire=2';

    test('sisa hidup panjang (≥ ambang) → tidak menembak', () {
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(minutes: 31),
              currentUrl: urlA,
              attemptedUrl: null),
          isFalse);
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(hours: 5),
              currentUrl: urlA,
              attemptedUrl: urlA),
          isFalse);
    });

    test('sisa hidup pendek, instans belum dicoba → menembak', () {
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(minutes: 29),
              currentUrl: urlA,
              attemptedUrl: null),
          isTrue);
    });

    test(
        'BADAI MATI: sisa hidup pendek tetapi instans URL yang sama '
        'sudah dicoba → tidak menembak lagi', () {
      // Keadaan persis log bangku bedah: sisa berjalan 6→2 menit,
      // detak pengawas tiap ±20 dtk — dulu setiap detak menembak.
      for (final sisa in [6, 5, 4, 3, 2]) {
        expect(
            shouldAttemptProactiveRefresh(
                remaining: Duration(minutes: sisa),
                currentUrl: urlA,
                attemptedUrl: urlA),
            isFalse,
            reason: 'sisa $sisa mnt pada instans yang sama harus senyap');
      }
    });

    test('URL berganti (instans baru) → boleh menembak lagi', () {
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(minutes: 10),
              currentUrl: urlB,
              attemptedUrl: urlA),
          isTrue);
    });

    test(
        'jendela akhir: sisa ≤ lantai layan cache memori (30 dtk) → '
        'diizinkan lagi walau instans sama (resolusi ulang kini '
        'sungguh menghasilkan URL baru)', () {
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(seconds: 30),
              currentUrl: urlA,
              attemptedUrl: urlA),
          isTrue);
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(seconds: 12),
              currentUrl: urlA,
              attemptedUrl: urlA),
          isTrue);
      // Tepat di atas lantai: masih ditahan.
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(seconds: 31),
              currentUrl: urlA,
              attemptedUrl: urlA),
          isFalse);
    });

    test('belum tercache / sudah kedaluwarsa → tidak menembak '
        '(jalur normal & reaktif yang mengurus)', () {
      expect(
          shouldAttemptProactiveRefresh(
              remaining: null, currentUrl: null, attemptedUrl: null),
          isFalse);
      expect(
          shouldAttemptProactiveRefresh(
              remaining: const Duration(minutes: -1),
              currentUrl: urlA,
              attemptedUrl: null),
          isFalse);
    });
  });
}
