part of '../shell.dart';

extension _Migration on _Shell {
  String playerName(String id) => switch (id) {
    'netease' => t('网易云音乐', 'NetEase Cloud Music'),
    'qq' => t('QQ 音乐', 'QQ Music'),
    'kugou' => t('酷狗音乐', 'Kugou'),
    _ => t('酷我音乐', 'Kuwo'),
  };

  Future<void> migrate() => Navigator.push<void>(
    context,
    MaterialPageRoute(builder: (_) => _MigrationPage(shell: this)),
  );
}

class _MigrationPage extends StatefulWidget {
  final _Shell shell;
  const _MigrationPage({required this.shell});
  @override
  State<_MigrationPage> createState() => _MigrationPageState();
}

class _MigrationPageState extends State<_MigrationPage> {
  _Shell get s => widget.shell;
  List<PlayerFolder>? found;
  final chosen = <String>{};
  bool adding = false;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) unawaited(_look());
  }

  Future<void> _look() async {
    setState(() => found = null);
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    final list = home == null
        ? <PlayerFolder>[]
        : await findPlayerFolders(migrationBases(home));
    if (!mounted) return;
    final known = s.a.roots.map(p.normalize).toSet();
    setState(() {
      found = list;
      chosen
        ..clear()
        ..addAll(
          list
              .where((f) => f.songs > 0 && !known.contains(f.path))
              .map((f) => f.path),
        );
    });
  }

  Future<void> _add() async {
    setState(() => adding = true);
    try {
      await s.guard(() async {
        for (final path in chosen) {
          if (s.a.roots.contains(path)) continue;
          // The macOS sandbox opens only folders the person picks.
          final picked = Platform.isMacOS ? await s.pickDirectory(path) : path;
          if (picked != null) await s.a.addRoot(picked, prompt: false);
        }
      });
      if (mounted) Navigator.pop(context);
      s.toast(s.t('已加入曲库目录', 'Added to music folders'));
    } finally {
      if (mounted) setState(() => adding = false);
    }
  }

  Widget _note(String text, OmniColors c) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Text(text, style: TextStyle(color: c.textSecondary, fontSize: 13)),
  );

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni;
    final encryptedNote = t(
      '加密的会员下载（如 .ncm、.qmcflac、.mflac、.kgm、.kwm）无法导入，只计数、不改动，请在下载它的应用中播放。',
      'Encrypted members-only downloads (such as .ncm, .qmcflac, .mflac, .kgm and .kwm) cannot be imported. They are counted and left untouched. Play them in the app that downloaded them.',
    );
    final known = s.a.roots.map(p.normalize).toSet();
    return Scaffold(
      appBar: AppBar(
        title: Text(t('从其他播放器迁入', 'Bring music from other players')),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: Platform.isAndroid
                  ? [
                      Text(
                        t(
                          '网易云音乐、QQ 音乐、酷狗、酷我下载到手机的普通歌曲，读取系统媒体库后即可导入，与所在文件夹无关。',
                          'Plain downloads from NetEase Cloud Music, QQ Music, Kugou and Kuwo are imported with the device music library, wherever they are saved.',
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (s.a.supportsDeviceMusic &&
                          !s.a.roots.contains('@media'))
                        FilledButton.icon(
                          onPressed: () => s.guard(() async {
                            await s.a.addRoot('@media');
                            if (mounted) setState(() {});
                          }),
                          icon: const Icon(Icons.audio_file),
                          label: Text(t('读取系统媒体库', 'Import device music')),
                        )
                      else
                        Text(
                          t('已在读取系统媒体库。', 'Device music is already imported.'),
                          style: TextStyle(color: c.textSecondary),
                        ),
                      _note(
                        t(
                          '有的应用会在下载目录里放 .nomedia 文件，系统就不收录其中的歌曲。遇到这种情况，请用下面的按钮选择那个下载文件夹。',
                          'Some apps put a .nomedia file in their download folder, which hides it from the system. In that case, choose that folder below.',
                        ),
                        c,
                      ),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: s.addFolder,
                        icon: const Icon(Icons.create_new_folder_outlined),
                        label: Text(t('选择下载文件夹', 'Choose download folder')),
                      ),
                      _note(
                        t(
                          'Android/data 下的应用私有目录系统不允许其他应用读取，存放在那里的歌曲无法导入。',
                          'Folders under Android/data belong to their app, and Android does not let other apps read them.',
                        ),
                        c,
                      ),
                      _note(encryptedNote, c),
                      if (s.a.encrypted > 0)
                        _note(
                          t(
                            '曲库目录中有 ${s.a.encrypted} 首加密的会员下载。',
                            'Your music folders hold ${s.a.encrypted} encrypted downloads.',
                          ),
                          c,
                        ),
                    ]
                  : [
                      Text(
                        t(
                          '在音乐、文稿、下载文件夹和各磁盘根目录中，找到这些播放器的下载文件夹。只读取文件名，不联网，不读取账号。',
                          'Looks in Music, Documents, Downloads and the root of each drive for these players\' download folders. Only file names are read. Nothing goes online.',
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (found == null)
                        Padding(
                          padding: const EdgeInsets.all(24),
                          child: Center(
                            child: Column(
                              children: [
                                const CircularProgressIndicator(),
                                const SizedBox(height: 12),
                                Text(t('正在查找', 'Looking')),
                              ],
                            ),
                          ),
                        )
                      else if (found!.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text(
                            t(
                              '没有找到。如果改过下载位置，请直接添加那个文件夹。',
                              'Nothing found. If you changed the download location, add that folder yourself.',
                            ),
                          ),
                        )
                      else
                        for (final f in found!)
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            value:
                                known.contains(f.path) ||
                                chosen.contains(f.path),
                            onChanged: known.contains(f.path) || f.songs == 0
                                ? null
                                : (on) => setState(
                                    () => on == true
                                        ? chosen.add(f.path)
                                        : chosen.remove(f.path),
                                  ),
                            title: Text(s.playerName(f.player)),
                            subtitle: Text(
                              [
                                f.path,
                                [
                                  t('${f.songs} 首歌曲', '${f.songs} songs'),
                                  if (f.encrypted > 0)
                                    t(
                                      '${f.encrypted} 首加密',
                                      '${f.encrypted} encrypted',
                                    ),
                                  if (f.truncated) t('未数完', 'partly counted'),
                                  if (known.contains(f.path))
                                    t('已在曲库', 'already added'),
                                ].join(' · '),
                              ].join('\n'),
                            ),
                          ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        children: [
                          FilledButton(
                            onPressed: chosen.isEmpty || adding ? null : _add,
                            child: Text(
                              t(
                                '加入曲库（${chosen.length} 个文件夹）',
                                'Add ${chosen.length} folders',
                              ),
                            ),
                          ),
                          OutlinedButton(
                            onPressed: found == null ? null : _look,
                            child: Text(t('重新查找', 'Look again')),
                          ),
                          OutlinedButton(
                            onPressed: s.addFolder,
                            child: Text(t('手动添加文件夹', 'Add a folder')),
                          ),
                        ],
                      ),
                      _note(encryptedNote, c),
                    ],
            ),
          ),
        ),
      ),
    );
  }
}
