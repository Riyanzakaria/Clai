import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app.dart';
import '../core/clai_icons.dart';
import '../core/tokens.dart';
import '../domain/models.dart';
import '../player/silence_plan.dart';
import '../services/observability.dart';
import 'widgets.dart';

/// Lembar ajaran Potong Hening (Ronde C4, RANCANG §4).
///
/// DIBUAT UNTUK: memberi pengguna kendali penuh atas potongan satu
/// trek. LOGIKA: satu mesin — ajaran yang tersimpan menang mutlak dan
/// mematikan otomatis untuk trek itu; ajaran dibuat dengan menyalin
/// daerah otomatis, menandai dua langkah dari posisi putar berjalan,
/// atau menyatakan trek tidak dipotong sama sekali. HASIL: keadaan
/// jujur satu baris (lima kemungkinan), daftar daerah ajaran yang bisa
/// dihapus per daerah, dan Hapus ajaran untuk kembali ke otomatis.
/// Anggaran tampilan: judul trek maks 1 baris elipsis; baris keadaan
/// maks 2 baris; daftar daerah menggulir di areanya sendiri
/// (maks ±40% tinggi lembar); tindakan utama selalu terlihat.
Future<void> openSilenceTeachSheet(
  BuildContext context,
  WidgetRef ref,
  Track track,
) {
  return showModalBottomSheet<void>(
    context: claiRootContext(context),
    isScrollControlled: true,
    backgroundColor: ClaiColors.surface1,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => SilenceTeachSheet(track: track),
  );
}

class SilenceTeachSheet extends ConsumerStatefulWidget {
  final Track track;
  const SilenceTeachSheet({super.key, required this.track});
  @override
  ConsumerState<SilenceTeachSheet> createState() => _SilenceTeachSheetState();
}

class _SilenceTeachSheetState extends ConsumerState<SilenceTeachSheet> {
  bool _loading = true;
  String? _teachingMode;
  List<SilenceRegion> _teachingRegions = const [];
  List<SilenceRegion> _autoRegions = const [];
  bool _corrupted = false;
  String _analysisState = 'belum';
  int? _markStartMs;

  Track get track => widget.track;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final handler = ref.read(audioHandlerProvider);
      final db = ref.read(appDbProvider);
      final teaching = await db.trackTeaching(track.key);
      final source = handler.silenceSourceFor(track);
      final res = await handler.silenceAnalyzer.effectivePlan(
        track,
        source,
        handler.silenceSensitivity,
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        _teachingMode = teaching?.mode;
        _corrupted = res.plan.teachingCorrupted;
        _analysisState = res.analysisState;
        // Daerah ajaran dibaca ulang dari baris ajaran (bukan rencana
        // efektif) agar daftar tampil persis seperti tersimpan.
        if (teaching?.mode == 'manual' && !_corrupted) {
          _teachingRegions = res.plan.regions;
        } else {
          _teachingRegions = const [];
        }
        if (teaching == null) _autoRegions = res.plan.regions;
      });
    } catch (error, stackTrace) {
      Observability.instance.log(
        'silence-teaching-load-failed',
        '$error\n$stackTrace',
      );
      if (mounted) setState(() => _loading = false);
    }
  }

  String get _stateLine {
    if (_corrupted) return 'Ajaran rusak — hapus untuk memulai lagi';
    if (_teachingMode == 'bebas') return 'Tidak dipotong — ajaranmu';
    if (_teachingMode == 'manual') {
      return 'Diajari olehmu — otomatis mati untuk trek ini';
    }
    final handler = ref.read(audioHandlerProvider);
    if (handler.silenceSourceFor(track) == null) {
      return 'Lagu aliran — belum bisa dianalisis; ajaranmu tetap berlaku';
    }
    if (_analysisState != 'ada') return 'Berkas ini tidak bisa dianalisis';
    return 'Mengikuti potongan otomatis';
  }

  Future<void> _saveTeaching(String mode, List<SilenceRegion> regions) async {
    final db = ref.read(appDbProvider);
    await db.saveTrackTeaching(
      track.key,
      mode: mode,
      regionsJson: mode == 'manual' ? encodeRegionsJson(regions) : null,
    );
    Observability.instance.log(
      'ajaran-potong',
      '"${track.title}": ajaran disimpan (mode $mode, ${regions.length} daerah)',
    );
    await ref.read(audioHandlerProvider).refreshSilencePlan();
    await _load();
  }

  Future<void> _deleteTeaching() async {
    final db = ref.read(appDbProvider);
    await db.deleteTrackTeaching(track.key);
    Observability.instance.log(
      'ajaran-potong',
      '"${track.title}": ajaran dihapus',
    );
    await ref.read(audioHandlerProvider).refreshSilencePlan();
    if (mounted) setState(() => _markStartMs = null);
    await _load();
  }

  Future<void> _markStep() async {
    final nowMs = ref.read(audioHandlerProvider).position.inMilliseconds;
    if (_markStartMs == null) {
      setState(() => _markStartMs = nowMs);
      return;
    }
    var start = _markStartMs!;
    var end = nowMs;
    if (end < start) {
      final tmp = start;
      start = end;
      end = tmp;
    }
    if (end - start < 100) {
      setState(() => _markStartMs = null);
      return;
    }
    final durMs = track.duration?.inMilliseconds ?? 0;
    final kind = start <= 100
        ? SilenceKind.head
        : (durMs > 0 && end >= durMs - 500)
        ? SilenceKind.tail
        : SilenceKind.middle;
    final regions = [
      ..._teachingRegions,
      SilenceRegion(startMs: start, endMs: end, kind: kind),
    ]..sort((a, b) => a.startMs.compareTo(b.startMs));
    setState(() => _markStartMs = null);
    await _saveTeaching('manual', regions);
  }

  @override
  Widget build(BuildContext context) {
    final maxListH = MediaQuery.sizeOf(context).height * 0.40 * 0.94;
    final taught = _teachingMode != null && !_corrupted;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Center(child: SheetHandle()),
              const SizedBox(height: 14),
              Text(
                track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: ClaiColors.ink,
                ),
              ),
              const SizedBox(height: 6),
              if (_loading)
                const Text(
                  'Memeriksa potongan trek ini…',
                  maxLines: 2,
                  style: TextStyle(
                    fontSize: 14,
                    color: ClaiColors.inkSecondary,
                  ),
                )
              else
                Text(
                  _stateLine,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    color: ClaiColors.inkSecondary,
                  ),
                ),
              const SizedBox(height: 12),
              if (!_loading && _corrupted)
                FilledButton(
                  onPressed: _deleteTeaching,
                  child: const Text('Hapus ajaran'),
                ),
              if (!_loading && !_corrupted && _teachingMode == null) ...[
                if (_autoRegions.isNotEmpty) ...[
                  FilledButton(
                    onPressed: () => _saveTeaching('manual', _autoRegions),
                    child: const Text('Ajari trek ini'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: () => _saveTeaching('bebas', const []),
                    child: const Text('Jangan potong trek ini'),
                  ),
                  const SizedBox(height: 8),
                ],
              ],
              if (!_loading && !_corrupted && _teachingMode == 'bebas')
                FilledButton(
                  onPressed: _deleteTeaching,
                  child: const Text('Ikuti potongan otomatis lagi'),
                ),
              if (!_loading && taught && _teachingMode == 'manual') ...[
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxListH),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final r in _teachingRegions)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '${formatDuration(Duration(milliseconds: r.startMs))} – '
                            '${formatDuration(Duration(milliseconds: r.endMs))}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              color: ClaiColors.ink,
                            ),
                          ),
                          trailing: IconButton(
                            icon: ClaiIcon(
                              ClaiIcons.trash,
                              color: ClaiColors.inkSecondary,
                              size: 20,
                            ),
                            tooltip: 'Hapus daerah ini',
                            onPressed: () async {
                              final regions = _teachingRegions
                                  .where((e) => e != r)
                                  .toList();
                              await _saveTeaching('manual', regions);
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (!_loading && !_corrupted && _teachingMode != 'bebas') ...[
                if (_markStartMs != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Potong ditandai dari '
                      '${formatDuration(Duration(milliseconds: _markStartMs!))}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: ClaiColors.inkSecondary,
                      ),
                    ),
                  ),
                OutlinedButton(
                  onPressed: _markStep,
                  child: Text(
                    _markStartMs == null
                        ? 'Tandai potong dari posisi ini'
                        : 'Sampai posisi ini',
                  ),
                ),
              ],
              if (!_loading && taught) ...[
                const SizedBox(height: 8),
                TextButton(
                  onPressed: _deleteTeaching,
                  child: const Text('Hapus ajaran'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
