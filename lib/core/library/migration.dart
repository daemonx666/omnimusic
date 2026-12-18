import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'scanner.dart';

/// Members-only downloads that the other players encrypt. They are counted so
/// people know why those songs are missing. Their contents are never read.
const encryptedExtensions = {
  '.ncm',
  '.qmc0',
  '.qmc2',
  '.qmc3',
  '.qmc4',
  '.qmc6',
  '.qmc8',
  '.qmcflac',
  '.qmcogg',
  '.tkm',
  '.mflac',
  '.mflac0',
  '.mgg',
  '.mgg0',
  '.mgg1',
  '.mmp4',
  '.bkcmp3',
  '.bkcflac',
  '.kgm',
  '.kgma',
  '.vpr',
  '.kwm',
  '.uc!',
};

bool isEncrypted(String path) =>
    encryptedExtensions.contains(p.extension(path).toLowerCase());

/// Which player a folder name belongs to, if any.
String? playerOf(String name) {
  final n = name.toLowerCase().replaceAll(RegExp(r'[\s_\-.]'), '');
  if (n.contains('netease') || n.contains('cloudmusic') || n.contains('网易云')) {
    return 'netease';
  }
  if (n.contains('qqmusic') || n.contains('qq音乐')) return 'qq';
  if (n.contains('kugou') || n.contains('kgmusic') || n.contains('酷狗')) {
    return 'kugou';
  }
  if (n.contains('kuwo') || n.contains('酷我')) return 'kuwo';
  return null;
}

class PlayerFolder {
  final String path, player;
  final int songs, encrypted;
  final bool truncated;
  const PlayerFolder(
    this.path,
    this.player,
    this.songs,
    this.encrypted, {
    this.truncated = false,
  });
}

/// Folders to look in: music, documents and downloads in the home folder, and
/// the root of each drive or mounted volume.
List<String> migrationBases(String home) {
  final bases = <String>[
    for (final name in ['Music', 'Documents', 'Downloads', '音乐', '文档', '下载'])
      p.join(home, name),
    home,
  ];
  if (Platform.isWindows) {
    for (final letter in 'CDEFGHIJKLMNOPQRSTUVWXYZ'.split('')) {
      bases.add('$letter:\\');
    }
  } else if (Platform.isMacOS) {
    try {
      bases.addAll(
        Directory('/Volumes')
            .listSync()
            .whereType<Directory>()
            .map((d) => d.path),
      );
    } on FileSystemException {
      // No mounted volumes to read.
    }
  } else if (Platform.isLinux) {
    for (final mount in ['/media', '/mnt']) {
      try {
        bases.addAll(
          Directory(mount).listSync().whereType<Directory>().map((d) => d.path),
        );
      } on FileSystemException {
        // Not present.
      }
    }
  }
  return bases;
}

/// Looks two levels below each base for the other players' folders and counts
/// what each holds. Reads names only, at most [limit] entries per folder.
Future<List<PlayerFolder>> findPlayerFolders(
  List<String> bases, {
  int depth = 2,
  int limit = 50000,
}) => Isolate.run(() => _find(bases, depth, limit));

List<PlayerFolder> _find(List<String> bases, int depth, int limit) {
  final found = <String, PlayerFolder>{};
  void visit(Directory dir, int level) {
    List<FileSystemEntity> items;
    try {
      items = dir.listSync(followLinks: false);
    } on FileSystemException {
      return;
    }
    for (final item in items) {
      if (item is! Directory) continue;
      final name = p.basename(item.path);
      if (name.startsWith('.') || name == 'node_modules') continue;
      final player = playerOf(name);
      if (player != null) {
        final path = p.normalize(item.absolute.path);
        // A folder inside one already found is part of it.
        if (found.keys.any((f) => p.isWithin(f, path) || f == path)) continue;
        found.removeWhere((f, _) => p.isWithin(path, f));
        found[path] = _count(path, player, limit);
      } else if (level < depth) {
        visit(item, level + 1);
      }
    }
  }

  for (final base in bases.toSet()) {
    final dir = Directory(base);
    if (dir.existsSync()) visit(dir, 1);
  }
  final list = found.values.where((f) => f.songs + f.encrypted > 0).toList()
    ..sort((a, b) => (b.songs + b.encrypted).compareTo(a.songs + a.encrypted));
  return list;
}

PlayerFolder _count(String path, String player, int limit) {
  var songs = 0, encrypted = 0, seen = 0;
  var truncated = false;
  try {
    for (final item in Directory(
      path,
    ).listSync(recursive: true, followLinks: false)) {
      if (++seen > limit) {
        truncated = true;
        break;
      }
      if (item is! File) continue;
      final ext = p.extension(item.path).toLowerCase();
      if (audioExtensions.contains(ext)) {
        songs++;
      } else if (encryptedExtensions.contains(ext)) {
        encrypted++;
      }
    }
  } on FileSystemException {
    truncated = true;
  }
  return PlayerFolder(path, player, songs, encrypted, truncated: truncated);
}
