part of '../shell.dart';

extension _ListeningControls on _Shell {
  Widget sleepStatus() => ValueListenableBuilder(
    valueListenable: d.remaining,
    builder: (_, left, _) {
      final active = d.stopAfterTrack || d.sleepUntil != null;
      final value = d.stopAfterTrack
          ? t('播完这首', 'After this song')
          : left == null
          ? t('关闭', 'Off')
          : timeLabel(math.max(0, left.inMilliseconds));
      return ListTile(
        leading: Icon(
          Icons.bedtime_outlined,
          color: active ? c.primary : c.textSecondary,
        ),
        title: Text(t('睡眠定时', 'Sleep timer')),
        subtitle: Text(value),
        onTap: sleepOptions,
        trailing: active
            ? icon(
                Icons.close,
                () => guard(() => d.scheduleSleep()),
                t('取消定时', 'Cancel timer'),
              )
            : null,
      );
    },
  );

  List<Widget> listeningSettings() => [
    sleepStatus(),
    picker(t('定时淡出', 'Sleep fade'), 'fadeSeconds', {
      for (final n in [0, 5, 10, 20, 30, 60])
        n: n == 0 ? t('关闭', 'Off') : t('$n 秒', '$n s'),
    }, 10),
    ListTile(
      leading: const Icon(Icons.equalizer_rounded),
      title: Text(t('均衡器', 'Equalizer')),
      subtitle: Text(
        d.equalizer.on
            ? curveName(d.equalizer) ?? t('自定义', 'Custom')
            : t('关闭', 'Off'),
      ),
      onTap: equalizerPage,
    ),
    ListTile(
      title: text(t('播放速度', 'Playback speed')),
      trailing: text(rateLabel(d.rate), color: c.primary),
      onTap: rateOptions,
    ),
    picker(t('歌曲间淡入淡出', 'Crossfade'), 'crossfade', {
      for (final n in [0, 2, 4, 6, 8, 12])
        n: n == 0 ? t('关闭', 'Off') : t('$n 秒', '$n s'),
    }, 0),
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Text(
        t(
          '仅用于本地歌曲。同一专辑的连续曲目保持无缝播放。',
          'Local tracks only. Consecutive album tracks stay gapless.',
        ),
        style: TextStyle(color: c.textSecondary, fontSize: 12),
      ),
    ),
    SwitchListTile(
      title: Text(t('逐曲音量校正', 'Track normalization')),
      subtitle: Text(
        t('使用音频中的 ReplayGain 标签', 'Uses ReplayGain tags when available'),
      ),
      value: d.normalizeVolume,
      onChanged: (on) => guard(() => d.setNormalization(on)),
    ),
    if (d.current != null)
      ListTile(
        title: Text(t('当前曲目音量', 'Current track gain')),
        trailing: Text('${d.trackGain.toStringAsFixed(1)} dB'),
        onTap: gainControl,
      ),
    SwitchListTile(
      title: Text(t('显示歌词翻译', 'Show translation')),
      value: a.translation,
      onChanged: (v) => guard(() => a.displayOption('translation', v)),
    ),
    if (a.desktop)
      SwitchListTile(
        title: Text(t('桌面歌词', 'Desktop lyrics')),
        value: a.desktopLyrics,
        onChanged: (v) => guard(() => a.displayOption('desktopLyrics', v)),
      ),
  ];

  Future<void> sleepOptions() => guard(() async {
    final minutes = await choose(t('睡眠定时', 'Sleep timer'), {
      if (d.current != null) -1: t('播完这首停止', 'Stop after this track'),
      for (final n in [15, 30, 45, 60, 90]) n: t('$n 分钟', '$n min'),
      -2: t('自定义分钟数', 'Custom minutes'),
      if (d.stopAfterTrack || d.sleepUntil != null)
        0: t('取消定时', 'Cancel timer'),
    });
    if (minutes == null) return;
    final custom = minutes == -2
        ? await ask(t('分钟数（1–1440）', 'Minutes (1–1440)'))
        : null;
    if (minutes == -2 && custom == null) return;
    final value = minutes == -2 ? int.tryParse(custom!) : minutes;
    if (value == null || minutes == -2 && (value < 1 || value > 1440)) {
      toast(t('请输入 1 到 1440 的整数', 'Enter a whole number from 1 to 1440'));
      return;
    }
    await d.scheduleSleep(
      after: value > 0 ? Duration(minutes: value) : null,
      endOfTrack: value == -1,
      fade: a.settings['fadeSeconds'] ?? 10,
    );
  });

  Future<void> gainControl() => guard(() async {
    final song = d.current;
    if (song == null) return;
    var gain = d.trackGain;
    final selected = await showDialog<double>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text(t('当前曲目音量', 'Current track gain')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              text(song.title, bold: true),
              const SizedBox(height: 12),
              Text('${gain.toStringAsFixed(1)} dB'),
              Slider(
                value: gain,
                min: -18,
                max: 6,
                divisions: 48,
                onChanged: (v) => update(() => gain = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 0.0),
              child: Text(t('重置', 'Reset')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, gain),
              child: Text(t('保存', 'Save')),
            ),
          ],
        ),
      ),
    );
    if (selected != null && d.current?.key == song.key) {
      await d.setTrackGain(selected);
    }
  });

  Future<void> playbackOptions(Song song) => guard(() async {
    final action = await choose(t('播放与歌词', 'Playback and lyrics'), {
      'timer': d.stopAfterTrack
          ? t('定时 · 播完停止', 'Timer · End of track')
          : d.remaining.value != null
          ? '${t("定时", "Timer")} · ${timeLabel(d.remaining.value!.inMilliseconds)}'
          : t('睡眠定时', 'Sleep timer'),
      'rate': '${t('播放速度', 'Speed')} · ${rateLabel(d.rate)}',
      'equalizer':
          '${t('均衡器', 'Equalizer')} · ${d.equalizer.on ? curveName(d.equalizer) ?? t('自定义', 'Custom') : t('关闭', 'Off')}',
      'gain': t('逐曲音量校正', 'Track gain'),
      'lyrics': t('匹配歌词', 'Match lyrics'),
      'offset': '${t("歌词偏移", "Lyric offset")} · ${a.lyricOffset} ms',
      'translation': a.translation
          ? t('隐藏翻译', 'Hide translation')
          : t('显示翻译', 'Show translation'),
      if (a.desktop)
        'floating': a.desktopLyrics
            ? t('关闭桌面歌词', 'Hide desktop lyrics')
            : t('开启桌面歌词', 'Show desktop lyrics'),
      if (a.lan.open && a.lan.pairs.isNotEmpty)
        'handoff': t('接力到其他设备', 'Continue on another device'),
      if (d.radio != null && personalized)
        'less': t('减少同类推荐', 'Play less like this'),
    });
    if (action == null || !mounted) return;
    switch (action) {
      case 'timer':
        await sleepOptions();
      case 'rate':
        await rateOptions();
      case 'equalizer':
        await equalizerPage();
      case 'gain':
        await gainControl();
      case 'lyrics':
        await manualLyrics(song);
      case 'offset':
        await adjustLyrics(song);
      case 'translation':
        await a.displayOption('translation', !a.translation);
      case 'floating':
        await a.displayOption('desktopLyrics', !a.desktopLyrics);
      case 'less':
        await a.collections.reduce(song);
        if (song.key == d.current?.key) await d.skipToNext();
      case 'handoff':
        final target = await choose(t('选择设备', 'Choose a device'), {
          for (final p in a.lan.peers.values)
            if (p.secure && a.lan.pairs.containsKey(p.pin)) p: p.name,
        });
        if (target != null) await handoffTo(target);
    }
  });

  Future<void> adjustLyrics(Song song) async {
    var offset = a.lyricOffset;
    final result = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          void step(int amount) =>
              update(() => offset = (offset + amount).clamp(-60000, 60000));
          final index = Lyric.active(
            a.lyrics,
            d.position.value.inMilliseconds - offset,
          );
          return AlertDialog(
            title: Text(t('歌词偏移', 'Lyric offset')),
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (index >= 0) text(a.lyrics[index].text, bold: true),
                  const SizedBox(height: 12),
                  Text(
                    '${offset > 0 ? "+" : ""}$offset ms',
                    style: Theme.of(ctx).textTheme.titleLarge,
                  ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      TextButton(
                        onPressed: () => step(-100),
                        child: Text(t('提前 0.1 秒', 'Earlier 0.1 s')),
                      ),
                      TextButton(
                        onPressed: () => step(100),
                        child: Text(t('推迟 0.1 秒', 'Later 0.1 s')),
                      ),
                    ],
                  ),
                  Slider(
                    min: -60000,
                    max: 60000,
                    divisions: 1200,
                    value: offset.toDouble(),
                    onChanged: (v) => update(() => offset = v.round()),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, 0),
                child: Text(t('重置', 'Reset')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, offset),
                child: Text(t('保存', 'Save')),
              ),
            ],
          );
        },
      ),
    );
    if (result != null) await a.offsetLyrics(song, result);
  }

  Future<void> manualLyrics(Song song) async {
    final action = await choose(t('匹配歌词', 'Match lyrics'), {
      '@local': t('选择本地 LRC', 'Select local LRC'),
      for (final id in a.plugins.providers('searchLyrics')) id: sourceLabel(id),
      '@auto': t('恢复自动匹配', 'Use automatic matching'),
    });
    if (action == null) return;
    if (action == '@auto') {
      await a.bindLyrics(song, null);
      return;
    }
    Json result;
    if (action == '@local') {
      final files = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['lrc'],
        withData: false,
      );
      final file = files?.files.firstOrNull;
      if (file == null || file.path == null) return;
      if (file.size > 2097152) throw const FormatException('LRC too large');
      result = {'lrc': await File(file.path!).readAsString()};
    } else {
      final title = await ask(t('歌名', 'Title'), song.title);
      if (title == null) return;
      final artist = await ask(t('艺人', 'Artist'), song.artist);
      if (artist == null) return;
      result = await a.matchLyrics(song, action, title, artist);
    }
    final lines = Lyric.parse(result);
    if (lines.isEmpty) {
      toast(t('没有可用歌词', 'No lyrics found'));
      return;
    }
    if (await confirm(
      t('绑定到《${song.title}》？', 'Use for ${song.title}?'),
      lines.take(6).map((l) => l.text).join('\n'),
    )) {
      await a.bindLyrics(song, result);
    }
  }
}
