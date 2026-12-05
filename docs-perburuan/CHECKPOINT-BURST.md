# CHECKPOINT-BURST — Diagnosis akar dua cacat lapangan 8117 (burst skip)

Status: diagnosis kode SELESAI (semua rantai terbukti dari kode pohon
`pohon-pintu-fix`, build 8117 yang terkirim). Reproduksi bangku: lihat
bagian akhir berkas. TIDAK ada perbaikan kode di ronde ini — hanya
diagnosis + arah perbaikan terkecil.

Pohon yang dibedah: `bangku-kerja/pohon-pintu-fix/` — penanda 8117
`niat-dipulihkan-komit` ada di `lib/player/audio_handler.dart:2148`.
Mode yang relevan: CROSSFADE (log lapangan riyan: `via=crossfade`).

---

## CACAT 1 — Notif "lagu gagal diputar" untuk lagu yang di-skip pengguna sendiri

### Wadah tunggal toast + penghitung (terbukti)
String `noticeSkippedUnplayable` ("Melewatkan \"X\" — tidak dapat diputar
dari sumber") hanya diterbitkan di DUA tempat, keduanya di dalam
`_recoverFromPlayerError`, dan keduanya selalu berpasangan dengan
kenaikan penghitung gagal beruntun:
- `audio_handler.dart:6872-6873` (cabang crossfade): `_consecutiveFailures++; notices.add(l10n.noticeSkippedUnplayable(cur.title));`
- `audio_handler.dart:6989-6990` (cabang gapless): sama.

`cur` dibaca dari `engine.current` PADA SAAT pemulihan berjalan
(`audio_handler.dart:6827-6828`), bukan trek yang muatannya gagal.
Pemulihan TIDAK PERNAH memeriksa apakah kegagalan disebabkan skip
pengguna sendiri, dan tidak mengikat galat ke kunci trek penghasilnya.

### Tiga pintu masuk pemulihan yang relevan saat burst (terbukti)
1. **Galat sintetis potong pintu** — `_xfPlayCurrent` di pintunya
   (`audio_handler.dart:4513-4530`): bila `_shouldCutLadderAtDoor`
   true, invokasi PULANG TANPA MEMUAT dan menyuntikkan
   `StateError('tangga dipotong di pintu — vonis suspect segar')` ke
   `_onPlayerError`. Di pemulihan cabang crossfade
   (`audio_handler.dart:6850-6898`): `suspectHonored == true` membuat
   cabang coba-ulang DILEWATI (`attempts <= 2 && !suspectHonored`
   gugur), lalu `_honorSuspectRecovery` → `_consecutiveFailures++` +
   toast + `_xfSkipNext()` (atau berhenti-otomatis pada hitungan ke-3).
   Trek yang diumumkan "tidak dapat diputar dari sumber" bisa jadi
   TIDAK PERNAH DICOBA SAMA SEKALI — ia ditolak di pintu oleh cap yang
   ditulis trek lain beberapa detik sebelumnya.
2. **Aliran galat pemain** — `audio_handler.dart:2883-2885`: galat
   non-interupsi apa pun dari pemain aktif masuk `_onPlayerError` dan
   ditimpakan ke `engine.current` saat itu juga. Klasifier interupsi
   (`lib/core/error_describe.dart:115-120`) hanya mengenali
   `PlayerInterruptedException` (tipe atau dua substring teks); galat
   balapan lain (PlatformException/PlayerException dari setAudioSource
   yang disela invokasi saudara) diperlakukan sebagai kegagalan sumber.
3. **Galat sintetis pengawas** — watchdog macet `audio_handler.dart:2967`
   dan watchdog loading `audio_handler.dart:3110-3116`. Watchdog
   loading diberi umpan `intentToPlay: p.playing || _playIntentActive`
   dan `loadingOrBuffering: … || loadInFlight`
   (`audio_handler.dart:3095-3104`) — keduanya tetap TRUE selama burst
   yang digerakkan pengguna (skip tidak pernah membersihkan niat;
   kunci berjalan ≠ kunci terkomit selama churn), jadi burst yang
   menahan pemain di keadaan loading melewati jendela fail-fast
   (6 dtk suspect / 25 dtk normal) menembakkan galat "loading abadi"
   ke wadah yang sama. TERBUKTI menembak di sesi lapangan
   (`loading-abadi` + `player-error-xf "(watchdog loading)"`,
   02:35:05).

### Cap ditulis oleh aksi pengguna sendiri (langkah persenjataan, terbukti)
- Setiap kegagalan anak non-batal pada muat crossfade memanggil
  `_noteNetworkCap()` — `audio_handler.dart:4610-4611` di dalam
  `onRungFailed`, dieksekusi SEBELUM return-dini `isInterruptionError`
  di `:4614`. Tangga (`lib/player/load_ladder.dart:355-362`) melempar
  ulang galat batal (`_Superseded`/`DirectSuperseded`) TANPA
  `onRungFailed`, tetapi semua galat lain — termasuk setAudioSource
  yang disela invokasi saudara (PlayerInterruptedException BUKAN kelas
  batal; `isAbortError` di `audio_handler.dart:4606` hanya cocok
  `_Superseded`/`DirectSuperseded`) dan resolusi yang gagal SESUDAH
  pengguna skip menjauh (lihat Cacat 2: `stillWanted` null di jalur
  skip, jadi resolusi terbengkalai berjalan sampai selesai dan bisa
  gagal beneran) — menulis cap suspect segar 60 dtk
  (`_lastNetworkRejectAt`, `audio_handler.dart:2278-2282`; jendela di
  `networkSuspect`, `:2396-2402`).
- Skip TIDAK PERNAH menyetempel ulang niat: `_notePlayIntent` hanya
  dipanggil playTracks (`:5366`), jumpTo (`:5953`), play() (`:6084`).
  Cabang crossfade `skipToNext` (`:6468-6472`) dan `_xfSkipNext`
  (`:5227`) tidak memanggilnya. Akibatnya cap hasil burst selalu
  "sesudah stempel niat" dan penghitung gagal TIDAK direset oleh skip
  (reset hanya di `_notePlayIntent` `:2119` dan pada ganti kunci
  terkomit `:2130-2133`).

### Rantai lengkap Cacat 1 (crossfade)
Pengguna skip 5× dalam ±1 dtk → muatan-muatan burst balapan/gagal →
cap suspect ditulis (termasuk untuk muatan yang dibatalkan pengguna
sendiri) → invokasi burst berikutnya terpotong di pintu (pintu 1)
atau galat pemain/pengawas mendarat (pintu 2/3) → pemulihan
menghormati vonis suspect TANPA coba ulang → toast "tidak dapat
diputar dari sumber" + penghitung++ per trek → sesudah 3:
"Berhenti otomatis: 3 lagu gagal berturut-turut". Yang diumumkan
sebagai kegagalan sumber adalah, sebagian atau seluruhnya, skip
pengguna sendiri. Bukti lapangan pendukung: baris
`pemulihan-tanpa-tangga` di log riyan adalah log yang diterbitkan
`_honorSuspectRecovery` (`audio_handler.dart:6808-6820`) — cabang
pemulihan persis ini TERBUKTI menembak di sesinya.

### Hubungan dengan 8117
Situs toast/penghitung mendahului 8117 (era 8092), tetapi rute
tanpa-coba-ulang "suspect dihormati" (`_honorSuspectRecovery`, 8115)
dan pintu (8116) adalah yang mengubah cap hasil batal-pengguna
menjadi pengumuman kegagalan. Diff 8117 sendiri (penyalaan ulang niat
di `_resetFailuresOnCommittedKey`, `:2143-2153`) BUKAN penyebab.
Klasifikasi: lubang atribusi yang sudah ada (pemulihan tak pernah
bertanya "apakah muatan ini ditinggalkan pengguna?") yang BARU
PERSENJATAI oleh kompleks suspect/pintu 8115/8116. Bukan regresi 8117.

### Arah perbaikan terkecil (deskripsi, tanpa implementasi)
(a) Jangan menulis cap jaringan untuk kegagalan muatan yang sudah
    tidak dikehendaki: pindahkan cek interupsi/ditinggalkan ke
    SEBELUM `_noteNetworkCap()` di `onRungFailed`, dan/atau teruskan
    `stillWanted` di jalur skip agar resolusi terbengkalai berhenti
    dini dan kegagalannya terklasifikasi batal, bukan anak gugur.
(b) Ikat galat pemulihan ke kunci penghasilnya (disiplin kunci
    tertunda D1 sudah ada untuk jalur reentri, `:6763-6805`) dan
    gugurkan — tanpa toast, tanpa penghitung — galat yang kuncinya
    sudah bukan trek berjalan DAN muatannya tersupersede perintah
    pengguna yang lebih baru.
(c) Rute potong pintu tidak boleh menghasilkan toast/penghitung
    "gagal dari sumber" untuk trek yang tidak pernah dicoba; bila
    harus melewati, lewati senyap atau dengan notis berbeda yang
    tidak masuk penghitung episode.

---

## CACAT 2 — Lagu terakhir tidak berbunyi sesudah burst skip ±5×/±1 dtk

### Mekanisme M1 — Potong pintu atas trek yang didarati (terkuat; deterministik bila ada cap)
Telusuran untuk invokasi trek terakhir, dipanggil dari `_xfSkipNext`
(`audio_handler.dart:5249`, `honorDoor` bawaan true) ke
`_shouldCutLadderAtDoor` (`audio_handler.dart:2350-2393`). Keenam
konjungsi terpenuhi di tengah burst:
- honorDoor ✓ (bawaan jalur skip)
- niat ✓ — `_playIntentActive` tetap true dari sesi bermain; skip
  tidak membersihkannya (penulis false hanya jeda user `:6315-6316`,
  jeda sistem `:6294-6295`, berhenti-otomatis `:6885`/`:7002`)
- suspect ✓ — cap segar ≤60 dtk dari kegagalan anak burst (Cacat 1)
- capSesudahNiat ✓ — stempel niat = perintah putar eksplisit
  terakhir; cap burst selalu lebih baru
- subjekBerjalan ✓ — `engine.current` SUDAH trek terakhir
  (`takeNextForCrossfade` memajukannya di `_xfSkipNext:5240`)
- pemainBunyi ✗ — belum ada yang berbunyi; kunci terkomit masih
  trek lama
→ `cut=true`: invokasi pulang di `audio_handler.dart:4513-4530`
TANPA satu pun percobaan muat, menyuntikkan galat pintu ke
pemulihan; pemulihan (suspect dihormati) menolak coba ulang, lalu
menghitung gagal + toast + `_xfSkipNext()` — melompati trek
terakhir itu; bila ia trek terakhir antrean, `takeNextForCrossfade`
mengembalikan null → `noticeQueueEnded` (`:5241-5244`) dan sesi
berakhir senyap di trek yang didarati. Setiap mata rantai terbukti
dari kode. Korroborasi lapangan: `pintu-ditolak` 02:34:47 di sesi
riyan gugur HANYA pada `niat=false` (masukan lain persis konfigurasi
ini, termasuk capSesudahNiat=true); pada burst tanpa
berhenti-otomatis sebelumnya, niat tetap true dan masukan yang sama
MEMOTONG. Baris `pemulihan-tanpa-tangga` 02:35:05 membuktikan
pemulihan suspect-dihormati menembak di sesi itu.

### Mekanisme M2 — Konkurensi tanpa disiplin generasi di jalur skip crossfade (kuat; struktural)
- Klaim generasi `++_playGen` di `skipToNext` diletakkan SESUDAH
  return-dini crossfade (`audio_handler.dart:6468-6478`; komentar
  8057 menyatakan penempatan itu disengaja "agar jalur xf tidak
  berubah"). `_xfSkipNext` memanggil `_xfPlayCurrent(next)` TANPA
  argumen gen (`:5249`).
- Di `_xfPlayCurrent`, supersesi = `gen != _playGen ||
  pinnedGen != _playGen || player != _activePlayer`
  (`:4535-4539`). Dengan gen==null, pinnedGen identik untuk semua
  invokasi burst (`_playGen` tidak pernah bergerak di jalur ini),
  dan objek pemain aktif yang sama, `superseded()` TIDAK PERNAH
  bisa true selama burst; `stillWanted` yang diteruskan ke
  `childFor` pun null dengan alasan yang sama (`:4592`).
- Akibatnya semua invokasi burst menjalankan tangganya bersamaan
  dan berkomit dalam urutan SELESAI-RESOLUSI, bukan urutan tekan,
  pada pemain bersama (setAudioSource di dalam closure percobaan
  `:4594-4602`; play() tak ter-await sesudahnya). Komit trek yang
  didarati bisa ditimpa invokasi basi yang resolusinya selesai
  belakangan, atau setAudioSource-nya disela invokasi saudara — dan
  TIDAK ADA komponen yang menerbitkan ulang putar untuk trek yang
  didarati sesudahnya (tiap invokasi merasa pemilik pemain;
  satu-satunya jaring adalah pengawas/pemulihan, yang bermuara ke
  wadah Cacat 1). M2 sendiri cukup untuk membungkam trek terakhir
  tanpa cap apa pun, dan M2 pula yang memproduksi kegagalan anak
  yang mempersenjatai M1. TERBUKTI sebagai sifat struktural kode;
  interleaving persis di burst riyan BELUM terbukti tanpa log bangku.

### Mekanisme M3 — Konversi oleh watchdog loading (penyerta; terbukti menembak di lapangan)
Bila trek yang didarati tertinggal dalam keadaan loading (karena M2
meninggalkan sumber setengah terpasang, atau muatannya sendiri
lambat), watchdog loading — diberi umpan niat + loadInFlight
(`:3095-3104`), keduanya true — menembakkan 'loading abadi' ke
pemulihan (`:3110-3116`), yang menghitungnya sebagai kegagalan trek
itu dan melompat/berhenti alih-alih menunggu atau menggerakkan
ulang muatannya. Di sesi lapangan ini menembak untuk "Mesra Konco"
(loading-abadi 02:35:05, posisi 8394 ms macet 6 dtk — fail-fast 6
dtk karena suspect segar). Tidak wajib ada untuk Cacat 2, tetapi
mengubah keterdamparan akibat M2 menjadi luaran terminal yang sama.

### Bukti bangku yang membedakan M1/M2/M3
Baca urutan Log insiden dari satu lari burst:
- Trek terakhir memuat entri `tangga-dipotong-di-pintu` → M1 menembak.
- Trek terakhir berkomit (sumber terpasang) lalu komit trek basi /
  entri `crossfade-tangga-gagal` SESUDAH awal trek terakhir → M2.
- `loading-abadi` menyebut trek terakhir → M3 ikut serta.
Lari kontrol dengan fixture resolusi instan selalu-sukses (tanpa
cap) mengisolasi M2; lari dengan satu trek awal gagal-keras (cap
bersenjata) + sisanya instan mengisolasi M1 (trek terakhir
terpotong deterministik).

### Hubungan dengan 8117
M2 sudah ada sebelum 8117 (jalur skip xf tidak pernah punya disiplin
generasi; 8054 menambah gen hanya untuk putar eksplisit, 8057
sengaja membiarkan skip xf tanpa klaim). M1 baru bersenjata oleh
pintu 8116 + pemulihan suspect 8115. Penyalaan ulang niat 8117 tidak
ikut serta (prasyaratnya — komit kunci berjalan saat sebab==autoStop
— tidak muncul di tengah burst; `pintu-ditolak` pertama di lapangan
menunjukkan niat=false bertahan karena komit yang memenuhi syarat
tidak terjadi). Klasifikasi: Cacat 2 = lubang konkurensi lama (M2) +
penolakan deterministik baru (M1). Bukan regresi dari diff 8117.

### Arah perbaikan terkecil (deskripsi, tanpa implementasi)
(a) Beri jalur skip crossfade disiplin generasi yang sama dengan
    gapless: klaim `++_playGen` di `skipToNext` SEBELUM cabang xf
    (atau di dalam `_xfSkipNext`) dan teruskan gen ke
    `_xfPlayCurrent`, agar invokasi burst basi gugur di titik komit
    yang sudah ada dan `stillWanted` menghentikan resolusinya.
(b) Higiene pintu untuk navigasi pengguna: potong pintu di tengah
    burst / untuk trek yang baru didarati pengguna tidak boleh
    masuk wadah kegagalan — atau cap tidak boleh ditulis oleh
    muatan milik perintah pengguna yang sudah tersupersede
    (perbaikan yang sama dengan Cacat 1a).
(c) Serialkan penanganan skip xf (rantai future seperti `_chain`
    di `audio_handler.dart:2592` yang dipakai di tempat lain) agar
    pasangan takeNext/play tidak bisa saling menyela.

---

## Spesifikasi bangku burst (untuk lari pembuktian/pasca-perbaikan)
- Mode crossfade; playlist ≥6 trek daring (ytmusic); dua varian
  fixture: (i) semua resolusi instan-sukses; (ii) trek ke-2
  gagal-keras di resolusi (cap bersenjata), sisanya instan-sukses.
- Dorong 5× skip berjarak 200 ms, berakhir TEPAT di trek terakhir.
- Aseri: (1) trek terakhir berbunyi dalam batas waktu yang
  ditetapkan; (2) NOL `noticeSkippedUnplayable` untuk trek mana pun
  yang dilewati pengguna; (3) `_consecutiveFailures` tidak berubah
  oleh burst; (4) tidak ada `tangga-dipotong-di-pintu` untuk trek
  yang didarati; (5) Log insiden lengkap + waktu dinding per tekanan
  terekam untuk adjudikasi M1/M2/M3.

## Status reproduksi bangku
PC utama HIDUP (SSH terjawab, DESKTOP-O97OFQO), tetapi bangku burst
TIDAK dijalankan ronde ini: AVD bangku pintu (emulator-5576) mati —
satu-satunya emulator yang menyala adalah emulator-5562 milik
workstream lain (tidak disentuh, sesuai aturan isolasi). Menyalakan
formasi penuh (AVD 5576 lewat task interaktif + sesi playlist daring
mode crossfade + fixture trek gagal + penggerak skip bertempo) adalah
operasi sebesar bangku Fase D, bukan tambahan terbatas; sesuai brief,
yang diserahkan adalah diagnosis kode di atas + spesifikasi bangku
burst di atasnya. Interleaving persis M2 dan penembakan M1 pada burst
nyata berlabel BELUM TERBUKTI sampai lari bangku itu dijalankan;
rantai kode kedua mekanisme terbukti penuh.
