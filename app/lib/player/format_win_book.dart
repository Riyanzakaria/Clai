import '../domain/models.dart';

/// Buku catatan format PEMENANG (Ronde 8097) — rumah bagi label
/// penanda kualitas Player.
///
/// Menggantikan peta "resolusi terakhir" ronde 8096. Bedah 8097
/// (builds/bukti-ronde-8097/BEDAH.md) membuktikan cacat pengikatan
/// lama: callback resolusi menulis catatan pada saat resolusi
/// selesai — termasuk resolusi milik percobaan tangga yang kemudian
/// GUGUR dan resolusi pengikut jendela yang belum tentu berbunyi —
/// sehingga label benar hanya karena percobaan pemenang kebetulan
/// menulis paling akhir, bukan karena ikatan yang benar.
///
/// Kontrak buku ini: isinya HANYA ditulis pada titik komit.
/// - [commitAttempt]: catatan milik SATU percobaan tangga yang
///   menang (dikumpulkan pemanggil lewat LoadLadder.childFor
///   `onChildFormat` selama percobaan itu berjalan). Nilai null
///   pada sebuah kunci berarti anak terpasangnya adalah proxy /
///   berkas / lokal — format aliran untuk kunci itu BELUM
///   ditentukan, jadi catatan lamanya dibuang (label bersembunyi
///   sampai ada kebenaran baru, bukan menempel pada sisa basi).
/// - [commitServing]: format yang BENAR-BENAR disajikan sebuah
///   anak proxy (ResolvingAudioSource.onServingFormat) — kebenaran
///   saji yang menimpa catatan bangun apa pun untuk kunci itu.
///
/// Ronde 8099 (cacat temuan bangku Lari B): anak proxy mulai
/// menyajikan SELAMA percobaan tangganya sendiri berjalan
/// (setAudioSource preload) — komit sajian menulis lebih dulu,
/// lalu komit percobaan pemenang yang membawa catatan null untuk
/// anak itu menghapusnya, dan penanda kosong sepanjang trek.
/// Penjaga epoch: tiap komit sajian menaikkan epoch monoton dan
/// dicatat per kunci; [commitAttempt] menerima potret epoch saat
/// percobaan mulai — catatan null hanya menghapus kunci yang
/// epoch sajiannya TIDAK lebih baru dari potret itu. Sajian dari
/// pembangunan sebelumnya tetap terhapus (kontrak 8097); sajian
/// yang tiba selama percobaan ini bertahan.
///
/// Ronde 8100 (lubang antar-instans, terbukti dari kode oleh
/// pemetaan 28 Nov 2026; rancangan terkunci di
/// builds/bukti-ronde-8100/RANCANG-8100.md): buku ini berkunci
/// (providerId, id) — lagu yang sama sah muncul DUA KALI dalam
/// satu antrean, dan komit dari pembangunan yang TIDAK mengganti
/// anak yang sedang berbunyi (sisipan `_childFor`, preload
/// crossfade) bisa menghapus/menimpa catatan sajian instans yang
/// berbunyi dengan catatan instans lain berkunci sama; label
/// hilang di tengah lagu dan tidak pulih sendiri. Obatnya aturan
/// komit, bukan kunci baru: komit non-pengganti untuk kunci yang
/// SEDANG berbunyi dialihkan ke simpanan tertunda (pending) FIFO
/// per kunci, lalu dipromosikan tepat saat instans berikutnya
/// berkunci itu mulai berbunyi ([promotePending], dipanggil
/// handler di corong pergantian instansnya).
class FormatWinBook {
  final Map<TrackKey, StreamInfo> _committed = {};

  /// Epoch monoton komit sajian (Ronde 8099) + epoch terakhir
  /// per kunci — dasar penjaga urutan di [commitAttempt].
  int _servingEpoch = 0;
  final Map<TrackKey, int> _servingEpochAt = {};

  /// Ronde 8100: simpanan tertunda per kunci — catatan milik
  /// instans yang BELUM berbunyi dari kunci yang sedang
  /// berbunyi, dalam urutan pasang (FIFO = urutan bunyi).
  final Map<TrackKey, List<_PendingFormat>> _pending = {};

  /// Potret epoch sajian saat ini — diambil pemanggil pada awal
  /// sebuah percobaan tangga dan diteruskan ke [commitAttempt].
  int get servingEpoch => _servingEpoch;

  /// Format terkomit untuk [key]; null = belum ada anak pemenang
  /// yang menentukan format trek ini (penanda wajib absen).
  StreamInfo? operator [](TrackKey key) => _committed[key];

  /// Jumlah catatan tertunda untuk [key] (visibilitas tes &
  /// diagnosis; bukan jalur baca label).
  int pendingLength(TrackKey key) => _pending[key]?.length ?? 0;

  /// Komit catatan satu percobaan tangga yang menang. Percobaan
  /// yang gugur tidak pernah sampai ke sini — pemanggil hanya
  /// meneruskan catatan percobaan yang `LoadLadder.run`-nya
  /// kembali dengan sukses.
  ///
  /// Ronde 8100: [replacesSoundingChild] menyatakan apakah
  /// pembangunan pemilik catatan ini MENGGANTI anak yang sedang
  /// berbunyi (bangun sumber penuh / putar crossfade) atau hanya
  /// MENAMBAH instans lain ke sumber yang hidup / pemain diam
  /// (sisipan anak / preload). Untuk komit non-pengganti,
  /// catatan yang kuncinya sama dengan [soundingKey] (kunci trek
  /// yang sedang berbunyi menurut pemanggil) TIDAK menyentuh
  /// slot tampil — ia disimpan tertunda (lihat [promotePending]).
  /// Komit pengganti membuang simpanan kunci yang ditulisnya:
  /// instans pemilik simpanan itu mati bersama sumber lamanya.
  void commitAttempt(Map<TrackKey, StreamInfo?> records,
      {int? servingEpochAtStart,
      bool replacesSoundingChild = true,
      TrackKey? soundingKey,
      String source = ''}) {
    records.forEach((key, info) {
      // Ronde 8100: catatan instans LAIN untuk kunci yang sedang
      // berbunyi — bukan milik anak yang berbunyi, jadi tidak
      // boleh menghapus/menimpa catatannya. Simpan tertunda.
      if (!replacesSoundingChild &&
          soundingKey != null &&
          key == soundingKey) {
        _pending
            .putIfAbsent(key, () => [])
            .add(_PendingFormat(info, _servingEpoch, source));
        return;
      }
      if (replacesSoundingChild) _pending.remove(key);
      if (info == null) {
        // Ronde 8099: sajian yang tiba SELAMA percobaan ini
        // (epoch lebih baru dari potret awal percobaan) milik
        // anak yang percobaan ini pasang — jangan dihapus.
        final se = _servingEpochAt[key];
        if (se != null &&
            servingEpochAtStart != null &&
            se > servingEpochAtStart) {
          return;
        }
        _committed.remove(key);
        _servingEpochAt.remove(key);
      } else {
        _committed[key] = info;
        _servingEpochAt.remove(key);
      }
    });
  }

  /// Komit format sajian nyata sebuah anak proxy untuk treknya:
  /// info utama saat byte utama mengalir, info cadangan sesudah
  /// peralihan fallback — selalu yang sedang berbunyi.
  void commitServing(TrackKey key, StreamInfo info) {
    _committed[key] = info;
    _servingEpochAt[key] = ++_servingEpoch;
  }

  /// Ronde 8100: promosikan catatan tertunda tertua untuk [key]
  /// — dipanggil tepat saat instans berikutnya berkunci itu
  /// mulai berbunyi. Mengembalikan sumber asal catatan yang
  /// DITERAPKAN (untuk log pemanggil), atau null bila tidak ada
  /// simpanan / simpanan dibuang tanpa perubahan.
  ///
  /// Aturan terapan (RANCANG-8100 §2.4): entri null dibuang
  /// tanpa perubahan bila epoch sajian kunci itu lebih baru
  /// dari potret saat entri disimpan — sajian yang tiba
  /// sesudah simpanan hanya bisa milik instans yang kini
  /// berbunyi (sajiannya sendiri yang datang awal, atau
  /// peralihan fallback instans sebelumnya yang akan digantikan
  /// sajiannya sendiri), jadi slot tampil sudah memuat
  /// kebenaran instans ini dan menghapusnya akan membunuh
  /// penanda (instans proxy yang sudah menyajikan tidak
  /// melapor ulang). Entri lain diterapkan apa adanya: null
  /// mengosongkan slot (format instans yang berbunyi belum
  /// ditentukan — sajiannya yang akan mengisi), info mengisi
  /// slot sebagai catatan bangun instans itu.
  String? promotePending(TrackKey key) {
    final queue = _pending[key];
    if (queue == null || queue.isEmpty) return null;
    final entry = queue.removeAt(0);
    if (queue.isEmpty) _pending.remove(key);
    if (entry.info == null) {
      final se = _servingEpochAt[key];
      if (se != null && se > entry.servingEpochAtStash) return null;
      _committed.remove(key);
      _servingEpochAt.remove(key);
      return entry.source;
    }
    _committed[key] = entry.info!;
    _servingEpochAt.remove(key);
    return entry.source;
  }

  /// Ronde 8100: buang SEMUA simpanan tertunda — dipanggil
  /// sesudah bangun sumber penuh terkomit (sumber lama, pemilik
  /// setiap instans bersimpanan, dibuang seluruhnya).
  void clearPending() => _pending.clear();
}

/// Satu catatan tertunda (Ronde 8100): format milik instans
/// yang belum berbunyi + potret epoch sajian global saat ia
/// disimpan + sumber komit asalnya (untuk log saat promosi).
class _PendingFormat {
  final StreamInfo? info;
  final int servingEpochAtStash;
  final String source;
  const _PendingFormat(this.info, this.servingEpochAtStash, this.source);
}
