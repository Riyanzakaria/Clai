import 'package:flutter_test/flutter_test.dart';

import 'package:clai/domain/models.dart';
import 'package:clai/player/format_win_book.dart';

/// Ronde 8100 — penanda kualitas antar-INSTANS (rancangan
/// terkunci: builds/bukti-ronde-8100/RANCANG-8100.md).
///
/// Cacat terbukti (pemetaan kode 28 Nov 2026): buku format
/// berkunci (providerId, id) — lagu yang sama sah muncul dua
/// kali dalam satu antrean. Instans pertama berbunyi via proxy
/// (komit sajian menulis label), lalu instans kedua berkunci
/// sama dibangun oleh pembangunan yang TIDAK mengganti anak
/// yang berbunyi (sisipan _childFor / preload crossfade):
/// komit null-nya menghapus label di tengah lagu, dan label
/// tidak pulih sendiri.
///
/// Kontrak yang dikunci di sini (tingkat buku + protokol pintu
/// handler, pola tes 8097):
/// - Komit non-pengganti untuk kunci yang SEDANG berbunyi
///   dialihkan ke simpanan tertunda — slot tampil tidak
///   disentuh (tidak dihapus, tidak ditimpa).
/// - Promosi (instans berikutnya mulai berbunyi) menerapkan
///   simpanan tertua: info = kebenaran instans itu; null =
///   format belum ditentukan sampai sajiannya — KECUALI sajian
///   yang lebih baru dari simpanan sudah menulis slot, maka
///   entri null dibuang (penanda tidak boleh mati).
/// - Komit pengganti berperilaku persis 8097/8099 (penjaga
///   epoch utuh) dan membuang simpanan kunci yang ditulisnya.
void main() {
  const trackX = Track(
    key: TrackKey('ytmusic', 'lagu-x'),
    title: 'Lagu X',
    artistNames: 'Penyanyi',
    playableRef: 'lagu-x',
  );
  const trackY = Track(
    key: TrackKey('ytmusic', 'lagu-y'),
    title: 'Lagu Y',
    artistNames: 'Penyanyi',
    playableRef: 'lagu-y',
  );

  StreamInfo opusInfo() => StreamInfo(
        url: 'https://contoh/adaptif',
        mimeType: 'audio/webm',
        bitrate: 151000,
        itag: 251,
        codec: 'opus',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  StreamInfo muxedInfo() => StreamInfo(
        url: 'https://contoh/muxed',
        mimeType: 'video/mp4',
        bitrate: 152000,
        itag: 18,
        codec: 'avc1.42001E, mp4a.40.2',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );

  String? labelOf(FormatWinBook book, Track t) => formatLabelForPlayback(
        downloaded: false,
        downloadFormat: null,
        streamInfo: book[t.key],
      );

  group('pengalihan: komit instans lain tidak menyentuh yang berbunyi', () {
    test(
        'kasus brief 1: sajian proxy berbunyi + komit anak-terpasang '
        'berkunci sama berisi null → label BERTAHAN, catatan tertunda',
        () {
      final book = FormatWinBook();
      // Instans pertama berbunyi via proxy: sajiannya menulis label.
      book.commitServing(trackX.key, opusInfo());
      expect(labelOf(book, trackX), 'Opus · 151 kbps');

      // Instans kedua dibangun _childFor (non-pengganti) selagi
      // instans pertama berbunyi: anak proxy melaporkan null.
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );

      expect(labelOf(book, trackX), 'Opus · 151 kbps',
          reason: 'label instans yang berbunyi tidak boleh terhapus '
              'oleh komit instans lain berkunci sama');
      expect(book.pendingLength(trackX.key), 1,
          reason: 'catatan instans kedua harus tersimpan tertunda');
    });

    test(
        'kasus brief 2: varian preload crossfade berkunci sama → '
        'label bertahan', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());

      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'preload',
      );

      expect(labelOf(book, trackX), 'Opus · 151 kbps');
      expect(book.pendingLength(trackX.key), 1);
    });

    test(
        'kasus brief 3: sisipan URI berkunci sama → label sajian '
        'TIDAK tertimpa kebenaran instans belum-berbunyi', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());

      // Anak sisipan URI membawa info resolusinya sendiri.
      book.commitAttempt(
        {trackX.key: muxedInfo()},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );

      expect(labelOf(book, trackX), 'Opus · 151 kbps',
          reason: 'yang tampil harus format instans yang BERBUNYI, '
              'bukan instans yang baru terpasang');
      expect(book.pendingLength(trackX.key), 1);
    });

    test(
        'kunci BERBEDA dari yang berbunyi tidak dialihkan — komit '
        'non-pengganti berlaku seperti hari ini', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt({trackY.key: opusInfo()}); // pengganti: Y terisi
      expect(labelOf(book, trackY), 'Opus · 151 kbps');

      book.commitAttempt(
        {trackY.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key, // yang berbunyi X, bukan Y
        source: 'anak-terpasang',
      );

      expect(book[trackY.key], isNull,
          reason: 'kunci yang tidak sedang berbunyi tetap tunduk '
              'pada aturan lama (null menghapus)');
      expect(book.pendingLength(trackY.key), 0);
      expect(labelOf(book, trackX), 'Opus · 151 kbps');
    });

    test(
        'soundingKey null (tidak ada yang berbunyi) → tidak ada '
        'pengalihan, perilaku lama persis', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());

      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: null,
        source: 'anak-terpasang',
      );

      expect(book[trackX.key], isNull);
      expect(book.pendingLength(trackX.key), 0);
    });
  });

  group('promosi: instans kedua mengambil alih saat gilirannya tiba', () {
    test(
        'instans kedua proxy: promosi null mengosongkan slot, lalu '
        'sajian instans kedua yang mengisi', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo()); // instans 1 berbunyi
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );

      // Antrean mencapai instans kedua (proxy): promosi.
      final origin = book.promotePending(trackX.key);
      expect(origin, 'anak-terpasang');
      expect(book[trackX.key], isNull,
          reason: 'format instans kedua belum ditentukan — label '
              'instans pertama tidak boleh menempel padanya');
      expect(book.pendingLength(trackX.key), 0);

      // Sajian instans kedua tiba (mis. fallback muxed-nya).
      book.commitServing(trackX.key, muxedInfo());
      expect(labelOf(book, trackX), 'AAC · 152 kbps');
    });

    test(
        'instans kedua URI: promosi menerapkan info bangunnya — '
        'label menjadi milik instans yang berbunyi', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt(
        {trackX.key: muxedInfo()},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );

      final origin = book.promotePending(trackX.key);
      expect(origin, 'anak-terpasang');
      expect(labelOf(book, trackX), 'AAC · 152 kbps');
    });

    test(
        'sajian AWAL instans kedua: entri null tertunda DIBUANG '
        'saat promosi — label sajian instans yang berbunyi '
        'bertahan', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo()); // instans 1, epoch 1
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      ); // tersimpan dengan potret epoch 1
      // Pemain memuat-awal instans kedua: sajiannya tiba lebih
      // dulu (epoch 2) — kebenaran instans yang akan berbunyi.
      book.commitServing(trackX.key, muxedInfo());

      final origin = book.promotePending(trackX.key);
      expect(origin, isNull,
          reason: 'entri null harus dibuang: slot sudah memuat '
              'sajian instans yang kini berbunyi');
      expect(labelOf(book, trackX), 'AAC · 152 kbps',
          reason: 'menerapkan null di sini membunuh penanda — '
              'instans proxy yang sudah menyajikan tidak melapor '
              'ulang');
    });

    test('FIFO: dua simpanan diterapkan berurutan sesuai urutan pasang',
        () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );
      book.commitAttempt(
        {trackX.key: muxedInfo()},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'preload',
      );
      expect(book.pendingLength(trackX.key), 2);

      // Instans kedua berbunyi: entri tertua (null) lebih dulu.
      expect(book.promotePending(trackX.key), 'anak-terpasang');
      expect(book[trackX.key], isNull);
      // Instans ketiga berbunyi: entri berikutnya (info muxed).
      expect(book.promotePending(trackX.key), 'preload');
      expect(labelOf(book, trackX), 'AAC · 152 kbps');
      expect(book.promotePending(trackX.key), isNull);
    });

    test('promosi tanpa simpanan = no-op', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      expect(book.promotePending(trackX.key), isNull);
      expect(labelOf(book, trackX), 'Opus · 151 kbps');
    });
  });

  group('regresi 8097/8099: komit pengganti tidak berubah', () {
    test(
        'kasus 8099 tetap tertutup: sajian SELAMA pembangunan yang '
        'sama bertahan dari komit null penggantinya', () {
      final book = FormatWinBook();
      // Potret diambil saat percobaan tangga mulai.
      final epochAtStart = book.servingEpoch;
      // Anak proxy menyajikan di tengah pembangunan yang sama.
      book.commitServing(trackX.key, opusInfo());
      // Komit percobaan pemenang membawa null untuk anak itu.
      book.commitAttempt(
        {trackX.key: null},
        servingEpochAtStart: epochAtStart,
      );
      expect(labelOf(book, trackX), 'Opus · 151 kbps');
    });

    test(
        'sajian dari pembangunan SEBELUMNYA tetap terhapus oleh '
        'komit null pengganti (kontrak 8097)', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      // Potret diambil SESUDAH sajian lama tercatat.
      final epochAtStart = book.servingEpoch;
      book.commitAttempt(
        {trackX.key: null},
        servingEpochAtStart: epochAtStart,
      );
      expect(book[trackX.key], isNull);
    });

    test(
        'pembangunan pengganti memang mengganti label treknya '
        '(kasus sah 8097)', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt({trackX.key: muxedInfo()});
      expect(labelOf(book, trackX), 'AAC · 152 kbps');
    });

    test(
        'komit pengganti MEMBUANG simpanan kunci yang ditulisnya '
        '(instans pemilik simpanan mati bersama sumber lama)', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );
      expect(book.pendingLength(trackX.key), 1);

      book.commitAttempt({trackX.key: muxedInfo()}); // bangun pengganti
      expect(labelOf(book, trackX), 'AAC · 152 kbps');
      expect(book.pendingLength(trackX.key), 0);
      expect(book.promotePending(trackX.key), isNull);
    });

    test('clearPending membersihkan simpanan semua kunci', () {
      final book = FormatWinBook();
      book.commitServing(trackX.key, opusInfo());
      book.commitAttempt(
        {trackX.key: null},
        replacesSoundingChild: false,
        soundingKey: trackX.key,
        source: 'anak-terpasang',
      );
      book.commitServing(trackY.key, opusInfo());
      book.commitAttempt(
        {trackY.key: null},
        replacesSoundingChild: false,
        soundingKey: trackY.key,
        source: 'preload',
      );
      expect(book.pendingLength(trackX.key), 1);
      expect(book.pendingLength(trackY.key), 1);

      book.clearPending();
      expect(book.pendingLength(trackX.key), 0);
      expect(book.pendingLength(trackY.key), 0);
      // Slot tampil tidak ikut disentuh clearPending.
      expect(labelOf(book, trackX), 'Opus · 151 kbps');
      expect(labelOf(book, trackY), 'Opus · 151 kbps');
    });
  });
}
