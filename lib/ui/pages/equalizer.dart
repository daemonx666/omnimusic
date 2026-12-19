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
  String? _device;

  @override
  void initState() {
    super.initState();
    _device = s.a.equalizerDevice;
    s.a.addListener(_follow);
  }

  /// Another output may bring its own curve while the page is open.
  void _follow() {
    if (_device != s.a.equalizerDevice) {
      _device = s.a.equalizerDevice;
      _later?.cancel();
    }
    if (!mounted || _later?.isActive == true) return;
    // The output shown under the curve may have changed as well.
    setState(() => draft = s.d.equalizer);
  }

  @override
  void dispose() {
    s.a.removeListener(_follow);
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
    final glass = s.a.skin.ambient;
    final page = Scaffold(
      // A glass skin shows its ambient light behind this page as well.
      backgroundColor: glass ? c.background.withValues(alpha: 0) : null,
      appBar: AppBar(
        backgroundColor: glass ? c.background.withValues(alpha: 0) : null,
        surfaceTintColor: glass ? c.background.withValues(alpha: 0) : null,
        title: Text(t('均衡器', 'Equalizer')),
        actions: [
          Semantics(
            label: t('启用均衡器', 'Equalizer on'),
            child: Switch(
              value: draft.on,
              onChanged: (on) => _apply(draft.copyWith(on: on)),
            ),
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
                const SizedBox(height: 16),
                s.panel(
                  radius: 22,
                  child: SizedBox(
                    height: 190,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 14, 14, 10),
                      child: CustomPaint(
                        painter: _CurvePainter(
                          draft,
                          draft.on ? c.primary : c.textDisabled,
                          c.border,
                          label: c.textSecondary,
                          glow: draft.on ? s.a.skin.glow : 0,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    for (final (i, (title, value, lit)) in [
                      (
                        t('前级衰减', 'Preamp'),
                        '${(draft.headroom == 0 ? 0.0 : draft.headroom).toStringAsFixed(1)} dB',
                        false,
                      ),
                      (
                        t('峰值提升', 'Peak boost'),
                        // Negating zero would show -0.0.
                        draft.headroom == 0
                            ? '0.0 dB'
                            : '+${(-draft.headroom).toStringAsFixed(1)} dB',
                        draft.active,
                      ),
                      (
                        t('防破音', 'Clipping guard'),
                        draft.active ? t('已保护', 'On') : t('未启用', 'Off'),
                        draft.active,
                      ),
                    ].indexed) ...[
                      if (i > 0) const SizedBox(width: 10),
                      Expanded(
                        child: s.panel(
                          radius: 16,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.textSecondary,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    value,
                                    style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: lit ? c.primary : c.text,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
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
                if (s.a.output case final route?)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t('按播放设备分别保存', 'Keep one per output')),
                    subtitle: Text(
                      '${t('当前', 'Now')}：${switch (route.kind) {
                        'bluetooth' => t('蓝牙', 'Bluetooth'),
                        'wired' => t('有线耳机', 'Wired headphones'),
                        'usb' => 'USB',
                        'display' => t('显示器', 'Display'),
                        'airplay' => 'AirPlay',
                        'headphones' => t('耳机', 'Headphones'),
                        'speaker' => t('扬声器', 'Speaker'),
                        _ => t('系统输出', 'System output'),
                      }}${route.name.isEmpty ? '' : ' · ${route.name}'}',
                    ),
                    value: s.a.settings['equalizerByDevice'] == true,
                    onChanged: (on) => s.guard(() async {
                      await s.a.setEqualizerByDevice(on);
                      if (mounted) setState(() => draft = s.d.equalizer);
                    }),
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
    if (!glass) return page;
    return Stack(
      fit: StackFit.expand,
      children: [
        _Ambient(first: c.primary, second: c.coverAccent, ground: c.background),
        page,
      ],
    );
  }
}

class _CurvePainter extends CustomPainter {
  final Equalizer value;
  final Color line, axis;

  /// The dB scale on the left. Without it only the zero line is drawn.
  final Color? label;

  /// How strongly the curve glows, from the skin.
  final double glow;
  const _CurvePainter(
    this.value,
    this.line,
    this.axis, {
    this.label,
    this.glow = 0,
  });

  static const _low = 22.0, _high = 19000.0, _range = 18.0;

  static double _x(double frequency, double width) =>
      width * math.log(frequency / _low) / math.log(_high / _low);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = label == null ? 0.0 : 30.0;
    final width = size.width - scale, middle = size.height / 2;
    double y(double db) => middle - db.clamp(-_range, _range) / _range * middle;
    canvas.save();
    canvas.translate(scale, 0);
    for (final db
        in label == null ? const [0.0] : const [12.0, 6.0, 0.0, -6.0, -12.0]) {
      canvas.drawLine(
        Offset(0, y(db)),
        Offset(width, y(db)),
        Paint()
          ..color = db == 0 ? axis : axis.withValues(alpha: axis.a * .45)
          ..strokeWidth = 1,
      );
      if (label case final color?) {
        final text = TextPainter(
          text: TextSpan(
            text: db > 0 ? '+${db.round()}' : '${db.round()}',
            style: TextStyle(
              fontSize: 10,
              color: color,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        text.paint(canvas, Offset(-text.width - 8, y(db) - text.height / 2));
      }
    }
    final path = Path();
    const steps = 96;
    for (int i = 0; i <= steps; i++) {
      final frequency = _low * math.pow(_high / _low, i / steps).toDouble();
      // Neighbouring bands can add up to more than one band allows.
      final x = width * i / steps, top = y(value.responseAt(frequency));
      i == 0 ? path.moveTo(x, top) : path.lineTo(x, top);
    }
    if (label != null) {
      final area = Path.from(path)
        ..lineTo(width, middle)
        ..lineTo(0, middle)
        ..close();
      canvas.drawPath(area, Paint()..color = line.withValues(alpha: .12));
    }
    if (glow > 0) {
      canvas.drawPath(
        path,
        Paint()
          ..color = line.withValues(alpha: .5 * glow)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 8
          ..strokeJoin = StrokeJoin.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round,
    );
    if (label != null) {
      // A dot on the curve at each band that was moved.
      final dot = Paint()..color = line;
      for (final (i, band) in Equalizer.bands.indexed) {
        if (value.gains[i] == 0) continue;
        final f = band.toDouble();
        canvas.drawCircle(Offset(_x(f, width), y(value.responseAt(f))), 4, dot);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CurvePainter old) =>
      old.value != value ||
      old.line != line ||
      old.axis != axis ||
      old.label != label ||
      old.glow != glow;
}
