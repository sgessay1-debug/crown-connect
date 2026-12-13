import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ── CROWN CONNECT ──────────────────────────────────────────────
// MP913i (ZuoDun car lock) replacement controller.
//   Service FFE0 / Write FFE4 / Notify FFE9 / CCCD 2902
//   Frame: 0xCD, <type>, <payload...>, <checksum = sum(prev)&0xFF>
//   Login   0x0A: CD 0A <autoUnlock 0/1> <6-byte pwd> <sum>
//   Control 0x0D: CD 0D <cmd> <sum>   cmd C1=lock C2=unlock
// ───────────────────────────────────────────────────────────────

const String kTargetName = 'MP913';

// ── Design tokens (최종안: B 구성 + B2 웜 샌드) ──
const Color kBg = Color(0xFFF6F1EA);
const Color kCard = Color(0xFFFFFDF9);
const Color kInk = Color(0xFF2B2620);
const Color kMuted = Color(0xFF7A6E60);
const Color kAccent = Color(0xFFE9A65C);
const Color kChip = Color(0xFFF3EADC);
const Color kChipText = Color(0xFF6E5634);
const Color kDivider = Color(0xFFEFE6D8);
const Color kOkBg = Color(0xFFE7F2EA);
const Color kOk = Color(0xFF2F6B45);
const Color kWarn = Color(0xFFB5452F);
const Color kCarLine = Color(0xFFB8A58C);
final Guid kSvc = Guid('0000FFE0-0000-1000-8000-00805f9b34fb');
final Guid kWrite = Guid('0000FFE4-0000-1000-8000-00805f9b34fb');
final Guid kNotify = Guid('0000FFE9-0000-1000-8000-00805f9b34fb');
const int cmdLock = 0xC1;
const int cmdUnlock = 0xC2;

// Rough RSSI<->distance model (BLE, very approximate).
// RSSI(d) = txPower - 10*n*log10(d), txPower≈-59dBm @1m, n≈2.5
int distanceToRssi(double meters) {
  if (meters < 1) meters = 1;
  return (-59 - 25 * (log(meters) / ln10)).round();
}

List<int> _withChecksum(List<int> body) {
  int s = 0;
  for (final b in body) s = (s + b) & 0xFF;
  return [...body, s];
}

List<int> buildLoginPacket(String pwd, {bool autoUnlock = false}) {
  final p = pwd.codeUnits.take(6).toList();
  while (p.length < 6) p.add(0x30);
  return _withChecksum([0xCD, 0x0A, autoUnlock ? 1 : 0, ...p]);
}

List<int> buildControlPacket(int cmd) => _withChecksum([0xCD, 0x0D, cmd]);

// AutoLock 0x0F: CD 0F <1/0> <sum> — module locks by itself when the phone leaves
List<int> buildAutoLockPacket(bool on) => _withChecksum([0xCD, 0x0F, on ? 1 : 0]);

/// Reads the signing profile (embedded.mobileprovision) bundled by Sideloadly
/// and returns its expiration date, or null if not found.
DateTime? readSigningExpiry() {
  try {
    final appDir = File(Platform.resolvedExecutable).parent;
    final f = File('${appDir.path}/embedded.mobileprovision');
    if (!f.existsSync()) return null;
    final text = latin1.decode(f.readAsBytesSync(), allowInvalid: true);
    final m = RegExp(r'<key>ExpirationDate</key>\s*<date>([^<]+)</date>').firstMatch(text);
    if (m == null) return null;
    return DateTime.parse(m.group(1)!).toLocal();
  } catch (_) {
    return null;
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterBluePlus.setLogLevel(LogLevel.none);
  // Let iOS relaunch/restore us for Bluetooth events while in background.
  await FlutterBluePlus.setOptions(restoreState: true);
  runApp(const CrownConnectApp());
}

class CrownConnectApp extends StatelessWidget {
  const CrownConnectApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'CROWN CONNECT',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          brightness: Brightness.light,
          scaffoldBackgroundColor: kBg,
          colorScheme: ColorScheme.fromSeed(seedColor: kAccent, primary: kInk, surface: kCard),
          sliderTheme: const SliderThemeData(activeTrackColor: kAccent, thumbColor: kAccent, inactiveTrackColor: kChip),
          switchTheme: SwitchThemeData(
            thumbColor: WidgetStateProperty.all(Colors.white),
            trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? kAccent : const Color(0xFFDDD3C4)),
            trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
          ),
        ),
        home: const HomePage(),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final Map<String, ScanResult> _found = {};
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _notifySub;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _write;
  BluetoothCharacteristic? _notify;

  bool _scanning = false;
  bool _connected = false;
  bool _busy = false;
  String _status = '준비됨';

  final TextEditingController _pwdCtrl = TextEditingController(text: '000000');
  String get _password => _pwdCtrl.text.trim().isEmpty ? '000000' : _pwdCtrl.text.trim();

  // persisted settings
  bool _autoMode = false;
  double _distanceM = 5; // target distance in meters
  String? _savedDeviceId;
  bool _keepAlive = true; // auto-reconnect

  // proximity runtime
  int? _rssi;
  final List<int> _rssiBuf = [];
  bool _isUnlockedByProximity = false;
  int _rssiGen = 0; // cancels the running RSSI loop
  bool _linkBusy = false;
  DateTime? _signExpiry;
  bool? _locked; // last command sent: true=locked, false=unlocked
  bool _inBackground = false;
  final List<String> _log = []; // 최근 기록 (자동 연결·해제 확인용)

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _signExpiry = readSigningExpiry();
    _load();
    _scanSub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        final n = r.device.platformName.toUpperCase();
        final adv = r.advertisementData.advName.toUpperCase();
        if (n.contains(kTargetName) || adv.contains(kTargetName)) {
          _found[r.device.remoteId.str] = r;
        }
      }
      if (mounted) setState(() {});
    }, onError: (e) => _set('검색 오류: $e'));
  }

  Future<void> _load() async {
    final sp = await SharedPreferences.getInstance();
    setState(() {
      _pwdCtrl.text = sp.getString('pwd') ?? '000000';
      _autoMode = sp.getBool('autoMode') ?? false;
      _distanceM = sp.getDouble('distanceM') ?? 5;
      _savedDeviceId = sp.getString('deviceId');
      _keepAlive = sp.getBool('keepAlive') ?? true;
      _log..clear()..addAll(sp.getStringList('log') ?? []);
    });
    // auto-reconnect to the saved module on launch
    if (_savedDeviceId != null) {
      _set('저장된 모듈에 자동 연결 대기 중… (차 근처에 가면 연결됩니다)');
      _connectDevice(BluetoothDevice.fromId(_savedDeviceId!), silent: true);
    }
  }

  Future<void> _save() async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('pwd', _password);
    await sp.setBool('autoMode', _autoMode);
    await sp.setDouble('distanceM', _distanceM);
    await sp.setBool('keepAlive', _keepAlive);
    if (_savedDeviceId != null) await sp.setString('deviceId', _savedDeviceId!);
  }

  void _set(String s) {
    if (mounted) setState(() => _status = s);
  }

  int get _unlockRssi => distanceToRssi(_distanceM);
  int get _lockRssi => distanceToRssi(_distanceM) - 8; // farther → lock (hysteresis)

  Future<void> _scan() async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        _set('이 기기는 블루투스 LE를 지원하지 않습니다.');
        return;
      }
      if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
        _set('블루투스를 켠 뒤 다시 검색하세요.');
        return;
      }
      setState(() {
        _found.clear();
        _scanning = true;
        _status = 'MP913i 검색 중…';
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(seconds: 10));
      if (mounted) {
        setState(() {
          _scanning = false;
          _status = _found.isEmpty ? 'MP913i를 찾지 못했습니다. 모듈 전원을 확인하세요.' : '검색 완료.';
        });
      }
    } catch (e) {
      setState(() {
        _scanning = false;
        _status = '검색 실패: $e';
      });
    }
  }

  Future<void> _connect(BluetoothDevice device) => _connectDevice(device, silent: false);

  /// Starts a connection. With "연결 유지" on, iOS keeps a pending
  /// connection (auto-reconnect) and wakes this app in the background
  /// as soon as the module comes into range — no Dart timers needed.
  Future<void> _connectDevice(BluetoothDevice device, {required bool silent}) async {
    if (!silent) setState(() { _busy = true; _status = '연결 중…'; });
    _device = device;
    await _connSub?.cancel();
    _connSub = device.connectionState.listen((s) {
      if (s == BluetoothConnectionState.connected) {
        _onLinkUp(device);
      } else if (s == BluetoothConnectionState.disconnected) {
        if (_connected) _addLog('연결 끊김 (멀어짐)');
        _rssiGen++;
        // Android: FBP does not re-issue auto-connect by itself, so ask again.
        if (Platform.isAndroid && _connected && _keepAlive && _savedDeviceId != null) {
          device.connect(license: License.free, autoConnect: true, mtu: null).catchError((_) {});
        }
        _isUnlockedByProximity = false;
        if (mounted) {
          setState(() {
            _connected = false;
            _write = null;
            _notify = null;
            _rssi = null;
            _status = _keepAlive ? '연결 끊김 — 차에 가까워지면 자동 재연결' : '연결 끊김';
          });
        }
      }
    });
    try {
      if (Platform.isAndroid && !silent) {
        // Android: autoConnect is very slow for a first connection, so connect directly.
        try {
          await device.connect(license: License.free, timeout: const Duration(seconds: 15), autoConnect: false);
        } catch (e) {
          if (!_keepAlive) rethrow;
          await device.connect(license: License.free, autoConnect: true, mtu: null);
          if (mounted) setState(() { _busy = false; _status = '연결 대기 중… (모듈 범위 안이면 곧 연결됩니다)'; });
        }
      } else if (_keepAlive) {
        // pending connection, never times out; re-issued after each disconnect
        await device.connect(license: License.free, autoConnect: true, mtu: null);
        if (!silent && mounted) setState(() { _busy = false; _status = '연결 대기 중… (모듈 범위 안이면 곧 연결됩니다)'; });
      } else {
        await device.connect(license: License.free, timeout: const Duration(seconds: 15), autoConnect: false);
      }
    } catch (e) {
      if (mounted) setState(() { _busy = false; if (!silent) _status = '연결 실패: $e'; });
    }
  }

  /// Runs on every (re)connection — also when iOS wakes the app in background.
  Future<void> _onLinkUp(BluetoothDevice device) async {
    if (_linkBusy) return;
    _linkBusy = true;
    try {
      final services = await device.discoverServices();
      BluetoothService? svc;
      for (final s in services) if (s.uuid == kSvc) svc = s;
      svc ??= services.firstWhere(
        (s) => s.characteristics.any((c) => c.uuid == kWrite),
        orElse: () => services.first,
      );
      for (final c in svc.characteristics) {
        if (c.uuid == kWrite) _write = c;
        if (c.uuid == kNotify) _notify = c;
      }
      if (_notify != null) {
        await _notify!.setNotifyValue(true);
        await _notifySub?.cancel();
        _notifySub = _notify!.lastValueStream.listen((v) {});
      }

      // Login. With auto mode the module's own auto-unlock flag is set,
      // and the module's auto-lock is switched on so it locks by itself
      // when the phone goes out of range (works even if the app is asleep).
      await _send(buildLoginPacket(_password, autoUnlock: _autoMode));
      await Future.delayed(const Duration(milliseconds: 300));
      await _send(buildAutoLockPacket(_autoMode));

      _savedDeviceId = device.remoteId.str;
      await _save();

      if (mounted) {
        setState(() {
          _busy = false;
          _connected = true;
          _status = _write == null ? '연결됨 (쓰기 통로를 찾지 못함)' : '연결·로그인 완료.';
        });
      } else {
        _connected = true;
      }
      _addLog(_inBackground ? '자동 재연결 (백그라운드)' : '연결됨');
      if (_autoMode) _startProximity();
    } catch (e) {
      if (mounted) setState(() { _busy = false; _status = '로그인 실패: $e'; });
    } finally {
      _linkBusy = false;
    }
  }

  Future<void> _send(List<int> bytes) async {
    final w = _write;
    if (w == null) { _set('쓰기 통로가 없습니다.'); return; }
    final wor = w.properties.writeWithoutResponse && !w.properties.write;
    await w.write(bytes, withoutResponse: wor);
  }

  Future<void> _lock() async { HapticFeedback.mediumImpact(); await _send(buildControlPacket(cmdLock)); if (mounted) setState(() { _locked = true; _status = '잠금 명령 전송'; }); }
  Future<void> _unlock() async { HapticFeedback.mediumImpact(); await _send(buildControlPacket(cmdUnlock)); if (mounted) setState(() { _locked = false; _status = '잠금해제 명령 전송'; }); }

  Future<void> _disconnect() async {
    _keepAlive = false;
    _rssiGen++;
    await _save();
    try { await _device?.disconnect(); } catch (_) {}
    if (mounted) setState(() { _connected = false; _write = null; _notify = null; _status = '연결 끊김'; });
  }

  void _forget() async {
    _savedDeviceId = null;
    final sp = await SharedPreferences.getInstance();
    await sp.remove('deviceId');
    await _disconnect();
  }

  /// RSSI loop driven by Bluetooth replies (not by a periodic Timer),
  /// so it keeps running as long as iOS keeps the BLE link alive.
  /// RSSI loop driven by Bluetooth replies.
  /// In the background no Dart timer is used: each readRssi reply is a
  /// Bluetooth event that keeps iOS running the app, so the loop goes on
  /// with the phone in a pocket until the car is unlocked (or 3 minutes pass).
  void _startProximity() {
    final gen = ++_rssiGen;
    _rssiBuf.clear();
    final started = DateTime.now();
    () async {
      while (gen == _rssiGen && _autoMode) {
        final d = _device;
        if (d == null || !d.isConnected) break;
        try {
          final r = await d.readRssi();
          _rssiBuf.add(r);
          if (_rssiBuf.length > 4) _rssiBuf.removeAt(0);
          final avg = _rssiBuf.reduce((a, b) => a + b) ~/ _rssiBuf.length;
          if (mounted && !_inBackground) setState(() => _rssi = avg);
          if (avg >= _unlockRssi && !_isUnlockedByProximity) {
            _isUnlockedByProximity = true;
            await _unlock();
            _addLog('근접 해제${_inBackground ? ' (주머니 속)' : ''} · $avg dBm');
          } else if (avg <= _lockRssi && _isUnlockedByProximity) {
            _isUnlockedByProximity = false;
            await _lock();
            _addLog('멀어짐 잠금 · $avg dBm');
          }
        } catch (_) {}
        if (_inBackground) {
          // Background: done once unlocked (the module locks by itself when we leave),
          // and give up after 3 minutes to save battery.
          if (_isUnlockedByProximity) break;
          if (DateTime.now().difference(started).inMinutes >= 3) {
            _addLog('3분 동안 가까워지지 않아 대기 종료');
            break;
          }
          await Future<void>.value(); // no timer: next read starts right away
        } else {
          await Future.delayed(const Duration(milliseconds: 1500));
        }
      }
    }();
  }

  Future<void> _addLog(String msg) async {
    final now = DateTime.now();
    final t = '${now.month}/${now.day} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    _log.insert(0, '$t  $msg');
    if (_log.length > 8) _log.removeLast();
    if (mounted && !_inBackground) setState(() {});
    final sp = await SharedPreferences.getInstance();
    await sp.setStringList('log', _log);
  }

  void _toggleAuto(bool on) {
    setState(() => _autoMode = on);
    _save();
    if (_connected) {
      _send(buildAutoLockPacket(on));
      // re-login so the module's auto-unlock flag follows the switch
      _send(buildLoginPacket(_password, autoUnlock: on));
    }
    if (on && _connected) {
      _startProximity();
    } else {
      _rssiGen++;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _inBackground = state != AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      // Sideloadly may have re-signed the app in the meantime
      setState(() => _signExpiry = readSigningExpiry());
      if (_connected && _autoMode) _startProximity();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scanSub?.cancel();
    _connSub?.cancel();
    _notifySub?.cancel();
    _rssiGen++;
    _pwdCtrl.dispose();
    super.dispose();
  }

  String _distLabel(double m) => m <= 5 ? '약 5 m (가까이)' : m >= 10 ? '약 10 m (멀리)' : '약 ${m.round()} m';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          children: [
            _header(),
            const SizedBox(height: 16),
            _statusCard(),
            const SizedBox(height: 16),
            if (_connected) ...[
              _controlButtons(),
              const SizedBox(height: 16),
              _settingsCard(),
              Center(
                child: TextButton(
                  onPressed: _forget,
                  child: const Text('이 모듈 잊기', style: TextStyle(color: kMuted)),
                ),
              ),
            ] else
              _setupCard(),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                Platform.isIOS
                    ? '홈 화면으로 나가도 차에 다가가면 자동으로 연결·해제되고, 멀어지면 모듈이 스스로 잠급니다. 앱 전환 화면에서 위로 밀어 강제 종료하면 iOS가 감시를 멈추니 종료하지 마세요.'
                    : '앱을 켜 두거나 백그라운드에 두면 차에 다가갈 때 자동으로 연결·해제되고, 멀어지면 모듈이 스스로 잠급니다. 최근 앱 목록에서 앱을 지우면 감시가 멈춥니다.',
                style: const TextStyle(color: kMuted, fontSize: 11, height: 1.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 상단: 인사 + 연결 상태 배지 ──
  Widget _header() {
    final waiting = !_connected && _savedDeviceId != null && _keepAlive;
    final (bg, fg, label) = _connected
        ? (kOkBg, kOk, '연결됨')
        : waiting
            ? (kChip, kChipText, '연결 대기')
            : (const Color(0xFFEDE7DE), kMuted, '연결 안 됨');
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('CROWN CONNECT', style: TextStyle(fontSize: 12, color: kMuted, letterSpacing: 1.5)),
            SizedBox(height: 2),
            Text('내 차', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800, color: kInk)),
          ],
        ),
        Row(
          children: [
            if (_connected)
              TextButton(
                onPressed: _busy ? null : _disconnect,
                child: const Text('끊기', style: TextStyle(color: kMuted, fontSize: 13)),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
              child: Row(children: [
                Container(width: 7, height: 7, decoration: BoxDecoration(color: fg, shape: BoxShape.circle)),
                const SizedBox(width: 6),
                Text(label, style: TextStyle(color: fg, fontSize: 12, fontWeight: FontWeight.w700)),
              ]),
            ),
          ],
        ),
      ],
    );
  }

  // ── 상태 카드: 잠김/열림 + 차 그림 + 서명 만료 ──
  Widget _statusCard() {
    final String title;
    final String sub;
    if (!_connected) {
      title = _savedDeviceId != null ? '연결 대기 중' : '모듈 연결 필요';
      sub = _status;
    } else {
      title = _locked == null ? '연결됨' : (_locked! ? '잠김' : '열림');
      final dist = _rssi == null ? '' : '약 ${_rssiToMeters(_rssi!).toStringAsFixed(0)} m 거리 · ';
      sub = '$dist${_signalLabel()}';
    }
    final icon = (_locked ?? true) ? Icons.lock_outline_rounded : Icons.lock_open_rounded;
    return Container(
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: kCard,
        borderRadius: BorderRadius.circular(28),
        boxShadow: const [BoxShadow(color: Color(0x14503C1E), blurRadius: 30, offset: Offset(0, 8))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('현재 상태', style: TextStyle(fontSize: 13, color: kMuted)),
                    const SizedBox(height: 4),
                    Text(title, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800, color: kInk)),
                    const SizedBox(height: 4),
                    Text(sub, style: const TextStyle(fontSize: 13, color: kMuted)),
                  ],
                ),
              ),
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(color: kChip, borderRadius: BorderRadius.circular(20)),
                child: Icon(icon, size: 30, color: kInk),
              ),
            ],
          ),
          const SizedBox(height: 16),
          AspectRatio(aspectRatio: 346 / 96, child: CustomPaint(painter: _CarPainter())),
          if (Platform.isIOS) ...[
            const SizedBox(height: 16),
            _signingRow(),
          ],
        ],
      ),
    );
  }

  double _rssiToMeters(int rssi) => pow(10, (-59 - rssi) / 25).toDouble().clamp(1, 30).toDouble();

  String _signalLabel() {
    final r = _rssi;
    if (r == null) return '신호 확인 중';
    if (r >= -65) return '신호 양호';
    if (r >= -80) return '신호 보통';
    return '신호 약함';
  }

  Widget _signingRow() {
    final exp = _signExpiry;
    if (exp == null) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(color: kChip, borderRadius: BorderRadius.circular(16)),
        child: const Text('서명 만료일 확인 불가', style: TextStyle(fontSize: 13, color: kChipText)),
      );
    }
    final left = exp.difference(DateTime.now());
    final expired = left.isNegative;
    final soon = !expired && left.inHours < 48;
    final fg = expired || soon ? kWarn : kChipText;
    final txt = expired ? '서명 만료됨 · Sideloadly로 다시 설치' : '서명 만료까지 ${left.inDays}일 ${left.inHours % 24}시간';
    final when = '${exp.month}/${exp.day} ${exp.hour.toString().padLeft(2, '0')}:${exp.minute.toString().padLeft(2, '0')}';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: expired || soon ? const Color(0xFFF8E3DC) : kChip,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Expanded(child: Text(txt, style: TextStyle(fontSize: 13, color: fg, fontWeight: FontWeight.w700))),
          if (!expired) Text(when, style: TextStyle(fontSize: 12, color: fg)),
        ],
      ),
    );
  }

  // ── 잠금 / 잠금해제 버튼 ──
  Widget _controlButtons() {
    final enabled = !_busy && _write != null;
    return Row(
      children: [
        Expanded(
          child: _BigButton(
            icon: Icons.lock_outline_rounded,
            label: '잠금',
            bg: kInk,
            fg: kBg,
            onTap: enabled ? _lock : null,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _BigButton(
            icon: Icons.lock_open_rounded,
            label: '잠금해제',
            bg: kAccent,
            fg: kInk,
            onTap: enabled ? _unlock : null,
          ),
        ),
      ],
    );
  }

  // ── 설정 카드: 근접 자동 / 거리 / 연결 유지 ──
  Widget _settingsCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
      decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(22)),
      child: Column(
        children: [
          _switchRow(
            title: '근접 자동',
            sub: _autoMode ? '작동 거리 ${_distanceM.round()} m' : '다가가면 해제 · 멀어지면 잠금',
            value: _autoMode,
            onChanged: _toggleAuto,
          ),
          if (_autoMode) ...[
            const Divider(height: 1, color: kDivider),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(children: [
                _preset('5 m', 5),
                const SizedBox(width: 8),
                _preset('7 m', 7),
                const SizedBox(width: 8),
                _preset('10 m', 10),
              ]),
            ),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(trackHeight: 4),
              child: Slider(
                min: 2,
                max: 15,
                divisions: 13,
                value: _distanceM,
                label: '${_distanceM.round()} m',
                onChanged: (v) => setState(() => _distanceM = v),
                onChangeEnd: (v) { _save(); if (_connected && _autoMode) _startProximity(); },
              ),
            ),
            if (_rssi != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text('신호 $_rssi dBm · 해제 기준 $_unlockRssi · 잠금 기준 $_lockRssi',
                    style: const TextStyle(color: kMuted, fontSize: 11)),
              ),
          ],
          const Divider(height: 1, color: kDivider),
          _switchRow(
            title: '연결 유지',
            sub: '가까워지면 자동 재연결',
            value: _keepAlive,
            onChanged: (v) {
              setState(() => _keepAlive = v);
              _save();
              if (v && !_connected && _savedDeviceId != null) {
                _connectDevice(BluetoothDevice.fromId(_savedDeviceId!), silent: true);
              }
            },
          ),
          if (_log.isNotEmpty) ...[
            const Divider(height: 1, color: kDivider),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('최근 기록', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: kInk)),
                  const SizedBox(height: 6),
                  for (final l in _log)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: Text(l, style: const TextStyle(fontSize: 12, color: kMuted)),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _switchRow({required String title, required String sub, required bool value, required ValueChanged<bool> onChanged}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: kInk)),
                const SizedBox(height: 2),
                Text(sub, style: const TextStyle(fontSize: 12, color: kMuted)),
              ],
            ),
          ),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }

  Widget _preset(String label, double m) {
    final selected = _distanceM.round() == m.round();
    return Expanded(
      child: Material(
        color: selected ? kInk : kChip,
        borderRadius: BorderRadius.circular(999),
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: () {
            HapticFeedback.selectionClick();
            setState(() => _distanceM = m);
            _save();
            if (_connected && _autoMode) _startProximity();
          },
          child: SizedBox(
            height: 40,
            child: Center(
              child: Text(label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? kBg : const Color(0xFF4A4036),
                  )),
            ),
          ),
        ),
      ),
    );
  }

  // ── 연결 전: 비밀번호 + 검색 + 검색 결과 ──
  Widget _setupCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(color: kCard, borderRadius: BorderRadius.circular(22)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('모듈 연결', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: kInk)),
          const SizedBox(height: 14),
          TextField(
            controller: _pwdCtrl,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 6,
            onChanged: (_) => _save(),
            decoration: InputDecoration(
              labelText: '비밀번호 (6자리)',
              helperText: '이 기기에만 저장됩니다',
              filled: true,
              fillColor: kBg,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: kAccent,
                foregroundColor: kInk,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
              onPressed: (_scanning || _busy) ? null : _scan,
              icon: const Icon(Icons.bluetooth_searching_rounded),
              label: Text(_scanning ? '검색 중…' : 'MP913i 검색'),
            ),
          ),
          for (final r in _found.values) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
              decoration: BoxDecoration(color: kBg, borderRadius: BorderRadius.circular(16)),
              child: Row(
                children: [
                  const Icon(Icons.bluetooth_rounded, color: kChipText),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(r.device.platformName.isEmpty ? r.advertisementData.advName : r.device.platformName,
                            style: const TextStyle(fontWeight: FontWeight.w700, color: kInk)),
                        Text('신호 ${r.rssi} dBm', style: const TextStyle(fontSize: 12, color: kMuted)),
                      ],
                    ),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: kInk, foregroundColor: kBg),
                    onPressed: _busy ? null : () => _connect(r.device),
                    child: const Text('연결'),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _BigButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color bg;
  final Color fg;
  final VoidCallback? onTap;
  const _BigButton({required this.icon, required this.label, required this.bg, required this.fg, this.onTap});
  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    return Material(
      color: disabled ? const Color(0xFFE4DCCF) : bg,
      borderRadius: BorderRadius.circular(22),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: onTap,
        child: SizedBox(
          height: 92,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 24, color: disabled ? kMuted : fg),
              const SizedBox(width: 10),
              Text(label, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: disabled ? kMuted : fg)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 디자인 시안의 자동차 옆모습 선 그림 (viewBox 346×96)
class _CarPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 346, sy = size.height / 96;
    canvas.save();
    canvas.scale(sx, sy);
    final stroke = Paint()
      ..color = kCarLine
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final body = Path()
      ..moveTo(20, 70)
      ..lineTo(326, 70)
      ..moveTo(40, 70)
      ..cubicTo(40, 58, 48, 50, 60, 50)
      ..lineTo(100, 50)
      ..lineTo(134, 26)
      ..lineTo(230, 26)
      ..lineTo(270, 50)
      ..lineTo(306, 50)
      ..cubicTo(316, 50, 324, 58, 324, 70);
    final windows = Path()
      ..moveTo(140, 30)
      ..lineTo(118, 50)
      ..lineTo(188, 50)
      ..lineTo(188, 30)
      ..close()
      ..moveTo(196, 30)
      ..lineTo(196, 50)
      ..lineTo(272, 50)
      ..lineTo(242, 30)
      ..close();
    canvas.drawPath(body, stroke);
    canvas.drawPath(windows, stroke);
    final fill = Paint()..color = kCard;
    for (final cx in [86.0, 262.0]) {
      canvas.drawCircle(Offset(cx, 72), 14, fill);
      canvas.drawCircle(Offset(cx, 72), 14, stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
