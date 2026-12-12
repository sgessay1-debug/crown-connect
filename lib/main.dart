import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() => runApp(const CrownConnectApp());

class CrownConnectApp extends StatelessWidget {
  const CrownConnectApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'CROWN CONNECT',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: const Color(0xFF00AFCB), useMaterial3: true),
        home: const BleHomePage(),
      );
}

class BleHomePage extends StatefulWidget {
  const BleHomePage({super.key});
  @override
  State<BleHomePage> createState() => _BleHomePageState();
}

class _BleHomePageState extends State<BleHomePage> {
  final Map<String, ScanResult> _found = {};
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connectionSub;
  BluetoothDevice? _device;
  List<BluetoothService> _services = [];
  bool _scanning = false;
  bool _busy = false;
  String _status = 'Ready';

  @override
  void initState() {
    super.initState();
    _scanSub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        final name = r.device.platformName;
        if (name.toUpperCase().contains('MP913') || r.advertisementData.advName.toUpperCase().contains('MP913')) {
          _found[r.device.remoteId.str] = r;
        }
      }
      if (mounted) setState(() {});
    }, onError: (e) => _setStatus('Scan error: $e'));
  }

  void _setStatus(String value) {
    if (mounted) setState(() => _status = value);
  }

  Future<void> _scan() async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        _setStatus('This device does not support Bluetooth LE.');
        return;
      }
      final state = await FlutterBluePlus.adapterState.first;
      if (state != BluetoothAdapterState.on) {
        _setStatus('Turn on Bluetooth, then scan again.');
        return;
      }
      setState(() { _found.clear(); _scanning = true; _status = 'Searching for MP913i…'; });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 12));
      await Future<void>.delayed(const Duration(seconds: 12));
      if (mounted) setState(() { _scanning = false; _status = _found.isEmpty ? 'No MP913i found. Keep the module powered and retry.' : 'Scan complete.'; });
    } catch (e) {
      setState(() { _scanning = false; _status = 'Scan failed: $e'; });
    }
  }

  Future<void> _connect(BluetoothDevice device) async {
    setState(() { _busy = true; _status = 'Connecting…'; _services = []; });
    try {
      await _device?.disconnect();
      _device = device;
      await device.connect(license: License.free, timeout: const Duration(seconds: 15), autoConnect: false);
      await _connectionSub?.cancel();
      _connectionSub = device.connectionState.listen((state) {
        if (mounted) setState(() => _status = state == BluetoothConnectionState.connected ? 'Connected to ${device.platformName.isEmpty ? 'MP913i' : device.platformName}' : 'Disconnected');
      });
      final services = await device.discoverServices();
      if (!mounted) return;
      setState(() { _services = services; _busy = false; _status = 'Connected. Services discovered. Read-only inspection mode.'; });
    } catch (e) {
      if (mounted) setState(() { _busy = false; _status = 'Connection failed: $e'; });
    }
  }

  Future<void> _disconnect() async {
    try { await _device?.disconnect(); } catch (_) {}
    if (mounted) setState(() { _device = null; _services = []; _status = 'Disconnected'; });
  }

  String _props(BluetoothCharacteristic c) {
    final p = c.properties;
    final values = <String>[];
    if (p.read) values.add('Read');
    if (p.write) values.add('Write');
    if (p.writeWithoutResponse) values.add('Write without response');
    if (p.notify) values.add('Notify');
    if (p.indicate) values.add('Indicate');
    return values.isEmpty ? 'No standard properties' : values.join(' · ');
  }

  @override
  void dispose() {
    _scanSub?.cancel();
    _connectionSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connected = _device != null;
    return Scaffold(
      appBar: AppBar(title: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('CROWN CONNECT'),
        Text('MP913i BLE connection test', style: TextStyle(fontSize: 12)),
      ]), actions: [
        if (connected) TextButton(onPressed: _busy ? null : _disconnect, child: const Text('Disconnect'))
      ]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Card(child: Padding(padding: const EdgeInsets.all(16), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Connection status', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8), Text(_status),
          const SizedBox(height: 12),
          FilledButton.icon(onPressed: (_scanning || _busy || connected) ? null : _scan, icon: const Icon(Icons.bluetooth_searching), label: Text(_scanning ? 'Searching…' : 'Search for MP913i')),
        ]))),
        const SizedBox(height: 12),
        const Text('Detected devices', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        if (_found.isEmpty) const ListTile(title: Text('No matching device yet'), subtitle: Text('Keep the vehicle module powered on, then search.')),
        ..._found.values.map((r) => Card(child: ListTile(
          leading: const Icon(Icons.bluetooth),
          title: Text(r.device.platformName.isEmpty ? r.advertisementData.advName : r.device.platformName),
          subtitle: Text('${r.device.remoteId.str}\nSignal: ${r.rssi} dBm'),
          isThreeLine: true,
          trailing: FilledButton(onPressed: (_busy || connected) ? null : () => _connect(r.device), child: const Text('Connect')),
        ))),
        if (_services.isNotEmpty) ...[
          const SizedBox(height: 18),
          const Text('Discovered GATT services', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          const Padding(padding: EdgeInsets.symmetric(vertical: 6), child: Text('This screen only displays service and characteristic metadata. It does not send vehicle-control commands.')),
          ..._services.map((s) => Card(child: ExpansionTile(
            title: Text(s.uuid.toString(), style: const TextStyle(fontWeight: FontWeight.bold)),
            children: s.characteristics.map((c) => ListTile(
              title: Text(c.uuid.toString()),
              subtitle: Text(_props(c)),
              dense: true,
            )).toList(),
          ))),
        ],
        const SizedBox(height: 24),
        const Text('Safety: no lock, unlock, trunk, ignition, or other write command is implemented in this test build.', style: TextStyle(color: Colors.deepOrange)),
      ]),
    );
  }
}
