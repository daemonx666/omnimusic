import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:app_links/app_links.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_release.dart';
import '../core/db/store.dart';
import '../core/download/files.dart';
import '../core/library/scanner.dart';
import '../core/library/tag_edit.dart';
import '../core/library/aggregate.dart';
import '../core/library/backup.dart';
import '../core/library/clip_encoder.dart';
import '../core/library/collection.dart';
import '../core/library/health.dart';
import '../core/library/lyrics.dart';
import '../core/library/lyric_clip.dart';
import '../core/library/migration.dart';
import '../core/library/playlist_import.dart';
import '../core/servers/personal.dart';
import '../core/player/deck.dart';
import '../core/player/equalizer.dart';
import '../core/player/spectrum.dart';
import '../core/plugins/package.dart';
import '../core/plugins/presets.dart';
import '../core/plugins/source_list.dart' as source_list;
import '../core/skins/builtin.dart';
import '../core/skins/player_look.dart';
import '../core/skins/skin.dart';
import '../core/sync/journal.dart';
import '../core/transfer/lan.dart';
import '../workspace.dart';
import 'theme/omni_colors.dart';
import 'theme/portrait_palette.dart';

part 'pages/library.dart';
part 'pages/manage.dart';
part 'pages/sources.dart';
part 'pages/settings.dart';
part 'pages/player.dart';
part 'pages/portrait_lyrics.dart';
part 'pages/spectrum.dart';
part 'pages/looks.dart';
part 'pages/equalizer.dart';
part 'pages/playlist_import.dart';
part 'pages/migration.dart';
part 'pages/tag_editor.dart';
part 'pages/mini_player.dart';
part 'pages/backup.dart';
part 'pages/lyric_share.dart';
part 'pages/lyric_clip.dart';
part 'pages/lan.dart';
part 'pages/market.dart';
part 'pages/listening.dart';
part 'pages/personal.dart';
part 'pages/discovery.dart';
part 'pages/aggregate.dart';

String timeLabel(int ms) =>
    '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, "0")}';
String sizeLabel(int n) => switch (n) {
  >= 1073741824 => '${(n / 1073741824).toStringAsFixed(1)} GB',
  >= 1048576 => '${(n / 1048576).toStringAsFixed(1)} MB',
  >= 1024 => '${(n / 1024).toStringAsFixed(1)} KB',
  _ => '$n B',
};
typedef Place = ({int page, String? name, String? id});

class Shell extends StatefulWidget {
  final Workspace app;
  const Shell({super.key, required this.app});
  @override
  State<Shell> createState() => _Shell();
}

class _Shell extends State<Shell> with WidgetsBindingObserver {
  Workspace get a => widget.app;
  Deck get d => a.deck;
  OmniColors get c => context.omni;
  bool get mobile => MediaQuery.sizeOf(context).width < 770;
  String t(String zh, String en) => a.lang == 'zh' ? zh : en;
  final query = TextEditingController();
  final focus = FocusNode();
  final history = <Place>[(page: 0, name: null, id: null)];
  int cursor = 0, group = 0, sort = 0;
  SmartRule? libraryFilter;
  Object? filterRevision;
  List<Song> filteredSongs = const [];
  Place get place => history[cursor];
  int get page => place.page;
  Mix? get mix => a.journal.playlists[place.id];
  final chosen = <String>{};
  List<Song> detail = [];
  final remote = <String, List<Song>>{}, featured = <String, List<Song>>{};
  final errors = <String, String>{};
  final hints = <String>{};
  final collections = <String, List<Json>>{};
  String searchKind = 'tracks';
  ({String list, String item, Song original})? rematching;
  ({String key, Duration at})? _loopStart;
  Object? dailyKey;
  Object? _libraryVersion;
  String? localPhrase;
  List<Song> localHits = [];
  List<Pick> daily = [];
  bool listsExpanded = true;
  bool get aggregate => a.settings['aggregate'] != false || rematching != null;
  bool get personalized => a.settings['personalized'] != false;
  String? smartId;
  List<Mix> get orderedLists => [
    for (final id in {
      ...List<String>.from(a.settings['listOrder'] ?? []),
      ...a.journal.playlists.keys,
    })
      if (a.journal.playlists[id] != null) a.journal.playlists[id]!,
  ];
  Timer? delay;
  int generation = 0, homeGeneration = 0;
  String? busySource, importError;
  bool importing = false;
  bool _resumeMusicImport = false;
  bool showInstalled = false;
  Category? categoryFilter;
  StreamSubscription<Uri>? links;
  List<(IconData, String)> get nav => [
    (Icons.home_outlined, t('首页', 'Home')),
    (Icons.search, t('搜索', 'Search')),
    (Icons.library_music_outlined, t('曲库', 'Library')),
    (Icons.favorite_border, t('喜欢的歌', 'Liked songs')),
    (Icons.history, t('最近播放', 'History')),
    (Icons.download_outlined, t('下载', 'Downloads')),
    (Icons.devices_outlined, t('设备与互传', 'Devices')),
    (Icons.extension_outlined, t('插件', 'Plugins')),
    (Icons.settings_outlined, t('设置', 'Settings')),
    (Icons.palette_outlined, t('皮肤', 'Skins')),
  ];
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    a.homeSourcesVersion.addListener(_refreshHomeSources);
    a.accept = (name, files, size) =>
        confirm('$name · ${sizeLabel(size)}', files.take(12).join('\n'));
    a.downloads.approveMedia = (id, host) => confirm(
      t('本次运行允许读取媒体？', 'Allow media for this session?'),
      '$id\n$host',
    );
    a.personal.approveMedia = a.downloads.approveMedia;
    a.onNotice = toast;
    a.onMusicAccessDenied = _musicAccessNotice;
    a.onPrompt = (j) {
      final value = j['args'][0];
      if (j['method'] == 'open') {
        launchUrl(Uri.parse(value), mode: LaunchMode.externalApplication);
      } else {
        showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(value['text'] ?? 'OmniMusic'),
            content: value['qr'] == null
                ? null
                : SizedBox.square(
                    dimension: 200,
                    child: QrImageView(
                      data: value['qr'],
                      backgroundColor: OmniColors.light.surface,
                    ),
                  ),
          ),
        );
      }
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (Platform.isAndroid ||
          Platform.isMacOS ||
          Platform.isIOS ||
          Platform.isWindows) {
        links = AppLinks().uriLinkStream.listen((uri) {
          if (uri.scheme == 'omnimusic' &&
              uri.host == 'install-plugin' &&
              RegExp(
                r'^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$',
              ).hasMatch(uri.queryParameters['repo'] ?? '')) {
            install('https://github.com/${uri.queryParameters['repo']}');
          }
        }, onError: (Object e) => a.log(e.toString()));
      }
      loadHome();
    });
  }

  void _refreshHomeSources() {
    final id = a.homeSourcesVersion.value.$2;
    if (mounted && id != null) unawaited(refreshHomeSource(id));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      a.foreground(true);
      if (_resumeMusicImport) {
        // Only continue the requested device import. Never repeat a sharing
        // action or show another permission dialog when returning from Settings.
        _resumeMusicImport = false;
        unawaited(guard(() => a.addRoot('@media', prompt: false)));
      }
    } else {
      if (state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.detached) {
        a.foreground(false);
        PaintingBinding.instance.imageCache.clear();
      }
      d.persist();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    a.homeSourcesVersion.removeListener(_refreshHomeSources);
    a.accept = null;
    a.onNotice = null;
    a.onMusicAccessDenied = null;
    a.onPrompt = null;
    a.downloads.approveMedia = null;
    a.personal.approveMedia = null;
    links?.cancel();
    delay?.cancel();
    query.dispose();
    focus.dispose();
    super.dispose();
  }

  void redraw() {
    if (mounted) setState(() {});
  }

  void go(int i, {String? name, String? id}) {
    chosen.clear();
    if (i != 1) rematching = null;
    if ((page: i, name: name, id: id) != place) {
      history.removeRange(cursor + 1, history.length);
      history.add((page: i, name: name, id: id));
      cursor++;
    }
    redraw();
    if (i == 1) focus.requestFocus();
  }

  void back(int n) {
    chosen.clear();
    if (cursor + n < 0 || cursor + n >= history.length) return;
    cursor += n;
    if (page != 1) rematching = null;
    redraw();
  }

  void toast(String text, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          action: action,
          persist: false,
          duration: Duration(seconds: action == null ? 3 : 7),
        ),
      );
  }

  void _musicAccessNotice(MusicAccessDenied error) {
    if (!mounted) return;
    final prompt = error.audio
        ? (error.playback
              ? t(
                  '请允许访问“音乐和音频”，然后重新播放',
                  'Allow Music and audio access, then try playing again.',
                )
              : t(
                  '导入需要“音乐和音频”权限',
                  'Allow Music and audio access to import tracks.',
                ))
        : (error.playback
              ? t(
                  '请允许读取存储空间，然后重新播放',
                  'Allow storage access, then try playing again.',
                )
              : t('导入需要读取存储空间的权限', 'Allow storage access to import tracks.'));
    toast(
      prompt,
      action: SnackBarAction(
        label: t('打开设置', 'Open settings'),
        onPressed: () => _musicSettings(error.deviceLibrary && !error.playback),
      ),
    );
  }

  Future<void> _musicSettings(bool resumeImport) async {
    _resumeMusicImport = resumeImport;
    try {
      if (await openAppSettings()) return;
    } catch (error) {
      if (mounted) a.log('Permission settings · ${error.runtimeType}');
    }
    _resumeMusicImport = false;
    toast(t('请在系统设置中打开应用权限', 'Open app permissions in system settings.'));
  }

  Future<void> guard(Future<dynamic> Function() fn) async {
    try {
      await fn();
      redraw();
    } on MusicAccessDenied catch (error) {
      _musicAccessNotice(error);
    } catch (e) {
      if (!mounted) return;
      a.log(e.toString());
      toast(switch (e) {
        GitHubRateLimit() ||
        SocketException() ||
        TimeoutException() => failureText(e),
        StateError(:final message) => scrub(message),
        _ => scrub(e),
      });
    }
  }

  Future<bool> confirm(String title, String body) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(child: Text(body)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(t('确认', 'Confirm')),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<String?> pickDirectory([String? start]) =>
      Platform.isMacOS || Platform.isIOS
      ? platform.invokeMethod<String>('pickDirectory', start)
      : FilePicker.platform.getDirectoryPath(initialDirectory: start);
  Future<String?> ask(String label, [String initial = '']) async {
    String value = initial;
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (value.trim().isNotEmpty) Navigator.pop(ctx, value.trim());
        }

        return AlertDialog(
          title: Text(label),
          content: TextFormField(
            initialValue: initial,
            autofocus: true,
            onChanged: (s) => value = s,
            onFieldSubmitted: (_) => submit(),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(onPressed: submit, child: Text(t('确定', 'Save'))),
          ],
        );
      },
    );
  }

  Future<T?> choose<T>(String title, Map<T, String> values) =>
      showModalBottomSheet<T>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                title: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              for (final e in values.entries)
                ListTile(
                  title: Text(e.value),
                  onTap: () => Navigator.pop(ctx, e.key),
                ),
            ],
          ),
        ),
      );
  Widget icon(
    IconData data,
    VoidCallback? tap,
    String name, {
    Color? color,
    double size = 20,
  }) => IconButton(
    tooltip: name,
    onPressed: tap,
    icon: Icon(data, size: size, color: color),
  );
  Widget text(
    String value, {
    double size = 14,
    bool bold = false,
    Color? color,
  }) => Text(
    value,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(
      fontWeight: bold ? FontWeight.w600 : FontWeight.normal,
      fontSize: size,
      color: color ?? c.text,
    ),
  );
  Widget heading(String title, [List<Widget> actions = const []]) => Padding(
    padding: const EdgeInsets.only(bottom: 15, top: 6),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: a.skin.largeTitles
                ? Theme.of(context).textTheme.headlineMedium
                : Theme.of(context).textTheme.headlineSmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        ...actions,
      ],
    ),
  );

  /// A panel in the skin's material: frosted glass, or a plain surface.
  Widget panel({
    required Widget child,
    double radius = 0,
    EdgeInsetsGeometry margin = EdgeInsets.zero,
    bool edge = true,
    bool? overPicture,
  }) {
    final skin = a.skin, shape = BorderRadius.circular(radius);
    final border = edge
        ? Border.all(color: c.border, width: skin.glass ? 1 : .5)
        : null;
    Widget box = DecoratedBox(
      decoration: BoxDecoration(
        // Glass lets the page show through. Menus and dialogs keep the
        // opaque surface colour, so only panels are translucent.
        color: skin.glass
            ? c.text.withValues(alpha: .08)
            : c.surface.withValues(alpha: .92),
        borderRadius: shape,
        border: radius == 0 ? Border(top: BorderSide(color: c.border)) : border,
        boxShadow: skin.glass && radius > 0
            ? [
                BoxShadow(
                  color: c.shadow,
                  blurRadius: 30,
                  offset: const Offset(0, 12),
                ),
              ]
            : null,
      ),
      child: child,
    );
    if (skin.blur > 0) {
      // The bars sit outside the scrolling content. Solid colours and the
      // ambient gradient are already diffuse, so no backdrop pass is needed.
      final frost =
          overPicture ??
          (skin.background != null ||
              a.backdropImage != null && a.backdrop.home);
      box = ClipRRect(
        borderRadius: shape,
        child: BackdropFilter(
          enabled: frost,
          filter: ui.ImageFilter.blur(sigmaX: skin.blur, sigmaY: skin.blur),
          child: box,
        ),
      );
    }
    return Padding(padding: margin, child: box);
  }

  /// Which of the four main pages the current page belongs to.
  int get tab => page == 0
      ? 0
      : page == 1
      ? 1
      : page == 8 || page == 9
      ? 3
      : 2;

  /// The four main pages, at the bottom of a phone screen.
  Widget tabBar() {
    final floating = a.skin.floatingTabs;
    return panel(
      radius: floating ? 32 : 0,
      margin: floating
          ? const EdgeInsets.fromLTRB(16, 6, 16, 12)
          : EdgeInsets.zero,
      child: SizedBox(
        height: floating ? 64 : 62,
        child: Padding(
          padding: EdgeInsets.all(floating ? 6 : 4),
          child: Row(
            children: [
              for (final (k, i) in [0, 1, 2, 8].indexed)
                Expanded(
                  child: Semantics(
                    selected: tab == k,
                    button: true,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(26),
                      onTap: () => go(i),
                      child: Ink(
                        decoration: BoxDecoration(
                          color: tab == k && floating ? c.primarySoft : null,
                          borderRadius: BorderRadius.circular(26),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              nav[i].$1,
                              size: 24,
                              color: tab == k ? c.primary : c.textSecondary,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              nav[i].$2,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: tab == k ? c.primary : c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget section(String title) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 10),
    child: text(title, size: 16, bold: true),
  );
  Widget navItem(int i, {Mix? list}) {
    final selected = page == i && (list == null || place.id == list.id);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Material(
        color: selected ? c.primarySoft : c.surfaceVariant,
        borderRadius: BorderRadius.circular(a.skin.radius),
        child: InkWell(
          onTap: () => go(i, id: list?.id, name: list?.name),
          onSecondaryTap: list == null ? null : () => manageList(list),
          borderRadius: BorderRadius.circular(a.skin.radius),
          child: SizedBox(
            height: 37,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  Icon(
                    list != null ? Icons.queue_music : nav[i].$1,
                    color: selected ? c.primary : c.textSecondary,
                    size: 19,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: text(
                      list?.name ?? nav[i].$2,
                      size: 13,
                      bold: selected,
                      color: selected ? c.primary : c.textSecondary,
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

  Widget sidebar() => SizedBox(
    width: 208,
    child: Material(
      color: c.surfaceVariant,
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 0, 18),
            child: Row(
              children: [
                Container(
                  width: 29,
                  height: 29,
                  decoration: BoxDecoration(
                    color: c.primary,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(Icons.graphic_eq, color: c.onPrimary),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: text('OmniMusic', bold: true, size: 17),
                  ),
                ),
              ],
            ),
          ),
          for (int i = 0; i < 8; i++) navItem(i),
          const Divider(height: 24),
          quickNav(
            13,
            Icons.auto_awesome_outlined,
            t('智能歌单', 'Smart playlists'),
          ),
          quickNav(15, Icons.dns_outlined, t('个人音源', 'My servers')),
          const SizedBox(height: 8),
          Row(
            children: [
              icon(listsExpanded ? Icons.expand_more : Icons.chevron_right, () {
                listsExpanded = !listsExpanded;
                redraw();
              }, t('展开或折叠', 'Expand or collapse')),
              Expanded(
                child: text(
                  t('我的歌单', 'Playlists'),
                  size: 12,
                  color: c.textSecondary,
                ),
              ),
              icon(Icons.add, createList, t('新建歌单', 'New playlist')),
            ],
          ),
          if (listsExpanded)
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              onReorderItem: (from, to) {
                final ids = orderedLists.map((e) => e.id).toList();
                ids.insert(to, ids.removeAt(from));
                a.set('listOrder', ids);
              },
              children: [
                for (final entry in orderedLists.asMap().entries)
                  ReorderableDragStartListener(
                    key: ValueKey(entry.value.id),
                    index: entry.key,
                    child: navItem(10, list: entry.value),
                  ),
              ],
            ),
          for (final id in a.plugins.providers('browse'))
            for (final item in a.plugins.installed[id]!['navigation'] ?? [])
              if (item['page'] != null)
                ListTile(
                  dense: true,
                  title: text(item['title'] ?? id),
                  onTap: () => browse(id, item['page']),
                ),
        ],
      ),
    ),
  );
  Widget searchField() => TextField(
    controller: query,
    focusNode: focus,
    onTap: () => go(1),
    onChanged: search,
    onSubmitted: rememberSearch,
    decoration: InputDecoration(
      hintText: t('搜索歌曲、艺人、专辑', 'Search songs, artists, albums'),
      prefixIcon: const Icon(Icons.search, size: 19),
      suffixIcon: query.text.isEmpty
          ? null
          : icon(Icons.close, () {
              query.clear();
              search('');
            }, t('清空', 'Clear')),
    ),
  );
  Widget topbar() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 20, 4),
    child: Row(
      children: [
        icon(
          Icons.chevron_left,
          cursor > 0 ? () => back(-1) : null,
          t('后退', 'Back'),
        ),
        icon(
          Icons.chevron_right,
          cursor + 1 < history.length ? () => back(1) : null,
          t('前进', 'Forward'),
        ),
        const SizedBox(width: 14),
        Flexible(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 390),
            child: searchField(),
          ),
        ),
        const Spacer(),
        icon(Icons.palette_outlined, () => go(9), nav[9].$2),
        icon(Icons.settings_outlined, () => go(8), nav[8].$2),
      ],
    ),
  );
  Widget body() => switch (page) {
    0 => home(),
    1 => results(),
    5 => downloadPage(),
    6 => devices(),
    7 => pluginsPage(),
    8 => settingsPage(),
    9 => skins(),
    12 => recommendations(),
    13 => smartPlaylists(),
    14 => sourceHealth(),
    15 => myServers(),
    _ => library(),
  };
  @override
  Widget build(BuildContext context) {
    if (!identical(_libraryVersion, a.libraryVersion)) {
      _libraryVersion = a.libraryVersion;
      filterRevision = null;
      filteredSongs = const [];
      localPhrase = null;
      localHits = const [];
      dailyKey = null;
      daily = const [];
    }
    final phone = mobile;
    final inner = Column(
      children: [
        if (!phone)
          topbar()
        else if (page > 2 && page != 8)
          Align(
            alignment: Alignment.centerLeft,
            child: icon(Icons.arrow_back, () => back(-1), t('返回', 'Back')),
          ),
        if (a.scanning && !(a.local.isEmpty && (page == 0 || page == 2)))
          ValueListenableBuilder<ScanProgress>(
            valueListenable: a.scanProgress,
            builder: (_, status, _) => LinearProgressIndicator(
              minHeight: 2,
              value: status.total > 0 ? status.processed / status.total : null,
            ),
          ),
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              phone ? 16 : 28,
              phone ? 12 : 16,
              phone ? 16 : 28,
              0,
            ),
            child: KeyedSubtree(key: ValueKey(place), child: body()),
          ),
        ),
      ],
    );
    final own = a.backdrop;
    final ownImage = own.home ? a.backdropImage : null;
    final bg = ownImage ?? a.skin.background;
    final crop = ownImage == null ? a.skin.crop : own;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): () {
          if (!focus.hasFocus) toggle();
        },
        if (!a.mini) ...{
          const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () =>
              go(1),
          const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
              go(1),
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight, control: true):
            d.skipToNext,
        const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true):
            d.skipToPrevious,
        const SingleActivator(LogicalKeyboardKey.arrowRight, meta: true):
            d.skipToNext,
        const SingleActivator(LogicalKeyboardKey.arrowLeft, meta: true):
            d.skipToPrevious,
      },
      child: Focus(
        autofocus: true,
        child: PopScope(
          canPop: cursor == 0,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && cursor > 0) back(-1);
          },
          child: Scaffold(
            body: a.mini
                ? _MiniPlayer(shell: this)
                : SafeArea(
                    child: _Framed(
                      backdrop: bg == null
                          ? (a.skin.ambient
                                ? _Ambient(
                                    first: c.primary,
                                    second: c.coverAccent,
                                    ground: c.background,
                                  )
                                : null)
                          : Opacity(
                              opacity: 1 - crop.dim,
                              child: _Picture(
                                path: bg,
                                crop: crop,
                                width: 1600,
                              ),
                            ),
                      child: Column(
                        children: [
                          Expanded(
                            child: phone
                                ? inner
                                : Row(
                                    children: [
                                      sidebar(),
                                      Expanded(child: inner),
                                    ],
                                  ),
                          ),
                          if (!phone || d.current != null) playerBar(),
                          if (phone) tabBar(),
                        ],
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
