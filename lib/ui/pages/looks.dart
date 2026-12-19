part of '../shell.dart';

/// Puts an optional picture behind [child] without affecting its layout.
class _Framed extends StatelessWidget {
  final Widget? backdrop;
  final Widget child;
  const _Framed({required this.backdrop, required this.child});
  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      if (backdrop != null) ExcludeSemantics(child: backdrop),
      child,
    ],
  );
}

/// Soft light in the skin's accent colours behind the pages of a glass skin.
class _Ambient extends StatelessWidget {
  final Color first, second, ground;
  const _Ambient({
    required this.first,
    required this.second,
    required this.ground,
  });
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, box) {
      final w = box.maxWidth, h = box.maxHeight;
      // The two diffuse lights used to blur a screen-sized intermediate
      // texture. Paint their falloff directly, including on software GPUs.
      if (box.biggest.isEmpty) return ColoredBox(color: ground);
      Widget light(
        double x,
        double y,
        double radius,
        Color tint,
        double alpha, {
        Widget? child,
      }) {
        final spread = math.min(180.0, radius);
        final extent = radius + spread;
        return DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(x * 2 / w - 1, y * 2 / h - 1),
              radius: extent / math.min(w, h),
              colors: [
                for (final strength in [1.0, .92, .44, .08, 0.0])
                  tint.withValues(alpha: strength * alpha),
              ],
              stops: [
                0,
                (radius - spread * .72) / extent,
                radius / extent,
                (radius + spread * .72) / extent,
                1,
              ],
            ),
          ),
          child: child,
        );
      }

      return ColoredBox(
        color: ground,
        child: SizedBox.expand(
          child: light(
            w * .2,
            -h * .12 + w * .45,
            w * .45,
            first,
            .26,
            child: light(w * .9, h * .35 + w * .4, w * .4, second, .16),
          ),
        ),
      );
    },
  );
}

extension _LookEditing on _Shell {
  Future<void> editBackdrop() => guard(() async {
    var draft = a.backdrop;
    if (draft.file == null) {
      final picked = await _pickBackdrop();
      if (picked == null) return;
      draft = picked;
    }
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _BackdropEditor(shell: this, initial: draft),
      ),
    );
  });

  Future<Backdrop?> _pickBackdrop() async {
    final result = await FilePicker.platform.pickFiles(type: FileType.image);
    final path = result?.files.firstOrNull?.path;
    return path == null ? null : await a.importBackdrop(path);
  }

  Future<void> editLook(Song song) async {
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _LookEditor(shell: this, song: song),
      ),
    );
  }

  /// A static copy of the now playing page for editors.
  Widget lookPreview(Song song, PlayerLook look) {
    final portrait = look.layout == PlayerLayout.portraitLyrics;
    final colors = portrait ? PortraitPalette.colors(c, _accent(look)) : c;
    return IgnorePointer(
      child: ColoredBox(
        color: c.background,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (portrait)
              _PortraitBackdrop(
                picture: a.pictureFor(look, song),
                tint: _accent(look) ?? c.coverAccent,
                dim: look.dim,
              )
            else
              _vinylBackdrop(song, look),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 22, 20, 26),
              child: Column(
                children: [
                  text(song.title, bold: true, size: 18, color: colors.text),
                  text(song.artist, color: colors.textSecondary),
                  Expanded(
                    child: portrait
                        ? _PortraitLyrics(
                            app: a,
                            look: look,
                            colors: colors,
                            empty: t('暂无歌词', 'No lyrics available'),
                          )
                        : look.layout == PlayerLayout.artwork
                        ? _artworkContent(song, look, preview: true)
                        : _vinylContent(song, look, preview: true),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BackdropEditor extends StatefulWidget {
  final _Shell shell;
  final Backdrop initial;
  const _BackdropEditor({required this.shell, required this.initial});
  @override
  State<_BackdropEditor> createState() => _BackdropEditorState();
}

class _BackdropEditorState extends State<_BackdropEditor> {
  _Shell get s => widget.shell;
  late Backdrop draft = widget.initial;
  late bool player = s.a.playerStyle['backdrop'] == 'custom';
  String? image;
  int _request = 0;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    if (!draft.home && !player) player = true;
    unawaited(_render());
  }

  Future<void> _render() async {
    final request = ++_request;
    try {
      final path = await s.a.backdropPreview(draft);
      if (mounted && request == _request) setState(() => image = path);
    } catch (e) {
      s.a.log('Backdrop · ${e.runtimeType}');
      if (mounted && request == _request) {
        s.toast(s.t('无法处理这张图片', 'This picture could not be prepared.'));
      }
    }
  }

  void _change(Backdrop next) => setState(() => draft = next);

  Future<void> _save() async {
    setState(() => saving = true);
    await s.guard(() async {
      await s.a.saveBackdrop(draft);
      if (player) {
        await s.a.styleOption('backdrop', 'custom');
      } else if (s.a.playerStyle['backdrop'] == 'custom') {
        await s.a.styleOption('backdrop', null);
      }
      if (mounted) Navigator.pop(context);
    });
    if (mounted) setState(() => saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.omni, t = s.t;
    final preview = LayoutBuilder(
      builder: (_, box) => GestureDetector(
        // Dragging moves the focus opposite to the finger, like a photo.
        onPanUpdate: (e) => _change(
          draft.copyWith(
            x: (draft.x - e.delta.dx / box.maxWidth * 2 / draft.zoom).clamp(
              -1,
              1,
            ),
            y: (draft.y - e.delta.dy / box.maxHeight * 2 / draft.zoom).clamp(
              -1,
              1,
            ),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: ColoredBox(
            color: c.background,
            child: image == null
                ? const Center(child: CircularProgressIndicator())
                : Opacity(
                    opacity: 1 - draft.dim,
                    child: _Picture(path: image!, crop: draft),
                  ),
          ),
        ),
      ),
    );
    final controls = ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            t('拖动预览调整焦点', 'Drag the preview to move the focus'),
            style: TextStyle(color: c.textSecondary),
          ),
        ),
        _LookSlider(
          label: t('缩放', 'Zoom'),
          value: draft.zoom,
          min: 1,
          max: 4,
          onChanged: (v) => _change(draft.copyWith(zoom: v)),
        ),
        _LookSlider(
          label: t('模糊', 'Blur'),
          value: draft.blur.toDouble(),
          min: 0,
          max: 48,
          onChanged: (v) => _change(draft.copyWith(blur: v.round())),
          onChangeEnd: (_) => _render(),
        ),
        _LookSlider(
          label: t('遮罩', 'Dim'),
          value: draft.dim,
          min: 0,
          max: .9,
          onChanged: (v) => _change(draft.copyWith(dim: v)),
        ),
        SwitchListTile(
          title: Text(t('用于主界面', 'Use in the main window')),
          value: draft.home,
          // Text sits directly on the picture there. Start with enough dimming
          // to read it. The slider can still lower it.
          onChanged: (v) => _change(
            draft.copyWith(home: v, dim: v ? math.max(draft.dim, .7) : null),
          ),
        ),
        SwitchListTile(
          title: Text(t('用于播放页', 'Use on the player')),
          value: player,
          onChanged: (v) => setState(() => player = v),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: () => s.guard(() async {
                  final picked = await s._pickBackdrop();
                  if (picked == null || !mounted) return;
                  _change(picked);
                  await _render();
                }),
                child: Text(t('更换图片', 'Change picture')),
              ),
              if (s.a.backdrop.file != null)
                TextButton(
                  onPressed: () => s.guard(() async {
                    await s.a.saveBackdrop(null);
                    if (mounted) Navigator.pop(this.context);
                  }),
                  child: Text(t('撤下图片', 'Remove picture')),
                ),
            ],
          ),
        ),
      ],
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(t('自选背景', 'My background')),
        actions: [
          TextButton(
            onPressed: saving || image == null ? null : _save,
            child: Text(t('保存', 'Save')),
          ),
        ],
      ),
      body: SafeArea(
        child: _EditorPanes(preview: preview, controls: controls),
      ),
    );
  }
}

/// Preview above the controls on phones, beside them in a wide window.
class _EditorPanes extends StatelessWidget {
  final Widget preview, controls;
  const _EditorPanes({required this.preview, required this.controls});
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, box) {
      final wide = box.maxWidth >= 700;
      final framed = Padding(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: AspectRatio(aspectRatio: 9 / 16, child: preview),
        ),
      );
      return wide
          ? Row(
              children: [
                Expanded(child: framed),
                SizedBox(
                  width: math.min(420, box.maxWidth / 2),
                  child: controls,
                ),
              ],
            )
          : Column(
              children: [
                Expanded(child: framed),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: box.maxHeight * .46),
                  child: controls,
                ),
              ],
            );
    },
  );
}

class _LookSlider extends StatelessWidget {
  final String label;
  final double value, min, max;
  final ValueChanged<double> onChanged;
  final ValueChanged<double>? onChangeEnd;
  const _LookSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onChangeEnd,
  });
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Row(
      children: [
        SizedBox(width: 84, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            semanticFormatterCallback: (v) =>
                '$label ${((v - min) / (max - min) * 100).round()}%',
            onChanged: onChanged,
            onChangeEnd: onChangeEnd,
          ),
        ),
      ],
    ),
  );
}

class _LookEditor extends StatefulWidget {
  final _Shell shell;
  final Song song;
  const _LookEditor({required this.shell, required this.song});
  @override
  State<_LookEditor> createState() => _LookEditorState();
}

class _LookEditorState extends State<_LookEditor> {
  _Shell get s => widget.shell;
  late final Json original = s.a.playerStyle;
  late Json draft = s.a.playerStyle;
  bool comparing = false;

  PlayerLook _look(Json style) => PlayerLook.resolve(s.a.skin, style);

  void _put(String key, Object? value) => setState(() {
    comparing = false;
    draft = {...draft};
    value == null ? draft.remove(key) : draft[key] = value;
  });

  Widget _choices(String key, Map<String, String> names) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    child: Wrap(
      spacing: 8,
      children: [
        for (final e in {null: s.t('跟随皮肤', 'Use skin'), ...names}.entries)
          ChoiceChip(
            label: Text(e.value),
            selected: draft[key] == e.key,
            onSelected: (on) {
              if (on) _put(key, e.key);
            },
          ),
      ],
    ),
  );

  Future<void> _savePreset() => s.guard(() async {
    final name = await s.ask(s.t('预设名称', 'Preset name'));
    if (name == null) return;
    await s.a.saveLook(name, draft);
    if (mounted) setState(() {});
    s.toast(s.t('已保存预设', 'Preset saved'));
  });

  Future<void> _export() => s.guard(() async {
    final t = s.t, look = _look(draft);
    final hasPicture = switch (look.backdrop) {
      BackdropSource.custom => s.a.backdropImage != null,
      BackdropSource.skin => s.a.skin.background != null,
      BackdropSource.cover => false,
    };
    final hasFonts = (s.a.skin.data['fonts'] as Map?)?.isNotEmpty == true;
    final title = await s.ask(t('皮肤名称', 'Skin name'));
    if (title == null) return;
    // Pictures and fonts may belong to others. Ask before packaging them.
    final picture =
        hasPicture &&
        await s.confirm(
          t('包含背景图片？', 'Include the background picture?'),
          t(
            '图片会随皮肤一起分享。不包含时改用歌曲封面。',
            'The picture will be shared with the skin. Artwork is used otherwise.',
          ),
        );
    final fonts =
        hasFonts &&
        await s.confirm(
          t('包含字体文件？', 'Include font files?'),
          t(
            '请确认你有权分发这些字体。',
            'Make sure you are allowed to distribute these fonts.',
          ),
        );
    final folder = await s.pickDirectory();
    if (folder == null) return;
    await s.a.exportLook(folder, title, draft, picture: picture, fonts: fonts);
    s.toast(t('已导出', 'Exported'));
  });

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni;
    final look = _look(comparing ? original : draft);
    final portrait = _look(draft).layout == PlayerLayout.portraitLyrics;
    final shown = _look(draft);
    Widget title(String value) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
      child: Text(value, style: Theme.of(context).textTheme.titleMedium),
    );
    final preview = Semantics(
      label: comparing ? t('当前外观预览', 'Current look') : t('新外观预览', 'New look'),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: FittedBox(
          child: SizedBox(
            width: 360,
            height: 640,
            child: s.lookPreview(widget.song, look),
          ),
        ),
      ),
    );
    final options = ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        if (s.a.looks.isNotEmpty) ...[
          title(t('我的预设', 'My presets')),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 8,
              children: [
                for (final e in s.a.looks.entries)
                  InputChip(
                    label: Text(e.value.name),
                    onPressed: () => setState(() {
                      comparing = false;
                      draft = {...e.value.style};
                    }),
                    onDeleted: () => s.guard(() async {
                      if (await s.confirm(
                        t('删除预设？', 'Delete preset?'),
                        e.value.name,
                      )) {
                        await s.a.removeLook(e.key);
                        if (mounted) setState(() {});
                      }
                    }),
                  ),
              ],
            ),
          ),
        ],
        title(t('布局', 'Layout')),
        _choices('layout', s.layoutNames),
        title(t('背景', 'Background')),
        _choices('backdrop', {
          for (final e in s.backdropNames.entries)
            if (draft['backdrop'] == e.key ||
                switch (e.key) {
                  'custom' => s.a.backdropImage != null,
                  'skin' => s.a.skin.background != null,
                  _ => true,
                })
              e.key: e.value,
        }),
        _LookSlider(
          label: t('背景遮罩', 'Dim'),
          value: shown.dim,
          min: 0,
          max: .8,
          onChanged: (v) => _put('dim', v),
        ),
        _LookSlider(
          label: t('歌词字号', 'Lyric size'),
          value: shown.lyricScale,
          min: PlayerLook.scaleRange.$1,
          max: PlayerLook.scaleRange.$2,
          onChanged: (v) => _put('lyricScale', v),
        ),
        if (portrait) ...[
          _LookSlider(
            label: t('歌词位置', 'Position'),
            value: shown.lyricPosition,
            min: -1,
            max: 1,
            onChanged: (v) => _put('lyricPosition', v),
          ),
          title(t('歌词动效', 'Lyric motion')),
          _choices('lyricMotion', s.motionNames),
          if (shown.motion != LyricMotion.still)
            _LookSlider(
              label: t('动效强度', 'Strength'),
              value: shown.motionStrength,
              min: PlayerLook.strengthRange.$1,
              max: PlayerLook.strengthRange.$2,
              onChanged: (v) => _put('motionStrength', v),
            ),
        ],
        ListTile(
          title: Text(t('强调色', 'Accent color')),
          trailing: Text(
            shown.accent ?? t('跟随皮肤', 'Use skin'),
            style: TextStyle(color: c.primary),
          ),
          onTap: () async {
            final hex = await s.ask(
              '${t('强调色', 'Accent color')} · #RRGGBB',
              shown.accent ?? '#',
            );
            if (hex == null) return;
            if (!PlayerLook.isColor(hex)) {
              s.toast(t('颜色格式不正确', 'Invalid color'));
              return;
            }
            _put('accent', hex);
          },
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: draft.isEmpty
                    ? null
                    : () => setState(() {
                        comparing = false;
                        draft = {};
                      }),
                child: Text(t('恢复皮肤默认', 'Skin defaults')),
              ),
              OutlinedButton(
                onPressed: _savePreset,
                child: Text(t('存为预设', 'Save preset')),
              ),
              OutlinedButton(
                onPressed: _export,
                child: Text(t('导出为皮肤', 'Export as skin')),
              ),
            ],
          ),
        ),
      ],
    );
    // Keep the comparison in reach while the options scroll.
    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: true, label: Text(t('当前', 'Current'))),
              ButtonSegment(value: false, label: Text(t('新方案', 'New'))),
            ],
            selected: {comparing},
            onSelectionChanged: (v) => setState(() => comparing = v.single),
          ),
        ),
        Flexible(child: options),
      ],
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(t('播放外观', 'Player appearance')),
        actions: [
          TextButton(
            onPressed: () => s.guard(() async {
              await s.a.set('playerStyle', draft);
              if (mounted) Navigator.pop(this.context);
            }),
            child: Text(t('应用', 'Apply')),
          ),
        ],
      ),
      body: SafeArea(
        child: _EditorPanes(preview: preview, controls: controls),
      ),
    );
  }
}
