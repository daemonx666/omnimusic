part of 'workspace.dart';

typedef LookPreset = ({String name, Json style});

extension Looks on Workspace {
  Json get playerStyle => {
    if (settings['playerStyle'] is Map) ...object(settings['playerStyle']),
  };
  PlayerLook get playerLook => PlayerLook.resolve(skin, playerStyle);

  // Presets live in the same library as the player. A removed preset falls
  // back to the current player, including any per-skin adjustments.
  String get miniPreset {
    final id = settings['miniPreset'];
    return id is String &&
            (id == 'skin' || id == 'cover' || looks.containsKey(id))
        ? id
        : 'player';
  }

  PlayerLook get miniLook => switch (miniPreset) {
    'skin' => PlayerLook.resolve(skin),
    'cover' => PlayerLook.resolve(skin, {'backdrop': 'cover'}),
    'player' => playerLook,
    final id => PlayerLook.resolve(skin, looks[id]?.style),
  };

  /// Changes one choice. Null returns that field to the skin's default.
  Future<void> styleOption(String key, Object? value) async {
    final next = playerStyle;
    value == null ? next.remove(key) : next[key] = value;
    await set('playerStyle', next);
  }

  Backdrop get backdrop => Backdrop.parse(settings['backdrop']);
  String get _backdropFolder => p.join(home, 'backdrops');

  /// Copies the picture so later changes to the original have no effect.
  Future<Backdrop> importBackdrop(String path) async {
    final source = File(path);
    if (await source.length() > 16 * 1024 * 1024) {
      throw StateError(
        lang == 'zh' ? '图片不能超过 16 MB' : 'Pictures are limited to 16 MB.',
      );
    }
    final bytes = await source.readAsBytes();
    final extension = switch (bytes) {
      [0xff, 0xd8, 0xff, ...] => 'jpg',
      [0x89, 0x50, 0x4e, 0x47, ...] => 'png',
      _ => throw StateError(
        lang == 'zh' ? '只支持 JPEG 和 PNG 图片' : 'Choose a JPEG or PNG picture.',
      ),
    };
    final name = '${sha256.convert(bytes)}.$extension';
    await Directory(_backdropFolder).create(recursive: true);
    final target = File(p.join(_backdropFolder, name));
    if (!await target.exists()) await target.writeAsBytes(bytes, flush: true);
    try {
      await _prepareBackdrop(name, 0);
    } catch (_) {
      throw StateError(
        lang == 'zh'
            ? '无法读取图片，文件可能已损坏或尺寸过大'
            : 'This picture is damaged or too large to open.',
      );
    }
    return backdrop.copyWith(file: name, x: 0, y: 0, zoom: 1);
  }

  Future<String> _prepareBackdrop(String name, int blur) =>
      Skin.prepareBackground(
        p.join(_backdropFolder, safeName(name)),
        p.join(_backdropFolder, '.cache'),
        blur,
      );

  /// A display-sized copy, blurred when asked. Used by editors as well.
  Future<String> backdropPreview(Backdrop value) =>
      _prepareBackdrop(value.file!, value.blur);

  Future<void> saveBackdrop(Backdrop? value) async {
    final image = value?.file == null ? null : await backdropPreview(value!);
    backdropImage = image;
    if (value == null && playerStyle['backdrop'] == 'custom') {
      settings['playerStyle'] = playerStyle..remove('backdrop');
    }
    await set('backdrop', value?.data);
  }

  Future<void> loadLooks() async {
    for (final entry in (await db.records('looks')).entries) {
      final style = entry.value['style'];
      if (entry.value['name'] is String && style is Map) {
        looks[entry.key] = (name: entry.value['name'], style: object(style));
      }
    }
    final value = backdrop;
    if (value.file == null) return;
    try {
      backdropImage = await backdropPreview(value);
    } catch (e) {
      log('Backdrop · ${e.runtimeType}');
    }
  }

  /// The picture and crop for [look]. Null means the page has no picture.
  ({String path, Backdrop crop})? pictureFor(PlayerLook look, Song? song) {
    switch (look.backdrop) {
      case BackdropSource.custom:
        final path = backdropImage;
        if (path != null) return (path: path, crop: backdrop);
      case BackdropSource.skin:
        final path = skin.background;
        if (path != null) return (path: path, crop: skin.crop);
      case BackdropSource.cover:
        break;
    }
    final cover = song?.cover;
    return cover == null ? null : (path: cover, crop: const Backdrop(dim: 0));
  }

  Future<String> saveLook(String name, Json style) async {
    if (name.trim().isEmpty) throw const FormatException('Preset name');
    final id = uid();
    await db.put('looks', id, {'name': name.trim(), 'style': style});
    looks[id] = (name: name.trim(), style: style);
    changed();
    return id;
  }

  Future<void> removeLook(String id) async {
    await db.remove('looks', id);
    looks.remove(id);
    changed();
  }

  /// Writes a preset as an ordinary skin package.
  Future<void> exportLook(
    String parent,
    String title,
    Json style, {
    required bool picture,
    required bool fonts,
  }) async {
    final look = PlayerLook.resolve(skin, style);
    final custom = look.backdrop == BackdropSource.custom;
    final own = backdrop.file;
    await skin.export(
      parent,
      title,
      fonts: fonts,
      background: picture,
      player: {
        ...look.data,
        // Without the picture the package falls back to the track artwork.
        'backdrop': look.backdrop == BackdropSource.cover || !picture
            ? 'cover'
            : 'skin',
      },
      replacement: picture && custom && own != null
          ? (file: File(p.join(_backdropFolder, safeName(own))), crop: backdrop)
          : null,
    );
  }
}
