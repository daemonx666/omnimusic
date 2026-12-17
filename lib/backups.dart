part of 'workspace.dart';

extension Backups on Workspace {
  Future<Uint8List> createBackup() async {
    final name = backdrop.file;
    ({String name, Uint8List bytes})? image;
    if (name != null) {
      final file = File(p.join(_backdropFolder, safeName(name)));
      if (await file.exists()) {
        image = (name: name, bytes: await file.readAsBytes());
      }
    }
    return LibraryBackup.create(
      db,
      journal,
      collections,
      settings,
      songs,
      image: image,
    );
  }

  BackupPlan planRestore(LibraryBackup backup, RestoreMode mode) => backup.plan(
    journal,
    collections,
    {for (final song in local) song.key},
    mode,
  );

  Future<void> restoreBackup(
    LibraryBackup backup,
    RestoreMode mode, {
    required bool withSettings,
  }) async {
    await backup.restore(db, journal, mode);
    collections.rules.clear();
    collections.reduced.clear();
    await collections.load();
    looks.clear();
    await deck.reloadHistory();
    if (withSettings) {
      final image = backup.image, name = backup.imageName;
      if (image != null && name != null) {
        await Directory(_backdropFolder).create(recursive: true);
        final target = File(p.join(_backdropFolder, name));
        if (!await target.exists()) {
          await target.writeAsBytes(image, flush: true);
        }
      }
      for (final key in LibraryBackup.portableSettings) {
        if (backup.settings.containsKey(key)) {
          settings[key] = backup.settings[key];
        }
      }
      // A backup without its picture must not leave a dangling reference.
      if (backdrop.file != null &&
          !await File(p.join(_backdropFolder, safeName(backdrop.file!)))
              .exists()) {
        settings.remove('backdrop');
      }
      backdropImage = null;
      await db.put('app', 'settings', settings);
      plugins.language = lang;
      if (backup.settings.containsKey('crossfade')) {
        await deck.setCrossfade(settings['crossfade']);
      }
      if (backup.settings.containsKey('equalizer')) {
        await deck.setEqualizer(Equalizer.parse(settings['equalizer']));
      }
    }
    await loadLooks();
    await reload();
    final current = deck.current;
    if (current != null) await reloadLyrics(current);
    changed();
  }
}
