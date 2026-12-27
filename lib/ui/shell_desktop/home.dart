part of '../shell.dart';

extension _DesktopHome on _Shell {
  Widget desktopEmpty() => LayoutBuilder(
    builder: (_, bounds) => Container(
      margin: const EdgeInsets.only(top: 14, bottom: 24),
      padding: EdgeInsets.all(bounds.maxWidth >= 700 ? 36 : 24),
      decoration: BoxDecoration(
        color: c.surface.withValues(alpha: a.skin.glass ? .65 : 1),
        borderRadius: BorderRadius.circular(a.skin.radius),
        border: Border.all(color: c.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.library_music_outlined, color: c.primary, size: 30),
                const SizedBox(height: 24),
                text(t('把音乐带进来', 'Bring your music in'), size: 28, bold: true),
                const SizedBox(height: 12),
                Text(
                  t(
                    '选择音乐文件夹，原文件会保留在原处。',
                    'Choose a music folder. Your files stay where they are.',
                  ),
                  style: TextStyle(color: c.textSecondary, height: 1.7),
                ),
                const SizedBox(height: 26),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    FilledButton.icon(
                      onPressed: addFolder,
                      icon: const Icon(Icons.add_rounded, size: 20),
                      label: Text(t('添加音乐文件夹', 'Add music folder')),
                    ),
                    if (a.supportsDeviceMusic)
                      OutlinedButton.icon(
                        onPressed: () => guard(() => a.addRoot('@media')),
                        icon: const Icon(Icons.audio_file_outlined, size: 19),
                        label: Text(t('读取系统媒体库', 'Import device music')),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                TextButton.icon(
                  onPressed: migrate,
                  icon: const Icon(Icons.move_down_rounded, size: 17),
                  label: Text(t('从其他播放器迁入', 'From other players')),
                ),
                if (a.failed > 0)
                  TextButton(
                    onPressed: () => go(8),
                    child: Text(t('查看扫描问题', 'Review scan issues')),
                  ),
              ],
            ),
          ),
          if (bounds.maxWidth >= 700) ...[
            const SizedBox(width: 36),
            Container(
              width: 208,
              height: 208,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [
                    c.primary,
                    c.primary,
                    c.surfaceVariant,
                    c.surfaceVariant,
                    c.border,
                    c.surfaceVariant,
                  ],
                  stops: const [0, .22, .225, .62, .63, 1],
                ),
                border: Border.all(color: c.border),
              ),
              child: Icon(
                Icons.music_note_rounded,
                color: c.onPrimary,
                size: 32,
              ),
            ),
          ],
        ],
      ),
    ),
  );

  Widget desktopStrip(List<Song> list) {
    final side = MediaQuery.sizeOf(context).height < 620 ? 100.0 : 160.0;
    return SizedBox(
      height: side + 18 + MediaQuery.textScalerOf(context).scale(48),
      child: _CoverShelf(
        step: side + 20,
        back: t('上一组', 'Previous group'),
        forward: t('下一组', 'Next group'),
        builder: (controller) => ListView.separated(
          controller: controller,
          scrollDirection: Axis.horizontal,
          itemCount: math.min(30, list.length),
          separatorBuilder: (_, _) => const SizedBox(width: 20),
          itemBuilder: (_, i) {
            final song = list[i];
            final active = song.key == d.current?.key;
            return SizedBox(
              width: side,
              child: _LibraryHover(
                builder: (hovered) => Material(
                  color: c.surface.withValues(alpha: 0),
                  borderRadius: BorderRadius.circular(a.skin.radius * .65),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => guard(() => d.replace(list, i)),
                    onSecondaryTap: () => menu(song),
                    onLongPress: () => menu(song),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Stack(
                          children: [
                            cover(song, side),
                            if (hovered || active)
                              Positioned.fill(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: c.mask.withValues(alpha: .2),
                                    borderRadius: BorderRadius.circular(
                                      a.skin.radius,
                                    ),
                                  ),
                                ),
                              ),
                            if (hovered || active)
                              Positioned(
                                right: 9,
                                bottom: 9,
                                child: IconButton.filled(
                                  tooltip: t('播放', 'Play'),
                                  style: IconButton.styleFrom(
                                    backgroundColor: c.primary,
                                    foregroundColor: c.onPrimary,
                                  ),
                                  onPressed: () =>
                                      guard(() => d.replace(list, i)),
                                  icon: Icon(
                                    active
                                        ? Icons.graphic_eq_rounded
                                        : Icons.play_arrow_rounded,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        text(
                          song.title,
                          size: 14,
                          bold: true,
                          color: active ? c.primary : c.text,
                        ),
                        const SizedBox(height: 3),
                        text(song.artist, size: 12, color: c.textSecondary),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget desktopHome(String greeting, List<Song> recent) {
    final totals = a.librarySummary;
    final hasMusic = a.local.isNotEmpty;
    final short = MediaQuery.sizeOf(context).height < 660;
    final picks = hasMusic && !short ? todayPicks() : const <Pick>[];
    final reduce = MediaQuery.disableAnimationsOf(context);
    Widget sectionTitle(String title, VoidCallback open) => Padding(
      padding: EdgeInsets.only(top: short ? 12 : 24, bottom: short ? 6 : 12),
      child: Row(
        children: [
          Expanded(child: text(title, size: 20, bold: true)),
          TextButton.icon(
            onPressed: open,
            icon: const Icon(Icons.arrow_forward_rounded, size: 16),
            label: Text(t('全部', 'All')),
          ),
        ],
      ),
    );
    Widget destination(
      String title,
      String subtitle,
      IconData glyph,
      VoidCallback open, {
      bool primary = false,
    }) => _LibraryHover(
      builder: (hovered) => Material(
        color: primary ? c.primarySoft : c.surface,
        borderRadius: BorderRadius.circular(a.skin.radius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: open,
          child: LayoutBuilder(
            builder: (_, bounds) {
              final wide = !short && bounds.maxWidth >= 376;
              final showCovers = wide && primary && picks.isNotEmpty;
              final artists = primary
                  ? picks
                        .map((p) => p.song.artist.trim())
                        .where((s) => s.isNotEmpty)
                        .toSet()
                        .take(3)
                        .join(' · ')
                  : '';
              return Stack(
                alignment: Alignment.centerLeft,
                children: [
                  if (wide && !primary)
                    Positioned(
                      right: -14,
                      bottom: -22,
                      child: IgnorePointer(
                        child: AnimatedRotation(
                          turns: hovered ? .08 : 0,
                          duration: reduce
                              ? Duration.zero
                              : const Duration(milliseconds: 400),
                          child: CustomPaint(
                            size: const Size.square(148),
                            painter: _RadioDial(c.primary),
                          ),
                        ),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.all(
                      short
                          ? 12
                          : wide
                          ? 24
                          : 16,
                    ),
                    child: Row(
                      children: [
                        if (!wide) ...[
                          Icon(glyph, color: c.primary, size: 24),
                          const SizedBox(width: 12),
                        ],
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              text(title, size: wide ? 23 : 17, bold: true),
                              if (!short) ...[
                                const SizedBox(height: 6),
                                text(
                                  artists.isEmpty ? subtitle : artists,
                                  size: 12,
                                  color: c.textSecondary,
                                ),
                              ],
                              if (wide) ...[
                                const SizedBox(height: 18),
                                FilledButton.icon(
                                  onPressed: primary && picks.isNotEmpty
                                      ? () => guard(
                                          () => d.replace(
                                            picks.map((p) => p.song).toList(),
                                          ),
                                        )
                                      : open,
                                  icon: const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 20,
                                  ),
                                  label: Text(
                                    primary
                                        ? t('播放推荐', 'Play mix')
                                        : t('开始收听', 'Start radio'),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (showCovers)
                          SizedBox(
                            width: 140,
                            height: 112,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                for (
                                  var i = math.min(2, picks.length - 1);
                                  i >= 0;
                                  i--
                                )
                                  AnimatedContainer(
                                    duration: reduce
                                        ? Duration.zero
                                        : const Duration(milliseconds: 250),
                                    curve: Curves.easeOutCubic,
                                    transformAlignment: Alignment.center,
                                    transform: Matrix4.identity()
                                      ..translateByDouble(
                                        (i - 1) * (hovered ? 19.0 : 13.0),
                                        0,
                                        0,
                                        1,
                                      )
                                      ..rotateZ(
                                        (i - 1) * (hovered ? .18 : .11),
                                      ),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(14),
                                      boxShadow: [
                                        BoxShadow(
                                          color: c.mask.withValues(alpha: .22),
                                          blurRadius: 12,
                                          offset: const Offset(0, 6),
                                        ),
                                      ],
                                    ),
                                    child: cover(picks[i].song, 100),
                                  ),
                              ],
                            ),
                          )
                        else if (wide)
                          const SizedBox(width: 104)
                        else
                          Icon(
                            Icons.arrow_forward_rounded,
                            size: 18,
                            color: c.primary,
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    return ListView(
      children: [
        if (hasMusic || !short)
          Padding(
            padding: EdgeInsets.only(
              top: short ? 0 : 8,
              bottom: short ? 12 : 24,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                text(greeting, size: short ? 24 : 30, bold: true),
                if (hasMusic) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 16,
                    runSpacing: 4,
                    children: [
                      for (final stat in [
                        (
                          a.local.length,
                          t('首歌曲', a.local.length == 1 ? 'Song' : 'Songs'),
                        ),
                        (
                          totals.albums,
                          t('张专辑', totals.albums == 1 ? 'Album' : 'Albums'),
                        ),
                        (
                          totals.artists,
                          t('位艺人', totals.artists == 1 ? 'Artist' : 'Artists'),
                        ),
                      ])
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            text(stat.$1.toString(), size: 13, bold: true),
                            const SizedBox(width: 4),
                            text(stat.$2, size: 13, color: c.textSecondary),
                          ],
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        if (!hasMusic && a.scanning)
          readingLibrary()
        else if (!hasMusic && featured.values.every((songs) => songs.isEmpty))
          empty(),
        if (hasMusic)
          LayoutBuilder(
            builder: (_, bounds) {
              final tiles = [
                destination(
                  t('每日推荐', 'Daily mix'),
                  t('从你的曲库，发现今天想听的', 'A fresh selection from your library'),
                  Icons.auto_awesome_outlined,
                  () => go(12),
                  primary: true,
                ),
                destination(
                  t('私人 FM', 'My radio'),
                  t('从曲库连续选歌', 'Nonstop picks from your library'),
                  Icons.graphic_eq_rounded,
                  startStation,
                ),
              ];
              return bounds.maxWidth >= 500
                  ? Row(
                      children: [
                        Expanded(child: tiles[0]),
                        const SizedBox(width: 16),
                        Expanded(child: tiles[1]),
                      ],
                    )
                  : Column(
                      children: [
                        tiles[0],
                        const SizedBox(height: 12),
                        tiles[1],
                      ],
                    );
            },
          ),
        if (recent.isNotEmpty) ...[
          sectionTitle(nav[4].$2, () => go(4)),
          for (var i = 0; i < math.min(4, recent.length); i++) row(recent, i),
        ],
        if (hasMusic) ...[
          sectionTitle(t('最近添加', 'Recently added'), () => go(2)),
          strip(a.local),
        ],
        for (final e in featured.entries)
          if (e.value.isNotEmpty &&
              a.plugins.providers('home').contains(e.key)) ...[
            sectionTitle(a.plugins.installed[e.key]?['name'] ?? e.key, () {
              detail = e.value;
              go(
                11,
                name: a.plugins.installed[e.key]?['name'] ?? e.key,
                id: e.key,
              );
            }),
            strip(e.value),
          ],
        const SizedBox(height: 32),
      ],
    );
  }
}

class _LibraryHover extends StatefulWidget {
  const _LibraryHover({required this.builder});
  final Widget Function(bool hovered) builder;

  @override
  State<_LibraryHover> createState() => _LibraryHoverState();
}

class _LibraryHoverState extends State<_LibraryHover> {
  bool hovered = false;
  bool focused = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovered = true),
    onExit: (_) => setState(() => hovered = false),
    child: Focus(
      canRequestFocus: false,
      onFocusChange: (value) => setState(() => focused = value),
      child: widget.builder(hovered || focused),
    ),
  );
}

class _RadioDial extends CustomPainter {
  const _RadioDial(this.accent);
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (var i = 0; i < 12; i++) {
      line.color = accent.withValues(alpha: .42 - i * .025);
      canvas.drawCircle(center, 20 + i * 4.8, line);
    }
    final dot = Paint()..color = accent;
    canvas.drawCircle(center, 9, dot);
    canvas.drawCircle(center + const Offset(-34, -34), 4, dot);
  }

  @override
  bool shouldRepaint(_RadioDial oldDelegate) => accent != oldDelegate.accent;
}

class _CoverShelf extends StatefulWidget {
  const _CoverShelf({
    required this.step,
    required this.back,
    required this.forward,
    required this.builder,
  });
  final double step;
  final String back, forward;
  final Widget Function(ScrollController) builder;
  @override
  State<_CoverShelf> createState() => _CoverShelfState();
}

class _CoverShelfState extends State<_CoverShelf> {
  final controller = ScrollController(keepScrollOffset: false);
  bool before = false, after = false, hover = false;
  void update() {
    if (!mounted ||
        !controller.hasClients ||
        !controller.position.hasContentDimensions) {
      return;
    }
    final p = controller.position;
    if (before != (p.extentBefore > 1) || after != (p.extentAfter > 1)) {
      setState(() {
        before = p.extentBefore > 1;
        after = p.extentAfter > 1;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    controller.addListener(update);
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void move(int dir) {
    final p = controller.position;
    final steps = math.max(1, (p.viewportDimension / widget.step).floor());
    final target = (p.pixels + dir * steps * widget.step)
        .clamp(0.0, p.maxScrollExtent)
        .toDouble();
    if (MediaQuery.disableAnimationsOf(context)) {
      controller.jumpTo(target);
    } else {
      controller.animateTo(
        target,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          WidgetsBinding.instance.addPostFrameCallback((_) => update());
          return false;
        },
        child: MouseRegion(
          onEnter: (_) => setState(() => hover = true),
          onExit: (_) => setState(() => hover = false),
          child: Stack(
            fit: StackFit.expand,
            children: [
              widget.builder(controller),
              if (hover)
                for (final dir in [-1, 1])
                  if (dir < 0 ? before : after)
                    Positioned(
                      top: (widget.step - 20) / 2 - 20,
                      left: dir < 0 ? 4 : null,
                      right: dir > 0 ? 4 : null,
                      child: IconButton.filledTonal(
                        tooltip: dir < 0 ? widget.back : widget.forward,
                        onPressed: () => move(dir),
                        icon: Icon(
                          dir < 0 ? Icons.chevron_left : Icons.chevron_right,
                        ),
                      ),
                    ),
            ],
          ),
        ),
      );
}
