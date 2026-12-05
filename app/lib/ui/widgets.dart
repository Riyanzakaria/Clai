import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import '../app.dart';
import '../core/artwork.dart';
import '../core/clai_icons.dart';
import '../core/display_text.dart';
import '../core/spring.dart';
import '../core/tokens.dart';
import 'glass.dart';
import 'haptics.dart';
import '../domain/models.dart';
import '../services/observability.dart';
import '../services/track_metadata_healer.dart';
import '../services/waveform.dart';
import '../l10n/l10n.dart';
import 'content_screen.dart';
import 'radio_screen.dart';
import 'silence_teach_sheet.dart';

/// Dekorasi kartu baku DS: permukaan + garis tepi 1px samar + radius seragam.
BoxDecoration claiCardDecoration({
  Color color = ClaiColors.surface2,
  double radius = ClaiRadius.card,
}) => BoxDecoration(
  color: color,
  borderRadius: BorderRadius.circular(radius),
  border: Border.all(color: ClaiColors.divider, width: 1),
);

/// Pegangan (handle) sheet baku — SATU bentuk untuk semua lembar bawah (v4.4).
/// Halaman gulir FINITE — pola baku untuk halaman yang anak-anaknya
/// berhingga dan tingginya sangat bervariasi (kartu grup Pengaturan,
/// rak Beranda, panel EQ, kepala halaman konten, dst.).
///
/// Ronde 8052 (glitch gulir halus): `ListView(children:)` membangun
/// anak secara malas dan MEMBUANG anak di luar jendela cache; luas
/// gulir maksimumnya lalu hanya PERKIRAAN dari rata-rata anak yang
/// sedang terbangun (terukur di hub Pengaturan: perkiraan awal 6311 dp
/// runtuh ke 1807–2021 dp dan BERKEDIP di antara dua nilai saat
/// menyeret). Setiap perkiraan ulang menyuntikkan koreksi offset yang
/// MELAWAN seretan pengguna — isi maju lalu terpental kembali
/// berulang-ulang, paling parah pada seretan lambat di zona dalam.
/// Dengan seluruh anak dibangun eager di dalam Column, luas gulir
/// dihitung dari geometri nyata dan KONSTAN sejak bingkai pertama:
/// tidak ada perkiraan, tidak ada pembuangan, tidak ada koreksi.
///
/// Pakai HANYA untuk halaman finite (anak belasan, bukan daftar baris
/// tak berhingga). Daftar baris panjang yang seragam tetap memakai
/// builder/separated seperti biasa — rata-rata tingginya eksak.
class FiniteScrollPage extends StatelessWidget {
  final List<Widget> children;
  final EdgeInsetsGeometry? padding;
  final ScrollController? controller;
  final ScrollPhysics? physics;

  const FiniteScrollPage({
    super.key,
    required this.children,
    this.padding,
    this.controller,
    this.physics,
  });

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      controller: controller,
      padding: padding,
      physics: physics,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class SheetHandle extends StatelessWidget {
  const SheetHandle({super.key});
  @override
  Widget build(BuildContext context) => Center(
    child: Container(
      width: 36,
      height: 4,
      decoration: BoxDecoration(
        color: ClaiColors.surface3,
        borderRadius: BorderRadius.circular(2),
      ),
    ),
  );
}

/// Tekan ber-spring (DS Bab 5): skala menyusut saat disentuh lalu kembali dengan
/// overshoot halus memakai ClaiSprings.press. Hanya transform — tanpa mengubah
/// perilaku ketuk anak di dalamnya (mendengar pointer, bukan merebut gesture).
class PressableScale extends StatefulWidget {
  final Widget child;
  final double pressedScale;
  const PressableScale({
    super.key,
    required this.child,
    // v4.0 (DS §6.2): skala tekan berevolusi 0,96 → 0,95.
    this.pressedScale = 0.95,
  });
  @override
  State<PressableScale> createState() => _PressableScaleState();
}

class _PressableScaleState extends State<PressableScale>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController.unbounded(
    vsync: this,
    value: 1,
  );
  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _to(double target) {
    // D-05: gerak-reduksi sistem — tanpa spring; nilai ditetapkan langsung.
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _c.value = target;
      return;
    }
    _c.animateWith(
      SpringSimulation(ClaiSprings.press, _c.value, target, _c.velocity),
    );
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _to(widget.pressedScale),
    onPointerUp: (_) => _to(1),
    onPointerCancel: (_) => _to(1),
    child: AnimatedBuilder(
      animation: _c,
      builder: (_, child) => Transform.scale(scale: _c.value, child: child),
      child: widget.child,
    ),
  );
}

/// Gambar sampul jaringan DENGAN satu cadangan (Ronde 8057, FIX B).
///
/// Merender [primaryUrl]; bila muatnya GAGAL dan [fallbackUrl] ada,
/// bertukar SEKALI ke varian cadangan itu (ValueKey baru per URL,
/// [fallbackCacheWidth] untuk decode-nya) dan hanya bila cadangan itu
/// juga gagal placeholder yang tampil. Tanpa [fallbackUrl] perilakunya
/// persis `Image.network` lama: error → placeholder langsung.
/// Keadaan bertukar direset bersih bila pemanggil menyerahkan
/// [primaryUrl] (atau [fallbackUrl]) yang berbeda — ganti lagu tidak
/// pernah mewarisi keadaan cadangan lagu sebelumnya. Pada jalur sukses
/// perilaku identik widget lama: [placeholder] selama memuat
/// (loadingBuilder), gambar sesudahnya.
/// S3 (Ronde 8092): catat kegagalan sampul ke Log insiden — host + ember +
/// konteks saja, TANPA URL penuh. Gerbangnya registri: [markFailed] hanya
/// mengembalikan `true` sekali per URL per sesi, jadi tepat satu entri
/// `sampul-gagal` per URL per sesi. Pemanggilan fungsi ini sendiri selalu
/// menandai URL sebagai gagal di registri (itu yang membuat evict S1/S2
/// bisa menemukannya), berapa pun seringnya ia dipanggil.
void _logArtworkFailure(String url, int bucket, String contextLabel) {
  if (!FailedArtworkRegistry.instance.markFailed(url)) return;
  final host = Uri.tryParse(url)?.host ?? '-';
  final label = contextLabel.length > 24
      ? contextLabel.substring(0, 24)
      : contextLabel;
  Observability.instance.log(
      'sampul-gagal', 'host=$host ember=$bucket konteks=$label');
}

class FallbackArtworkImage extends StatefulWidget {
  final String primaryUrl;
  final String? fallbackUrl;
  final double width;
  final double height;
  final int cacheWidth;
  final int? fallbackCacheWidth;
  final Widget placeholder;

  /// Placeholder KEADAAN ERROR (Ronde 8092, S2/S4): tampil HANYA bila
  /// primer dan cadangan sama-sama gagal — dibedakan dari [placeholder]
  /// keadaan memuat. Null → keadaan error memakai [placeholder] seperti
  /// perilaku lama.
  final Widget? errorPlaceholder;

  const FallbackArtworkImage({
    super.key,
    required this.primaryUrl,
    this.fallbackUrl,
    required this.width,
    required this.height,
    required this.cacheWidth,
    this.fallbackCacheWidth,
    required this.placeholder,
    this.errorPlaceholder,
  });

  @override
  State<FallbackArtworkImage> createState() => _FallbackArtworkImageState();
}

class _FallbackArtworkImageState extends State<FallbackArtworkImage> {
  bool _usingFallback = false;
  bool _fallbackScheduled = false;

  /// Keadaan error AKHIR (primer gagal tanpa cadangan, atau cadangan
  /// ikut gagal) — mengaktifkan placeholder error + ketuk-coba-lagi.
  bool _finalFailed = false;
  bool _finalScheduled = false;

  /// Penambah kunci Image: naik setiap reset lewat registri (S4), supaya
  /// elemen gambar benar-benar lahir baru dan permintaan terbit lagi.
  int _generation = 0;

  bool get _hasFallback =>
      widget.fallbackUrl != null &&
      widget.fallbackUrl!.isNotEmpty &&
      widget.fallbackUrl != widget.primaryUrl;

  @override
  void initState() {
    super.initState();
    FailedArtworkRegistry.instance.addListener(_onRegistryChanged);
  }

  @override
  void dispose() {
    FailedArtworkRegistry.instance.removeListener(_onRegistryChanged);
    super.dispose();
  }

  /// S4: evict lewat registri (refresh S1 / ketuk S2) mereset kait
  /// satu-arah ini — BUKAN hanya ganti URL seperti perilaku lama. Reset
  /// hanya bila widget sedang terdegradasi (cadangan/error akhir) dan
  /// URL-nya sudah tidak tercatat gagal di registri.
  void _onRegistryChanged() {
    if (!(_usingFallback || _fallbackScheduled || _finalFailed)) return;
    final registry = FailedArtworkRegistry.instance;
    if (registry.isFailed(widget.primaryUrl)) return;
    final fb = widget.fallbackUrl;
    if (fb != null && registry.isFailed(fb)) return;
    setState(() {
      _usingFallback = false;
      _fallbackScheduled = false;
      _finalFailed = false;
      _finalScheduled = false;
      _generation++;
    });
  }

  @override
  void didUpdateWidget(FallbackArtworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.primaryUrl != widget.primaryUrl ||
        oldWidget.fallbackUrl != widget.fallbackUrl) {
      _usingFallback = false;
      _fallbackScheduled = false;
      _finalFailed = false;
      _finalScheduled = false;
      _generation++;
    }
  }

  /// Jadwalkan pertukaran ke cadangan SESUDAH bingkai ini — errorBuilder
  /// berjalan di fase bangun, setState langsung di sana tidak sah.
  void _scheduleFallback() {
    if (_usingFallback || _fallbackScheduled || !_hasFallback) return;
    _fallbackScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _usingFallback) return;
      setState(() => _usingFallback = true);
    });
  }

  /// Kegagalan AKHIR: catat lewat gerbang registri yang sama dengan
  /// CoverArt (S3, konteks 'fallback', kunci = URL primer) dan jadwalkan
  /// flag error akhir sesudah bingkai ini.
  void _scheduleFinalFailure() {
    _logArtworkFailure(widget.primaryUrl, widget.cacheWidth, 'fallback');
    if (_finalFailed || _finalScheduled) return;
    _finalScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _finalScheduled = false;
      if (!mounted || _finalFailed) return;
      setState(() => _finalFailed = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final useFallback = _usingFallback && _hasFallback;
    final url = useFallback ? widget.fallbackUrl! : widget.primaryUrl;
    final image = Image.network(
      url,
      key: ValueKey('$url#$_generation'),
      width: widget.width,
      height: widget.height,
      fit: BoxFit.cover,
      cacheWidth: useFallback
          ? (widget.fallbackCacheWidth ?? widget.cacheWidth)
          : widget.cacheWidth,
      errorBuilder: (_, __, ___) {
        if (!useFallback && _hasFallback) {
          _scheduleFallback();
          return widget.placeholder;
        }
        _scheduleFinalFailure();
        return widget.errorPlaceholder ?? widget.placeholder;
      },
      loadingBuilder: (c, child, prog) =>
          prog == null ? child : widget.placeholder,
    );
    // S4/S2: saat error akhir, ketuk pada ubin = coba lagi (evict URL
    // primer lewat registri; notifikasinya mereset state ini juga).
    // Pembungkus SELALU terpasang (onTap hanya aktif saat error akhir)
    // supaya pohon elemen tidak berubah bentuk saat flag error naik —
    // perubahan bentuk akan melahirkan ulang elemen Image dan memicu
    // muatan ganda.
    return GestureDetector(
      behavior:
          _finalFailed ? HitTestBehavior.opaque : HitTestBehavior.deferToChild,
      onTap: _finalFailed
          ? () => FailedArtworkRegistry.instance.evictOne(widget.primaryUrl)
          : null,
      child: image,
    );
  }
}

/// Sampul: gambar jaringan bila ada; placeholder berpola (inisial di atas surface-2) bila tidak (DS Bab 4).
/// v4.4: URL ditulis ulang sadar ukuran tampil (core/artwork.dart) — permukaan
/// besar meminta varian besar, baris daftar tetap varian kecil.
class CoverArt extends StatefulWidget {
  final String? url;
  final double size;
  final String label;
  final double radius;
  const CoverArt({
    super.key,
    this.url,
    required this.size,
    required this.label,
    this.radius = ClaiRadius.cover,
  });

  @override
  State<CoverArt> createState() => _CoverArtState();
}

class _CoverArtState extends State<CoverArt> {
  /// Keadaan error widget INI (S2): membedakan placeholder error dari
  /// placeholder memuat dan mengaktifkan ketuk-untuk-coba-lagi.
  bool _failed = false;
  bool _errorScheduled = false;

  /// Penambah kunci Image: naik setiap reset (evict registri / ganti
  /// URL), supaya permintaan gambar benar-benar terbit lagi (S1).
  int _generation = 0;

  /// URL final terakhir yang dibangun — jembatan bagi pendengar
  /// registri, yang notifikasinya tidak membawa URL.
  String? _lastSizedUrl;

  @override
  void initState() {
    super.initState();
    FailedArtworkRegistry.instance.addListener(_onRegistryChanged);
  }

  @override
  void dispose() {
    FailedArtworkRegistry.instance.removeListener(_onRegistryChanged);
    super.dispose();
  }

  /// S1: URL widget ini baru saja di-evict (refresh Beranda atau ketuk
  /// coba-lagi) → reset keadaan error dan bangun Image generasi baru.
  void _onRegistryChanged() {
    if (!_failed) return;
    final url = _lastSizedUrl;
    if (url == null) return;
    if (FailedArtworkRegistry.instance.isFailed(url)) return;
    setState(() {
      _failed = false;
      _generation++;
    });
  }

  @override
  void didUpdateWidget(CoverArt oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _failed = false;
      _errorScheduled = false;
      _generation++;
    }
  }

  /// Transisi ke error (dipanggil dari errorBuilder, yaitu fase bangun):
  /// catat kegagalan lewat gerbang registri (S3) dan jadwalkan flag
  /// error SESUDAH bingkai — setState langsung di dalam builder tidak
  /// sah. Placeholder error sendiri langsung dikembalikan errorBuilder,
  /// jadi perbedaan visualnya tidak menunggu flag ini.
  void _handleError(String sizedUrl, int bucket) {
    _logArtworkFailure(sizedUrl, bucket, widget.label);
    if (_failed || _errorScheduled) return;
    _errorScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _errorScheduled = false;
      if (!mounted || _failed) return;
      setState(() => _failed = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    final label = widget.label;
    final radius = widget.radius;
    final url = widget.url;
    // D-35 (DS 6.13): placeholder tanpa label memakai glif nada GAMBAR SENDIRI
    // (ClaiIcons.musicNote), bukan karakter teks '♪' — set ikon aplikasi
    // tidak boleh bocor glyph Unicode.
    final placeholder = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: ClaiColors.surface2,
        borderRadius: BorderRadius.circular(radius),
      ),
      alignment: Alignment.center,
      child: label.isEmpty
          ? ClaiIcon(
              ClaiIcons.musicNote,
              size: math.min(size * 0.44, 72),
              color: ClaiColors.inkFaint,
            )
          : Text(
              label.characters.first.toUpperCase(),
              style: TextStyle(
                fontSize: math.min(size * 0.36, 72),
                fontWeight: FontWeight.w700,
                color: ClaiColors.inkFaint,
              ),
            ),
    );
    // S2: placeholder ERROR — berbeda dari placeholder memuat di atas:
    // ikon awan-silang yang sama dengan layar galat konten (ErrorState:
    // ClaiIcons.cloudOff) di atas surface2, warna tinta redup DS, TANPA
    // teks penjelasan (DS §13.2). Ikon saja.
    final errorPlaceholder = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: ClaiColors.surface2,
        borderRadius: BorderRadius.circular(radius),
      ),
      alignment: Alignment.center,
      child: ClaiIcon(
        ClaiIcons.cloudOff,
        size: math.min(size * 0.44, 72),
        color: ClaiColors.inkFaint,
      ),
    );
    if (url == null || url.isEmpty) return placeholder;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final bucket = artworkBucketFor(size, dpr);
    final sizedUrl = artworkUrlForSize(url, bucket) ?? url;
    // v4.4.1 (performa): decode DIBATASI seukuran tampil. Sumber persegi
    // (sampul album googleusercontent) di-decode tepat sebesar piksel tampil
    // (ceil(size × dpr), tidak melebihi ember URL) — daftar panjang tidak lagi
    // membayar decode 200px untuk baris 48dp. Sumber lebar (thumbnail video
    // ytimg) tetap memakai ember penuh: krop perseginya butuh lebar ekstra
    // sumber agar ketajaman tidak turun dari v4.4.
    final decodeWidth = sizedUrl.contains('ytimg.com')
        ? bucket
        : math.min(bucket, math.max((size * dpr).ceil(), 1));
    // Ronde 8057 (FIX B): cadangan varian 544 HANYA untuk pemakaian
    // besar (ember > 544 — permukaan Player). Permukaan kecil
    // (ember ≤ 544) mempertahankan perilaku lama persis: Image.network
    // langsung, placeholder pada error, tanpa pertukaran. Decode
    // cadangan mengikuti disiplin yang sama pada ember 544.
    final fallbackUrl = bucket > 544 ? artworkFallbackUrl(sizedUrl) : null;
    final fallbackDecodeWidth = fallbackUrl == null
        ? decodeWidth
        : fallbackUrl.contains('ytimg.com')
        ? 544
        : math.min(544, math.max((size * dpr).ceil(), 1));
    _lastSizedUrl = sizedUrl;
    final Widget tile = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      // Kunci per-URL final (v4.3): ganti lagu = ganti elemen gambar secara tegas,
      // tidak ada peluang elemen lama tertahan menampilkan sampul trek sebelumnya.
      // Ronde 8092: kunci membawa generasi — reset lewat registri (S1)
      // menaikkan generasi sehingga elemen gambar lahir baru dan
      // permintaan benar-benar terbit lagi pada URL yang sama.
      child: fallbackUrl == null
          ? Image.network(
              sizedUrl,
              key: ValueKey('$sizedUrl#$_generation'),
              width: size,
              height: size,
              fit: BoxFit.cover,
              cacheWidth: decodeWidth,
              errorBuilder: (_, __, ___) {
                _handleError(sizedUrl, bucket);
                return errorPlaceholder;
              },
              loadingBuilder: (c, child, prog) =>
                  prog == null ? child : placeholder,
            )
          : FallbackArtworkImage(
              primaryUrl: sizedUrl,
              fallbackUrl: fallbackUrl,
              width: size,
              height: size,
              cacheWidth: decodeWidth,
              fallbackCacheWidth: fallbackDecodeWidth,
              placeholder: placeholder,
              errorPlaceholder: errorPlaceholder,
            ),
    );
    // S2: seluruh ubin dalam keadaan error bisa diketuk untuk mencoba
    // lagi. GestureDetector opaque HANYA pada keadaan error —
    // konsekuensinya, saat error ketuk ditelan coba-lagi dan tidak
    // menembus ke pemanggil; saat tidak error onTap mati dan perilaku
    // ketuk pemanggil utuh seperti sebelumnya. Pembungkus SELALU
    // terpasang supaya pohon elemen tidak berubah bentuk saat flag
    // error naik (perubahan bentuk melahirkan ulang elemen Image dan
    // memicu muatan ganda).
    return GestureDetector(
      behavior: _failed ? HitTestBehavior.opaque : HitTestBehavior.deferToChild,
      onTap: _failed
          ? () => FailedArtworkRegistry.instance.evictOne(sizedUrl)
          : null,
      child: tile,
    );
  }
}

/// Sampul LEBAR PENUH persegi (PRD 5.5 "sampul besar", koreksi pemilik v4.3):
/// memenuhi lebar konten (tepi sejajar margin layar), aspek 1:1, sudut membulat.
/// Dipakai Player — sebelumnya sampul hanya kotak 176dp mepet kiri.
/// Ronde 8057 (FIX B): mendelegasikan ke [CoverArt] selebar konten, jadi
/// cadangan 544 ikut berlaku di sini lewat jalur CoverArt yang sama —
/// lebar penuh hampir selalu berember 1080 (> 544).
class CoverArtWide extends StatelessWidget {
  final String? url;
  final String label;
  final double radius;
  const CoverArtWide({
    super.key,
    this.url,
    required this.label,
    this.radius = 16,
  });
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) =>
        CoverArt(url: url, size: c.maxWidth, label: label, radius: radius),
  );
}

/// Rangka lembar bawah anti-luap (v4.3): tinggi dibatasi 85% layar dan isi bisa
/// digulir. Bukti perangkat v4.2: menu konteks trek menampilkan pita debug
/// "BOTTOM OVERFLOWED BY 3.6 PIXELS" — kolom tetap (pegangan + kepala + sederet
/// aksi) melebihi layar pendek/skala font besar. Semua sheet memakai rangka ini.
class ClaiSheetScaffold extends StatelessWidget {
  final List<Widget> children;
  const ClaiSheetScaffold({super.key, required this.children});
  @override
  Widget build(BuildContext context) {
    final maxH = MediaQuery.sizeOf(context).height * 0.85;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: children),
        ),
      ),
    );
  }
}

/// Ekualiser 3 batang (DS 6.1) — animasi sederhana, berhenti saat tidak diputar.
class EqualizerBars extends StatefulWidget {
  final bool animating;
  const EqualizerBars({super.key, required this.animating});
  @override
  State<EqualizerBars> createState() => _EqualizerBarsState();
}

class _EqualizerBarsState extends State<EqualizerBars>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    // 8053 B(ii): controller hanya berlari saat batang sungguh
    // beranimasi. Cabang statis (animating=false) menggambar baris diam
    // yang tidak membaca _c sama sekali, jadi menghentikan controller
    // tidak mengubah satu piksel pun — sebelumnya ticker berputar
    // selamanya di balik baris diam itu.
    if (widget.animating) _c.repeat();
  }

  @override
  void didUpdateWidget(EqualizerBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animating != oldWidget.animating) {
      if (widget.animating) {
        _c.repeat();
      } else {
        _c.stop();
      }
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.animating) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final h in [6.0, 10.0, 4.0])
            Container(
              width: 3,
              height: h,
              margin: const EdgeInsets.only(right: 2),
              color: ClaiColors.accent,
            ),
        ],
      );
    }
    return AnimatedBuilder(
      animation: _c,
      builder: (_, __) {
        final v = _c.value;
        final hs = [
          6 + 6 * (v < .5 ? v * 2 : (1 - v) * 2),
          12 - 6 * v,
          4 + 8 * ((v + .33) % 1),
        ];
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (final h in hs)
              Container(
                width: 3,
                height: h,
                margin: const EdgeInsets.only(right: 2),
                color: ClaiColors.accent,
              ),
          ],
        );
      },
    );
  }
}

/// Baris Lagu baku (DS 6.1) — dipakai semua daftar di semua layar.
class SongRow extends ConsumerWidget {
  final Track track;
  final VoidCallback? onTap;
  final bool showMenu;
  final Widget? trailing;
  final int? number;

  /// Tekan-lama pada baris (Ronde Tambahan 2015: masuk mode pilih-banyak
  /// antrean). Null = perilaku lama (tanpa tekan-lama).
  final VoidCallback? onLongPress;

  /// Aksi tombol ⋮ khusus pemanggil (Ronde Tambahan 2015: item antrean
  /// membuka lembar konteks dengan konteks seksinya). Null = lembar
  /// konteks baku atas trek ini.
  final VoidCallback? onMenuPressed;

  /// Keadaan seleksi mode pilih-banyak: null = bukan mode seleksi;
  /// true/false = terpilih/tidak (lingkaran penanda digambar di kiri
  /// sampul, baris terpilih disorot).
  final bool? selected;

  /// v4.0: baris "sedang diputar" di dalam kartu kaca (Antrean) — latar
  /// surface-2 padat diganti transparan agar kaca pembungkusnya tampil.
  final bool glassCurrent;

  /// Nomor tampil DUA DIGIT ("01", "02", …) — bahasa Antrian Redesign
  /// 8051 (DS 6.10 amendemen 4.10). Pemanggil lain (Album, rak Beranda)
  /// membiarkan false: nomor polos seperti sebelumnya.
  final bool twoDigitNumber;

  /// Baris diredupkan (judul ink-secondary, artis ink-faint) — bahasa
  /// baris saran mesin Putar Otomatis di Antrian: saran tidak boleh
  /// tampil sekuat antrean yang disusun pemakai sendiri.
  final bool dimmed;

  const SongRow({
    super.key,
    required this.track,
    this.onTap,
    this.showMenu = true,
    this.trailing,
    this.number,
    this.onLongPress,
    this.onMenuPressed,
    this.selected,
    this.glassCurrent = false,
    this.twoDigitNumber = false,
    this.dimmed = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handler = ref.watch(audioHandlerProvider);
    return StreamBuilder<MediaItem?>(
      stream: handler.mediaItem.stream,
      initialData: handler.mediaItem.valueOrNull,
      builder: (context, snap) {
        final currentId = snap.data?.id;
        final isCurrent = currentId == '${track.providerId}|${track.id}';
        return StreamBuilder<dynamic>(
          stream: handler.playbackState.stream,
          initialData: handler.playbackState.valueOrNull,
          builder: (context, ps) {
            final playing = (ps.data?.playing ?? false) && isCurrent;
            // v4.4.1: RepaintBoundary per baris — animasi inset keyboard &
            // guliran tidak menggambar ulang isi baris yang tidak berubah.
            return RepaintBoundary(
              child: InkWell(
                onTap: onTap,
                onLongPress: onLongPress,
                splashColor: ClaiColors.signal.withValues(alpha: 0.07),
                highlightColor: ClaiColors.surface2.withValues(alpha: 0.55),
                child: Container(
                  color: selected == true
                      ? ClaiColors.signal.withValues(alpha: 0.10)
                      : isCurrent
                      ? (glassCurrent
                            ? Colors.transparent
                            : ClaiColors.surface2)
                      : null,
                  padding: const EdgeInsets.symmetric(
                    horizontal: ClaiSpace.screenMargin,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      if (selected != null) ...[
                        Container(
                          width: 24,
                          height: 24,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: selected!
                                ? ClaiColors.signal
                                : Colors.transparent,
                            border: Border.all(
                              color: selected!
                                  ? ClaiColors.signal
                                  : ClaiColors.inkFaint,
                              width: 1.6,
                            ),
                          ),
                          child: selected!
                              ? ClaiIcon(
                                  ClaiIcons.check,
                                  size: 15,
                                  color: ClaiColors.onSignal,
                                )
                              : null,
                        ),
                        const SizedBox(width: 10),
                      ],
                      if (number != null)
                        SizedBox(
                          width: 26,
                          child: Text(
                            rowNumberLabel(number!, twoDigit: twoDigitNumber),
                            style: const TextStyle(
                              color: ClaiColors.inkFaint,
                              fontSize: 13,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      Stack(
                        children: [
                          CoverArt(
                            url: track.artworkUrl,
                            size: 48,
                            label: track.title,
                          ),
                          if (isCurrent)
                            Positioned(
                              right: 3,
                              bottom: 3,
                              child: EqualizerBars(animating: playing),
                            ),
                        ],
                      ),
                      const SizedBox(width: ClaiSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Ronde Poles Beranda butir 3: judul–artis TAMPIL dibersihkan
                            // (awalan kurung unggahan & metadata "views/ago" dibuang dari
                            // lapisan tampil saja — data asli tak diubah).
                            Text(
                              cleanDisplayTitle(track.title),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                                color: isCurrent
                                    ? ClaiColors.signal
                                    : dimmed
                                    ? ClaiColors.inkSecondary
                                    : ClaiColors.ink,
                              ),
                            ),
                            Text(
                              cleanDisplayArtist(track.artistNames),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: dimmed && !isCurrent
                                    ? ClaiColors.inkFaint
                                    : ClaiColors.inkSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      // Durasi belum termuat: kolom disembunyikan — tanda "–" lama
                      // terbaca sebagai kerusakan (Poles Beranda butir 3).
                      if (track.duration != null)
                        Text(
                          formatDuration(track.duration!),
                          style: const TextStyle(
                            fontSize: 12,
                            color: ClaiColors.inkSecondary,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      if (trailing != null) trailing!,
                      if (showMenu)
                        // D-01: tombol berikon wajib bernama untuk TalkBack.
                        IconButton(
                          icon: ClaiIcon(
                            ClaiIcons.moreVert,
                            color: ClaiColors.inkSecondary,
                          ),
                          tooltip: context.l10n.a11yTrackOptions,
                          onPressed:
                              onMenuPressed ??
                              () => showTrackContextSheet(context, ref, track),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Label nomor baris daftar: polos ("7"), atau DUA DIGIT ("07") bila
/// [twoDigit] — bahasa penomoran Antrian Redesign 8051. Angka ≥ 100
/// tampil apa adanya (antrean pemilik bisa ratusan trek).
String rowNumberLabel(int number, {bool twoDigit = false}) =>
    twoDigit ? '$number'.padLeft(2, '0') : '$number';

String formatDuration(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// Dropdown penutup baris yang lebarnya TERBATAS (Ronde Poles Beranda,
/// cacat C): DropdownButton polos pada `trailing` ListTile mengukur
/// dirinya dari item TERPANJANGNYA (label kualitas berangka kbps dsb.) —
/// pada layar sempit judul baris teremas sampai ±1 huruf per baris dan
/// nilainya melayang bertumpuk (bukti perangkat pemilik, Pengaturan →
/// Pemutaran). Di sini lebar tombol dibatasi dan tombol diperluas ke
/// batas itu, sehingga judul selalu menyisakan ruang wajar. Semua baris
/// pengaturan berpola nilai-pilihan WAJIB memakai ini.
///
/// Ronde 8088: menu TIDAK lagi memakai DropdownButton. Menu bawaan
/// DropdownButton adalah rute yang didorong ke Navigator TERDEKAT —
/// di dalam cangkang aplikasi itu navigator tab, yang di dalam Stack
/// cangkang terlukis DI BAWAH chrome melayang (mini player + navigasi
/// bawah): menu yang menjulur ke zona chrome tampak sebagian tetapi
/// ketuknya dicuri chrome (terbukti di bangku: item "Crossfade" pada
/// dropdown Mode transisi, Pengaturan → Pemutaran — ketuk di tengah
/// item membuka Player, bukan memilih). Menu di sini dibuka lewat
/// [showMenu] pada navigator AKAR — lapisan yang sama dengan lembar
/// dan dialog aplikasi (doktrin pemilik 2026-11-10, DS Bab 9) — jadi
/// selalu di atas chrome. Wajah tombol meniru DropdownButton persis:
/// tinggi 48, teks item terpilih + panah drop-down, tanpa garis bawah.
class BoundedDropdown<T> extends StatelessWidget {
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final double maxWidth;
  const BoundedDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.maxWidth = 176,
  });

  Widget? get _selectedChild {
    for (final item in items) {
      if (item.value == value) return item.child;
    }
    return null;
  }

  Future<void> _openMenu(BuildContext context) async {
    final button = context.findRenderObject()! as RenderBox;
    final overlay =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay!.context.findRenderObject()!
            as RenderBox;
    final topLeft = button.localToGlobal(Offset.zero, ancestor: overlay);
    final buttonRect = Rect.fromLTWH(
      topLeft.dx,
      topLeft.dy,
      button.size.width,
      button.size.height,
    );
    final chosen = await showMenu<T>(
      context: context,
      useRootNavigator: true,
      position: RelativeRect.fromRect(
        buttonRect,
        Offset.zero & overlay.size,
      ),
      color: ClaiColors.surface2,
      items: [
        for (final item in items)
          PopupMenuItem<T>(
            value: item.value,
            enabled: item.enabled,
            onTap: item.onTap,
            // Lebar menu mengikuti lebar tombol, seperti menu
            // DropdownButton lama (menu selebar tombolnya).
            child: SizedBox(width: buttonRect.width - 24, child: item.child),
          ),
      ],
    );
    if (chosen != null) onChanged?.call(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = onChanged != null;
    final baseStyle = theme.textTheme.titleMedium ?? const TextStyle();
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: InkWell(
        onTap: enabled ? () => _openMenu(context) : null,
        child: DefaultTextStyle(
          style: enabled
              ? baseStyle
              : baseStyle.copyWith(color: theme.disabledColor),
          child: SizedBox(
            height: 48,
            child: Row(
              children: [
                Expanded(child: _selectedChild ?? const SizedBox.shrink()),
                Icon(
                  Icons.arrow_drop_down,
                  size: 24,
                  color: enabled ? ClaiColors.inkSecondary : theme.disabledColor,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Ubin dropdown BERTUMPUK — pola baku DS §6.14 (Ronde Perbaikan Audit
/// 8047). Pola lama (dropdown sebagai `trailing` ListTile) terbukti
/// meremas kolom judul/subjudul pada lebar 360 dp: judul patah di
/// tengah kata ("Langu/age"), subjudul 5–16 baris dalam kolom ±110 dp
/// (bukti audit: hub Bahasa, skema Menyetir, kualitas Putar). Di pola
/// ini judul + subjudul selebar ubin penuh, dan dropdown
/// [BoundedDropdown] tak terbatas menempati barisnya sendiri di
/// bawahnya. Semua baris pengaturan berpola nilai-pilihan memakai ini;
/// dropdown `trailing` hanya sah untuk nilai pendek pada baris tanpa
/// subjudul panjang — dan pola bertumpuk tetap pilihan baku.
class DropdownTile<T> extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? leading;
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;

  /// Ronde 8084: true bila ubin ini tinggal di dalam panel Pengaturan
  /// (`settingsPanel` / klon panelnya) yang SUDAH memberi bantalan
  /// horizontal 20 — bantalan horizontal internal baris dropdown lalu
  /// NOL, supaya baris dropdown tidak menjorok dobel (20 + 16 = 36)
  /// dan sejajar inset panel. Bawaan false = perilaku lama persis
  /// (bantalan 16) untuk pemakaian di luar panel (mis. kartu panggung
  /// EQ di layar EQ penuh). Bantalan vertikal tidak berubah di kedua
  /// mode.
  final bool flush;
  const DropdownTile({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    required this.value,
    required this.items,
    required this.onChanged,
    this.flush = false,
  });
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      ListTile(
        leading: leading,
        // Ronde 8089 (Bagian D): judul ubin dropdown = font tampilan
        // [kRowTitleSize]/700 SATU baris ellipsis (14 sejak Ronde 8090;
        // 17 pada 8089); subjudul keadaan 13 SATU baris.
        // BoundedDropdown di dalamnya tidak berubah (perilaku 8088).
        title: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: rowTitleStyle(),
        ),
        subtitle: subtitle == null
            ? null
            : Text(
                subtitle!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: ClaiColors.inkSecondary,
                  fontSize: 13,
                ),
              ),
      ),
      Padding(
        padding: flush
            ? const EdgeInsets.fromLTRB(0, 0, 0, 12)
            : const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: BoundedDropdown<T>(
          value: value,
          items: items,
          onChanged: onChanged,
          maxWidth: double.infinity,
        ),
      ),
    ],
  );
}

/// Rak sampul horizontal (Ronde Poles Beranda butir 4): kartu sampul 112
/// dengan judul–artis bersih di bawahnya; ketuk kartu memutar daftar rak
/// dari trek itu. Beranda lama menampilkan semua rak sebagai baris daftar
/// vertikal — layar pertama tidak memuat satu sampul pun selain kartu
/// Sedang Diputar.
class CoverRail extends StatelessWidget {
  final String title;
  final List<Track> tracks;
  final void Function(List<Track> tracks, int index) onPlay;
  const CoverRail({
    super.key,
    required this.title,
    required this.tracks,
    required this.onPlay,
  });

  @override
  Widget build(BuildContext context) {
    if (tracks.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionHeader(title),
        SizedBox(
          height: 152,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(
              horizontal: ClaiSpace.screenMargin,
            ),
            itemCount: tracks.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (context, i) {
              final t = tracks[i];
              final titleClean = cleanDisplayTitle(t.title);
              final artistClean = cleanDisplayArtist(t.artistNames);
              return SizedBox(
                width: 112,
                child: Semantics(
                  button: true,
                  label: artistClean.isEmpty
                      ? titleClean
                      : '$titleClean — $artistClean',
                  child: PressableScale(
                    child: GestureDetector(
                      onTap: () => onPlay(tracks, i),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          CoverArt(
                            url: t.artworkUrl,
                            size: 112,
                            label: t.title,
                            radius: 12,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            titleClean,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: ClaiColors.ink,
                            ),
                          ),
                          Text(
                            artistClean,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: ClaiColors.inkSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Penyaring merek untuk byline (aturan pemilik 2026-10-25: sumber
/// katalog tidak pernah dinamai di teks aplikasi). Nama kanal milik
/// platform itu sendiri ("YouTube Charts" dsb.) menjadi string kosong;
/// nama artis/pengguna nyata tidak disentuh. Ditemukan ronde Koreksi
/// Komposisi: byline kartu Charts menampilkan nama kanal platform.
String brandSafeByline(String raw) =>
    raw.toLowerCase().contains('youtube') ? '' : raw;

/// Varian strapline halaman konten ("A • B • C"): segmen yang menamai
/// platform dibuang, segmen jujur lain dipertahankan; kosong total →
/// null (pemanggil menyembunyikan barisnya / menyimpan tanpa subjudul).
String? brandSafeSubtitle(String? raw) {
  if (raw == null) return null;
  final kept = raw
      .split('•')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty && !s.toLowerCase().contains('youtube'))
      .toList();
  return kept.isEmpty ? null : kept.join(' • ');
}

/// Subjudul baris halaman Mood (audit 8047): byline mentah umpan Mood
/// ("Playlist • YouTube Music") dulu tampil apa adanya — menamai merek
/// sumber di UI, melanggar aturan merek. Kini melewati saringan yang
/// sama seperti permukaan lain; tak bersisa → label jenis barisnya.
String moodRowSubtitle(String rawByline, String kindLabel) =>
    brandSafeSubtitle(rawByline) ?? kindLabel;

/// Lembar Menu Konteks (DS 6.8) — urutan baku, sama di semua layar; varian antrean menambah aksi destruktif terakhir.
Future<void> showTrackContextSheet(
  BuildContext context,
  WidgetRef ref,
  Track track, {
  bool fromQueue = false,
  VoidCallback? onRemoveFromQueue,
  // Ronde Tambahan 2015 (Butir 3): untuk item yang SUDAH di antrean,
  // "Putar Berikutnya"/"Tambah ke Antrian" ditimpa pemanggil menjadi
  // semantik PINDAH (tanpa duplikat); null = semantik salin baku.
  VoidCallback? onPlayNextOverride,
  VoidCallback? onAddToQueueOverride,
}) async {
  final handler = ref.read(audioHandlerProvider);
  final lib = ref.read(libraryProvider);
  final liked = lib.isLiked(track.key);
  await showModalBottomSheet<void>(
    context: claiRootContext(context),
    // v4.0: lembar konteks = KACA bertinta lagu berjalan (U3) — latar
    // digambar GlassSurface di dalam; tema mati → fallback tonal
    // surface-2 persis seperti sebelumnya.
    backgroundColor: Colors.transparent,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(ClaiRadius.sheet),
      ),
    ),
    builder: (sheetCtx) {
      Widget act(
        ClaiIconData icon,
        String label,
        VoidCallback fn, {
        Color? color,
      }) => ListTile(
        leading: ClaiIcon(icon, color: color ?? ClaiColors.ink, size: 24),
        title: Text(
          label,
          style: TextStyle(color: color ?? ClaiColors.ink, fontSize: 17),
        ),
        minTileHeight: 52,
        onTap: () {
          Navigator.of(sheetCtx).pop();
          fn();
        },
      );
      // Kepala papan 07: sampul 56 radius 12 + judul display + sub
      // "artis · durasi" + HATI interaktif di kepala. Keadaan suka =
      // state lokal lembar (likedNow, disemai dari perpustakaan saat
      // lembar dibuka); hati kepala dan baris Simpan ke Koleksi
      // mengubahnya tanpa menutup lembar. Tanpa garis pemisah di bawah
      // kepala (papan 07).
      var likedNow = liked;
      return StatefulBuilder(
        builder: (innerCtx, setSheetState) {
          void toggleLikeNow() {
            ClaiHaptics.like();
            lib.toggleLike(track);
            setSheetState(() => likedNow = !likedNow);
          }

          return GlassSurface(
            radius: ClaiRadius.sheet,
            topOnly: true,
            darken: 0.55,
            child: ClaiSheetScaffold(
              children: [
                const SizedBox(height: 8),
                const SheetHandle(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 12, 12),
                  child: Row(
                    children: [
                      CoverArt(
                        url: track.artworkUrl,
                        size: 56,
                        label: track.title,
                        radius: 12,
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: displayStyle(
                                20,
                              ).copyWith(color: ClaiColors.ink),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              // Gabung hanya bagian yang ada: artis kosong
                              // di data sumber tidak boleh menyisakan
                              // "· durasi" menggantung (temuan bukti k4).
                              [
                                if (track.artistNames.trim().isNotEmpty)
                                  track.artistNames,
                                if (track.duration != null)
                                  formatDuration(track.duration!),
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: ClaiColors.inkSecondary,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: likedNow
                            ? context.l10n.ctxRemoveFromCollection
                            : context.l10n.ctxSaveToCollection,
                        onPressed: toggleLikeNow,
                        icon: ClaiIcon(
                          likedNow ? ClaiIcons.heartFill : ClaiIcons.heart,
                          color: likedNow
                              ? ClaiColors.liked
                              : ClaiColors.inkSecondary,
                          size: 26,
                        ),
                      ),
                    ],
                  ),
                ),
                act(
                  ClaiIcons.next,
                  context.l10n.ctxPlayNext,
                  onPlayNextOverride ??
                      () => handler.enqueue(track, next: true),
                ),
                act(
                  ClaiIcons.queue,
                  context.l10n.ctxAddToQueue,
                  onAddToQueueOverride ??
                      () => handler.enqueue(track, next: false),
                ),
                act(
                  ClaiIcons.radio,
                  context.l10n.ctxStartRadio,
                  () => openRadioPage(context, track),
                ),
                act(
                  likedNow ? ClaiIcons.heartFill : ClaiIcons.heart,
                  likedNow
                      ? context.l10n.ctxRemoveFromCollection
                      : context.l10n.ctxSaveToCollection,
                  toggleLikeNow,
                  // Audit 8047 (§6.8/Bab 2): warna liked HANYA saat keadaan
                  // tersukai aktif; baris netral (tinta baku) selain itu —
                  // dulu baris ini selalu merah muda meski belum disukai.
                  color: likedNow ? ClaiColors.liked : null,
                ),
                act(
                  ClaiIcons.playlistAdd,
                  context.l10n.ctxAddToPlaylist,
                  () => showAddToPlaylistSheet(context, ref, track),
                ),
                // Ronde C4: pintu ajaran Potong Hening — hanya untuk
                // trek yang sedang berjalan (permukaan Player; posisi
                // putar berjalan adalah bahan penanda dua langkahnya).
                if (handler.engine.current?.key == track.key)
                  act(
                    ClaiIcons.musicNote,
                    'Potong hening trek ini',
                    () => openSilenceTeachSheet(context, ref, track),
                  ),
                // Unduh (F2, DS 6.8): berkas lokal perangkat tidak perlu diunduh.
                if (track.providerId != 'local')
                  Builder(
                    builder: (_) {
                      final svc = ref.read(downloadServiceProvider);
                      final downloaded = svc.isDownloaded(track.key);
                      return act(
                        downloaded ? ClaiIcons.trash : ClaiIcons.download,
                        downloaded
                            ? context.l10n.ctxDeleteDownload
                            : context.l10n.commonDownload,
                        () {
                          if (downloaded) {
                            svc.deleteDownload(track.key);
                          } else {
                            // D-03: unduhan memakai kualitas EFEKTIF (hemat data
                            // memaksa Rendah juga untuk berkas offline).
                            svc.download(track, handler.effectiveQuality);
                          }
                        },
                      );
                    },
                  ),
                if (track.albumId != null)
                  act(
                    ClaiIcons.album,
                    context.l10n.ctxOpenAlbum,
                    () => openContent(
                      context,
                      ref,
                      'album',
                      track.albumId!,
                      track.albumTitle ?? 'Album',
                    ),
                  ),
                // Butir E (Poles Beranda): "Buka Artis" tampil kapan pun trek punya
                // NAMA artis — bukan hanya bila ID artis terbawa. Trek playlist
                // sering hanya membawa nama; ID diselesaikan lewat pencarian.
                if (canOpenArtist(track))
                  act(
                    ClaiIcons.person,
                    context.l10n.ctxOpenArtist,
                    () => openArtistFromTrack(context, ref, track),
                  ),
                act(
                  ClaiIcons.share,
                  context.l10n.ctxShare,
                  () => Share.share(claiTrackShareText(track, context.l10n)),
                ),
                if (fromQueue)
                  act(
                    ClaiIcons.close,
                    context.l10n.ctxRemoveFromQueue,
                    () => onRemoveFromQueue?.call(),
                    color: ClaiColors.error,
                  ),
                const SizedBox(height: 8),
              ],
            ),
          );
        },
      );
    },
  );
}

/// Kepala judul lembar pemilih playlist (papan 07: judul display di
/// atas daftar — bukan daftar telanjang tanpa kepala).
Widget _playlistSheetTitle(BuildContext context) => Padding(
  padding: const EdgeInsets.fromLTRB(20, 10, 20, 6),
  child: Align(
    alignment: Alignment.centerLeft,
    child: Text(
      context.l10n.ctxAddToPlaylist,
      style: displayStyle(20).copyWith(color: ClaiColors.ink),
    ),
  ),
);

/// Ubin seni baris playlist di lembar pemilih: mosaik mini dari sampul
/// trek playlist itu sendiri (data nyata PlaylistInfo.artworkUrls);
/// playlist kosong → ubin ikon antrean tonal.
Widget playlistArtTile(List<String?> urls, double size) {
  final arts = urls
      .whereType<String>()
      .where((u) => u.isNotEmpty)
      .take(4)
      .toList();
  if (arts.isEmpty) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: ClaiColors.surface3,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: ClaiIcon(
          ClaiIcons.queue,
          color: ClaiColors.inkSecondary,
          size: size * 0.45,
        ),
      ),
    );
  }
  if (arts.length == 1) {
    return CoverArt(url: arts.first, size: size, label: '', radius: 12);
  }
  return ClipRRect(
    borderRadius: BorderRadius.circular(12),
    child: SizedBox(
      width: size,
      height: size,
      child: GridView.count(
        crossAxisCount: 2,
        physics: const NeverScrollableScrollPhysics(),
        children: [
          for (final u in arts)
            CoverArt(url: u, size: size / 2, label: '', radius: 0),
        ],
      ),
    ),
  );
}

Future<void> showAddToPlaylistSheet(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  final lib = ref.read(libraryProvider);
  await showModalBottomSheet<void>(
    context: claiRootContext(context),
    backgroundColor: ClaiColors.surface2,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(ClaiRadius.sheet),
      ),
    ),
    builder: (ctx) => ClaiSheetScaffold(
      children: [
        const SizedBox(height: 8),
        const SheetHandle(),
        _playlistSheetTitle(context),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 2,
          ),
          leading: rowLeadIcon(ClaiIcons.add, size: 48, iconSize: 22),
          title: Text(
            context.l10n.ctxNewPlaylist,
            style: const TextStyle(color: ClaiColors.ink, fontSize: 16),
          ),
          onTap: () async {
            Navigator.of(ctx).pop();
            final name = await promptText(
              context,
              context.l10n.ctxPlaylistName,
            );
            if (name != null && name.trim().isNotEmpty) {
              // Temuan fungsi audit 8047: dulu playlist baru dibuat
              // lalu lembar dibuka lagi TANPA memasukkan trek yang
              // sedang ditambahkan — playlist lahir 0 lagu. Kini trek
              // ikut masuk ke playlist barunya lebih dulu.
              final id = await lib.createPlaylist(name.trim());
              await lib.addToPlaylist(id, track);
              if (context.mounted) showAddToPlaylistSheet(context, ref, track);
            }
          },
        ),
        for (final pl in lib.playlists)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 2,
            ),
            leading: playlistArtTile(pl.artworkUrls, 48),
            title: Text(pl.name, style: const TextStyle(color: ClaiColors.ink)),
            subtitle: Text(
              context.l10n.songCount(pl.count),
              style: const TextStyle(color: ClaiColors.inkSecondary),
            ),
            onTap: () async {
              Navigator.of(ctx).pop();
              final added = await lib.addToPlaylist(pl.id, track);
              if (!added && context.mounted) {
                final keep = await showDialog<bool>(
                  context: context,
                  builder: (d) => AlertDialog(
                    backgroundColor: ClaiColors.surface2,
                    title: Text(
                      context.l10n.ctxAlreadyInPlaylist,
                      style: const TextStyle(color: ClaiColors.ink),
                    ),
                    content: Text(
                      context.l10n.ctxAlreadyInPlaylistBody,
                      style: const TextStyle(color: ClaiColors.inkSecondary),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(d, false),
                        child: Text(context.l10n.ctxSkip),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(d, true),
                        child: Text(context.l10n.ctxAddAnyway),
                      ),
                    ],
                  ),
                );
                if (keep == true) {
                  await lib.addToPlaylist(pl.id, track, allowDuplicate: true);
                }
              }
            },
          ),
        const SizedBox(height: 8),
      ],
    ),
  );
}

/// Pemilih playlist MASSAL (Ronde Tambahan 2015): pola visual yang sama
/// dengan [showAddToPlaylistSheet] per-lagu, tetapi menambahkan SELURUH
/// [tracks] sekaligus. Duplikat dilewati tanpa dialog per-lagu; umpan
/// balik berupa satu pemberitahuan hitungan di akhir. "Playlist Baru"
/// membuat playlist lalu mengisinya dengan seluruh daftar. Mengembalikan
/// true bila ada trek yang masuk ke suatu playlist (pemanggil memakai
/// ini untuk keluar dari mode pilih-banyak); [onFeedback] menimpa kanal
/// SnackBar baku (layar Antrian memakai messenger lokalnya sendiri).
Future<bool> showAddTracksToPlaylistSheet(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks, {
  void Function(String message)? onFeedback,
}) async {
  final lib = ref.read(libraryProvider);
  final l = context.l10n;
  void feedback(String message) {
    if (onFeedback != null) {
      onFeedback(message);
    } else if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<bool> addAllTo(String playlistId) async {
    final added = await lib.addAllToPlaylist(playlistId, tracks);
    feedback(added > 0 ? l.bulkPlaylistAdded(added) : l.bulkPlaylistNone);
    return added > 0;
  }

  // Hasil akhir ditentukan lewat Completer: baris lembar menutup lembar
  // DULU baru menjalankan aksinya (pola pemilih per-lagu), sehingga masa
  // depan lembar selesai sebelum `acted` diketahui — menunggu lembar
  // saja akan membaca nilai basi (mode pilih tak keluar; terbukti di
  // emulator Ronde Tambahan 2015).
  final done = Completer<bool>();
  var flowStarted = false;
  void finish(bool ok) {
    if (!done.isCompleted) done.complete(ok);
  }

  await showModalBottomSheet<void>(
    context: claiRootContext(context),
    backgroundColor: ClaiColors.surface2,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(ClaiRadius.sheet),
      ),
    ),
    builder: (ctx) => ClaiSheetScaffold(
      children: [
        const SizedBox(height: 8),
        const SheetHandle(),
        _playlistSheetTitle(context),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 2,
          ),
          leading: rowLeadIcon(ClaiIcons.add, size: 48, iconSize: 22),
          title: Text(
            context.l10n.ctxNewPlaylist,
            style: const TextStyle(color: ClaiColors.ink, fontSize: 16),
          ),
          onTap: () async {
            flowStarted = true;
            Navigator.of(ctx).pop();
            final name = await promptText(
              context,
              context.l10n.ctxPlaylistName,
            );
            if (name != null && name.trim().isNotEmpty) {
              final id = await lib.createPlaylist(name.trim());
              finish(await addAllTo(id));
            } else {
              finish(false);
            }
          },
        ),
        for (final pl in lib.playlists)
          ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 2,
            ),
            leading: playlistArtTile(pl.artworkUrls, 48),
            title: Text(pl.name, style: const TextStyle(color: ClaiColors.ink)),
            subtitle: Text(
              context.l10n.songCount(pl.count),
              style: const TextStyle(color: ClaiColors.inkSecondary),
            ),
            onTap: () async {
              flowStarted = true;
              Navigator.of(ctx).pop();
              finish(await addAllTo(pl.id));
            },
          ),
        const SizedBox(height: 8),
      ],
    ),
  );
  if (done.isCompleted) return done.future;
  if (flowStarted) return done.future;
  return false;
}

/// SnackBar untuk halaman yang didorong DI DALAM cangkang (Ronde
/// Tambahan 2015, Butir 4): halaman-halaman itu kini hidup di navigator
/// dalam, sehingga SnackBar biasa mendarat di dasar area dalam — tertutup
/// gugus chrome melayang. Varian melayang ini terangkat tepat di atas
/// gugus (margin bawah = ruang bebas chrome + napas).
SnackBar claiSnackAboveChrome(
  BuildContext context,
  String message, {
  SnackBarAction? action,
}) {
  return SnackBar(
    content: Text(message),
    action: action,
    behavior: SnackBarBehavior.floating,
    margin: EdgeInsets.fromLTRB(16, 0, 16, bottomChromeClearance(context) + 6),
  );
}

/// Dekorasi bidang teks baku DS (Ronde Sapuan 8045): isian tonal
/// surface-3, radius 12, TANPA garis bawah Material — satu resep untuk
/// semua bidang ketik di dialog & lembar (nama playlist, nama sapaan,
/// tempel tautan Tangkap, token ListenBrainz, ketik suara). Bidang
/// cari utama memakai varian pilnya sendiri (papan 04).
InputDecoration claiFieldDecoration({String? hintText, String? labelText}) {
  const border = OutlineInputBorder(
    borderSide: BorderSide.none,
    borderRadius: BorderRadius.all(Radius.circular(12)),
  );
  return InputDecoration(
    hintText: hintText,
    labelText: labelText,
    hintStyle: const TextStyle(color: ClaiColors.inkFaint),
    labelStyle: const TextStyle(color: ClaiColors.inkSecondary),
    filled: true,
    fillColor: ClaiColors.surface3,
    border: border,
    enabledBorder: border,
    focusedBorder: const OutlineInputBorder(
      borderSide: BorderSide(color: ClaiColors.signal, width: 1),
      borderRadius: BorderRadius.all(Radius.circular(12)),
    ),
    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
  );
}

/// Ikon pembuka baris baku (DS v6, Ronde 8083 — menggantikan kotak
/// ikon tonal warisan `tonalIconBox`): ikon TELANJANG di tengah slot
/// transparan seukuran [size] — geometri setiap pemanggil tidak
/// berubah, tetapi wadah surface-2 radius 12-nya pensiun total
/// (PETA-KULIT A2: ikon telanjang sejajar teks; wadah hanya bila
/// elemennya tombol). Warna bawaan tetap putih tinta (DS 12.3).
Widget rowLeadIcon(
  ClaiIconData icon, {
  double size = 40,
  double iconSize = 20,
  Color? color,
}) {
  return SizedBox(
    width: size,
    height: size,
    child: Center(
      child: ClaiIcon(icon, size: iconSize, color: color ?? ClaiColors.signal),
    ),
  );
}

/// Baris entitas baku DS (Ronde Sapuan 8045): sampul 48 radius 8
/// (artis: bulat), judul 15 w500, subjudul 13 — keluarga baris yang
/// sama dengan [SongRow] untuk entitas non-trek (album, playlist,
/// artis). Menggantikan ListTile mentah yang tersisa di hasil Cari,
/// halaman Mood, diskografi & artis terkait halaman konten, dan
/// baris unduhan/Spotify. [trailing] bebas (status, chevron, aksi).
class EntityRow extends StatelessWidget {
  final String? artworkUrl;
  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool round;
  const EntityRow({
    super.key,
    this.artworkUrl,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.onTap,
    this.round = false,
  });
  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Row(
          children: [
            leading ??
                CoverArt(
                  url: artworkUrl,
                  size: 48,
                  label: title,
                  radius: round ? 24 : 8,
                ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                      color: ClaiColors.ink,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: ClaiColors.inkSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        ),
      ),
    );
  }
}

Future<String?> promptText(
  BuildContext context,
  String label, {
  String? initialValue,
}) async {
  // Audit 8047: nilai awal opsional (mis. dialog ganti nama mengisi
  // nama saat ini, terpilih semua agar mudah diganti total).
  final c = TextEditingController(text: initialValue);
  if (initialValue != null && initialValue.isNotEmpty) {
    c.selection = TextSelection(
      baseOffset: 0,
      extentOffset: initialValue.length,
    );
  }
  return showDialog<String>(
    context: context,
    builder: (d) => AlertDialog(
      backgroundColor: ClaiColors.surface2,
      title: Text(label, style: const TextStyle(color: ClaiColors.ink)),
      content: TextField(
        controller: c,
        autofocus: true,
        style: const TextStyle(color: ClaiColors.ink),
        decoration: claiFieldDecoration(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(d),
          child: Text(context.l10n.commonCancel),
        ),
        TextButton(
          onPressed: () => Navigator.pop(d, c.text),
          child: Text(context.l10n.commonSave),
        ),
      ],
    ),
  );
}

void openContent(
  BuildContext context,
  WidgetRef ref,
  String kind,
  String id,
  String title,
) {
  Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => ContentScreen(kind: kind, id: id, titleHint: title),
    ),
  );
}

/// Buka halaman Radio lagu (F2.5): halaman ini HANYA menampilkan bangkitan
/// radio — membukanya tidak menyentuh pemutaran yang sedang berjalan.
void openRadioPage(BuildContext context, Track seed) {
  Navigator.of(
    context,
  ).push(MaterialPageRoute(builder: (_) => RadioScreen(seed: seed)));
}

/// Tautan unduh APK yang selalu menunjuk rilis terbaru (dipakai baris
/// kredit teks berbagi F2.5 dan permukaan lain yang butuh URL abadi).
const String kClaiEvergreenApkUrl =
    'https://github.com/Riyanzakaria/Clai/releases/latest/download/clai.apk';

/// URL katalog publik satu trek (untuk teks yang DIBAGIKAN, bukan teks
/// tampilan aplikasi). Null untuk trek non-katalog (berkas lokal dsb.) —
/// tidak ada tautan jujur yang bisa dibuat untuk mereka.
String? catalogWatchUrl(Track t) => t.providerId == 'ytmusic'
    ? 'https://music.youtube.com/watch?v=${t.id}'
    : null;

/// Teks berbagi lagu (F2.5, Pamer tingkat 1 — murni & diuji): baris pertama
/// "Judul — Artis", baris kedua tautan katalog (hanya trek katalog), baris
/// terakhir kredit Clai + tautan unduh abadi.
String claiTrackShareText(Track t, AppLocalizations l10n) {
  final buf = StringBuffer('${t.title} — ${t.artistNames}');
  final url = catalogWatchUrl(t);
  if (url != null) buf.write('\n$url');
  buf.write('\n${l10n.ctxShareCredit(kClaiEvergreenApkUrl)}');
  return buf.toString();
}

/// Teks berbagi halaman koleksi (album/playlist/artis): entitasnya bukan
/// satu trek, jadi tanpa tautan tonton — judul — subjudul + baris kredit.
String claiPageShareText(String title, String subtitle, AppLocalizations l10n) {
  final head = subtitle.trim().isEmpty ? title : '$title — $subtitle';
  return '$head\n${l10n.ctxShareCredit(kClaiEvergreenApkUrl)}';
}

/// Aturan tampil "Buka Artis" (Butir E, murni & diuji): trek cukup punya
/// ID artis ATAU nama artis — tombol tidak lagi hilang diam-diam untuk
/// trek playlist yang hanya membawa nama.
bool canOpenArtist(Track track) =>
    track.artistIds.isNotEmpty ||
    primaryArtistName(track.artistNames).isNotEmpty;

/// Nama artis utama untuk kueri resolusi: segmen byline pertama, dipotong
/// pada penanda kolaborasi ("&", ",", "feat.").
String primaryArtistName(String artistNames) {
  var s = artistNames.split('•').first.trim();
  s = s.split(RegExp(r'\s*(?:&|,)\s*')).first.trim();
  s = s
      .split(RegExp(r'\s+(?:feat\.?|ft\.?)\s+', caseSensitive: false))
      .first
      .trim();
  // Label kategori sumber ("Song"/"Video" dari kolom byline YTM)
  // BUKAN nama artis — diperlakukan sebagai tanpa nama.
  if (s.toLowerCase() == 'song' || s.toLowerCase() == 'video') return '';
  return s;
}

/// Pilih artis hasil pencarian untuk [name]: HANYA kecocokan nama persis
/// (abaikan huruf besar/kecil) yang diterima. Tanpa kecocokan persis →
/// null (resolusi gagal jujur ke snackbar pemanggil). Ronde 8092: cadang
/// lama `results.first` DICABUT — terbukti membuka artis pertama yang sama
/// sekali tidak berkaitan (daftar pencarian bisa tidak memuat artis yang
/// dicari sama sekali), yang halamannya kosong dan berakhir di layar galat.
Artist? pickArtistForName(List<Artist> results, String name) {
  final want = name.trim().toLowerCase();
  for (final a in results) {
    if (a.name.trim().toLowerCase() == want) return a;
  }
  return null;
}

/// Resolusi artis untuk trek TANPA `artistIds` (Ronde 8094; sumber
/// kebenaran: builds/bukti-artis-tidak-ditemukan/BEDAH.md). Urutan yang
/// dikunci bedah:
///
/// 1. **Resolusi dari id lagu itu sendiri** ([resolveById] =
///    `YtMusicProvider.resolveTrackById`) — berkunci identitas trek,
///    kebal komposisi rak pencarian yang terbukti TIDAK memuat artisnya
///    untuk nama-nama sah (probe hidup: "magnolia celebration" 0/3,
///    "rumahsakit" 0/3 — raknya artis asing / kanal rumah sakit). Bila
///    hasil resolusi membawa pengenal, [onResolved] dipanggil dengan
///    SALINAN trek asal yang disembuhkan (pola tulis-balik penyembuh
///    metadata) agar baris basis datanya sembuh permanen.
/// 2. **Pencarian nama padanan persis** (8092) sebagai upaya terakhir.
///
/// Mengembalikan (id, nama) artis, atau null bila semua jalur gagal —
/// pemanggil menampilkan snackbar jujur. Tidak pernah melempar.
Future<({String id, String name})?> resolveArtistForIdlessTrack(
  Track track, {
  required Future<Track?> Function(String videoId) resolveById,
  required Future<List<Artist>> Function(String query) searchArtists,
  Future<void> Function(Track healed)? onResolved,
}) async {
  if (track.providerId == 'ytmusic') {
    try {
      final resolved = await resolveById(track.id);
      if (resolved != null && resolved.artistIds.isNotEmpty) {
        if (onResolved != null) {
          final healed = track.copyWith(
            artistIds: resolved.artistIds,
            artistNames:
                (TrackMetadataHealer.artistBroken(track.artistNames) &&
                        resolved.artistNames.trim().isNotEmpty &&
                        !TrackMetadataHealer.artistBroken(resolved.artistNames))
                    ? resolved.artistNames
                    : null,
          );
          try {
            await onResolved(healed);
          } catch (_) {
            // Tulis-balik gagal tidak boleh menggagalkan pembukaan artis.
          }
        }
        return (
          id: resolved.artistIds.first,
          name: resolved.artistNames.trim().isNotEmpty
              ? resolved.artistNames
              : track.artistNames,
        );
      }
    } catch (_) {
      // Jatuh ke pencarian nama.
    }
  }
  final name = primaryArtistName(track.artistNames);
  if (name.isEmpty) return null;
  try {
    final artists = await searchArtists(name);
    final artist = pickArtistForName(artists, name);
    if (artist != null) return (id: artist.id, name: artist.name);
  } catch (_) {
    // Gagal jujur di pemanggil.
  }
  return null;
}

/// Buka halaman artis untuk [track] dari lembar konteks (Butir E):
/// ID langsung bila ada; bila kosong, selesaikan lewat
/// [resolveArtistForIdlessTrack] (resolusi by-id dulu, pencarian nama
/// terakhir). Gagal total → keadaan jujur (snackbar), bukan diam.
Future<void> openArtistFromTrack(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  if (track.artistIds.isNotEmpty) {
    openContent(
      context,
      ref,
      'artist',
      track.artistIds.first,
      track.artistNames,
    );
    return;
  }
  final provider = ref.read(ytMusicProvider);
  final resolution = await resolveArtistForIdlessTrack(
    track,
    resolveById: provider.resolveTrackById,
    searchArtists: (q) async => (await provider.search(q)).artists,
    onResolved: (healed) => ref.read(appDbProvider).cacheTracks([healed]),
  );
  if (!context.mounted) return;
  if (resolution != null) {
    openContent(context, ref, 'artist', resolution.id, resolution.name);
  } else {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.l10n.artistNotFound)));
  }
}

// ---------- keadaan layar (DS 6.12) ----------
/// Rangka muat DS 6.12 (Sapuan D-26): blok surface-2 BERDENYUT opasitas
/// 0,6↔1 dalam siklus 1200 ms — sebelumnya balok statis. Saat gerak-reduksi
/// sistem aktif (D-05), denyut mati dan rangka tampil statis.
class LoadingSkeleton extends StatefulWidget {
  const LoadingSkeleton({super.key});
  @override
  State<LoadingSkeleton> createState() => _LoadingSkeletonState();
}

class _LoadingSkeletonState extends State<LoadingSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduced && _pulse.isAnimating) _pulse.stop();
    if (!reduced && !_pulse.isAnimating) _pulse.repeat(reverse: true);
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, _) {
        final opacity = reduced ? 1.0 : 0.6 + 0.4 * _pulse.value;
        final block = ClaiColors.surface2.withValues(alpha: opacity);
        return ListView.builder(
          itemCount: 6,
          physics: const NeverScrollableScrollPhysics(),
          itemBuilder: (_, __) => Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ClaiSpace.screenMargin,
              vertical: 6,
            ),
            child: Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: block,
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(height: 14, color: block),
                      const SizedBox(height: 6),
                      Container(height: 12, width: 140, color: block),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Teks berjalan (marquee) DS 6.9 (Sapuan D-25): teks yang muat tampil
/// statis; teks panjang mulai bergeser sesudah 3 detik diam, berputar
/// halus. Mati total saat gerak-reduksi sistem aktif (D-05).
class MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  const MarqueeText(this.text, {super.key, this.style});
  @override
  State<MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<MarqueeText> {
  final _scroll = ScrollController();
  bool _started = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    if (_started || !mounted) return;
    _started = true;
    // Diam 3 detik dulu (DS 6.9), baru bergeser bila memang meluap.
    await Future<void>.delayed(const Duration(seconds: 3));
    while (mounted && _scroll.hasClients) {
      final max = _scroll.position.maxScrollExtent;
      if (max <= 0) return;
      await _scroll.animateTo(
        max,
        duration: Duration(milliseconds: (max * 28).round()),
        curve: Curves.linear,
      );
      if (!mounted) return;
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(0);
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduced) {
      return Text(
        widget.text,
        style: widget.style,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
    return SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      physics: const NeverScrollableScrollPhysics(),
      child: Text(
        widget.text,
        style: widget.style,
        maxLines: 1,
        softWrap: false,
      ),
    );
  }
}

/// Motif gelombang merek Clai (Ronde 8083, PETA-KULIT A7): deretan
/// batang vertikal kecil redup dengan pola tinggi SIMETRIS yang
/// DETERMINISTIK — ini motif identitas (sidik gelombang), BUKAN data
/// lagu, jadi tingginya konstanta pola, bukan karangan data. Dipakai
/// keadaan kosong bersama di atas teksnya.
class ClaiWaveMotif extends StatelessWidget {
  const ClaiWaveMotif({super.key});

  /// Pola tinggi batang (dp): naik simetris ke tengah lalu turun —
  /// siluet gelombang tanda tangan Clai.
  static const List<double> barHeights = [5, 9, 13, 17, 21, 17, 13, 9, 5];

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      for (var i = 0; i < barHeights.length; i++) ...[
        if (i > 0) const SizedBox(width: 3),
        Container(
          width: 3,
          height: barHeights[i],
          decoration: BoxDecoration(
            color: ClaiColors.inkFaint.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(1.5),
          ),
        ),
      ],
    ],
  );
}

class EmptyState extends StatelessWidget {
  final ClaiIconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  const EmptyState({
    super.key,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClaiIcon(icon, size: 56, color: ClaiColors.inkFaint),
          const SizedBox(height: 16),
          // A7: motif gelombang merek di atas teks keadaan kosong.
          const ClaiWaveMotif(),
          const SizedBox(height: 16),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: ClaiColors.inkSecondary,
              fontSize: 15,
            ),
          ),
          if (actionLabel != null) ...[
            const SizedBox(height: 16),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: ClaiColors.signal,
                foregroundColor: ClaiColors.onSignal,
              ),
              onPressed: onAction,
              child: Text(actionLabel!),
            ),
          ],
        ],
      ),
    ),
  );
}

class ErrorState extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  const ErrorState({super.key, required this.message, required this.onRetry});
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClaiIcon(ClaiIcons.cloudOff, size: 48, color: ClaiColors.error),
          const SizedBox(height: 12),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(color: ClaiColors.inkSecondary),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: onRetry,
            child: Text(context.l10n.commonRetry),
          ),
        ],
      ),
    ),
  );
}

/// Pita waveform ukur untuk permukaan ringkas (Kampanye Rombak UI —
/// kartu Lanjutkan Beranda): gambar diam dari [WaveformData] NYATA
/// trek (DS §11.10). Ember terukur = batang (terputar [playedColor],
/// belum [unplayedColor]); ember belum terukur = garis datar 3 dp
/// [flatColor] — keadaan jujur, bukan batang karangan. Bukan kontrol:
/// seek tetap urusan Player; di kartu, ketukan membuka Player.
class WaveformStrip extends StatelessWidget {
  final WaveformData data;
  final double fraction;
  final Color playedColor;
  final Color unplayedColor;
  final Color flatColor;
  final double height;

  const WaveformStrip({
    super.key,
    required this.data,
    required this.fraction,
    required this.playedColor,
    required this.unplayedColor,
    required this.flatColor,
    this.height = 30,
  });

  @override
  Widget build(BuildContext context) => SizedBox(
    height: height,
    width: double.infinity,
    child: CustomPaint(
      painter: _WaveformStripPainter(
        heights: data.displayHeights(),
        fraction: fraction.clamp(0.0, 1.0),
        playedColor: playedColor,
        unplayedColor: unplayedColor,
        flatColor: flatColor,
      ),
    ),
  );
}

class _WaveformStripPainter extends CustomPainter {
  final List<double?> heights;
  final double fraction;
  final Color playedColor;
  final Color unplayedColor;
  final Color flatColor;

  const _WaveformStripPainter({
    required this.heights,
    required this.fraction,
    required this.playedColor,
    required this.unplayedColor,
    required this.flatColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final n = heights.length;
    if (n == 0 || size.width <= 0) return;
    final slot = size.width / n;
    final barW = math.min(4.0, slot * 0.52);
    final midY = size.height / 2;
    final paint = Paint()..strokeCap = StrokeCap.round;
    for (var i = 0; i < n; i++) {
      final cx = slot * (i + 0.5);
      final h = heights[i];
      final played = (i + 0.5) / n <= fraction;
      if (h == null) {
        paint
          ..color = flatColor
          ..strokeWidth = barW;
        canvas.drawLine(Offset(cx, midY - 1.5), Offset(cx, midY + 1.5), paint);
      } else {
        final bh = math.max(4.0, h * size.height);
        paint
          ..color = played ? playedColor : unplayedColor
          ..strokeWidth = barW;
        canvas.drawLine(
          Offset(cx, midY - bh / 2),
          Offset(cx, midY + bh / 2),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_WaveformStripPainter old) =>
      old.fraction != fraction ||
      !listEquals(old.heights, heights) ||
      old.playedColor != playedColor ||
      old.unplayedColor != unplayedColor ||
      old.flatColor != flatColor;
}

/// Chip kembali kaca 40 dp (Gelombang 2, pola "Kepala Hidup"): satu
/// affordance kembali untuk layar tanpa AppBar — kaca di atas panggung
/// sampul, tonal saat tema kaca/ambien mati (lewat [GlassSurface]).
class GlassBackChip extends StatelessWidget {
  final VoidCallback? onTap;
  const GlassBackChip({super.key, this.onTap});

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 40,
    height: 40,
    child: GlassSurface(
      radius: 20,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap ?? () => Navigator.of(context).maybePop(),
        child: Center(
          child: ClaiIcon(ClaiIcons.chevronLeft, size: 20, color: ClaiColors.ink),
        ),
      ),
    ),
  );
}

/// Tombol kembali TELANJANG baku Clai (Ronde 8089, pola kepala baku
/// layar dorong): chevron kiri MURNI [ClaiIcons.chevronLeft] (kepala
/// "<" tanpa batang panah — Ronde 8090, vonis pemilik mengikuti maket
/// Figma) tanpa kaca/kartu, target IconButton standar. Pola yang sama
/// seperti kepala _GroupPage Pengaturan & pemindai QR.
class ClaiBackButton extends StatelessWidget {
  const ClaiBackButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
    icon: ClaiIcon(ClaiIcons.chevronLeft, color: ClaiColors.ink),
    tooltip: context.l10n.a11yBack,
    onPressed: () => Navigator.of(context).maybePop(),
  );
}

/// AppBar baku layar DORONG (Ronde 8089, pola kepala baku): judul DI
/// TENGAH font tampilan (mewarisi titleTextStyle tema = displayStyle(20)),
/// chevron kiri murni telanjang [ClaiBackButton], latar transparan di atas
/// dasar halaman. Ambient strip tetap diatur mesin §13.1 di app.dart —
/// helper ini TIDAK melukis ambient apa pun.
AppBar claiPushedAppBar(
  BuildContext context,
  String title, {
  List<Widget>? actions,
}) => AppBar(
  backgroundColor: Colors.transparent,
  elevation: 0,
  surfaceTintColor: Colors.transparent,
  scrolledUnderElevation: 0,
  centerTitle: true,
  leading: const ClaiBackButton(),
  title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
  actions: actions,
);

/// Label seksi REDUP (Gelombang 2; diubah Ronde 8083): saudara tenang
/// [KickerLabel] untuk kepala seksi di dalam halaman konten/koleksi.
/// Sejak 8083 gayanya menyatu dengan label seksi Pengaturan baru:
/// sentence-case apa adanya, 13 w600 inkSecondary, tanpa huruf-besar
/// paksa dan tanpa letterSpacing.
class DimKicker extends StatelessWidget {
  final String text;
  const DimKicker(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Text(
    // Ronde 8083 (PETA-KULIT): label seksi kini sentence-case apa
    // adanya — tanpa huruf-besar paksa & tanpa letterSpacing;
    // gaya tenang 13 w600 inkSecondary, sama seperti label seksi
    // Pengaturan baru.
    text,
    style: const TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: ClaiColors.inkSecondary,
    ),
  );
}

/// Aksi berlabel pada dok "Kepala Hidup" (Gelombang 2): ikon 24 di
/// target sentuh 44, label mikro huruf-besar di bawahnya; keadaan aktif
/// = ikon+label putih tinta + titik 4 dp (DS v5.0: keadaan aktif dok
/// memakai sinyal putih tinta, bukan Volt) — selain
/// aksen sampul tombol putar).
class DockAction extends StatelessWidget {
  final ClaiIconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool active;
  final Color? color;

  /// Pengganti ikon bila keadaan membawa widget sendiri (mis. cincin
  /// progres unduhan) — slot ikon tetap 24–28 dp di atas label.
  final Widget? iconWidget;

  const DockAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.color,
    this.iconWidget,
  });

  @override
  Widget build(BuildContext context) {
    final ink = active ? ClaiColors.signal : (color ?? ClaiColors.inkSecondary);
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 28,
              child: Center(
                child: iconWidget ?? ClaiIcon(icon, size: 24, color: ink),
              ),
            ),
            const SizedBox(height: 3),
            Text(
              label.toUpperCase(),
              maxLines: 2,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.1,
                height: 1.15,
                color: ink,
              ),
            ),
            const SizedBox(height: 3),
            Container(
              width: 4,
              height: 4,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: active ? ClaiColors.signal : Colors.transparent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Seni panggung lebar-penuh (Gelombang 2): sampul memenuhi lebar layar
/// setinggi [height], dipotong cover; tanpa URL / gagal muat → penahan
/// tonal berikon (tidak pernah kotak abu kosong).
class StageArtwork extends StatelessWidget {
  final String? url;
  final double height;
  const StageArtwork({super.key, required this.url, required this.height});

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      color: ClaiColors.surface2,
      child: Center(
        child: ClaiIcon(
          ClaiIcons.musicNote,
          size: 64,
          color: ClaiColors.surface3,
        ),
      ),
    );
    return SizedBox(
      height: height,
      width: double.infinity,
      child: url == null
          ? placeholder
          : Image.network(
              artworkUrlForSize(url, 720) ?? url!,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => placeholder,
              loadingBuilder: (context, child, progress) =>
                  progress == null ? child : placeholder,
            ),
    );
  }
}

/// Warna ubin/pita Mood & Genre dari warna garis khas SUMBER: gradasi
/// dari varian terangnya ke varian pekatnya. Warna 0/hilang → tonal
/// netral. Murni & diuji. (Dipindah dari search_screen di Gelombang 2
/// agar halaman Mood memakai sumber kebenaran yang sama dengan ubin
/// Jelajah yang membukanya.)
(Color, Color) moodTileGradient(int stripeColor) {
  if (stripeColor == 0) {
    return (ClaiColors.surface3, ClaiColors.surface1);
  }
  final hsl = HSLColor.fromColor(Color(stripeColor | 0xFF000000));
  final light = hsl
      .withSaturation((hsl.saturation * 0.9).clamp(0.25, 0.85))
      .withLightness((hsl.lightness + 0.10).clamp(0.32, 0.55))
      .toColor();
  final dark = hsl
      .withSaturation((hsl.saturation * 0.9).clamp(0.25, 0.85))
      .withLightness((hsl.lightness - 0.16).clamp(0.14, 0.40))
      .toColor();
  return (light, dark);
}

/// Blok slider lebar-penuh untuk panel Pengaturan (pola pengaturan.md
/// Gelombang 2): baris judul+subjudul di atas, slider memenuhi lebar
/// panel di bawahnya — menggantikan slider 160 dp yang terjepit di
/// trailing ListTile.
class SettingsSliderBlock extends StatelessWidget {
  final ClaiIconData? icon;
  final String title;
  final String? subtitle;
  final double value;
  final double min;
  final double max;
  final int? divisions;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;

  const SettingsSliderBlock({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.min,
    required this.max,
    this.divisions,
    required this.onChanged,
    this.onChangeEnd,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                rowLeadIcon(icon!, size: 40, iconSize: 20),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      // Ronde 8089 (Bagian D, DS §14.6): judul blok geser
                      // utilitas = font tampilan [kRowTitleSize]/700 satu baris,
                      // mengikuti pola baris Figma; subtitle 13 di
                      // bawahnya tetap membawa nilai/keadaan (golongan
                      // (a) §13.2) — blok ini tidak menambah bacaan
                      // rata kanan agar API & perilaku tak berubah.
                      style: rowTitleStyle(),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        style: const TextStyle(
                          color: ClaiColors.inkSecondary,
                          fontSize: 13,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            activeColor: ClaiColors.signal,
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ],
      ),
    );
  }
}
