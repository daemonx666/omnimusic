part of '../shell.dart';

/// Shows a picture with the crop chosen by the user.
class _Picture extends StatelessWidget {
  final String path;
  final Backdrop crop;
  final int width;
  const _Picture({required this.path, required this.crop, this.width = 1280});

  @override
  Widget build(BuildContext context) {
    final focus = Alignment(crop.x, crop.y);
    return ClipRect(
      child: Transform.scale(
        scale: crop.zoom,
        alignment: focus,
        child: Image(
          image: ResizeImage(
            FileImage(File(path)),
            width: width,
            height: width,
            policy: ResizeImagePolicy.fit,
          ),
          fit: BoxFit.cover,
          width: double.infinity,
          height: double.infinity,
          alignment: focus,
          gaplessPlayback: true,
          excludeFromSemantics: true,
          errorBuilder: (_, _, _) => const SizedBox.shrink(),
        ),
      ),
    );
  }
}

class _PortraitBackdrop extends StatelessWidget {
  final ({String path, Backdrop crop})? picture;
  final Color tint;
  final double dim;

  const _PortraitBackdrop({
    required this.picture,
    required this.tint,
    this.dim = 0,
  });

  @override
  Widget build(BuildContext context) {
    final shown = picture;
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(gradient: PortraitPalette.fallback(tint)),
        ),
        if (shown != null) _Picture(path: shown.path, crop: shown.crop),
        ColoredBox(
          color: PortraitPalette.shade(
            1 - (1 - dim) * (1 - (shown?.crop.dim ?? 0)),
          ),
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
  final PlayerLook look;
  final bool still;
  final OmniColors colors;
  final String empty;
  final ValueChanged<int>? onShare;

  const _PortraitLyrics({
    super.key,
    required this.app,
    required this.look,
    required this.colors,
    required this.empty,
    this.still = false,
    this.onShare,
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
        still ||
            MediaQuery.disableAnimationsOf(context) ||
            !TickerMode.valuesOf(context).enabled
        ? LyricMotion.still
        : look.motion;
    return LayoutBuilder(
      builder: (_, bounds) => Align(
        alignment: Alignment(0, look.lyricPosition),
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
                strength: look.motionStrength,
                child: line == null
                    ? const SizedBox.shrink()
                    : SingleChildScrollView(
                        // Every line starts at its top, even after scrolling.
                        key: ValueKey(index),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 12,
                        ),
                        child: GestureDetector(
                          onLongPress: onShare == null
                              ? null
                              : () => onShare!(index),
                          child: _line(line, ms, bounds.biggest.shortestSide),
                        ),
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
                style: ms >= word['start']
                    ? TextStyle(
                        color: colors.primary,
                        // A span's shadows replace the line's, so keep both.
                        shadows: [
                          const Shadow(
                            color: PortraitPalette.textShadow,
                            blurRadius: 16,
                          ),
                          if (app.skin.glow > 0)
                            Shadow(
                              color: colors.primary.withValues(
                                alpha: .7 * app.skin.glow,
                              ),
                              blurRadius: 22 * app.skin.glow,
                            ),
                        ],
                      )
                    : TextStyle(color: colors.text.withValues(alpha: .72)),
              ),
          ],
        ),
        textAlign: TextAlign.center,
        style: TextStyle(
          color: colors.text,
          fontFamily: app.skin.display,
          fontSize: (size * .10).clamp(28.0, 62.0) * look.lyricScale,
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
              fontSize: 16 * look.lyricScale,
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
  final double strength;
  final Widget child;

  const _LyricEntrance({
    required this.line,
    required this.motion,
    required this.strength,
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
          offset: Offset(
            0,
            10 * widget.strength * (1 - Curves.easeOutCubic.transform(time)),
          ),
          child: Transform.scale(
            scale:
                1 -
                .07 *
                    widget.strength *
                    (1 - Curves.easeOutBack.transform(time)),
            child: child,
          ),
        ),
        LyricMotion.shake => Transform.translate(
          offset: Offset(
            4 * widget.strength * math.sin(time * 6 * math.pi) * (1 - time),
            0,
          ),
          child: child,
        ),
      };
    },
  );
}
