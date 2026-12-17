part of '../shell.dart';

extension _SoundPages on _Shell {
  String rateLabel(double rate) =>
      '${rate.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')}×';

  Map<String, String> get curveNames => {
    'flat': t('平直', 'Flat'),
    'bass': t('低音增强', 'Bass boost'),
    'treble': t('高音增强', 'Treble boost'),
    'vocal': t('人声', 'Vocal'),
    'pop': t('流行', 'Pop'),
    'rock': t('摇滚', 'Rock'),
    'classical': t('古典', 'Classical'),
    'night': t('夜间', 'Night'),
  };

  /// Null when the curve matches no preset.
  String? curveName(Equalizer value) {
    for (final e in value.saved.entries) {
      if (listEquals(e.value, value.gains)) return e.key;
    }
    for (final e in Equalizer.presets.entries) {
      if (listEquals(e.value, value.gains)) return curveNames[e.key];
    }
    return null;
  }

  Future<void> rateOptions() => guard(() async {
    final value = await choose(t('播放速度', 'Playback speed'), {
      for (final rate in [.5, .75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0])
        rate: rate == 1
            ? '${rateLabel(rate)}  ${t('正常', 'Normal')}'
            : rateLabel(rate),
    });
    if (value != null) await d.setRate(value);
  });

  Future<void> equalizerPage() => Navigator.push<void>(
    context,
    MaterialPageRoute(builder: (_) => _EqualizerPage(shell: this)),
  );
}

class _EqualizerPage extends StatefulWidget {
  final _Shell shell;
  const _EqualizerPage({required this.shell});
  @override
  State<_EqualizerPage> createState() => _EqualizerPageState();
}

class _EqualizerPageState extends State<_EqualizerPage> {
  _Shell get s => widget.shell;
  late Equalizer draft = s.d.equalizer;
  Timer? _later;

  @override
  void dispose() {
    _later?.cancel();
    super.dispose();
  }

  Future<void> _apply(Equalizer value, {bool save = true}) {
    setState(() => draft = value);
    _later?.cancel();
    return s.guard(() => s.a.setEqualizer(value, save: save));
  }

  /// Every change rebuilds the decoder filter. Wait for the finger to slow.
  void _drag(int band, double gain) {
    final gains = [...draft.gains];
    // A small dead zone makes it easy to return to zero.
    gains[band] = gain.abs() < .4 ? 0 : (gain * 2).round() / 2;
    if (listEquals(gains, draft.gains)) return;
    setState(() => draft = draft.copyWith(on: true, gains: gains));
    _later?.cancel();
    _later = Timer(
      const Duration(milliseconds: 120),
      () => s.guard(() => s.a.setEqualizer(draft, save: false)),
    );
  }

  Future<void> _save() async {
    final name = await s.ask(s.t('预设名称', 'Preset name'));
    if (name == null) return;
    await _apply(draft.copyWith(saved: {...draft.saved, name: draft.gains}));
  }

  String _hertz(int value) => value < 1000 ? '$value' : '${value ~/ 1000}k';

  @override
  Widget build(BuildContext context) {
    final t = s.t, c = context.omni;
    final name = s.curveName(draft);
    Widget chip(String label, List<double> gains) => ChoiceChip(
      label: Text(label),
      selected: draft.on && listEquals(draft.gains, gains),
      onSelected: (_) => _apply(draft.copyWith(on: true, gains: gains)),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(t('均衡器', 'Equalizer')),
        actions: [
          Switch(
            value: draft.on,
            onChanged: (on) => _apply(draft.copyWith(on: on)),
          ),
          const SizedBox(width: 12),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final e in Equalizer.presets.entries)
                      chip(s.curveNames[e.key]!, e.value),
                    for (final e in draft.saved.entries)
                      InputChip(
                        label: Text(e.key),
                        selected: draft.on && listEquals(draft.gains, e.value),
                        onPressed: () =>
                            _apply(draft.copyWith(on: true, gains: e.value)),
                        onDeleted: () => _apply(
                          draft.copyWith(
                            saved: {...draft.saved}..remove(e.key),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                SizedBox(
                  height: 70,
                  child: CustomPaint(
                    painter: _CurvePainter(
                      draft,
                      draft.on ? c.primary : c.textDisabled,
                      c.border,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 250,
                  child: Row(
                    children: [
                      for (final (i, band) in Equalizer.bands.indexed)
                        Expanded(
                          child: Column(
                            children: [
                              FittedBox(
                                child: Text(
                                  draft.gains[i] == 0
                                      ? '0'
                                      : '${draft.gains[i] > 0 ? '+' : ''}${draft.gains[i].toStringAsFixed(1)}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: c.textSecondary,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: RotatedBox(
                                  quarterTurns: 3,
                                  child: SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 3,
                                      overlayShape:
                                          const RoundSliderOverlayShape(
                                            overlayRadius: 14,
                                          ),
                                    ),
                                    child: Slider(
                                      value: draft.gains[i],
                                      min: -Equalizer.limit,
                                      max: Equalizer.limit,
                                      activeColor: draft.on
                                          ? null
                                          : c.textDisabled,
                                      semanticFormatterCallback: (v) =>
                                          '$band Hz ${v.toStringAsFixed(1)} dB',
                                      onChanged: (v) => _drag(i, v),
                                      onChangeEnd: (_) => _apply(draft),
                                    ),
                                  ),
                                ),
                              ),
                              Text(
                                _hertz(band),
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: name != null ? null : _save,
                      child: Text(t('存为预设', 'Save preset')),
                    ),
                    OutlinedButton(
                      onPressed: () =>
                          _apply(draft.copyWith(gains: Equalizer.flat)),
                      child: Text(t('归零', 'Reset')),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  t(
                    '提升频段时会自动降低整体音量，避免破音。',
                    'Boosting a band lowers the overall volume to avoid distortion.',
                  ),
                  style: TextStyle(color: c.textSecondary, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CurvePainter extends CustomPainter {
  final Equalizer value;
  final Color line, axis;
  const _CurvePainter(this.value, this.line, this.axis);

  @override
  void paint(Canvas canvas, Size size) {
    final middle = size.height / 2;
    canvas.drawLine(
      Offset(0, middle),
      Offset(size.width, middle),
      Paint()..color = axis,
    );
    final path = Path();
    const steps = 96;
    for (int i = 0; i <= steps; i++) {
      final frequency = 22 * math.pow(19000 / 22, i / steps).toDouble();
      // Neighbouring bands can add up to more than one band allows.
      final db = value.responseAt(frequency).clamp(-18.0, 18.0);
      final x = size.width * i / steps, y = middle - db / 18 * middle;
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_CurvePainter old) =>
      old.value != value || old.line != line || old.axis != axis;
}
