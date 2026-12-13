part of '../shell.dart';

extension _Sources on _Shell {
  String category(Category kind) => switch (kind) {
    Category.source => t('音源', 'Music'),
    Category.lyrics => t('歌词', 'Lyrics'),
    Category.skin => t('皮肤', 'Themes'),
    Category.download => t('下载', 'Download'),
    Category.other => t('扩展', 'Extension'),
  };
  IconData categoryIcon(Category kind) => switch (kind) {
    Category.source => Icons.graphic_eq_rounded,
    Category.lyrics => Icons.lyrics_outlined,
    Category.skin => Icons.palette_outlined,
    Category.download => Icons.downloading_rounded,
    Category.other => Icons.extension_outlined,
  };
  String originLabel(String source) => source.startsWith('builtin:')
      ? t('应用内置', 'Included in the app')
      : source.startsWith('paste:')
      ? t('粘贴的列表', 'Pasted list')
      : source_list.sourceLabel(source);
  String failureText(Object problem) {
    final reason = problem is FormatException
        ? problem.message
        : problem.toString();
    if (reason.startsWith('LX Music')) {
      return t(
        '识别为洛雪音源，当前缺少 LX 宿主接口。',
        'LX Music requires an unsupported host API.',
      );
    }
    if (reason.startsWith('MusicFree')) {
      return t(
        '识别为 MusicFree / CommonJS 脚本，请使用 ES 模块版本。',
        'MusicFree / CommonJS requires an ES module adapter.',
      );
    }
    if (problem is SocketException || problem is TimeoutException) {
      return t('连接失败，请检查网络后重试。', 'Connection failed. Please retry.');
    }
    if (problem is GitHubRateLimit) {
      final until = problem.retryAt?.toLocal();
      if (until == null) {
        return t(
          'GitHub 暂时限流，请稍后重试或导入本地 ZIP。',
          'GitHub rate limit reached. Retry later or import a local ZIP.',
        );
      }
      final stamp = until.toString().substring(5, 19);
      return t(
        'GitHub 暂时限流，$stamp 后重试或导入本地 ZIP。',
        'GitHub rate limit reached. Retry after $stamp or import a local ZIP.',
      );
    }
    if (problem is HttpException) {
      return '${t("下载失败", "Download failed")} · ${problem.message}';
    }
    if (problem is FileSystemException) {
      return t(
        '文件无法读取。请重新选取文件或原始目录。',
        'Cannot access file. Select the original folder or file again.',
      );
    }
    if (problem is! FormatException) {
      return t(
        '无法识别文件，请检查压缩包和插件清单。',
        'Unrecognized file. Check the ZIP and manifest.',
      );
    }
    return switch (reason) {
      'Multiple plugins · choose a subfolder' => t(
        '包含多个插件，请选择具体插件目录或 GitHub 子目录。',
        reason,
      ),
      'No valid HTTPS audio entries' => t('没有可播放的 HTTPS 条目，请检查地址和格式。', reason),
      'Missing entry · import the original folder or ZIP' => t(
        '找不到配套文件，请导入原始文件夹或 ZIP。',
        reason,
      ),
      'Missing plugin.json' => t('缺少 plugin.json，请确认选中了插件目录。', reason),
      'HTTPS required' => t('请填写 HTTPS 地址或 GitHub 仓库名。', reason),
      'HLS requires its original HTTPS URL' => t(
        '请粘贴 HLS 原始链接，不能单独导入分片列表。',
        reason,
      ),
      'Missing stream, download or searchLyrics export' => t(
        '未识别到播放、下载或歌词接口。',
        reason,
      ),
      _ => '${t("导入失败", "Import failed")} · $reason',
    };
  }

  Future<String?> pasteSource() async {
    var input = '';
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('粘贴音源', 'Paste source')),
        content: SizedBox(
          width: 460,
          child: TextField(
            autofocus: true,
            minLines: 3,
            maxLines: 7,
            onChanged: (s) => input = s,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              hintText: t(
                '作者/仓库、HTTPS 地址或播放列表内容',
                'owner/repo, HTTPS link or playlist text',
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () {
              if (input.trim().isNotEmpty) Navigator.pop(ctx, input.trim());
            },
            child: Text(t('识别', 'Inspect')),
          ),
        ],
      ),
    );
  }

  Future<void> pluginSource() => guard(() async {
    final type = await choose(t('导入音源或插件', 'Import source or plugin'), {
      0: t('粘贴链接、仓库名或列表', 'Paste URL, repository or list'),
      1: t('选择文件夹', 'Choose folder'),
      2: t('选择文件 · ZIP、JS、JSON、M3U、PLS', 'Choose ZIP, JS, JSON, M3U or PLS'),
    });
    if (!mounted || type == null) return;
    String? source;
    if (type == 0) {
      source = await pasteSource();
      if (source == null) return;
      if (p.isAbsolute(source) || source.startsWith('file:')) {
        toast(t('本地文件请使用文件选择器', 'Use the file picker for local files'));
        return;
      }
      if (RegExp(r'^[\w.-]+/[\w.-]+$').hasMatch(source)) {
        source = 'https://github.com/$source';
      }
    } else if (type == 1) {
      source = await pickDirectory();
    } else {
      source = (await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: false,
      ))?.files.single.path;
    }
    if (source != null && mounted) await install(source);
  });
  Future<bool> preview(Bundle b, Json? old) async {
    final same = a.plugins.sameSource(old, b);
    final label = old == null
        ? t('安装', 'Install')
        : same
        ? t('更新', 'Update')
        : t('替换', 'Replace');
    final types = kinds(b.capabilities);
    final list = b.catalog;
    final perm = b.permissions;
    final domains = List<String>.from(perm['network'] ?? []);
    final prior = List<String>.from(old?['permissions']?['network'] ?? []);
    final additions = domains.where((d) => !prior.contains(d)).toList();
    String catalogSize(source_list.SourceList catalog) {
      final n = catalog.entries.length;
      final streams = catalog.entries
          .where((row) => row['live'] == true)
          .length;
      if (streams == 0) return t('$n 首歌曲', n == 1 ? '1 track' : '$n tracks');
      if (streams == n) {
        return t('$n 个电台', n == 1 ? '1 station' : '$n stations');
      }
      return t('$n 项', '$n entries');
    }

    final summary = [
      b.format,
      if (types.isNotEmpty) types.map(category).join(' · '),
      if (list != null) catalogSize(list) else 'v${b.version}',
    ];
    final author = b.manifest['author'];
    final fingerprint = b.checksum;
    final iosBlocked =
        Platform.isIOS && b.catalog == null && b.manifest['main'] != null;
    final signature = b.signatureVerified
        ? '${t('签名有效 · 公钥指纹', 'Signature valid · key fingerprint')}\n${b.signerFingerprint}'
        : t('未签名', 'Unsigned');
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 18,
              vertical: 26,
            ),
            title: Text(
              b.manifest['name'],
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      summary.join('   ·   '),
                      style: TextStyle(
                        color: c.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (author != null) Text(author.toString()),
                    SelectableText(
                      signature,
                      style: TextStyle(
                        color: b.signatureVerified ? c.success : c.warning,
                        fontSize: 12,
                      ),
                    ),
                    if (b.format == 'LX subset')
                      Text(
                        t(
                          '仅支持已声明的 LX 播放接口；安装后可手动输入曲目 ID。其他宿主能力不支持。',
                          'Only the declared LX playback interface is supported. Enter a track ID after installation; other host APIs are unavailable.',
                        ),
                        style: TextStyle(color: c.warning),
                      ),
                    if (iosBlocked)
                      Text(
                        t(
                          'iOS 不支持运行外部 JavaScript。',
                          'External JavaScript is disabled on iOS.',
                        ),
                        style: TextStyle(color: c.warning),
                      ),
                    SelectableText(
                      originLabel(b.source),
                      style: TextStyle(color: c.textSecondary, fontSize: 13),
                    ),
                    if (old != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        same
                            ? '${t("已安装", "Installed")} · ${old["count"] ?? old["version"]} → ${list?.entries.length ?? b.version}'
                            : t(
                                '相同 ID 来自其他来源。替换会清除原有设置和登录信息。',
                                'Replacing a different source clears its settings and login.',
                              ),
                        style: TextStyle(color: same ? c.primary : c.danger),
                      ),
                    ],
                    if (old != null && same) ...[
                      section(t('版本摘要', 'Release changes')),
                      if (b.releaseSummary.isNotEmpty)
                        Text(
                          b.releaseSummary,
                          maxLines: 12,
                          overflow: TextOverflow.ellipsis,
                        ),
                      Text(
                        [
                          if (b.capabilities
                              .toSet()
                              .difference(Set<String>.from(old['features']))
                              .isNotEmpty)
                            '${t("新增能力", "New features")} · ${b.capabilities.toSet().difference(Set<String>.from(old["features"])).join(", ")}',
                          if (Set<String>.from(old['features'])
                              .difference(b.capabilities.toSet())
                              .isNotEmpty)
                            '${t("移除能力", "Removed features")} · ${Set<String>.from(old["features"]).difference(b.capabilities.toSet()).join(", ")}',
                          if (list != null)
                            '${t("曲目变化", "Track count change")} · ${list.entries.length - ((old["count"] as int?) ?? 0)}',
                          if (b.releaseSummary.isEmpty && list == null)
                            '${t("文件", "Files")} · ${b.files.length}  ${t("内容摘要", "SHA-256")} · ${b.checksum.substring(0, 12)}',
                        ].join('\n'),
                      ),
                    ],
                    if (list != null) ...[
                      section(t('曲目预览', 'Preview')),
                      for (final row in list.entries.take(4))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: text(
                            '${row["name"]}  ·  ${row["artist"]}',
                            size: 13,
                          ),
                        ),
                      if (list.skipped > 0)
                        Text(
                          t(
                            '已跳过 ${list.skipped} 条重复或无效地址',
                            '${list.skipped} duplicate or invalid entries skipped',
                          ),
                          style: TextStyle(color: c.warning),
                        ),
                    ],
                    section(t('网络权限', 'Network access')),
                    Text(
                      domains.isEmpty ? t('无', 'None') : domains.join(' · '),
                    ),
                    if (old != null && additions.isNotEmpty)
                      Text(
                        '${t("新增", "Added")}  ${additions.join(", ")}',
                        style: TextStyle(color: c.warning),
                      ),
                    if (perm['player'] != null)
                      Text('${t("播放信息", "Player")} · ${perm["player"]}'),
                    if (b.unsupported.isNotEmpty)
                      Text(
                        '${t("不支持", "Unsupported")}  ${b.unsupported.join(", ")}',
                        style: TextStyle(color: c.warning),
                      ),
                    if (types.contains(Category.lyrics) &&
                        b.capabilities.contains('searchLyrics'))
                      Text(
                        t(
                          '查词时插件可读取歌名、艺人、专辑和时长。',
                          'Lyrics lookup shares title, artist, album and duration.',
                        ),
                      ),
                    if (b.manifest['main'] != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          t(
                            '包含 JavaScript，仅安装你信任的插件。',
                            'Contains JavaScript. Only install trusted code.',
                          ),
                          style: TextStyle(color: c.warning),
                        ),
                      ),
                    const SizedBox(height: 10),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: text(t('文件与接口', 'Package details'), size: 13),
                      children: [
                        SelectableText(
                          '${b.id}\n${b.capabilities.join(", ")}\n$signature\nSHA-256\n$fingerprint',
                          style: TextStyle(
                            color: c.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: iosBlocked ? null : () => Navigator.pop(ctx, true),
                child: Text(label),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> install(
    String source, {
    Bundle? candidate,
    Preset? preset,
  }) async {
    if (importing || source.isEmpty) return;
    importing = true;
    busySource = preset?.id ?? source;
    importError = null;
    redraw();
    try {
      final b = candidate ?? await (preset?.resolve() ?? Bundle.load(source));
      final old = a.plugins.installed[b.id];
      if (!mounted) return;
      if (a.plugins.sameSource(old, b) && old?['checksum'] == b.checksum) {
        if (a.plugins.updates.remove(b.id) != null ||
            old?['releaseTag'] != b.releaseTag) {
          old!['releaseTag'] = b.releaseTag;
          await a.plugins.save(b.id);
        }
        showInstalled = true;
        categoryFilter = null;
        go(7);
        toast(t('相同内容已安装', 'Already installed'));
        return;
      }
      busySource = null;
      redraw();
      if (!await preview(b, old) || !mounted) return;
      busySource = preset?.id ?? source;
      redraw();
      if (a.plugins.installed[b.id] != old) {
        throw const FormatException('Plugin changed. Please retry.');
      }
      await a.plugins.install(b);
      if (old != null && a.settings['skin'] == b.id) {
        await a.refreshUpdatedSkin(b.id, old);
      }
      if (!mounted) return;
      categoryFilter = null;
      showInstalled = true;
      go(7);
      final skinError = a.settings['skin'] == b.id
          ? (a.plugins.installed[b.id]?['error'])
          : null;
      toast(
        skinError?.toString() ??
            t('已安装 ${b.manifest["name"]}', 'Installed ${b.manifest["name"]}'),
      );
      if (old?['features']?.contains('home') == true ||
          b.capabilities.contains('home')) {
        unawaited(refreshHomeSource(b.id));
      }
      if (query.text.isNotEmpty) search(query.text);
    } catch (e) {
      importError = failureText(e);
      a.log(importError!);
      toast(importError!);
    } finally {
      importing = false;
      busySource = null;
      redraw();
    }
  }

  Future<void> openSource(String id) => guard(() async {
    final m = a.plugins.installed[id]!;
    if (!m['enabled']) {
      await pluginActions(id);
      return;
    }
    if (m['skin'] != null) {
      await a.applySkin(id);
      final error = a.plugins.installed[id]?['error'];
      if (error != null) toast(error.toString());
      return;
    }
    if (a.plugins.providers('home').contains(id)) {
      final result = await a.plugins.call(id, 'home');
      final list = [
        ...online(id, result),
        for (final s in result['sections'] ?? []) ...online(id, s),
      ];
      if (list.isNotEmpty) {
        detail = list;
        go(11, name: m['name'], id: id);
        return;
      }
    }
    if (a.plugins.providers('search').contains(id)) {
      go(1);
      return;
    }
    if (m['format'] == 'LX subset' &&
        a.plugins.providers('stream').contains(id)) {
      await manualLxTrack(id);
      return;
    }
    await pluginActions(id);
  });
  Future<void> manualLxTrack(String id) async {
    final songId = await ask(
      t('来源曲目 ID / songmid', 'Source track ID / songmid'),
    );
    if (songId == null || !mounted) return;
    if (!RegExp(r'^[a-zA-Z0-9_.-]{1,128}$').hasMatch(songId)) {
      toast(t('请输入有效的曲目标识', 'Enter a valid track ID'));
      return;
    }
    final title = await ask(t('曲目名称', 'Track title'), songId);
    if (title == null || !mounted) return;
    final quality = await choose(t('选择音质', 'Select quality'), {
      'low': t('低', 'Low'),
      'standard': t('标准', 'Standard'),
      'high': t('高', 'High'),
      'super': t('无损', 'Lossless'),
    });
    if (quality == null || !mounted) return;
    if (!await confirm(
      t('确认播放授权', 'Confirm playback permission'),
      t(
        '请确认你有权播放此曲目。此适配器仅支持已声明的 LX 接口；需要其他字段或宿主能力的音源可能无法播放。',
        'Confirm that you are authorized to play this track. Only the declared LX interface is supported; sources requiring other fields or host APIs may fail.',
      ),
    )) {
      return;
    }
    if (!mounted || !a.plugins.providers('stream').contains(id)) return;
    final song = Song.online(id, {
      'id': songId,
      'songmid': songId,
      'title': title,
      'qualities': ['low', 'standard', 'high', 'super'],
    }).withQuality(quality);
    await d.replace([song]);
  }

  Widget presetRow(Preset entry) {
    final old = a.plugins.installed[entry.id];
    final exists = old?['source'] == (entry.repo ?? 'builtin:${entry.id}');
    final updateRadio =
        exists && entry.id == SomaRadio.id && old?['version'] == '1.0.0';
    final accent = switch (entry.id) {
      'omni.amber' => c.warning,
      'omni.sage' => c.success,
      'omni.radio' => c.coverAccent,
      _ => c.primary,
    };
    final label = updateRadio
        ? t('更新', 'Update')
        : exists
        ? t('查看', 'View')
        : entry.repo != null
        ? t('获取', 'Get')
        : t('安装', 'Install');
    void tap() {
      if (exists && !updateRadio) {
        showInstalled = true;
        categoryFilter = null;
        redraw();
        return;
      }
      install(entry.repo ?? entry.id, preset: entry);
    }

    return Material(
      color: c.surface,
      borderRadius: BorderRadius.circular(a.skin.radius),
      child: InkWell(
        borderRadius: BorderRadius.circular(a.skin.radius),
        onTap: busySource == null ? tap : null,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: mobile ? 10 : 16,
            vertical: 14,
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(a.skin.radius),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color.lerp(c.surface, accent, .24)!,
                      Color.lerp(c.surface, accent, .07)!,
                    ],
                  ),
                ),
                child: Icon(
                  switch (entry.id) {
                    'omni.studio' => Icons.album_outlined,
                    'omni.radio' => Icons.radio_outlined,
                    _ => categoryIcon(entry.kind),
                  },
                  color: Color.lerp(accent, c.text, .24)!,
                  size: 25,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    text(entry.name, bold: true, size: 15),
                    const SizedBox(height: 4),
                    Text(
                      t(entry.zh, entry.en),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: c.textSecondary, fontSize: 12),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 5),
              if (busySource == entry.id)
                const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                TextButton(
                  onPressed: busySource == null ? tap : null,
                  child: Text(label),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget pluginsPage() {
    final installed = a.plugins.installed;
    final packs = presets
        .where(
          (p) =>
              categoryFilter == null ||
              p.kind == categoryFilter ||
              (categoryFilter == Category.download && p.id == 'omni.studio'),
        )
        .toList();
    final entries = installed.entries
        .where(
          (e) =>
              categoryFilter == null ||
              kinds(e.value['features']).contains(categoryFilter),
        )
        .toList();
    return ListView(
      key: ValueKey((showInstalled, categoryFilter)),
      children: [
        heading(nav[7].$2, [
          icon(
            Icons.travel_explore,
            discovery,
            t('社区插件市场', 'Community plugin market'),
          ),
          FilledButton.icon(
            onPressed: busySource == null ? pluginSource : null,
            icon: const Icon(Icons.add, size: 18),
            label: Text(t('导入', 'Import')),
          ),
        ]),
        if (busySource != null) const LinearProgressIndicator(minHeight: 2),
        if (importError != null)
          Row(
            children: [
              Expanded(
                child: Text(importError!, style: TextStyle(color: c.danger)),
              ),
              icon(Icons.close, () {
                importError = null;
                redraw();
              }, t('关闭', 'Close')),
            ],
          ),
        Row(
          children: [
            for (final on in [false, true])
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: InkWell(
                  onTap: () {
                    showInstalled = on;
                    categoryFilter = null;
                    redraw();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          color: on == showInstalled ? c.primary : c.border,
                          width: 2,
                        ),
                      ),
                    ),
                    child: text(
                      on
                          ? '${t("已安装", "Installed")}  ${installed.length}'
                          : t('精选', 'Featured'),
                      size: 15,
                      bold: on == showInstalled,
                      color: on == showInstalled ? c.primary : c.textSecondary,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final k in <Category?>[
                null,
                Category.source,
                Category.lyrics,
                Category.download,
                Category.skin,
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    showCheckmark: false,
                    selected: categoryFilter == k,
                    label: Text(k == null ? t('全部', 'All') : category(k)),
                    onSelected: (_) {
                      categoryFilter = k;
                      redraw();
                    },
                  ),
                ),
            ],
          ),
        ),
        if (!showInstalled)
          for (final community in [false, true])
            if (packs.any((p) => (p.repo != null) == community)) ...[
              section(
                community
                    ? t('社区音源 · GitHub', 'Community · GitHub')
                    : t('随应用提供', 'Included'),
              ),
              LayoutBuilder(
                builder: (_, box) {
                  final columns = box.maxWidth >= 760 ? 2 : 1;
                  return Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final e in packs)
                        if ((e.repo != null) == community)
                          SizedBox(
                            width:
                                (box.maxWidth - (columns - 1) * 10) / columns,
                            child: presetRow(e),
                          ),
                    ],
                  );
                },
              ),
            ],
        if (showInstalled) ...[
          const SizedBox(height: 12),
          if (entries.isEmpty)
            Center(
              child: TextButton(
                onPressed: () {
                  showInstalled = false;
                  redraw();
                },
                child: Text(t('浏览精选插件', 'Browse featured plugins')),
              ),
            ),
          for (final entry in entries) installedRow(entry.key, entry.value),
          ...lyricsOrder(),
        ],
        const SizedBox(height: 32),
      ],
    );
  }

  Widget installedRow(String id, Json m) {
    final enabled = m['enabled'] == true, features = kinds(m['features']);
    final update = a.plugins.updates[id];
    final permissionsChanged =
        update != null &&
        jsonEncode(update.permissions) != jsonEncode(m['permissions'] ?? {});
    final kind = features.firstOrNull ?? Category.other;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: c.surface,
        borderRadius: BorderRadius.circular(a.skin.radius),
        child: InkWell(
          onTap: () => openSource(id),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
            child: Row(
              children: [
                if (!mobile) ...[
                  Icon(
                    categoryIcon(kind),
                    color: enabled ? c.primary : c.textDisabled,
                  ),
                  const SizedBox(width: 14),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      text(m['name'], bold: true),
                      text(
                        [
                          features.map(category).join(' · '),
                          m['format'] ?? 'plugin.json',
                          if (m['count'] != null)
                            '${m["count"]}'
                          else
                            'v${m["version"]}',
                        ].join('  ·  '),
                        size: 12,
                        color: c.textSecondary,
                      ),
                      text(
                        originLabel(m['source']),
                        size: 12,
                        color: c.textSecondary,
                      ),
                      if (update != null)
                        Text(
                          permissionsChanged
                              ? t('有更新（需要确认权限）', 'Update · Review permissions')
                              : t('有更新，需确认', 'Review update'),
                          style: TextStyle(
                            color: permissionsChanged ? c.warning : c.primary,
                            fontSize: 13,
                          ),
                        ),
                      if (m['error'] != null)
                        text(m['error'], size: 12, color: c.warning),
                      if (id == a.settings['skin'] &&
                          a.skin.warnings.isNotEmpty)
                        text(
                          t(
                            '已回退的颜色 · ${a.skin.warnings.join(', ')}',
                            'Color fallback · ${a.skin.warnings.join(', ')}',
                          ),
                          size: 12,
                          color: c.warning,
                        ),
                    ],
                  ),
                ),
                Switch(
                  value: enabled,
                  onChanged: (v) => guard(() async {
                    m['enabled'] = v;
                    if (!v) {
                      a.plugins.revoke(id);
                      a.downloads.revoke(id);
                    }
                    m['failures'] = 0;
                    await a.plugins.save(id);
                    if (!v && a.settings['skin'] == id) await a.applySkin(null);
                    if (query.text.isNotEmpty) search(query.text);
                    await loadHome();
                  }),
                ),
                icon(
                  Icons.more_horiz,
                  () => pluginActions(id),
                  t('管理', 'Manage'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
