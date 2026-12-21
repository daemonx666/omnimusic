import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../app_release.dart';
import '../db/store.dart';
import 'package.dart';
import 'source_list.dart';
import 'soma_radio.dart';

export 'soma_radio.dart' show SomaRadio;

enum Category { source, lyrics, skin, download, other }

Set<Category> kinds(Iterable features) => {
  if (features.contains('stream') || features.contains('search'))
    Category.source,
  if (features.contains('searchLyrics') || features.contains('lyrics'))
    Category.lyrics,
  if (features.contains('skin')) Category.skin,
  if (features.contains('download')) Category.download,
};

class Preset {
  final String id, name, zh, en;
  final Category kind;
  final String? repo;
  const Preset(this.id, this.kind, this.name, this.zh, this.en, {this.repo});
  Future<Bundle> resolve() async {
    if (repo != null) {
      final plugin = await Bundle.load('https://github.com/$repo');
      if (plugin.id != id || !plugin.capabilities.contains('stream')) {
        throw const FormatException(
          'Unexpected plugin identity or capabilities',
        );
      }
      return plugin;
    }
    final source = 'builtin:$id';
    if (id == 'omni.studio') {
      const music = {
        'dawn': ('雾中来信', 27000),
        'tram': ('蓝线末班车', 22200),
        'tide': ('月落潮生', 33000),
      };
      final tracks = <Json>[
        for (final entry in music.entries)
          {
            'id': entry.key,
            'name': entry.value.$1,
            'artist': 'OmniMusic',
            'album': name,
            'duration': entry.value.$2,
            'live': false,
            'url': 'asset:${entry.key}.mp3',
          },
      ];
      final bundle = Bundle.list(
        source,
        SourceList(name, 'MP3', tracks, 0),
        id: id,
      );
      for (final entry in music.entries) {
        final file = '${entry.key}.mp3';
        final asset = await rootBundle.load('assets/studio/$file');
        bundle.files[file] = asset.buffer.asUint8List(
          asset.offsetInBytes,
          asset.lengthInBytes,
        );
      }

      bundle.capabilities.add('download');
      return bundle;
    }
    if (id == SomaRadio.id) {
      final bundle = Bundle.list(source, SomaRadio(), id: id);
      bundle.manifest['version'] = SomaRadio.version;
      return bundle;
    }
    final skin = kind == Category.skin;
    final manifest = <String, dynamic>{
      'id': id,
      'name': name,
      'version': id == 'omni.lrclib' ? '1.0.1' : '1.0.0',
      'author': 'OmniMusic',
      if (skin) 'skin': 'skin.json' else 'main': 'index.js',
      if (!skin)
        'permissions': {
          'network': ['lrclib.net'],
        },
    };
    return Bundle(source, {
      'plugin.json': utf8.encode(jsonEncode(manifest)),
      if (skin)
        'skin.json': utf8.encode(jsonEncode(_themes[id]!))
      else
        'index.js': utf8.encode(_lyrics),
    }, format: 'OmniMusic');
  }
}

const presets = [
  Preset(
    'omni.studio',
    Category.source,
    'Studio Sessions',
    '3 首原创器乐短曲 · 离线试听和下载',
    '3 original instrumental sketches · Offline',
  ),
  Preset(
    'omni.radio',
    Category.source,
    'SomaFM',
    '7 个直播频道 · 氛围、电子与独立音乐',
    '7 live stations · Ambient, electronic and indie',
  ),
  Preset(
    'omni.lrclib',
    Category.lyrics,
    'LRCLIB',
    '按歌名和艺人查找同步歌词',
    'Find timed lyrics by artist and title',
  ),
  Preset(
    'omni.amber',
    Category.skin,
    'Amber',
    '琥珀夜色 · 紧凑深色',
    'Warm amber · Compact dark',
  ),
  Preset('omni.sage', Category.skin, 'Sage', '青瓷 · 柔和浅色', 'Soft jade · Light'),
  Preset(
    'netease',
    Category.source,
    '网易云音乐 · MyGo',
    '社区插件 · sogud',
    'Community · sogud',
    repo: 'sogud/mygo-music-netease',
  ),
  Preset(
    'lizhi',
    Category.source,
    'Li Zhi · MyGo',
    '社区插件 · djyde',
    'Community · djyde',
    repo: 'djyde/mygo-lizhi',
  ),
];

const _themes = {
  'omni.amber': {
    'base': 'dark',
    'density': 'compact',
    'shape': {'radius': 7},
    'colors': {
      'background': '#171412',
      'surface': '#231E19',
      'surfaceVariant': '#2B241F',
      'text': '#F4EADF',
      'textSecondary': '#BCA994',
      'primary': '#EAB169',
      'onPrimary': '#281908',
      'border': '#423629',
      'coverAccent': '#F5CC93',
    },
  },
  'omni.sage': {
    'base': 'light',
    'density': 'standard',
    'shape': {'radius': 14},
    'colors': {
      'background': '#F3F6F0',
      'surface': '#FCFDF9',
      'surfaceVariant': '#E7EFE8',
      'text': '#132F29',
      'textSecondary': '#547069',
      'primary': '#207361',
      'onPrimary': '#FFFFFF',
      'border': '#D3E2D9',
      'coverAccent': '#9BCBB1',
    },
  },
};

const _lyrics =
    """
export async function searchLyrics({title,artist,album,duration}){
  if(!title||!artist)return {lines:[]};
  const params=new URLSearchParams({track_name:title,artist_name:artist});
  if(album)params.set("album_name",album);
  const response=await fetch("https://lrclib.net/api/search?"+params,{
    headers:{"User-Agent":"OmniMusic/$appVersion ($appProjectUrl)"}
  });
  if(!response.ok)throw Error("LRCLIB HTTP "+response.status);
  const seconds=duration/1000;
  const norm=s=>String(s||"").toLowerCase().trim();
  const matches=(await response.json()).filter(r=>
    (r.syncedLyrics||r.plainLyrics)&&norm(r.trackName)===norm(title)&&
    norm(r.artistName)===norm(artist)&&(!seconds||Math.abs(r.duration-seconds)<=5));
  matches.sort((a,b)=>Number(!!b.syncedLyrics)-Number(!!a.syncedLyrics)||
    Math.abs(a.duration-seconds)-Math.abs(b.duration-seconds));
  const first=matches[0];
  return first?{lrc:first.syncedLyrics||first.plainLyrics}:{lines:[]};
}
""";
