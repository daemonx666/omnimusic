import '../db/store.dart';

/// Skins that ship with the app. Their ids contain a colon, which plugin ids
/// cannot, so they never collide with an installed skin.
abstract final class BuiltinSkins {
  static const glass = 'builtin:glass';
  static const simple = 'builtin:simple';
  static const classic = 'builtin:classic';

  /// The look used when no skin was chosen.
  static const fallback = glass;

  static const ids = [glass, simple, classic];

  static bool contains(Object? id) => ids.contains(id);

  static Json data(String id) => switch (id) {
    glass => {
      'base': 'dark',
      'colors': {
        'background': '#06080B',
        'surface': '#14171C',
        'surfaceVariant': '#1D2127',
        'text': '#FFFFFF',
        'textSecondary': '#BCC1C8',
        'textDisabled': '#5F646C',
        'primary': '#3EE6D8',
        'onPrimary': '#04201E',
        'primarySoft': '#2E3EE6D8',
        'border': '#24FFFFFF',
        'coverAccent': '#3EE6D8',
      },
      'shape': {'radius': 18},
      'surface': {'material': 'glass', 'blur': 28, 'glow': .6, 'ambient': true},
      'navigation': {'tabBar': 'floating'},
      'list': {'style': 'plain'},
      'typography': {'largeTitles': true},
      'player': {'layout': 'artwork'},
    },
    simple => {
      'base': 'system',
      'colors': {
        'background': '#F2F2F7',
        'surface': '#FFFFFF',
        'surfaceVariant': '#E9E9EE',
        'text': '#000000',
        'textSecondary': '#6B6B76',
        'primary': '#07726E',
        'primarySoft': '#E1F0EF',
        'border': '#2E3C3C43',
      },
      'colorsDark': {
        'background': '#000000',
        'surface': '#1C1C1E',
        'surfaceVariant': '#2C2C2E',
        'text': '#FFFFFF',
        'textSecondary': '#98989F',
        'primary': '#2CC5BF',
        'onPrimary': '#06201F',
        'primarySoft': '#16302F',
        'border': '#40545458',
      },
      'shape': {'radius': 12},
      'surface': {'material': 'solid', 'blur': 24},
      'navigation': {'tabBar': 'docked'},
      'list': {'style': 'plain'},
      'typography': {'largeTitles': true},
    },
    _ => {'base': 'system'},
  };
}
