part of '../shell.dart';

extension _Market on _Shell {
  Future<void> market() async {
    final entry = await showDialog<Bundle>(
      context: context,
      builder: (_) => _MarketDialog(shell: this),
    );
    if (entry != null && mounted) await install(entry.source, candidate: entry);
  }
}

class _MarketDialog extends StatefulWidget {
  final _Shell shell;
  const _MarketDialog({required this.shell});
  @override
  State<_MarketDialog> createState() => _MarketDialogState();
}

class _MarketDialogState extends State<_MarketDialog> {
  final repos = <Json>[];
  final inspected = <String, Bundle>{};
  final failures = <String, String>{};
  GitHubRateLimit? directoryLimit;
  final inspecting = <String>{};
  bool loading = true;
  final failedTopics = <String>{};
  Category? kind;
  String platform = 'all', compatibility = 'all';
  _Shell get s => widget.shell;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    if (mounted) {
      setState(() {
        loading = true;
        failedTopics.clear();
        directoryLimit = null;
      });
    }
    final found = <String, Json>{};
    await Future.wait(
      ['omnimusic-plugin', 'mygo-music-plugin'].map((topic) async {
        try {
          for (final repo in await discover(topic)) {
            final name = repo['full_name'];
            if (name is String) found[name.toLowerCase()] = repo;
          }
        } catch (e) {
          if (e is GitHubRateLimit) directoryLimit = e;
          failedTopics.add(topic);
        }
      }),
    );
    if (!mounted) return;
    setState(() {
      repos
        ..clear()
        ..addAll(found.values);
      loading = false;
    });
  }

  Future<void> inspect(String name) async {
    setState(() {
      failures.remove(name);
      inspecting.add(name);
    });
    try {
      final bundle = await Bundle.load(name);
      if (mounted) setState(() => inspected[name] = bundle);
    } catch (e) {
      if (mounted) {
        setState(() {
          failures[name] = e is GitHubRateLimit
              ? s.failureText(e)
              : s.t('无法检查', 'Inspection failed');
        });
      }
    } finally {
      if (mounted) setState(() => inspecting.remove(name));
    }
  }

  bool supports(Bundle b, String target) {
    if (target == 'ios' && b.catalog == null && b.manifest['main'] != null) {
      return false;
    }
    final platforms = b.manifest['platforms'];
    return platforms is! List || platforms.contains(target);
  }

  @override
  Widget build(BuildContext context) {
    final rows = repos.where((r) {
      final b = inspected[r['full_name']];
      if (kind != null &&
          (b == null || !kinds(b.capabilities).contains(kind))) {
        return false;
      }
      if (platform != 'all' && (b == null || !supports(b, platform))) {
        return false;
      }
      if (compatibility == 'review' &&
          (b == null || b.unsupported.isNotEmpty)) {
        return false;
      }
      if (compatibility == 'unsupported' && b?.unsupported.isEmpty != false) {
        return false;
      }
      return true;
    }).toList();
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      title: Text(s.t('社区插件市场', 'Community plugin market')),
      content: SizedBox(
        width: 720,
        height: (MediaQuery.sizeOf(context).height - 180).clamp(200.0, 560.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  DropdownButton<Category?>(
                    value: kind,
                    items: [
                      DropdownMenuItem(
                        value: null,
                        child: Text(s.t('所有类型', 'All types')),
                      ),
                      for (final k in Category.values)
                        DropdownMenuItem(value: k, child: Text(s.category(k))),
                    ],
                    onChanged: (v) => setState(() => kind = v),
                  ),
                  DropdownButton<String>(
                    value: platform,
                    items: [
                      DropdownMenuItem(
                        value: 'all',
                        child: Text(s.t('所有平台', 'All platforms')),
                      ),
                      for (final p in [
                        'android',
                        'darwin',
                        'windows',
                        'ios',
                        'linux',
                      ])
                        DropdownMenuItem(value: p, child: Text(p)),
                    ],
                    onChanged: (v) => setState(() => platform = v!),
                  ),
                  DropdownButton<String>(
                    value: compatibility,
                    items: [
                      DropdownMenuItem(
                        value: 'all',
                        child: Text(s.t('所有兼容状态', 'All compatibility')),
                      ),
                      DropdownMenuItem(
                        value: 'review',
                        child: Text(
                          s.t('未发现不支持接口', 'No unsupported API found'),
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'unsupported',
                        child: Text(s.t('存在不支持接口', 'Unsupported APIs')),
                      ),
                    ],
                    onChanged: (v) => setState(() => compatibility = v!),
                  ),
                ],
              ),
            ),
            Text(
              s.t(
                '检查插件后才能按其筛选；静态检查不能保证运行。',
                'Inspect a plugin to include it in filters. Static inspection cannot guarantee execution.',
              ),
              style: TextStyle(color: s.c.textSecondary, fontSize: 12),
            ),
            if (loading) const LinearProgressIndicator(),
            if (failedTopics.isNotEmpty)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      directoryLimit == null
                          ? s.t('部分目录加载失败', 'Some directories failed to load')
                          : s.failureText(directoryLimit!),
                    ),
                  ),
                  TextButton(
                    onPressed: loading ? null : load,
                    child: Text(s.t('重试', 'Retry')),
                  ),
                ],
              ),
            if (!loading && rows.isEmpty && failedTopics.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Text(
                  repos.isEmpty
                      ? s.t('没有发现插件', 'No plugins found')
                      : s.t(
                          '没有符合筛选条件的已检查插件',
                          'No inspected plugins match these filters',
                        ),
                ),
              ),
            Expanded(
              child: ListView.builder(
                itemCount: rows.length,
                itemBuilder: (_, i) {
                  final repo = rows[i];
                  final name = repo['full_name'] as String;
                  final b = inspected[name];
                  final failure = failures[name];
                  final detail = b == null
                      ? failure ??
                            (inspecting.contains(name)
                                ? s.t('正在检查', 'Inspecting')
                                : s.t('尚未检查', 'Not inspected'))
                      : 'v${b.version} · ${kinds(b.capabilities).map(s.category).join(' / ')} · ${b.unsupported.isEmpty ? s.t('静态检查', 'Static inspection') : s.t('存在不支持接口', 'Unsupported APIs')}';
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(name),
                    subtitle: Text(detail),
                    trailing: TextButton(
                      onPressed: inspecting.contains(name)
                          ? null
                          : () {
                              if (b == null) {
                                inspect(name);
                              } else {
                                Navigator.pop(context, b);
                              }
                            },
                      child: Text(
                        b == null ? s.t('检查', 'Inspect') : s.t('查看', 'Review'),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('关闭', 'Close')),
        ),
      ],
    );
  }
}
