import 'dart:convert';

import 'package:flutter/foundation.dart';

/// Kunci identitas trek: selalu gabungan (providerId, id) — PRD Bab 6 / Blueprint Bab 2.
@immutable
class TrackKey {
  final String providerId;
  final String id;
  const TrackKey(this.providerId, this.id);
  @override
  bool operator ==(Object other) => other is TrackKey && other.providerId == providerId && other.id == id;
  @override
  int get hashCode => Object.hash(providerId, id);
  @override
  String toString() => '$providerId:$id';
}

@immutable
class Track {
  final TrackKey key;
  final String title;
  final String artistNames;
  final String? albumId;
  final String? albumTitle;
  final List<String> artistIds;
  final Duration? duration;
  final String? artworkUrl;
  final bool isExplicit;

  /// Referensi resolusi aliran per provider (untuk ytmusic = videoId; untuk lokal = path/uri).
  final String playableRef;

  const Track({
    required this.key,
    required this.title,
    required this.artistNames,
    this.albumId,
    this.albumTitle,
    this.artistIds = const [],
    this.duration,
    this.artworkUrl,
    this.isExplicit = false,
    required this.playableRef,
  });

  String get id => key.id;
  String get providerId => key.providerId;

  Track copyWith(
          {String? artworkUrl,
          Duration? duration,
          String? artistNames,
          List<String>? artistIds}) =>
      Track(
        key: key, title: title, artistNames: artistNames ?? this.artistNames,
        albumId: albumId,
        albumTitle: albumTitle, artistIds: artistIds ?? this.artistIds,
        duration: duration ?? this.duration, artworkUrl: artworkUrl ?? this.artworkUrl,
        isExplicit: isExplicit, playableRef: playableRef,
      );

  Map<String, Object?> toDbRow() => {
        'provider_id': providerId, 'provider_track_id': id, 'title': title,
        'artist_names': artistNames, 'album_id': albumId,
        // Ronde 8092 Paket Artis: artistIds kini persisten (kolom TEXT berisi
        // JSON array string, pola jsonEncode yang sama seperti kolom
        // *_json lain di AppDb) — sebelumnya dibuang di sini sehingga semua
        // trek bersumber DB kehilangan pengenal artisnya secara permanen.
        'artist_ids': jsonEncode(artistIds),
        'duration_ms': duration?.inMilliseconds, 'artwork_url': artworkUrl,
        'is_explicit': isExplicit ? 1 : 0, 'playable_ref': playableRef,
        'cached_at': DateTime.now().millisecondsSinceEpoch,
      };

  factory Track.fromDbRow(Map<String, Object?> r) => Track(
        key: TrackKey(r['provider_id'] as String, r['provider_track_id'] as String),
        title: r['title'] as String, artistNames: r['artist_names'] as String,
        albumId: r['album_id'] as String?,
        artistIds: _artistIdsFromDb(r['artist_ids']),
        duration: r['duration_ms'] == null ? null : Duration(milliseconds: r['duration_ms'] as int),
        artworkUrl: r['artwork_url'] as String?,
        isExplicit: (r['is_explicit'] as int? ?? 0) == 1,
        playableRef: r['playable_ref'] as String,
      );
}

/// Dekode kolom `tracks.artist_ids` (JSON array string). Toleran: baris
/// lama (pra-v9, kolom belum ada), nilai kosong, atau JSON rusak dibaca
/// sebagai daftar kosong — bukan crash saat memuat katalog.
List<String> _artistIdsFromDb(Object? raw) {
  if (raw is! String || raw.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) return decoded.whereType<String>().toList();
  } catch (_) {
    /* JSON rusak → tanpa pengenal artis, sama seperti rekam pra-v9 */
  }
  return const [];
}

@immutable
class Album {
  final String providerId, id, title, artistNames;
  final int? year;
  final String? artworkUrl;
  const Album({required this.providerId, required this.id, required this.title, required this.artistNames, this.year, this.artworkUrl});
}

@immutable
class Artist {
  final String providerId, id, name;
  final String? artworkUrl;
  const Artist({required this.providerId, required this.id, required this.name, this.artworkUrl});
}

/// Halaman konten (album / playlist sumber / artis) hasil browse provider.
@immutable
class ContentPage {
  final String kind; // album | playlist | artist
  final String id;
  final String title;
  final String? subtitle;
  final String? description;
  final String? artworkUrl;
  final List<Track> tracks;
  final List<Album> albums;      // diskografi (artis)
  final List<Artist> relatedArtists; // tangga 3
  const ContentPage({required this.kind, required this.id, required this.title, this.subtitle,
      this.description, this.artworkUrl, this.tracks = const [], this.albums = const [], this.relatedArtists = const []});
}

/// Satu rak Beranda Jelajah (F2, PRD 5.1): campuran trek & kartu konten dari
/// umpan penemuan sumber. Rak yang gagal dimuat TIDAK direpresentasikan di
/// sini — kegagalan per sumber dinyatakan UI secara terpisah dan jujur.
@immutable
class ExploreShelf {
  final String title;
  final List<Track> tracks;
  final List<Album> albums;
  final List<Artist> artists;
  final List<Album> playlists; // playlist sumber sebagai Album-berdaftar (spt. SearchResults)
  const ExploreShelf({required this.title, this.tracks = const [], this.albums = const [],
      this.artists = const [], this.playlists = const []});
  bool get isEmpty => tracks.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty;
  bool get hasCards => albums.isNotEmpty || artists.isNotEmpty || playlists.isNotEmpty;
}

/// Satu ubin kategori Mood & Genre dari halaman `FEmusic_moods_and_genres`
/// sumber (Ronde Koreksi Komposisi F3, papan 04): judul, warna garis khas,
/// dan titik akhir telusur SUMBER itu sendiri — ketuk ubin membuka halaman
/// kategori sumber yang nyata, bukan daftar karangan lokal.
@immutable
class MoodGenreItem {
  final String title;

  /// Warna garis khas dari sumber (ARGB; alfa diabaikan saat dirender).
  final int stripeColor;
  final String browseId;
  final String? params;
  const MoodGenreItem({
    required this.title,
    required this.stripeColor,
    required this.browseId,
    this.params,
  });
}

/// Satu seksi halaman Mood & Genre sumber (mis. "Moods" / "Genres"),
/// judulnya apa adanya dari sumber.
@immutable
class MoodGenreSection {
  final String title;
  final List<MoodGenreItem> items;
  const MoodGenreSection({required this.title, this.items = const []});
  bool get isEmpty => items.isEmpty;
}

@immutable
class SearchResults {
  final List<Track> songs;
  final List<Album> albums;
  final List<Artist> artists;
  final List<Album> playlists; // playlist sumber diperlakukan sebagai Album-berdaftar
  const SearchResults({this.songs = const [], this.albums = const [], this.artists = const [], this.playlists = const []});
  bool get isEmpty => songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty;
}

@immutable
class StreamInfo {
  final String url;
  final String mimeType;
  final int? bitrate;
  final DateTime expiresAt;

  /// Pasangan UA–URL (Tahap 3): UA yang harus dipakai pipa pengambilan
  /// (tangga muat/proxy/unduhan) untuk URL ini, bila penerbitnya bukan
  /// keluarga bawaan. Null = pakai UA bawaan pipa. TIDAK disimpan ke
  /// cache DB (cache hanya menyimpan URL) — entri cache yang terbit dari
  /// jalur ber-UA khusus tetap dapat dipakai; penolakan edge menurunkannya
  /// ke fallback seperti biasa.
  final String? userAgent;

  /// Penanda asal resolusi: true bila info ini lahir dari jalur DIRECT-1
  /// (dipakai kabel pemulihan penolakan + statistik Diagnostik).
  final bool viaDirectPath;

  // Identitas format (Ronde 8095, C1): semua opsional, bawaan null —
  // konstruksi lama tidak berubah; field yang tidak tersedia di sumber
  // dibiarkan null, tidak dikarang.
  final int? itag;
  final String? codec;
  final int? sampleRate;
  final int? contentLength;
  final double? loudnessDb;
  final double? perceptualLoudnessDb;

  const StreamInfo({
    required this.url,
    required this.mimeType,
    this.bitrate,
    required this.expiresAt,
    this.userAgent,
    this.viaDirectPath = false,
    this.itag,
    this.codec,
    this.sampleRate,
    this.contentLength,
    this.loudnessDb,
    this.perceptualLoudnessDb,
  });
}

/// Ekstrak parameter `codecs="..."` dari string MIME; null bila tidak ada.
String? codecFromMime(String? mime) {
  if (mime == null) return null;
  final m = RegExp(r'codecs="([^"]+)"').firstMatch(mime) ??
      RegExp(r"codecs='([^']+)'").firstMatch(mime) ??
      RegExp(r'codecs=([^;]+)').firstMatch(mime);
  final v = m?.group(1)?.trim();
  return (v == null || v.isEmpty) ? null : v;
}

/// Nama tampilan codec dari string codecs mentah hasil [codecFromMime]
/// (Ronde 8096): "opus" → Opus, keluarga mp4a → AAC, dst. Null bila
/// tidak dikenal — nama codec TIDAK dikarang; penanda kualitas memilih
/// absen daripada menampilkan label tebakan.
String? codecDisplayName(String? codec) {
  if (codec == null) return null;
  final c = codec.trim().toLowerCase();
  if (c.isEmpty) return null;
  // Format muxed (itag 18) membawa DAFTAR codec video+audio, mis.
  // "avc1.42001E, mp4a.40.2" — yang berbunyi di telinga adalah audionya,
  // jadi nilai token per token dan ambil token AUDIO pertama yang
  // dikenal; daftar yang hanya berisi video → null (jujur absen).
  for (final token in c.split(',')) {
    final name = _codecTokenDisplayName(token.trim());
    if (name != null) return name;
  }
  return null;
}

String? _codecTokenDisplayName(String c) {
  if (c == 'opus') return 'Opus';
  if (c.startsWith('mp4a')) return 'AAC';
  if (c == 'mp3') return 'MP3';
  if (c == 'flac') return 'FLAC';
  if (c == 'vorbis') return 'Vorbis';
  if (c == 'ec-3') return 'E-AC-3';
  if (c == 'ac-3') return 'AC-3';
  if (c == 'alac') return 'ALAC';
  if (c.startsWith('aac')) return 'AAC';
  return null;
}

/// Label penanda kualitas aktual `<Codec> · <kbps> kbps` (Ronde 8096).
/// Null bila codec tidak dikenal atau bitrate tidak diketahui —
/// penanda disembunyikan, tidak pernah menampilkan tebakan atau label
/// setelan. Pembulatan kbps ke bilangan terdekat:
/// 149.628 bps → "Opus · 150 kbps". (Sejak Ronde 8097 inilah
/// satu-satunya penanda kualitas di Player — slot bitrate D-18
/// dicabut — dan StreamInfo yang masuk ke sini wajib milik anak
/// yang menang/berbunyi, lihat FormatWinBook.)
String? formatBadgeLabel(String? codec, int? bitrate) {
  final name = codecDisplayName(codec);
  if (name == null || bitrate == null) return null;
  return '$name · ${(bitrate / 1000).round()} kbps';
}

/// Pemilihan sumber label penanda untuk trek yang sedang berbunyi
/// (Ronde 8096). Trek yang diputar dari berkas unduhan ([downloaded])
/// hanya memakai catatan format unduhannya ([downloadFormat]): tidak
/// tercatat → null, TIDAK jatuh ke catatan streaming trek yang sama
/// (yang berbunyi adalah berkasnya, bukan alirannya). Trek streaming
/// memakai identitas [streamInfo] dari buku format pemenang
/// (Ronde 8097: anak tangga yang menang / sajian proxy — BUKAN
/// resolusi terakhir).
String? formatLabelForPlayback({
  required bool downloaded,
  required ({String? codec, int? bitrate})? downloadFormat,
  required StreamInfo? streamInfo,
}) {
  if (downloaded) {
    final f = downloadFormat;
    return f == null ? null : formatBadgeLabel(f.codec, f.bitrate);
  }
  final info = streamInfo;
  return info == null ? null : formatBadgeLabel(info.codec, info.bitrate);
}

enum StreamQuality { low, normal, high }

extension StreamQualityLabel on StreamQuality {
  int get maxBitrate => switch (this) { StreamQuality.low => 70000, StreamQuality.normal => 160000, StreamQuality.high => 1 << 30 };
}

/// Apakah entri cache aliran cocok untuk tingkat kualitas yang diminta?
/// Cache aliran tidak menyimpan tingkat resolusinya; bitrate entri
/// adalah satu-satunya bukti. Entri hanya dipakai ulang bila
/// bitrate-nya jatuh DI DALAM pita tingkat yang diminta — temuan
/// emulator ronde poles: tanpa pemeriksaan ini, mode hemat data
/// (D-03) tidak berpengaruh sama sekali pada trek yang URL-nya sudah
/// tercache di tingkat Normal/Tinggi, karena resolveStream selalu
/// mengembalikan cache apa pun tingkatnya.
bool streamCacheFitsQuality(StreamInfo info, StreamQuality quality) {
  final b = info.bitrate;
  if (b == null) return false;
  return switch (quality) {
    StreamQuality.low => b <= 70000,
    StreamQuality.normal => b > 70000 && b <= 160000,
    StreamQuality.high => b > 160000,
  };
}
