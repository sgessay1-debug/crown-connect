import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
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
        theme: ThemeData(colorSchemeSeed: const Color(0xFF00AFCB), useMaterial3: true),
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
        _rssiGen++;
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
      if (_keepAlive) {
        // pending connection, never times out; FBP re-issues it after each disconnect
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

  Future<void> _lock() async { await _send(buildControlPacket(cmdLock)); _set('잠금 명령 전송'); }
  Future<void> _unlock() async { await _send(buildControlPacket(cmdUnlock)); _set('잠금해제 명령 전송'); }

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
  void _startProximity() {
    final gen = ++_rssiGen;
    _rssiBuf.clear();
    () async {
      while (gen == _rssiGen && _autoMode) {
        final d = _device;
        if (d == null || !d.isConnected) break;
        try {
          final r = await d.readRssi();
          _rssiBuf.add(r);
          if (_rssiBuf.length > 4) _rssiBuf.removeAt(0);
          final avg = _rssiBuf.reduce((a, b) => a + b) ~/ _rssiBuf.length;
          if (mounted) setState(() => _rssi = avg);
          if (avg >= _unlockRssi && !_isUnlockedByProximity) {
            _isUnlockedByProximity = true;
            await _unlock();
          } else if (avg <= _lockRssi && _isUnlockedByProximity) {
            _isUnlockedByProximity = false;
            await _lock();
          }
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 1500));
      }
    }();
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
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('CROWN CONNECT'),
            Text('MP913i 차량 제어', style: TextStyle(fontSize: 12)),
          ],
        ),
        actions: [
          if (_connected)
            TextButton(onPressed: _busy ? null : _disconnect, child: const Text('연결 끊기')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('상태', style: TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 8),
                  Text(_status),
                  const SizedBox(height: 8),
                  _signingRow(),
                  if (_rssi != null) ...[
                    const SizedBox(height: 4),
                    Text('신호: $_rssi dBm (해제 기준 $_unlockRssi · 잠금 기준 $_lockRssi)',
                        style: const TextStyle(color: Colors.grey, fontSize: 12)),
                  ],
                  const SizedBox(height: 12),
                  if (!_connected) ...[
                    TextField(
                      controller: _pwdCtrl,
                      keyboardType: TextInputType.number,
                      obscureText: true,
                      maxLength: 6,
                      onChanged: (_) => _save(),
                      decoration: const InputDecoration(
                        labelText: '비밀번호 (6자리)',
                        helperText: '이 기기에만 저장됩니다',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 4),
                    FilledButton.icon(
                      onPressed: (_scanning || _busy) ? null : _scan,
                      icon: const Icon(Icons.bluetooth_searching),
                      label: Text(_scanning ? '검색 중…' : 'MP913i 검색'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_connected) ...[
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(child: _BigButton(icon: Icons.lock_outline, label: '잠금', color: Colors.indigo, onTap: _busy ? null : _lock)),
                const SizedBox(width: 12),
                Expanded(child: _BigButton(icon: Icons.lock_open_outlined, label: '잠금해제', color: Colors.teal, onTap: _busy ? null : _unlock)),
              ],
            ),
            const SizedBox(height: 16),
            Card(
              child: Column(
                children: [
                  SwitchListTile(
                    title: const Text('근접 자동 잠금·해제'),
                    subtitle: const Text('다가가면 해제, 멀어지면 잠금'),
                    value: _autoMode,
                    onChanged: _toggleAuto,
                  ),
                  if (_autoMode) ...[
                    const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('작동 거리'),
                          Text(_distLabel(_distanceM), style: const TextStyle(fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ),
                    Row(
                      children: [
                        _preset('5 m', 5),
                        _preset('7 m', 7),
                        _preset('10 m', 10),
                      ],
                    ),
                    Slider(
                      min: 2,
                      max: 15,
                      divisions: 13,
                      value: _distanceM,
                      label: '${_distanceM.round()} m',
                      onChanged: (v) => setState(() => _distanceM = v),
                      onChangeEnd: (v) { _save(); if (_connected && _autoMode) _startProximity(); },
                    ),
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Text(
                        '거리는 전파 세기로 추정하므로 환경에 따라 오차가 있습니다. 실제로 테스트하며 값을 맞추세요.',
                        style: TextStyle(color: Colors.grey, fontSize: 11),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 8),
            Card(
              child: SwitchListTile(
                title: const Text('연결 유지 (자동 재연결)'),
                subtitle: const Text('연결이 끊기면 자동으로 다시 연결'),
                value: _keepAlive,
                onChanged: (v) {
                  setState(() => _keepAlive = v);
                  _save();
                  if (v && !_connected && _savedDeviceId != null) {
                    _connectDevice(BluetoothDevice.fromId(_savedDeviceId!), silent: true);
                  }
                },
              ),
            ),
            TextButton(onPressed: _forget, child: const Text('이 모듈 잊기')),
          ],
          if (!_connected && _found.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text('검색된 장치', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            ..._found.values.map((r) => Card(
                  child: ListTile(
                    leading: const Icon(Icons.bluetooth),
                    title: Text(r.device.platformName.isEmpty ? r.advertisementData.advName : r.device.platformName),
                    subtitle: Text('${r.device.remoteId.str}\n신호: ${r.rssi} dBm'),
                    isThreeLine: true,
                    trailing: FilledButton(onPressed: _busy ? null : () => _connect(r.device), child: const Text('연결')),
                  ),
                )),
          ],
          const SizedBox(height: 24),
          const Text(
            '백그라운드: 홈 화면으로 나가도 차에 다가가면 아이폰이 앱을 깨워 자동 연결·해제하고, 멀어지면 모듈이 스스로 잠급니다. 단, 앱 전환기에서 위로 밀어 강제 종료하면 iOS가 감시를 멈추니 종료하지 마세요.',
            style: TextStyle(color: Colors.grey, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _signingRow() {
    final exp = _signExpiry;
    if (exp == null) {
      return const Text('서명 만료일: 확인 불가', style: TextStyle(color: Colors.grey, fontSize: 12));
    }
    final left = exp.difference(DateTime.now());
    final days = left.inHours / 24;
    final color = left.isNegative ? Colors.red : (days < 2 ? Colors.orange : Colors.teal);
    final txt = left.isNegative
        ? '서명 만료됨 — Sideloadly로 다시 설치하세요'
        : '서명 만료까지 ${left.inDays}일 ${left.inHours % 24}시간 '
          '(${exp.month}/${exp.day} ${exp.hour.toString().padLeft(2, '0')}:${exp.minute.toString().padLeft(2, '0')})';
    return Row(children: [
      Icon(Icons.verified_outlined, size: 16, color: color),
      const SizedBox(width: 6),
      Expanded(child: Text(txt, style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600))),
    ]);
  }

  Widget _preset(String label, double m) => Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: OutlinedButton(
            onPressed: () {
              setState(() => _distanceM = m);
              _save();
              if (_connected && _autoMode) _startProximity();
            },
            style: OutlinedButton.styleFrom(
              backgroundColor: (_distanceM.round() == m.round()) ? Colors.teal.shade50 : null,
            ),
            child: Text(label),
          ),
        ),
      );
}

class _BigButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback? onTap;
  const _BigButton({required this.icon, required this.label, required this.color, this.onTap});
  @override
  Widget build(BuildContext context) => Material(
        color: onTap == null ? Colors.grey.shade300 : color,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Column(
              children: [
                Icon(icon, size: 48, color: Colors.white),
                const SizedBox(height: 8),
                Text(label, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
        ),
      );
}
