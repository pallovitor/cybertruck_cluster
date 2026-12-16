// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const CybertruckClusterApp());
}

class CybertruckClusterApp extends StatelessWidget {
  const CybertruckClusterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      title: 'Cybertruck RC Cluster',
      debugShowCheckedModeBanner: false,
      home: ClusterWebHost(),
    );
  }
}

class ClusterWebHost extends StatefulWidget {
  const ClusterWebHost({super.key});

  @override
  State<ClusterWebHost> createState() => _ClusterWebHostState();
}

class _ClusterWebHostState extends State<ClusterWebHost> {
  static const String _updateManifestUrl =
      'https://github.com/pallovitor/cybertruck_cluster/releases/latest/download/version.json';
  static const String _defaultFirmwareUrl =
      'https://github.com/pallovitor/cybertruck_cluster/releases/latest/download/firmware_esp32c3.bin';

  static const MethodChannel _nativeChannel = MethodChannel('cybertruck/native');

  // UUIDs Controle UART
  static final Guid _serviceUuid =
      Guid('6E400001-B5A3-F393-E0A9-E50E24DCCA9E');
  static final Guid _rxCharUuid =
      Guid('6E400002-B5A3-F393-E0A9-E50E24DCCA9E');
  static final Guid _txCharUuid =
      Guid('6E400003-B5A3-F393-E0A9-E50E24DCCA9E');

  // UUIDs Serviço BLE OTA
  static final Guid _otaServiceUuid =
      Guid('FB1E4001-54AE-4A28-9F74-DFCCB248601D');
  static final Guid _otaCtrlCharUuid =
      Guid('FB1E4002-54AE-4A28-9F74-DFCCB248601D');
  static final Guid _otaDataCharUuid =
      Guid('FB1E4003-54AE-4A28-9F74-DFCCB248601D');

  late final WebViewController _webCtrl;
  bool _pageReady = false;

  BluetoothDevice? _bleDevice;
  BluetoothCharacteristic? _rxChar;
  BluetoothCharacteristic? _otaCtrlChar;
  BluetoothCharacteristic? _otaDataChar;

  StreamSubscription<List<int>>? _txSub;
  StreamSubscription<List<int>>? _otaCtrlSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  bool _bleConnecting = false;
  bool _bleConnected = false;
  bool _bleWriting = false;
  bool _espOtaInProgress = false;
  Completer<String>? _otaCtrlCompleter;

  String? _pendingApkUrl;
  bool _isDownloadingUpdate = false;

  @override
  void initState() {
    super.initState();

    _webCtrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF000000))
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            _pageReady = true;
            if (_bleConnected) {
              _notifyJsBleStatus(true, 'Conectado a Carrinho-BLE!', false);
            }
            _checkForAppUpdate(silentIfLatest: true);
          },
        ),
      )
      ..addJavaScriptChannel(
        'FlutterBridge',
        onMessageReceived: (JavaScriptMessage message) {
          _handleJsMessage(message.message);
        },
      )
      ..loadFlutterAsset('assets/cybertruck_cluster.html');

    _setupNativeGamepadBridge();
  }

  @override
  void dispose() {
    _txSub?.cancel();
    _otaCtrlSub?.cancel();
    _connSub?.cancel();
    _bleDevice?.disconnect();
    super.dispose();
  }

  void _runJs(String code) {
    if (!_pageReady || !mounted) return;
    _webCtrl.runJavaScript(code);
  }

  void _notifyJsBleStatus(bool connected, String text, bool isError) {
    _runJs(
      'window.onNativeBleStatus && window.onNativeBleStatus($connected, ${jsonEncode(text)}, $isError);',
    );
  }

  void _notifyJsEspOta(int pct, String text, bool done, bool isError) {
    _runJs(
      'window.onNativeEspOtaProgress && window.onNativeEspOtaProgress($pct, ${jsonEncode(text)}, $done, $isError);',
    );
  }

  // --- ATUALIZAÇÃO DO APP ANDROID (GITHUB RELEASES) ---
  Future<void> _checkForAppUpdate({bool silentIfLatest = false}) async {
    try {
      final localCode =
          await _nativeChannel.invokeMethod<int>('getVersionCode') ?? 1;

      final sep = _updateManifestUrl.contains('?') ? '&' : '?';
      final uri = Uri.parse(
        '$_updateManifestUrl${sep}t=${DateTime.now().millisecondsSinceEpoch}',
      );

      final res = await http.get(uri).timeout(const Duration(seconds: 7));
      if (res.statusCode != 200) {
        if (!silentIfLatest) {
          _runJs(
            'showToast && showToast("Nenhuma atualização publicada ainda.", true);',
          );
        }
        return;
      }

      final data =
          jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      final int remoteCode = (data['versionCode'] as num?)?.toInt() ?? 0;
      final String versionName = data['versionName']?.toString() ?? 'Nova';
      final String notes =
          data['notes']?.toString() ?? 'Melhorias e correções no painel.';
      final String apkUrl = data['apkUrl']?.toString() ?? '';

      if (remoteCode > localCode && apkUrl.isNotEmpty) {
        _pendingApkUrl = apkUrl;
        _runJs(
          'window.onNativeUpdateAvailable && window.onNativeUpdateAvailable(${jsonEncode(versionName)}, ${jsonEncode(notes)});',
        );
      } else if (!silentIfLatest) {
        _runJs(
          'showToast && showToast("O app já está na versão mais recente!");',
        );
      }
    } catch (_) {
      if (!silentIfLatest) {
        _runJs(
          'showToast && showToast("Sem internet para verificar atualização.", true);',
        );
      }
    }
  }

  Future<void> _downloadAndInstallUpdate() async {
    if (_isDownloadingUpdate || _pendingApkUrl == null) return;
    _isDownloadingUpdate = true;
    _runJs(
      'window.onNativeUpdateProgress && window.onNativeUpdateProgress(0, "Conectando ao servidor...");',
    );

    final client = http.Client();
    try {
      final request = http.Request('GET', Uri.parse(_pendingApkUrl!));
      final response = await client.send(request);

      if (response.statusCode != 200) {
        _isDownloadingUpdate = false;
        _runJs(
          'window.onNativeUpdateProgress && window.onNativeUpdateProgress(-1, "Erro ao baixar APK (HTTP ${response.statusCode})");',
        );
        return;
      }

      final totalBytes = response.contentLength ?? 0;
      int receivedBytes = 0;

      final tempDir = await getTemporaryDirectory();
      final apkFile = File('${tempDir.path}/cybertruck_update.apk');
      if (await apkFile.exists()) {
        await apkFile.delete();
      }

      final sink = apkFile.openWrite();
      int lastReportedPct = -1;

      await for (final chunk in response.stream) {
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (totalBytes > 0) {
          final pct =
              ((receivedBytes / totalBytes) * 100).round().clamp(0, 100);
          if (pct != lastReportedPct) {
            lastReportedPct = pct;
            _runJs(
              'window.onNativeUpdateProgress && window.onNativeUpdateProgress($pct, "Baixando atualização... $pct%");',
            );
          }
        }
      }

      await sink.flush();
      await sink.close();

      _isDownloadingUpdate = false;
      _runJs(
        'window.onNativeUpdateProgress && window.onNativeUpdateProgress(100, "Abrindo instalador Android...");',
      );

      await _nativeChannel.invokeMethod('installApk', {'path': apkFile.path});
    } catch (e) {
      _isDownloadingUpdate = false;
      _runJs(
        'window.onNativeUpdateProgress && window.onNativeUpdateProgress(-1, "Falha no download da atualização.");',
      );
    } finally {
      client.close();
    }
  }

  // --- ATUALIZAÇÃO DE FIRMWARE DO ESP32-C3 (BAIXA DO GITHUB + GRAVA VIA BLE) ---
  Future<void> _startEsp32BleOta() async {
    if (_espOtaInProgress) return;

    if (!_bleConnected ||
        _bleDevice == null ||
        _otaCtrlChar == null ||
        _otaDataChar == null) {
      _runJs(
        'showToast && showToast("Conecte ao Carrinho-BLE com suporte OTA primeiro!", true);',
      );
      return;
    }

    _espOtaInProgress = true;
    bool otaStartedOnEsp = false;
    _notifyJsEspOta(0, 'Buscando firmware no GitHub...', false, false);

    try {
      String firmwareUrl = _defaultFirmwareUrl;
      String versionLabel = '';

      // 1. Consulta o version.json para pegar a URL e a versão mais recente
      try {
        final manifestUri = Uri.parse(
          '$_updateManifestUrl?t=${DateTime.now().millisecondsSinceEpoch}',
        );
        final manifestRes =
            await http.get(manifestUri).timeout(const Duration(seconds: 8));
        if (manifestRes.statusCode == 200) {
          final data = jsonDecode(utf8.decode(manifestRes.bodyBytes))
              as Map<String, dynamic>;
          final remoteFwUrl = data['firmwareUrl']?.toString() ?? '';
          final remoteVer = data['versionName']?.toString() ?? '';
          if (remoteFwUrl.isNotEmpty) firmwareUrl = remoteFwUrl;
          if (remoteVer.isNotEmpty) versionLabel = ' v$remoteVer';
        }
      } catch (_) {}

      // 2. Baixa o arquivo .bin da Release do GitHub
      _notifyJsEspOta(
        2,
        'Baixando firmware$versionLabel do GitHub...',
        false,
        false,
      );

      final sep = firmwareUrl.contains('?') ? '&' : '?';
      final fwUri = Uri.parse(
        '$firmwareUrl${sep}t=${DateTime.now().millisecondsSinceEpoch}',
      );
      final fwRes = await http.get(fwUri).timeout(const Duration(seconds: 30));

      if (fwRes.statusCode != 200) {
        throw Exception(
          'Firmware não encontrado na Release (HTTP ${fwRes.statusCode}). Exporte o .ino.bin e rode publicar_atualizacao.ps1.',
        );
      }

      final bytes = fwRes.bodyBytes;
      // 0xE9 é o byte mágico padrão de imagens de aplicativo ESP32/ESP32-C3
      if (bytes.length < 1024 || bytes[0] != 0xE9) {
        throw Exception('O arquivo baixado não é um firmware ESP32-C3 válido.');
      }

      _notifyJsEspOta(
        5,
        'Download concluído (${(bytes.length / 1024).round()} KB). Iniciando BLE OTA...',
        false,
        false,
      );

      // 3. Negocia MTU alto para acelerar a gravação via Bluetooth
      int negotiatedMtu = 23;
      try {
        negotiatedMtu = await _bleDevice!.requestMtu(512);
      } catch (_) {}

      final int chunkSize = max(20, min(480, negotiatedMtu - 5));

      // 4. Envia comando BEGIN:<tamanho> ao ESP32-C3
      _otaCtrlCompleter = Completer<String>();
      await _otaCtrlChar!.write(
        utf8.encode('BEGIN:${bytes.length}'),
        withoutResponse: false,
      );

      final beginResp = await _otaCtrlCompleter!.future
          .timeout(const Duration(seconds: 12));
      if (beginResp != 'READY') {
        throw Exception('ESP32 recusou início OTA ($beginResp)');
      }
      otaStartedOnEsp = true;

      // 5. Envia os blocos binários confirmados
      int offset = 0;
      int lastPct = 5;

      while (offset < bytes.length) {
        final int end = min(offset + chunkSize, bytes.length);
        final chunk = bytes.sublist(offset, end);

        await _otaDataChar!.write(chunk, withoutResponse: false);
        offset = end;

        final int pct =
            (5 + ((offset / bytes.length) * 94)).round().clamp(5, 99);
        if (pct != lastPct) {
          lastPct = pct;
          _notifyJsEspOta(
            pct,
            'Gravando no ESP32-C3... $pct% (${(offset / 1024).round()}/${(bytes.length / 1024).round()} KB)',
            false,
            false,
          );
        }
      }

      // 6. Finaliza e valida na flash do ESP32-C3
      _notifyJsEspOta(
        99,
        'Finalizando e validando memória flash...',
        false,
        false,
      );
      _otaCtrlCompleter = Completer<String>();
      await _otaCtrlChar!.write(utf8.encode('END'), withoutResponse: false);

      final endResp = await _otaCtrlCompleter!.future
          .timeout(const Duration(seconds: 15));
      if (endResp != 'OK') {
        throw Exception('Falha na finalização OTA ($endResp)');
      }

      _espOtaInProgress = false;
      _notifyJsEspOta(
        100,
        'Firmware$versionLabel gravado com sucesso! O ESP32-C3 está reiniciando...',
        true,
        false,
      );
    } catch (e) {
      _espOtaInProgress = false;
      if (otaStartedOnEsp) {
        try {
          await _otaCtrlChar?.write(
            utf8.encode('ABORT'),
            withoutResponse: false,
          );
        } catch (_) {}
      }
      _notifyJsEspOta(0, 'Erro BLE OTA: $e', true, true);
    }
  }

  void _setupNativeGamepadBridge() {
    _nativeChannel.setMethodCallHandler((call) async {
      if (call.method == 'onGamepadKey') {
        final args = Map<String, dynamic>.from(call.arguments);
        final int keyCode = args['keyCode'] ?? 0;
        final bool down = args['down'] ?? false;
        final String name = args['name'] ?? 'Controle PS4/PS5';
        _runJs(
          'window.onNativeGamepadKey && window.onNativeGamepadKey($keyCode, $down, ${jsonEncode(name)});',
        );
      } else if (call.method == 'onGamepadMotion') {
        final args = Map<String, dynamic>.from(call.arguments);
        final double rx = (args['rx'] ?? 0.0).toDouble();
        final double l2 = (args['l2'] ?? 0.0).toDouble();
        final double r2 = (args['r2'] ?? 0.0).toDouble();
        final double hatY = (args['hatY'] ?? 0.0).toDouble();
        final String name = args['name'] ?? 'Controle PS4/PS5';
        _runJs(
          'window.onNativeGamepadMotion && window.onNativeGamepadMotion($rx, $l2, $r2, $hatY, ${jsonEncode(name)});',
        );
      }
    });
  }

  void _handleJsMessage(String raw) {
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final type = data['type']?.toString() ?? '';

      if (type == 'connectBle') {
        _connectBle();
      } else if (type == 'disconnectBle') {
        _disconnectBle();
      } else if (type == 'bleCmd') {
        final payload = data['payload']?.toString() ?? '';
        _writeBlePayload(payload);
      } else if (type == 'playIgnition') {
        _nativeChannel.invokeMethod('playIgnition');
      } else if (type == 'playRelay') {
        final high = data['high'] == true;
        _nativeChannel.invokeMethod('playRelay', {'high': high});
      } else if (type == 'checkUpdate') {
        _checkForAppUpdate(silentIfLatest: false);
      } else if (type == 'startAppUpdate') {
        _downloadAndInstallUpdate();
      } else if (type == 'startEspBleOta') {
        _startEsp32BleOta();
      }
    } catch (_) {}
  }

  Future<void> _writeBlePayload(String payload) async {
    if (!_bleConnected ||
        _rxChar == null ||
        payload.isEmpty ||
        _bleWriting ||
        _espOtaInProgress) {
      return;
    }
    _bleWriting = true;
    try {
      final canNoResp = _rxChar!.properties.writeWithoutResponse;
      await _rxChar!.write(utf8.encode(payload), withoutResponse: canNoResp);
    } catch (_) {
    } finally {
      _bleWriting = false;
    }
  }

  Future<void> _disconnectBle() async {
    try {
      await _txSub?.cancel();
      await _otaCtrlSub?.cancel();
      await _connSub?.cancel();
      await _bleDevice?.disconnect();
    } catch (_) {}
    _bleConnected = false;
    _bleConnecting = false;
    _espOtaInProgress = false;
    _rxChar = null;
    _otaCtrlChar = null;
    _otaDataChar = null;
    _bleDevice = null;
    _notifyJsBleStatus(false, 'BLE desconectado.', false);
  }

  Future<void> _connectBle() async {
    if (_bleConnecting) return;
    _bleConnecting = true;
    _notifyJsBleStatus(false, 'Buscando Carrinho-BLE...', false);

    try {
      final statuses = await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.locationWhenInUse,
      ].request();

      final scanDenied = statuses[Permission.bluetoothScan]?.isDenied == true;
      final connDenied =
          statuses[Permission.bluetoothConnect]?.isDenied == true;
      if (scanDenied || connDenied) {
        _bleConnecting = false;
        _notifyJsBleStatus(
            false, 'Permita o acesso ao Bluetooth nas configurações.', true);
        return;
      }

      var adapterState = await FlutterBluePlus.adapterState.first;
      if (adapterState != BluetoothAdapterState.on) {
        try {
          await FlutterBluePlus.turnOn();
          await Future.delayed(const Duration(milliseconds: 900));
          adapterState = await FlutterBluePlus.adapterState.first;
        } catch (_) {}
      }

      if (adapterState != BluetoothAdapterState.on) {
        _bleConnecting = false;
        _notifyJsBleStatus(false, 'Ligue o Bluetooth do celular.', true);
        return;
      }

      BluetoothDevice? targetDevice;

      final sub = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final pName = r.device.platformName.toLowerCase();
          final aName = r.advertisementData.advName.toLowerCase();
          final hasService = r.advertisementData.serviceUuids
              .any((u) => u.toString().toUpperCase().contains('6E400001'));
          if (pName.contains('carrinho') ||
              aName.contains('carrinho') ||
              hasService) {
            targetDevice = r.device;
            FlutterBluePlus.stopScan();
            break;
          }
        }
      });

      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 7));
      await Future.delayed(const Duration(milliseconds: 300));
      await sub.cancel();

      if (targetDevice == null) {
        _bleConnecting = false;
        _notifyJsBleStatus(
          false,
          'Carrinho-BLE não encontrado. Verifique se o ESP32-C3 está ligado.',
          true,
        );
        return;
      }

      _bleDevice = targetDevice;
      await _bleDevice!.connect(autoConnect: false);

      await _connSub?.cancel();
      _connSub = _bleDevice!.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) {
          _bleConnected = false;
          _espOtaInProgress = false;
          _rxChar = null;
          _otaCtrlChar = null;
          _otaDataChar = null;
          _notifyJsBleStatus(
              false, 'BLE desconectado — modo Simulação ativo.', true);
        }
      });

      final services = await _bleDevice!.discoverServices();
      _rxChar = null;
      _otaCtrlChar = null;
      _otaDataChar = null;

      for (final s in services) {
        if (s.uuid == _serviceUuid) {
          for (final c in s.characteristics) {
            if (c.uuid == _rxCharUuid) {
              _rxChar = c;
            } else if (c.uuid == _txCharUuid) {
              await c.setNotifyValue(true);
              await _txSub?.cancel();
              _txSub = c.onValueReceived.listen((bytes) {
                if (_espOtaInProgress) return;
                final text = utf8.decode(bytes, allowMalformed: true).trim();
                _runJs(
                  'window.onNativeBleTelemetry && window.onNativeBleTelemetry(${jsonEncode(text)});',
                );
              });
            }
          }
        } else if (s.uuid == _otaServiceUuid) {
          for (final c in s.characteristics) {
            if (c.uuid == _otaCtrlCharUuid) {
              _otaCtrlChar = c;
              await c.setNotifyValue(true);
              await _otaCtrlSub?.cancel();
              _otaCtrlSub = c.onValueReceived.listen((bytes) {
                final resp = utf8.decode(bytes, allowMalformed: true).trim();
                if (_otaCtrlCompleter != null &&
                    !_otaCtrlCompleter!.isCompleted) {
                  _otaCtrlCompleter!.complete(resp);
                }
              });
            } else if (c.uuid == _otaDataCharUuid) {
              _otaDataChar = c;
            }
          }
        }
      }

      if (_rxChar == null) {
        await _bleDevice!.disconnect();
        _bleConnecting = false;
        _notifyJsBleStatus(
            false, 'Serviço UART não encontrado no ESP32-C3.', true);
        return;
      }

      _bleConnecting = false;
      _bleConnected = true;
      final devName = _bleDevice!.platformName.isNotEmpty
          ? _bleDevice!.platformName
          : 'Carrinho-BLE';
      _notifyJsBleStatus(true, 'Conectado a $devName!', false);
    } catch (e) {
      _bleConnecting = false;
      _bleConnected = false;
      _notifyJsBleStatus(false, 'Erro ao conectar BLE.', true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: WebViewWidget(controller: _webCtrl),
      ),
    );
  }
}
