import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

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
  String brandFilter = 'Обе';
  String mode = 'Камера';
  String search = '';
  CameraController? camera;
  bool cameraReady = false, busy = false;
  Uint8List? photoBytes;
  img.Image? photo;
  Offset? tapPoint;
  int radius = 12;
  List<MatchResult> matches = [];
  Color? sampled;
  double gainR = 1, gainG = 1, gainB = 1;
  bool calibrated = false;
  String status = 'Баланс белого не откалиброван';
  final picker = ImagePicker();

  @override
  void initState() { super.initState(); WidgetsBinding.instance.addObserver(this); _load(); }
  @override
  void dispose() { WidgetsBinding.instance.removeObserver(this); camera?.dispose(); super.dispose(); }

  Future<void> _load() async {
    try {
      final raw = await rootBundle.loadString('assets/colors.json');
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      catalog = list.map(Floss.fromJson).toList();
    } catch (_) { catalog = []; }
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString('saved_floss') ?? '[]';
    try { saved = (jsonDecode(stored) as List).map((e) => Floss.fromJson(Map<String,dynamic>.from(e))).toList(); } catch (_) {}
    if (mounted) setState(() {});
    await _startCamera();
  }

  Future<void> _startCamera() async {
    try {
      final cams = await availableCameras();
      if (cams.isEmpty) return;
      camera = CameraController(cams.first, ResolutionPreset.high, enableAudio: false, imageFormatGroup: ImageFormatGroup.jpeg);
      await camera!.initialize();
      if (mounted) setState(() => cameraReady = true);
    } catch (_) { if (mounted) setState(() => cameraReady = false); }
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('saved_floss', jsonEncode(saved.map((e) => e.toJson()).toList()));
  }

  List<Floss> get visibleCatalog => catalog.where((f) {
    final brandOk = brandFilter == 'Обе' || f.brand == brandFilter;
    final q = search.trim().toLowerCase();
    return brandOk && (q.isEmpty || f.code.toLowerCase().contains(q) || f.name.toLowerCase().contains(q));
  }).toList();

  Future<void> _capture() async {
    if (camera == null || !cameraReady || busy) return;
    setState(() => busy = true);
    try {
      final file = await camera!.takePicture();
      final bytes = await file.readAsBytes();
      await _setPhoto(bytes, Offset(.5, .5));
      setState(() => mode = 'Фото');
    } catch (e) { _message('Не удалось сделать снимок: $e'); }
    if (mounted) setState(() => busy = false);
  }

  Future<void> _pickImage() async {
    final f = await picker.pickImage(source: ImageSource.gallery, imageQuality: 100);
    if (f == null) return;
    await _setPhoto(await f.readAsBytes(), null);
    if (mounted) setState(() => mode = 'Фото');
  }

  Future<void> _setPhoto(Uint8List bytes, Offset? point) async {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) { _message('Не удалось прочитать изображение'); return; }
    setState(() { photoBytes = bytes; photo = decoded; tapPoint = point; });
    if (point != null) _measure(point);
  }

  void _measure(Offset normalized, {bool calibrate = false}) {
    if (photo == null) return;
    final x = (normalized.dx * photo!.width).round().clamp(0, photo!.width - 1).toInt();
    final y = (normalized.dy * photo!.height).round().clamp(0, photo!.height - 1).toInt();
    final r = (radius * math.max(photo!.width, photo!.height) / 900).round().clamp(2, 100).toInt();
    final pixels = <({int lum, int r, int g, int b})>[];
    for (var yy = math.max(0, y-r).toInt(); yy <= math.min(photo!.height-1, y+r).toInt(); yy++) {
      for (var xx = math.max(0, x-r).toInt(); xx <= math.min(photo!.width-1, x+r).toInt(); xx++) {
        final dx=xx-x, dy=yy-y; if (dx*dx+dy*dy > r*r) continue;
        final p=photo!.getPixel(xx,yy); final rr=p.r.toInt(), gg=p.g.toInt(), bb=p.b.toInt();
        pixels.add((lum:(.2126*rr+.7152*gg+.0722*bb).round(),r:rr,g:gg,b:bb));
      }
    }
    if (pixels.isEmpty) return;
    pixels.sort((a,b)=>a.lum.compareTo(b.lum));
    final start=(pixels.length*.25).floor(), end=(pixels.length*.75).ceil();
    final middle=pixels.sublist(start, math.max(start+1,end).toInt());
    final rr=middle.map((p)=>p.r).reduce((a,b)=>a+b)/middle.length;
    final gg=middle.map((p)=>p.g).reduce((a,b)=>a+b)/middle.length;
    final bb=middle.map((p)=>p.b).reduce((a,b)=>a+b)/middle.length;
    if (calibrate) {
      setState(() {
        gainR=(255/rr).clamp(.5,2.0); gainG=(255/gg).clamp(.5,2.0); gainB=(255/bb).clamp(.5,2.0);
        calibrated=true; status='Баланс белого откалиброван';
      });
      _message('Баланс белого сохранён');
      return;
    }
    final corrected=Color.fromARGB(255,(rr*gainR).round().clamp(0,255),(gg*gainG).round().clamp(0,255),(bb*gainB).round().clamp(0,255));
    final found=catalog.where((f)=>brandFilter=='Обе'||f.brand==brandFilter).map((f)=>MatchResult(f, deltaE00(_lab(corrected), _lab(f.color)))).toList()
      ..sort((a,b)=>a.delta.compareTo(b.delta));
    setState(() { sampled=corrected; matches=found.take(5).toList(); tapPoint=normalized; });
  }

  void _resetCalibration() => setState(() { gainR=1; gainG=1; gainB=1; calibrated=false; status='Баланс белого не откалиброван'; });
  void _add(Floss f) { if (!saved.any((s)=>s.brand==f.brand&&s.code==f.code)) { setState(()=>saved.add(f)); _savePrefs(); } }
  void _remove(Floss f) { setState(()=>saved.removeWhere((s)=>s.brand==f.brand&&s.code==f.code)); _savePrefs(); }
  void _copySaved() { final t=saved.map((f)=>'${f.brand} ${f.code} — ${f.name} (${f.hex})').join('\n'); Clipboard.setData(ClipboardData(text:t)); _message('Список скопирован'); }
  void _message(String s) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(s))); }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Подбор мулине'), centerTitle: true),
    body: IndexedStack(index:tab, children:[_scanner(),_savedPage(),_catalogPage()]),
    bottomNavigationBar: NavigationBar(selectedIndex:tab,onDestinationSelected:(v)=>setState(()=>tab=v),destinations:const [
      NavigationDestination(icon:Icon(Icons.camera_alt_outlined),label:'Сканер'),
      NavigationDestination(icon:Icon(Icons.bookmark_outline),label:'Список'),
      NavigationDestination(icon:Icon(Icons.palette_outlined),label:'Справочник'),
    ]),
  );

  Widget _brandPicker() => SegmentedButton<String>(segments: const [
    ButtonSegment(value:'DMC',label:Text('DMC')),ButtonSegment(value:'Anchor',label:Text('Anchor')),ButtonSegment(value:'Обе',label:Text('Обе'))],
    selected:{brandFilter}, onSelectionChanged:(s){setState(()=>brandFilter=s.first); if(photo!=null&&tapPoint!=null)_measure(tapPoint!);});

  Widget _scanner() => ListView(padding:const EdgeInsets.all(14),children:[
    _brandPicker(), const SizedBox(height:12),
    SegmentedButton<String>(segments:const [ButtonSegment(value:'Камера',label:Text('Камера'),icon:Icon(Icons.camera_alt)),ButtonSegment(value:'Фото',label:Text('Фото'),icon:Icon(Icons.image))],selected:{mode},onSelectionChanged:(s)=>setState(()=>mode=s.first)),
    const SizedBox(height:12),
    if(mode=='Камера') _cameraView() else _photoView(),
    Row(children:[const Text('Размер зоны'),Expanded(child:Slider(value:radius.toDouble(),min:4,max:36,divisions:16,label:'$radius',onChanged:(v)=>setState(()=>radius=v.round()))) ,Text('$radius')]),
    Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:photo==null?null:()=>_measure(tapPoint??const Offset(.5,.5),calibrate:true),icon:const Icon(Icons.balance),label:const Text('Калибровать по белому')),TextButton(onPressed:_resetCalibration,child:const Text('Сбросить'))]),
    Text(status,style:Theme.of(context).textTheme.bodySmall),
    if(sampled!=null) _results(),
    if(catalog.length!=898) Padding(padding:const EdgeInsets.only(top:8),child:Text('Каталог загружен: ${catalog.length} оттенков. Для полного каталога требуется успешная генерация assets/colors.json.',style:const TextStyle(color:Colors.red))),
  ]);

  Widget _cameraView() => Column(children:[
    ClipRRect(borderRadius:BorderRadius.circular(16),child:AspectRatio(aspectRatio:3/4,child:Stack(fit:StackFit.expand,children:[
      if(cameraReady&&camera!=null) CameraPreview(camera!) else const ColoredBox(color:Colors.black12,child:Center(child:Text('Камера недоступна'))),
      IgnorePointer(child:Center(child:Container(width:100,height:100,decoration:BoxDecoration(shape:BoxShape.circle,border:Border.all(color:Colors.white,width:2),color:Colors.transparent)))),
      const Positioned(bottom:12,left:0,right:0,child:Text('Поместите нитку в круг и сделайте снимок',textAlign:TextAlign.center,style:TextStyle(color:Colors.white,shadows:[Shadow(blurRadius:4,color:Colors.black)]))),
    ]))),
    const SizedBox(height:10),FilledButton.icon(onPressed:busy?null:_capture,icon:const Icon(Icons.camera),label:Text(busy?'Обработка…':'Снять и измерить центр')),
  ]);

  Widget _photoView() => Column(children:[
    if(photo!=null) GestureDetector(onTapDown:(d){ /* coordinates resolved in layout below */ },child:LayoutBuilder(builder:(context,c){return GestureDetector(onTapDown:(d){final w=c.maxWidth,h=w*photo!.height/photo!.width; final p=Offset((d.localPosition.dx/w).clamp(0,1),(d.localPosition.dy/h).clamp(0,1));_measure(p);},child:Stack(children:[Image.memory(photoBytes!,width:double.infinity,fit:BoxFit.contain),if(tapPoint!=null) Positioned(left:tapPoint!.dx*c.maxWidth-20,top:tapPoint!.dy*(c.maxWidth*photo!.height/photo!.width)-20,child:Container(width:40,height:40,decoration:BoxDecoration(shape:BoxShape.circle,border:Border.all(color:Colors.red,width:2))))]));})),
    if(photo==null) Container(height:180,alignment:Alignment.center,decoration:BoxDecoration(color:Theme.of(context).colorScheme.surfaceContainerHighest,borderRadius:BorderRadius.circular(16)),child:const Text('Сделайте снимок или выберите фото')),
    const SizedBox(height:8),Wrap(spacing:8,children:[FilledButton.icon(onPressed:_pickImage,icon:const Icon(Icons.photo_library),label:const Text('Выбрать фото')),OutlinedButton.icon(onPressed:_capture,icon:const Icon(Icons.camera_alt),label:const Text('Снять'))]),
    const Text('Нажмите пальцем на участок нитки для замера',style:TextStyle(fontSize:12)),
  ]);

  Widget _results() => Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
    const Divider(height:24),Text('Измеренный цвет',style:Theme.of(context).textTheme.titleMedium),
    Row(children:[Container(width:48,height:48,decoration:BoxDecoration(color:sampled,borderRadius:BorderRadius.circular(8),border:Border.all(color:Colors.black12))),const SizedBox(width:12),Text('${_hex(sampled!)}  ${_rgb(sampled!)}')]),
    const SizedBox(height:10),Text('Ближайшие совпадения',style:Theme.of(context).textTheme.titleMedium),
    ...matches.map((m)=>Card(child:Padding(padding:const EdgeInsets.all(10),child:Row(children:[Column(children:[_swatch(sampled!),const Text('Замер',style:TextStyle(fontSize:10))]),const SizedBox(width:8),Column(children:[_swatch(m.floss.color),const Text('Каталог',style:TextStyle(fontSize:10))]),const SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${m.floss.brand} ${m.floss.code}',style:const TextStyle(fontWeight:FontWeight.bold)),Text(m.floss.name,maxLines:2,overflow:TextOverflow.ellipsis),Text('Совпадение ${m.percent.toStringAsFixed(1)}% · ΔE00 ${m.delta.toStringAsFixed(2)}',style:Theme.of(context).textTheme.bodySmall)])),IconButton(onPressed:()=>_add(m.floss),icon:const Icon(Icons.add_circle_outline))])))),
  ]);

  Widget _swatch(Color c)=>Container(width:44,height:34,decoration:BoxDecoration(color:c,borderRadius:BorderRadius.circular(6),border:Border.all(color:Colors.black12)));
  Widget _savedPage()=>Column(children:[Padding(padding:const EdgeInsets.all(12),child:Row(children:[Text('Сохранено: ${saved.length}',style:Theme.of(context).textTheme.titleMedium),const Spacer(),FilledButton.tonalIcon(onPressed:saved.isEmpty?null:_copySaved,icon:const Icon(Icons.copy),label:const Text('Копировать'))])),Expanded(child:saved.isEmpty?const Center(child:Text('Список пока пуст')):ListView.builder(itemCount:saved.length,itemBuilder:(c,i){final f=saved[i];return ListTile(leading:_swatch(f.color),title:Text('${f.brand} ${f.code}'),subtitle:Text(f.name),trailing:IconButton(icon:const Icon(Icons.delete_outline),onPressed:()=>_remove(f)));}))]);
  Widget _catalogPage()=>Column(children:[Padding(padding:const EdgeInsets.all(12),child:Column(children:[_brandPicker(),const SizedBox(height:8),TextField(decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'Номер или название',border:OutlineInputBorder()),onChanged:(v)=>setState(()=>search=v))])),Expanded(child:visibleCatalog.isEmpty?const Center(child:Text('Нет оттенков. Проверьте генерацию каталога.')):ListView.builder(itemCount:visibleCatalog.length,itemBuilder:(c,i){final f=visibleCatalog[i];return ListTile(dense:true,leading:_swatch(f.color),title:Text('${f.brand} ${f.code}'),subtitle:Text('${f.name} · ${f.hex}'),trailing:IconButton(icon:const Icon(Icons.add),onPressed:()=>_add(f)));}))]);
}

String _hex(Color c)=>'#${c.red.toRadixString(16).padLeft(2,'0')}${c.green.toRadixString(16).padLeft(2,'0')}${c.blue.toRadixString(16).padLeft(2,'0')}'.toUpperCase();
String _rgb(Color c)=>'RGB(${c.red}, ${c.green}, ${c.blue})';

class Lab { final double l,a,b; const Lab(this.l,this.a,this.b); }
Lab _lab(Color c){
  double lin(int v){final x=v/255;return x<=.04045?x/12.92:math.pow((x+.055)/1.055,2.4).toDouble();}
  final r=lin(c.red),g=lin(c.green),b=lin(c.blue);
  final x=(r*.4124564+g*.3575761+b*.1804375)/.95047;
  final y=(r*.2126729+g*.7151522+b*.0721750);
  final z=(r*.0193339+g*.1191920+b*.9503041)/1.08883;
  double f(double t)=>t>.008856?math.pow(t,1/3).toDouble():(7.787*t+16/116);
  final fx=f(x),fy=f(y),fz=f(z);return Lab(116*fy-16,500*(fx-fy),200*(fy-fz));
}

double deltaE00(Lab p,Lab q){
  const pi=math.pi; final c1=math.sqrt(p.a*p.a+p.b*p.b),c2=math.sqrt(q.a*q.a+q.b*q.b),cm=(c1+c2)/2;
  final g=.5*(1-math.sqrt(math.pow(cm,7)/(math.pow(cm,7)+math.pow(25,7))));
  final a1=(1+g)*p.a,a2=(1+g)*q.a,cp1=math.sqrt(a1*a1+p.b*p.b),cp2=math.sqrt(a2*a2+q.b*q.b);
  double hue(double a,double b){if(a==0&&b==0)return 0;final h=math.atan2(b,a)*180/pi;return h<0?h+360:h;}
  final h1=hue(a1,p.b),h2=hue(a2,q.b),dl=q.l-p.l,dc=cp2-cp1;
  double dh;if(cp1*cp2==0)dh=0;else if((h2-h1).abs()<=180)dh=h2-h1;else if(h2-h1>180)dh=h2-h1-360;else dh=h2-h1+360;
  final dH=2*math.sqrt(cp1*cp2)*math.sin(dh*pi/360),lm=(p.l+q.l)/2,cm2=(cp1+cp2)/2;
  double hm;if(cp1*cp2==0)hm=h1+h2;else if((h1-h2).abs()<=180)hm=(h1+h2)/2;else if(h1+h2<360)hm=(h1+h2+360)/2;else hm=(h1+h2-360)/2;
  final t=1-.17*math.cos((hm-30)*pi/180)+.24*math.cos(2*hm*pi/180)+.32*math.cos((3*hm+6)*pi/180)-.20*math.cos((4*hm-63)*pi/180);
  final sl=1+.015*math.pow(lm-50,2)/math.sqrt(20+math.pow(lm-50,2)),sc=1+.045*cm2,sh=1+.015*cm2*t;
  final rt=-2*math.sqrt(math.pow(cm2,7)/(math.pow(cm2,7)+math.pow(25,7)))*math.sin(60*math.exp(-math.pow((hm-275)/25,2))*pi/180);
  final x=dl/sl,y=dc/sc,z=dH/sh;return math.sqrt(math.max(0,x*x+y*y+z*z+rt*y*z));
}
