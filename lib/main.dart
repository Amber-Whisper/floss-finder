import 'dart:convert';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FlossFinderApp());
}

class FlossFinderApp extends StatelessWidget {
  const FlossFinderApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Подбор мулине',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: const Color(0xff7653a6), useMaterial3: true),
        home: const HomePage(),
      );
}

class Floss {
  final String brand, code, name, hex;
  const Floss(this.brand, this.code, this.name, this.hex);
  factory Floss.fromJson(Map<String, dynamic> j) => Floss(
      j['brand'] as String, j['code'] as String, j['name'] as String, j['hex'] as String);
  Map<String, dynamic> toJson() => {'brand': brand, 'code': code, 'name': name, 'hex': hex};
  Color get color => Color(int.parse(hex.substring(1), radix: 16) | 0xff000000);
}

class MatchResult {
  final Floss floss;
  final double delta;
  MatchResult(this.floss, this.delta);
  double get percent => (100 * math.exp(-delta / 22)).clamp(0, 100).toDouble();
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  List<Floss> catalog = [];
  List<Floss> saved = [];
  int tab = 0;
  String catalogBrandFilter = 'Обе';
  bool showCamera = true;
  String search = '';

  CameraController? camera;
  bool cameraReady = false;
  bool busy = false;
  bool torchOn = false;

  Uint8List? photoBytes;
  img.Image? photo;
  Offset? tapPoint;
  int radius = 10;

  List<MatchResult> matches = [];
  Color? sampled;
  double gainR = 1, gainG = 1, gainB = 1;
  bool calibrated = false;
  bool waitingForWhiteTap = false;

  final picker = ImagePicker();
  final TransformationController _transformCtrl = TransformationController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _transformCtrl.dispose();
    camera?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final raw = await rootBundle.loadString('assets/colors.json');
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      catalog = list.map(Floss.fromJson).toList();
    } catch (_) {
      catalog = [];
    }
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('saved_floss') ?? '[]';
    try {
      saved = (jsonDecode(stored) as List)
          .map((e) => Floss.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {}
    if (mounted) setState(() {});
    await _startCamera();
  }

  Future<void> _startCamera() async {
    try {
      final cams = await availableCameras();
      if (cams.isEmpty) return;
      camera = CameraController(
        cams.first,
        ResolutionPreset.high,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      await camera!.initialize();
      if (mounted) setState(() => cameraReady = true);
    } catch (_) {
      if (mounted) setState(() => cameraReady = false);
    }
  }

  Future<void> _toggleTorch() async {
    if (camera == null || !cameraReady) return;
    final next = !torchOn;
    try {
      await camera!.setFlashMode(next ? FlashMode.torch : FlashMode.off);
      if (mounted) setState(() => torchOn = next);
    } catch (_) {
      _message('Фонарик недоступен');
    }
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('saved_floss', jsonEncode(saved.map((e) => e.toJson()).toList()));
  }

  List<Floss> get visibleCatalog => catalog.where((f) {
        final brandOk = catalogBrandFilter == 'Обе' || f.brand == catalogBrandFilter;
        final q = search.trim().toLowerCase();
        return brandOk &&
            (q.isEmpty ||
                f.code.toLowerCase().contains(q) ||
                f.name.toLowerCase().contains(q));
      }).toList();

  Future<void> _capture() async {
    if (camera == null || !cameraReady || busy) return;
    setState(() => busy = true);
    try {
      final file = await camera!.takePicture();
      if (torchOn) {
        try {
          await camera!.setFlashMode(FlashMode.off);
        } catch (_) {}
        torchOn = false;
      }
      final bytes = await file.readAsBytes();
      await _setPhoto(bytes, const Offset(0.5, 0.5));
      if (mounted) setState(() => showCamera = false);
    } catch (e) {
      _message('Не удалось сделать снимок: $e');
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _pickImage() async {
    final f = await picker.pickImage(source: ImageSource.gallery, imageQuality: 100);
    if (f == null) return;
    final bytes = await f.readAsBytes();
    await _setPhoto(bytes, const Offset(0.5, 0.5));
    if (mounted) setState(() => showCamera = false);
  }

  Future<void> _setPhoto(Uint8List bytes, Offset? point) async {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      _message('Не удалось прочитать фото');
      return;
    }
    final oriented = img.bakeOrientation(decoded);
    _transformCtrl.value = Matrix4.identity();
    setState(() {
      photoBytes = bytes;
      photo = oriented;
      tapPoint = point;
      waitingForWhiteTap = false;
    });
    if (point != null) _measure(point);
  }

  int _pixelRadius(img.Image image) =>
      (radius * math.max(image.width, image.height) / 1100).round().clamp(2, 120);

  void _measure(Offset normalized, {bool calibrate = false}) {
    if (photo == null) return;
    final x = (normalized.dx * photo!.width).round().clamp(0, photo!.width - 1);
    final y = (normalized.dy * photo!.height).round().clamp(0, photo!.height - 1);
    final r = _pixelRadius(photo!);

    final pixels = <({int lum, int r, int g, int b})>[];
    final y0 = math.max(0, y - r);
    final y1 = math.min(photo!.height - 1, y + r);
    final x0 = math.max(0, x - r);
    final x1 = math.min(photo!.width - 1, x + r);

    for (var yy = y0; yy <= y1; yy++) {
      for (var xx = x0; xx <= x1; xx++) {
        final dx = xx - x;
        final dy = yy - y;
        if (dx * dx + dy * dy > r * r) continue;
        final p = photo!.getPixel(xx, yy);
        final rr = p.r.toInt();
        final gg = p.g.toInt();
        final bb = p.b.toInt();
        pixels.add((lum: (0.2126 * rr + 0.7152 * gg + 0.0722 * bb).round(), r: rr, g: gg, b: bb));
      }
    }
    if (pixels.isEmpty) return;

    pixels.sort((a, b) => a.lum.compareTo(b.lum));
    // Отбрасываем 35% самых тёмных пикселей (тени между волокнами) и 20% самых светлых (блики)
    final start = (pixels.length * 0.35).floor();
    final end = math.max(start + 1, (pixels.length * 0.80).ceil());
    final middle = pixels.sublist(start, end);

    final rr = middle.map((p) => p.r).reduce((a, b) => a + b) / middle.length;
    final gg = middle.map((p) => p.g).reduce((a, b) => a + b) / middle.length;
    final bb = middle.map((p) => p.b).reduce((a, b) => a + b) / middle.length;

    if (calibrate) {
      setState(() {
        gainR = (245 / math.max(rr, 15)).clamp(0.45, 3.2);
        gainG = (245 / math.max(gg, 15)).clamp(0.45, 3.2);
        gainB = (245 / math.max(bb, 15)).clamp(0.45, 3.2);
        calibrated = true;
        waitingForWhiteTap = false;
      });
      _message('Белый лист задан! Теперь ткните в нитку');
      return;
    }

    final corrected = Color.fromARGB(
      255,
      (rr * gainR).round().clamp(0, 255),
      (gg * gainG).round().clamp(0, 255),
      (bb * gainB).round().clamp(0, 255),
    );
    final found = catalog
        .map((f) => MatchResult(f, deltaE00(_lab(corrected), _lab(f.color))))
        .toList()
      ..sort((a, b) => a.delta.compareTo(b.delta));

    setState(() {
      sampled = corrected;
      matches = found.take(12).toList();
      tapPoint = normalized;
    });
  }

  void _resetCalibration() {
    setState(() {
      gainR = 1;
      gainG = 1;
      gainB = 1;
      calibrated = false;
      waitingForWhiteTap = false;
    });
    if (!showCamera && photo != null && tapPoint != null) {
      _measure(tapPoint!);
    }
  }

  void _add(Floss f) {
    if (!saved.any((s) => s.brand == f.brand && s.code == f.code)) {
      setState(() => saved.add(f));
      _savePrefs();
      _message('Сохранено: ${f.brand} ${f.code}');
    }
  }

  void _remove(Floss f) {
    setState(() => saved.removeWhere((s) => s.brand == f.brand && s.code == f.code));
    _savePrefs();
  }

  void _copySaved() {
    final t = saved.map((f) => '${f.brand} ${f.code} — ${f.name} (${f.hex})').join('\n');
    Clipboard.setData(ClipboardData(text: t));
    _message('Список скопирован');
  }

  void _message(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(s), duration: const Duration(seconds: 2)));
  }

  void _showMoreMatches() {
    if (sampled == null || matches.isEmpty) return;
    String sheetFilter = 'Все';
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final filtered = sheetFilter == 'Все'
              ? matches
              : matches.where((m) => m.floss.brand == sheetFilter).toList();
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.6,
            minChildSize: 0.35,
            maxChildSize: 0.85,
            builder: (ctx, scrollCtrl) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Column(
                children: [
                  Row(
                    children: [
                      _swatch(sampled!),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Замер ${_hex(sampled!)}',
                          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                        ),
                      ),
                      SegmentedButton<String>(
                        showSelectedIcon: false,
                        style: const ButtonStyle(visualDensity: VisualDensity.compact),
                        segments: const [
                          ButtonSegment(value: 'Все', label: Text('Все')),
                          ButtonSegment(value: 'DMC', label: Text('DMC')),
                          ButtonSegment(value: 'Anchor', label: Text('Anchor')),
                        ],
                        selected: {sheetFilter},
                        onSelectionChanged: (s) => setSheetState(() => sheetFilter = s.first),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView.builder(
                      controller: scrollCtrl,
                      itemCount: filtered.length,
                      itemBuilder: (c, i) {
                        final m = filtered[i];
                        return Card(
                          margin: const EdgeInsets.only(bottom: 6),
                          child: ListTile(
                            dense: true,
                            leading: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [_swatch(sampled!), const SizedBox(width: 4), _swatch(m.floss.color)],
                            ),
                            title: Text(
                              '${m.floss.brand} ${m.floss.code}',
                              style: const TextStyle(fontWeight: FontWeight.bold),
                            ),
                            subtitle: Text('${m.floss.name} • ${m.percent.toStringAsFixed(0)}%'),
                            trailing: IconButton(
                              icon: const Icon(Icons.add_circle_outline),
                              onPressed: () {
                                _add(m.floss);
                                Navigator.pop(ctx);
                              },
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showHelp() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Как точно определить цвет'),
        content: const Text(
          '1. Положите нитку на белый лист бумаги (днём у окна или с фонариком 🔦).\n\n'
          '2. Сделайте снимок или выберите фото. Фотографию можно ПРИБЛИЖАТЬ двумя пальцами.\n\n'
          '3. Нажмите «Белый» и ткните в пустую белую бумагу рядом с ниткой.\n\n'
          '4. Уменьшите прицел (Зона −/+), чтобы не цеплять тень, и ткните ровно в нитку.\n\n'
          '5. Главный цвет сразу появится сверху, остальные — по кнопке «Ещё».',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: IndexedStack(index: tab, children: [_scanner(), _savedPage(), _catalogPage()]),
        ),
        bottomNavigationBar: NavigationBar(
          height: 58,
          selectedIndex: tab,
          onDestinationSelected: (v) => setState(() => tab = v),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.camera_alt_outlined), label: 'Сканер'),
            NavigationDestination(icon: Icon(Icons.bookmark_outline), label: 'Список'),
            NavigationDestination(icon: Icon(Icons.palette_outlined), label: 'Справочник'),
          ],
        ),
      );

  Widget _scanner() => Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
        child: Column(
          children: [
            _topResultBar(),
            const SizedBox(height: 6),
            if (waitingForWhiteTap)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.amber.shade100,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '👆 Приблизьте и ткните в пустую белую бумагу',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontWeight: FontWeight.w600, color: Colors.black87, fontSize: 13),
                ),
              ),
            Expanded(child: showCamera ? _cameraBox() : _photoBox()),
            const SizedBox(height: 6),
            _toolsStrip(),
          ],
        ),
      );

  Widget _topResultBar() {
    if (catalog.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.red.shade50,
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Text('База цветов не загрузилась.', style: TextStyle(color: Colors.red)),
      );
    }
    if (sampled == null || matches.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: const Row(
          children: [
            Icon(Icons.colorize, size: 20),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Наведите на нитку и нажмите «Снять» (или выберите фото)',
                style: TextStyle(fontSize: 13),
              ),
            ),
          ],
        ),
      );
    }

    final best = matches.first;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: Row(
        children: [
          _swatch(sampled!),
          const SizedBox(width: 4),
          _swatch(best.floss.color),
          const SizedBox(width: 10),
          Expanded(
            child: InkWell(
              onTap: _showMoreMatches,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Text(
                        '${best.floss.brand} ${best.floss.code}',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${best.percent.toStringAsFixed(0)}%',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      if (calibrated) ...[
                        const SizedBox(width: 6),
                        const Text('ББ✓',
                            style: TextStyle(
                                fontSize: 11, color: Colors.green, fontWeight: FontWeight.bold)),
                      ],
                    ],
                  ),
                  Text(
                    '${best.floss.name} • ${_hex(sampled!)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Сохранить',
            onPressed: () => _add(best.floss),
            icon: const Icon(Icons.add_circle_outline),
          ),
          FilledButton.tonal(
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: _showMoreMatches,
            child: const Text('Ещё', style: TextStyle(fontSize: 12.5)),
          ),
        ],
      ),
    );
  }

  Widget _cameraBox() {
    final ratio = (cameraReady && camera != null && camera!.value.aspectRatio > 0)
        ? 1 / camera!.value.aspectRatio
        : 3 / 4;
    final ringSize = (radius * 4.5).clamp(24.0, 150.0);
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: double.infinity,
        color: Colors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (cameraReady && camera != null)
              Center(child: AspectRatio(aspectRatio: ratio, child: CameraPreview(camera!)))
            else
              const Center(
                child: Text('Камера недоступна', style: TextStyle(color: Colors.white70)),
              ),
            IgnorePointer(
              child: Center(
                child: Container(
                  width: ringSize,
                  height: ringSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton.filledTonal(
                onPressed: _toggleTorch,
                icon: Icon(torchOn ? Icons.flashlight_on : Icons.flashlight_off),
                tooltip: 'Фонарик',
              ),
            ),
            Positioned(
              bottom: 10,
              left: 0,
              right: 0,
              child: Center(
                child: FilledButton.icon(
                  onPressed: busy ? null : _capture,
                  icon: const Icon(Icons.camera),
                  label: Text(busy ? 'Снимаю…' : 'Снять и измерить'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _photoBox() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: double.infinity,
        color: Colors.black87,
        child: photo == null || photoBytes == null
            ? const Center(
                child: Text('Выберите фото или сделайте снимок',
                    style: TextStyle(color: Colors.white70)),
              )
            : LayoutBuilder(
                builder: (context, c) {
                  if (c.maxWidth <= 0 || c.maxHeight <= 0) return const SizedBox.shrink();
                  final imgAspect = photo!.width / photo!.height;
                  final boxAspect = c.maxWidth / c.maxHeight;
                  final double dispW = imgAspect > boxAspect ? c.maxWidth : c.maxHeight * imgAspect;
                  final double dispH = imgAspect > boxAspect ? c.maxWidth / imgAspect : c.maxHeight;
                  final double dispR =
                      (_pixelRadius(photo!) * (dispW / photo!.width)).clamp(4.0, 120.0);

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      InteractiveViewer(
                        transformationController: _transformCtrl,
                        minScale: 1.0,
                        maxScale: 8.0,
                        boundaryMargin: const EdgeInsets.all(80),
                        child: Center(
                          child: SizedBox(
                            width: dispW,
                            height: dispH,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapUp: (d) {
                                final p = Offset(
                                  (d.localPosition.dx / dispW).clamp(0.0, 1.0),
                                  (d.localPosition.dy / dispH).clamp(0.0, 1.0),
                                );
                                _measure(p, calibrate: waitingForWhiteTap);
                              },
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Image.memory(photoBytes!, fit: BoxFit.fill),
                                  if (tapPoint != null)
                                    Positioned(
                                      left: tapPoint!.dx * dispW - dispR,
                                      top: tapPoint!.dy * dispH - dispR,
                                      child: IgnorePointer(
                                        child: Container(
                                          width: dispR * 2,
                                          height: dispR * 2,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: waitingForWhiteTap
                                                  ? Colors.amber
                                                  : Colors.redAccent,
                                              width: 1.4,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const Positioned(
                        bottom: 4,
                        left: 8,
                        right: 8,
                        child: IgnorePointer(
                          child: Text(
                            'Двумя пальцами — зум • Нажатие — замер',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                              shadows: [Shadow(blurRadius: 4, color: Colors.black)],
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
      ),
    );
  }

  Widget _toolsStrip() => Row(
        children: [
          IconButton.filledTonal(
            visualDensity: VisualDensity.compact,
            tooltip: showCamera ? 'Вернуться к фото' : 'Камера',
            onPressed: () {
              if (!showCamera) {
                setState(() {
                  showCamera = true;
                  waitingForWhiteTap = false;
                });
              } else if (photo != null) {
                setState(() => showCamera = false);
              }
            },
            icon: Icon(showCamera ? Icons.image_outlined : Icons.camera_alt_outlined, size: 20),
          ),
          IconButton.filledTonal(
            visualDensity: VisualDensity.compact,
            tooltip: 'Выбрать фото',
            onPressed: _pickImage,
            icon: const Icon(Icons.photo_library_outlined, size: 20),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                backgroundColor: waitingForWhiteTap ? Colors.amber.shade100 : null,
              ),
              onPressed: photo == null
                  ? null
                  : () => setState(() {
                        showCamera = false;
                        waitingForWhiteTap = !waitingForWhiteTap;
                      }),
              icon: Icon(
                calibrated ? Icons.check_circle_outline : Icons.balance,
                size: 16,
                color: calibrated ? Colors.green : null,
              ),
              label: Text(
                waitingForWhiteTap ? 'Отмена' : (calibrated ? 'Белый ✓' : 'Белый'),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
          if (calibrated)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Сбросить белый',
              onPressed: _resetCalibration,
              icon: const Icon(Icons.close, size: 18),
            ),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: radius > 2
                ? () {
                    setState(() => radius = math.max(2, radius - 2));
                    if (!showCamera && photo != null && tapPoint != null) _measure(tapPoint!);
                  }
                : null,
            icon: const Icon(Icons.remove_circle_outline, size: 19),
          ),
          Text('$radius', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: radius < 40
                ? () {
                    setState(() => radius = math.min(40, radius + 2));
                    if (!showCamera && photo != null && tapPoint != null) _measure(tapPoint!);
                  }
                : null,
            icon: const Icon(Icons.add_circle_outline, size: 19),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Инструкция',
            onPressed: _showHelp,
            icon: const Icon(Icons.help_outline, size: 20),
          ),
        ],
      );

  Widget _swatch(Color c) => Container(
        width: 32,
        height: 30,
        decoration: BoxDecoration(
          color: c,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Colors.black12),
        ),
      );

  Widget _savedPage() => Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Text('Сохранено: ${saved.length}', style: Theme.of(context).textTheme.titleMedium),
                const Spacer(),
                FilledButton.tonalIcon(
                  onPressed: saved.isEmpty ? null : _copySaved,
                  icon: const Icon(Icons.copy),
                  label: const Text('Копировать'),
                ),
              ],
            ),
          ),
          Expanded(
            child: saved.isEmpty
                ? const Center(child: Text('Список пока пуст'))
                : ListView.builder(
                    itemCount: saved.length,
                    itemBuilder: (c, i) {
                      final f = saved[i];
                      return ListTile(
                        leading: _swatch(f.color),
                        title: Text('${f.brand} ${f.code}'),
                        subtitle: Text(f.name),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _remove(f),
                        ),
                      );
                    },
                  ),
          ),
        ],
      );

  Widget _catalogPage() => Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                SegmentedButton<String>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: 'DMC', label: Text('DMC')),
                    ButtonSegment(value: 'Anchor', label: Text('Anchor')),
                    ButtonSegment(value: 'Обе', label: Text('Обе')),
                  ],
                  selected: {catalogBrandFilter},
                  onSelectionChanged: (s) => setState(() => catalogBrandFilter = s.first),
                ),
                const SizedBox(height: 8),
                TextField(
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Номер или название',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (v) => setState(() => search = v),
                ),
              ],
            ),
          ),
          Expanded(
            child: visibleCatalog.isEmpty
                ? const Center(child: Text('Ничего не найдено'))
                : ListView.builder(
                    itemCount: visibleCatalog.length,
                    itemBuilder: (c, i) {
                      final f = visibleCatalog[i];
                      return ListTile(
                        dense: true,
                        leading: _swatch(f.color),
                        title: Text('${f.brand} ${f.code}'),
                        subtitle: Text('${f.name} · ${f.hex}'),
                        trailing: IconButton(
                          icon: const Icon(Icons.add),
                          onPressed: () => _add(f),
                        ),
                      );
                    },
                  ),
          ),
        ],
      );
}

String _hex(Color c) =>
    '#${c.red.toRadixString(16).padLeft(2, '0')}${c.green.toRadixString(16).padLeft(2, '0')}${c.blue.toRadixString(16).padLeft(2, '0')}'
        .toUpperCase();

class Lab {
  final double l, a, b;
  const Lab(this.l, this.a, this.b);
}

Lab _lab(Color c) {
  double lin(int v) {
    final x = v / 255;
    return x <= 0.04045 ? x / 12.92 : math.pow((x + 0.055) / 1.055, 2.4).toDouble();
  }

  final r = lin(c.red), g = lin(c.green), b = lin(c.blue);
  final x = (r * 0.4124564 + g * 0.3575761 + b * 0.1804375) / 0.95047;
  final y = (r * 0.2126729 + g * 0.7151522 + b * 0.0721750);
  final z = (r * 0.0193339 + g * 0.1191920 + b * 0.9503041) / 1.08883;
  double f(double t) => t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : (7.787 * t + 16 / 116);
  final fx = f(x), fy = f(y), fz = f(z);
  return Lab(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz));
}

double deltaE00(Lab p, Lab q) {
  const pi = math.pi;
  const kL = 1.7; // Вес яркости для текстурных ниток (снижает влияние тени)
  final c1 = math.sqrt(p.a * p.a + p.b * p.b),
      c2 = math.sqrt(q.a * q.a + q.b * q.b),
      cm = (c1 + c2) / 2;
  final g = 0.5 * (1 - math.sqrt(math.pow(cm, 7) / (math.pow(cm, 7) + math.pow(25, 7))));
  final a1 = (1 + g) * p.a,
      a2 = (1 + g) * q.a,
      cp1 = math.sqrt(a1 * a1 + p.b * p.b),
      cp2 = math.sqrt(a2 * a2 + q.b * q.b);
  double hue(double a, double b) {
    if (a == 0 && b == 0) return 0;
    final h = math.atan2(b, a) * 180 / pi;
    return h < 0 ? h + 360 : h;
  }

  final h1 = hue(a1, p.b), h2 = hue(a2, q.b), dl = q.l - p.l, dc = cp2 - cp1;
  double dh;
  if (cp1 * cp2 == 0) {
    dh = 0;
  } else if ((h2 - h1).abs() <= 180) {
    dh = h2 - h1;
  } else if (h2 - h1 > 180) {
    dh = h2 - h1 - 360;
  } else {
    dh = h2 - h1 + 360;
  }
  final dH = 2 * math.sqrt(cp1 * cp2) * math.sin(dh * pi / 360),
      lm = (p.l + q.l) / 2,
      cm2 = (cp1 + cp2) / 2;
  double hm;
  if (cp1 * cp2 == 0) {
    hm = h1 + h2;
  } else if ((h1 - h2).abs() <= 180) {
    hm = (h1 + h2) / 2;
  } else if (h1 + h2 < 360) {
    hm = (h1 + h2 + 360) / 2;
  } else {
    hm = (h1 + h2 - 360) / 2;
  }
  final t = 1 -
      0.17 * math.cos((hm - 30) * pi / 180) +
      0.24 * math.cos(2 * hm * pi / 180) +
      0.32 * math.cos((3 * hm + 6) * pi / 180) -
      0.20 * math.cos((4 * hm - 63) * pi / 180);
  final sl = 1 + 0.015 * math.pow(lm - 50, 2) / math.sqrt(20 + math.pow(lm - 50, 2)),
      sc = 1 + 0.045 * cm2,
      sh = 1 + 0.015 * cm2 * t;
  final rt = -2 *
      math.sqrt(math.pow(cm2, 7) / (math.pow(cm2, 7) + math.pow(25, 7))) *
      math.sin(60 * math.exp(-math.pow((hm - 275) / 25, 2)) * pi / 180);
  final x = dl / (kL * sl), y = dc / sc, z = dH / sh;
  return math.sqrt(math.max(0, x * x + y * y + z * z + rt * y * z));
}
