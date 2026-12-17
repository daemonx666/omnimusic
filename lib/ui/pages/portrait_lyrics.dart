part of '../shell.dart';

class _PortraitBackdrop extends StatelessWidget {
  final String? path;
  final Color tint;

  const _PortraitBackdrop({required this.path, required this.tint});

  @override
  Widget build(BuildContext context) {
    final coverPath = path;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(gradient: PortraitPalette.fallback(tint)),
        ),
        if (coverPath != null)
          Image(
            image: ResizeImage(
              FileImage(File(coverPath)),
              width: 1280,
              height: 1280,
              policy: ResizeImagePolicy.fit,
            ),
            fit: BoxFit.cover,
            excludeFromSemantics: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
        const DecoratedBox(
          decoration: BoxDecoration(gradient: PortraitPalette.scrim),
        ),
      ],
    );
  }
}

class _PortraitLyrics extends StatelessWidget {
  final Workspace app;
  final LyricMotion motion;
  final OmniColors colors;
  final String empty;

  const _PortraitLyrics({
    super.key,
    required this.app,
    required this.motion,
    required this.colors,
    required this.empty,
  });

  @override
  Widget build(BuildContext context) {
    final lines = app.lyrics;
    if (lines.isEmpty) {
      return Center(
        child: Text(empty, style: TextStyle(color: colors.textSecondary)),
      );
    }
    final visibleMotion =
        MediaQuery.disableAnimationsOf(context) ||
            !TickerMode.valuesOf(context).enabled
        ? LyricMotion.still
        : motion;
    return LayoutBuilder(
      builder: (_, bounds) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660),
          child: ValueListenableBuilder(
            valueListenable: app.deck.position,
            builder: (_, position, _) {
              final ms = position.inMilliseconds - app.lyricOffset;
              final index = Lyric.active(lines, ms);
              final line = index < 0 ? null : lines[index];
              return _LyricEntrance(
                line: line,
                motion: visibleMotion,
                child: line == null
                    ? const SizedBox.shrink()
                    : SingleChildScrollView(
                        // Every line starts at its top, even after scrolling.
                        key: ValueKey(index),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 12,
                        ),
                        child: _line(line, ms, bounds.biggest.shortestSide),
                      ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _line(Lyric line, int ms, double size) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text.rich(
        TextSpan(
          text: line.words.isEmpty ? line.text : null,
          children: [
            for (final word in line.words)
              TextSpan(
                text: word['text'],
                style: TextStyle(
                  color: ms >= word['start']
                      ? colors.primary
                      : colors.text.withValues(alpha: .72),
                ),
              ),
          ],
        ),
        textAlign: TextAlign.center,
        style: TextStyle(
          color: colors.text,
          fontFamily: app.skin.display,
          fontSize: (size * .10).clamp(28.0, 62.0),
          fontWeight: FontWeight.w800,
          height: 1.16,
          shadows: const [
            Shadow(color: PortraitPalette.textShadow, blurRadius: 16),
          ],
        ),
      ),
      if (app.translation && line.translation.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(
            line.translation,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: colors.textSecondary,
              fontSize: 16,
              height: 1.35,
              shadows: const [
                Shadow(color: PortraitPalette.textShadow, blurRadius: 12),
              ],
            ),
          ),
        ),
    ],
  );
}

class _LyricEntrance extends StatefulWidget {
  final Lyric? line;
  final LyricMotion motion;
  final Widget child;

  const _LyricEntrance({
    required this.line,
    required this.motion,
    required this.child,
  });

  @override
  State<_LyricEntrance> createState() => _LyricEntranceState();
}

class _LyricEntranceState extends State<_LyricEntrance>
    with SingleTickerProviderStateMixin {
  late final _progress = AnimationController(
    vsync: this,
    value: 1,
    duration: const Duration(milliseconds: 320),
  );

  @override
  void didUpdateWidget(_LyricEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.motion != oldWidget.motion || widget.line == null) {
      _progress.value = 1;
    } else if (widget.motion != LyricMotion.still &&
        widget.line != oldWidget.line) {
      _progress.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _progress,
    child: widget.child,
    builder: (_, child) {
      final time = _progress.value;
      if (time == 1) return child!;
      return switch (widget.motion) {
        LyricMotion.still => child!,
        LyricMotion.bounce => Transform.translate(
          offset: Offset(0, 10 * (1 - Curves.easeOutCubic.transform(time))),
          child: Transform.scale(
            scale: .93 + .07 * Curves.easeOutBack.transform(time),
            child: child,
          ),
        ),
        LyricMotion.shake => Transform.translate(
          offset: Offset(4 * math.sin(time * 6 * math.pi) * (1 - time), 0),
          child: child,
        ),
      };
    },
  );
}
