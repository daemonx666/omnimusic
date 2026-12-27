part of '../shell.dart';

extension _Player on _Shell {
  Widget cover(Song? s, double side) {
    final path = s?.cover;
    final fallback = s != null && !mobile
        ? CustomPaint(
            painter: _SleeveArt(s.album.trim().isEmpty ? s.key : s.album),
          )
        : DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [c.coverAccent, c.primary, c.text],
              ),
            ),
            child: Center(
              child: Icon(
                Icons.album_rounded,
                size: side * .55,
                color: c.onPrimary.withValues(alpha: .78),
              ),
            ),
          );
    return SizedBox.square(
      dimension: side,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          math.min(side * .17, a.skin.radius),
        ),
        child: path == null
            ? fallback
            : Image.file(
                File(path),
                fit: BoxFit.cover,
                cacheWidth: (side * 2).ceil(),
                errorBuilder: (_, _, _) => fallback,
              ),
      ),
    );
  }

  void toggle() {
    if (d.current == null) return;
    if (d.playing || (!mobile && d.startingPlayback)) {
      d.pause();
    } else {
      d.play();
    }
  }

  Widget playKey({double size = 40, OmniColors? colors}) {
    final starting = !mobile && d.startingPlayback;
    final file = a.skin.icons[d.playing || starting ? 'pause' : 'play'];
    return IconButton.filled(
      // A small button still takes a 48 point touch target.
      style: IconButton.styleFrom(
        fixedSize: Size.square(size),
        minimumSize: Size.square(size),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.padded,
      ),
      onPressed: d.current == null ? null : toggle,
      tooltip: starting
          ? t('取消加载', 'Cancel loading')
          : d.playing
          ? t('暂停', 'Pause')
          : t('播放', 'Play'),
      icon: starting
          ? Stack(
              alignment: Alignment.center,
              children: [
                SizedBox.square(
                  dimension: size * .72,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: (colors ?? c).onPrimary,
                  ),
                ),
                Icon(
                  Icons.pause_rounded,
                  size: size * .44,
                  color: (colors ?? c).onPrimary,
                ),
              ],
            )
          : file == null
          ? Icon(
              d.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: size * .7,
              // The app icon theme would otherwise replace the filled color.
              color: d.current == null ? null : (colors ?? c).onPrimary,
            )
          : SvgPicture.file(File(file), width: size * .6),
    );
  }

  Widget controls({bool large = false, OmniColors? colors}) => Row(
    mainAxisSize: MainAxisSize.min,
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      icon(
        [
          Icons.arrow_right_alt,
          Icons.repeat,
          Icons.repeat_one,
          Icons.shuffle,
        ][d.mode.index],
        () => d.setMode(Mode.values[(d.mode.index + 1) % Mode.values.length]),
        [
          t('顺序', 'In order'),
          t('列表循环', 'Repeat'),
          t('单曲循环', 'Repeat one'),
          t('随机', 'Shuffle'),
        ][d.mode.index],
        color: d.mode == Mode.normal
            ? (colors ?? c).textSecondary
            : (colors ?? c).primary,
      ),
      icon(
        Icons.skip_previous_rounded,
        d.skipToPrevious,
        t('上一首', 'Previous'),
        size: large ? 36 : 25,
      ),
      if (large && a.skin.glow > 0)
        DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: (colors ?? c).primary.withValues(
                  alpha: .45 * a.skin.glow,
                ),
                blurRadius: 24,
              ),
            ],
          ),
          child: playKey(size: 58, colors: colors),
        )
      else
        playKey(size: large ? 58 : 36, colors: colors),
      icon(
        Icons.skip_next_rounded,
        d.skipToNext,
        t('下一首', 'Next'),
        size: large ? 36 : 25,
      ),
      icon(Icons.queue_music_rounded, queue, t('播放队列', 'Queue')),
    ],
  );

  /// The file's format and quality, such as FLAC · 24-BIT · 96 kHz.
  String? formatLabel(Song song) {
    final quality = song.quality?.trim();
    if (quality != null && quality.isNotEmpty) return quality.toUpperCase();
    final format = song.meta['format']?.toString().trim();
    if (format != null && format.isNotEmpty) return format.toUpperCase();
    final path = song.path;
    if (path == null) return null;
    final ext = p.extension(path).replaceFirst('.', '');
    return ext.isEmpty ? null : ext.toUpperCase();
  }

  Spectrum? _waveformFor(Song song) {
    if (a.spectrum.showing(song)) return a.spectrum.current.value;
    // show() clears the previous result. Defer it until dependent widgets
    // have finished building so they never render another track's waveform.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          d.current?.key == song.key &&
          a.settings['waveform'] == true) {
        a.spectrum.show(song);
      }
    });
    return null;
  }

  Widget timeline({
    OmniColors? colors,
    ValueChanged<bool>? onScrub,
    bool waveform = false,
    bool stacked = false,
  }) => RepaintBoundary(
    child: ListenableBuilder(
      listenable: Listenable.merge([d.position, d.length, a.spectrum.current]),
      builder: (context, _) {
        final end = d.length.value.inMilliseconds,
            ms = d.position.value.inMilliseconds;
        final song = d.current;
        final shape =
            waveform &&
                TickerMode.valuesOf(context).enabled &&
                song != null &&
                a.settings['waveform'] == true &&
                SpectrumAnalyzer.supports(song)
            ? _waveformFor(song)
            : null;
        final palette = colors ?? c;
        final bar = shape != null && end > 0
            ? _Waveform(
                spectrum: shape,
                position: ms,
                length: end,
                loop: d.loop?.key == song!.key ? d.loop : null,
                played: palette.primary,
                rest: palette.text.withValues(alpha: .28),
                label: t('播放进度', 'Playback position'),
                onScrub: onScrub,
                glow: a.skin.glow,
                onSeek: (v) => d.seek(Duration(milliseconds: v)),
              )
            : SizedBox(
                height: 20,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 12,
                    ),
                  ),
                  child: Slider(
                    value: ms.clamp(0, math.max(0, end)).toDouble(),
                    max: math.max(end, 1).toDouble(),
                    activeColor: colors?.primary,
                    inactiveColor: colors?.text.withValues(alpha: .28),
                    onChangeStart: onScrub == null
                        ? null
                        : (_) => onScrub(true),
                    onChanged: end == 0
                        ? null
                        : (v) => d.position.value = Duration(
                            milliseconds: v.round(),
                          ),
                    onChangeEnd: (v) async {
                      try {
                        await d.seek(Duration(milliseconds: v.round()));
                      } finally {
                        onScrub?.call(false);
                      }
                    },
                  ),
                ),
              );
        final now = text(timeLabel(ms), size: 11, color: palette.textSecondary);
        if (!stacked) {
          return Row(
            children: [
              now,
              Expanded(child: bar),
              text(timeLabel(end), size: 11, color: palette.textSecondary),
            ],
          );
        }
        // The bar spans the width, with the times and format below it.
        final badge = song == null ? null : formatLabel(song);
        final left = math.max(0, end - ms);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            bar,
            const SizedBox(height: 4),
            Row(
              children: [
                now,
                Expanded(
                  child: badge == null
                      ? const SizedBox.shrink()
                      : Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: palette.primary.withValues(alpha: .5),
                              ),
                            ),
                            child: Text(
                              badge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10,
                                letterSpacing: .6,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: palette.primary,
                              ),
                            ),
                          ),
                        ),
                ),
                text(
                  end == 0 ? timeLabel(0) : '-${timeLabel(left)}',
                  size: 11,
                  color: palette.textSecondary,
                ),
              ],
            ),
          ],
        );
      },
    ),
  );
  Widget playerBar() {
    if (a.desktop && !mobile) return _desktopPlayerBar();
    final s = d.current, phone = mobile;
    return GestureDetector(
      onVerticalDragEnd: phone && s != null
          ? (event) {
              if ((event.primaryVelocity ?? 0) < -320) nowPlaying();
            }
          : null,
      onHorizontalDragEnd: phone
          ? (e) {
              if ((e.primaryVelocity ?? 0) < 0) {
                d.skipToNext();
              } else {
                d.skipToPrevious();
              }
            }
          : null,
      child: panel(
        radius: phone && a.skin.floatingTabs ? 18 : 0,
        margin: phone && a.skin.floatingTabs
            ? const EdgeInsets.fromLTRB(10, 6, 10, 0)
            : EdgeInsets.zero,
        child: Container(
          height: phone ? 60 : 72,
          padding: EdgeInsets.symmetric(horizontal: phone ? 12 : 20),
          child: Row(
            children: [
              Expanded(
                flex: 3,
                child: InkWell(
                  onTap: s == null ? null : nowPlaying,
                  child: Row(
                    children: [
                      Hero(tag: 'cover', child: cover(s, 44)),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            text(
                              s?.title ?? t('尚未播放', 'Not playing'),
                              bold: true,
                            ),
                            if (s != null)
                              text(s.artist, size: 12, color: c.textSecondary),
                          ],
                        ),
                      ),
                      if (!phone && s != null) heart(s),
                    ],
                  ),
                ),
              ),
              if (phone) ...[
                playKey(size: 34),
                icon(Icons.queue_music, queue, t('播放队列', 'Queue')),
              ] else ...[
                Expanded(
                  flex: 4,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [controls(), timeline()],
                  ),
                ),
                Expanded(
                  flex: 3,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (s != null)
                        Flexible(
                          child: text(
                            s.quality ??
                                s.meta['format']?.toString().toUpperCase() ??
                                a.sourceName(s),
                            size: 11,
                            color: c.primary,
                          ),
                        ),
                      if (a.desktop)
                        icon(
                          Icons.picture_in_picture_alt_outlined,
                          () => showMini(),
                          t('迷你播放器', 'Mini player'),
                        ),
                      icon(
                        Icons.lyrics_outlined,
                        s == null ? null : nowPlaying,
                        t('歌词', 'Lyrics'),
                      ),
                      icon(
                        d.volume > 0
                            ? Icons.volume_up_outlined
                            : Icons.volume_off,
                        () => d.setVolume(d.volume > 0 ? 0 : 85),
                        t('音量', 'Volume'),
                      ),
                      Flexible(
                        child: Slider(
                          value: d.volume,
                          max: 100,
                          onChanged: d.setVolume,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _mobileQueueList() => ReorderableListView.builder(
    buildDefaultDragHandles: false,
    itemCount: d.tracks.length,
    onReorderItem: (from, to) => d.move(from, to),
    itemBuilder: (_, i) {
      final s = d.tracks[i];
      return ListTile(
        key: ValueKey('$i-${s.key}'),
        leading: cover(s, 38),
        title: text(s.title, color: d.index == i ? c.primary : c.text),
        subtitle: text(s.artist, size: 12),
        onTap: () => d.select(i),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            icon(Icons.close, () => d.removeAt(i), t('移除', 'Remove')),
            ReorderableDragStartListener(
              index: i,
              child: const Icon(Icons.drag_handle),
            ),
          ],
        ),
      );
    },
  );

  void queue() {
    if (a.desktop && !mobile) {
      _desktopQueue();
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => ListenableBuilder(
        listenable: a,
        builder: (_, _) => SizedBox(
          height: MediaQuery.sizeOf(ctx).height * .65,
          child: Column(
            children: [
              ListTile(
                title: text(
                  '${t("播放队列", "Queue")}   ${d.tracks.length}',
                  size: 18,
                  bold: true,
                ),
                trailing: icon(Icons.clear_all, () async {
                  await d.edit((q) => q.clear());
                  if (ctx.mounted) Navigator.pop(ctx);
                }, t('清空队列', 'Clear queue')),
              ),
              Expanded(child: queueList()),
            ],
          ),
        ),
      ),
    );
  }

  void _playerAppearance(BuildContext context, Song song) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      // Leave room to tap outside on small screens.
      constraints: BoxConstraints(
        maxWidth: 640,
        maxHeight: MediaQuery.sizeOf(context).height * .85,
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: a,
          builder: (_, _) {
            final look = a.playerLook, style = a.playerStyle;
            Widget title(String value) => Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 6),
              child: Text(value, style: Theme.of(ctx).textTheme.titleMedium),
            );
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  title(t('播放外观', 'Player appearance')),
                  _lookChoices('layout', layoutNames, style['layout']),
                  if (look.layout == PlayerLayout.portraitLyrics) ...[
                    title(t('歌词动效', 'Lyric motion')),
                    _lookChoices(
                      'lyricMotion',
                      motionNames,
                      style['lyricMotion'],
                    ),
                  ],
                  title(t('背景', 'Background')),
                  _lookChoices(
                    'backdrop',
                    {
                      for (final e in backdropNames.entries)
                        if (e.key != BackdropSource.skin.name ||
                            a.skin.background != null ||
                            style['backdrop'] == e.key)
                          e.key: e.value,
                    },
                    style['backdrop'],
                    before: (value) async {
                      if (value != BackdropSource.custom.name ||
                          a.backdropImage != null) {
                        return true;
                      }
                      Navigator.pop(ctx);
                      await editBackdrop();
                      return a.backdropImage != null;
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t('频谱', 'Spectrum')),
                    subtitle: Text(
                      t('仅本地歌曲，20 分钟以内', 'Local tracks up to 20 minutes'),
                    ),
                    value: a.settings['spectrum'] == true,
                    onChanged: (on) => guard(() async {
                      await a.set('spectrum', on);
                      if (!on) a.spectrum.clear();
                    }),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t('波形进度条', 'Waveform seek bar')),
                    subtitle: Text(
                      t(
                        '点按或拖动跳转，范围同上',
                        'Tap or drag to seek. Same tracks as above.',
                      ),
                    ),
                    value: a.settings['waveform'] == true,
                    onChanged: (on) => guard(() => a.set('waveform', on)),
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          unawaited(editLook(song));
                        },
                        icon: const Icon(Icons.tune_rounded),
                        label: Text(t('预览与调整', 'Preview and adjust')),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          unawaited(editBackdrop());
                        },
                        icon: const Icon(Icons.image_outlined),
                        label: Text(t('自选图片', 'Choose picture')),
                      ),
                      if (a.lyrics.isNotEmpty)
                        OutlinedButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            shareLyrics(song, null);
                          },
                          icon: const Icon(Icons.ios_share),
                          label: Text(t('歌词分享图', 'Share lyrics')),
                        ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Map<String, String> get layoutNames => {
    PlayerLayout.vinyl.name: t('经典黑胶', 'Classic vinyl'),
    PlayerLayout.portraitLyrics.name: t('竖屏歌词', 'Portrait lyrics'),
    PlayerLayout.artwork.name: t('封面卡片', 'Cover card'),
  };
  Map<String, String> get motionNames => {
    LyricMotion.still.name: t('静态', 'Still'),
    LyricMotion.bounce.name: t('轻弹', 'Bounce'),
    LyricMotion.shake.name: t('微抖', 'Shake'),
  };
  Map<String, String> get backdropNames => {
    BackdropSource.cover.name: t('歌曲封面', 'Artwork'),
    BackdropSource.custom.name: t('自选图片', 'My picture'),
    BackdropSource.skin.name: t('皮肤背景', 'Skin picture'),
  };

  Widget _lookChoices(
    String key,
    Map<String, String> choices,
    Object? selected, {
    Future<bool> Function(String?)? before,
  }) => Wrap(
    spacing: 8,
    children: [
      for (final choice in {null: t('跟随皮肤', 'Use skin'), ...choices}.entries)
        ChoiceChip(
          label: Text(choice.value),
          selected: selected == choice.key,
          onSelected: (choose) {
            if (!choose) return;
            guard(() async {
              if (before != null && !await before(choice.key)) return;
              await a.styleOption(key, choice.key);
            });
          },
        ),
    ],
  );

  Widget _vinylBackdrop(Song song, PlayerLook look) {
    final picture = a.pictureFor(look, song);
    if (picture != null && picture.path != song.cover) {
      return Opacity(
        opacity: (1 - picture.crop.dim) * (1 - look.dim),
        child: _Picture(path: picture.path, crop: picture.crop),
      );
    }
    final path = song.cover;
    if (path == null) {
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [c.primarySoft, c.background],
          ),
        ),
      );
    }
    return ImageFiltered(
      imageFilter: ui.ImageFilter.blur(sigmaX: 45, sigmaY: 45),
      child: Image.file(
        File(path),
        fit: BoxFit.cover,
        opacity: AlwaysStoppedAnimation(.25 * (1 - look.dim)),
        cacheWidth: 320,
        errorBuilder: (_, _, _) => ColoredBox(color: c.primarySoft),
      ),
    );
  }

  Widget _vinylContent(Song song, PlayerLook look, {bool preview = false}) {
    final disc = LayoutBuilder(
      builder: (_, bounds) => Center(
        child: _Vinyl(
          playing: d.playing,
          side: math.min(430, bounds.biggest.shortestSide * .9),
          art: (size) => cover(song, size),
        ),
      ),
    );
    final lines = _Lyrics(
      a,
      t('暂无歌词', 'No lyrics available'),
      scale: look.lyricScale,
      accent: _accent(look),
      onShare: preview ? null : (i) => shareLyrics(song, i),
    );
    if (preview) {
      return Column(
        children: [
          Expanded(flex: 3, child: disc),
          Expanded(flex: 2, child: lines),
        ],
      );
    }
    return mobile
        ? PageView(children: [disc, lines])
        : Row(
            children: [
              Expanded(child: disc),
              Expanded(child: lines),
            ],
          );
  }

  /// A large cover card with the title below. Swipe for lyrics on a phone.
  Widget _artworkContent(Song song, PlayerLook look, {bool preview = false}) {
    final spectrum =
        !preview &&
        a.settings['spectrum'] == true &&
        SpectrumAnalyzer.supports(song);
    final still = MediaQuery.disableAnimationsOf(context);
    final card = LayoutBuilder(
      builder: (_, box) {
        final side = math.max(
          120.0,
          math.min(400.0, math.min(box.maxWidth, box.maxHeight - 96)),
        );
        final radius = BorderRadius.circular(
          math.min(side * .17, a.skin.radius),
        );
        return Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            AnimatedScale(
              // The cover settles back a little while paused.
              scale: d.playing || preview ? 1 : .9,
              duration: still
                  ? Duration.zero
                  : const Duration(milliseconds: 320),
              curve: Curves.easeOutCubic,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  boxShadow: [
                    BoxShadow(
                      color: c.shadow,
                      blurRadius: 40,
                      offset: const Offset(0, 18),
                    ),
                    if (a.skin.glow > 0)
                      BoxShadow(
                        color: c.primary.withValues(alpha: .22 * a.skin.glow),
                        blurRadius: 60,
                        offset: const Offset(0, 24),
                      ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: radius,
                  child: Stack(
                    children: [
                      if (preview)
                        cover(song, side)
                      else
                        Hero(tag: 'cover', child: cover(song, side)),
                      if (spectrum)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          // Without a clip the blur would cover the
                          // whole cover, not just the strip.
                          child: ClipRect(
                            child: BackdropFilter(
                              enabled: song.cover != null,
                              filter: ui.ImageFilter.blur(
                                sigmaX: 16,
                                sigmaY: 16,
                              ),
                              child: Container(
                                color: c.background.withValues(alpha: .55),
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  10,
                                  14,
                                  10,
                                ),
                                child: _SpectrumBars(
                                  app: a,
                                  song: song,
                                  playing: d.playing,
                                  color: c.primary,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            // The editor preview already shows the title above.
            if (!preview) const SizedBox(height: 24),
            if (!preview)
              SizedBox(
                width: side,
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          text(song.title, bold: true, size: 24),
                          text(song.artist, size: 16, color: c.textSecondary),
                        ],
                      ),
                    ),
                    heart(song),
                  ],
                ),
              ),
          ],
        );
      },
    );
    if (preview) return card;
    final lines = _Lyrics(
      a,
      t('暂无歌词', 'No lyrics available'),
      scale: look.lyricScale,
      accent: _accent(look),
      onShare: (i) => shareLyrics(song, i),
    );
    return mobile
        ? PageView(children: [card, lines])
        : Row(
            children: [
              Expanded(child: card),
              Expanded(child: lines),
            ],
          );
  }

  Widget _nowPlayingPage(
    BuildContext context,
    Song song, {
    required bool scrubbing,
    required ValueChanged<bool> onScrub,
  }) {
    final look = a.playerLook;
    final portrait = look.layout == PlayerLayout.portraitLyrics;
    final artwork = look.layout == PlayerLayout.artwork;
    final colors = portrait ? PortraitPalette.colors(c, _accent(look)) : c;
    final appearance = icon(
      Icons.palette_outlined,
      () => _playerAppearance(context, song),
      t('播放外观', 'Player appearance'),
    );
    final page = Scaffold(
      body: Stack(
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
          SafeArea(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragEnd: (e) {
                if ((e.primaryVelocity ?? 0) > 340) Navigator.pop(context);
              },
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: mobile ? 20 : 44,
                  vertical: 14,
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        icon(
                          Icons.keyboard_arrow_down,
                          () => Navigator.pop(context),
                          t('收起', 'Close'),
                          size: 30,
                        ),
                        Expanded(
                          // The cover card shows the title, so the top
                          // names where the music comes from.
                          child: artwork
                              ? Column(
                                  children: [
                                    text(
                                      t('正在播放', 'Now playing'),
                                      size: 11,
                                      color: colors.textSecondary,
                                    ),
                                    text(
                                      song.album.isEmpty
                                          ? a.sourceName(song)
                                          : song.album,
                                      bold: true,
                                      color: colors.text,
                                    ),
                                  ],
                                )
                              : Column(
                                  children: [
                                    text(
                                      song.title,
                                      bold: true,
                                      size: 18,
                                      color: colors.text,
                                    ),
                                    text(
                                      song.artist,
                                      color: colors.textSecondary,
                                    ),
                                  ],
                                ),
                        ),
                        if (!artwork) heart(song, colors: colors),
                        if (!mobile) appearance,
                        icon(
                          d.stopAfterTrack || d.sleepUntil != null
                              ? Icons.bedtime
                              : Icons.tune_rounded,
                          () => playbackOptions(song),
                          t('播放与歌词', 'Playback and lyrics'),
                        ),
                        icon(
                          Icons.more_horiz,
                          () => menu(song),
                          t('更多', 'More'),
                        ),
                      ],
                    ),
                    Expanded(
                      child: portrait
                          ? _PortraitLyrics(
                              key: ValueKey(song.key),
                              app: a,
                              look: look,
                              still: scrubbing || !d.playing,
                              onShare: (i) => shareLyrics(song, i),
                              colors: colors,
                              empty: t('暂无歌词', 'No lyrics available'),
                            )
                          : artwork
                          ? _artworkContent(song, look)
                          : _vinylContent(song, look),
                    ),
                    if (!artwork &&
                        a.settings['spectrum'] == true &&
                        SpectrumAnalyzer.supports(song))
                      _SpectrumBars(
                        app: a,
                        song: song,
                        playing: d.playing && !scrubbing,
                        color: colors.primary,
                      ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 650),
                      child: timeline(
                        colors: portrait ? colors : null,
                        onScrub: onScrub,
                        waveform: true,
                        stacked: artwork,
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (a.skin.glass)
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 460),
                        child: panel(
                          radius: 40,
                          overPicture: a.pictureFor(look, song) != null,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Center(
                              child: controls(large: true, colors: colors),
                            ),
                          ),
                        ),
                      )
                    else
                      controls(large: true, colors: colors),
                    if (mobile)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          if (a.downloads.downloadable(song))
                            icon(
                              Icons.download_outlined,
                              () => guard(() => a.downloads.add(song)),
                              nav[5].$2,
                            ),
                          appearance,
                          if (song.path != null)
                            icon(
                              Icons.devices,
                              () => guard(() => sendFiles([song])),
                              nav[6].$2,
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
    if (!portrait) return page;
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        iconTheme: theme.iconTheme.copyWith(color: colors.textSecondary),
        colorScheme: theme.colorScheme.copyWith(
          primary: colors.primary,
          onPrimary: colors.onPrimary,
          onSurface: colors.text,
          onSurfaceVariant: colors.textSecondary,
        ),
      ),
      child: AnnotatedRegion(value: PortraitPalette.statusBar, child: page),
    );
  }

  void nowPlaying() {
    var pendingScrubs = 0;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 340);
    Navigator.push(
      context,
      PageRouteBuilder<void>(
        transitionDuration: duration,
        transitionsBuilder: (_, animation, _, child) => SlideTransition(
          position: animation.drive(
            Tween(
              begin: const Offset(0, 1),
              end: Offset.zero,
            ).chain(CurveTween(curve: Curves.easeOutCubic)),
          ),
          child: child,
        ),
        pageBuilder: (_, _, _) => StatefulBuilder(
          builder: (ctx, setState) => ListenableBuilder(
            listenable: a,
            builder: (_, _) {
              final song = d.current;
              if (song == null) return Scaffold(appBar: AppBar());
              return _nowPlayingPage(
                ctx,
                song,
                scrubbing: pendingScrubs > 0,
                onScrub: (value) {
                  final count = value
                      ? pendingScrubs + 1
                      : math.max(0, pendingScrubs - 1);
                  if (ctx.mounted && count != pendingScrubs) {
                    setState(() => pendingScrubs = count);
                  }
                },
              );
            },
          ),
        ),
      ),
    );
  }
}

class _Grooves extends CustomPainter {
  const _Grooves(this.color);
  final Color color;

  @override
  void paint(ui.Canvas canvas, Size size) {
    final brush = ui.Paint()
      ..color = color
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = 1;
    final center = size.center(Offset.zero);
    for (int i = 0; i < 28; i++) {
      final radius = size.shortestSide * (.488 - i * .007) - .5;
      if (radius > 0) canvas.drawCircle(center, radius, brush);
    }
  }

  @override
  bool shouldRepaint(_Grooves oldDelegate) => oldDelegate.color != color;
}

class _Vinyl extends StatefulWidget {
  final bool playing;
  final double side;
  final Widget Function(double) art;
  const _Vinyl({required this.playing, required this.side, required this.art});
  @override
  State<_Vinyl> createState() => _VinylState();
}

class _VinylState extends State<_Vinyl> with WidgetsBindingObserver {
  static const _revolution = Duration(seconds: 24);
  final _turns = ValueNotifier(0.0);
  late final spin = Animation<double>.fromValueListenable(_turns);
  bool _spinning = false;
  double _start = 0;
  int _first = 0;
  bool _visible = false;
  bool _active = false;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    _active = binding.lifecycleState == AppLifecycleState.resumed;
  }

  void syncSpin() {
    if (!widget.playing || !_visible || !_active) {
      _spinning = false;
      _beat.remove(_turn);
      return;
    }
    if (_spinning) return;
    _spinning = true;
    _start = _turns.value;
    _first = _beat.tick;
    _beat.add(_turn);
  }

  // The label moves only 0.75 degrees in 50 ms. Don't schedule a frame
  // on every display refresh.
  void _turn() {
    final steps = _revolution.inMilliseconds ~/ _Beat.period.inMilliseconds;
    _turns.value = (_start + ((_beat.tick - _first) % steps) / steps) % 1.0;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    syncSpin();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible =
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    syncSpin();
  }

  @override
  void didUpdateWidget(_Vinyl old) {
    super.didUpdateWidget(old);
    if (old.playing != widget.playing) syncSpin();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _beat.remove(_turn);
    _turns.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.omni,
        side = widget.side,
        base = OmniColors.dark.background,
        shine = OmniColors.dark.textDisabled;
    return SizedBox.square(
      dimension: side,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // The record is circular, so its grooves, highlights and cast
          // shadow stay in place. Only the smaller label repaints as it spins.
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: c.shadow,
                    blurRadius: 34,
                    offset: const Offset(0, 18),
                  ),
                ],
                gradient: SweepGradient(
                  colors: [base, shine, base, base, shine, base, base],
                  stops: const [0, .11, .22, .47, .61, .72, 1],
                ),
              ),
              child: CustomPaint(
                painter: _Grooves(base.withValues(alpha: .38)),
              ),
            ),
          ),
          Center(
            child: Hero(
              tag: 'cover',
              child: SizedBox.square(
                dimension: side * .56,
                child: RepaintBoundary(
                  child: ClipOval(
                    child: RotationTransition(
                      turns: spin,
                      child: widget.art(side * .56),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: -side * .05,
            right: side * .1,
            child: AnimatedRotation(
              turns: widget.playing ? .065 : -.02,
              alignment: Alignment.topCenter,
              duration: const Duration(milliseconds: 450),
              child: Column(
                children: [
                  Icon(
                    Icons.radio_button_checked,
                    color: c.primary,
                    size: side * .09,
                  ),
                  Container(
                    width: side * .016,
                    height: side * .23,
                    color: c.textSecondary,
                  ),
                  Container(
                    height: side * .09,
                    width: side * .035,
                    color: c.primary,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Lyrics extends StatefulWidget {
  final Workspace app;
  final String empty;
  final double scale;
  final Color? accent;
  final ValueChanged<int>? onShare;
  const _Lyrics(
    this.app,
    this.empty, {
    this.scale = 1,
    this.accent,
    this.onShare,
  });
  @override
  State<_Lyrics> createState() => _LyricsState();
}

class _LyricsState extends State<_Lyrics> {
  final scroll = ScrollController();
  int current = -2;
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.app,
        c = context.omni.copyWith(primary: widget.accent),
        extent = 80 * widget.scale,
        glow = a.skin.glow;
    // Sung words glow in the accent colour when the skin asks for it.
    final lit = glow == 0
        ? null
        : [
            Shadow(
              color: c.primary.withValues(alpha: .7 * glow),
              blurRadius: 16 * glow,
            ),
          ];
    if (a.lyrics.isEmpty) return Center(child: Text(widget.empty));
    return LayoutBuilder(
      builder: (_, box) => ValueListenableBuilder(
        valueListenable: a.deck.position,
        builder: (_, pos, _) {
          final ms = pos.inMilliseconds - a.lyricOffset,
              idx = Lyric.active(a.lyrics, ms);
          if (current != idx) {
            current = idx;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (scroll.hasClients) {
                scroll.animateTo(
                  (idx * extent).clamp(0, scroll.position.maxScrollExtent),
                  duration: const Duration(milliseconds: 360),
                  curve: Curves.easeOut,
                );
              }
            });
          }
          return ListView.builder(
            controller: scroll,
            itemExtent: extent,
            padding: EdgeInsets.symmetric(
              vertical: math.max(0, (box.maxHeight - extent) / 2),
            ),
            itemCount: a.lyrics.length,
            itemBuilder: (_, i) {
              final l = a.lyrics[i], on = i == idx;
              // Lines further from the one being sung fade a little, but
              // never below what stays readable.
              final away = (i - idx).abs();
              final fade = glow == 0 || on
                  ? 1.0
                  : away == 1
                  ? .85
                  : away == 2
                  ? .75
                  : .65;
              return InkWell(
                onLongPress: widget.onShare == null
                    ? null
                    : () => widget.onShare!(i),
                onTap: () => a.deck.seek(
                  Duration(milliseconds: math.max(0, l.ms + a.lyricOffset)),
                ),
                child: Center(
                  child: AnimatedDefaultTextStyle(
                    style: TextStyle(
                      fontSize: (on ? 21 : 16) * widget.scale,
                      color: on
                          ? c.primary
                          : c.textSecondary.withValues(
                              alpha: c.textSecondary.a * fade,
                            ),
                      fontWeight: on ? FontWeight.w700 : FontWeight.w400,
                      shadows: on && l.words.isEmpty ? lit : null,
                    ),
                    duration: const Duration(milliseconds: 200),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          if (!on || l.words.isEmpty)
                            TextSpan(text: l.text)
                          else
                            for (final word in l.words)
                              TextSpan(
                                text: word['text'],
                                style: ms >= word['start']
                                    ? TextStyle(color: c.primary, shadows: lit)
                                    : TextStyle(color: c.textSecondary),
                              ),
                          if (a.translation && l.translation.isNotEmpty)
                            TextSpan(
                              text: '\n${l.translation}',
                              style: TextStyle(fontSize: 13 * widget.scale),
                            ),
                        ],
                      ),
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// Keeps scrub previews local so decoder progress cannot pull the thumb away.
