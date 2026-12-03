import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';

/// Своя камера внутри приложения. Системная камера забирает звук (музыка и разговор
/// ставятся на паузу) — эта камера звук не трогает (без микрофона, без захвата аудио).
/// Возвращает путь к фото (длинная сторона 1024 px, как раньше), или null.
Future<String?> takePhoto(BuildContext context) =>
    Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const PhotoCameraPage()));

/// Ответ «открыть обычную (системную) камеру».
const sysCamera = '::system::';

class PhotoCameraPage extends StatefulWidget {
  const PhotoCameraPage({super.key});
  @override
  State<PhotoCameraPage> createState() => _PhotoCameraPageState();
}

class _PhotoCameraPageState extends State<PhotoCameraPage> with WidgetsBindingObserver {
  CameraController? c;
  String error = '';
  bool torch = false, busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  int _tries = 0;

  Future<void> _init() async {
    // камера могла ещё не освободиться после сканера штрих-кода — даём ей мгновение и пробуем снова
    await Future.delayed(Duration(milliseconds: _tries == 0 ? 250 : 600));
    try {
      final cams = await availableCameras();
      if (cams.isEmpty) throw 'no camera';
      final back = cams.firstWhere((x) => x.lensDirection == CameraLensDirection.back, orElse: () => cams.first);
      final ctrl = CameraController(back, ResolutionPreset.veryHigh,
          enableAudio: false, imageFormatGroup: ImageFormatGroup.jpeg);
      await ctrl.initialize();
      ctrl.addListener(() {
        if (ctrl.value.hasError && mounted && c == ctrl && _tries < 4) {
          _tries++;
          c = null;
          ctrl.dispose();
          setState(() {});
          _init();
        }
      });
      try {
        await ctrl.setFlashMode(FlashMode.off);
        await ctrl.setFocusMode(FocusMode.auto);
      } catch (_) {}
      if (!mounted) {
        await ctrl.dispose();
        return;
      }
      setState(() => c = ctrl);
    } catch (e) {
      if (!mounted) return;
      if (_tries < 4) {
        _tries++;
        _init();
        return;
      }
      setState(() => error = '$e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    final ctrl = c;
    if (ctrl == null) return;
    if (s == AppLifecycleState.inactive || s == AppLifecycleState.paused) {
      c = null;
      ctrl.dispose();
      if (mounted) setState(() {});
    } else if (s == AppLifecycleState.resumed) {
      _init();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    c?.dispose();
    super.dispose();
  }

  Future<void> _shoot() async {
    final ctrl = c;
    if (ctrl == null || busy || !ctrl.value.isInitialized) return;
    setState(() => busy = true);
    try {
      final x = await ctrl.takePicture();
      if (torch) {
        try {
          await ctrl.setFlashMode(FlashMode.off);
        } catch (_) {}
      }
      final dir = await getTemporaryDirectory();
      final out = '${dir.path}/cam_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final src = x.path;
      await _shrinkAsync(src, out);
      if (mounted) Navigator.pop(context, out);
    } catch (e) {
      if (mounted) {
        setState(() => busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _toggleTorch() async {
    final ctrl = c;
    if (ctrl == null) return;
    try {
      await ctrl.setFlashMode(torch ? FlashMode.off : FlashMode.torch);
      setState(() => torch = !torch);
    } catch (_) {}
  }

  void _focus(TapUpDetails d, BoxConstraints box) {
    final ctrl = c;
    if (ctrl == null) return;
    final p = Offset(d.localPosition.dx / box.maxWidth, d.localPosition.dy / box.maxHeight);
    try {
      ctrl.setFocusPoint(p);
      ctrl.setExposurePoint(p);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final left = hand == 'left';
    final ctrl = c;
    final shutter = GestureDetector(
      onTap: _shoot,
      child: Container(
        width: 78,
        height: 78,
        decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 5)),
        padding: const EdgeInsets.all(5),
        child: Container(
          decoration: BoxDecoration(shape: BoxShape.circle, color: busy ? Colors.white38 : Colors.white),
          child: busy ? const Padding(padding: EdgeInsets.all(20), child: CircularProgressIndicator(strokeWidth: 3)) : null,
        ),
      ),
    );
    final torchBtn = IconButton.filledTonal(
      iconSize: 28,
      onPressed: _toggleTorch,
      icon: Icon(torch ? Icons.flashlight_on : Icons.flashlight_off),
    );
    final closeBtn = IconButton.filledTonal(
      iconSize: 28,
      onPressed: () => Navigator.pop(context),
      icon: const Icon(Icons.close),
    );
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          Align(
            alignment: hand == 'left' ? Alignment.centerLeft : Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => Navigator.pop(context, sysCamera),
              icon: const Icon(Icons.photo_camera_outlined, color: Colors.white70, size: 18),
              label: Text(t('sys_camera'), style: const TextStyle(color: Colors.white70)),
            ),
          ),
          Expanded(
            child: ctrl == null || !ctrl.value.isInitialized
                ? Center(
                    child: error.isEmpty
                        ? const CircularProgressIndicator()
                        : Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(error, style: const TextStyle(color: Colors.white)),
                          ))
                : Center(
                    child: AspectRatio(
                      aspectRatio: 1 / ctrl.value.aspectRatio,
                      child: LayoutBuilder(
                        builder: (_, box) => GestureDetector(
                          onTapUp: (d) => _focus(d, box),
                          child: CameraPreview(ctrl),
                        ),
                      ),
                    ),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
            child: Row(
              textDirection: left ? TextDirection.rtl : TextDirection.ltr,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [closeBtn, shutter, torchBtn],
            ),
          ),
        ]),
      ),
    );
  }
}

/// Отдельная функция: в фоновый поток уходят только две строки (а не камера целиком).
Future<void> _shrinkAsync(String src, String out) => Isolate.run(() => _shrink(src, out));

/// Уменьшить до длинной стороны 1024 px с учётом поворота (как раньше делала системная камера).
void _shrink(String src, String out) {
  final bytes = File(src).readAsBytesSync();
  var im = img.decodeImage(bytes);
  if (im == null) {
    File(src).copySync(out);
    return;
  }
  im = img.bakeOrientation(im);
  final long = max(im.width, im.height);
  if (long > 1024) {
    im = im.width >= im.height
        ? img.copyResize(im, width: 1024, interpolation: img.Interpolation.average)
        : img.copyResize(im, height: 1024, interpolation: img.Interpolation.average);
  }
  File(out).writeAsBytesSync(img.encodeJpg(im, quality: 80));
  try {
    File(src).deleteSync();
  } catch (_) {}
}
