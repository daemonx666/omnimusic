import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:pointycastle/export.dart';

import '../db/store.dart';
import 'github_limits.dart';
import 'network.dart';
import 'source_list.dart';

export 'github_limits.dart' show GitHubRateLimit;

String safeName(String name) {
  if (name.isEmpty ||
      name.contains('\\') ||
      name.contains(':') ||
      name.contains('\x00') ||
      name.startsWith('/') ||
      name
          .split('/')
          .any((part) => part == '..' || part == '.' || part.isEmpty)) {
    throw const FormatException('Unsafe path');
  }
  return name;
}

List<String> exportsOf(String source) {
  final exports = <String>{};
  source = source.replaceAll(
    RegExp(r'/\*[\s\S]*?\*/|^[ \t]*//[^\n]*', multiLine: true),
    ' ',
  );
  for (final m in RegExp(
    r'\bexport\s+(?:async\s+)?(?:function|const|let|var)\s+(\w+)',
  ).allMatches(source)) {
    exports.add(m[1]!);
  }
  for (final m in RegExp(r'export\s*\{([^}]+)\}').allMatches(source)) {
    for (final v in m[1]!.split(',')) {
      if (v.trim().isNotEmpty) exports.add(v.trim().split(RegExp(r'\s+')).last);
    }
  }
  return exports.toList();
}

/// Canonicalize GitHub web links before deciding whether to fetch a package
/// or an individual file. A plugin.json page still needs its sibling assets.
String githubLocation(String value) {
  final match = RegExp(
    r'^(?:https?://)?(?:www\.)?github\.com/(.+)$',
    caseSensitive: false,
  ).firstMatch(value);
  if (match == null) return value;
  final path = match[1]!
      .split(RegExp('[?#]'))
      .first
      .replaceFirst(RegExp(r'/+$'), '');
  final segments = path.split('/');
  if (segments.length < 2 ||
      segments.any((s) => s.isEmpty || s == '.' || s == '..')) {
    throw const FormatException('Invalid GitHub path');
  }
  if (segments.length == 2) {
    segments[1] = segments[1].replaceFirst(RegExp(r'\.git$'), '');
  }
  if (segments.length >= 5 &&
      {'blob', 'raw'}.contains(segments[2]) &&
      segments.last != 'plugin.json') {
    segments.removeAt(2);
    return 'https://raw.githubusercontent.com/${segments.join('/')}';
  }
  return 'https://github.com/${segments.join('/')}';
}

const gitDomains = [
  'api.github.com',
  'github.com',
  'codeload.github.com',
  '*.githubusercontent.com',
];
Future<Json> github(String path) async => object(
  jsonDecode(
    utf8.decode(
      await getBytes(
        Uri.parse('https://api.github.com/$path'),
        gitDomains,
        httpsOnly: true,
        headers: {'User-Agent': 'OmniMusic'},
        githubLimits: GitHubLimits.packages,
      ),
    ),
  ),
);
Future<List<Json>> discover(String topic) async {
  final res = await github(
    'search/repositories?q=topic:$topic&sort=stars&per_page=30',
  );
  return (res['items'] as List).map(object).toList();
}

dynamic _canonical(dynamic value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

class Bundle {
  final String source;
  final Map<String, Uint8List> files;
  late final Json manifest;
  late final List<String> capabilities, unsupported;
  String get id => manifest['id'];
  String get version => manifest['version'];
  Json get permissions => object(manifest['permissions'] ?? {});
  String? signerFingerprint;
  String? _releaseNotes;
  String get releaseSummary {
    final notes =
        _releaseNotes ?? manifest['releaseNotes'] ?? manifest['changelog'];
    if (notes is! String) return '';
    return notes.substring(0, notes.length.clamp(0, 1600)).trim();
  }

  bool get signatureVerified => signerFingerprint != null;
  final SourceList? catalog;
  final String format;
  String? _releaseTag;
  String? get releaseTag => _releaseTag;
  void validateReleaseTag(String tag) {
    final value = tag.startsWith('v') ? tag.substring(1) : tag;
    Version parsed;
    try {
      parsed = Version.parse(value);
    } catch (_) {
      throw const FormatException('Invalid release tag');
    }
    if (parsed != Version.parse(version)) {
      throw const FormatException('Release tag does not match plugin version');
    }
    _releaseTag = tag;
  }

  bool get manual =>
      catalog != null ||
      source.startsWith('builtin:') ||
      {'JS', 'LX subset', 'MusicFree subset'}.contains(format) ||
      Uri.tryParse(source)?.hasQuery == true;
  String get displaySource => sourceLabel(source);
  String get checksum {
    final names = files.keys.toList()..sort();
    return digest(
      jsonEncode({
        for (final key in names) key: sha256.convert(files[key]!).toString(),
      }),
    );
  }

  Bundle.list(this.source, SourceList data, {String? id})
    : catalog = data,
      format = data.format,
      files = {'tracks.json': utf8.encode(jsonEncode(data.entries))} {
    if (id?.startsWith('personal.') == true) {
      throw const FormatException('Reserved plugin ID');
    }
    manifest = {
      'id': id ?? 'list.${digest(source).substring(0, 24)}',
      'name': data.title,
      'version': '1.0.0',
      'permissions': {'network': data.domains},
      'playback': 'stream',
    };
    capabilities = ['search', 'stream', 'home'];
    unsupported = [];
  }
  Bundle(this.source, this.files, {this.format = 'plugin.json'})
    : catalog = null {
    if (!files.containsKey('plugin.json')) {
      throw const FormatException('Missing plugin.json');
    }
    final m = object(jsonDecode(utf8.decode(files['plugin.json']!)));
    const reserved = {
      'rollback',
      'dir',
      'source',
      'originHash',
      'format',
      'checksum',
      'signerFingerprint',
      'manual',
      'catalog',
      'count',
      'filesAllowed',
      'features',
      'enabled',
      'settingsValues',
      'installedAt',
      'failures',
      'error',
      'releaseTag',
    };
    if (m.keys.any(reserved.contains)) {
      throw const FormatException('Reserved manifest field');
    }
    for (final key in ['settings', 'navigation']) {
      if (m[key] != null &&
          (m[key] is! List || (m[key] as List).any((e) => e is! Map))) {
        throw FormatException('Invalid plugin.json · $key');
      }
    }
    if (m['id'] is! String ||
        m['version'] is! String ||
        m['name'] is! String ||
        m['name'].trim().isEmpty ||
        (m['main'] ?? m['skin']) is! String ||
        m['permissions'] != null && m['permissions'] is! Map) {
      throw const FormatException('Invalid plugin.json');
    }
    if (!RegExp(r'^[a-z0-9_.-]{1,64}$').hasMatch(m['id'] ?? '') ||
        {'local', 'omnimusic', '.', '..'}.contains(m['id']) ||
        (m['id'] as String).startsWith('personal.') ||
        m['name'] is! String ||
        (m['main'] == null) == (m['skin'] == null)) {
      throw const FormatException('Invalid plugin.json');
    }
    Version.parse(m['version']);
    for (final v in [m['minAppVersion'], m['omnimusic']?['minAppVersion']]) {
      if (v != null && Version.parse(v) > Version.parse('1.0.0')) {
        throw const FormatException('Requires newer OmniMusic');
      }
    }
    for (final name in files.keys) {
      safeName(name);
    }
    final body = utf8.decode(
      files[safeName(m['main'] ?? m['skin'])] ??
          (throw const FormatException('Entry not found')),
    );
    manifest = m;
    _verifySignature();
    capabilities = m['skin'] != null ? ['skin'] : exportsOf(body);
    if (m['skin'] != null) object(jsonDecode(body));
    unsupported = {
      ...permissions.keys.where((k) => !{'network', 'player'}.contains(k)),
      for (final x in RegExp(r'host\.(\w+)').allMatches(body))
        if (!{
          'storage',
          'crypto',
          'setting',
          'language',
          't',
          'dir',
          'dataDir',
          'arch',
          'platform',
          'openURL',
          'player',
          'signInPrompt',
          'waitForRedirect',
        }.contains(x[1]))
          'host.${x[1]}',
    }.toList();
    for (final key in ['network', 'player']) {
      final values = permissions[key];
      if (values != null &&
          (values is! List ||
              values.any((v) => v is! String || v.trim().isEmpty))) {
        throw FormatException('Invalid permission: $key');
      }
    }
    if (m['skin'] == null && capabilities.isEmpty) {
      throw const FormatException('No named ES module exports');
    }
  }

  void _verifySignature() {
    final signature = manifest['signature'];
    if (signature == null) return;
    try {
      if (signature is! Map || signature['algorithm'] != 'rsa-sha256') {
        throw const FormatException('Unsupported signature');
      }
      final n = BigInt.parse(signature['n'] as String, radix: 16);
      final e = BigInt.parse(signature['e'] as String, radix: 16);
      if (n.bitLength < 2048 ||
          n.bitLength > 8192 ||
          e < BigInt.from(3) ||
          e.bitLength > 32 ||
          e.isEven) {
        throw const FormatException('Invalid signing key');
      }
      final unsigned = Map<String, dynamic>.from(manifest)..remove('signature');
      final names = files.keys.where((name) => name != 'plugin.json').toList()
        ..sort();
      final payload = utf8.encode(
        jsonEncode(
          _canonical({
            'manifest': unsigned,
            'files': {
              for (final name in names)
                name: sha256.convert(files[name]!).toString(),
            },
          }),
        ),
      );
      final verifier = RSASigner(SHA256Digest(), '0609608648016503040201')
        ..init(false, PublicKeyParameter<RSAPublicKey>(RSAPublicKey(n, e)));
      if (!verifier.verifySignature(
        Uint8List.fromList(payload),
        RSASignature(base64Decode(signature['value'] as String)),
      )) {
        throw const FormatException('Invalid signature');
      }
      signerFingerprint = sha256
          .convert(utf8.encode('${n.toRadixString(16)}:${e.toRadixString(16)}'))
          .toString();
    } catch (_) {
      throw const FormatException('Invalid plugin signature');
    }
  }

  static Bundle script(String source, String js) {
    final declaration = RegExp(r'^\s*//\s*@omnimusic\s+(\{[^\n]+\})')
        .firstMatch(js);
    final declared = declaration == null
        ? <String, dynamic>{}
        : object(jsonDecode(declaration[1]!));
    final adapter = declared['adapter'];
    if (adapter == 'musicfree' || adapter == 'lx') {
      if (declared['permissions'] is! Map ||
          declared['permissions']['network'] is! List) {
        throw const FormatException(
          'Adapter requires explicit network permissions',
        );
      }
      if (RegExp(r'\brequire\s*\(|\bimport\s|\beval\s*\(').hasMatch(js)) {
        throw const FormatException('Adapter uses unsupported host API');
      }
      final String wrapped;
      if (adapter == 'musicfree') {
        final media = RegExp(r'\bgetMediaSource\b').hasMatch(js);
        final lyrics = RegExp(r'\bgetLyric\b').hasMatch(js);
        if (!RegExp(r'\bmodule\.exports\s*=').hasMatch(js) ||
            !media && !lyrics) {
          throw const FormatException(
            'MusicFree subset requires getMediaSource or getLyric',
          );
        }
        // No Node process or modules are exposed. Only the documented lyric
        // capability can be queried through the two MusicFree spellings.
        final parts = <String>[
          r'''
const module={exports:{}}, exports=module.exports;
const env={};
Object.defineProperty(env,"capabilities",{
  enumerable:true,get:()=>Object.freeze({structuredLyric:true}),set:()=>{}
});
const process=Object.freeze({env});
function musicItem(v){
  const song=v.song||v;
  return {...song,platform:module.exports.platform, duration:(song.duration||0)/1000};
}
''',
          js,
          if (media)
            r'''
export async function stream(args){
  if(typeof module.exports.getMediaSource!=="function")throw Error("Unsupported MusicFree getMediaSource");
  const value=await module.exports.getMediaSource(musicItem(args),args.quality || "standard");
  return typeof value==="string"?{url:value}:value;
}
''',
          if (media && RegExp(r'\bsearch\b').hasMatch(js))
            r'''
export async function search(args){
  if(typeof module.exports.search!=="function")throw Error("Unsupported MusicFree search");
  if(args.kind && args.kind!=="tracks")return {[args.kind]:[]};
  const result=await module.exports.search(args.query,Math.floor((args.offset||0)/(args.limit||50))+1,"music");
  return {tracks:(result?.data||[]).map(x=>({...x,duration:typeof x.duration==="number"?x.duration*1000:0}))};
}
''',
          if (media && RegExp(r'\bimportMusicSheet\b').hasMatch(js))
            r'''
export async function importPlaylist(args){
  if(typeof module.exports.importMusicSheet!=="function")throw Error("Unsupported MusicFree importMusicSheet");
  const rows=await module.exports.importMusicSheet(args.url);
  return {tracks:(Array.isArray(rows)?rows:[]).map(x=>({...x,duration:typeof x.duration==="number"?x.duration*1000:0}))};
}
''',
          if (lyrics)
            r'''
export async function searchLyrics(args){
  if(typeof module.exports.getLyric!=="function")throw Error("Unsupported MusicFree getLyric");
  const data=await module.exports.getLyric(musicItem(args));
  if(typeof data==="string")return {lrc:data};
  const out={lrc:data?.rawLrc||"",translation:data?.translation||""};
  if(Array.isArray(data?.lines) && data.lines.length>0){
    out.lines=data.lines.map(line=>{
      const words=Array.isArray(line.original)?line.original:line.words||[];
      const text=typeof line.original==="string"?line.original:line.text||words.map(w=>w.text).join("");
      const translation=Array.isArray(line.translation)?line.translation.map(w=>w.text).join(""):line.translation||"";
      return {start:line.start||0,text,translation,words};
    });
  }
  return out;
}
''',
          if (lyrics && media)
            'export async function lyrics(args){return searchLyrics(args);}',
        ];
        wrapped = parts.join('\n');
      } else {
        if (declared['lxSource'] is! String ||
            (declared['lxSource'] as String).isEmpty) {
          throw const FormatException('LX source is required');
        }
        if (!RegExp(r'\blx\.on\s*\(').hasMatch(js) &&
            !RegExp(r'\b(?:window|globalThis)\.lx\b').hasMatch(js)) {
          throw const FormatException('LX subset requires request handler');
        }
        wrapped =
            '''
let handler, initialization;
const lx={env:"desktop",EVENT_NAMES:{request:"request",inited:"inited"},on:(event,fn)=>{if(event==="request")handler=fn;return Promise.resolve()},send:(event,data)=>{if(event==="inited")initialization=data;return Promise.resolve()},
 request:(url,opts,callback)=>{if(opts?.form||opts?.formData){callback(Error("Unsupported LX request form"),null,null);return {abort(){}}}fetch(url,{method:opts?.method||"GET",headers:opts?.headers||{},body:opts?.body}).then(async r=>{const text=await r.text();let body=text;if((r.headers.get("content-type")||"").includes("json")){try{body=JSON.parse(text)}catch(_){}}callback(null,{statusCode:r.status,headers:r.headers,body},body)}).catch(e=>callback(e,null,null));return {abort(){}}}};
const window={lx}; globalThis.lx=lx;
$js
export async function stream(args){
 if(typeof handler!=="function")throw Error("Unsupported LX request handler");
 const source=${jsonEncode(declared['lxSource'])};
 if(!source)throw Error("LX source is required");
 if(!initialization?.status || !initialization.sources?.[source]?.actions?.includes("musicUrl"))throw Error("LX source not initialized");
 const quality={low:"128k",standard:"128k",high:"320k",super:"flac",lossless:"flac"}[args.quality]||args.quality||"128k";
 if(!initialization.sources[source].qualitys?.includes(quality))throw Error("LX quality unavailable");
 const result=await handler({source,action:"musicUrl",info:{type:quality,musicInfo:args.song||{id:args.id}}});
 return typeof result==="string"?{url:result}:result;
}
''';
      }
      final metadata = Map<String, dynamic>.from(declared)
        ..remove('adapter')
        ..remove('lxSource');
      return Bundle(source, {
        'plugin.json': utf8.encode(
          jsonEncode({
            'id': 'js.${digest(source).substring(0, 24)}',
            'name': sourceTitle(source),
            'version': '1.0.0',
            ...metadata,
            'main': 'index.js',
          }),
        ),
        'index.js': utf8.encode(wrapped),
      }, format: adapter == 'lx' ? 'LX subset' : 'MusicFree subset');
    }
    if (RegExp(r'\b(?:window|globalThis)\.lx\b|@source\s+lx\b').hasMatch(js)) {
      throw const FormatException('LX Music · requires the LX host API');
    }
    if (RegExp(r'\bmodule\.exports\b|\brequire\s*\(').hasMatch(js)) {
      throw const FormatException(
        'MusicFree / CommonJS · requires a compatible ES module',
      );
    }
    final line = RegExp(r'^\s*//\s*@omnimusic\s+(\{[^\n]+\})').firstMatch(js);
    final info = line == null
        ? <String, dynamic>{}
        : object(jsonDecode(line[1]!));
    if (!exportsOf(js).any({'stream', 'download', 'searchLyrics'}.contains)) {
      throw const FormatException(
        'Missing stream, download or searchLyrics export',
      );
    }
    return Bundle(source, {
      'plugin.json': utf8.encode(
        jsonEncode({
          'id': 'js.${digest(source).substring(0, 24)}',
          'name': sourceTitle(source),
          'version': '1.0.0',
          ...info,
          'main': 'index.js',
        }),
      ),
      'index.js': utf8.encode(js),
    }, format: 'JS');
  }

  bool canUpdate(Json old) =>
      signatureVerified &&
      old['signerFingerprint'] == signerFingerprint &&
      source == old['source'] &&
      Version.parse(version) > Version.parse(old['version']) &&
      jsonEncode(permissions) == jsonEncode(old['permissions'] ?? {}) &&
      unsupported.isEmpty &&
      (old['signerFingerprint'] == null ||
          old['signerFingerprint'] == signerFingerprint) &&
      (old['skin'] == null) == (manifest['skin'] == null);
  static Future<Bundle> load(String input) async {
    final raw = input.trim();
    if (raw.startsWith('#EXTM3U') ||
        raw.startsWith('{') ||
        raw.startsWith('[') ||
        raw.contains('\n')) {
      return Bundle.list(
        'paste:${digest(raw).substring(0, 16)}',
        SourceList.parse('Playlist', raw),
      );
    }
    String source = githubLocation(raw), sub = '';
    String? releaseNotes, releaseTag;
    // Windows rejects URLs as file names. Leave drive paths and UNC shares
    // to the local file system, and validate explicit URLs below.
    final location = Uri.tryParse(source);
    final localType =
        location != null && location.hasScheme && location.hasAuthority
        ? null
        : await FileSystemEntity.type(source);
    if (localType == FileSystemEntityType.directory) {
      final root = Directory(source).absolute;
      final files = <String, Uint8List>{};
      int total = 0;
      await for (final f in root.list(recursive: true, followLinks: false)) {
        if (f is! File) continue;
        final name = p.relative(f.path, from: root.path).replaceAll('\\', '/');
        if (name.startsWith('.git/')) continue;
        total += await f.length();
        if (total > maxBody || files.length > 1024) {
          throw const FormatException('Package too large');
        }
        files[name] = await f.readAsBytes();
      }
      return Bundle(root.path, files);
    }
    Uint8List bytes;
    Uri? remote;
    File? local;
    if (localType == FileSystemEntityType.file) {
      local = File(source).absolute;
      if (await local.length() > maxBody) {
        throw const FormatException('Package too large');
      }
      source = local.path;
      bytes = await local.readAsBytes();
    } else {
      var url = source;
      final match = RegExp(r'^(?:https?://)?(?:www\.)?github\.com/(.+)$')
          .firstMatch(source);
      final pieces = (match?[1] ?? source).split('/');
      final git =
          match != null || RegExp(r'^[\w.-]+/[\w.-]+$').hasMatch(source);
      if (git && pieces.length >= 2) {
        final repo = pieces.take(2).join('/');
        source = pieces.length == 2
            ? repo
            : 'https://github.com/${pieces.join('/')}';
        if (pieces.length == 2 ||
            pieces[2] == 'releases' && !source.endsWith('.zip')) {
          final release = pieces.length >= 5 && pieces[3] == 'tag'
              ? 'tags/${pieces[4]}'
              : 'latest';
          try {
            final info = await github('repos/$repo/releases/$release');
            if (info['body'] is String) releaseNotes = info['body'];
            if (info['tag_name'] is! String ||
                (info['tag_name'] as String).isEmpty) {
              throw const FormatException('Missing release tag');
            }
            releaseTag = info['tag_name'] as String;
            final assets = (info['assets'] as List).where(
              (e) => e['name'].toString().endsWith('.zip'),
            );
            url = assets.isEmpty
                ? info['zipball_url']
                : assets.first['browser_download_url'];
          } on HttpException catch (e) {
            if (e.message != 'HTTP 404' || release != 'latest') rethrow;
            url = 'https://api.github.com/repos/$repo/zipball';
          }
        } else if (pieces.length >= 4 && {'tree', 'blob'}.contains(pieces[2])) {
          url = 'https://api.github.com/repos/$repo/zipball/${pieces[3]}';
          sub = pieces
              .skip(4)
              .join('/')
              .replaceFirst(RegExp(r'(^|/)plugin\.json$'), '');
        } else {
          url = source;
        }
      }
      final uri = Uri.parse(url);
      if (uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        throw const FormatException('HTTPS required');
      }
      final suffix = p.extension(uri.path).toLowerCase();
      if (!git && suffix != '.m3u8' && directFormats.contains(suffix)) {
        return Bundle.list(source, SourceList.parse(source, uri.toString()));
      }
      remote = uri;
      final network = Network(
        git ? gitDomains : [uri.host],
        httpsOnly: true,
        githubLimits: GitHubLimits.packages,
      );
      try {
        final response = await network.request(
          uri,
          headers: {'User-Agent': 'OmniMusic/1.0'},
        );
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode}');
        }
        final mime = response.headers.contentType?.mimeType ?? '';
        if (!git &&
            mime.startsWith('audio/') &&
            !mime.contains('mpegurl') &&
            !mime.contains('scpls') &&
            !{'.pls', '.m3u', '.m3u8'}.contains(suffix)) {
          return Bundle.list(source, SourceList.parse(source, uri.toString()));
        }
        bytes = await bounded(response);
      } finally {
        network.close();
      }
    }
    if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4b) {
      if (bytes.length > 8388608) {
        throw const FormatException('Text source too large');
      }
      final text = utf8.decode(bytes).trim();
      if (text.isEmpty || text.startsWith('<')) {
        throw const FormatException('Expected a source file, not an HTML page');
      }
      if (text.startsWith('{')) {
        final data = object(jsonDecode(text));
        if (data.containsKey('main') || data.containsKey('skin')) {
          final key = data['main'] ?? data['skin'];
          if (key is! String || key == 'plugin.json') {
            throw const FormatException('Invalid entry');
          }
          final entry = safeName(key);
          Uint8List code;
          if (remote != null) {
            final next = remote.resolve(entry);
            if (next.origin != remote.origin ||
                next.hasQuery ||
                next.hasFragment ||
                !p.url.isWithin(p.url.dirname(remote.path), next.path)) {
              throw const FormatException('Unsafe manifest entry');
            }
            code = await getBytes(
              next,
              [remote.host],
              httpsOnly: true,
              limit: maxBody - bytes.length,
              githubLimits: GitHubLimits.packages,
            );
          } else {
            final dir = local!.parent.resolveSymbolicLinksSync();
            final companion = File(p.join(dir, entry));
            if (!await companion.exists() ||
                !p.isWithin(dir, await companion.resolveSymbolicLinks()) ||
                await companion.length() + bytes.length > maxBody) {
              throw const FormatException(
                'Missing entry · import the original folder or ZIP',
              );
            }
            code = await companion.readAsBytes();
          }
          return Bundle(source, {'plugin.json': bytes, entry: code});
        }
      }
      if (!text.startsWith('[') &&
          !text.startsWith('{') &&
          !text.startsWith('#') &&
          (p.extension(remote?.path ?? source).toLowerCase() == '.js' ||
              RegExp(r'\bexport\s+|module\.exports|(?:window|globalThis)\.lx\b')
                  .hasMatch(text))) {
        return script(source, text);
      }
      return Bundle.list(source, SourceList.parse(source, text, base: remote));
    }
    final archive = ZipDecoder().decodeBytes(bytes);
    if (archive.length > 2048) throw const FormatException('Too many files');
    final candidates =
        archive.files
            .where(
              (e) => e.name == 'plugin.json' || e.name.endsWith('/plugin.json'),
            )
            .where((e) => sub.isEmpty || e.name.endsWith('/$sub/plugin.json'))
            .toList()
          ..sort((a, b) => a.name.length.compareTo(b.name.length));
    if (candidates.isEmpty) throw const FormatException('Missing plugin.json');
    if (candidates.length > 1) {
      final chosen = candidates.first.name;
      final top = chosen.split('/').length;
      if (top > 2 ||
          candidates.skip(1).any((c) => c.name.split('/').length <= top)) {
        throw const FormatException('Multiple plugins · choose a subfolder');
      }
    }
    final prefix = candidates.first.name.substring(
      0,
      candidates.first.name.length - 11,
    );
    final files = <String, Uint8List>{};
    int size = 0;
    for (final entry in archive) {
      if (!entry.name.startsWith(prefix) || !entry.isFile) continue;
      final name = safeName(entry.name.substring(prefix.length));
      size += entry.size;
      if (size > maxBody || entry.isSymbolicLink || files.containsKey(name)) {
        throw const FormatException('Unsafe ZIP');
      }
      files[name] = entry.content;
    }
    final bundle = Bundle(source, files, format: 'ZIP')
      .._releaseNotes = releaseNotes;
    if (releaseTag != null) bundle.validateReleaseTag(releaseTag);
    return bundle;
  }
}
