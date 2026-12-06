import 'dart:io';

import 'package:clai/data/app_db.dart';
import 'package:clai/domain/models.dart';
import 'package:clai/services/library_controller.dart';
import 'package:clai/services/session_vault.dart';
import 'package:clai/services/waveform.dart';
import 'package:clai/services/observability.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Track t(String id) => Track(key: TrackKey('ytmusic', id), title: 'Lagu $id',
    artistNames: 'Artis', duration: const Duration(minutes: 2), playableRef: id);

class _FailingPrefsDb extends AppDb {
  @override
  Future<T?> pref<T>(String key) async => throw StateError('pref unavailable');
}

class _FailingInitDb extends AppDb {
  @override
  Future<Set<TrackKey>> likedKeys() async =>
      throw StateError('library unavailable');

  @override
  Future<List<Map<String, Object?>>> vaultSessions() async =>
      throw StateError('vault unavailable');
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test(
    'prefOrNull logs and falls back without changing pref error semantics',
    () async {
      final db = _FailingPrefsDb();
      Observability.instance.entries.clear();

      expect(await db.prefOrNull<bool>('ui.test'), isNull);
      expect(
        Observability.instance.entries.last.kind,
        'pref-read-failed',
      );
      await expectLater(db.pref<bool>('ui.test'), throwsStateError);
    },
  );

  test(
    'fire-and-forget service loads record failures and publish empty state',
    () async {
      final db = _FailingInitDb();
      final library = LibraryController(db);
      final vault = SessionVaultService(db);
      var libraryNotifications = 0;
      var vaultNotifications = 0;
      library.addListener(() => libraryNotifications++);
      vault.addListener(() => vaultNotifications++);
      Observability.instance.entries.clear();

      await library.loadForStartup();
      await vault.loadForDisplay();

      expect(library.loaded, isTrue);
      expect(library.likedKeys, isEmpty);
      expect(library.playlists, isEmpty);
      expect(libraryNotifications, 1);
      expect(vault.loaded, isTrue);
      expect(vault.sessions, isEmpty);
      expect(vaultNotifications, 1);
      expect(
        Observability.instance.entries.map((entry) => entry.kind),
        containsAll(['library-load-failed', 'session-vault-load-failed']),
      );
      library.dispose();
      vault.dispose();
    },
  );

  test('skema v1 terbuka; suka & playlist bertahan dalam satu siklus', () async {
    final db = AppDb();
    final d = await db.openAt(':memory:');
    expect(await d.getVersion(), AppDb.schemaVersion);
    await db.setLiked(t('1'), true);
    expect(await db.isLiked(const TrackKey('ytmusic', '1')), isTrue);
    expect((await db.likedTracks()).single.id, '1');
    await db.createPlaylist('pl1', 'Uji');
    expect(await db.addToPlaylist('pl1', t('1')), isTrue);
    expect(await db.addToPlaylist('pl1', t('1')), isFalse, reason: 'duplikat ditolak tanpa izin (PRD 5.7)');
    expect(await db.addToPlaylist('pl1', t('1'), allowDuplicate: true), isTrue);
    expect(await db.playlistCount('pl1'), 2);
    await db.saveQueueSnapshot({'seeds': [], 'manual': [], 'continuation': [], 'autoplay': [], 'positionMs': 0});
    expect(await db.loadQueueSnapshot(), isNotNull);
  });

  test('pref null-safe & type-safe (perbaikan crash Sleep Resume)', () async {
    final db = AppDb();
    await db.openAt(':memory:');
    // Nilai yang disimpan SAH berupa null (setPref('sleep.last', null)
    // saat simpanan dibuang): cast lama `as T` melempar
    // "type 'Null' is not a subtype of type 'String'" — crash berulang
    // kartu Sleep Resume di logcat ronde 8038.
    await db.setPref('sleep.last', null);
    expect(await db.pref<String>('sleep.last'), isNull);
    // Tipe tak cocok dibaca sebagai "tidak ada", bukan lemparan.
    await db.setPref('campuran', 'teks');
    expect(await db.pref<String>('campuran'), 'teks');
    expect(await db.pref<int>('campuran'), isNull);
    await db.setPref('angka', 42);
    expect(await db.pref<int>('angka'), 42);
    expect(await db.pref<bool>('angka'), isNull);
    await db.close();
  });

  test('migrasi v4 → v5: tabel track_waveforms lahir, data lama utuh',
      () async {
    final dir = await Directory.systemTemp.createTemp('clai_mig');
    final path = '${dir.path}/v4.db';
    // Bangun berkas skema v4 minimal (cukup user_prefs + satu isinya).
    final v4 = await databaseFactoryFfi.openDatabase(path,
        options: OpenDatabaseOptions(
          version: 4,
          onCreate: (d, v) async {
            await d.execute(
                'CREATE TABLE user_prefs (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, schema_v INTEGER NOT NULL)');
          },
        ));
    await v4.insert('user_prefs',
        {'key': 'ui.themeDynamic', 'value_json': 'false', 'schema_v': 1});
    await v4.close();
    // Buka lewat AppDb (skema kini): migrasi berjalan berjenjang
    // (v4→v5→v6 sejak Ronde 8072), pref lama terbaca, tabel baru bisa
    // dipakai.
    final db = AppDb();
    final d = await db.openAt(path);
    expect(await d.getVersion(), AppDb.schemaVersion);
    expect(await db.pref<bool>('ui.themeDynamic'), isFalse);
    expect(await db.waveformFor(const TrackKey('ytmusic', 'x')), isNull);
    await db.saveWaveform(const TrackKey('ytmusic', 'x'),
        WaveformData.empty.withSample(0, -20));
    expect(
        (await db.waveformFor(const TrackKey('ytmusic', 'x')))
            ?.buckets[0],
        closeTo(-20, 0.001));
    await db.close();
    await dir.delete(recursive: true);
  });
}
