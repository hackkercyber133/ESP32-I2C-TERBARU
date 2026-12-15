import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;
import 'theme_controller.dart';
import 'history_service.dart';
import 'schedule_service.dart';
import 'notification_service.dart';
import 'backup_service.dart';
import 'history_page.dart';
import 'schedule_page.dart';
import 'widget_bridge.dart';

// ---- Basic Auth untuk endpoint HTTP ESP32 yang mengubah state ----
// Harus SAMA PERSIS dengan HTTP_AUTH_USER / HTTP_AUTH_PASS di firmware.ino.
// Kalau kamu ganti password di firmware, ganti juga di sini.
const String _esp32AuthUser = "admin01";
// TIDAK ADA password tetap di sini lagi — tiap device kasih password
// unik sendiri lewat BLE (yang sudah terenkripsi+bonding), disimpan per
// cooler di Cooler.httpAuthPass. Lihat esp32AuthHeaders(cooler) di bawah.
Map<String, String> esp32AuthHeaders(Cooler? cooler) {
  final pass = cooler?.httpAuthPass ?? "";
  final creds = base64Encode(utf8.encode("$_esp32AuthUser:$pass"));
  return {"Authorization": "Basic $creds"};
}

// =======================================================================
// ===== MODEL: satu "Cooler" yang sudah dipasangkan (paired) dengan HP =====
// Supaya banyak HP & banyak cooler tidak tumbukan, setiap cooler dikenali
// lewat deviceId unik (dari chip ESP32-nya sendiri), bukan lewat topic
// global. HP hanya bisa kontrol cooler yang sudah eksplisit ditambahkan.
// =======================================================================
class Cooler {
  String id; // deviceId unik dari firmware, mis. "A1B2C3"
  String nickname; // nama custom dari user, mis. "Cooler Kamar"
  String mode; // "WiFi" (HTTP lokal) atau "Bluetooth" (BLE)
  String? bleRemoteId; // MAC BLE, hanya diisi kalau mode == Bluetooth
  String? lastIp; // IP terakhir yang diketahui di jaringan lokal, hanya kalau mode == WiFi
  String? httpAuthPass; // password HTTP unik per-device, diterima lewat BLE terenkripsi

  Cooler({required this.id, required this.nickname, required this.mode, this.bleRemoteId, this.lastIp, this.httpAuthPass});

  Map<String, dynamic> toJson() =>
      {"id": id, "nickname": nickname, "mode": mode, "bleRemoteId": bleRemoteId, "lastIp": lastIp, "httpAuthPass": httpAuthPass};

  factory Cooler.fromJson(Map<String, dynamic> j) => Cooler(
        id: j["id"],
        nickname: j["nickname"],
        mode: j["mode"],
        bleRemoteId: j["bleRemoteId"],
        lastIp: j["lastIp"],
        httpAuthPass: j["httpAuthPass"],
      );
}

const String kAppVersion = "1.3.0";

const List<(String id, String label, IconData icon)> _customPatterns = [
  ("solid", "Solid", Icons.circle_rounded),
  ("chaseRight", "Jalan Kanan", Icons.arrow_forward_rounded),
  ("chaseLeft", "Jalan Kiri", Icons.arrow_back_rounded),
  ("pingpong", "Ping-Pong", Icons.swap_horiz_rounded),
  ("pulse", "Berdenyut", Icons.favorite_rounded),
  ("breathe", "Bernapas", Icons.air_rounded),
  ("rainbow", "Rainbow", Icons.gradient_rounded),
  ("rainbowRight", "Rainbow Kanan", Icons.arrow_circle_right_rounded),
  ("rainbowLeft", "Rainbow Kiri", Icons.arrow_circle_left_rounded),
  ("spinCW", "Memutar CW", Icons.rotate_right_rounded),
  ("spinCCW", "Memutar CCW", Icons.rotate_left_rounded),
  ("theaterChase", "Theater Chase", Icons.view_column_rounded),
  ("cometRight", "Comet Kanan", Icons.east_rounded),
  ("cometLeft", "Comet Kiri", Icons.west_rounded),
  ("sparkle", "Sparkle", Icons.auto_awesome_rounded),
  ("twinkle", "Twinkle", Icons.star_border_rounded),
  ("wipeRight", "Color Wipe Kanan", Icons.line_weight_rounded),
  ("wipeLeft", "Color Wipe Kiri", Icons.line_weight_rounded),
  ("centerOut", "Center Out", Icons.expand_rounded),
  ("edgeIn", "Edge In", Icons.compress_rounded),
];

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ThemeController.load();
  await NotificationService.init();
  runApp(MyApp());
}

class MyApp extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    // Dengarkan perubahan mode tema (terang/gelap) supaya seluruh app
    // langsung rebuild begitu user toggle di drawer.
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.mode,
      builder: (context, mode, _) {
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'VP COOLER',
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          themeMode: mode,
          home: SplashScreen(),
        );
      },
    );
  }
}

// =======================================================================
// ===== SPLASH SCREEN — ANIMASI 3D (tanpa video) ========================
// Urutan: grid + cincin energi -> logo VP 3D muncul berputar dengan
// perspektif -> kilau cahaya menyapu logo -> logo bergoyang halus (3D)
// + pantulan lantai -> logo naik, "VP COOLER" muncul (blur -> tajam)
// -> garis bawah + tagline -> zoom & fade ke aplikasi.
class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  bool _didNavigate = false;

  static const Color _bg = Color(0xFF05070C);
  static const Color _cyan = Color(0xFF29B6FF);

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 6000));
    _c.addStatusListener((s) {
      if (s == AnimationStatus.completed) _goToApp();
    });
    _c.forward();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Muat gambar logo lebih awal supaya animasi tidak patah-patah.
    precacheImage(const AssetImage('assets/splash/vp_logo.png'), context);
  }

  void _goToApp() {
    if (!mounted || _didNavigate) return;
    _didNavigate = true;
    Navigator.of(context).pushReplacement(
      PageRouteBuilder(
        transitionDuration: const Duration(milliseconds: 520),
        pageBuilder: (_, animation, __) => ControllerPage(),
        transitionsBuilder: (_, animation, __, child) {
          final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
          return FadeTransition(
            opacity: curved,
            child: ScaleTransition(scale: Tween<double>(begin: 0.985, end: 1.0).animate(curved), child: child),
          );
        },
      ),
    );
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  // Ambil progres 0..1 dari rentang waktu [a, b] pada timeline 0..1.
  double _seg(double t, double a, double b, [Curve curve = Curves.linear]) {
    return curve.transform(((t - a) / (b - a)).clamp(0.0, 1.0));
  }

  Widget _logoImage(double width) {
    return Image.asset(
      'assets/splash/vp_logo.png',
      width: width,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.high,
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final h = size.height;
    final w = size.width;
    final logoW = min(w * 0.84, 380.0);

    return Scaffold(
      backgroundColor: _bg,
      body: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final t = _c.value;
          final gridT = _seg(t, 0.0, 0.12, Curves.easeOut);
          final ringT = _seg(t, 0.05, 0.38, Curves.easeOutCubic);
          final enterT = _seg(t, 0.08, 0.40, Curves.easeOutCubic);
          final sweepT = _seg(t, 0.38, 0.62, Curves.easeInOut);
          final liftT = _seg(t, 0.60, 0.76, Curves.easeInOutCubic);
          final textT = _seg(t, 0.68, 0.84, Curves.easeOutCubic);
          final lineT = _seg(t, 0.76, 0.88, Curves.easeOutCubic);
          final tagT = _seg(t, 0.82, 0.92, Curves.easeOut);
          final outT = _seg(t, 0.93, 1.0, Curves.easeInCubic);

          // Goyangan 3D halus setelah logo selesai masuk (mengecil saat naik)
          final swayEnv = _seg(t, 0.40, 0.50) * (1 - 0.6 * liftT);
          final swayY = 0.20 * sin(t * 2 * pi * 2.2) * swayEnv;
          final swayX = 0.07 * cos(t * 2 * pi * 1.8) * swayEnv;

          // Masuk: berputar dari samping + miring dari atas, dengan perspektif
          final rotY = (1 - enterT) * -1.15 + swayY;
          final rotX = (1 - enterT) * 0.55 + swayX;
          final scale = (0.55 + 0.45 * enterT) * (1.0 - 0.26 * liftT);
          final blur = 14.0 * (1 - enterT);
          final logoDy = -h * 0.095 * liftT;

          final pulse = 0.65 + 0.35 * sin(t * 2 * pi * 2.6);

          Widget logo = _logoImage(logoW);

          // Kilau cahaya menyapu logo
          if (sweepT > 0 && sweepT < 1) {
            final s = -0.2 + 1.4 * sweepT;
            final a = (s - 0.14).clamp(0.0, 1.0);
            final b = s.clamp(0.0, 1.0);
            final c = (s + 0.14).clamp(0.0, 1.0);
            logo = ShaderMask(
              blendMode: BlendMode.srcATop,
              shaderCallback: (rect) => LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: const [Color(0x00FFFFFF), Color(0xCCFFFFFF), Color(0x00FFFFFF)],
                stops: [a, b, c],
              ).createShader(rect),
              child: logo,
            );
          }
          if (blur > 0.2) {
            logo = ImageFiltered(
              imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
              child: logo,
            );
          }

          // Pantulan lantai (flip vertikal, memudar ke bawah)
          Widget reflection = ClipRect(
            child: Align(
              alignment: Alignment.topCenter,
              heightFactor: 0.42,
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (rect) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x55FFFFFF), Color(0x00FFFFFF)],
                ).createShader(rect),
                child: Transform.flip(flipY: true, child: _logoImage(logoW)),
              ),
            ),
          );

          Widget title = ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (rect) => const LinearGradient(
              colors: [Colors.white, Color(0xFFBFE9FF), _cyan],
            ).createShader(rect),
            child: const Text(
              'VP COOLER',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 30,
                fontWeight: FontWeight.w800,
                letterSpacing: 9,
              ),
            ),
          );
          final blurSigma = 10.0 * (1 - textT);
          if (blurSigma > 0.1) {
            title = ImageFiltered(
              imageFilter: ui.ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: title,
            );
          }

          return Opacity(
            opacity: (1 - outT).clamp(0.0, 1.0),
            child: Transform.scale(
              scale: 1.0 + 0.5 * outT,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Grid latar + vignette
                  Opacity(opacity: gridT, child: CustomPaint(painter: _SplashGridPainter(bg: _bg))),
                  // Cincin energi yang melebar dari tengah
                  CustomPaint(painter: _SplashRingPainter(progress: ringT, color: _cyan)),
                  // Cahaya biru di belakang logo
                  Align(
                    alignment: Alignment.center,
                    child: Transform.translate(
                      offset: Offset(0, logoDy),
                      child: Opacity(
                        opacity: (enterT * pulse).clamp(0.0, 1.0),
                        child: Container(
                          width: logoW * 1.5,
                          height: logoW * 1.1,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: RadialGradient(
                              colors: [Color(0x5529B6FF), Color(0x00000000)],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // Logo VP 3D + pantulan
                  Align(
                    alignment: Alignment.center,
                    child: Transform.translate(
                      offset: Offset(0, logoDy),
                      child: Opacity(
                        opacity: enterT,
                        child: Transform(
                          alignment: Alignment.center,
                          transform: Matrix4.identity()
                            ..setEntry(3, 2, 0.0013)
                            ..rotateX(rotX)
                            ..rotateY(rotY)
                            ..scale(scale),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [logo, reflection],
                          ),
                        ),
                      ),
                    ),
                  ),
                  // Nama app + garis + tagline
                  Align(
                    alignment: const Alignment(0, 0.30),
                    child: Opacity(
                      opacity: textT,
                      child: Transform.translate(
                        offset: Offset(0, 14 * (1 - textT)),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            title,
                            const SizedBox(height: 12),
                            Container(
                              width: 150 * lineT,
                              height: 2,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(2),
                                gradient: const LinearGradient(
                                  colors: [Color(0x0029B6FF), _cyan, Color(0xFF7C4DFF), Color(0x007C4DFF)],
                                ),
                              ),
                            ),
                            const SizedBox(height: 14),
                            Opacity(
                              opacity: tagT,
                              child: const Text(
                                'Kontrol cooler, lebih cerdas.',
                                style: TextStyle(color: Color(0x99FFFFFF), fontSize: 12.5, letterSpacing: 0.8),
                              ),
                            ),
                          ],
                        ),
                      ),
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
}

class _SplashRingPainter extends CustomPainter {
  final double progress;
  final Color color;
  _SplashRingPainter({required this.progress, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0 || progress >= 1) return;
    final center = size.center(Offset.zero);
    final maxR = size.longestSide * 0.55;
    for (int i = 0; i < 2; i++) {
      final p = (progress - i * 0.18).clamp(0.0, 1.0);
      if (p <= 0 || p >= 1) continue;
      canvas.drawCircle(
        center,
        maxR * p,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..color = color.withOpacity((1 - p) * 0.55),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SplashRingPainter old) => old.progress != progress;
}

class _SplashGridPainter extends CustomPainter {
  final Color bg;
  _SplashGridPainter({required this.bg});

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = const Color(0x0DFFFFFF)
      ..strokeWidth = 1;
    const step = 26.0;
    for (double x = 0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), line);
    }
    for (double y = 0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line);
    }
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: Alignment.center,
          radius: 0.7,
          colors: const [Color(0x2229B6FF), Color(0x00000000)],
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: Alignment.center,
          radius: 0.95,
          colors: [const Color(0x00000000), bg],
          stops: const [0.45, 1.0],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(covariant _SplashGridPainter old) => false;
}

class _ColorWheel extends StatefulWidget {
  final Color color;
  final double size;
  final ValueChanged<Color> onChanged;
  final ValueChanged<Color> onChangeEnd;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;
  const _ColorWheel({
    required this.color,
    required this.size,
    required this.onChanged,
    required this.onChangeEnd,
    this.onDragStart,
    this.onDragEnd,
  });

  @override
  State<_ColorWheel> createState() => _ColorWheelState();
}

class _ColorWheelState extends State<_ColorWheel> {
  void _handlePan(Offset localPos) {
    final radius = widget.size / 2;
    final dx = localPos.dx - radius;
    final dy = localPos.dy - radius;
    final dist = sqrt(dx * dx + dy * dy);
    final clampedDist = dist > radius ? radius : dist;
    double angle = atan2(dy, dx) * 180 / pi;
    if (angle < 0) angle += 360;
    final sat = radius == 0 ? 0.0 : (clampedDist / radius).clamp(0.0, 1.0);
    widget.onChanged(HSVColor.fromAHSV(1.0, angle, sat, 1.0).toColor());
  }

  @override
  Widget build(BuildContext context) {
    final hsv = HSVColor.fromColor(widget.color);
    final radius = widget.size / 2;
    final angleRad = hsv.hue * pi / 180.0;
    final dist = hsv.saturation * radius;
    final thumbOffset = Offset(radius + dist * cos(angleRad) - 10, radius + dist * sin(angleRad) - 10);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        widget.onDragStart?.call();
        _handlePan(e.localPosition);
      },
      onPointerMove: (e) => _handlePan(e.localPosition),
      onPointerUp: (_) {
        widget.onChangeEnd(widget.color);
        widget.onDragEnd?.call();
      },
      onPointerCancel: (_) => widget.onDragEnd?.call(),
      child: SizedBox(
        width: widget.size, height: widget.size,
        child: Stack(children: [
          CustomPaint(size: Size(widget.size, widget.size), painter: _ColorWheelPainter()),
          Positioned(
            left: thumbOffset.dx, top: thumbOffset.dy,
            child: IgnorePointer(
              child: Container(
                width: 20, height: 20,
                decoration: BoxDecoration(
                  color: widget.color,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2.5),
                  boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 4)],
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _ColorWheelPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final hueShader = SweepGradient(
      colors: List.generate(37, (i) => HSVColor.fromAHSV(1, i * 10.0, 1, 1).toColor()),
    ).createShader(rect);
    canvas.drawCircle(center, radius, Paint()..shader = hueShader);
    final satShader = RadialGradient(
      colors: [Colors.white, Colors.white.withOpacity(0)],
    ).createShader(rect);
    canvas.drawCircle(center, radius, Paint()..shader = satShader);
  }

  @override
  bool shouldRepaint(covariant _ColorWheelPainter oldDelegate) => false;
}

class ControllerPage extends StatefulWidget {
  @override
  _ControllerPageState createState() => _ControllerPageState();
}

class _ControllerPageState extends State<ControllerPage> {
  // ===== DAFTAR COOLER YANG SUDAH DIPASANGKAN (persist ke HP) =====
  // Ini kuncinya supaya tidak tumbukan: app hanya mau ngirim perintah ke
  // cooler yang eksplisit ada di daftar ini (dikenali dari deviceId unik).
  List<Cooler> pairedCoolers = [];
  Cooler? activeCooler;

  // Getter kompatibilitas dengan kode lama yang masih pakai "connectionMode"
  String get connectionMode => activeCooler?.mode ?? "WiFi";

  // ===== TEMA WARNA (custom) =====
  Color accentColor = Colors.cyanAccent;
  final List<Color> colorPalette = [
    Colors.cyanAccent,
    Colors.purpleAccent,
    Colors.greenAccent,
    Colors.orangeAccent,
    Colors.pinkAccent,
    Colors.blueAccent,
    Colors.amberAccent,
    Colors.tealAccent,
    Colors.redAccent,
    Colors.lightGreenAccent,
  ];

  // ===== WIFI LOKAL (kontrol langsung ke ESP32 di jaringan yang sama, TANPA broker/internet) =====
  String? _wifiIp; // IP ESP32 aktif, ditemukan otomatis lewat beacon UDP dari firmware
  RawDatagramSocket? _udpDiscoverySocket;
  Timer? _wifiPollTimer;
  static const int kUdpBeaconPort = 47269;

  // Status setup WiFi terakhir (ditampilkan persist di drawer, bukan cuma toast
  // yang cepat hilang) - diisi saat pindah mode Bluetooth atau saat polling
  // status WiFi mendeteksi perubahan.
  String? _wifiSetupStatusText;
  bool _wifiSetupStatusIsError = false;
  String? _wifiSetupDeviceId; // ID Perangkat yang berhasil terhubung, ditampilkan di drawer
  bool _wifiSetupSawOnline = false; // true kalau device SUDAH PERNAH kekonfirmasi online sejak setup WiFi terakhir - dipakai supaya 1 poll yang gagal sesaat tidak dianggap "gagal total" dan memicu revert balik ke Bluetooth secara keliru.

  // ===== BLUETOOTH =====
  BluetoothDevice? bleDevice;
  BluetoothCharacteristic? _controlChar; // cache karakteristik supaya tidak discoverServices() tiap kirim perintah

  // Buffer buat nyambung ulang JSON status yang dikirim firmware dalam
  // beberapa potongan notify BLE (lihat komentar publishStatusBLE() di
  // firmware) - notify GATT gak auto-reassembly kalau lebih panjang dari
  // MTU, jadi kita yang nyambung manual pakai header 2 byte per paket.
  StreamSubscription<List<int>>? _bleNotifySubscription;
  Timer? _bleChunkResetTimer;
  String? _pendingLedMode;
  DateTime? _pendingLedModeUntil;
  bool _ledOffIntent = false;
  DateTime? _lastLedReassertAt;
  List<int> _bleChunkBuffer = [];
  int _bleChunkExpectedTotal = 0;
  int _bleChunkReceivedCount = 0;
  bool isScanning = false;
  List<ScanResult> scanResults = [];
  bool bleConnected = false;

  // ===== DATA VOLTASE =====
  // Hardware (board decoy PD3.1/QC3.0) mendukung 4 level tegangan
  // tetap secara fisik: 5V / 9V / 12V / 15V. Tidak ada mode kontinu.
  double setVolt = 5.0; // voltase yang sedang aktif/terkirim
  double chargerWatt = 0.0; // watt maksimum charger, dari field "chargerWatt" firmware
  int fanSpeed = 100; // persentase PWM fan (0-100), dari field "fanSpeed" firmware
  int fanRpm = 0; // RPM aktual fan, dari field "fanRpm" firmware (hasil baca tachometer)
  String ledMode = "off"; // id dari ledModeList (100 mode, lihat definisi di bawah)
  String lastLedEffect = "rainbowrun_rainbow"; // efek terakhir dipilih, dipakai saat tombol ON
  int ledSpeed = 50;
  int ledBrightness = 31;
  Color customColor = Colors.white;
  String customPattern = "solid";
  bool _colorWheelDragging = false;
  final Map<String, DateTime> _sliderHoldUntil = {};

  void _holdSlider(String key, Duration d) {
    _sliderHoldUntil[key] = DateTime.now().add(d);
  }

  bool _isSliderHeld(String key) {
    final t = _sliderHoldUntil[key];
    return t != null && DateTime.now().isBefore(t);
  }
  String uptime = "00:00:00";
  String status = "🔴 Offline";
  bool ch224aReady = false;
  bool powerGood = false;
  String pdStatus = "CH224A_NOT_READY";

  // ===== JADWAL OTOMATIS & DETEKSI OFFLINE =====
  List<ScheduleRule> _schedules = [];
  Timer? _scheduleTimer;
  Timer? _offlineCheckTimer;
  DateTime? _lastOnlineAt;
  bool _offlineNotified = false;
  final int offlineThresholdMinutes = 5;

  @override
  void initState() {
    super.initState();
    _initApp();
  }

  @override
  void dispose() {
    _scheduleTimer?.cancel();
    _offlineCheckTimer?.cancel();
    _wifiPollTimer?.cancel();
    _udpDiscoverySocket?.close();
    _bleNotifySubscription?.cancel();
    _bleChunkResetTimer?.cancel();
    super.dispose();
  }

  Future<void> _initApp() async {
    // Minta izin Bluetooth & Lokasi dulu (wajib di Android 12+), kalau tidak
    // diminta di sini, scan BLE akan gagal diam-diam.
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      Permission.notification,
    ].request();

    await _loadPairedCoolers();
    await _loadAccentColor();
    _schedules = await ScheduleService.loadAll();
    // Setiap kali jadwal disimpan (tambah/edit/hapus/toggle/import) di mana
    // pun di app, otomatis dorong salinan terbaru ke ESP32 supaya dia yang
    // eksekusi mandiri - lihat ScheduleService.saveAll().
    ScheduleService.onSaved = _syncSchedulesToDevice;

    // Jadwal sekarang dieksekusi MANDIRI oleh ESP32 (tersimpan di NVS-nya),
    // jadi timer ini bukan lagi yang menjalankan perubahan voltase - cuma
    // dipakai sebagai pengingat notifikasi lokal saat app kebetulan sedang
    // dibuka. Cek status offline tetap tiap 1 menit.
    _scheduleTimer = Timer.periodic(const Duration(seconds: 30), (_) => _checkSchedules());
    _offlineCheckTimer = Timer.periodic(const Duration(minutes: 1), (_) => _checkOfflineNotification());

    if (activeCooler != null) {
      _connectActiveCooler();
    }
  }

  // ===== JADWAL OTOMATIS: eksekusi sebenarnya sudah dilakukan MANDIRI oleh =====
  // ===== ESP32 (lihat checkSchedulesAutonomous() di firmware). Fungsi ini  =====
  // ===== cuma pengingat notifikasi lokal kalau app kebetulan sedang dibuka =====
  // ===== saat jadwal itu tiba - TIDAK mengirim perintah voltase lagi, biar =====
  // ===== tidak ada 2 sumber yang sama-sama mengeksekusi.                  =====
  void _checkSchedules() {
    if (activeCooler == null || _schedules.isEmpty) return;
    final now = DateTime.now();
    final todayKey = "${now.year}-${now.month}-${now.day}";
    bool changed = false;
    for (final r in _schedules) {
      if (!r.enabled || r.coolerId != activeCooler!.id) continue;
      if (!r.days.contains(now.weekday)) continue;
      if (r.hour != now.hour || r.minute != now.minute) continue;
      if (r.lastFiredDateKey == todayKey) continue; // sudah jalan hari ini
      r.lastFiredDateKey = todayKey;
      changed = true;
      NotificationService.show(
        id: r.id.hashCode,
        title: "Jadwal Otomatis",
        body: "${activeCooler!.nickname}: voltase otomatis diubah ke ${r.voltage.toStringAsFixed(0)}V",
      );
    }
    if (changed) ScheduleService.saveAll(_schedules);
  }

  // ===== Dorong seluruh jadwal cooler AKTIF ke ESP32 supaya tersimpan di =====
  // ===== NVS-nya dan dieksekusi mandiri, lepas dari status koneksi app. =====
  Future<void> _syncSchedulesToDevice(List<ScheduleRule> all) async {
    if (activeCooler == null) return;
    final forThisCooler = all.where((r) => r.coolerId == activeCooler!.id).toList();
    final payload = {
      "schedules": forThisCooler
          .map((r) => {
                "id": r.id,
                "hour": r.hour,
                "minute": r.minute,
                "voltage": r.voltage,
                "days": r.days,
                "enabled": r.enabled,
              })
          .toList(),
    };
    if (connectionMode == "WiFi") {
      if (_wifiIp == null) return;
      try {
        final headers = {...esp32AuthHeaders(activeCooler), "Content-Type": "application/json"};
        await http
            .post(Uri.http(_wifiIp!, "/schedules"), headers: headers, body: jsonEncode(payload))
            .timeout(const Duration(seconds: 5));
      } catch (_) {
        // Device sedang tidak terjangkau - tidak apa, akan disinkronkan lagi
        // saat konek berikutnya (dipanggil ulang dari connectLocalWifi/connectBLE).
      }
    } else {
      if (!bleConnected) return;
      await _writeControlBLE(payload);
    }
  }

  // ===== Kirim jam HP saat ini ke ESP32 (mode Bluetooth) =====
  // Mode Bluetooth tidak ada akses internet sama sekali di ESP32-nya, jadi dia
  // tidak bisa tahu jam sekarang sendirian seperti mode WiFi (yang pakai NTP).
  // Wajib dipanggil tiap kali BLE baru konek supaya jadwal otomatis tetap akurat.
  Future<void> _pushTimeToDevice() async {
    final epochSeconds = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    await _writeControlBLE({"setTime": epochSeconds});
  }

  // ===== NOTIFIKASI COOLER OFFLINE =====
  void _checkOfflineNotification() {
    if (activeCooler == null) return;
    final online = status == "🟢 Online";
    if (online) {
      _lastOnlineAt = DateTime.now();
      _offlineNotified = false;
      return;
    }
    _lastOnlineAt ??= DateTime.now();
    final offlineFor = DateTime.now().difference(_lastOnlineAt!);
    if (!_offlineNotified && offlineFor.inMinutes >= offlineThresholdMinutes) {
      _offlineNotified = true;
      NotificationService.show(
        id: 9001,
        title: "Cooler Offline",
        body: "${activeCooler!.nickname} tidak terhubung selama lebih dari $offlineThresholdMinutes menit.",
      );
    }
  }

  // ===== PENYIMPANAN DAFTAR COOLER (persist antar sesi app) =====
  Future<void> _loadPairedCoolers() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('paired_coolers');
    final lastActiveId = prefs.getString('active_cooler_id');
    if (raw != null) {
      List<dynamic> list = jsonDecode(raw);
      setState(() {
        pairedCoolers = list.map((e) => Cooler.fromJson(e)).toList();
        if (pairedCoolers.isNotEmpty) {
          activeCooler = pairedCoolers.firstWhere(
            (c) => c.id == lastActiveId,
            orElse: () => pairedCoolers.first,
          );
        }
      });
    }
  }

  Future<void> _savePairedCoolers() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        'paired_coolers', jsonEncode(pairedCoolers.map((c) => c.toJson()).toList()));
    if (activeCooler != null) {
      await prefs.setString('active_cooler_id', activeCooler!.id);
    }
  }

  // ===== PENYIMPANAN WARNA TEMA (persist antar sesi app) =====
  // Sebelumnya accentColor cuma diubah lewat setState() tanpa pernah
  // ditulis ke SharedPreferences, jadi selalu balik ke cyanAccent default
  // tiap app dibuka ulang - sama kelasnya dengan bug voltase/fan speed
  // yang gak persist di ESP32.
  Future<void> _loadAccentColor() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt('accent_color_value');
    if (saved != null) {
      setState(() => accentColor = Color(saved));
    }
  }

  Future<void> _saveAccentColor(Color color) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('accent_color_value', color.value);
  }

  // ===== SAMBUNGKAN KE COOLER YANG SEDANG AKTIF =====
  void _connectActiveCooler() {
    if (activeCooler == null) return;
    if (activeCooler!.mode == "WiFi") {
      connectLocalWifi();
    } else {
      _connectBleById(activeCooler!.bleRemoteId);
    }
  }

  // Coba connect BLE beberapa kali (bukan sekali doang) - waktu boot ESP32
  // abis restart (WiFi->BLE atau sebaliknya) itu variatif tergantung
  // deteksi CH224A dll, jadi satu percobaan dengan delay tetap kadang
  // kejadian ESP32-nya belum selesai mulai advertising. Retry beberapa
  // kali dengan jeda mengatasi race condition ini.
  Future<void> _connectBleById(String? remoteId, {int maxAttempts = 5}) async {
    if (remoteId == null) return;
    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        final device = BluetoothDevice.fromId(remoteId);
        await connectBLE(device);
        if (bleConnected) return;
      } catch (e) {}
      if (attempt < maxAttempts) {
        await Future.delayed(const Duration(seconds: 2));
      }
    }
    if (!bleConnected) {
      _showSnack("⚠️ Gagal konek ulang ke ${activeCooler?.nickname} setelah $maxAttempts percobaan, coba scan ulang");
    }
  }

  // ===== SWITCH COOLER AKTIF (dipanggil dari drawer) =====
  void switchActiveCooler(Cooler cooler) {
    // Putuskan koneksi cooler sebelumnya dulu supaya tidak nyangkut
    if (activeCooler?.mode == "Bluetooth" && bleDevice != null) {
      bleDevice!.disconnect();
    }
    if (activeCooler?.mode == "WiFi") {
      _stopLocalWifi();
    }
    setState(() {
      activeCooler = cooler;
      status = "🔴 Offline";
      bleConnected = false;
      _controlChar = null;
    });
    _lastOnlineAt = null;
    _offlineNotified = false;
    _savePairedCoolers();
    _connectActiveCooler();
  }

  void removeCooler(Cooler cooler) {
    setState(() {
      pairedCoolers.removeWhere((c) => c.id == cooler.id);
      if (activeCooler?.id == cooler.id) {
        activeCooler = pairedCoolers.isNotEmpty ? pairedCoolers.first : null;
        status = "🔴 Offline";
      }
    });
    _savePairedCoolers();
    if (activeCooler != null) _connectActiveCooler();
  }

  void addCooler(Cooler cooler) {
    setState(() {
      pairedCoolers.removeWhere((c) => c.id == cooler.id); // hindari duplikat
      pairedCoolers.add(cooler);
      activeCooler = cooler;
      status = "🔴 Offline";
    });
    _savePairedCoolers();
    _connectActiveCooler();
  }

  // ===== WIFI LOKAL (tanpa broker/internet, langsung HTTP+UDP ke ESP32 di 1 jaringan) =====
  bool _wifiSchedulesSyncedThisSession = false;

  void connectLocalWifi() async {
    if (activeCooler == null) {
      _showSnack("⚠️ Pilih atau tambah cooler dulu");
      return;
    }
    // Coba IP terakhir yang diketahui dulu (kalau ada) sambil menunggu beacon baru masuk.
    _wifiIp = activeCooler!.lastIp;
    _consecutiveWifiPollFailures = 0;
    _wifiSchedulesSyncedThisSession = false;
    await _startUdpDiscovery();
    _wifiPollTimer?.cancel();
    _wifiPollTimer = Timer.periodic(Duration(seconds: 3), (_) => _pollWifiStatus());
    _pollWifiStatus(); // langsung coba sekali, jangan tunggu 3 detik pertama
  }

  void _stopLocalWifi() {
    _wifiPollTimer?.cancel();
    _wifiPollTimer = null;
    _udpDiscoverySocket?.close();
    _udpDiscoverySocket = null;
  }

  // Dengarkan beacon UDP broadcast dari ESP32 ("saya di sini, IP saya x.x.x.x")
  // supaya app tidak perlu tahu/isi IP manual walau IP-nya berubah-ubah (DHCP).
  Future<void> _startUdpDiscovery() async {
    try {
      _udpDiscoverySocket?.close();
      _udpDiscoverySocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kUdpBeaconPort);
      _udpDiscoverySocket!.broadcastEnabled = true;
      _udpDiscoverySocket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _udpDiscoverySocket?.receive();
        if (dg == null) return;
        try {
          final data = jsonDecode(utf8.decode(dg.data));
          if (data['deviceId'] == activeCooler?.id && data['ip'] != null) {
            final newIp = data['ip'] as String;
            if (newIp != _wifiIp) {
              _wifiIp = newIp;
              activeCooler!.lastIp = newIp;
              _savePairedCoolers();
            }
          }
        } catch (e) {}
      });
    } catch (e) {
      // Port kemungkinan sudah dipakai proses lain di HP -> discovery otomatis
      // tidak jalan, tapi kontrol tetap bisa lewat IP terakhir yang tersimpan.
    }
  }

  // Tiap paket notify BLE diawali 2 byte header: [chunkIndex, totalChunks],
  // sisanya potongan JSON mentah. Nyambung semua potongan sampai lengkap,
  // baru di-parse sekali. Kalau ada potongan yang keselip/hilang di tengah
  // jalan (paket berikutnya chunkIndex-nya gak nyambung urutan), buang
  // buffer yang lagi dikumpulin daripada nekat parse JSON yang udah pasti
  // rusak - nunggu siklus publish berikutnya (chunkIndex 0 lagi) buat mulai
  // dari awal.
  void _resetBleChunkBuffer() {
    _bleChunkResetTimer?.cancel();
    _bleChunkResetTimer = null;
    _bleChunkBuffer = [];
    _bleChunkExpectedTotal = 0;
    _bleChunkReceivedCount = 0;
  }

  void _armBleChunkResetTimer() {
    _bleChunkResetTimer?.cancel();
    _bleChunkResetTimer = Timer(const Duration(milliseconds: 700), _resetBleChunkBuffer);
  }

  Future<void> _requestBleStatus() async {
    if (!bleConnected || bleDevice == null || _controlChar == null) return;
    await _writeControlBLE({"requestStatus": true});
  }

  void _handleBleStatusChunk(List<int> value) {
    if (value.length < 2) return;
    final chunkIndex = value[0];
    final totalChunks = value[1];
    final payload = value.sublist(2);

    if (chunkIndex == 0) {
      _bleChunkResetTimer?.cancel();
      _bleChunkBuffer = <int>[];
      _bleChunkExpectedTotal = totalChunks;
      _bleChunkReceivedCount = 0;
    } else if (chunkIndex != _bleChunkReceivedCount || totalChunks != _bleChunkExpectedTotal) {
      // Potongan gak nyambung urutan (ke-skip/kedatengan campur sama sesi
      // publish lain) - buang, tunggu chunk 0 berikutnya.
      _bleChunkBuffer = [];
      _bleChunkExpectedTotal = 0;
      _bleChunkReceivedCount = 0;
      _bleChunkResetTimer?.cancel();
      _bleChunkResetTimer = null;
      return;
    }

    _bleChunkBuffer.addAll(payload);
    _bleChunkReceivedCount++;
    _armBleChunkResetTimer();

    if (_bleChunkReceivedCount < _bleChunkExpectedTotal) return; // masih nunggu potongan lain

    String jsonPayload = "";
    try {
      jsonPayload = utf8.decode(_bleChunkBuffer);
      var data = jsonDecode(jsonPayload);
      if (data['deviceId'] != null && data['deviceId'] != activeCooler?.id) return;
      setState(() {
        _applyDeviceStatus(Map<String, dynamic>.from(data));
      });
      if (activeCooler != null) {
        HistoryService.recordStatus(coolerId: activeCooler!.id, online: true, voltage: setVolt);
      }
    } catch (e) {
      debugPrint("BLE status parse gagal: $e | payload: $jsonPayload");
    } finally {
      _resetBleChunkBuffer();
    }
  }

  void _applyDeviceStatus(Map<String, dynamic> data) {
    final rawVoltage = data['setVoltage'] ?? data['requestedVoltage'];
    final rawPowerGood = data['powerGood'];
    final rawReady = data['ch224aReady'];
    final rawPdStatus = data['pdStatus'];
    final rawChargerWatt = data['chargerWatt'];
    final rawFanSpeed = data['fanSpeed'];
    final rawFanRpm = data['fanRpm'];

    if (rawVoltage is num) setVolt = rawVoltage.toDouble();
    if (rawPowerGood is bool) powerGood = rawPowerGood;
    if (rawReady is bool) ch224aReady = rawReady;
    if (rawPdStatus is String) pdStatus = rawPdStatus;
    if (rawChargerWatt is num) chargerWatt = rawChargerWatt.toDouble();
    if (rawFanSpeed is num && !_isSliderHeld('fan')) fanSpeed = rawFanSpeed.toInt();
    if (rawFanRpm is num) fanRpm = rawFanRpm.toInt();
    final rawLedMode = data['ledMode'];
    if (rawLedMode is String) {
      final pendingMode = _pendingLedMode;
      final pendingUntil = _pendingLedModeUntil;
      final pendingIsActive = pendingMode != null &&
          pendingUntil != null &&
          DateTime.now().isBefore(pendingUntil);
      final now = DateTime.now();
      final staleStatus = pendingIsActive &&
          pendingMode != rawLedMode &&
          ((rawLedMode == "off" && pendingMode != "off") ||
              (pendingMode == "off" && rawLedMode != "off"));
      final unexpectedOff = rawLedMode == "off" && ledMode != "off" && !_ledOffIntent;
      if (staleStatus || unexpectedOff) {
        if (unexpectedOff &&
            (_lastLedReassertAt == null || now.difference(_lastLedReassertAt!).inSeconds >= 8)) {
          _lastLedReassertAt = now;
          final desiredMode = ledMode;
          Future<void>.microtask(() => sendLed(desiredMode));
        }
      } else if (_ledOffIntent && rawLedMode != "off") {
      } else {
        ledMode = rawLedMode;
        if (pendingMode == rawLedMode) {
          _pendingLedMode = null;
          _pendingLedModeUntil = null;
        }
        if (rawLedMode != "off") _ledOffIntent = false;
      }
    }
    uptime = data['uptime'] ?? uptime;
    if (ledMode != "off") lastLedEffect = ledMode;
    final rawLedSpeed = data['ledSpeed'];
    final rawLedBrightness = data['ledBrightness'];
    final rawCustomColor = data['customColor'];
    final rawCustomPattern = data['customPattern'];
    if (rawLedSpeed is num && !_isSliderHeld('KECEPATAN')) ledSpeed = rawLedSpeed.toInt();
    if (rawLedBrightness is num && !_isSliderHeld('BRIGHTNESS')) ledBrightness = rawLedBrightness.toInt();
    if (rawCustomColor is String && rawCustomColor.length == 6 && !_isSliderHeld('wheel')) {
      final parsed = int.tryParse(rawCustomColor, radix: 16);
      if (parsed != null) customColor = Color(0xFF000000 | parsed);
    }
    if (rawCustomPattern is String) customPattern = rawCustomPattern;

    final rawAuthPass = data['httpAuthPass'];
    if (rawAuthPass is String && rawAuthPass.isNotEmpty && activeCooler != null &&
        activeCooler!.httpAuthPass != rawAuthPass) {
      activeCooler!.httpAuthPass = rawAuthPass;
      _savePairedCoolers();
    }
    _pushWidgetSnapshot();
  }

  void _pushWidgetSnapshot() {
    final c = activeCooler;
    if (c == null) return;
    WidgetBridge.push(
      name: c.nickname,
      mode: c.mode,
      ip: _wifiIp ?? c.lastIp ?? '',
      pass: c.httpAuthPass ?? '',
      mac: c.bleRemoteId ?? '',
      voltage: setVolt,
      fan: fanSpeed,
      rpm: fanRpm,
      ledMode: ledMode,
      lastLed: lastLedEffect,
      online: status.contains('Online'),
    );
  }

  String get _pdStatusLabel {
    switch (pdStatus) {
      case "PD_NEGOTIATED":
        return "PD NEGOTIATED";
      case "PD_WAITING":
        return "PD WAITING";
      case "REQUEST_FAILED":
        return "REQUEST FAILED";
      case "CH224A_NOT_READY":
        return "CH224A OFFLINE";
      default:
        return pdStatus.replaceAll('_', ' ');
    }
  }

  Color _pdStatusColor(bool isDark) {
    if (pdStatus == "PD_NEGOTIATED" && powerGood) return Colors.greenAccent;
    if (pdStatus == "PD_WAITING") return Colors.amberAccent;
    return Colors.redAccent;
  }

  int _consecutiveWifiPollFailures = 0;

  Future<void> _pollWifiStatus() async {
    if (_wifiIp == null || activeCooler == null) {
      if (mounted) setState(() => status = "🔴 Offline");
      return;
    }
    try {
      final response =
          await http.get(Uri.http(_wifiIp!, "/status")).timeout(Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data['deviceId'] != null && data['deviceId'] != activeCooler?.id) return;
        _consecutiveWifiPollFailures = 0;
        setState(() {
          status = "🟢 Online";
          _applyDeviceStatus(Map<String, dynamic>.from(data));
        });
        _wifiSetupSawOnline = true;
        if (activeCooler != null) {
          HistoryService.recordStatus(coolerId: activeCooler!.id, online: true, voltage: setVolt);
        }
        // ESP32 mode WiFi dapat waktu sendiri lewat NTP, jadi cukup dorong
        // jadwal (bukan jam) - sekali saja per sesi koneksi, bukan tiap 3 detik.
        if (!_wifiSchedulesSyncedThisSession) {
          _wifiSchedulesSyncedThisSession = true;
          _syncSchedulesToDevice(_schedules);
        }
      } else {
        _consecutiveWifiPollFailures++;
        // Baru dianggap offline kalau gagal 2x berturut-turut (>=6 detik
        // tanpa respons) - 1 kali gagal sendirian biasanya cuma keterlambatan
        // jaringan sesaat, bukan berarti device-nya beneran putus.
        if (_consecutiveWifiPollFailures >= 2) {
          setState(() => status = "🔴 Offline");
        }
        _maybeFallbackToBleAfterProlongedWifiFailure();
      }
    } catch (e) {
      _consecutiveWifiPollFailures++;
      if (_consecutiveWifiPollFailures >= 2) {
        setState(() => status = "🔴 Offline");
        if (activeCooler != null) {
          HistoryService.recordStatus(coolerId: activeCooler!.id, online: false, voltage: setVolt);
        }
      }
      _maybeFallbackToBleAfterProlongedWifiFailure();
    }
  }

  // Kalau WiFi gagal terus-menerus selama pemakaian normal (bukan cuma
  // sesaat setelah setup), device kemungkinan sudah di-restart sendiri oleh
  // firmware balik ke mode Bluetooth (lihat startWifiControlMode di
  // firmware) - tapi app tidak akan tahu itu kecuali kita cek juga di sini.
  // Threshold 10 gagal berturut (~30 detik pada interval poll 3 detik)
  // dipilih supaya lebih lama dari jendela pemulihan firmware sendiri
  // (20 detik), jadi app tidak buru-buru pindah mode saat firmware masih
  // dalam proses reconnect.
  void _maybeFallbackToBleAfterProlongedWifiFailure() {
    if (_consecutiveWifiPollFailures == 10 && activeCooler?.mode == "WiFi") {
      _stopLocalWifi();
      setState(() {
        activeCooler!.mode = "Bluetooth";
      });
      _savePairedCoolers();
      _showSnack("⚠️ WiFi terputus terlalu lama, mencoba balik ke Bluetooth...");
      scanBLE();
    }
  }

  bool get _wifiLocalConnected => activeCooler?.mode == "WiFi" && status == "🟢 Online";

  void sendCommandLocalWifi(double volt) async {
    if (_wifiIp == null) {
      _showSnack("⚠️ Belum menemukan ESP32 di jaringan, tunggu sebentar / cek WiFi HP");
      return;
    }
    try {
      final response = await http
          .post(Uri.http(_wifiIp!, "/set", {"voltage": volt.toString()}), headers: esp32AuthHeaders(activeCooler))
          .timeout(Duration(seconds: 3));
      if (response.statusCode == 200) {
        try {
          final data = jsonDecode(response.body);
          if (data is Map<String, dynamic>) {
            setState(() => _applyDeviceStatus(data));
          }
        } catch (_) {}
        _showSnack(powerGood ? "✅ ${volt.toStringAsFixed(0)}V: $_pdStatusLabel" : "⏳ Request ${volt.toStringAsFixed(0)}V terkirim, menunggu negosiasi PD...");
      } else {
        _showSnack("❌ ESP32 menolak perintah voltage");
      }
    } catch (e) {
      _showSnack("⚠️ Gagal kirim perintah, cek koneksi WiFi");
    }
  }

  void sendLedCommandLocalWifi(String mode) async {
    if (_wifiIp == null) {
      _showSnack("⚠️ Belum menemukan ESP32 di jaringan, tunggu sebentar / cek WiFi HP");
      return;
    }
    try {
      final response = await http
          .post(Uri.http(_wifiIp!, "/set", {"ledMode": mode}), headers: esp32AuthHeaders(activeCooler))
          .timeout(Duration(seconds: 3));
      try {
        final data = jsonDecode(response.body);
        if (data is Map<String, dynamic>) {
          setState(() => _applyDeviceStatus(data));
          return;
        }
      } catch (_) {}
      setState(() => ledMode = mode);
    } catch (e) {
      _showSnack("⚠️ Gagal kirim perintah, cek koneksi WiFi");
    }
  }

  // Pindahkan ESP32 yang sedang di mode WiFi kembali ke mode Bluetooth murni.
  void switchToBleMode() async {
    if (_wifiIp == null) {
      _showSnack("⚠️ IP ESP32 belum diketahui, tunggu sebentar lalu coba lagi");
      return;
    }
    try {
      await http.post(Uri.http(_wifiIp!, "/switch_ble"), headers: esp32AuthHeaders(activeCooler)).timeout(Duration(seconds: 3));
      _showSnack("🔄 ESP32 sedang pindah ke mode Bluetooth...");
      _stopLocalWifi();
      setState(() {
        if (activeCooler != null) activeCooler!.mode = "Bluetooth";
        status = "🔴 Offline";
        _wifiSetupStatusText = "ℹ️ Dipindah manual ke mode Bluetooth";
        _wifiSetupStatusIsError = false;
        _wifiSetupDeviceId = null;
      });
      await _savePairedCoolers();
      await Future.delayed(Duration(seconds: 5));
      if (activeCooler?.bleRemoteId != null) {
        _connectBleById(activeCooler!.bleRemoteId);
      } else {
        _showSnack("ℹ️ Scan Bluetooth ulang untuk sambung lagi (belum pernah dipasangkan lewat BLE)");
      }
    } catch (e) {
      _showSnack("⚠️ Gagal kirim perintah pindah mode, cek koneksi WiFi");
    }
  }

  // ===== BLUETOOTH =====
  void scanBLE({VoidCallback? onUpdate}) async {
    setState(() {
      isScanning = true;
      scanResults.clear();
    });
    onUpdate?.call();
    FlutterBluePlus.startScan(timeout: Duration(seconds: 5));
    FlutterBluePlus.onScanResults.listen((results) {
      setState(() {
        // Nama unik per-unit ("ESP32-Cooler-XXXXXX") -> tiap fisik cooler
        // muncul sebagai entri terpisah di daftar, tidak bakal ketuker.
        scanResults =
            results.where((r) => r.device.platformName.contains("ESP32-Cooler-")).toList();
      });
      onUpdate?.call();
    });
    await Future.delayed(Duration(seconds: 6));
    setState(() {
      isScanning = false;
    });
    onUpdate?.call();
  }

  // Ambil ID unik cooler dari nama BLE-nya, mis. "ESP32-Cooler-A1B2C3" -> "A1B2C3"
  String extractDeviceId(String bleName) {
    final parts = bleName.split("ESP32-Cooler-");
    return parts.length > 1 ? parts[1].trim() : bleName;
  }

  Future<void> connectBLE(BluetoothDevice device) async {
    try {
      await _bleNotifySubscription?.cancel();
      _bleNotifySubscription = null;
      _resetBleChunkBuffer();
      await device.connect();
      // Minta parameter koneksi BLE latensi-rendah (Android) supaya
      // notify/write jadi lebih responsif. No-op di iOS (dikontrol OS).
      try {
        await device.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high,
        );
      } catch (_) {}
      // MTU lebih besar = command JSON muat sekali kirim, tanpa fragmentasi.
      // Dinaikkan dari 185 ke 247 (maksimum yang didukung NimBLE default) —
      // JSON status sekarang lebih panjang sejak ada field httpAuthPass.
      try {
        await device.requestMtu(512);
      } catch (_) {}

      setState(() {
        bleDevice = device;
        bleConnected = true;
        status = "🟢 Online";
      });
      List<BluetoothService> services = await device.discoverServices();
      for (var service in services) {
        for (var characteristic in service.characteristics) {
          if (characteristic.uuid.toString() == "beb5483e-36e1-4688-b7f5-ea07361b26a8") {
            _controlChar = characteristic; // cache sekali di sini, dipakai ulang untuk semua write
            await characteristic.setNotifyValue(true);
            _bleNotifySubscription = characteristic.onValueReceived.listen((value) {
              _handleBleStatusChunk(value);
            });
          }
        }
      }
      await _requestBleStatus();
      // Mode Bluetooth tidak punya akses internet di ESP32-nya, jadi jam &
      // jadwal WAJIB didorong ulang tiap kali baru konek supaya jadwal
      // otomatis tetap akurat walau nanti BLE-nya diputus / app ditutup.
      await _pushTimeToDevice();
      await _syncSchedulesToDevice(_schedules);
    } catch (e) {
      setState(() {
        bleConnected = false;
        _controlChar = null;
        status = "🔴 Offline";
      });
      if (activeCooler != null) {
        HistoryService.recordStatus(coolerId: activeCooler!.id, online: false, voltage: setVolt);
      }
    }
  }

  // Satu jalur write terpusat: pakai karakteristik yang sudah di-cache,
  // dan writeWithoutResponse kalau firmware mendukungnya (lebih cepat,
  // tidak menunggu ACK balik dari ESP32).
  //
  // Tiap paket diawali header 2 byte [chunkIndex, totalChunks] (sama seperti
  // pola notify status dari ESP32, cuma arahnya dibalik) supaya payload yang
  // lebih panjang dari MTU (mis. daftar jadwal otomatis) tidak kepotong diam-
  // diam - firmware yang menyambung ulang sebelum di-parse sebagai JSON.
  static const int _bleWriteChunkSize = 480;

  Future<bool> _writeControlBLE(Map<String, dynamic> payload) async {
    if (!bleConnected || bleDevice == null) return false;
    var ch = _controlChar;
    if (ch == null) {
      // Fallback kalau cache belum ada (mis. reconnect race) - discover sekali saja.
      List<BluetoothService> services = await bleDevice!.discoverServices();
      for (var service in services) {
        for (var c in service.characteristics) {
          if (c.uuid.toString() == "beb5483e-36e1-4688-b7f5-ea07361b26a8") ch = c;
        }
      }
      _controlChar = ch;
    }
    if (ch == null) return false;
    try {
      final bytes = utf8.encode(jsonEncode(payload));
      final canWriteFast = ch.properties.writeWithoutResponse;
      final totalChunks = bytes.isEmpty ? 1 : ((bytes.length + _bleWriteChunkSize - 1) ~/ _bleWriteChunkSize).clamp(1, 255);
      for (int i = 0; i < totalChunks; i++) {
        final start = i * _bleWriteChunkSize;
        final end = (start + _bleWriteChunkSize > bytes.length) ? bytes.length : start + _bleWriteChunkSize;
        final chunk = bytes.sublist(start, end);
        final packet = <int>[i, totalChunks, ...chunk];
        await ch.write(packet, withoutResponse: canWriteFast);
        if (totalChunks > 1) await Future.delayed(const Duration(milliseconds: 55));
      }
      return true;
    } catch (e) {
      return false;
    }
  }

  void sendCommandBLE(double volt) async {
    if (!bleConnected || bleDevice == null) {
      setState(() => status = "🔴 Offline");
      _showSnack("⚠️ Belum terhubung ke perangkat Bluetooth");
      return;
    }
    final ok = await _writeControlBLE({"voltage": volt});
    if (ok) {
      _showSnack("⏳ Request ${volt.toStringAsFixed(0)}V terkirim, menunggu negosiasi PD...");
    } else {
      _showSnack("❌ Gagal mengirim perintah ke perangkat");
    }
  }

  void sendLedCommandBLE(String mode) async {
    if (!bleConnected || bleDevice == null) {
      setState(() => status = "🔴 Offline");
      _showSnack("⚠️ Belum terhubung ke perangkat Bluetooth");
      return;
    }
    final ok = await _writeControlBLE({"ledMode": mode});
    if (ok) {
      setState(() {
        ledMode = mode;
      });
    } else {
      _showSnack("❌ Gagal mengirim perintah ke perangkat");
    }
  }

  void sendLed(String mode) {
    if (activeCooler == null) {
      _showSnack("⚠️ Pilih atau tambah cooler dulu");
      return;
    }
    if (mode != "off") lastLedEffect = mode; // ingat efek terakhir buat tombol ON
    _ledOffIntent = mode == "off";
    _pendingLedMode = mode;
    _pendingLedModeUntil = DateTime.now().add(const Duration(seconds: 4));
    setState(() => ledMode = mode);
    if (connectionMode == "WiFi") {
      sendLedCommandLocalWifi(mode);
    } else {
      sendLedCommandBLE(mode);
    }
  }

  Future<void> _sendLedParam(String key, dynamic value) async {
    if (activeCooler == null) {
      _showSnack("⚠️ Pilih atau tambah cooler dulu");
      return;
    }
    if (connectionMode == "WiFi") {
      if (_wifiIp == null) {
        _showSnack("⚠️ Belum menemukan ESP32 di jaringan, tunggu sebentar / cek WiFi HP");
        return;
      }
      try {
        final response = await http
            .post(Uri.http(_wifiIp!, "/set", {key: value.toString()}), headers: esp32AuthHeaders(activeCooler))
            .timeout(const Duration(seconds: 3));
        if (response.statusCode == 200) {
          try {
            final data = jsonDecode(response.body);
            if (data is Map<String, dynamic>) {
              setState(() => _applyDeviceStatus(data));
            }
          } catch (_) {}
        } else {
          _showSnack("❌ ESP32 menolak perintah LED");
        }
      } catch (e) {
        _showSnack("⚠️ Gagal kirim perintah, cek koneksi WiFi");
      }
    } else {
      if (!bleConnected || bleDevice == null) {
        setState(() => status = "🔴 Offline");
        _showSnack("⚠️ Belum terhubung ke perangkat Bluetooth");
        return;
      }
      final ok = await _writeControlBLE({key: value});
      if (!ok) _showSnack("❌ Gagal mengirim perintah ke perangkat");
    }
  }

  void sendLedSpeed(int percent) {
    percent = percent.clamp(1, 100);
    setState(() => ledSpeed = percent);
    _sendLedParam("ledSpeed", percent);
  }

  void sendLedBrightness(int percent) {
    percent = percent.clamp(0, 100);
    setState(() => ledBrightness = percent);
    _sendLedParam("ledBrightness", percent);
  }

  void sendCustomColor(Color color) {
    final hex = color.value.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase();
    setState(() => customColor = color);
    _sendLedParam("customColor", hex);
  }

  void sendCustomPattern(String pattern) {
    setState(() => customPattern = pattern);
    _sendLedParam("customPattern", pattern);
  }

  void sendVoltage(double volt) {
    if (activeCooler == null) {
      _showSnack("⚠️ Pilih atau tambah cooler dulu");
      return;
    }
    volt = double.parse(volt.toStringAsFixed(1));
    if (connectionMode == "WiFi") {
      sendCommandLocalWifi(volt);
    } else {
      sendCommandBLE(volt);
    }
  }

  void sendFanSpeed(int percent) {
    if (activeCooler == null) {
      _showSnack("⚠️ Pilih atau tambah cooler dulu");
      return;
    }
    percent = percent.clamp(0, 100);
    if (connectionMode == "WiFi") {
      sendFanSpeedLocalWifi(percent);
    } else {
      sendFanSpeedBLE(percent);
    }
  }

  void sendFanSpeedLocalWifi(int percent) async {
    if (_wifiIp == null) {
      _showSnack("⚠️ Belum menemukan ESP32 di jaringan, tunggu sebentar / cek WiFi HP");
      return;
    }
    try {
      final response = await http
          .post(Uri.http(_wifiIp!, "/set", {"fanSpeed": percent.toString()}), headers: esp32AuthHeaders(activeCooler))
          .timeout(Duration(seconds: 3));
      if (response.statusCode == 200) {
        try {
          final data = jsonDecode(response.body);
          if (data is Map<String, dynamic>) {
            setState(() => _applyDeviceStatus(data));
          }
        } catch (_) {}
      } else {
        _showSnack("❌ ESP32 menolak perintah fan speed");
      }
    } catch (e) {
      _showSnack("⚠️ Gagal kirim perintah, cek koneksi WiFi");
    }
  }

  void sendFanSpeedBLE(int percent) async {
    if (!bleConnected || bleDevice == null) {
      setState(() => status = "🔴 Offline");
      _showSnack("⚠️ Belum terhubung ke perangkat Bluetooth");
      return;
    }
    final ok = await _writeControlBLE({"fanSpeed": percent});
    if (ok) {
      setState(() => fanSpeed = percent);
    } else {
      _showSnack("❌ Gagal mengirim perintah ke perangkat");
    }
  }

  OverlayEntry? _activeToastEntry;

  void _showSnack(String text) {
    if (!mounted) return;
    final isWarning = text.contains('⚠️');
    final isError = text.contains('❌');
    final isSuccess = text.contains('✅');
    final color = isWarning
        ? Colors.amberAccent
        : isError
            ? Colors.redAccent
            : isSuccess
                ? Colors.greenAccent
                : accentColor;
    final icon = isWarning
        ? Icons.warning_amber_rounded
        : isError
            ? Icons.error_rounded
            : isSuccess
                ? Icons.check_circle_rounded
                : Icons.info_rounded;
    // Bersihkan emoji di depan teks (⚠️/❌/✅/🧹 dll) supaya tidak dobel dengan ikon toast.
    final cleanText = text.replaceFirst(RegExp(r'^[^\w\s]+\s*'), '').trim();

    // Kalau ada toast lain yang masih tampil, langsung lepas dulu (tanpa animasi)
    // supaya toast baru tidak numpuk / terlihat "loncat" di atas toast lama.
    _activeToastEntry?.remove();
    _activeToastEntry = null;

    final overlay = Overlay.of(context);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _GamingToast(
        text: cleanText,
        color: color,
        icon: icon,
        onDone: () {
          entry.remove();
          if (_activeToastEntry == entry) _activeToastEntry = null;
        },
      ),
    );
    _activeToastEntry = entry;
    overlay.insert(entry);
  }

  Future<void> _openLink(String url) async {
    final uri = Uri.parse(url);
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) _showSnack("⚠️ Tidak bisa membuka link: $url");
    } catch (e) {
      _showSnack("⚠️ Tidak bisa membuka link: $url");
    }
  }

  // ===== EXPORT / IMPORT KONFIGURASI =====
  void _showBackupDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Color(0xFF12181f),
        title: Text("Export / Import Konfigurasi", style: TextStyle(color: Colors.white)),
        content: Text(
          "Export: simpan daftar cooler, tema, dan jadwal otomatis ke file .json di penyimpanan app.\n\n"
          "Import: baca file .json backup dan gantikan konfigurasi yang sedang dipakai sekarang.",
          style: TextStyle(color: Colors.white70, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text("Batal")),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              await _doImportConfig();
            },
            child: Text("Import", style: TextStyle(color: Colors.orangeAccent)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: accentColor),
            onPressed: () async {
              Navigator.pop(ctx);
              await _doExportConfig();
            },
            child: Text("Export", style: TextStyle(color: Colors.black)),
          ),
        ],
      ),
    );
  }

  Future<void> _doExportConfig() async {
    try {
      final schedules = await ScheduleService.loadAll();
      final payload = BackupService.buildPayload(
        coolers: pairedCoolers.map((c) => c.toJson()).toList(),
        accentColorValue: accentColor.value,
        themeMode: ThemeController.isDark ? "dark" : "light",
        schedules: schedules.map((s) => s.toJson()).toList(),
      );
      final path = await BackupService.exportToFile(payload);
      _showSnack("✅ Backup tersimpan di: $path");
    } catch (e) {
      _showSnack("❌ Gagal export konfigurasi: $e");
    }
  }

  Future<void> _doImportConfig() async {
    final payload = await BackupService.importFromFile();
    if (payload == null) {
      _showSnack("⚠️ Import dibatalkan atau file tidak valid");
      return;
    }
    try {
      final coolersJson = (payload["coolers"] as List?) ?? [];
      final importedCoolers = coolersJson.map((e) => Cooler.fromJson(e)).toList();
      final importedAccent = payload["accentColor"] as int?;
      final importedTheme = payload["themeMode"] as String?;
      final schedulesJson = (payload["schedules"] as List?) ?? [];
      final importedSchedules = schedulesJson.map((e) => ScheduleRule.fromJson(e)).toList();

      // Putuskan koneksi lama sebelum daftar cooler diganti total.
      if (activeCooler?.mode == "Bluetooth" && bleDevice != null) {
        bleDevice!.disconnect();
      }
      if (activeCooler?.mode == "WiFi") {
        _stopLocalWifi();
      }

      setState(() {
        pairedCoolers = importedCoolers;
        if (importedAccent != null) accentColor = Color(importedAccent);
        activeCooler = pairedCoolers.isNotEmpty ? pairedCoolers.first : null;
        status = "🔴 Offline";
      });
      await _savePairedCoolers();
      if (importedAccent != null) await _saveAccentColor(Color(importedAccent));
      await ScheduleService.saveAll(importedSchedules);
      _schedules = importedSchedules;
      if (importedTheme != null) {
        await ThemeController.setDark(importedTheme != "light");
      }
      if (activeCooler != null) _connectActiveCooler();
      _showSnack("✅ Konfigurasi berhasil diimport (${importedCoolers.length} cooler)");
    } catch (e) {
      _showSnack("❌ File backup tidak valid: $e");
    }
  }

  // ===== CACHE =====
  void clearAppCache() {
    setState(() {
      scanResults.clear();
    });
    Navigator.of(context, rootNavigator: true).pop();
    _showSnack("🧹 Cache aplikasi berhasil dibersihkan");
  }

  void clearEsp32Cache() {
    if (connectionMode == "WiFi") {
      if (_wifiIp != null) {
        http.post(Uri.http(_wifiIp!, "/set", {"action": "clear_cache"}), headers: esp32AuthHeaders(activeCooler)).timeout(Duration(seconds: 3));
        _showSnack("🧹 Perintah bersihkan cache modul ESP32 terkirim");
      } else {
        _showSnack("⚠️ Tidak terhubung ke ESP32, cache tidak bisa dibersihkan");
      }
    } else {
      if (bleConnected) {
        sendBLERaw({"action": "clear_cache"});
        _showSnack("🧹 Perintah bersihkan cache modul ESP32 terkirim");
      } else {
        _showSnack("⚠️ Tidak terhubung ke ESP32, cache tidak bisa dibersihkan");
      }
    }
    Navigator.of(context, rootNavigator: true).pop();
  }

  Future<void> sendBLERaw(Map<String, dynamic> payload) async {
    await _writeControlBLE(payload);
  }

  // ===== DIALOG: ABOUT / CHANGELOG =====
  void showAboutChangelogDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Color(0xFF11161f),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.info_outline, color: accentColor),
            SizedBox(width: 8),
            Text("About", style: TextStyle(color: Colors.white)),
          ],
        ),
        content: SingleChildScrollView(
          child: DefaultTextStyle(
            style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text("Cooler Controller App",
                    style: TextStyle(color: accentColor, fontSize: 16, fontWeight: FontWeight.bold)),
                SizedBox(height: 4),
                Text("Version: $kAppVersion"),
                Divider(color: Colors.white24, height: 20),
                Text("Developer", style: TextStyle(color: accentColor, fontWeight: FontWeight.bold)),
                SizedBox(height: 4),
                Text("Nama: M.ADY AFRIANSYAH"),
                Text("Support: ChoDox & FerN"),
                Divider(color: Colors.white24, height: 20),
                Text("Tujuan Aplikasi", style: TextStyle(color: accentColor, fontWeight: FontWeight.bold)),
                SizedBox(height: 4),
                Text(
                    "Aplikasi ini dibuat hanya untuk tujuan edukasi/pembelajaran, mengenai cara kerja fan cooler apabila dikontrol menggunakan aplikasi."),
                Divider(color: Colors.white24, height: 20),
                Text("Cara Penggunaan (Dari Awal sampai Selesai)",
                    style: TextStyle(color: accentColor, fontWeight: FontWeight.bold)),
                SizedBox(height: 6),
                Text("A. Persiapan Awal",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                SizedBox(height: 2),
                Text(
                    "1. Pastikan modul ESP32-C3 sudah terpasang & menyala (lampu indikator hidup).\n"
                    "2. Buka aplikasi ini, lalu izinkan permission Bluetooth & Lokasi saat diminta (wajib supaya fitur scan Bluetooth berfungsi)."),
                SizedBox(height: 8),
                Text("B. Menghubungkan ESP32 ke WiFi Rumah (sekali saja, langsung lewat browser)",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                SizedBox(height: 2),
                Text(
                    "3. Kalau ESP32 belum pernah disetel WiFi (atau kamu tekan & tahan tombol BOOT di board saat menyalakannya), dia otomatis memancarkan hotspot bernama \"ESP32-Config\" (password: 12345678).\n"
                    "4. Sambungkan WiFi HP ke hotspot \"ESP32-Config\" itu (bukan lewat aplikasi ini).\n"
                    "5. Buka Chrome (atau browser lain) di HP, ketik alamat: 192.168.4.1 lalu buka.\n"
                    "6. Di halaman yang muncul, catat \"Device ID\" yang tertera, tekan \"🔍 Cari WiFi Sekitar\", pilih nama WiFi rumah dari daftar (atau ketik manual), isi passwordnya, lalu tekan \"🔗 Hubungkan\".\n"
                    "7. Tunggu sekitar 15 detik, ESP32 akan restart & mencoba tersambung ke WiFi rumah."),
                SizedBox(height: 8),
                Text("C. Menambahkan Cooler ke Aplikasi",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                SizedBox(height: 2),
                Text(
                    "8. Sambungkan lagi WiFi HP ke jaringan rumah yang sama dengan ESP32 (bukan ESP32-Config lagi).\n"
                    "9. Buka aplikasi ini, lalu menu ☰ → \"Tambah Cooler Baru\".\n"
                    "10. Isi nama cooler (bebas, mis. \"Cooler Kamar\").\n"
                    "11. Pilih salah satu cara pairing:\n"
                    "   • Scan Bluetooth: tunggu daftar perangkat muncul, ketuk perangkat yang sesuai (hanya berfungsi kalau ESP32 sedang mode Bluetooth/AP config, belum tersambung WiFi rumah).\n"
                    "   • Manual (WiFi): masukkan Device ID yang dicatat di langkah 6 tadi, lalu tekan \"Tambah\".\n"
                    "12. Cooler yang baru ditambahkan otomatis jadi cooler aktif, status akan berubah \"🟢 Online\" (bisa dicek/diganti lewat menu ☰ → \"Cooler Saya\").\n\n"
                    "Catatan: kalau nanti mau ganti WiFi ESP32 ke jaringan lain, tekan & tahan tombol BOOT di board saat menyalakan ulang ESP32 untuk kembali ke hotspot \"ESP32-Config\", lalu ulangi langkah B."),
                SizedBox(height: 8),
                Text("D. Mengatur Voltase Kipas",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                SizedBox(height: 2),
                Text(
                    "13. Pastikan status di atas menunjukkan \"🟢 Online\" (cooler sudah terhubung).\n"
                    "14. Di halaman utama, pilih salah satu preset tegangan: 5V / 9V / 12V / 15V.\n"
                    "15. Tekan tombol \"Pilih\" pada preset yang diinginkan — tombol akan berubah jadi \"Terpilih\" dan kipas akan menyesuaikan tegangan.\n"
                    "16. Selesai — kipas kini berjalan sesuai voltase yang dipilih."),
                SizedBox(height: 8),
                Text("E. Fitur Tambahan (opsional)",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                SizedBox(height: 2),
                Text(
                    "• Ganti warna tema aplikasi lewat menu ☰ → \"Tampilan\".\n"
                    "• \"Bersihkan Cache Aplikasi\" untuk menghapus data scan Bluetooth sementara.\n"
                    "• \"Bersihkan Cache Modul ESP32\" untuk kirim perintah reset cache ke ESP32.\n"
                    "• Bisa menambahkan & berpindah antar beberapa cooler lewat menu ☰ → \"Cooler Saya\"."),
                Divider(color: Colors.white24, height: 20),
                Text("Status", style: TextStyle(color: accentColor, fontWeight: FontWeight.bold)),
                SizedBox(height: 4),
                Text("APLIKASI INI FREE DAN TIDAK UNTUK DI PERJUAL BELIKAN."),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text("Tutup", style: TextStyle(color: accentColor)),
          ),
        ],
      ),
    );
  }

  // ===== DIALOG: KONFIRMASI CACHE =====
  void _confirmClear(String title, String message, VoidCallback onConfirm) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Color(0xFF11161f),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(title, style: TextStyle(color: Colors.white)),
        content: Text(message, style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text("Batal", style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            onPressed: onConfirm,
            style: ElevatedButton.styleFrom(backgroundColor: accentColor, foregroundColor: Colors.black),
            child: Text("Ya, Bersihkan"),
          ),
        ],
      ),
    );
  }

  // ===== DRAWER (MENU GARIS 3) =====
  // ===== DIALOG: TAMBAH COOLER BARU =====
  // Dua cara: (1) scan Bluetooth lalu pilih unit fisik yang mau dipasangkan,
  // atau (2) masukkan manual ID cooler (dari halaman setup 192.168.4.1 / serial
  // monitor) untuk dikontrol lewat WiFi lokal (HTTP + UDP discovery).
  void showAddCoolerDialog() {
    final nicknameController = TextEditingController();
    final manualIdController = TextEditingController();
    final manualIpController = TextEditingController();
    final manualAuthPassController = TextEditingController();
    int tab = 0; // 0 = Bluetooth, 1 = Manual (WiFi)
    bool scanStarted = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          if (!scanStarted) {
            scanStarted = true;
            // Baru mulai scan setelah dialog ini benar-benar terbentuk, supaya
            // update hasil scan (lewat onUpdate di bawah) bisa memicu
            // setDialogState -> dialog ikut rebuild. Kalau scan dimulai
            // sebelum showDialog (seperti sebelumnya), hasil scan yang masuk
            // belakangan hanya me-rebuild widget utama, bukan dialog ini,
            // sehingga dialog macet selamanya di "Mencari cooler di sekitar...".
            WidgetsBinding.instance.addPostFrameCallback((_) {
              scanBLE(onUpdate: () {
                if (ctx.mounted) setDialogState(() {});
              });
            });
          }
          return AlertDialog(
            backgroundColor: Color(0xFF11161f),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: Text("Tambah Cooler Baru", style: TextStyle(color: Colors.white)),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: nicknameController,
                      style: TextStyle(color: Colors.white),
                      decoration: InputDecoration(
                        labelText: "Nama cooler (mis. Cooler Anjay)",
                        labelStyle: TextStyle(color: Colors.white54),
                        enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                      ),
                    ),
                    SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: ChoiceChip(
                            label: Text("Scan Bluetooth"),
                            selected: tab == 0,
                            onSelected: (_) => setDialogState(() => tab = 0),
                          ),
                        ),
                        SizedBox(width: 8),
                        Expanded(
                          child: ChoiceChip(
                            label: Text("Manual (WiFi)"),
                            selected: tab == 1,
                            onSelected: (_) => setDialogState(() => tab = 1),
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: 14),
                    if (tab == 0) ...[
                      if (isScanning)
                        Padding(
                          padding: EdgeInsets.symmetric(vertical: 10),
                          child: Row(children: [
                            SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2, color: accentColor)),
                            SizedBox(width: 10),
                            Text("Mencari cooler di sekitar...", style: TextStyle(color: Colors.white54)),
                          ]),
                        ),
                      if (!isScanning && scanResults.isEmpty)
                        Text("Tidak ada cooler ditemukan. Pastikan Bluetooth aktif & cooler menyala.",
                            style: TextStyle(color: Colors.white38, fontSize: 12)),
                      ...scanResults.map((r) {
                        final id = extractDeviceId(r.device.platformName);
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.bluetooth, color: accentColor),
                          title: Text(r.device.platformName, style: TextStyle(color: Colors.white)),
                          subtitle: Text("ID: $id", style: TextStyle(color: Colors.white38, fontSize: 11)),
                          onTap: () async {
                            String nickname =
                                nicknameController.text.trim().isEmpty ? r.device.platformName : nicknameController.text.trim();
                            Navigator.pop(ctx);
                            final cooler = Cooler(
                                id: id, nickname: nickname, mode: "Bluetooth", bleRemoteId: r.device.remoteId.str);
                            addCooler(cooler);
                            await connectBLE(r.device);
                          },
                        );
                      }).toList(),
                      TextButton.icon(
                        onPressed: () => scanBLE(onUpdate: () {
                          if (ctx.mounted) setDialogState(() {});
                        }),
                        icon: Icon(Icons.refresh, color: accentColor, size: 18),
                        label: Text("Scan ulang", style: TextStyle(color: accentColor)),
                      ),
                    ] else ...[
                      Text(
                        "Device ID bisa dilihat di halaman setup ESP32 (buka browser ke 192.168.4.1 saat HP terhubung ke hotspot \"ESP32-Config\") atau di serial monitor, lalu masukkan di sini.",
                        style: TextStyle(color: Colors.white38, fontSize: 12),
                      ),
                      SizedBox(height: 10),
                      TextField(
                        controller: manualIdController,
                        style: TextStyle(color: Colors.white, letterSpacing: 2),
                        textCapitalization: TextCapitalization.characters,
                        decoration: InputDecoration(
                          labelText: "ID Perangkat (mis. A1B2C3)",
                          labelStyle: TextStyle(color: Colors.white54),
                          enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                        ),
                      ),
                      SizedBox(height: 10),
                      TextField(
                        controller: manualIpController,
                        style: TextStyle(color: Colors.white),
                        keyboardType: TextInputType.numberWithOptions(decimal: true),
                        decoration: InputDecoration(
                          labelText: "Alamat IP (opsional, mis. 192.168.1.42)",
                          labelStyle: TextStyle(color: Colors.white54),
                          enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                          helperText: "Kosongkan saja kalau mau dicari otomatis lewat jaringan WiFi",
                          helperStyle: TextStyle(color: Colors.white38, fontSize: 11),
                          helperMaxLines: 2,
                        ),
                      ),
                      SizedBox(height: 10),
                      TextField(
                        controller: manualAuthPassController,
                        style: TextStyle(color: Colors.white, letterSpacing: 1),
                        decoration: InputDecoration(
                          labelText: "Password Kontrol (dari halaman setup 192.168.4.1)",
                          labelStyle: TextStyle(color: Colors.white54),
                          enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                          helperText: "Wajib diisi supaya bisa mengontrol, bukan cuma lihat status",
                          helperStyle: TextStyle(color: Colors.white38, fontSize: 11),
                          helperMaxLines: 2,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text("Batal", style: TextStyle(color: Colors.white54)),
              ),
              if (tab == 1)
                TextButton(
                  onPressed: () {
                    final id = manualIdController.text.trim().toUpperCase();
                    if (id.isEmpty) {
                      _showSnack("Masukkan ID Perangkat dulu!");
                      return;
                    }
                    final manualIp = manualIpController.text.trim();
                    final manualAuthPass = manualAuthPassController.text.trim();
                    String nickname =
                        nicknameController.text.trim().isEmpty ? "Cooler $id" : nicknameController.text.trim();
                    Navigator.pop(ctx);
                    addCooler(Cooler(
                      id: id,
                      nickname: nickname,
                      mode: "WiFi",
                      lastIp: manualIp.isEmpty ? null : manualIp,
                      httpAuthPass: manualAuthPass.isEmpty ? null : manualAuthPass,
                    ));
                  },
                  child: Text("Tambah", style: TextStyle(color: accentColor)),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildDrawer() {
    final isDark = ThemeController.isDark;
    return Drawer(
      backgroundColor: AppColors.surface(isDark),
      child: SafeArea(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            Container(
              width: double.infinity,
              padding: EdgeInsets.fromLTRB(20, 28, 20, 20),
              decoration: BoxDecoration(color: Colors.black26),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.ac_unit, color: accentColor, size: 34),
                  SizedBox(height: 10),
                  Text("Cooler Controller",
                      style: TextStyle(color: AppColors.text(isDark), fontSize: 18, fontWeight: FontWeight.bold)),
                  SizedBox(height: 2),
                  Text(
                      activeCooler != null
                          ? "${activeCooler!.nickname} • $status"
                          : status,
                      style: TextStyle(
                          fontSize: 12,
                          color: status == "🟢 Online" ? Colors.greenAccent : Colors.redAccent)),
                ],
              ),
            ),
            _drawerSectionTitle("Cooler Saya"),
            if (pairedCoolers.isEmpty)
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  "Belum ada cooler yang ditambahkan. Tambah dulu supaya HP ini tahu cooler mana yang mau dikontrol.",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 12),
                ),
              ),
            ...pairedCoolers.map((cooler) {
              bool selected = activeCooler?.id == cooler.id;
              return ListTile(
                leading: Icon(cooler.mode == "WiFi" ? Icons.wifi : Icons.bluetooth,
                    color: selected ? accentColor : AppColors.textFaint(isDark)),
                title: Text(cooler.nickname,
                    style: TextStyle(
                        color: AppColors.text(isDark),
                        fontWeight: selected ? FontWeight.bold : FontWeight.normal)),
                subtitle: Text("ID: ${cooler.id} • ${cooler.mode}",
                    style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (selected) Icon(Icons.check_circle, color: accentColor, size: 20),
                    IconButton(
                      icon: Icon(Icons.delete_outline, color: AppColors.textFaint(isDark), size: 20),
                      onPressed: () {
                        Navigator.pop(context);
                        removeCooler(cooler);
                      },
                    ),
                  ],
                ),
                onTap: () {
                  Navigator.pop(context);
                  if (!selected) switchActiveCooler(cooler);
                },
              );
            }).toList(),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: accentColor,
                    side: BorderSide(color: accentColor),
                  ),
                  icon: Icon(Icons.add),
                  label: Text("Tambah Cooler Baru"),
                  onPressed: () {
                    Navigator.pop(context);
                    showAddCoolerDialog();
                  },
                ),
              ),
            ),
            // Status persisten hasil setup WiFi terakhir (berhasil/gagal), plus
            // ID Perangkat kalau berhasil - tampil di sini terus sampai ada
            // percobaan setup baru, tidak cuma sekilas lewat toast.
            if (_wifiSetupStatusText != null)
              Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _wifiSetupStatusText!,
                      style: TextStyle(
                        color: _wifiSetupStatusIsError ? Colors.redAccent : Colors.greenAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (_wifiSetupDeviceId != null)
                      Padding(
                        padding: EdgeInsets.only(top: 2),
                        child: Text(
                          "ID Perangkat: ${_wifiSetupDeviceId!}",
                          style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11, letterSpacing: 1),
                        ),
                      ),
                  ],
                ),
              ),
            // Switch manual buat pindah WiFi <-> Bluetooth - otomatis eksklusif
            // karena Cooler.mode cuma bisa salah satu ("WiFi" atau "Bluetooth"),
            // jadi menyalakan salah satu otomatis mematikan yang lain.
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                children: [
                  Icon(
                    activeCooler?.mode == "WiFi" ? Icons.wifi_rounded : Icons.bluetooth_rounded,
                    color: AppColors.textFaint(isDark),
                    size: 20,
                  ),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      activeCooler == null
                          ? "Pilih cooler dulu"
                          : (activeCooler!.mode == "WiFi" ? "Mode aktif: WiFi" : "Mode aktif: Bluetooth"),
                      style: TextStyle(color: AppColors.text(isDark), fontSize: 13),
                    ),
                  ),
                  Switch(
                    value: activeCooler?.mode == "WiFi",
                    activeColor: accentColor,
                    onChanged: activeCooler == null
                        ? null
                        : (val) {
                            Navigator.pop(context);
                            if (val) {
                              _showSnack("📶 Setup WiFi sekarang lewat browser, lihat menu About untuk caranya");
                            } else {
                              switchToBleMode();
                            }
                          },
                  ),
                ],
              ),
            ),
            Divider(color: AppColors.divider(isDark)),
            _drawerSectionTitle("Data & Otomasi"),
            ListTile(
              leading: Icon(Icons.bar_chart, color: AppColors.textFaint(isDark)),
              title: Text("Riwayat Pemakaian", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Grafik voltase & durasi nyala per hari",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
              onTap: () {
                Navigator.pop(context);
                if (activeCooler == null) {
                  _showSnack("⚠️ Pilih atau tambah cooler dulu");
                  return;
                }
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => HistoryPage(
                      coolerId: activeCooler!.id,
                      coolerName: activeCooler!.nickname,
                      accentColor: accentColor,
                    ),
                  ),
                );
              },
            ),
            ListTile(
              leading: Icon(Icons.schedule, color: AppColors.textFaint(isDark)),
              title: Text("Jadwal Otomatis", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Atur perubahan voltase otomatis per jam",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
              onTap: () async {
                Navigator.pop(context);
                if (activeCooler == null) {
                  _showSnack("⚠️ Pilih atau tambah cooler dulu");
                  return;
                }
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => SchedulePage(
                      coolerId: activeCooler!.id,
                      accentColor: accentColor,
                      availableVoltages: const [5.0, 9.0, 12.0, 15.0],
                    ),
                  ),
                );
                // Muat ulang cache jadwal yang dipakai timer background.
                _schedules = await ScheduleService.loadAll();
              },
            ),
            ListTile(
              leading: Icon(Icons.import_export, color: AppColors.textFaint(isDark)),
              title: Text("Export / Import Konfigurasi", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Backup daftar cooler & tema ke file .json",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
              onTap: () {
                Navigator.pop(context);
                _showBackupDialog();
              },
            ),
            Divider(color: AppColors.divider(isDark)),
            _drawerSectionTitle("Tampilan"),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Icon(isDark ? Icons.dark_mode : Icons.light_mode, color: AppColors.textFaint(isDark), size: 18),
                  SizedBox(width: 8),
                  Text("Mode Gelap", style: TextStyle(color: AppColors.text(isDark), fontSize: 13)),
                  Spacer(),
                  Switch(
                    value: isDark,
                    activeColor: accentColor,
                    onChanged: (v) async {
                      await ThemeController.setDark(v);
                      setState(() {});
                    },
                  ),
                ],
              ),
            ),
            SizedBox(height: 8),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 10,
                runSpacing: 10,
                children: colorPalette.map((c) {
                  bool selected = accentColor.value == c.value;
                  return GestureDetector(
                    onTap: () { setState(() => accentColor = c); _saveAccentColor(c); },
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: c,
                        shape: BoxShape.circle,
                        border: Border.all(color: selected ? AppColors.text(isDark) : Colors.transparent, width: 3),
                      ),
                      child: selected ? Icon(Icons.check, size: 16, color: Colors.black) : null,
                    ),
                  );
                }).toList(),
              ),
            ),
            SizedBox(height: 16),
            Divider(color: AppColors.divider(isDark)),
            _drawerSectionTitle("Perawatan"),
            ListTile(
              leading: Icon(Icons.cleaning_services, color: AppColors.textFaint(isDark)),
              title: Text("Bersihkan Cache Aplikasi", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Hapus data sementara di aplikasi",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
              onTap: () => _confirmClear(
                  "Bersihkan Cache Aplikasi",
                  "Data pencarian WiFi/Bluetooth sementara akan dihapus. Lanjutkan?",
                  clearAppCache),
            ),
            ListTile(
              leading: Icon(Icons.memory, color: AppColors.textFaint(isDark)),
              title: Text("Bersihkan Cache Modul ESP32", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Kirim perintah reset cache ke modul ESP32",
                  style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
              onTap: () => _confirmClear(
                  "Bersihkan Cache Modul ESP32",
                  "Perintah pembersihan cache akan dikirim ke modul ESP32 melalui koneksi $connectionMode. Lanjutkan?",
                  clearEsp32Cache),
            ),
            Divider(color: AppColors.divider(isDark)),
            _drawerSectionTitle("Developer"),
            ListTile(
              leading: Icon(Icons.code_rounded, color: AppColors.textFaint(isDark)),
              title: Text("VLADIMIR PUTIN", style: TextStyle(color: AppColors.text(isDark), fontWeight: FontWeight.w700)),
              subtitle: Text("Developer aplikasi & firmware", style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
            ),
            ListTile(
              leading: Icon(Icons.send_rounded, color: AppColors.textFaint(isDark)),
              title: Text("Telegram Developer", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("t.me/bujanginm", style: TextStyle(color: accentColor, fontSize: 11)),
              trailing: Icon(Icons.open_in_new_rounded, size: 16, color: AppColors.textFaint(isDark)),
              onTap: () => _openLink("https://t.me/bujanginm"),
            ),
            ListTile(
              leading: Icon(Icons.groups_rounded, color: AppColors.textFaint(isDark)),
              title: Text("Group Community", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("t.me/forumdiskusitele", style: TextStyle(color: accentColor, fontSize: 11)),
              trailing: Icon(Icons.open_in_new_rounded, size: 16, color: AppColors.textFaint(isDark)),
              onTap: () => _openLink("https://t.me/forumdiskusitele"),
            ),
            ListTile(
              leading: Icon(Icons.info_outline_rounded, color: AppColors.textFaint(isDark)),
              title: Text("Tujuan Aplikasi", style: TextStyle(color: AppColors.text(isDark))),
              subtitle: Text("Kontrol dan monitoring ESP32-C3 Mini dengan mode 5V / 9V / 12V / 15V.", style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
            ),
            Divider(color: AppColors.divider(isDark)),
            _drawerSectionTitle("Lainnya"),
            ListTile(
              leading: Icon(Icons.info_outline, color: AppColors.textFaint(isDark)),
              title: Text("Tentang", style: TextStyle(color: AppColors.text(isDark))),
              onTap: () {
                Navigator.pop(context);
                showAboutChangelogDialog(context);
              },
            ),
            SizedBox(height: 20),
          ],
        ),
      ),
    );
  }

  Widget _drawerSectionTitle(String text) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Text(text.toUpperCase(),
          style: TextStyle(
              color: AppColors.textFaint(ThemeController.isDark),
              fontSize: 11,
              letterSpacing: 1.2,
              fontWeight: FontWeight.bold)),
    );
  }

  // ===== UI UTAMA: ESP32 NEXUS GAMING 2026 =====
  @override
  Widget build(BuildContext context) {
    final isDark = ThemeController.isDark;
    final online = status == "🟢 Online";
    final bg = AppColors.bg(isDark);
    final surface = AppColors.surface(isDark);
    return Scaffold(
      backgroundColor: bg,
      endDrawer: _buildDrawer(),
      appBar: AppBar(
        backgroundColor: surface.withOpacity(.94),
        elevation: 0,
        automaticallyImplyLeading: false,
        titleSpacing: 18,
        title: Row(children: [
          Container(
            width: 38, height: 38,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: accentColor.withOpacity(.12),
              border: Border.all(color: accentColor.withOpacity(.25)),
            ),
            child: Icon(Icons.memory_rounded, color: accentColor),
          ),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const _ShimmerTitle(text: 'VLADIMIR PUTIN'),
            Text('GAMING CONTROL • 2026', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 8, letterSpacing: 1.4)),
          ]),
        ]),
        actions: [
          Container(
            margin: const EdgeInsets.only(right: 6),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: (online ? Colors.greenAccent : Colors.redAccent).withOpacity(.08),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: (online ? Colors.greenAccent : Colors.redAccent).withOpacity(.3)),
            ),
            child: Row(children: [
              Container(width: 7, height: 7, decoration: BoxDecoration(color: online ? Colors.greenAccent : Colors.redAccent, shape: BoxShape.circle)),
              const SizedBox(width: 5),
              Text(online ? 'ONLINE' : 'OFFLINE', style: TextStyle(fontSize: 8, fontWeight: FontWeight.w900, color: online ? Colors.greenAccent : Colors.redAccent)),
            ]),
          ),
          Builder(builder: (ctx) => IconButton(
            tooltip: 'Menu',
            icon: Icon(Icons.menu_rounded, color: accentColor, size: 30),
            onPressed: () => Scaffold.of(ctx).openEndDrawer(),
          )),
        ],
      ),
      body: Stack(children: [
        Positioned.fill(child: IgnorePointer(child: CustomPaint(painter: _NexusGridPainter(accentColor)))),
        SafeArea(child: RefreshIndicator(
          color: accentColor,
          onRefresh: () async { if (activeCooler != null) _connectActiveCooler(); await Future.delayed(const Duration(milliseconds: 500)); },
          child: ListView(
            physics: _colorWheelDragging
                ? const NeverScrollableScrollPhysics()
                : const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
            children: [
              _nexusTicker(isDark),
              const SizedBox(height: 12),
              _nexusDeviceCard(isDark, online),
              const SizedBox(height: 12),
              _nexusHero(isDark, online),
              const SizedBox(height: 12),
              _nexusVoltageGrid(isDark),
              const SizedBox(height: 12),
              _nexusFanControl(isDark),
              const SizedBox(height: 12),
              _nexusMetrics(isDark),
              const SizedBox(height: 12),
              _nexusRgbCard(isDark),
              const SizedBox(height: 12),
              _nexusQuickMenu(isDark),
              const SizedBox(height: 12),
              _nexusConnectionActions(isDark),
              const SizedBox(height: 20),
              Center(child: Text('ESP32-C3 MINI • PD3.1 / QC3.0 • LOCAL CONTROL', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 8, letterSpacing: 1.4))),
            ],
          ),
        )),
      ]),
    );
  }

  Widget _nexusTicker(bool isDark) {
    return Container(
      height: 38,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: accentColor.withOpacity(.045),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: accentColor.withOpacity(.18)),
      ),
      // Marquee berjalan terus ke kiri & muncul lagi dari kanan (looping),
      // bukan Row statis lagi -> lihat class _RunningMarquee di bawah.
      // Jarak antar item dibuat SERAGAM (pakai SizedBox, bukan padding per-item)
      // supaya gerakannya terasa mulus dan tidak ada teks yang terkesan "loncat".
      child: _RunningMarquee(
        speedPxPerSecond: 40,
        gap: 26,
        child: _tickerRow(),
      ),
    );
  }

  Widget _tickerRow() {
    const itemGap = 26.0;
    final items = <Widget>[
      _tickerChip('5V', 'ECO', Colors.greenAccent),
      _tickerChip('9V', 'BOOST', Colors.amberAccent),
      _tickerChip('12V', 'TURBO', Colors.purpleAccent),
      _tickerChip('15V', 'OVERDRIVE', Colors.redAccent),
      _tickerName('VLADIMIR PUTIN'),
      _tickerName('FERN'),
      _tickerName('CHODOX'),
      _tickerName('🅵🆈🆉 "フランキー"'),
    ];
    return Row(mainAxisSize: MainAxisSize.min, children: [
      for (int i = 0; i < items.length; i++) ...[
        items[i],
        if (i != items.length - 1) const SizedBox(width: itemGap),
      ],
    ]);
  }

  Widget _tickerChip(String v, String label, Color c) =>
      Text('• $v $label', style: TextStyle(color: c, fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1));

  Widget _tickerName(String name) =>
      Text(name, style: TextStyle(color: accentColor, fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1.5));

  Widget _nexusDeviceCard(bool isDark, bool online) {
    return _nexusCard(isDark, child: Row(children: [
      Icon(connectionMode == 'WiFi' ? Icons.wifi_rounded : Icons.bluetooth_rounded, color: accentColor),
      const SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(activeCooler?.nickname ?? 'NO DEVICE SELECTED', style: TextStyle(color: AppColors.text(isDark), fontWeight: FontWeight.w900, fontSize: 12)),
        Text(activeCooler == null ? 'Tambahkan ESP32 melalui menu' : 'ID ${activeCooler!.id} • $connectionMode', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9)),
      ])),
      IconButton(onPressed: () { if (activeCooler == null) showAddCoolerDialog(); else _connectActiveCooler(); }, icon: Icon(activeCooler == null ? Icons.add_link : Icons.sync_rounded, color: accentColor)),
    ]));
  }

  Widget _nexusHero(bool isDark, bool online) {
    final modeLabel = setVolt == 5 ? 'ECO' : setVolt == 9 ? 'BOOST' : setVolt == 12 ? 'TURBO' : 'OVERDRIVE';
    final c = setVolt == 5 ? Colors.greenAccent : setVolt == 9 ? Colors.amberAccent : setVolt == 12 ? Colors.purpleAccent : Colors.redAccent;
    return _nexusCard(isDark, accent: c, child: Column(children: [
      Row(children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('CURRENT MODE', style: TextStyle(color: c, fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 2)),
          const SizedBox(height: 6),
          Text('${setVolt.toStringAsFixed(0)}V $modeLabel', style: TextStyle(color: AppColors.text(isDark), fontSize: 28, fontWeight: FontWeight.w900)),
          const SizedBox(height: 5),
          Text(online ? 'CONTROL LINK ESTABLISHED' : 'WAITING FOR DEVICE LINK', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9, letterSpacing: 1)),
          const SizedBox(height: 7),
          Row(children: [
            Container(width: 7, height: 7, decoration: BoxDecoration(color: _pdStatusColor(isDark), shape: BoxShape.circle)),
            const SizedBox(width: 6),
            Text(ch224aReady ? _pdStatusLabel : 'CH224A OFFLINE', style: TextStyle(color: _pdStatusColor(isDark), fontSize: 8, fontWeight: FontWeight.w900, letterSpacing: 1)),
          ]),
        ])),
        SizedBox(width: 92, height: 92, child: Stack(alignment: Alignment.center, children: [
          CircularProgressIndicator(value: setVolt / 15.0, strokeWidth: 7, backgroundColor: c.withOpacity(.08), color: c),
          Icon(Icons.bolt_rounded, color: c, size: 32),
        ])),
      ]),
      const SizedBox(height: 16),
      Row(children: [
        Expanded(child: _miniMetric(isDark, 'VOLTAGE', '${setVolt.toStringAsFixed(0)}V', c)),
        Expanded(child: _miniMetric(isDark, 'PD', powerGood ? 'GOOD' : '--', powerGood ? Colors.greenAccent : Colors.amberAccent)),
        Expanded(child: _miniMetric(isDark, 'LINK', online ? 'READY' : '--', online ? Colors.greenAccent : Colors.redAccent)),
      ]),
    ]));
  }

  Widget _miniMetric(bool isDark, String label, String value, Color c) => Column(children: [
    Text(label, style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 7, letterSpacing: 1.3)),
    const SizedBox(height: 5),
    Text(value, overflow: TextOverflow.ellipsis, style: TextStyle(color: c, fontSize: 11, fontWeight: FontWeight.w900)),
  ]);

  Widget _nexusVoltageGrid(bool isDark) {
    final modes = <Map<String, dynamic>>[
      {'v': 5.0, 'label': 'ECO', 'c': Colors.greenAccent},
      {'v': 9.0, 'label': 'BOOST', 'c': Colors.amberAccent},
      {'v': 12.0, 'label': 'TURBO', 'c': Colors.purpleAccent},
      {'v': 15.0, 'label': 'OVERDRIVE', 'c': Colors.redAccent},
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _nexusSectionTitle(isDark, 'VOLTAGE LOADOUT', 'Pilih mode output perangkat'),
      const SizedBox(height: 10),
      GridView.count(
        crossAxisCount: 2, shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
        crossAxisSpacing: 10, mainAxisSpacing: 10, childAspectRatio: 1.45,
        children: modes.map((m) {
          final double v = m['v']; final Color c = m['c']; final selected = setVolt == v;
          return _TapScale(
            onTap: () => sendVoltage(v),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.all(15),
              decoration: BoxDecoration(
                color: selected ? c.withOpacity(.13) : AppColors.card(isDark),
                borderRadius: BorderRadius.circular(19),
                border: Border.all(color: selected ? c : c.withOpacity(.16), width: selected ? 1.7 : 1),
                boxShadow: selected ? [BoxShadow(color: c.withOpacity(.12), blurRadius: 24)] : [],
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                Row(children: [Icon(Icons.bolt_rounded, color: c, size: 17), const Spacer(), if (selected) Icon(Icons.check_circle_rounded, color: c, size: 17)]),
                const Spacer(),
                Text('${v.toStringAsFixed(0)}V', style: TextStyle(color: c, fontSize: 27, fontWeight: FontWeight.w900)),
                Text(m['label'], style: TextStyle(color: AppColors.text(isDark), fontSize: 9, fontWeight: FontWeight.w800, letterSpacing: 1.3)),
              ]),
            ),
          );
        }).toList(),
      ),
    ]);
  }

  Widget _nexusFanControl(bool isDark) {
    final c = Colors.cyanAccent;
    return _nexusCard(isDark, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _nexusSectionTitle(isDark, 'FAN CONTROL', 'PWM 4-pin • 12V konstan'),
      const SizedBox(height: 12),
      Row(children: [
        Icon(Icons.air_rounded, color: c, size: 18),
        const SizedBox(width: 8),
        Text('$fanSpeed%', style: TextStyle(color: AppColors.text(isDark), fontSize: 22, fontWeight: FontWeight.w900)),
        const Spacer(),
        Row(children: [
          Icon(Icons.speed_rounded, color: AppColors.textFaint(isDark), size: 14),
          const SizedBox(width: 4),
          Text('$fanRpm RPM', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11, fontWeight: FontWeight.w700)),
        ]),
      ]),
      const SizedBox(height: 4),
      SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: c,
          inactiveTrackColor: c.withOpacity(.15),
          thumbColor: c,
          overlayColor: c.withOpacity(.15),
          trackHeight: 5,
        ),
        child: Slider(
          value: fanSpeed.toDouble(),
          min: 0,
          max: 100,
          divisions: 20,
          label: '$fanSpeed%',
          onChangeStart: (_) => _holdSlider('fan', const Duration(hours: 1)),
          onChanged: (v) {
            _holdSlider('fan', const Duration(hours: 1));
            setState(() => fanSpeed = v.round());
          },
          onChangeEnd: (v) {
            _holdSlider('fan', const Duration(seconds: 3));
            sendFanSpeed(v.round());
          },
        ),
      ),
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text('0%', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9)),
        Text('100%', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9)),
      ]),
    ]));
  }

  Widget _nexusMetrics(bool isDark) => _nexusCard(isDark, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    _nexusSectionTitle(isDark, 'SYSTEM STATUS', 'Data dari ESP32 aktual'),
    const SizedBox(height: 14),
    Row(children: [
      Expanded(child: _metricBox(isDark, Icons.bolt, 'REQUEST', '${setVolt.toStringAsFixed(0)}V')),
      const SizedBox(width: 7),
      Expanded(child: _metricBox(isDark, Icons.verified_rounded, 'PD', powerGood ? 'GOOD' : 'WAIT')),
      const SizedBox(width: 7),
      Expanded(child: _metricBox(isDark, Icons.timer_outlined, 'UPTIME', uptime)),
      const SizedBox(width: 7),
      Expanded(child: _metricBox(isDark, Icons.wifi_tethering, 'LINK', connectionMode)),
    ]),
    const SizedBox(height: 7),
    Row(children: [
      Expanded(child: _metricBox(isDark, Icons.electric_bolt_rounded, 'CHARGER', '${chargerWatt.toStringAsFixed(1)}W')),
    ]),
  ]));

  Widget _metricBox(bool isDark, IconData icon, String label, String value) => Container(
    padding: const EdgeInsets.all(11),
    decoration: BoxDecoration(color: accentColor.withOpacity(.035), borderRadius: BorderRadius.circular(14), border: Border.all(color: accentColor.withOpacity(.09))),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(icon, color: accentColor, size: 18), const SizedBox(height: 8),
      Text(value, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.text(isDark), fontSize: 11, fontWeight: FontWeight.w900)),
      const SizedBox(height: 2), Text(label, style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 7, letterSpacing: .8)),
    ]),
  );

  static const List<Map<String, String>> ledModeList = [
    {'id': 'off', 'label': 'Off'},
    {'id': 'custom', 'label': 'Custom (Color Wheel)'},
    {'id': 'static_rainbow', 'label': 'Static - Rainbow'},
    {'id': 'static_fire', 'label': 'Static - Fire'},
    {'id': 'static_ice', 'label': 'Static - Ice'},
    {'id': 'static_ocean', 'label': 'Static - Ocean'},
    {'id': 'static_forest', 'label': 'Static - Forest'},
    {'id': 'static_sunset', 'label': 'Static - Sunset'},
    {'id': 'static_party', 'label': 'Static - Party'},
    {'id': 'static_red', 'label': 'Static - Red'},
    {'id': 'static_green', 'label': 'Static - Green'},
    {'id': 'static_blue', 'label': 'Static - Blue'},
    {'id': 'static_purple', 'label': 'Static - Purple'},
    {'id': 'static_warmwhite', 'label': 'Static - Warm White'},
    {'id': 'static_coolwhite', 'label': 'Static - Cool White'},
    {'id': 'static_pastel', 'label': 'Static - Pastel'},
    {'id': 'static_redblue', 'label': 'Static - Red-Blue'},
    {'id': 'static_pinkcyan', 'label': 'Static - Pink-Cyan'},
    {'id': 'static_gold', 'label': 'Static - Gold'},
    {'id': 'static_neon', 'label': 'Static - Neon'},
    {'id': 'static_candy', 'label': 'Static - Candy'},
    {'id': 'static_mono', 'label': 'Static - Mono White'},
    {'id': 'rainbowrun_rainbow', 'label': 'Rainbow Run - Rainbow'},
    {'id': 'rainbowrun_fire', 'label': 'Rainbow Run - Fire'},
    {'id': 'rainbowrun_ice', 'label': 'Rainbow Run - Ice'},
    {'id': 'rainbowrun_ocean', 'label': 'Rainbow Run - Ocean'},
    {'id': 'rainbowrun_forest', 'label': 'Rainbow Run - Forest'},
    {'id': 'rainbowrun_sunset', 'label': 'Rainbow Run - Sunset'},
    {'id': 'rainbowrun_party', 'label': 'Rainbow Run - Party'},
    {'id': 'rainbowrun_red', 'label': 'Rainbow Run - Red'},
    {'id': 'rainbowrun_green', 'label': 'Rainbow Run - Green'},
    {'id': 'rainbowrun_blue', 'label': 'Rainbow Run - Blue'},
    {'id': 'rainbowrun_purple', 'label': 'Rainbow Run - Purple'},
    {'id': 'rainbowrun_warmwhite', 'label': 'Rainbow Run - Warm White'},
    {'id': 'rainbowrun_coolwhite', 'label': 'Rainbow Run - Cool White'},
    {'id': 'rainbowrun_pastel', 'label': 'Rainbow Run - Pastel'},
    {'id': 'rainbowrun_redblue', 'label': 'Rainbow Run - Red-Blue'},
    {'id': 'rainbowrun_pinkcyan', 'label': 'Rainbow Run - Pink-Cyan'},
    {'id': 'rainbowrun_gold', 'label': 'Rainbow Run - Gold'},
    {'id': 'rainbowrun_neon', 'label': 'Rainbow Run - Neon'},
    {'id': 'rainbowrun_candy', 'label': 'Rainbow Run - Candy'},
    {'id': 'rainbowrun_mono', 'label': 'Rainbow Run - Mono White'},
    {'id': 'rainbowcycle_rainbow', 'label': 'Rainbow Cycle - Rainbow'},
    {'id': 'rainbowcycle_fire', 'label': 'Rainbow Cycle - Fire'},
    {'id': 'rainbowcycle_ice', 'label': 'Rainbow Cycle - Ice'},
    {'id': 'rainbowcycle_ocean', 'label': 'Rainbow Cycle - Ocean'},
    {'id': 'rainbowcycle_forest', 'label': 'Rainbow Cycle - Forest'},
    {'id': 'rainbowcycle_sunset', 'label': 'Rainbow Cycle - Sunset'},
    {'id': 'rainbowcycle_party', 'label': 'Rainbow Cycle - Party'},
    {'id': 'rainbowcycle_red', 'label': 'Rainbow Cycle - Red'},
    {'id': 'rainbowcycle_green', 'label': 'Rainbow Cycle - Green'},
    {'id': 'rainbowcycle_blue', 'label': 'Rainbow Cycle - Blue'},
    {'id': 'rainbowcycle_purple', 'label': 'Rainbow Cycle - Purple'},
    {'id': 'rainbowcycle_warmwhite', 'label': 'Rainbow Cycle - Warm White'},
    {'id': 'rainbowcycle_coolwhite', 'label': 'Rainbow Cycle - Cool White'},
    {'id': 'rainbowcycle_pastel', 'label': 'Rainbow Cycle - Pastel'},
    {'id': 'rainbowcycle_redblue', 'label': 'Rainbow Cycle - Red-Blue'},
    {'id': 'rainbowcycle_pinkcyan', 'label': 'Rainbow Cycle - Pink-Cyan'},
    {'id': 'rainbowcycle_gold', 'label': 'Rainbow Cycle - Gold'},
    {'id': 'rainbowcycle_neon', 'label': 'Rainbow Cycle - Neon'},
    {'id': 'rainbowcycle_candy', 'label': 'Rainbow Cycle - Candy'},
    {'id': 'rainbowcycle_mono', 'label': 'Rainbow Cycle - Mono White'},
    {'id': 'disco_rainbow', 'label': 'Disco - Rainbow'},
    {'id': 'disco_fire', 'label': 'Disco - Fire'},
    {'id': 'disco_ice', 'label': 'Disco - Ice'},
    {'id': 'disco_ocean', 'label': 'Disco - Ocean'},
    {'id': 'disco_forest', 'label': 'Disco - Forest'},
    {'id': 'disco_sunset', 'label': 'Disco - Sunset'},
    {'id': 'disco_party', 'label': 'Disco - Party'},
    {'id': 'disco_red', 'label': 'Disco - Red'},
    {'id': 'disco_green', 'label': 'Disco - Green'},
    {'id': 'disco_blue', 'label': 'Disco - Blue'},
    {'id': 'disco_purple', 'label': 'Disco - Purple'},
    {'id': 'disco_warmwhite', 'label': 'Disco - Warm White'},
    {'id': 'disco_coolwhite', 'label': 'Disco - Cool White'},
    {'id': 'disco_pastel', 'label': 'Disco - Pastel'},
    {'id': 'disco_redblue', 'label': 'Disco - Red-Blue'},
    {'id': 'disco_pinkcyan', 'label': 'Disco - Pink-Cyan'},
    {'id': 'disco_gold', 'label': 'Disco - Gold'},
    {'id': 'disco_neon', 'label': 'Disco - Neon'},
    {'id': 'disco_candy', 'label': 'Disco - Candy'},
    {'id': 'disco_mono', 'label': 'Disco - Mono White'},
    {'id': 'confetti_rainbow', 'label': 'Confetti - Rainbow'},
    {'id': 'confetti_fire', 'label': 'Confetti - Fire'},
    {'id': 'confetti_ice', 'label': 'Confetti - Ice'},
    {'id': 'confetti_ocean', 'label': 'Confetti - Ocean'},
    {'id': 'confetti_forest', 'label': 'Confetti - Forest'},
    {'id': 'confetti_sunset', 'label': 'Confetti - Sunset'},
    {'id': 'confetti_party', 'label': 'Confetti - Party'},
    {'id': 'confetti_red', 'label': 'Confetti - Red'},
    {'id': 'confetti_green', 'label': 'Confetti - Green'},
    {'id': 'confetti_blue', 'label': 'Confetti - Blue'},
    {'id': 'confetti_purple', 'label': 'Confetti - Purple'},
    {'id': 'confetti_warmwhite', 'label': 'Confetti - Warm White'},
    {'id': 'confetti_coolwhite', 'label': 'Confetti - Cool White'},
    {'id': 'confetti_pastel', 'label': 'Confetti - Pastel'},
    {'id': 'confetti_redblue', 'label': 'Confetti - Red-Blue'},
    {'id': 'confetti_pinkcyan', 'label': 'Confetti - Pink-Cyan'},
    {'id': 'confetti_gold', 'label': 'Confetti - Gold'},
    {'id': 'confetti_neon', 'label': 'Confetti - Neon'},
    {'id': 'confetti_candy', 'label': 'Confetti - Candy'},
  ];

  Widget _nexusRgbCard(bool isDark) {
    final current = ledModeList.firstWhere(
      (m) => m['id'] == ledMode,
      orElse: () => {'id': ledMode, 'label': ledMode},
    );
    return _nexusCard(isDark, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _nexusSectionTitle(isDark, 'RGB ENGINE', '${ledModeList.length} mode LED tersedia'),
      const SizedBox(height: 12),
      _TapScale(
        onTap: () => _openLedModeMenu(isDark),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 14),
          decoration: BoxDecoration(
            color: accentColor.withOpacity(.10),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accentColor.withOpacity(.35)),
          ),
          child: Row(children: [
            Icon(Icons.auto_awesome_rounded, color: accentColor, size: 18),
            const SizedBox(width: 10),
            Expanded(child: Text(current['label'] ?? ledMode,
              style: TextStyle(color: AppColors.text(isDark), fontSize: 13, fontWeight: FontWeight.w800))),
            Icon(Icons.list_rounded, color: accentColor, size: 18),
          ]),
        ),
      ),
      if (ledMode == 'custom') ..._customLedPanel(isDark),
      ..._ledSliderSection(isDark, Icons.brightness_6_rounded, 'BRIGHTNESS', ledBrightness, 0, 100, 20,
          (v) => setState(() => ledBrightness = v), sendLedBrightness),
    ]));
  }

  List<Widget> _ledDivider(bool isDark) => [
    const SizedBox(height: 14),
    Divider(color: AppColors.textFaint(isDark).withOpacity(.15), height: 1),
    const SizedBox(height: 12),
  ];

  List<Widget> _ledSliderSection(bool isDark, IconData icon, String title, int value, double min, double max,
      int divisions, ValueChanged<int> onChanged, ValueChanged<int> onChangeEnd, {List<String>? edgeLabels}) => [
    ..._ledDivider(isDark),
    Row(children: [
      Icon(icon, color: accentColor, size: 16),
      const SizedBox(width: 8),
      Text(title, style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1.4)),
      const Spacer(),
      Text('$value%', style: TextStyle(color: accentColor, fontSize: 13, fontWeight: FontWeight.w900)),
    ]),
    SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: accentColor,
        inactiveTrackColor: accentColor.withOpacity(.15),
        thumbColor: accentColor,
        overlayColor: accentColor.withOpacity(.15),
        trackHeight: 5,
      ),
      child: Slider(
        value: value.toDouble().clamp(min, max).toDouble(),
        min: min,
        max: max,
        divisions: divisions,
        label: '$value%',
        onChangeStart: (_) => _holdSlider(title, const Duration(hours: 1)),
        onChanged: (v) {
          _holdSlider(title, const Duration(hours: 1));
          onChanged(v.round());
        },
        onChangeEnd: (v) {
          _holdSlider(title, const Duration(seconds: 3));
          onChangeEnd(v.round());
        },
      ),
    ),
    if (edgeLabels != null)
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text(edgeLabels[0], style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 8)),
        Text(edgeLabels[1], style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 8)),
      ]),
  ];

  List<Widget> _customLedPanel(bool isDark) {
    final hex = customColor.value.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase();
    return [
      ..._ledDivider(isDark),
      Row(children: [
        Icon(Icons.motion_photos_on_rounded, color: accentColor, size: 16),
        const SizedBox(width: 8),
        Text('ANIMASI CUSTOM', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1.4)),
      ]),
      const SizedBox(height: 10),
      Wrap(spacing: 7, runSpacing: 7, children: _customPatterns
          .map((p) => _customPatternChip(isDark, p.$2, p.$1, p.$3))
          .toList()),
      if (customPattern != 'solid')
        ..._ledSliderSection(isDark, Icons.speed_rounded, 'KECEPATAN', ledSpeed, 1, 100, 33,
            (v) => setState(() => ledSpeed = v), sendLedSpeed, edgeLabels: const ['LAMBAT', 'CEPAT']),
      ..._ledDivider(isDark),
      Row(children: [
        Icon(Icons.palette_rounded, color: accentColor, size: 16),
        const SizedBox(width: 8),
        Text('WARNA EFEK', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9, fontWeight: FontWeight.w900, letterSpacing: 1.4)),
        const Spacer(),
        Container(
          width: 20, height: 20,
          decoration: BoxDecoration(color: customColor, shape: BoxShape.circle, border: Border.all(color: AppColors.textFaint(isDark).withOpacity(.3))),
        ),
        const SizedBox(width: 8),
        Text('#$hex', style: TextStyle(color: AppColors.text(isDark), fontSize: 11, fontWeight: FontWeight.w800)),
      ]),
      const SizedBox(height: 14),
      Center(child: _ColorWheel(
        color: customColor,
        size: 220,
        onChanged: (c) => setState(() => customColor = c),
        onChangeEnd: (c) => sendCustomColor(c),
        onDragStart: () {
          _holdSlider('wheel', const Duration(hours: 1));
          setState(() => _colorWheelDragging = true);
        },
        onDragEnd: () {
          _holdSlider('wheel', const Duration(seconds: 3));
          setState(() => _colorWheelDragging = false);
        },
      )),
      const SizedBox(height: 14),
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        _rgbValueChip(isDark, 'R', customColor.red, const Color(0xFFFF4444)),
        _rgbValueChip(isDark, 'G', customColor.green, const Color(0xFF44FF66)),
        _rgbValueChip(isDark, 'B', customColor.blue, const Color(0xFF4488FF)),
      ]),
    ];
  }

  Widget _rgbValueChip(bool isDark, String label, int value, Color tint) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(color: tint.withOpacity(.14), borderRadius: BorderRadius.circular(10), border: Border.all(color: tint.withOpacity(.4))),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Text(label, style: TextStyle(color: tint, fontSize: 10, fontWeight: FontWeight.w900)),
      const SizedBox(width: 6),
      Text('$value', style: TextStyle(color: AppColors.text(isDark), fontSize: 12, fontWeight: FontWeight.w800)),
    ]),
  );

  Widget _customPatternChip(bool isDark, String label, String pattern, IconData icon) {
    final selected = customPattern == pattern;
    return GestureDetector(
      onTap: () => sendCustomPattern(pattern),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? accentColor.withOpacity(.16) : AppColors.card(isDark),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: selected ? accentColor : accentColor.withOpacity(.14)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, color: selected ? accentColor : AppColors.textFaint(isDark), size: 15),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(color: selected ? accentColor : AppColors.text(isDark), fontSize: 9, fontWeight: FontWeight.w900)),
        ]),
      ),
    );
  }

  // Bottom sheet berisi search + list scroll semua mode (mirip menu efek
  // WLED) — tap satu item langsung kirim ke firmware lewat sendLed().
  void _openLedModeMenu(bool isDark) {
    String query = '';
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface(isDark),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final filtered = ledModeList.where((m) =>
            m['label']!.toLowerCase().contains(query.toLowerCase())).toList();
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.75,
            child: Column(children: [
              const SizedBox(height: 12),
              Container(width: 40, height: 4, decoration: BoxDecoration(color: AppColors.textFaint(isDark), borderRadius: BorderRadius.circular(4))),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: TextField(
                  onChanged: (v) => setSheetState(() => query = v),
                  style: TextStyle(color: AppColors.text(isDark)),
                  decoration: InputDecoration(
                    hintText: 'Cari mode LED...',
                    hintStyle: TextStyle(color: AppColors.textFaint(isDark)),
                    prefixIcon: Icon(Icons.search_rounded, color: AppColors.textFaint(isDark)),
                    filled: true,
                    fillColor: accentColor.withOpacity(.06),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                  ),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  itemCount: filtered.length,
                  itemBuilder: (ctx, i) {
                    final m = filtered[i];
                    final selected = ledMode == m['id'];
                    return ListTile(
                      dense: true,
                      leading: Icon(selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                        color: selected ? accentColor : AppColors.textFaint(isDark), size: 20),
                      title: Text(m['label']!, style: TextStyle(
                        color: selected ? accentColor : AppColors.text(isDark),
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w500, fontSize: 13)),
                      onTap: () {
                        sendLed(m['id']!);
                        Navigator.pop(ctx);
                      },
                    );
                  },
                ),
              ),
            ]),
          );
        });
      },
    );
  }


  Widget _nexusQuickMenu(bool isDark) => Row(children: [
    _quickTile(isDark, Icons.analytics_rounded, 'DATA', () {
      if (activeCooler == null) return _showSnack('Pilih device dulu');
      Navigator.push(context, MaterialPageRoute(builder: (_) => HistoryPage(coolerId: activeCooler!.id, coolerName: activeCooler!.nickname, accentColor: accentColor)));
    }),
    _quickTile(isDark, Icons.schedule_rounded, 'SCHEDULE', () {
      if (activeCooler == null) return _showSnack('Pilih device dulu');
      Navigator.push(context, MaterialPageRoute(builder: (_) => SchedulePage(coolerId: activeCooler!.id, accentColor: accentColor, availableVoltages: const [5,9,12,15]))).then((_) async {
        _schedules = await ScheduleService.loadAll();
      });
    }),
    _quickTile(isDark, Icons.palette_outlined, 'THEME', () => _showThemeSheet()),
  ]);

  Widget _quickTile(bool isDark, IconData icon, String label, VoidCallback onTap) => Expanded(child: _TapScale(
    onTap: onTap,
    child: _nexusCard(isDark, child: Column(children: [Icon(icon, color: accentColor, size: 22), const SizedBox(height: 7), Text(label, style: TextStyle(color: AppColors.text(isDark), fontSize: 8, fontWeight: FontWeight.w900, letterSpacing: 1))])),
  ));

  Widget _nexusConnectionActions(bool isDark) => Row(children: [
    Expanded(child: OutlinedButton.icon(onPressed: () { if (activeCooler == null) showAddCoolerDialog(); else _connectActiveCooler(); }, icon: Icon(Icons.sync_rounded, color: accentColor), label: Text('REFRESH', style: TextStyle(color: accentColor, fontSize: 10, fontWeight: FontWeight.w900)), style: OutlinedButton.styleFrom(side: BorderSide(color: accentColor.withOpacity(.4)), padding: const EdgeInsets.symmetric(vertical: 14)))),
  ]);

  Widget _nexusSectionTitle(bool isDark, String title, String subtitle) => Row(children: [
    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(title, style: TextStyle(color: AppColors.text(isDark), fontSize: 11, fontWeight: FontWeight.w900, letterSpacing: 1.4)),
      const SizedBox(height: 3), Text(subtitle, style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 8)),
    ])),
    Container(width: 7, height: 7, decoration: BoxDecoration(color: accentColor, shape: BoxShape.circle, boxShadow: [BoxShadow(color: accentColor.withOpacity(.5), blurRadius: 9)])),
  ]);

  Widget _nexusCard(bool isDark, {required Widget child, Color? accent}) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: AppColors.surface(isDark).withOpacity(.88),
      borderRadius: BorderRadius.circular(21),
      border: Border.all(color: (accent ?? accentColor).withOpacity(.14)),
      boxShadow: [BoxShadow(color: (accent ?? accentColor).withOpacity(.045), blurRadius: 24, spreadRadius: 1)],
    ),
    child: child,
  );

  void _showThemeSheet() {
    final isDark = ThemeController.isDark;
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.surface(isDark),
      showDragHandle: true,
      builder: (_) => StatefulBuilder(builder: (ctx, setSheet) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('THEME LAB', style: TextStyle(color: AppColors.text(isDark), fontSize: 20, fontWeight: FontWeight.w900)),
          const SizedBox(height: 8),
          Text('Pilih tampilan dan accent color', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 11)),
          SwitchListTile(contentPadding: EdgeInsets.zero, title: Text('Dark Mode', style: TextStyle(color: AppColors.text(isDark))), value: isDark, activeColor: accentColor, onChanged: (v) async { await ThemeController.setDark(v); if (mounted) setState(() {}); setSheet(() {}); }),
          const SizedBox(height: 8),
          Text('ACCENT COLOR', style: TextStyle(color: AppColors.textFaint(isDark), fontSize: 9, letterSpacing: 1.5)),
          const SizedBox(height: 10),
          Wrap(spacing: 11, runSpacing: 11, children: colorPalette.map((c) => GestureDetector(
            onTap: () { setState(() => accentColor = c); _saveAccentColor(c); setSheet(() {}); },
            child: CircleAvatar(radius: 18, backgroundColor: c, child: accentColor.value == c.value ? const Icon(Icons.check, color: Colors.black, size: 17) : null),
          )).toList()),
        ]),
      )),
    );
  }
}

class _NexusGridPainter extends CustomPainter {
  final Color color;
  _NexusGridPainter(this.color);
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()..color = color.withOpacity(.035)..strokeWidth = 1;
    const gap = 34.0;
    for (double x = 0; x < size.width; x += gap) canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
    for (double y = 0; y < size.height; y += gap) canvas.drawLine(Offset(0, y), Offset(size.width, y), p);
    final glow = Paint()..color = color.withOpacity(.06);
    for (int i = 0; i < 8; i++) {
      final x = (size.width / 8) * i + 10;
      final y = (size.height / 7) * ((i * 3) % 7);
      canvas.drawCircle(Offset(x, y), 1.7, glow);
    }
  }
  @override
  bool shouldRepaint(covariant _NexusGridPainter oldDelegate) => oldDelegate.color != color;
}

// ===== SHIMMER TITLE: teks dengan kilau warna gaming yang bergerak =====
// ===== bolak-balik ke kanan & kiri, seperti pantulan cahaya berjalan. =====
class _ShimmerTitle extends StatefulWidget {
  final String text;
  const _ShimmerTitle({required this.text});

  @override
  State<_ShimmerTitle> createState() => _ShimmerTitleState();
}

class _ShimmerTitleState extends State<_ShimmerTitle> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  static const _colors = [
    Color(0xFF00F5FF), // cyan
    Color(0xFFB026FF), // purple
    Color(0xFFFF2ED1), // pink
    Color(0xFF3AF7A0), // green
    Color(0xFF00F5FF), // balik ke cyan supaya loop mulus
  ];

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 2600))
      ..repeat(reverse: true); // bolak-balik kanan <-> kiri, bukan cuma satu arah
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, child) {
        // sweep bergerak dari kiri ke kanan lalu kembali (efek pantulan cahaya)
        final sweep = _ctrl.value; // 0..1..0 karena reverse:true
        return ShaderMask(
          blendMode: BlendMode.srcIn,
          shaderCallback: (bounds) {
            return LinearGradient(
              colors: _colors,
              begin: Alignment(-1.6 + sweep * 3.2, 0),
              end: Alignment(-0.6 + sweep * 3.2, 0),
              tileMode: TileMode.mirror,
            ).createShader(bounds);
          },
          child: child,
        );
      },
      child: Text(
        widget.text,
        style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: 1.2),
      ),
    );
  }
}

// ===== TAP SCALE: efek "ditekan" yang halus (scale down lalu spring back) =====
// ===== dipakai di tombol-tombol utama supaya interaksi terasa lebih smooth. =====
class _TapScale extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  const _TapScale({required this.child, this.onTap});

  @override
  State<_TapScale> createState() => _TapScaleState();
}

class _TapScaleState extends State<_TapScale> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 160));
  late final Animation<double> _scale = Tween<double>(begin: 1.0, end: 0.94)
      .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic));

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => _ctrl.forward(),
      onTapUp: (_) => _ctrl.reverse(),
      onTapCancel: () => _ctrl.reverse(),
      child: AnimatedBuilder(
        animation: _scale,
        builder: (_, child) => Transform.scale(scale: _scale.value, child: child),
        child: widget.child,
      ),
    );
  }
}

// ===== TOAST GAYA GAMING: muncul dari bawah layar dengan halus, =====
// ===== lalu pelan-pelan menghilang (fade out), dipakai oleh _showSnack. =====
class _GamingToast extends StatefulWidget {
  final String text;
  final Color color;
  final IconData icon;
  final VoidCallback onDone;
  const _GamingToast({required this.text, required this.color, required this.icon, required this.onDone});

  @override
  State<_GamingToast> createState() => _GamingToastState();
}

class _GamingToastState extends State<_GamingToast> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<Offset> _slide;
  late final Animation<double> _fade;

  static const _inMs = 450;
  static const _holdMs = 1800;
  static const _outMs = 1400;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: _inMs + _holdMs + _outMs));
    _slide = TweenSequence<Offset>([
      TweenSequenceItem(tween: Tween(begin: const Offset(0, 1.4), end: Offset.zero).chain(CurveTween(curve: Curves.easeOutCubic)), weight: _inMs.toDouble()),
      TweenSequenceItem(tween: ConstantTween(Offset.zero), weight: (_holdMs + _outMs).toDouble()),
    ]).animate(_ctrl);
    _fade = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 0.0, end: 1.0).chain(CurveTween(curve: Curves.easeOut)), weight: _inMs.toDouble()),
      TweenSequenceItem(tween: ConstantTween(1.0), weight: _holdMs.toDouble()),
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.0).chain(CurveTween(curve: Curves.easeInOutCubic)), weight: _outMs.toDouble()),
    ]).animate(_ctrl);
    _ctrl.forward().whenComplete(() {
      if (mounted) widget.onDone();
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 16,
      right: 16,
      bottom: 24,
      child: SafeArea(
        top: false,
        child: SlideTransition(
          position: _slide,
          child: FadeTransition(
            opacity: _fade,
            child: Material(
              color: Colors.transparent,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                decoration: BoxDecoration(
                  color: const Color(0xFF0B1220).withOpacity(.96),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: widget.color.withOpacity(.55), width: 1.3),
                  boxShadow: [
                    BoxShadow(color: widget.color.withOpacity(.35), blurRadius: 22, spreadRadius: 1),
                  ],
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(widget.icon, color: widget.color, size: 19),
                  const SizedBox(width: 10),
                  Flexible(child: Text(widget.text, style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w700))),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ===== MARQUEE: teks/konten berjalan terus-menerus ke kiri, muncul lagi =====
// ===== dari kanan (looping), dipakai oleh _nexusTicker di atas. =====
class _RunningMarquee extends StatefulWidget {
  final Widget child;
  final double speedPxPerSecond;
  final double gap;
  const _RunningMarquee({required this.child, this.speedPxPerSecond = 40, this.gap = 24});

  @override
  State<_RunningMarquee> createState() => _RunningMarqueeState();
}

class _RunningMarqueeState extends State<_RunningMarquee> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _lastElapsed = Duration.zero;
  double _offset = 0;
  double _contentWidth = 0;
  bool _measured = false;
  final GlobalKey _measureKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  void _measure() {
    final box = _measureKey.currentContext?.findRenderObject() as RenderBox?;
    if (box != null && mounted) {
      setState(() {
        _contentWidth = box.size.width;
        _measured = true;
      });
    }
  }

  void _onTick(Duration elapsed) {
    if (!_measured || _contentWidth <= 0) {
      _lastElapsed = elapsed;
      return;
    }
    final dt = (elapsed - _lastElapsed).inMicroseconds / 1000000.0;
    _lastElapsed = elapsed;
    final loopWidth = _contentWidth + widget.gap;
    double next = _offset - (widget.speedPxPerSecond * dt);
    if (next <= -loopWidth) next += loopWidth;
    setState(() => _offset = next);
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_measured) {
      // Bug lama: Container ini kena tight-constraint selebar bar ticker
      // (bukan selebar asli kontennya), jadi _contentWidth yang terukur
      // salah -> titik "nyambung ulang" meleset -> keliatan loncat tiap
      // 1 putaran. IntrinsicWidth memaksa pengukuran pakai lebar ASLI
      // konten, lepas dari constraint parent.
      return Opacity(
        opacity: 0,
        child: IntrinsicWidth(
          child: Container(key: _measureKey, child: widget.child),
        ),
      );
    }
    return ClipRect(
      child: UnconstrainedBox(
        alignment: Alignment.centerLeft,
        clipBehavior: Clip.none,
        child: Transform.translate(
          offset: Offset(_offset, 0),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            widget.child,
            SizedBox(width: widget.gap),
            widget.child, // salinan kedua -> transisi loop terlihat nyambung/mulus
            SizedBox(width: widget.gap),
          ]),
        ),
      ),
    );
  }
}
