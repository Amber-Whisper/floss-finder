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
  String brandFilter = 'DMC';
  bool showCamera = true;
  String search = '';

  CameraController? camera;
  bool cameraReady = false;
  bool busy = false;
  bool torchOn = false;

  Uint8List? photoBytes;
  img.Image? photo;
  Offset? tapPoint;
  int radius = 14;

  List<MatchResult> matches = [];
  Color? sampled;
  double gainR = 1, gainG = 1, gainB = 1;
  bool calibrated = false;
  bool waitingForWhiteTap = false;

  final picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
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
      _message('Фонарик недоступен на этом устройстве');
    }
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('saved_floss', jsonEncode(saved.map((e) => e.toJson()).toList()));
  }

  List<Floss> get visibleCatalog => catalog.where((f) {
        final brandOk = brandFilter == 'Обе' || f.brand == brandFilter;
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
      _message('Не удалось прочитать изображение');
      return;
    }
    final oriented = img.bakeOrientation(decoded);
    setState(() {
      photoBytes = bytes;
      photo = oriented;
      tapPoint = point;
      waitingForWhiteTap = false;
    });
    if (point != null) _measure(point);
  }

  void _measure(Offset normalized, {bool calibrate = false}) {
    if (photo == null) return;
    final x = (normalized.dx * photo!.width).round().clamp(0, photo!.width - 1);
    final y = (normalized.dy * photo!.height).round().clamp(0, photo!.height - 1);
    final r = (radius * math.max(photo!.width, photo!.height) / 900).round().clamp(3, 120);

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
    final start = (pixels.length * 0.25).floor();
    final end = math.max(start + 1, (pixels.length * 0.75).ceil());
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
      _message('Белый лист задан! Теперь ткните пальцем в нитку');
      return;
    }

    final corrected = Color.fromARGB(
      255,
      (rr * gainR).round().clamp(0, 255),
      (gg * gainG).round().clamp(0, 255),
      (bb * gainB).round().clamp(0, 255),
    );
    final found = catalog
        .where((f) => brandFilter == 'Обе' || f.brand == brandFilter)
        .map((f) => MatchResult(f, deltaE00(_lab(corrected), _lab(f.color))))
        .toList()
      ..sort((a, b) => a.delta.compareTo(b.delta));

    setState(() {
      sampled = corrected;
      matches = found.take(5).toList();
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

  void _showHelp() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Как точно определить цвет'),
        content: const Text(
          '1. Положите нитку на чистый белый лист бумаги (днём у окна или включите фонарик 🔦 на камере).\n\n'
          '2. Наведите круг на нитку и нажмите «Снять».\n\n'
          '3. Нажмите «Белый лист» и ткните пальцем в пустую белую бумагу рядом с ниткой — это уберёт искажение лампы и тени.\n\n'
          '4. Теперь ткните пальцем в саму нитку — снизу сразу появятся 5 ближайших номеров.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          toolbarHeight: 48,
          title: const Text('Подбор мулине'),
          actions: [
            IconButton(
              icon: const Icon(Icons.help_outline),
              tooltip: 'Инструкция',
              onPressed: _showHelp,
            ),
          ],
        ),
        body: IndexedStack(index: tab, children: [_scanner(), _savedPage(), _catalogPage()]),
        bottomNavigationBar: NavigationBar(
          height: 62,
          selectedIndex: tab,
          onDestinationSelected: (v) => setState(() => tab = v),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.camera_alt_outlined), label: 'Сканер'),
            NavigationDestination(icon: Icon(Icons.bookmark_outline), label: 'Список'),
            NavigationDestination(icon: Icon(Icons.palette_outlined), label: 'Справочник'),
          ],
        ),
      );

  Widget _brandPicker() => SegmentedButton<String>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(value: 'DMC', label: Text('DMC')),
          ButtonSegment(value: 'Anchor', label: Text('Anchor')),
          ButtonSegment(value: 'Обе', label: Text('Обе')),
        ],
        selected: {brandFilter},
        onSelectionChanged: (s) {
          setState(() => brandFilter = s.first);
          if (!showCamera && photo != null && tapPoint != null) _measure(tapPoint!);
        },
      );

  Widget _scanner() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(child: _brandPicker()),
            ],
          ),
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
                '👆 Ткните пальцем в белую бумагу рядом с ниткой',
                textAlign: TextAlign.center,
                style: TextStyle(fontWeight: FontWeight.w600, color: Colors.black87, fontSize: 13),
              ),
            ),
          Expanded(
            flex: 5,
            child: showCamera ? _cameraBox() : _photoBox(),
          ),
          const SizedBox(height: 6),
          _toolsStrip(),
          const SizedBox(height: 6),
          Expanded(
            flex: 5,
            child: _resultsBox(),
          ),
        ],
      ),
    );
  }

  Widget _cameraBox() {
    final ratio = (cameraReady && camera != null && camera!.value.aspectRatio > 0)
        ? 1 / camera!.value.aspectRatio
        : 3 / 4;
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
                  width: 86,
                  height: 86,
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
              bottom: 8,
              left: 8,
              right: 8,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _pickImage,
                    icon: const Icon(Icons.photo_library),
                    label: const Text('Галерея'),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    onPressed: busy ? null : _capture,
                    icon: const Icon(Icons.camera),
                    label: Text(busy ? 'Снимаю…' : 'Снять'),
                  ),
                ],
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
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (photo != null && photoBytes != null)
              LayoutBuilder(
                builder: (context, c) {
                  if (c.maxWidth <= 0 || c.maxHeight <= 0) return const SizedBox.shrink();
                  final imgAspect = photo!.width / photo!.height;
                  final boxAspect = c.maxWidth / c.maxHeight;
                  final double dispW = imgAspect > boxAspect ? c.maxWidth : c.maxHeight * imgAspect;
                  final double dispH = imgAspect > boxAspect ? c.maxWidth / imgAspect : c.maxHeight;

                  return Center(
                    child: SizedBox(
                      width: dispW,
                      height: dispH,
                      child: GestureDetector(
                        onTapDown: (d) {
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
                                left: tapPoint!.dx * dispW - 16,
                                top: tapPoint!.dy * dispH - 16,
                                child: IgnorePointer(
                                  child: Container(
                                    width: 32,
                                    height: 32,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: waitingForWhiteTap ? Colors.amber : Colors.redAccent,
                                        width: 2.5,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            Positioned(
              top: 6,
              left: 6,
              child: Row(
                children: [
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: () => setState(() {
                      showCamera = true;
                      waitingForWhiteTap = false;
                    }),
                    icon: const Icon(Icons.camera_alt, size: 17),
                    label: const Text('Камера', style: TextStyle(fontSize: 12)),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: _pickImage,
                    icon: const Icon(Icons.photo_library, size: 17),
                    label: const Text('Фото', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
            const Positioned(
              bottom: 4,
              left: 8,
              right: 8,
              child: IgnorePointer(
                child: Text(
                  'Ткните пальцем в нитку на фото',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    shadows: [Shadow(blurRadius: 4, color: Colors.black)],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolsStrip() => Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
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
                size: 18,
                color: calibrated ? Colors.green : null,
              ),
              label: Text(
                waitingForWhiteTap
                    ? 'Отмена'
                    : (calibrated ? 'Белый задан' : 'Белый лист'),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          ),
          if (calibrated)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Сбросить белый',
              onPressed: _resetCalibration,
              icon: const Icon(Icons.refresh, size: 20),
            ),
          const SizedBox(width: 6),
          const Text('Зона:', style: TextStyle(fontSize: 12)),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: radius > 4
                ? () {
                    setState(() => radius -= 2);
                    if (!showCamera && photo != null && tapPoint != null) _measure(tapPoint!);
                  }
                : null,
            icon: const Icon(Icons.remove_circle_outline, size: 19),
          ),
          Text('$radius', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
          IconButton(
            visualDensity: VisualDensity.compact,
            onPressed: radius < 36
                ? () {
                    setState(() => radius += 2);
                    if (!showCamera && photo != null && tapPoint != null) _measure(tapPoint!);
                  }
                : null,
            icon: const Icon(Icons.add_circle_outline, size: 19),
          ),
        ],
      );

  Widget _resultsBox() {
    if (catalog.isEmpty) {
      return const Center(
        child: Text('База цветов не загрузилась.', style: TextStyle(color: Colors.red)),
      );
    }
    if (sampled == null) {
      return Center(
        child: Text(
          'Наведите круг на нитку и нажмите «Снять»\nили выберите готовое фото из галереи.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.black54),
        ),
      );
    }
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: sampled,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.black26),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Замер: ${_hex(sampled!)}  ${_rgb(sampled!)}',
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (calibrated)
                const Text('ББ ✓', style: TextStyle(fontSize: 12, color: Colors.green, fontWeight: FontWeight.bold)),
            ],
          ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: ListView.builder(
            itemCount: matches.length,
            itemBuilder: (context, i) {
              final m = matches[i];
              return Card(
                margin: const EdgeInsets.only(bottom: 6),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  child: Row(
                    children: [
                      _swatch(sampled!),
                      const SizedBox(width: 4),
                      _swatch(m.floss.color),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${m.floss.brand} ${m.floss.code}',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                            ),
                            Text(
                              '${m.floss.name} • ${m.percent.toStringAsFixed(0)}%',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _add(m.floss),
                        icon: const Icon(Icons.add_circle_outline),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _swatch(Color c) => Container(
        width: 34,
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
                _brandPicker(),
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
String _rgb(Color c) => 'RGB(${c.red}, ${c.green}, ${c.blue})';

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
  final x = dl / sl, y = dc / sc, z = dH / sh;
  return math.sqrt(math.max(0, x * x + y * y + z * z + rt * y * z));
}
