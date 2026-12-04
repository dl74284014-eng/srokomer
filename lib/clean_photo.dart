import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:google_mlkit_subject_segmentation/google_mlkit_subject_segmentation.dart';
import 'package:image/image.dart' as img;

/// «Как сканер»: находит товар на фото (ML Kit, на телефоне), убирает фон (белый),
/// кадрирует по товару и ставит его по центру. Результат — квадрат 1024×1024.
/// Если товар не найден или что-то пошло не так — null (остаётся обычное фото).
Future<List<int>?> cleanProductPhoto(String src) async {
  SubjectSegmenter? seg;
  try {
    seg = SubjectSegmenter(
      options: SubjectSegmenterOptions(
        enableForegroundBitmap: false,
        enableForegroundConfidenceMask: true,
        enableMultipleSubjects: SubjectResultOptions(enableConfidenceMask: false, enableSubjectBitmap: false),
      ),
    );
    final r = await seg.processImage(InputImage.fromFilePath(src)).timeout(const Duration(seconds: 15));
    final dynamic raw = r.foregroundConfidenceMask;
    if (raw is! List || raw.isEmpty) return null;
    final mask = Float32List(raw.length);
    for (var i = 0; i < raw.length; i++) {
      mask[i] = (raw[i] as num).toDouble();
    }
    final bytes = await File(src).readAsBytes();
    return await _composeAsync(bytes, mask);
  } catch (_) {
    return null;
  } finally {
    try {
      await seg?.close();
    } catch (_) {}
  }
}

Future<List<int>?> _composeAsync(Uint8List b, Float32List m) => Isolate.run(() => _compose(b, m));

List<int>? _compose(Uint8List bytes, Float32List mask) {
  var im = img.decodeJpg(bytes) ?? img.decodeImage(bytes);
  if (im == null) return null;
  im = img.bakeOrientation(im);
  final w = im.width, h = im.height;
  if (mask.length != w * h) return null;
  // сырые байты RGB — в разы быстрее, чем по пикселю через getPixel
  final src = im.getBytes(order: img.ChannelOrder.rgb);
  if (src.length < w * h * 3) return null;

  var x0 = w, y0 = h, x1 = -1, y1 = -1, cnt = 0;
  for (var y = 0; y < h; y++) {
    final row = y * w;
    for (var x = 0; x < w; x++) {
      if (mask[row + x] > 0.5) {
        cnt++;
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
    }
  }
  // товар не найден, или «товар» — почти всё фото: оставляем как есть
  if (cnt < w * h * 0.03 || cnt > w * h * 0.97) return null;

  final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
  final pad = (max(bw, bh) * 0.07).round();
  final side = max(bw, bh) + 2 * pad;
  final out = Uint8List(side * side * 3)..fillRange(0, side * side * 3, 255);
  final ox = (side - bw) ~/ 2 - x0, oy = (side - bh) ~/ 2 - y0;
  for (var y = y0; y <= y1; y++) {
    final row = y * w;
    final orow = (y + oy) * side;
    for (var x = x0; x <= x1; x++) {
      // мягкий край: уверенность 0.25…0.65 → плавный переход в белый
      final m = mask[row + x];
      if (m <= 0.25) continue;
      final si = (row + x) * 3, di = (orow + x + ox) * 3;
      if (m >= 0.65) {
        out[di] = src[si];
        out[di + 1] = src[si + 1];
        out[di + 2] = src[si + 2];
      } else {
        final a = (m - 0.25) / 0.4, b = 255 * (1 - a);
        out[di] = (src[si] * a + b).round();
        out[di + 1] = (src[si + 1] * a + b).round();
        out[di + 2] = (src[si + 2] * a + b).round();
      }
    }
  }
  var res = img.Image.fromBytes(width: side, height: side, bytes: out.buffer, numChannels: 3);
  // ровно 1024 px — как все фото приложения (по этому размеру приложение узнаёт свои фото)
  if (side != 1024) res = img.copyResize(res, width: 1024, height: 1024, interpolation: img.Interpolation.linear);
  return img.encodeJpg(res, quality: 85);
}
