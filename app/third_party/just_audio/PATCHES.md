# Tambalan Clai atas just_audio 0.10.6 (vendored)

Paket ini adalah salinan just_audio **0.10.6** dari pub.dev
(sha256 arsip `e60aa97b233ddea025e13dfac59195207f528fa5e9e4a4a49a8c0766701e5fe6`),
dipasang sebagai `dependency_overrides` path di `pubspec.yaml` aplikasi.
Folder `example/` dan `test/` milik paket tidak disalin (tidak dipakai
aplikasi). Selain tambalan di bawah, seluruh isi IDENTIK dengan
upstream — jangan mengubah berkas lain di sini tanpa mencatatnya di
dokumen ini.

## Tambalan 1 — Ronde 8098: sebab natif galat pemain menyeberang ke Dart

**Berkas:** `android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java`
(`onPlayerError` + metode baru `describeNativeError` + satu impor
`androidx.media3.datasource.HttpDataSource`).

**Masalah (bedah adaptif, `builds/bukti-bedah-adaptif/BEDAH-ADAPTIF.md`):**
upstream `onPlayerError` memanggil
`sendError(exoError.type, exoError.getMessage(), …)` — yang sampai ke
Dart hanya kode keluarga lama (0 = TYPE_SOURCE) dan pesan generik
("Source error"). Kode media3 (`PlaybackException.errorCode`, seri
1000–6000, mis. 2004 ERROR_CODE_IO_BAD_HTTP_STATUS) dan rantai penyebab
fisiknya (mis. `InvalidResponseCodeException` berstatus HTTP) hanya
ditulis ke Log.e — tidak pernah meninggalkan logcat proses. Akibatnya
seluruh 42 entri historis `tangga-muat-gagal` di log insiden aplikasi
identik dan buta: kegagalan muat anak tangga tidak bisa dibedakan
antara 403 tepi, koneksi tereset, dan timeout. Upstream sendiri
menandai celah ini dengan komentar `// TODO: send both errorCode and
type`, dan 0.10.6 adalah versi terbaru di pub.dev (dicek 28 Nov 2026)
— tidak ada versi upstream yang memperbaikinya, jadi tambalan lokal
adalah satu-satunya jalur.

**Perubahan:** kode galat yang dikirim ke Dart TIDAK berubah sama
sekali (tetap nilai `type` upstream untuk keluarga ExoPlayback, tetap
`errorCode` untuk keluarga PlaybackException lain) — semantik
`PlayerException.code` di sisi aplikasi utuh. Yang berubah hanya
PESAN: ditambah satu segmen di akhir,
` | natif: media3=<kode> (<nama kode>), sebab=<rantai penyebab>`,
dengan rantai penyebab dibatasi 4 tingkat, pesan per tingkat ≤120
karakter, dan status HTTP ditulis eksplisit sebagai `(HTTP <kode>)`
bila penyebabnya `HttpDataSource.InvalidResponseCodeException`.

**Konsumen:** `lib/core/error_describe.dart`
(`extractNativeCause`) mengekstrak segmen `natif: …` dari pesan
PlayerException ke entri log insiden tangga (`tangga-muat-gagal` dkk.)
agar kegagalan berikutnya — termasuk di HP pemilik — tercatat dengan
sebab aslinya di Diagnosis.

**Cara memperbarui:** bila upstream merilis versi yang mengirim
errorCode + type (TODO di atas selesai), hapus folder ini +
`dependency_overrides` dan naikkan versi di `pubspec.yaml` seperti
biasa; uji regresi yang relevan: `test/error_describe_test.dart` dan
tes regresi.

## Tambalan 2 — Sebarkan galat aliran di `_proxyHandlerForSource`

**Berkas:** `lib/just_audio.dart` (`_proxyHandlerForSource`).

**Masalah:** `stream.listen` di `_proxyHandlerForSource` sebelumnya menelan
`onError: (e, st) {}` tanpa membatalkan langganan atau meneruskan galat
ke `completer`/`request.response`, sehingga kegagalan aliran sumber di
tengah permintaan rentang dapat menggantung atau menutup respons seolah
selesai normal.

**Perubahan:** `onError` melengkapi `completer` dengan galat (`cancelOnError:
true`), dan blok `try/catch` meneruskan galat ke `request.response.addError`
lalu menutup respons dengan aman.

## Tambalan 3 — Teruskan `seek` saat `ProcessingState.loading`

**Berkas:** `lib/just_audio.dart` (`AudioPlayer.seek`) dan `android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java` (`AudioPlayer.seek`).

**Masalah:** `seek(position, index: index)` sebelumnya langsung `return` saat `processingState == ProcessingState.loading`, dan memanggil `_pluginLoadRequest?.resetInitialSeekValues()`. Ketika pengguna menekan Prev tepat sesudah Next di mode gapless (sementara anak baru masih menyiapkan) atau menggeser bilah seek saat muat berlangsung, `seekToPrevious()` / `seek()` terbuang diam-diam tanpa galat.

**Perubahan:** Pada `ProcessingState.loading`, `_pluginLoadRequest` memperbarui `initialIndex`/`initialPosition` bila muat platform belum berjalan, `prevPlaybackEvent` ikut menyinkronkan `currentIndex`, dan perintah tetap diteruskan ke platform bila aktif (`player.seekTo(windowIndex, position)` di `AudioPlayer.java`, mempertahankan `ProcessingState.idle` tetap no-op).

## Tambalan 4 — Mode jaga jaringan ExoPlayer (`C.WAKE_MODE_NETWORK`)

**Berkas:** `android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java` (`ensurePlayerInitialized`).

**Perubahan:** Menyetel `builder.setWakeMode(C.WAKE_MODE_NETWORK)` agar ExoPlayer memegang `PowerManager.WakeLock` + `WifiManager.WifiLock` selama memutar/memuat di latar saat layar mati (`android.permission.WAKE_LOCK` sudah dideklarasikan di `AndroidManifest.xml`).

## Tambalan 5 — Batas waktu sambung & baca eksplisit (`DefaultHttpDataSource.Factory`)

**Berkas:** `android/src/main/java/com/ryanheise/just_audio/AudioPlayer.java` (`buildDataSourceFactory`).

**Perubahan:** Menyetel `setConnectTimeoutMs(10_000)` dan `setReadTimeoutMs(15_000)` pada `DefaultHttpDataSource.Factory` agar soket HTTP langsung yang macet pada jaringan terdegradasi putus deterministik alih-alih menggantung lama di latar.
