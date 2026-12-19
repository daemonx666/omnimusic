part of '../shell.dart';

/// Draws one moment of a lyric clip on a 360 by 640 canvas, above the
/// backdrop. The preview and every exported frame use the same drawing.
class _ClipScene {
  static const size = Size(360, 640), width = 304.0, change = 280;
  final List<Lyric> lines;
  final int first, last;
  final ClipRange range;
  final int offset;
  final String title, artist;
  final OmniColors colors;
  final PlayerLook look;
  final String? font;
  final bool translation;
  final _layouts = <(int, bool, bool), TextPainter>{};

  _ClipScene({
    required this.lines,
    required this.first,
    required this.last,
    required this.range,
    required this.offset,
    required this.title,
    required this.artist,
    required this.colors,
    required this.look,
    required this.font,
    required this.translation,
  });

  static const _shadow = [
    Shadow(color: PortraitPalette.textShadow, blurRadius: 14),
  ];

  TextPainter _text(
    String text, {
    required double size,
    required Color color,
    FontWeight weight = FontWeight.w400,
    bool display = false,
    bool shadow = true,
    int? maxLines,
  }) => TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(
        color: color,
        fontFamily: display ? font : null,
        fontSize: size,
        fontWeight: weight,
        height: 1.2,
        shadows: shadow ? _shadow : null,
      ),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
    maxLines: maxLines,
    ellipsis: maxLines == null ? null : '…',
  )..layout(minWidth: width, maxWidth: width);

  /// The sung line in [lit] colours or waiting, and its neighbours.
  TextPainter _line(int index, {required bool current, bool lit = false}) =>
      _layouts.putIfAbsent(
        (index, current, lit),
        () => _text(
          lines[index].text,
          size: (current ? 30 : 19) * look.lyricScale,
          color: lit
              ? colors.primary
              : current
              ? colors.text
              : colors.textSecondary,
          weight: current ? FontWeight.w800 : FontWeight.w600,
          display: true,
          // The waiting text below already casts the shadow.
          shadow: !lit,
        ),
      );

  late final _translations = {
    for (int i = first; i <= last; i++)
      if (translation && lines[i].translation.isNotEmpty)
        i: _text(
          lines[i].translation,
          size: 15 * look.lyricScale,
          color: colors.textSecondary,
        ),
  };
  late final _title = _text(
    title,
    size: 16,
    color: colors.primary,
    weight: FontWeight.w700,
    display: true,
    maxLines: 1,
  );
  late final _artist = _text(
    artist,
    size: 13,
    color: colors.textSecondary,
    maxLines: 1,
  );

  /// [elapsed] counts from the start of the clip.
  void paint(Canvas canvas, int elapsed) {
    final time = range.start + elapsed - offset;
    final index = Lyric.active(lines, time).clamp(first, last);
    final line = lines[index];
    // The new line rises into place.
    final rise = Curves.easeOutCubic.transform(
      ((time - line.ms) / change).clamp(0.0, 1.0),
    );
    final current = _line(index, current: true);
    final below = _translations[index];
    final height = current.height + (below == null ? 0 : below.height + 8);
    final middle = size.height * (.5 + look.lyricPosition * .32);
    var top = middle - height / 2 + (1 - rise) * 26;
    final left = (size.width - width) / 2;
    canvas.save();
    if (index > first) {
      final previous = _line(index - 1, current: false);
      _draw(
        canvas,
        previous,
        Offset(left, top - previous.height - 22),
        .5 + .5 * (1 - rise),
      );
    }
    _draw(canvas, current, Offset(left, top), .55 + .45 * rise);
    final next = sung(
      line,
      time,
      lineEnd: index + 1 < lines.length ? lines[index + 1].ms : null,
    );
    _highlight(canvas, index, next, Offset(left, top));
    top += current.height;
    if (below != null) {
      _draw(canvas, below, Offset(left, top + 8), rise);
      top += below.height + 8;
    }
    if (index < last) {
      final following = _line(index + 1, current: false);
      _draw(canvas, following, Offset(left, top + 22), .7 * rise);
    }
    canvas.restore();
    _footer(canvas, elapsed);
  }

  void _draw(Canvas canvas, TextPainter text, Offset at, double opacity) {
    if (opacity <= 0) return;
    if (opacity >= 1) {
      text.paint(canvas, at);
      return;
    }
    canvas.saveLayer(
      at & text.size,
      Paint()..color = colors.text.withValues(alpha: opacity),
    );
    text.paint(canvas, at);
    canvas.restore();
  }

  /// Paints the sung part again in the accent colour.
  void _highlight(
    Canvas canvas,
    int index,
    ({int full, int word, int wordEnd, double fraction}) part,
    Offset at,
  ) {
    if (part.full == 0 && part.fraction == 0) return;
    final base = _line(index, current: true);
    final lit = _line(index, current: true, lit: true);
    final path = Path();
    for (final box in base.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: part.full),
    )) {
      path.addRect(box.toRect().inflate(1).shift(at));
    }
    if (part.fraction > 0) {
      for (final box in base.getBoxesForSelection(
        TextSelection(baseOffset: part.word, extentOffset: part.wordEnd),
      )) {
        final rect = box.toRect().shift(at);
        path.addRect(
          Rect.fromLTWH(
            rect.left,
            rect.top - 1,
            rect.width * part.fraction,
            rect.height + 2,
          ),
        );
      }
    }
    canvas.save();
    canvas.clipPath(path);
    lit.paint(canvas, at);
    canvas.restore();
  }

  void _footer(Canvas canvas, int elapsed) {
    var y = size.height - 30 - 3;
    final bar = Rect.fromLTWH(28, y, size.width - 56, 3);
    canvas.drawRRect(
      RRect.fromRectAndRadius(bar, const Radius.circular(2)),
      Paint()..color = colors.textSecondary.withValues(alpha: .35),
    );
    final done = (elapsed / range.length).clamp(0.0, 1.0);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bar.left, bar.top, bar.width * done, bar.height),
        const Radius.circular(2),
      ),
      Paint()..color = colors.primary,
    );
    if (artist.isNotEmpty) {
      y -= 12 + _artist.height;
      _artist.paint(canvas, Offset((size.width - width) / 2, y));
    }
    y -= _title.height + 2;
    _title.paint(canvas, Offset((size.width - width) / 2, y));
  }

  void dispose() {
    for (final text in [..._layouts.values, ..._translations.values]) {
      text.dispose();
    }
    _title.dispose();
    _artist.dispose();
  }
}

class _ClipPainter extends CustomPainter {
  final _ClipScene scene;
  final int elapsed;
  const _ClipPainter(this.scene, this.elapsed);
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / _ClipScene.size.width);
    scene.paint(canvas, elapsed);
  }

  @override
  bool shouldRepaint(_ClipPainter old) =>
      old.scene != scene || old.elapsed != elapsed;
}

class _LyricClip extends StatefulWidget {
  final _Shell shell;
  final Song song;
  final List<Lyric> lines;
  final int start;
  const _LyricClip({
    required this.shell,
    required this.song,
    required this.lines,
    required this.start,
  });
  @override
  State<_LyricClip> createState() => _LyricClipState();
}

class _LyricClipState extends State<_LyricClip> {
  static const fps = 24, scale = 2;
  _Shell get s => widget.shell;
  final _backdrop = GlobalKey(), _shareButton = GlobalKey();
  late int first = widget.start, last = _longest(widget.start);
  late bool translation = s.a.translation;
  late BackdropSource source = s.a.playerLook.backdrop;
  _ClipScene? _scene;

  /// Without a preview the first line is shown once it has settled.
  static const resting = ClipRange.lead + _ClipScene.change + 200;
  int elapsed = resting;
  bool previewing = false, exporting = false, cancelled = false;
  double progress = 0;
  bool fetching = false, finalizing = false;
  ClipEncoder? _encoder;
  Directory? _outputDirectory;
  File? video;

  /// The last line that still fits in one clip.
  int _longest(int from) {
    var end = from;
    while (end + 1 < widget.lines.length &&
        end - from < 3 &&
        ClipRange.of(widget.lines, from, end + 1, s.a.lyricOffset, 0)?.length !=
            ClipRange.longest) {
      end++;
    }
    return end;
  }

  ClipRange? get range => ClipRange.of(
    widget.lines,
    first,
    last,
    s.a.lyricOffset,
    s.d.length.value.inMilliseconds > 0 && s.d.current?.key == widget.song.key
        ? s.d.length.value.inMilliseconds
        : widget.song.ms,
  );

  PlayerLook get look => PlayerLook.resolve(s.a.skin, {
    ...s.a.playerStyle,
    'backdrop': source.name,
  });

  _ClipScene? _build() {
    final r = range;
    if (r == null) return null;
    final c = context.omni;
    final accent = s._accent(look) ?? c.coverAccent;
    return _ClipScene(
      lines: widget.lines,
      first: first,
      last: last,
      range: r,
      offset: s.a.lyricOffset,
      title: widget.song.title,
      artist: widget.song.artist,
      colors: PortraitPalette.colors(c, accent),
      look: look,
      font: s.a.skin.display,
      translation: translation,
    );
  }

  void _changed(VoidCallback change) {
    _stopPreview();
    setState(() {
      change();
      video = null;
      elapsed = resting;
      _scene?.dispose();
      _scene = null;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scene ??= _build();
  }

  @override
  void dispose() {
    cancelled = true;
    unawaited(_encoder?.cancel());
    _stopPreview(rebuild: false);
    unawaited(_cleanup(_outputDirectory));
    _scene?.dispose();
    super.dispose();
  }

  /// Plays the clip with the player, so the preview has sound.
  Future<void> _preview() async {
    final r = range;
    if (r == null || s.d.current?.key != widget.song.key) return;
    final generation = ++_previewGeneration;
    setState(() => previewing = true);
    try {
      await s.d.seek(Duration(milliseconds: r.start));
      if (!mounted ||
          !previewing ||
          generation != _previewGeneration ||
          s.d.current?.key != widget.song.key) {
        if (generation == _previewGeneration) _stopPreview();
        return;
      }
      if (!s.d.playing) await s.d.play();
      if (!mounted ||
          !previewing ||
          generation != _previewGeneration ||
          s.d.current?.key != widget.song.key) {
        if (s.d.current?.key == widget.song.key) await s.d.pause();
        if (generation == _previewGeneration) _stopPreview();
        return;
      }
    } catch (e) {
      if (generation == _previewGeneration) _stopPreview();
      if (mounted) {
        s.toast(s.t('试听失败，请检查歌曲是否可播放', 'Preview unavailable. Check playback.'));
      }
      s.a.log('Clip preview · ${scrub(e)}');
      return;
    }
    void tick() {
      if (!mounted || !previewing) return;
      if (s.d.current?.key != widget.song.key) {
        _stopPreview();
        return;
      }
      final at = s.d.position.value.inMilliseconds - r.start;
      if (at >= r.length) {
        _stopPreview();
        setState(() => elapsed = resting);
        return;
      }
      setState(() => elapsed = at.clamp(0, r.length));
    }

    s.d.position.addListener(tick);
    _removeTick = () => s.d.position.removeListener(tick);
    tick();
  }

  int _previewGeneration = 0;
  VoidCallback? _removeTick;
  void _stopPreview({bool rebuild = true}) {
    _previewGeneration++;
    _removeTick?.call();
    _removeTick = null;
    if (previewing && s.d.current?.key == widget.song.key) {
      unawaited(
        s.d.pause().catchError((Object e) {
          s.a.log('Clip preview pause · ${scrub(e)}');
        }),
      );
    }
    if (rebuild && previewing && mounted) setState(() => previewing = false);
    previewing = false;
  }

  Future<void> _export() async {
    final scene = _scene, r = range;
    if (scene == null || r == null || exporting) return;
    _stopPreview();
    setState(() {
      exporting = true;
      cancelled = false;
      progress = 0;
      fetching = widget.song.path == null;
      finalizing = false;
    });
    ui.Image? backdrop;
    Directory? audioFolder, outputFolder;
    var complete = false;
    final permitted = s.a.downloads.clipPermission(widget.song);
    final encoder = _encoder = ClipEncoder(useNative: s.a.nativeLyricClips);
    void checkActive() {
      if (cancelled || !mounted) throw const _ClipCancelled();
      if (!permitted()) {
        throw const FormatException('Clip download not authorized');
      }
    }

    try {
      await _cleanup(_outputDirectory);
      _outputDirectory = null;
      final root = await getTemporaryDirectory();
      checkActive();
      var path = widget.song.path;
      if (path == null) {
        audioFolder = await root.createTemp('lyric-clip-audio-');
        checkActive();
        path = (await s.a.downloads.clipAudio(
          widget.song,
          audioFolder,
          cancelled: () => cancelled || !mounted,
          onProgress: (received, total) {
            if (mounted && total != null && total > 0) {
              final value = (received / total).clamp(0.0, 1.0);
              if (value - progress >= .01) setState(() => progress = value);
            }
          },
        )).path;
        if (mounted) {
          setState(() {
            fetching = false;
            progress = 0;
          });
        }
      }
      checkActive();
      outputFolder = await root.createTemp('lyric-clip-');
      final out = File(
        p.join(outputFolder.path, cleanName('${widget.song.title}.mp4')),
      );
      await WidgetsBinding.instance.endOfFrame;
      checkActive();
      final boundary =
          _backdrop.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final width = (_ClipScene.size.width * scale).round();
      final height = (_ClipScene.size.height * scale).round();
      backdrop = await boundary.toImage(
        pixelRatio: width / boundary.size.width,
      );
      checkActive();
      final fileRange = r.inFile(widget.song.cueStart);
      await encoder.start(
        path: path,
        out: out.path,
        width: width,
        height: height,
        fps: fps,
        // A part of an album file starts later in that file.
        start: fileRange.start,
        end: fileRange.end,
      );
      final frames = (r.length * fps / 1000).ceil();
      final source = Rect.fromLTWH(
        0,
        0,
        backdrop.width.toDouble(),
        backdrop.height.toDouble(),
      );
      final target = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
      for (int i = 0; i < frames; i++) {
        checkActive();
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)
          ..drawImageRect(backdrop, source, target, Paint())
          ..scale(scale.toDouble());
        scene.paint(canvas, i * 1000 ~/ fps);
        final picture = recorder.endRecording();
        final ui.Image image;
        try {
          image = await picture.toImage(width, height);
        } finally {
          picture.dispose();
        }
        final ByteData? pixels;
        try {
          pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          image.dispose();
        }
        if (pixels == null) throw StateError('Frame unavailable');
        checkActive();
        await encoder.frame(
          pixels.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes),
        );
        if (mounted) setState(() => progress = (i + 1) / frames);
      }
      checkActive();
      setState(() => finalizing = true);
      await encoder.finish();
      final result = await out.stat();
      checkActive();
      if (result.type != FileSystemEntityType.file || result.size <= 0) {
        throw const ClipEncoderException('empty_output');
      }
      complete = true;
      _outputDirectory = outputFolder;
      setState(() => video = out);
    } on _ClipCancelled {
      // Nothing to report.
    } on ClipEncoderException catch (e) {
      if (mounted && !cancelled && e.code != 'cancelled') {
        if (e.code == 'ffmpeg_missing') {
          await _ffmpegHelp();
        } else if (e.code == 'encoding_failed') {
          s.toast(
            s.t(
              '短片编码失败，请确认 FFmpeg 支持 H.264 和 AAC',
              'Encoding failed. FFmpeg needs H.264 and AAC support.',
            ),
          );
        } else {
          s.toast(s.t('短片生成失败', 'Could not make the clip.'));
        }
      }
      s.a.log('Clip · ${e.code}');
    } on FormatException catch (e) {
      if (mounted && !cancelled) {
        s.toast(
          e.message == 'Clip audio too large'
              ? s.t(
                  '歌曲音频超过 256 MiB，无法制作短片',
                  'Audio exceeds the 256 MiB clip limit.',
                )
              : s.t(
                  '仅支持已授权下载的点播歌曲，不支持直播或 HLS',
                  'Use on-demand audio authorized for download. Live streams and HLS are unsupported.',
                ),
        );
      }
      s.a.log('Clip · ${scrub(e)}');
    } on PlatformException catch (e) {
      if (mounted && !cancelled) {
        s.toast(
          e.message == 'No audio track' || e.message == 'Audio format'
              ? s.t('这首歌的音频格式无法做成短片', 'This audio format cannot be used.')
              : s.t('短片生成失败', 'Could not make the clip.'),
        );
      }
      s.a.log('Clip · ${scrub(e)}');
    } catch (e) {
      if (mounted && !cancelled) {
        s.toast(
          s.t(
            '短片生成失败，请检查音频与可用空间',
            'Could not make the clip. Check audio and free space.',
          ),
        );
      }
      s.a.log('Clip · ${scrub(e)}');
    } finally {
      backdrop?.dispose();
      await encoder.cancel();
      _encoder = null;
      for (final folder in [audioFolder, if (!complete) outputFolder]) {
        await _cleanup(folder);
      }
      if (mounted) {
        setState(() {
          exporting = false;
          fetching = false;
          finalizing = false;
        });
      }
    }
  }

  Future<void> _cleanup(Directory? folder) async {
    if (folder == null) return;
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } catch (e) {
      s.a.log('Clip cleanup · ${scrub(e)}');
    }
  }

  Future<void> _ffmpegHelp() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(s.t('需要安装 FFmpeg', 'FFmpeg required')),
      content: SelectableText(
        Platform.isMacOS
            ? s.t(
                '请使用 Homebrew 安装：\nbrew install ffmpeg\n安装后重新生成短片。',
                'Install with Homebrew:\nbrew install ffmpeg\nThen generate the clip again.',
              )
            : s.t(
                '请从 ffmpeg.org/download.html 安装 FFmpeg，将 ffmpeg.exe 所在目录加入 PATH，重启应用后重试。',
                'Install FFmpeg from ffmpeg.org/download.html, add its bin directory to PATH, then restart the app.',
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('知道了', 'OK')),
        ),
      ],
    ),
  );

  Future<void> _save() => s.guard(() async {
    final file = video;
    if (file == null) return;
    final path = await FilePicker.platform.saveFile(
      fileName: p.basename(file.path),
      bytes: Platform.isAndroid || Platform.isIOS
          ? await file.readAsBytes()
          : null,
      type: FileType.custom,
      allowedExtensions: ['mp4'],
    );
    if (path != null) {
      if (!Platform.isAndroid && !Platform.isIOS && path != file.path) {
        await file.copy(path);
      }
      s.toast(s.t('已保存短片', 'Clip saved'));
    }
  });

  Future<void> _share() => s.guard(() async {
    final file = video;
    if (file == null) return;
    final box = _shareButton.currentContext?.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'video/mp4')],
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  });

  @override
  Widget build(BuildContext context) {
    final t = s.t, lines = widget.lines, r = range;
    final scene = _scene ??= _build();
    final c = context.omni;
    final accent = s._accent(look) ?? c.coverAccent;
    final preview = Center(
      child: FittedBox(
        child: MediaQuery.withNoTextScaling(
          child: SizedBox.fromSize(
            size: _ClipScene.size,
            child: Stack(
              fit: StackFit.expand,
              children: [
                RepaintBoundary(
                  key: _backdrop,
                  child: _PortraitBackdrop(
                    picture: s.a.pictureFor(look, widget.song),
                    tint: accent,
                    dim: look.dim,
                  ),
                ),
                if (scene != null)
                  CustomPaint(painter: _ClipPainter(scene, elapsed)),
              ],
            ),
          ),
        ),
      ),
    );
    Widget pick(
      String label,
      int value,
      int low,
      int high,
      ValueChanged<int> set,
    ) => Row(
      children: [
        SizedBox(width: 44, child: Text(label)),
        s.icon(
          Icons.keyboard_arrow_up,
          value > low && !exporting
              ? () => _changed(() => set(value - 1))
              : null,
          t('上一句', 'Previous line'),
        ),
        Expanded(
          child: Text(
            lines[value].text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ),
        s.icon(
          Icons.keyboard_arrow_down,
          value < high && !exporting
              ? () => _changed(() => set(value + 1))
              : null,
          t('下一句', 'Next line'),
        ),
      ],
    );
    final controls = ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.all(16),
      children: [
        pick(t('开始', 'From'), first, 0, lines.length - 1, (v) {
          first = v;
          if (last < first) last = first;
          // Keep the clip inside the longest length.
          while (last > first &&
              ClipRange.of(lines, first, last, s.a.lyricOffset, 0)?.length ==
                  ClipRange.longest) {
            last--;
          }
        }),
        pick(t('结束', 'To'), last, first, lines.length - 1, (v) => last = v),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(
            r == null
                ? t(
                    '片段太短，至少 5 秒，请多选几句',
                    'Too short. Choose at least 5 seconds.',
                  )
                : r.length >= ClipRange.longest
                ? t(
                    '${r.length ~/ 1000} 秒，已达上限',
                    '${r.length ~/ 1000} s, the longest clip',
                  )
                : t(
                    '${(r.length / 1000).toStringAsFixed(1)} 秒',
                    '${(r.length / 1000).toStringAsFixed(1)} s',
                  ),
            textAlign: TextAlign.center,
            style: TextStyle(color: r == null ? c.warning : c.textSecondary),
          ),
        ),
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
                  onSelected: exporting
                      ? null
                      : (on) {
                          if (on) _changed(() => source = value);
                        },
                ),
          ],
        ),
        if (lines.any((line) => line.translation.isNotEmpty))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('包含翻译', 'Include translation')),
            value: translation,
            onChanged: exporting
                ? null
                : (v) => _changed(() => translation = v),
          ),
        if (exporting) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: fetching && progress == 0 || finalizing ? null : progress,
          ),
          const SizedBox(height: 4),
          Text(
            fetching
                ? t('正在准备音频，可随时取消', 'Preparing audio. You can cancel.')
                : finalizing
                ? t('正在完成编码', 'Finishing encoding')
                : t(
                    '正在生成 ${(progress * 100).round()}%',
                    'Making ${(progress * 100).round()}%',
                  ),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 12),
        if (video == null)
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed:
                      r == null ||
                          exporting ||
                          s.d.current?.key != widget.song.key
                      ? null
                      : previewing
                      ? _stopPreview
                      : _preview,
                  icon: Icon(previewing ? Icons.stop : Icons.play_arrow),
                  label: Text(
                    previewing ? t('停止', 'Stop') : t('试听', 'Preview'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: exporting
                    ? OutlinedButton(
                        onPressed: cancelled
                            ? null
                            : () {
                                setState(() => cancelled = true);
                                unawaited(_encoder?.cancel());
                              },
                        child: Text(t('取消', 'Cancel')),
                      )
                    : FilledButton.icon(
                        onPressed: r == null ? null : _export,
                        icon: const Icon(Icons.movie_creation_outlined),
                        label: Text(t('生成短片', 'Make clip')),
                      ),
              ),
            ],
          )
        else
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _save,
                  icon: const Icon(Icons.save_alt),
                  label: Text(t('保存', 'Save')),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  key: _shareButton,
                  onPressed: _share,
                  icon: const Icon(Icons.ios_share),
                  label: Text(t('分享', 'Share')),
                ),
              ),
            ],
          ),
      ],
    );
    return PopScope(
      canPop: !exporting,
      child: Scaffold(
        appBar: AppBar(title: Text(t('歌词短片', 'Lyric clip'))),
        body: SafeArea(
          child: _EditorPanes(preview: preview, controls: controls),
        ),
      ),
    );
  }
}

class _ClipCancelled implements Exception {
  const _ClipCancelled();
}
