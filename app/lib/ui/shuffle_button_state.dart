import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../core/tokens.dart';
import '../player/audio_handler.dart';
import '../player/queue_engine.dart' as qe;

/// Tampilan dan sasaran ketuk tombol Player mengikuti tiga mode mesin:
/// mati, Jujur, dan Cerdas.
enum ShuffleButtonLook { off, pure, smart }

enum ShuffleTapTarget { pure, smart, off }

/// Mode engine → wujud tombol: mati = redup; murni = aktif biasa
/// (putih tinta + titik); cerdas = aktif + lencana berlian putih
/// tinta di sudut ikon. (DS v5.0: keadaan aktif = sinyal putih tinta.)
ShuffleButtonLook shuffleButtonLook(qe.ShuffleMode mode) => switch (mode) {
      qe.ShuffleMode.off => ShuffleButtonLook.off,
      qe.ShuffleMode.pure => ShuffleButtonLook.pure,
      qe.ShuffleMode.smart => ShuffleButtonLook.smart,
    };

/// Sasaran ketuk tombol acak Player berputar mati → murni → cerdas → mati.
ShuffleTapTarget shuffleTapTarget(qe.ShuffleMode mode) => switch (mode) {
      qe.ShuffleMode.off => ShuffleTapTarget.pure,
      qe.ShuffleMode.pure => ShuffleTapTarget.smart,
      qe.ShuffleMode.smart => ShuffleTapTarget.off,
    };

/// Mengirim sasaran ketuk Player melalui jalur handler yang sudah ada.
Future<void> dispatchShuffleTap(
  qe.ShuffleMode mode,
  ClaiAudioHandler handler,
) =>
    switch (shuffleTapTarget(mode)) {
      ShuffleTapTarget.pure => handler.setShuffleMode(
          AudioServiceShuffleMode.all,
        ),
      ShuffleTapTarget.smart => handler.setSmartShuffle(true),
      ShuffleTapTarget.off => handler.setShuffleMode(
          AudioServiceShuffleMode.none,
        ),
    };

class ShuffleSmartBadge extends StatelessWidget {
  const ShuffleSmartBadge({super.key});

  @override
  Widget build(BuildContext context) => Transform.rotate(
        angle: math.pi / 4,
        child: Container(width: 7, height: 7, color: ClaiColors.signal),
      );
}
