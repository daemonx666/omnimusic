part of '../shell.dart';

extension _Sharing on _Shell {
  /// [index] is the pressed line. Null starts from the line being sung.
  void shareLyrics(Song song, int? index) {
    final lines = List<Lyric>.of(a.lyrics);
    if (lines.isEmpty) return;
    final start = index ?? Lyric.active(lines, a.lyricTime);
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => _LyricShare(
          shell: this,
          song: song,
          lines: lines,
          start: start.clamp(0, lines.length - 1),
        ),
      ),
    );
  }
}

class _LyricShare extends StatefulWidget {
  final _Shell shell;
  final Song song;
  final List<Lyric> lines;
  final int start;
  const _LyricShare({
    required this.shell,
    required this.song,
    required this.lines,
    required this.start,
  });
  @override
  State<_LyricShare> createState() => _LyricShareState();
}

class _LyricShareState extends State<_LyricShare> {
  _Shell get s => widget.shell;
  final _boundary = GlobalKey(), _shareButton = GlobalKey();
  late int start = widget.start;
  int count = 1;
  bool square = false, busy = false;
  late bool translation = s.a.translation;
  late BackdropSource source = s.a.playerLook.backdrop;

  List<Lyric> get selected =>
      widget.lines.skip(start).take(count).toList(growable: false);

  Widget _card() {
    final look = PlayerLook.resolve(s.a.skin, {
      ...s.a.playerStyle,
      'backdrop': source.name,
    });
    final c = context.omni;
    final accent = s._accent(look) ?? c.coverAccent;
    final colors = PortraitPalette.colors(c, accent);
    const shadow = [Shadow(color: PortraitPalette.textShadow, blurRadius: 14)];
    final display = s.a.skin.display;
    return SizedBox(
      width: 360,
      height: square ? 360 : 640,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _PortraitBackdrop(
            picture: s.a.pictureFor(look, widget.song),
            tint: accent,
            dim: look.dim,
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(28, square ? 26 : 64, 28, 26),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment(0, look.lyricPosition),
                    // Long lines shrink to fit instead of leaving the card.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: SizedBox(
                        width: 304,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final (i, line) in selected.indexed) ...[
                              if (i > 0) const SizedBox(height: 18),
                              Text(
                                line.text,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: colors.text,
                                  fontFamily: display,
                                  fontSize: 30 * look.lyricScale,
                                  fontWeight: FontWeight.w800,
                                  height: 1.2,
                                  shadows: shadow,
                                ),
                              ),
                              if (translation && line.translation.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(
                                    line.translation,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      color: colors.textSecondary,
                                      fontSize: 15 * look.lyricScale,
                                      height: 1.35,
                                      shadows: shadow,
                                    ),
                                  ),
                                ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  widget.song.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colors.primary,
                    fontFamily: display,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    shadows: shadow,
                  ),
                ),
                if (widget.song.artist.isNotEmpty)
                  Text(
                    widget.song.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: colors.textSecondary,
                      fontSize: 13,
                      shadows: shadow,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<Uint8List> _render() async {
    await WidgetsBinding.instance.endOfFrame;
    final target =
        _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    // 360 logical units become 1080 pixels on every screen.
    final image = await target.toImage(pixelRatio: 3);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Image unavailable');
      return data.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  String get _fileName => cleanName('${widget.song.title}.png');

  Future<void> _run(Future<void> Function(Uint8List) use) async {
    setState(() => busy = true);
    await s.guard(() async => use(await _render()));
    if (mounted) setState(() => busy = false);
  }

  Future<void> _save(Uint8List bytes) async {
    final path = await FilePicker.platform.saveFile(
      fileName: _fileName,
      bytes: bytes,
      type: FileType.custom,
      allowedExtensions: ['png'],
    );
    if (path != null) s.toast(s.t('已保存图片', 'Picture saved'));
  }

  Future<void> _share(Uint8List bytes) async {
    final folder = Directory(
      p.join((await getTemporaryDirectory()).path, 'lyric-share'),
    );
    // Only the latest picture is needed.
    if (await folder.exists()) await folder.delete(recursive: true);
    await folder.create(recursive: true);
    final file = File(p.join(folder.path, _fileName));
    await file.writeAsBytes(bytes, flush: true);
    final box = _shareButton.currentContext?.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'image/png')],
        // iPad and macOS anchor the share sheet to this rectangle.
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = s.t, last = widget.lines.length - 1;
    final preview = Center(
      child: FittedBox(
        child: MediaQuery.withNoTextScaling(
          child: RepaintBoundary(key: _boundary, child: _card()),
        ),
      ),
    );
    final controls = ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            s.icon(
              Icons.keyboard_arrow_up,
              start > 0 ? () => setState(() => start--) : null,
              t('上一句', 'Previous line'),
            ),
            Expanded(
              child: Text(
                widget.lines[start].text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ),
            s.icon(
              Icons.keyboard_arrow_down,
              start < last ? () => setState(() => start++) : null,
              t('下一句', 'Next line'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        SegmentedButton<int>(
          segments: [
            for (final n in [1, 2, 3])
              ButtonSegment(value: n, label: Text(t('$n 行', '$n'))),
          ],
          selected: {count},
          onSelectionChanged: (v) => setState(() => count = v.single),
        ),
        const SizedBox(height: 10),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('9:16')),
            ButtonSegment(value: true, label: Text('1:1')),
          ],
          selected: {square},
          onSelectionChanged: (v) => setState(() => square = v.single),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          children: [
            for (final value in BackdropSource.values)
              if (value == BackdropSource.cover ||
                  value == BackdropSource.custom && s.a.backdropImage != null ||
                  value == BackdropSource.skin && s.a.skin.background != null)
                ChoiceChip(
                  label: Text(s.backdropNames[value.name]!),
                  selected: source == value,
                  onSelected: (on) {
                    if (on) setState(() => source = value);
                  },
                ),
          ],
        ),
        if (widget.lines.any((line) => line.translation.isNotEmpty))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('包含翻译', 'Include translation')),
            value: translation,
            onChanged: (v) => setState(() => translation = v),
          ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: busy ? null : () => _run(_save),
                icon: const Icon(Icons.save_alt),
                label: Text(t('保存图片', 'Save')),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                key: _shareButton,
                onPressed: busy ? null : () => _run(_share),
                icon: const Icon(Icons.ios_share),
                label: Text(t('分享', 'Share')),
              ),
            ),
          ],
        ),
      ],
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(t('歌词分享图', 'Share lyrics')),
        actions: [
          if (s.a.lyricClips &&
              (widget.song.path != null || s.a.downloads.canClip(widget.song)))
            TextButton.icon(
              onPressed: () => Navigator.pushReplacement<void, void>(
                context,
                MaterialPageRoute(
                  fullscreenDialog: true,
                  builder: (_) => _LyricClip(
                    shell: s,
                    song: widget.song,
                    lines: widget.lines,
                    start: start,
                  ),
                ),
              ),
              icon: const Icon(Icons.movie_creation_outlined),
              label: Text(t('做成短片', 'Make a clip')),
            ),
        ],
      ),
      body: SafeArea(
        child: _EditorPanes(preview: preview, controls: controls),
      ),
    );
  }
}
