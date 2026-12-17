part of '../shell.dart';

/// One slow clock for everything that moves on the player. Separate timers
/// drift apart, and every extra phase costs another full frame.
class _Beat {
  static const period = Duration(milliseconds: 50);
  final _listeners = <VoidCallback>{};
  Timer? _timer;

  /// Counts missed intervals as well.
  int get tick => _timer?.tick ?? 0;

  void add(VoidCallback listener) {
    _listeners.add(listener);
    _timer ??= Timer.periodic(period, (_) {
      for (final call in _listeners.toList()) {
        if (_listeners.contains(call)) call();
      }
    });
  }

  void remove(VoidCallback listener) {
    _listeners.remove(listener);
    if (_listeners.isNotEmpty) return;
    _timer?.cancel();
    _timer = null;
  }
}

final _beat = _Beat();

class _SpectrumBars extends StatefulWidget {
  final Workspace app;
  final Song song;
  final bool playing;
  final Color color;
  const _SpectrumBars({
    required this.app,
    required this.song,
    required this.playing,
    required this.color,
  });
  @override
  State<_SpectrumBars> createState() => _SpectrumBarsState();
}

class _SpectrumBarsState extends State<_SpectrumBars>
    with WidgetsBindingObserver {
  final _levels = _Levels();
  final _since = Stopwatch();
  final _sample = Float64List(Spectrum.bands);
  Duration _position = Duration.zero;
  bool _visible = false, _active = false, _reduced = false;

  Workspace get a => widget.app;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance..addObserver(this);
    _active = binding.lifecycleState == AppLifecycleState.resumed;
    a.deck.position.addListener(_moved);
    _moved();
  }

  /// The player reports its position a few times a second. Count between two
  /// reports so the bars stay with the sound.
  void _moved() {
    _position = a.deck.position.value;
    _since
      ..reset()
      ..start();
  }

  void _sync() {
    if (!widget.playing || !_visible || !_active || _reduced) {
      _beat.remove(_step);
      return;
    }
    _beat.add(_step);
  }

  void _step() {
    final data = a.spectrum.current.value;
    if (data == null) return;
    final drift = _since.elapsed;
    data.read(
      _position +
          (drift < const Duration(seconds: 1)
              ? drift * a.deck.rate
              : Duration.zero),
      _sample,
    );
    _levels.follow(_sample);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.disableAnimationsOf(context);
    _visible = TickerMode.valuesOf(context).enabled;
    _prepare();
    _sync();
  }

  @override
  void didUpdateWidget(_SpectrumBars old) {
    super.didUpdateWidget(old);
    if (old.song.key != widget.song.key) {
      _levels.clear();
      _prepare();
    }
    _sync();
  }

  void _prepare() {
    if (_reduced) return;
    // Changing a listenable during build is not allowed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) a.spectrum.show(widget.song);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    a.deck.position.removeListener(_moved);
    _beat.remove(_step);
    _levels.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _reduced
      ? const SizedBox.shrink()
      : ExcludeSemantics(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 650),
            child: RepaintBoundary(
              child: CustomPaint(
                size: const Size(double.infinity, 34),
                painter: _SpectrumPainter(_levels, widget.color),
              ),
            ),
          ),
        );
}

class _Levels extends ChangeNotifier {
  final values = Float64List(Spectrum.bands);

  /// Bars rise at once and fall gradually.
  void follow(Float64List next) {
    for (int i = 0; i < values.length; i++) {
      values[i] = math.max(next[i], values[i] - .07);
    }
    notifyListeners();
  }

  void clear() {
    values.fillRange(0, values.length, 0);
    notifyListeners();
  }
}

class _SpectrumPainter extends CustomPainter {
  final _Levels levels;
  final Color color;
  _SpectrumPainter(this.levels, this.color) : super(repaint: levels);

  @override
  void paint(Canvas canvas, Size size) {
    final slot = size.width / levels.values.length;
    final width = math.max(2.0, slot * .56);
    final paint = Paint()..color = color.withValues(alpha: .82);
    for (final (i, level) in levels.values.indexed) {
      final height = math.max(2.0, level * size.height);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(
            slot * i + (slot - width) / 2,
            size.height - height,
            width,
            height,
          ),
          Radius.circular(width / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_SpectrumPainter old) =>
      old.color != color || old.levels != levels;
}
