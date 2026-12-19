part of '../shell.dart';

extension _MiniWindow on _Shell {
  Future<void> showMini() => guard(() async {
    // Dialogs and full pages do not fit the small window.
    Navigator.popUntil(context, (route) => route.isFirst);
    try {
      await a.setMini(true);
    } on PlatformException catch (e) {
      if (e.code != 'fullscreen') rethrow;
      toast(t('请先退出全屏', 'Leave full screen first.'));
    }
  });
}

class _MiniPlayer extends StatefulWidget {
  final _Shell shell;
  const _MiniPlayer({required this.shell});
  @override
  State<_MiniPlayer> createState() => _MiniPlayerState();
}

class _MiniPlayerState extends State<_MiniPlayer> {
  static const _closed = 190.0, _open = 440.0;
  _Shell get s => widget.shell;
  bool queue = false;

  Future<void> _toggleQueue() => s.guard(() async {
    final next = !queue;
    await s.a.resizeMini(next ? _open : _closed);
    if (mounted) setState(() => queue = next);
  });

  Future<void> _volume() => showDialog<void>(
    context: context,
    builder: (ctx) => Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: ListenableBuilder(
          listenable: s.a,
          builder: (_, _) => Row(
            children: [
              const Icon(Icons.volume_up_outlined),
              Expanded(
                child: Slider(
                  value: s.d.volume,
                  max: 100,
                  semanticFormatterCallback: (v) =>
                      '${s.t('音量', 'Volume')} ${v.round()}%',
                  onChanged: s.d.setVolume,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _appearance() {
    final app = s.a, t = s.t;
    final spectrum = app.settings['miniSpectrum'] == true;
    final lyrics = app.settings['miniLyrics'] != false;
    return PopupMenuButton<String>(
      tooltip: t('迷你窗外观', 'Mini player appearance'),
      icon: const Icon(Icons.tune, size: 20),
      onSelected: (id) => s.guard(() async {
        switch (id) {
          case 'toggle-lyrics':
            await app.set('miniLyrics', !lyrics);
          case 'toggle-spectrum':
            await app.set('miniSpectrum', !spectrum);
            if (spectrum &&
                app.settings['waveform'] != true &&
                app.settings['spectrum'] != true) {
              app.spectrum.clear();
            }
          default:
            await app.set('miniPreset', id);
        }
      }),
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
          value: 'toggle-lyrics',
          checked: lyrics,
          child: Text(t('单行歌词', 'Synced line')),
        ),
        CheckedPopupMenuItem(
          value: 'toggle-spectrum',
          checked: spectrum,
          child: Text(t('实时频谱', 'Spectrum')),
        ),
        const PopupMenuDivider(),
        for (final e in {
          'player': t('跟随播放页', 'Follow player'),
          'skin': t('皮肤默认', 'Skin defaults'),
          'cover': t('歌曲封面', 'Artwork'),
          for (final e in app.looks.entries) e.key: e.value.name,
        }.entries)
          CheckedPopupMenuItem(
            value: e.key,
            checked: app.miniPreset == e.key,
            child: Text(e.value, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
    );
  }

  Widget _lyric(PlayerLook look) => ValueListenableBuilder(
    valueListenable: s.d.position,
    builder: (_, _, _) {
      final index = s.a.settings['miniLyrics'] == false
          ? -1
          : Lyric.active(s.a.lyrics, s.a.lyricTime);
      return s.text(
        index < 0 ? s.d.current?.artist ?? '' : s.a.lyrics[index].text,
        size: 12 * look.lyricScale.clamp(.85, 1.25),
        color: context.omni.textSecondary,
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni, song = s.d.current;
    final look = s.a.miniLook;
    final colors = c.copyWith(primary: s._accent(look));
    final showSpectrum =
        s.a.settings['miniSpectrum'] == true &&
        !MediaQuery.disableAnimationsOf(context) &&
        song != null &&
        SpectrumAnalyzer.supports(song);
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: c.background),
        if (song != null)
          ExcludeSemantics(
            child: Opacity(opacity: .5, child: s._vinylBackdrop(song, look)),
          ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(
              children: [
                Row(
                  children: [
                    s.cover(song, 48),
                    const SizedBox(width: 10),
                    Expanded(
                      child: MediaQuery.withClampedTextScaling(
                        maxScaleFactor: 1.1,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            s.text(
                              song?.title ?? t('尚未播放', 'Not playing'),
                              bold: true,
                            ),
                            _lyric(look),
                          ],
                        ),
                      ),
                    ),
                    s.icon(
                      s.a.miniOnTop ? Icons.push_pin : Icons.push_pin_outlined,
                      () => s.guard(() => s.a.pinMini(!s.a.miniOnTop)),
                      s.a.miniOnTop
                          ? t('取消置顶', 'Do not keep on top')
                          : t('窗口置顶', 'Keep on top'),
                      color: s.a.miniOnTop ? c.primary : null,
                      size: 17,
                    ),
                    s.icon(
                      Icons.open_in_full,
                      () => s.guard(() => s.a.setMini(false)),
                      t('返回完整窗口', 'Back to full window'),
                      size: 17,
                    ),
                  ],
                ),
                SizedBox(
                  height: 24,
                  child: Stack(
                    alignment: Alignment.bottomCenter,
                    children: [
                      if (showSpectrum)
                        Positioned(
                          top: 0,
                          height: 13,
                          left: 48,
                          right: 48,
                          child: _SpectrumBars(
                            app: s.a,
                            song: song,
                            playing: s.d.playing,
                            color: colors.primary,
                          ),
                        ),
                      s.timeline(colors: colors),
                    ],
                  ),
                ),
                // The controls shrink before they can overflow a narrow window.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    children: [
                      _appearance(),
                      s.icon(
                        Icons.volume_up_outlined,
                        _volume,
                        t('音量', 'Volume'),
                      ),
                      s.icon(
                        Icons.skip_previous_rounded,
                        s.d.skipToPrevious,
                        t('上一首', 'Previous'),
                        size: 26,
                      ),
                      s.playKey(size: 40),
                      s.icon(
                        Icons.skip_next_rounded,
                        s.d.skipToNext,
                        t('下一首', 'Next'),
                        size: 26,
                      ),
                      s.icon(
                        Icons.queue_music_rounded,
                        _toggleQueue,
                        t('播放队列', 'Queue'),
                        color: queue ? colors.primary : null,
                      ),
                    ],
                  ),
                ),
                if (queue) Expanded(child: s.queueList()),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
