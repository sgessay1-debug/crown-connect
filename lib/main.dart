import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

// ── CROWN CONNECT ──────────────────────────────────────────────
// MP913i (ZuoDun car lock) replacement controller.
// Protocol recovered from the original CROWN (com.zuodun.carlock) app:
//   Service  FFE0
//   Write    FFE4   (commands go here)
//   Notify   FFE9   (status comes back here)
//   Packets are plaintext (needEncrypt = false by default).
//   Frame: 0xCD, <type>, <payload...>, <checksum = sum(prev) & 0xFF>
//   Login  (type 0x0A): CD 0A <autoUnlock 0/1> <6-byte password> <sum>
//   Control(type 0x0D): CD 0D <cmd> <sum>     cmd C1=lock  C2=unlock
// Default password is "000000".
// ───────────────────────────────────────────────────────────────

const String kTargetName = 'MP913';
final Guid kSvc = Guid('0000FFE0-0000-1000-8000-00805f9b34fb');
final Guid kWrite = Guid('0000FFE4-0000-1000-8000-00805f9b34fb');
final Guid kNotify = Guid('0000FFE9-0000-1000-8000-00805f9b34fb');

const int cmdLock = 0xC1;
const int cmdUnlock = 0xC2;

List<int> _withChecksum(List<int> body) {
  int sum = 0;
  for (final b in body) {
    sum = (sum + b) & 0xFF;
  }
  return [...body, sum];
}

List<int> buildLoginPacket(String pwd, {bool autoUnlock = false}) {
  final p = pwd.codeUnits.take(6).toList();
  while (p.length < 6) {
    p.add(0x30); // pad with '0'
  }
  return _withChecksum([0xCD, 0x0A, autoUnlock ? 1 : 0, ...p]);
}

List<int> buildControlPacket(int cmd) => _withChecksum([0xCD, 0x0D, cmd]);

void main() => runApp(const CrownConnectApp());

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

class _HomePageState extends State<HomePage> {
  final Map<String, ScanResult> _found = {};
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _notifySub;
  Timer? _rssiTimer;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _write;
  BluetoothCharacteristic? _notify;

  bool _scanning = false;
  bool _connected = false;
  bool _busy = false;
  String _status = '준비됨';
  final TextEditingController _pwdCtrl = TextEditingController(text: '000000');
  String get _password => _pwdCtrl.text.trim().isEmpty ? '000000' : _pwdCtrl.text.trim();

  // proximity auto mode
  bool _autoMode = false;
  int? _rssi;
  bool _isUnlockedByProximity = false;
  final int _unlockRssi = -55; // closer than this → unlock
  final int _lockRssi = -75; // farther than this → lock

  @override
  void initState() {
    super.initState();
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

  void _set(String s) {
    if (mounted) setState(() => _status = s);
  }

  Future<void> _scan() async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        _set('이 기기는 블루투스 LE를 지원하지 않습니다.');
        return;
      }
      final st = await FlutterBluePlus.adapterState.first;
      if (st != BluetoothAdapterState.on) {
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

  Future<void> _connect(BluetoothDevice device) async {
    setState(() {
      _busy = true;
      _status = '연결 중…';
    });
    try {
      await _device?.disconnect();
      _device = device;
      await device.connect(license: License.free, timeout: const Duration(seconds: 15), autoConnect: false);

      await _connSub?.cancel();
      _connSub = device.connectionState.listen((s) {
        final c = s == BluetoothConnectionState.connected;
        if (mounted) {
          setState(() {
            _connected = c;
            if (!c) {
              _status = '연결 끊김';
              _write = null;
              _notify = null;
              _rssiTimer?.cancel();
            }
          });
        }
      });

      final services = await device.discoverServices();
      BluetoothService? svc;
      for (final s in services) {
        if (s.uuid == kSvc) svc = s;
      }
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
        _notifySub = _notify!.lastValueStream.listen((v) {
          // status frames from the module; shown for debugging
          if (v.isNotEmpty && mounted) {
            setState(() => _status = '응답: ${_hex(v)}');
          }
        });
      }

      // login with password
      await _send(buildLoginPacket(_password, autoUnlock: _autoMode));

      if (!mounted) return;
      setState(() {
        _busy = false;
        _connected = true;
        _status = _write == null ? '연결됨 (쓰기 통로를 찾지 못함)' : '연결·로그인 완료. 제어 준비됨.';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = '연결 실패: $e';
        });
      }
    }
  }

  Future<void> _send(List<int> bytes) async {
    final w = _write;
    if (w == null) {
      _set('쓰기 통로가 없습니다.');
      return;
    }
    final bool wor = w.properties.writeWithoutResponse && !w.properties.write;
    await w.write(bytes, withoutResponse: wor);
  }

  Future<void> _lock() async {
    await _send(buildControlPacket(cmdLock));
    _set('잠금 명령 전송');
  }

  Future<void> _unlock() async {
    await _send(buildControlPacket(cmdUnlock));
    _set('잠금해제 명령 전송');
  }

  Future<void> _disconnect() async {
    _rssiTimer?.cancel();
    try {
      await _device?.disconnect();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _connected = false;
        _write = null;
        _notify = null;
        _status = '연결 끊김';
      });
    }
  }

  void _toggleAuto(bool on) {
    setState(() => _autoMode = on);
    _rssiTimer?.cancel();
    if (on && _connected) {
      _isUnlockedByProximity = false;
      _rssiTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
        final d = _device;
        if (d == null) return;
        try {
          final r = await d.readRssi();
          if (!mounted) return;
          setState(() => _rssi = r);
          if (r >= _unlockRssi && !_isUnlockedByProximity) {
            _isUnlockedByProximity = true;
            await _unlock();
          } else if (r <= _lockRssi && _isUnlockedByProximity) {
            _isUnlockedByProximity = false;
            await _lock();
          }
        } catch (_) {}
      });
    }
  }

  String _hex(List<int> v) => v.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

  @override
  void dispose() {
    _scanSub?.cancel();
    _connSub?.cancel();
    _notifySub?.cancel();
    _rssiTimer?.cancel();
    _pwdCtrl.dispose();
    super.dispose();
  }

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
                  if (_rssi != null) ...[
                    const SizedBox(height: 4),
                    Text('신호: $_rssi dBm', style: const TextStyle(color: Colors.grey)),
                  ],
                  const SizedBox(height: 12),
                  if (!_connected) ...[
                    TextField(
                      controller: _pwdCtrl,
                      keyboardType: TextInputType.number,
                      obscureText: true,
                      maxLength: 6,
                      decoration: const InputDecoration(
                        labelText: '비밀번호 (6자리)',
                        helperText: '이 기기에만 저장되며 외부로 전송되지 않습니다',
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
                Expanded(
                  child: _BigButton(
                    icon: Icons.lock_outline,
                    label: '잠금',
                    color: Colors.indigo,
                    onTap: _busy ? null : _lock,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _BigButton(
                    icon: Icons.lock_open_outlined,
                    label: '잠금해제',
                    color: Colors.teal,
                    onTap: _busy ? null : _unlock,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Card(
              child: SwitchListTile(
                title: const Text('근접 자동 잠금·해제'),
                subtitle: const Text('다가가면 해제, 멀어지면 잠금 (앱이 켜져 있을 때)'),
                value: _autoMode,
                onChanged: _toggleAuto,
              ),
            ),
          ],
          if (!_connected && _found.isNotEmpty) ...[
            const SizedBox(height: 12),
            const Text('검색된 장치', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            ..._found.values.map((r) => Card(
                  child: ListTile(
                    leading: const Icon(Icons.bluetooth),
                    title: Text(r.device.platformName.isEmpty
                        ? r.advertisementData.advName
                        : r.device.platformName),
                    subtitle: Text('${r.device.remoteId.str}\n신호: ${r.rssi} dBm'),
                    isThreeLine: true,
                    trailing: FilledButton(
                      onPressed: _busy ? null : () => _connect(r.device),
                      child: const Text('연결'),
                    ),
                  ),
                )),
          ],
          const SizedBox(height: 24),
          const Text(
            '본인 소유 차량·키 모듈 제어용입니다. 기본 비밀번호 000000을 사용합니다.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ],
      ),
    );
  }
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
