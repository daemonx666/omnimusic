import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/plugins/github_limits.dart';
import 'package:omnimusic/core/plugins/network.dart';
import 'package:omnimusic/core/plugins/package.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/workspace.dart';

class _Headers extends Fake implements HttpHeaders {
  final Map<String, String> fields;
  _Headers(this.fields);
  @override
  List<String>? operator [](String name) =>
      fields.containsKey(name) ? [fields[name]!] : null;
}

void main() {
  final core = Uri.https(
    'api.github.com',
    '/repos/org/project/releases/latest',
    {'q': 'private-value'},
  );
  final search = Uri.https('api.github.com', '/search/repositories');
  final base = DateTime.utc(2026, 10, 30, 12);
  late DateTime now;
  late GitHubLimits limits;
  setUp(() {
    now = base;
    limits = GitHubLimits(clock: () => now);
  });

  test('403 is not a rate limit without a quota signal', () {
    limits.observe(core, 403, _Headers({}));
    limits.before(core);
    for (final uri in [
      Uri.parse('https://api.github.com.invalid/foo'),
      Uri.parse('http://api.github.com/foo'),
      Uri.parse('https://api.github.com:8443/foo'),
      Uri.parse('https://somebody@api.github.com/foo'),
    ]) {
      limits.observe(uri, 429, _Headers({'retry-after': '63'}));
    }
    limits.before(core);
    limits.before(search);
  });

  test(
    'the last allowed response is usable and search is independent of core',
    () async {
      final server = base.subtract(const Duration(hours: 3));
      limits.observe(
        core,
        200,
        _Headers({
          'date': HttpDate.format(server),
          'x-ratelimit-remaining': '0',
          'x-ratelimit-reset': '${server.millisecondsSinceEpoch ~/ 1000 + 61}',
        }),
      );
      limits.before(search);
      final net = Network(
        ['api.github.com'],
        httpsOnly: true,
        githubLimits: limits,
      );
      addTearDown(net.close);
      await expectLater(
        net.request(core),
        throwsA(
          isA<GitHubRateLimit>()
              .having(
                (e) => e.retryAt,
                'local reset',
                base.add(const Duration(seconds: 61)),
              )
              .having(
                (e) => e.toString(),
                'redacted',
                isNot(contains('private-value')),
              ),
        ),
      );
      now = base.add(const Duration(seconds: 60));
      expect(() => limits.before(core), throwsA(isA<GitHubRateLimit>()));
      now = now.add(const Duration(seconds: 1));
      limits.before(core);
    },
  );

  test(
    'wait for the longer reset and never shorten an earlier restriction',
    () {
      expect(
        () => limits.observe(
          search,
          403,
          _Headers({
            'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': '${base.millisecondsSinceEpoch ~/ 1000 + 45}',
            'retry-after': '90',
          }),
        ),
        throwsA(isA<GitHubRateLimit>()),
      );
      expect(
        () => limits.observe(
          search,
          429,
          _Headers({
            'retry-after': HttpDate.format(
              base.add(const Duration(seconds: 40)),
            ),
          }),
        ),
        throwsA(isA<GitHubRateLimit>()),
      );
      limits.before(core);
      now = base.add(const Duration(seconds: 89));
      expect(() => limits.before(search), throwsA(isA<GitHubRateLimit>()));
      now = now.add(const Duration(seconds: 1));
      limits.before(search);
      expect(
        () => limits.observe(
          core,
          429,
          _Headers({
            'retry-after': HttpDate.format(
              now.add(const Duration(seconds: 30)),
            ),
          }),
        ),
        throwsA(
          isA<GitHubRateLimit>().having(
            (e) => e.retryAt,
            'HTTP date',
            now.add(const Duration(seconds: 30)),
          ),
        ),
      );
    },
  );

  test('bad timestamps report the limit without persisting a bogus time', () {
    for (final delay in ['bad', '0', '-1', '9999999999999999999999']) {
      expect(
        () => limits.observe(
          core,
          429,
          _Headers({
            'date': 'not HTTP date',
            'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': 'unexpected',
            'retry-after': delay,
          }),
        ),
        throwsA(
          isA<GitHubRateLimit>().having((e) => e.retryAt, 'unknown', isNull),
        ),
      );
      limits.before(core);
    }
  });

  test(
    'manual updates report a rate limit after checking unrelated sources',
    () async {
      final db = Store.memory();
      final dir = await Directory.systemTemp.createTemp('omni-quotas-');
      final app = Workspace(db, dir.path);
      final requests = <String>[];
      Bundle plugin(String location, String id) => Bundle(location, {
        'plugin.json': utf8.encode(
          jsonEncode({
            'name': id,
            'id': id,
            'version': '1.0.0',
            'main': 'main.js',
          }),
        ),
        'main.js': utf8.encode(
          'export function home() { return {sections:[]}; }',
        ),
      });
      final first = plugin('owner/repo', 'test.first');
      final later = plugin('https://mirror.example/test.zip', 'test.later');
      final plugins = Plugins(
        db,
        dir.path,
        app.changed,
        (_) {},
        app.log,
        loadBundle: (name) async {
          requests.add(name);
          if (name == first.source) throw GitHubRateLimit(base);
          return later;
        },
      );
      app.plugins = plugins;
      addTearDown(() async {
        await plugins.close();
        await db.close();
        app.dispose();
      });
      await plugins.install(first);
      await plugins.install(later);
      await app.checkUpdates();
      await expectLater(
        app.checkUpdates(reportLimit: true),
        throwsA(isA<GitHubRateLimit>()),
      );
      expect(requests, [
        first.source,
        later.source,
        first.source,
        later.source,
      ]);
      expect(plugins.installed.keys, containsAll([first.id, later.id]));
      expect(app.logs.last, contains('GitHub API rate limit'));
    },
  );
}
