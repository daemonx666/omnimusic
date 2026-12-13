// Reproducible vector geometry for every launcher size. All rasters are drawn
// from scratch. The two Apple catalogs supply the approved sizes and names.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

enum Surface { square, desktop, legacy, adaptive }

typedef Job = ({String path, int size, Surface kind});
typedef Rgb = (double, double, double);

double bound(double t) => t.clamp(0.0, 1.0);
Rgb blend(Rgb a, Rgb b, double t) {
  final p = bound(t);
  return (
    a.$1 + (b.$1 - a.$1) * p,
    a.$2 + (b.$2 - a.$2) * p,
    a.$3 + (b.$3 - a.$3) * p,
  );
}

double roundRect(double x, double y, double w, double h, double radius) {
  final dx = x.abs() - w + radius, dy = y.abs() - h + radius;
  final a = max(0.0, dx), b = max(0.0, dy);
  return sqrt(a * a + b * b) + min(0.0, max(dx, dy)) - radius;
}

img.Image draw(int size, Surface kind) {
  final opaque = kind == Surface.square;
  final layer = kind == Surface.adaptive;
  final desktop = kind == Surface.desktop;
  final scale = desktop
      ? .805
      : layer
      ? .86
      : kind == Surface.legacy
      ? .93
      : 1.0;
  final width = max(size, min(768, size * 4));
  final image = img.Image(
    width: width,
    height: width,
    numChannels: opaque ? 3 : 4,
  );
  final edge = 1 / (width * scale);
  for (var py = 0; py < width; py++) {
    final y = ((py + .5) / width - .5) / scale;
    for (var px = 0; px < width; px++) {
      final x = ((px + .5) / width - .5) / scale;
      double inside(double d) => bound(.5 - d / edge);
      final r = sqrt(x * x + y * y);
      final rect = roundRect(x, y, .5, .5, .224);
      final shadow = desktop
          ? .26 * exp(-max(0.0, roundRect(x, y - .022, .492, .492, .224)) * 64)
          : 0.0;
      double alpha = opaque
          ? 1
          : layer
          ? inside(r - .347)
          : inside(rect);
      if (alpha + shadow < .001) continue;
      var color = blend((72, 229, 205), (0, 119, 124), .5 + y * .79 + x * .44);
      color = blend(color, (
        166,
        255,
        234,
      ), .29 * max(0, 1 - 3 * ((x + .37) * (x + .37) + (y + .42) * (y + .42))));
      if (!layer) {
        color = blend(
          color,
          (0, 52, 63),
          .42 *
              exp(-max(0.0, sqrt(x * x + (y - .025) * (y - .025)) - .331) * 47),
        );
        if (!opaque) {
          color = blend(color, (
            213,
            255,
            251,
          ), inside(-rect - .005) * (.23 - .31 * y));
        }
      }
      // Opposing highlights and closely spaced grooves form the record.
      if (r < .35 + edge) {
        final theta = atan2(y, x);
        final light = pow((1 + cos(2 * theta + 1.06)) * .5, 5).toDouble();
        final groove = size >= 48
            ? (.5 + .5 * sin(2 * pi * r * 92)) * 0.095
            : 0.0;
        var disc = blend(
          (10, 23, 35),
          (63, 89, 102),
          .12 - y * .2 + .67 * light + groove,
        );
        disc = blend(disc, (2, 18, 27), inside(.337 - r) * .17);
        disc = blend(disc, (
          125,
          184,
          178,
        ), inside((r - .332).abs() - .002) * .55);
        disc = blend(disc, (1, 14, 21), inside((r - .320).abs() - .003) * .9);
        disc = blend(disc, (0, 13, 22), inside(r - .197) * .48);
        disc = blend(disc, (
          110,
          213,
          198,
        ), inside((r - .199).abs() - .0016) * .26);
        final label = blend(
          (37, 207, 189),
          (0, 130, 132),
          .5 + x * .84 + y * 1.86,
        );
        disc = blend(disc, label, inside(r - .154));
        disc = blend(disc, (0, 75, 81), inside((r - .142).abs() - .0015) * .52);
        color = layer ? disc : blend(color, disc, inside(r - .347));
      }
      // Bent quaver with an open hub. The same silhouette is used for the
      // monochrome Android media notification.
      final u = x + .067, v = y - .072;
      final oval =
          sqrt(pow((u - .32 * v) / .104, 2) + pow(v / .084, 2)) * .084 - .084;
      final stem = roundRect(x - .008, y + .033, .032, .116, .013);
      final flag = roundRect(
        x - .075,
        y + .156 + .287 * (x - .075),
        .099,
        .040,
        .016,
      );
      final note = min(oval, min(stem, flag));
      final hole = sqrt(u * u + v * v) - .028;
      final ink = inside(note) * inside(-hole);
      color = blend(color, (
        0,
        36,
        52,
      ), .24 * inside(note - .011) * inside(-hole));
      color = blend(color, (248, 255, 250), ink);
      if (!layer && !opaque && alpha < 1) {
        final finalAlpha = alpha + shadow * (1 - alpha);
        color = blend((0, 20, 29), color, alpha / finalAlpha);
        alpha = finalAlpha;
      }
      image.setPixelRgba(
        px,
        py,
        color.$1.round(),
        color.$2.round(),
        color.$3.round(),
        (255 * alpha).round(),
      );
    }
  }
  return width == size
      ? image
      : img.copyResize(
          image,
          width: size,
          height: size,
          interpolation: img.Interpolation.average,
        );
}

Uint8List windows() {
  final sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256];
  final parts = [
    for (final size in sizes) img.encodePng(draw(size, Surface.legacy)),
  ];
  final header = ByteData(6 + sizes.length * 16)
    ..setUint16(2, 1, Endian.little)
    ..setUint16(4, sizes.length, Endian.little);
  int offset = header.lengthInBytes;
  for (int i = 0; i < sizes.length; i++) {
    final p = 6 + 16 * i;
    header
      ..setUint8(p, sizes[i] % 256)
      ..setUint8(p + 1, sizes[i] % 256)
      ..setUint16(p + 4, 1, Endian.little)
      ..setUint16(p + 6, 32, Endian.little)
      ..setUint32(p + 8, parts[i].length, Endian.little)
      ..setUint32(p + 12, offset, Endian.little);
    offset += parts[i].length;
  }
  final out = BytesBuilder()..add(header.buffer.asUint8List());
  for (final bytes in parts) {
    out.add(bytes);
  }
  return out.takeBytes();
}

List<Job> jobs() {
  final result = <String, Job>{};
  for (final platform in ['ios', 'macos']) {
    final root = '$platform/Runner/Assets.xcassets/AppIcon.appiconset';
    final data = jsonDecode(File('$root/Contents.json').readAsStringSync());
    for (final entry in data['images']) {
      final name = entry['filename'] as String;
      if (!RegExp(r'^[a-zA-Z0-9@_.-]+\.png$').hasMatch(name)) {
        throw FormatException(name);
      }
      final size =
          (double.parse(entry['size'].split('x').first) *
                  int.parse(entry['scale'][0]))
              .round();
      if (size < 16 || size > 1024) throw FormatException('Invalid icon size');
      result[name] = (
        path: '$root/$name',
        size: size,
        kind: platform == 'ios' ? Surface.square : Surface.desktop,
      );
    }
  }
  const android = 'android/app/src/main/res';
  for (final item in {
    'mdpi': 48,
    'hdpi': 72,
    'xhdpi': 96,
    'xxhdpi': 144,
    'xxxhdpi': 192,
  }.entries) {
    result[item.key] = (
      path: '$android/mipmap-${item.key}/ic_launcher.png',
      size: item.value,
      kind: Surface.legacy,
    );
  }
  result['adaptive'] = (
    path: '$android/drawable-nodpi/omni_record.png',
    size: 432,
    kind: Surface.adaptive,
  );
  result['windows'] = (
    path: 'windows/runner/resources/app_icon.ico',
    size: 0,
    kind: Surface.desktop,
  );
  return result.values.toList();
}

void main(List<String> args) {
  final icons = jobs();
  final count = (icons.length + 2) ~/ 3;
  if (args.length == 1 && args.first == '--count') {
    stdout.writeln(count);
    return;
  }
  if (args.length == 2 && args.first == '--preview') {
    final file = File(args.last);
    if (file.existsSync()) throw StateError('Preview must be a new path');
    file.writeAsBytesSync(img.encodePng(draw(256, Surface.desktop)));
    return;
  }
  final index = args.length == 1 ? int.tryParse(args.first) : null;
  if (index == null || index < 0 || index >= count) {
    throw ArgumentError('Choose a batch from 0 to ${count - 1}');
  }
  for (final item in icons.skip(index * 3).take(3)) {
    final file = File(item.path);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      item.size == 0 ? windows() : img.encodePng(draw(item.size, item.kind)),
    );
    stdout.writeln(item.path);
  }
}
