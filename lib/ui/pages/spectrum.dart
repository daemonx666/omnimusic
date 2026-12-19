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
    if (_active) _prepare();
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
    if (_reduced || !_visible || !_active) return;
    // Changing a listenable during build is not allowed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _visible &&
          _active &&
          !_reduced &&
          a.deck.current?.key == widget.song.key) {
        a.spectrum.show(widget.song);
      }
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

/// Loudness over the whole track, from the cached spectrum.
final _outlines = Expando<Float64List>();
Float64List _outline(Spectrum spectrum) => _outlines[spectrum] ??= () {
  const count = 160;
  final result = Float64List(count);
  final frames = spectrum.frames;
  if (frames == 0) return result;
  var loudest = 1e-9;
  for (int bar = 0; bar < count; bar++) {
    final from = bar * frames ~/ count;
    final to = math.max(from + 1, (bar + 1) * frames ~/ count);
    var sum = 0.0;
    for (int f = from; f < to && f < frames; f++) {
      var frame = 0;
      for (int b = 0; b < Spectrum.bands; b++) {
        frame += spectrum.levels[f * Spectrum.bands + b];
      }
      sum += frame;
    }
    result[bar] = sum / (to - from);
    loudest = math.max(loudest, result[bar]);
  }
  for (int i = 0; i < count; i++) {
    // Quiet passages stay visible.
    result[i] = .12 + .88 * math.pow(result[i] / loudest, 1.6);
  }
  return result;
}();

class _Waveform extends StatefulWidget {
  final Spectrum spectrum;
  final int position, length;
  final ({Duration from, Duration to, String key})? loop;
  final Color played, rest;
  final String label;
  final ValueChanged<bool>? onScrub;
  final ValueChanged<int> onSeek;
  const _Waveform({
    required this.spectrum,
    required this.position,
    required this.length,
    required this.loop,
    required this.played,
    required this.rest,
    required this.label,
    required this.onSeek,
    this.onScrub,
    this.glow = 0,
  });
  final double glow;
  @override
  State<_Waveform> createState() => _WaveformState();
}

class _WaveformState extends State<_Waveform> {
  int? _dragging;

  int _at(double dx, double width) =>
      (dx / width).clamp(0.0, 1.0) * widget.length ~/ 1;

  void _end() {
    final target = _dragging;
    setState(() => _dragging = null);
    widget.onScrub?.call(false);
    if (target != null) widget.onSeek(target);
  }

  @override
  Widget build(BuildContext context) {
    final shown = _dragging ?? widget.position;
    final step = math.max(5000, widget.length ~/ 20);
    return Semantics(
      slider: true,
      label: widget.label,
      value: timeLabel(shown),
      increasedValue: timeLabel(math.min(widget.length, shown + step)),
      decreasedValue: timeLabel(math.max(0, shown - step)),
      onIncrease: () => widget.onSeek(math.min(widget.length, shown + step)),
      onDecrease: () => widget.onSeek(math.max(0, shown - step)),
      child: LayoutBuilder(
        builder: (_, box) => GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (e) => widget.onSeek(_at(e.localPosition.dx, box.maxWidth)),
          onHorizontalDragStart: (e) {
            widget.onScrub?.call(true);
            setState(() => _dragging = _at(e.localPosition.dx, box.maxWidth));
          },
          onHorizontalDragUpdate: (e) =>
              setState(() => _dragging = _at(e.localPosition.dx, box.maxWidth)),
          onHorizontalDragEnd: (_) => _end(),
          onHorizontalDragCancel: _end,
          child: SizedBox(
            height: 34,
            width: double.infinity,
            child: CustomPaint(
              painter: _WavePainter(
                _outline(widget.spectrum),
                shown / widget.length,
                widget.loop == null
                    ? null
                    : (
                        widget.loop!.from.inMilliseconds / widget.length,
                        widget.loop!.to.inMilliseconds / widget.length,
                      ),
                widget.played,
                widget.rest,
                widget.glow,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WavePainter extends CustomPainter {
  final Float64List bars;
  final double done;
  final (double, double)? loop;
  final Color played, rest;

  /// How strongly the played part glows, from the skin.
  final double glow;
  const _WavePainter(
    this.bars,
    this.done,
    this.loop,
    this.played,
    this.rest, [
    this.glow = 0,
  ]);

  @override
  void paint(Canvas canvas, Size size) {
    final part = loop;
    if (part != null) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(
            part.$1 * size.width,
            0,
            part.$2 * size.width,
            size.height,
          ),
          const Radius.circular(4),
        ),
        Paint()..color = played.withValues(alpha: .16),
      );
    }
    final gap = size.width / bars.length;
    final width = math.max(1.0, gap * .62);
    final on = Paint()..color = played, off = Paint()..color = rest;
    final halo = Paint()
      ..color = played.withValues(alpha: .55 * glow)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4);
    for (int i = 0; i < bars.length; i++) {
      final x = i * gap + (gap - width) / 2;
      final h = math.max(2.0, bars[i] * (size.height - 6));
      final bar = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, (size.height - h) / 2, width, h),
        Radius.circular(width / 2),
      );
      final done = (i + .5) / bars.length <= this.done;
      if (done && glow > 0) canvas.drawRRect(bar.inflate(1), halo);
      canvas.drawRRect(bar, done ? on : off);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.bars != bars ||
      old.done != done ||
      old.loop != loop ||
      old.played != played ||
      old.rest != rest ||
      old.glow != glow;
}
