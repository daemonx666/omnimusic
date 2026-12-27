part of '../shell.dart';

final _desktopUnmutedVolumes = Expando<double>('desktopUnmutedVolume');

extension _DesktopPlayer on _Shell {
  Future<void> _desktopSetVolume(double value) {
    if (d.volume > 0) _desktopUnmutedVolumes[d] = d.volume;
    if (value > 0) _desktopUnmutedVolumes[d] = value;
    return d.setVolume(value);
  }

  void _desktopToggleMute() {
    _desktopSetVolume(d.volume > 0 ? 0 : (_desktopUnmutedVolumes[d] ?? 85));
  }

  Widget _desktopPlayerBar() => LayoutBuilder(
    builder: (context, box) {
      final song = d.current;
      final compact = box.maxWidth < 1040;
      final tiny = box.maxWidth < 460;
      final motion = MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180);
      final info = Semantics(
        button: song != null,
        label: song == null ? null : t('打开正在播放', 'Open now playing'),
        child: Tooltip(
          message: song == null ? '' : '${song.title} · ${song.artist}',
          child: InkWell(
            onTap: song == null ? null : nowPlaying,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
              child: Row(
                children: [
                  Hero(tag: 'cover', child: cover(song, compact ? 42 : 48)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: motion,
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.centerLeft,
                        children: [...previous, ?current],
                      ),
                      child: Column(
                        key: ValueKey(song?.key),
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          text(
                            song?.title ?? t('尚未播放', 'Not playing'),
                            bold: true,
                          ),
                          const SizedBox(height: 4),
                          text(
                            song?.artist ??
                                t(
                                  '从曲库选择一首歌',
                                  'Choose a song from your library',
                                ),
                            size: 12,
                            color: c.textSecondary,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (!compact && song != null) heart(song),
                ],
              ),
            ),
          ),
        ),
      );
      final transport = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!compact)
            icon(
              [
                Icons.arrow_right_alt,
                Icons.repeat,
                Icons.repeat_one,
                Icons.shuffle,
              ][d.mode.index],
              () => d.setMode(
                Mode.values[(d.mode.index + 1) % Mode.values.length],
              ),
              [
                t('顺序', 'In order'),
                t('列表循环', 'Repeat'),
                t('单曲循环', 'Repeat one'),
                t('随机', 'Shuffle'),
              ][d.mode.index],
              color: d.mode == Mode.normal ? c.textSecondary : c.primary,
            ),
          if (!tiny)
            icon(
              Icons.skip_previous_rounded,
              song == null ? null : d.skipToPrevious,
              t('上一首', 'Previous'),
              size: 26,
            ),
          playKey(size: 42),
          icon(
            Icons.skip_next_rounded,
            song == null ? null : d.skipToNext,
            t('下一首', 'Next'),
            size: 26,
          ),
        ],
      );
      final volume = SliderTheme(
        data: SliderTheme.of(context).copyWith(
          trackHeight: 3,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 4),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        ),
        child: Slider(
          value: d.volume,
          max: 100,
          label: '${d.volume.round()}%',
          semanticFormatterCallback: (value) => '${value.round()}%',
          onChanged: _desktopSetVolume,
        ),
      );
      return panel(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 12 : 20,
            8,
            compact ? 12 : 20,
            9,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(flex: 1, child: info),
                  SizedBox(width: compact ? 6 : 20),
                  transport,
                  if (!compact) const SizedBox(width: 20),
                  if (!compact)
                    Expanded(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          icon(
                            Icons.picture_in_picture_alt_outlined,
                            () => showMini(),
                            t('迷你播放器', 'Mini player'),
                          ),
                          icon(
                            Icons.lyrics_outlined,
                            song == null ? null : nowPlaying,
                            t('歌词', 'Lyrics'),
                          ),
                          icon(
                            d.volume > 0
                                ? Icons.volume_up_outlined
                                : Icons.volume_off,
                            _desktopToggleMute,
                            t('音量', 'Volume'),
                          ),
                          SizedBox(
                            width: box.maxWidth > 1280 ? 110 : 82,
                            child: volume,
                          ),
                        ],
                      ),
                    ),
                  if (compact) _desktopPlayerMenu(),
                  icon(Icons.queue_music_rounded, queue, t('播放队列', 'Queue')),
                ],
              ),
              const SizedBox(height: 3),
              ListenableBuilder(
                listenable: Listenable.merge([d.position, d.length]),
                builder: (context, _) => _DesktopSeekBar(
                  key: ValueKey(song?.key),
                  position: d.position.value,
                  length: d.length.value,
                  colors: c,
                  label: t('播放进度', 'Playback position'),
                  onSeek: (at) => guard(() => d.seek(at)),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _desktopPlayerMenu() => PopupMenuButton<String>(
    tooltip: t('播放选项', 'Playback options'),
    icon: const Icon(Icons.more_horiz_rounded, size: 20),
    onSelected: (value) {
      switch (value) {
        case 'lyrics':
          nowPlaying();
        case 'mini':
          showMini();
        case 'mode':
          d.setMode(Mode.values[(d.mode.index + 1) % Mode.values.length]);
        case 'volume':
          showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(t('音量', 'Volume')),
              content: SizedBox(
                width: 260,
                child: ListenableBuilder(
                  listenable: a,
                  builder: (_, _) => Row(
                    children: [
                      icon(
                        d.volume > 0
                            ? Icons.volume_up_outlined
                            : Icons.volume_off,
                        _desktopToggleMute,
                        t('静音', 'Mute'),
                      ),
                      Expanded(
                        child: Slider(
                          value: d.volume,
                          max: 100,
                          label: '${d.volume.round()}%',
                          semanticFormatterCallback: (v) => '${v.round()}%',
                          onChanged: _desktopSetVolume,
                        ),
                      ),
                      SizedBox(
                        width: 36,
                        child: text('${d.volume.round()}%', size: 12),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(t('完成', 'Done')),
                ),
              ],
            ),
          );
      }
    },
    itemBuilder: (_) => [
      if (d.current != null)
        PopupMenuItem(
          value: 'lyrics',
          child: Text(t('正在播放与歌词', 'Now playing and lyrics')),
        ),
      PopupMenuItem(value: 'mini', child: Text(t('迷你播放器', 'Mini player'))),
      PopupMenuItem(
        value: 'mode',
        child: Text(
          [
            t('顺序', 'In order'),
            t('列表循环', 'Repeat'),
            t('单曲循环', 'Repeat one'),
            t('随机', 'Shuffle'),
          ][d.mode.index],
        ),
      ),
      PopupMenuItem(
        value: 'volume',
        child: Text('${t('音量', 'Volume')} · ${d.volume.round()}%'),
      ),
    ],
  );

  Widget queueList({String filter = ''}) {
    if (!a.desktop || mobile) return _mobileQueueList();
    final needle = filter.trim().toLowerCase();
    final entries = needle.isEmpty
        ? null
        : [
            for (var i = 0; i < d.tracks.length; i++)
              if (matches(d.tracks[i], needle)) i,
          ];
    final count = entries?.length ?? d.tracks.length;
    if (count == 0) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                needle.isEmpty
                    ? Icons.queue_music_rounded
                    : Icons.search_off_rounded,
                size: 40,
                color: c.textDisabled,
              ),
              const SizedBox(height: 12),
              text(
                needle.isEmpty
                    ? t('队列为空', 'Your queue is empty')
                    : t('没有匹配的歌曲', 'No matching tracks'),
                color: c.textSecondary,
              ),
            ],
          ),
        ),
      );
    }
    Widget tile(BuildContext context, int at) {
      final index = entries?[at] ?? at, song = d.tracks[index];
      final selected = d.index == index;
      return Padding(
        key: ValueKey('$index-${song.key}'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        child: Semantics(
          selected: selected,
          customSemanticsActions: needle.isEmpty
              ? {
                  if (index > 0)
                    CustomSemanticsAction(label: t('上移', 'Move up')): () =>
                        d.move(index, index - 1),
                  if (index < d.tracks.length - 1)
                    CustomSemanticsAction(label: t('下移', 'Move down')): () =>
                        d.move(index, index + 1),
                }
              : null,
          child: Material(
            color: selected ? c.primarySoft : c.surface.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(10),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              contentPadding: const EdgeInsets.only(left: 10, right: 2),
              leading: Stack(
                alignment: Alignment.bottomRight,
                children: [
                  cover(song, 42),
                  if (selected)
                    Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        color: c.primary,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Icon(
                        d.playing
                            ? Icons.equalizer_rounded
                            : Icons.pause_rounded,
                        color: c.onPrimary,
                        size: 12,
                      ),
                    ),
                ],
              ),
              title: text(
                song.title,
                bold: selected,
                color: selected ? c.primary : c.text,
              ),
              subtitle: text(song.artist, size: 12, color: c.textSecondary),
              onTap: () => d.select(index),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  icon(
                    Icons.close_rounded,
                    () => d.removeAt(index),
                    t('移除', 'Remove'),
                    size: 18,
                  ),
                  if (needle.isEmpty)
                    Tooltip(
                      message: t('拖动排序', 'Drag to reorder'),
                      child: ReorderableDragStartListener(
                        index: index,
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(
                            Icons.drag_indicator_rounded,
                            size: 18,
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (needle.isNotEmpty) {
      return ListView.builder(
        padding: const EdgeInsets.only(bottom: 12),
        itemCount: count,
        itemBuilder: tile,
      );
    }
    final extent =
        76.0 + math.max(0.0, MediaQuery.textScalerOf(context).scale(34) - 34);
    return _QueueViewport(
      extent: extent,
      initial: d.index,
      builder: (controller) => ReorderableListView.builder(
        scrollController: controller,
        itemExtent: extent,
        padding: const EdgeInsets.only(bottom: 12),
        buildDefaultDragHandles: false,
        itemCount: count,
        onReorderItem: (from, to) => d.move(from, to),
        itemBuilder: tile,
      ),
    );
  }

  void _desktopQueue() {
    int fieldVersion = 0;
    var filter = '';
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        alignment: Alignment.centerRight,
        insetPadding: const EdgeInsets.all(20),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 460,
          height: math.min(640, MediaQuery.sizeOf(ctx).height - 40),
          child: StatefulBuilder(
            builder: (ctx, update) => ListenableBuilder(
              listenable: a,
              builder: (_, _) => Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 18, 12, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              text(t('播放队列', 'Queue'), size: 21, bold: true),
                              const SizedBox(height: 4),
                              text(
                                a.lang == 'zh'
                                    ? '${d.tracks.length} 首歌曲'
                                    : '${d.tracks.length} tracks',
                                size: 12,
                                color: c.textSecondary,
                              ),
                            ],
                          ),
                        ),
                        if (d.current != null)
                          icon(
                            Icons.my_location_outlined,
                            () => update(() {
                              fieldVersion++;
                              filter = '';
                            }),
                            t('定位当前歌曲', 'Show current track'),
                          ),
                        icon(
                          Icons.clear_all_rounded,
                          d.tracks.isEmpty
                              ? null
                              : () async {
                                  if (await confirm(
                                        t('清空播放队列？', 'Clear the queue?'),
                                        t(
                                          '将停止播放，曲库和歌单不受影响。',
                                          'Playback will stop. Your library and playlists stay intact.',
                                        ),
                                      ) &&
                                      mounted) {
                                    await guard(() => d.edit((q) => q.clear()));
                                  }
                                },
                          t('清空队列', 'Clear queue'),
                        ),
                        icon(
                          Icons.close_rounded,
                          () => Navigator.pop(ctx),
                          t('关闭', 'Close'),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                    child: TextField(
                      key: ValueKey(fieldVersion),
                      onChanged: (value) => update(() => filter = value),
                      decoration: InputDecoration(
                        hintText: t('搜索队列', 'Search queue'),
                        prefixIcon: const Icon(Icons.search_rounded, size: 20),
                        suffixIcon: filter.isEmpty
                            ? null
                            : IconButton(
                                tooltip: t('清除搜索', 'Clear search'),
                                icon: const Icon(Icons.close_rounded, size: 18),
                                onPressed: () {
                                  update(() {
                                    fieldVersion++;
                                    filter = '';
                                  });
                                },
                              ),
                        isDense: true,
                        filled: true,
                        fillColor: c.surfaceVariant,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  Divider(height: 1, color: c.border),
                  const SizedBox(height: 10),
                  Expanded(
                    child: KeyedSubtree(
                      key: ValueKey(fieldVersion),
                      child: queueList(filter: filter),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Color? _accent(PlayerLook look) =>
      look.accent == null ? null : hexColor(look.accent!);
}

class _DesktopSeekBar extends StatefulWidget {
  const _DesktopSeekBar({
    super.key,
    required this.position,
    required this.length,
    required this.colors,
    required this.label,
    required this.onSeek,
  });

  final Duration position, length;
  final OmniColors colors;
  final String label;
  final Future<void> Function(Duration) onSeek;

  @override
  State<_DesktopSeekBar> createState() => _DesktopSeekBarState();
}

class _DesktopSeekBarState extends State<_DesktopSeekBar> {
  double? _preview;
  bool _hovered = false;
  int _gesture = 0;

  @override
  Widget build(BuildContext context) {
    final end = math.max(0, widget.length.inMilliseconds);
    final at = (_preview ?? widget.position.inMilliseconds.toDouble())
        .clamp(0, end)
        .toDouble();
    final active = _hovered || _preview != null;
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 140);
    Widget clock(int value) => SizedBox(
      width: value >= 3600000 ? 58 : 42,
      child: Text(
        timeLabel(value),
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 10,
          color: widget.colors.textSecondary,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Row(
        children: [
          clock(at.round()),
          Expanded(
            child: Semantics(
              label: widget.label,
              child: SizedBox(
                height: 26,
                child: AnimatedTheme(
                  duration: motion,
                  data: Theme.of(context).copyWith(
                    sliderTheme: SliderTheme.of(context).copyWith(
                      trackHeight: active ? 4 : 2,
                      thumbShape: RoundSliderThumbShape(
                        enabledThumbRadius: active ? 5 : 3,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 12,
                      ),
                    ),
                  ),
                  child: Slider(
                    value: at,
                    max: math.max(end, 1).toDouble(),
                    activeColor: widget.colors.primary,
                    inactiveColor: widget.colors.text.withValues(alpha: .14),
                    label: timeLabel(at.round()),
                    semanticFormatterCallback: (v) =>
                        '${timeLabel(v.round())} / ${timeLabel(end)}',
                    onChangeStart: end == 0
                        ? null
                        : (v) => setState(() {
                            _gesture++;
                            _preview = v;
                          }),
                    onChanged: end == 0
                        ? null
                        : (v) => setState(() => _preview = v),
                    onChangeEnd: end == 0
                        ? null
                        : (v) async {
                            final gesture = _gesture;
                            try {
                              await widget.onSeek(
                                Duration(milliseconds: v.round()),
                              );
                            } finally {
                              if (mounted && gesture == _gesture) {
                                setState(() => _preview = null);
                              }
                            }
                          },
                  ),
                ),
              ),
            ),
          ),
          clock(end),
        ],
      ),
    );
  }
}

// Stable artwork for untagged covers. No image files or network requests.
class _SleeveArt extends CustomPainter {
  _SleeveArt(String name)
    : seed = name.codeUnits.fold<int>(17, (v, x) => (v * 31 + x) & 0x7fffffff);
  final int seed;

  @override
  void paint(Canvas canvas, Size size) {
    final palette = const [
      [0xff192b61, 0xfffd9771, 0xffffe4af, 0xff201e49],
      [0xff174465, 0xff8ad6bf, 0xfffcf4b5, 0xff073438],
      [0xff571e50, 0xfff78895, 0xffffcfab, 0xff301b42],
      [0xff222554, 0xff967ae7, 0xffece2ff, 0xff222144],
      [0xff853241, 0xffffc56c, 0xfffff4c4, 0xff4d1b34],
      [0xff16325e, 0xff78c5f1, 0xfff5f6ff, 0xff11234a],
    ][seed % 6];
    final colors = palette.map(Color.new).toList();
    const square = Rect.fromLTWH(0, 0, 1, 1);
    canvas.save();
    canvas.scale(size.width, size.height);
    canvas.drawRect(
      square,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors.take(2).toList(),
        ).createShader(square),
    );
    final sun = Offset(
      .23 + ((seed >> 6) % 55) / 100,
      .22 + ((seed >> 12) % 22) / 100,
    );
    final radius = .11 + ((seed >> 9) % 11) / 100;
    final style = seed % 4;
    if (style == 1) {
      // Offset concentric grooves and a paper label.
      const center = Offset(.6, .52);
      canvas.drawCircle(center, .46, Paint()..color = colors[3]);
      final groove = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = .005
        ..color = colors[1].withValues(alpha: .4);
      for (int i = 0; i < 12; i++) {
        canvas.drawCircle(center, .2 + .02 * i, groove);
      }
      canvas.drawCircle(center, .165, Paint()..color = colors[1]);
      canvas.drawCircle(center, .043, Paint()..color = colors[3]);
      canvas.drawCircle(
        const Offset(.18, .18),
        .069,
        Paint()..color = colors[2],
      );
      canvas.restore();
      return;
    }
    if (style == 2) {
      // Interlocking arches.
      final line = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = .038;
      for (int i = 0; i < 6; i++) {
        final r = .08 + i * .063;
        line.color = Color.lerp(colors[2], colors[1], i / 6)!;
        final path = Path()
          ..moveTo(.5 - r, 1)
          ..lineTo(.5 - r, .52)
          ..arcTo(
            Rect.fromCircle(center: const Offset(.5, .52), radius: r),
            math.pi,
            math.pi,
            false,
          )
          ..lineTo(.5 + r, 1);
        canvas.drawPath(path, line);
      }
      canvas.drawCircle(const Offset(.5, .73), .12, Paint()..color = colors[3]);
      canvas.restore();
      return;
    }
    if (style == 3) {
      // A cut-paper skyline with a long reflection.
      canvas.drawCircle(
        const Offset(.61, .42),
        .29,
        Paint()..color = colors[2],
      );
      for (int i = 0; i < 13; i++) {
        final h = .06 + .34 * (.5 + .5 * math.sin(seed % 91 + i * 5.2));
        canvas.drawRect(
          Rect.fromLTWH(i / 13, .70 - h, 1 / 13 + .002, h),
          Paint()..color = Color.lerp(colors[0], colors[3], i / 13)!,
        );
      }
      for (int i = 0; i < 6; i++) {
        final w = .34 - .046 * i;
        canvas.drawRect(
          Rect.fromLTWH(
            .61 - w / 2 + .03 * math.sin(i * 4),
            .72 + i * .043,
            w,
            .012,
          ),
          Paint()..color = colors[2],
        );
      }
      canvas.restore();
      return;
    }
    canvas.drawCircle(sun, radius, Paint()..color = colors[2]);
    final phase = (seed % 137) * .17;
    for (int layer = 0; layer < 5; layer++) {
      final path = Path()..moveTo(0, 1);
      for (int i = 0; i <= 32; i++) {
        final x = i / 32;
        final y =
            .47 +
            layer * .104 +
            .09 * math.sin(x * 5 + layer + phase) +
            .028 * math.cos(x * 11 + phase * layer);
        path.lineTo(x, y);
      }
      path.lineTo(1, 1);
      canvas.drawPath(
        path..close(),
        Paint()..color = Color.lerp(colors[1], colors[3], .23 + layer * .19)!,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SleeveArt oldDelegate) => seed != oldDelegate.seed;
}

class _QueueViewport extends StatefulWidget {
  const _QueueViewport({
    required this.extent,
    required this.initial,
    required this.builder,
  });
  final double extent;
  final int initial;
  final Widget Function(ScrollController) builder;

  @override
  State<_QueueViewport> createState() => _QueueViewportState();
}

class _QueueViewportState extends State<_QueueViewport> {
  late final controller = ScrollController(
    keepScrollOffset: false,
    initialScrollOffset: math.max(0, widget.initial - 1) * widget.extent,
  );

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(controller);
}
