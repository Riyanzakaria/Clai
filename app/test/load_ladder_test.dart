import 'dart:async';

import 'package:clai/domain/models.dart';
import 'package:clai/player/load_ladder.dart';
import 'package:clai/player/resolving_audio_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// Tangga strategi muat: urutan maju saat gagal, kelengketan pemenang,
/// kegagalan total setelah ketiga anak — dengan percobaan & resolusi palsu.
/// Ronde 8099: nomor anak mengikuti urutan prioritas baru (0 = proxy
/// adaptif, 1 = adaptif URI, 2 = muxed); uji childFor di bawah menyebut
/// anak dengan konstanta/namanya, bukan nomor lama.
void main() {
  const track = Track(
      key: TrackKey('ytmusic', 'x'), title: 'Uji', artistNames: 'A', playableRef: 'x');
  StreamInfo info(String url) => StreamInfo(
      url: url, mimeType: 'audio/webm', expiresAt: DateTime.now().add(const Duration(hours: 1)));

  LoadLadder ladder({
    Future<StreamInfo> Function(Track)? adaptive,
    Future<StreamInfo?> Function(Track)? muxed,
    bool Function(Track)? isLocal,
  }) =>
      LoadLadder(
        // Ronde 8054: resolveAdaptive tangga kini menerima {stillWanted};
        // pembantu uji membungkus resolver uji berbentuk lama.
        resolveAdaptive: (t, {stillWanted}) =>
            (adaptive ?? (x) async => info('https://contoh/adaptif'))(t),
        resolveMuxed: muxed ?? (t) async => info('https://contoh/muxed'),
        tagFor: (t) => 'tag-${t.id}',
        isLocal: isLocal ?? ((t) => false),
      );

  group('run: urutan & kelengketan', () {
    test('semua anak gagal → percobaan [0,1,2] lalu melempar galat terakhir', () async {
      final l = ladder();
      final tried = <int>[];
      final failed = <int>[];
      await expectLater(
        l.run(
          attempt: (rung) async {
            tried.add(rung);
            throw StateError('gagal-$rung');
          },
          onRungFailed: (rung, e, st) => failed.add(rung),
        ),
        throwsA(predicate((e) => e.toString().contains('gagal-2'))),
      );
      expect(tried, [0, 1, 2]);
      expect(failed, [0, 1, 2]);
      expect(l.stickyRung, 0); // tak ada pemenang: lengket tidak bergerak
    });

    test('berhasil di anak 1 → pemenang lengket; pemuatan berikut mulai dari 1', () async {
      final l = ladder();
      final tried1 = <int>[];
      final winner = await l.run(attempt: (rung) async {
        tried1.add(rung);
        if (rung == 0) throw StateError('anak 0 gugur');
      });
      expect(winner, 1);
      expect(tried1, [0, 1]);
      expect(l.stickyRung, 1);

      final tried2 = <int>[];
      final winner2 = await l.run(attempt: (rung) async {
        tried2.add(rung);
      });
      expect(winner2, 1);
      expect(tried2, [1]); // langsung dari pemenang, anak 0 tidak dicoba ulang
    });

    test('kemenangan muxed tidak lengket; override khusus-trek merotasi [2,0,1]',
        () async {
      final l = ladder();
      const otherTrack = Track(
          key: TrackKey('ytmusic', 'y'),
          title: 'Lain',
          artistNames: 'B',
          playableRef: 'y');
      final won = await l.run(
          trackKey: track.key,
          attempt: (rung) async {
            if (rung != 2) throw StateError('belum');
          });
      expect(won, LoadLadder.rungMuxedUri);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.effectiveRungFor(otherTrack.key), LoadLadder.rungAdaptiveProxy);
      l.demoteToMuxedForTrack(track.key);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.effectiveRungFor(otherTrack.key), LoadLadder.rungAdaptiveProxy);
      final tried = <int>[];
      await expectLater(
        l.run(
            trackKey: track.key,
            attempt: (rung) async {
              tried.add(rung);
              throw StateError('semua gugur');
            }),
        throwsStateError,
      );
      expect(tried, [2, 0, 1]);
    });

    test('advance memutar proxy → URI → muxed khusus-trek lalu kembali ke proxy',
        () {
      final l = ladder();
      expect(l.advance(trackKey: track.key), LoadLadder.rungAdaptiveUri);
      expect(l.advance(trackKey: track.key), LoadLadder.rungMuxedUri);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.advance(trackKey: track.key), LoadLadder.rungAdaptiveProxy);
      expect(l.orderForAttempt(), [0, 1, 2]);
    });

    test('demoteToMuxedForTrack hanya mendemosikan trek bersangkutan', () {
      final l = ladder();
      const otherTrack = Track(
          key: TrackKey('ytmusic', 'y'),
          title: 'Lain',
          artistNames: 'B',
          playableRef: 'y');
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      expect(l.demoteToMuxedForTrack(track.key), LoadLadder.rungMuxedUri);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungMuxedUri);
      expect(l.effectiveRungFor(otherTrack.key), LoadLadder.rungAdaptiveProxy);
      expect(l.stickyRung, LoadLadder.rungAdaptiveProxy);
      l.clearTrackMuxedOverride(track.key);
      expect(l.effectiveRungFor(track.key), LoadLadder.rungAdaptiveProxy);
    });
  });

  group('childFor', () {
    test('anak adaptif URI: URI adaptif dengan header pasangan (UA + Referer)', () async {
      final src = await ladder().childFor(track, LoadLadder.rungAdaptiveUri, strict: true);
      expect(src, isA<UriAudioSource>());
      final uri = src as UriAudioSource;
      expect(uri.uri.toString(), 'https://contoh/adaptif');
      expect(uri.headers?['User-Agent'], ResolvingAudioSource.playerUserAgent);
      expect(uri.headers?['Referer'], 'https://music.youtube.com/');
    });

    // Ronde 8099: dua uji berikut dulu memakai literal 0 untuk anak
    // adaptif URI; nomor 0 kini anak proxy. Konstanta dipakai agar
    // maksud uji tidak ikut bergeser oleh penomoran ulang.
    test('anak adaptif URI ketat: kegagalan resolusi DILEMPAR (tangga harus tahu)', () async {
      final l = ladder(adaptive: (t) async => throw StateError('resolusi mati'));
      await expectLater(
          l.childFor(track, LoadLadder.rungAdaptiveUri, strict: true), throwsStateError);
    });

    test('anak adaptif URI longgar: kegagalan resolusi menurun ke proxy untuk trek itu', () async {
      final l = ladder(adaptive: (t) async => throw StateError('resolusi mati'));
      final src = await l.childFor(track, LoadLadder.rungAdaptiveUri);
      expect(src, isA<ResolvingAudioSource>());
    });

    test('anak adaptif URI longgar: resolusi menggantung dibatasi lalu proxy', () async {
      final pending = Completer<StreamInfo>();
      final l = ladder(adaptive: (t) => pending.future);
      final src = await l.childFor(track, LoadLadder.rungAdaptiveUri);
      expect(src, isA<ResolvingAudioSource>());
      pending.complete(info('https://contoh/terlambat'));
    });

    test('anak muxed: URI muxed dengan header yang sama', () async {
      final src = await ladder().childFor(track, LoadLadder.rungMuxedUri, strict: true);
      final uri = src as UriAudioSource;
      expect(uri.uri.toString(), 'https://contoh/muxed');
      expect(uri.headers?['User-Agent'], ResolvingAudioSource.playerUserAgent);
    });

    // Ronde 8099: sama seperti di atas — literal 1 dulu anak muxed,
    // kini anak adaptif URI; konstanta rungMuxedUri yang dimaksud.
    test('anak muxed ketat tanpa muxed → StateError; longgar → proxy', () async {
      final l = ladder(muxed: (t) async => null);
      await expectLater(
          l.childFor(track, LoadLadder.rungMuxedUri, strict: true), throwsStateError);
      expect(await l.childFor(track, LoadLadder.rungMuxedUri), isA<ResolvingAudioSource>());
    });

    test('anak muxed longgar: resolusi menggantung dibatasi lalu proxy', () async {
      final pending = Completer<StreamInfo?>();
      final l = ladder(muxed: (t) => pending.future);
      final src = await l.childFor(track, LoadLadder.rungMuxedUri);
      expect(src, isA<ResolvingAudioSource>());
      pending.complete(info('https://contoh/terlambat'));
    });

    test('anak proxy adaptif: selalu proxy', () async {
      // Ronde 8099: rungProxy diganti rungAdaptiveProxy (anak sama,
      // kini anak pertama).
      expect(await ladder().childFor(track, LoadLadder.rungAdaptiveProxy),
          isA<ResolvingAudioSource>());
    });

    test('trek lokal melewati tangga di semua anak', () async {
      const local = Track(
          key: TrackKey('local', '7'),
          title: 'Lokal',
          artistNames: 'B',
          playableRef: 'content://media/external/audio/media/7');
      final l = ladder(isLocal: (t) => t.providerId == 'local');
      for (final rung in [0, 1, 2]) {
        final src = await l.childFor(local, rung, strict: true);
        expect(src, isA<UriAudioSource>());
        expect((src as UriAudioSource).uri.scheme, 'content');
      }
    });
  });
}
