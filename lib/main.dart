import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'core/skins/skin.dart';
import 'ui/shell.dart';
import 'ui/theme/app_theme.dart';
import 'ui/theme/omni_colors.dart';
import 'workspace.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 12 * 1024 * 1024;
  try {
    MediaKit.ensureInitialized();
    final app = await Workspace.open();
    runApp(OmniMusicApp(workspace: app));
  } catch (e, stack) {
    debugPrint('Startup: $e\n$stack');
    runApp(OmniMusicApp(error: e.toString()));
  }
}

class OmniMusicApp extends StatelessWidget {
  final Workspace? workspace;
  final String? error;
  const OmniMusicApp({super.key, this.workspace, this.error});
  @override
  Widget build(BuildContext context) {
    final app = workspace;
    if (app == null) {
      return MaterialApp(
        home: Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('OmniMusic'),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: SelectableText(error!),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    return ListenableBuilder(
      listenable: app.appearance,
      builder: (context, _) {
        final Skin skin = app.skin;
        return MaterialApp(
          title: 'OmniMusic',
          debugShowCheckedModeBanner: false,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          supportedLocales: const [Locale('zh'), Locale('en')],
          locale: Locale(app.lang),
          theme: buildTheme(skin, Brightness.light),
          darkTheme: buildTheme(skin, Brightness.dark),
          // A skin made for one mode, such as glass, keeps it.
          themeMode: switch (skin.data['base'] == 'system'
              ? app.settings['theme']
              : skin.data['base'] ?? app.settings['theme']) {
            'light' => ThemeMode.light,
            'dark' => ThemeMode.dark,
            _ => ThemeMode.system,
          },
          builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
            value: statusBarOn(context.omni.background),
            child: child!,
          ),
          home: ListenableBuilder(
            listenable: app,
            builder: (_, _) => Shell(app: app),
          ),
        );
      },
    );
  }
}
