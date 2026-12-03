import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math; // [Windows] Dùng để căn chỉnh kích thước giao diện trên màn hình ngang
import 'dart:typed_data';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:gal/gal.dart';
import 'package:nearby_connections/nearby_connections.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart'; // [MỚI]
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hotspot_share.dart'; // [MỚI]
import 'pc_receiver.dart'; // [PC] Android/iOS gửi lên Windows

// Hàm khởi động service chạy nền
@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(KeepAliveHandler());
}

// Handler rỗng: service chỉ để giữ app sống, không làm việc gì khác
class KeepAliveHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

void main() {
  // [iOS/Windows] Service nền chỉ dùng trên Android
  if (Platform.isAndroid) {
    FlutterForegroundTask.initCommunicationPort();
  }
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FTFT Share',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.red),
        useMaterial3: true,
      ),
      home: const ShareScreen(),
    );
  }
}

class NearbyPeer {
  final String endpointId;
  final String name;
  final String device;

  NearbyPeer({
    required this.endpointId,
    required this.name,
    required this.device,
  });
}

class TransferInfo {
  final int id;
  String name;
  final bool isSending;
  final DateTime startedAt = DateTime.now();
  DateTime? endedAt;
  int transferred = 0;
  int total = 0;
  bool done = false;

  TransferInfo({
    required this.id,
    required this.name,
    required this.isSending,
  });

  double get fraction => total > 0 ? (transferred / total).clamp(0.0, 1.0) : 0;

  String get speedText {
    final end = endedAt ?? DateTime.now();
    final secs = end.difference(startedAt).inMilliseconds / 1000;
    if (secs <= 0 || transferred == 0) return '...';
    final mbps = transferred / 1048576 / secs;
    return '${mbps.toStringAsFixed(1)} MB/s';
  }
}

class ShareScreen extends StatefulWidget {
  const ShareScreen({super.key});

  @override
  State<ShareScreen> createState() => _ShareScreenState();
}

class _ShareScreenState extends State<ShareScreen> with WidgetsBindingObserver {
  static const String _serviceId = 'com.example.file_to_file_transmission';
  static const MethodChannel _fileChannel = MethodChannel('ftft/file_utils');
  static const MethodChannel _winHotspotChannel =
      MethodChannel('ftft/windows_hotspot');
  String? _winSsid;
  String? _winPassword;
  static const String _nameKey = 'display_name';

  // [iOS/Windows] Nearby Connections và service nền chỉ chạy trên Android
  bool get _isAndroid => Platform.isAndroid;
  bool get _isIOS => Platform.isIOS;
  bool get _isWindows => Platform.isWindows; // [Windows]

  // Dùng P2P_POINT_TO_POINT: tối ưu băng thông Wi-Fi Direct cho truyền 1-1
  final Strategy _strategy = Strategy.P2P_POINT_TO_POINT;

  String _myName = 'Máy của tôi';
  String _myDevice = 'Android';
  bool _needsName = false;
  String get _encodedMyIdentity => '$_myName|$_myDevice';

  final Map<String, NearbyPeer> _nearbyPeers = {};
  final Set<String> _connectedEndpoints = {};
  List<XFile> _pendingFiles = [];

  // Quản lý ghép tên + đuôi tệp gốc theo đúng payloadId và đợi tải xong 100%
  final Map<int, String> _pendingPayloadUris = {};
  final Map<int, String> _pendingPayloadNames = {};
  final Set<int> _completedFileIds = {};
  final Set<int> _sentFilePayloadIds = {};

  int _lastPercent = -1;
  final Map<int, TransferInfo> _transfers = {};
  final Map<int, String> _sentFileNames = {};
  DateTime _lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  // Quản lý vòng đời app & chống chạy chồng chéo khi reset Nearby
  bool _isForeground = true;
  bool _isResetting = false;

  // [MỚI] Chia sẻ qua điểm phát Wi-Fi + mã QR (cho máy chưa cài app)
  bool _hotspotActive = false;
  HotspotShare? _hotspot;

  // [PC] Windows làm máy nhận: điện thoại nối vào Wi-Fi của máy tính rồi gửi file lên
  static const String _pcHostKey = 'pc_host';
  PcReceiver? _pcReceiver;
  final List<ReceivedFile> _pcReceived = [];
  bool _pcServerOk = false;
  String? _pcServerError;
  // [Windows] Mobile Hotspot: CHỈ bật khi người dùng yêu cầu, không tự bật lại
  Future<bool>? _winHotspotStarting; // lệnh bật đang chạy (chống gọi chồng lên Windows)
  bool _winHotspotByApp = false; // hotspot do chính app bật (để tự tắt khi xong)
  String? _winHotspotError; // lý do bật thất bại gần nhất (hiện trong hộp thoại)
  StateSetter? _pcDialogSetState;
  bool _pcSending = false; // điện thoại đang gửi file lên máy tính
  int _pcUploadSeq = 0;

  // Để bảng chọn người nhận tự cập nhật khi tìm thấy máy mới
  StateSetter? _sheetSetState;

  // Kiểm tra xem có tệp nào đang chờ hoặc đang truyền không
  bool get _isTransferring =>
      _pendingFiles.isNotEmpty ||
      _sentFilePayloadIds.isNotEmpty ||
      _pendingPayloadUris.isNotEmpty ||
      _transfers.values.any((t) => !t.done);

  // [MỚI] Bận = đang truyền Nearby hoặc đang chia sẻ qua điểm phát
  bool get _isBusy => _isTransferring || _hotspotActive || _pcSending;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _initNearby());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pcReceiver?.stop();
    _hotspot?.stop();
    if (_isWindows && _winHotspotByApp) {
      _stopWindowsHotspot(); // [Windows] chỉ tắt Mobile Hotspot do chính app bật
    }
    if (_isAndroid) {
      FlutterForegroundTask.stopService();
      Nearby().stopAdvertising();
      Nearby().stopDiscovery();
      Nearby().stopAllEndpoints();
    }
    super.dispose();
  }

  // Tự động nhả Wi-Fi khi ẩn app xuống nền (nếu không đang bận)
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isAndroid) return; // [iOS/Windows] không có Nearby để dọn
    if (state == AppLifecycleState.paused) {
      _isForeground = false;
      if (!_isBusy) {
        Nearby().stopAdvertising();
        Nearby().stopDiscovery();
        Nearby().stopAllEndpoints();
        _connectedEndpoints.clear();
        _nearbyPeers.clear();
        FlutterForegroundTask.stopService();
      }
    } else if (state == AppLifecycleState.resumed) {
      _isForeground = true;
      if (!_isBusy && !_isResetting) {
        _startAdvertisingAndDiscovery();
      }
    }
  }

  // [Windows] Các hàm điều khiển Mobile Hotspot và tạo mã QR Wi-Fi
  String _escapeWifi(String s) => s
      .replaceAll(r'\', r'\\')
      .replaceAll(';', r'\;')
      .replaceAll(',', r'\,')
      .replaceAll(':', r'\:')
      .replaceAll('"', r'\"');

  String _buildWifiQr(String ssid, String? password) {
    if (password == null || password.isEmpty) {
      return 'WIFI:T:nopass;S:${_escapeWifi(ssid)};;';
    }
    return 'WIFI:T:WPA;S:${_escapeWifi(ssid)};P:${_escapeWifi(password)};;';
  }

  // Bật Mobile Hotspot (chỉ gọi khi người dùng bấm gửi / bấm nút bật).
  // - Chỉ chạy MỘT lệnh bật tại một thời điểm: gọi chồng thì dùng chung kết quả,
  //   tránh nhiều luồng native cùng bật/tắt card Wi-Fi (nguyên nhân gây đơ máy).
  // - Có giới hạn thời gian: Windows không trả lời thì giao diện không bị treo.
  Future<bool> _startWindowsHotspot({bool silent = false}) {
    if (!_isWindows) return Future.value(false);
    final running = _winHotspotStarting;
    if (running != null) return running;
    final f = _doStartWindowsHotspot(silent);
    _winHotspotStarting = f;
    f.whenComplete(() {
      if (identical(_winHotspotStarting, f)) _winHotspotStarting = null;
    });
    return f;
  }

  Future<bool> _doStartWindowsHotspot(bool silent) async {
    _winHotspotError = null;
    try {
      final wasOn = await _getWindowsHotspotIp() != null;
      final res = await _winHotspotChannel
          .invokeMapMethod<String, dynamic>('startHotspot')
          .timeout(const Duration(seconds: 30));
      if (res != null && res['ssid'] != null) {
        _winSsid = res['ssid'] as String;
        _winPassword = res['password'] as String?;
        if (!wasOn) _winHotspotByApp = true; // hotspot này do app bật
        return true;
      }
      _winHotspotError = 'Windows không trả về thông tin Wi-Fi.';
    } on TimeoutException {
      _winHotspotError =
          'Windows phản hồi quá lâu. Hãy bật Mobile Hotspot thủ công trong Cài đặt.';
    } catch (e) {
      _winHotspotError = '$e';
    }
    if (!silent && _winHotspotError != null) {
      _showNotify('Không bật được Mobile Hotspot: $_winHotspotError',
          isError: true);
    }
    return false;
  }

  Future<void> _stopWindowsHotspot() async {
    if (!_isWindows) return;
    // Đợi lệnh bật (nếu đang chạy) xong rồi mới tắt, không chạy chồng nhau
    try {
      await _winHotspotStarting;
    } catch (_) {}
    try {
      await _winHotspotChannel
          .invokeMethod('stopHotspot')
          .timeout(const Duration(seconds: 15));
    } catch (_) {}
    _winHotspotByApp = false;
    _winSsid = null;
    _winPassword = null;
  }

  // Tắt hotspot do app bật khi đã xong việc (trừ khi đang nhận file dở)
  Future<void> _releaseWindowsHotspot() async {
    if (!_isWindows || !_winHotspotByApp) return;
    if (_transfers.values.any((t) => !t.done)) return;
    await _stopWindowsHotspot();
    if (mounted) setState(() {});
  }

  // Sau khi bật, card Wi-Fi ảo cần một lúc mới có địa chỉ IP: chờ tối đa ~5 giây
  Future<String?> _waitWindowsHotspotIp() async {
    for (var i = 0; i < 10; i++) {
      final ip = await _getWindowsHotspotIp();
      if (ip != null) return ip;
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return null;
  }

  Future<String?> _getWindowsHotspotIp() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (addr.address.startsWith('192.168.137.')) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  // Làm sạch tên: bỏ ký tự '|' (dùng làm dấu phân cách), cắt gọn độ dài
  String _clean(String s) {
    var t = s.replaceAll('|', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.length > 24) t = t.substring(0, 24).trim();
    return t;
  }

  // Đọc tên dòng máy và tên người dùng đã lưu
  Future<void> _loadIdentity() async {
    final prefs = await SharedPreferences.getInstance();

    // [Windows] Thêm mặc định cho Windows PC
    var model = Platform.isIOS
        ? 'iPhone'
        : Platform.isWindows
            ? 'Windows PC'
            : 'Android';
    try {
      if (Platform.isAndroid) {
        final info = await DeviceInfoPlugin().androidInfo;
        var maker = info.manufacturer.trim();
        if (maker.isNotEmpty) {
          maker = maker[0].toUpperCase() + maker.substring(1);
        }
        model = '$maker ${info.model}'.trim();
      } else if (Platform.isIOS) {
        final info = await DeviceInfoPlugin().iosInfo;
        model = 'Apple ${info.name}'.trim();
      } else if (Platform.isWindows) {
        // [Windows] Lấy tên máy tính Windows
        final info = await DeviceInfoPlugin().windowsInfo;
        final pcName = info.computerName.trim();
        if (pcName.isNotEmpty) model = pcName;
      }
    } catch (_) {}

    _myDevice = _clean(model);
    final saved = prefs.getString(_nameKey);
    _needsName = saved == null;
    final name = _clean(saved ?? '');
    _myName = name.isNotEmpty ? name : _myDevice;
    if (mounted) setState(() {});
  }

  // Hộp thoại đặt / đổi tên hiển thị
  Future<void> _askName({bool canCancel = true, bool restart = true}) async {
    if (!mounted) return;
    final controller = TextEditingController(text: _myName);
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: canCancel,
      builder: (ctx) => AlertDialog(
        title: const Text('Tên hiển thị của bạn'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Người ở gần sẽ thấy tên này khi chọn người để gửi tệp.'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              maxLength: 24,
              autofocus: true,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                // [Windows] Đổi gợi ý tên cho phù hợp với máy tính
                hintText: _isWindows ? 'Ví dụ: Hòa - PC' : 'Ví dụ: Hòa - Redmi',
              ),
            ),
          ],
        ),
        actions: [
          if (canCancel)
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Hủy'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Lưu'),
          ),
        ],
      ),
    );

    final cleaned = _clean(result ?? '');
    if (cleaned.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_nameKey, cleaned);
    _myName = cleaned;
    _needsName = false;
    if (mounted) setState(() {});

    if (restart) await _closeAndRestartNearby();
  }

  // Chỉ bật service chạy nền khi đang kết nối / truyền tệp để tránh khóa Wi-Fi 24/7
  Future<void> _startKeepAlive() async {
    if (!_isAndroid) return; // [iOS/Windows]
    try {
      final perm = await FlutterForegroundTask.checkNotificationPermission();
      if (perm != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }

      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'ftft_transfer',
          channelName: 'FTFT truyền tệp',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.LOW,
        ),
        iosNotificationOptions: const IOSNotificationOptions(),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          allowWakeLock: true,
          allowWifiLock: true,
        ),
      );

      if (await FlutterForegroundTask.isRunningService) {
        return;
      }
      final result = await FlutterForegroundTask.startService(
        serviceId: 777,
        serviceTypes: [ForegroundServiceTypes.dataSync],
        notificationTitle: 'FTFT Share',
        notificationText: 'Đang truyền tệp...',
        callback: startCallback,
      );
      if (result is ServiceRequestFailure) {
        _showNotify('Không bật được service nền: ${result.error}', isError: true);
      }
    } catch (e) {
      debugPrint('Lỗi bật service chạy nền: $e');
    }
  }

  // Cập nhật % tiến độ lên thông báo (cứ 5% cập nhật một lần)
  void _updateProgress(PayloadTransferUpdate u) {
    if (!_isAndroid) return; // [iOS/Windows]
    if (u.totalBytes <= 0) return;
    final p = (u.bytesTransferred * 100 / u.totalBytes).floor();
    if (p == _lastPercent || p % 5 != 0) return;
    _lastPercent = p;
    FlutterForegroundTask.updateService(
      notificationText: 'Đang truyền tệp... $p%',
    );
  }

  void _resetNotification() {
    _lastPercent = -1;
  }

  // Tự động kiểm tra và yêu cầu bật Vị trí (GPS) & Bluetooth nếu đang tắt
  Future<void> _ensureServicesEnabled() async {
    try {
      final status = await Permission.location.serviceStatus;
      if (!status.isEnabled) {
        await _fileChannel.invokeMethod('enableLocation');
      }
    } catch (e) {
      debugPrint('Lỗi yêu cầu bật Vị trí: $e');
    }

    try {
      await _fileChannel.invokeMethod('enableBluetooth');
    } catch (e) {
      debugPrint('Lỗi yêu cầu bật Bluetooth: $e');
    }
  }

  Future<void> _initNearby() async {
    await _loadIdentity();
    if (_needsName && mounted) {
      await _askName(canCancel: false, restart: false);
    }

    // [Windows] Chỉ mở máy chủ nhận file. KHÔNG tự bật Mobile Hotspot và không có
    // bộ hẹn giờ bật lại: hotspot chỉ bật khi người dùng bấm gửi / bấm nút bật.
    if (_isWindows) {
      await _startPcReceiver();
      return;
    }

    // [iOS] Chưa có Nearby: không xin quyền Bluetooth/Vị trí, không quảng bá
    if (!_isAndroid) return;

    await [
      Permission.location,
      Permission.bluetooth,
      Permission.bluetoothAdvertise,
      Permission.bluetoothConnect,
      Permission.bluetoothScan,
      Permission.nearbyWifiDevices,
      Permission.storage,
      Permission.photos,
      Permission.videos,
    ].request();

    await _ensureServicesEnabled();
    await _startAdvertisingAndDiscovery();
  }

  Future<void> _startAdvertisingAndDiscovery() async {
    if (!_isAndroid || !_isForeground) return;
    try {
      await Nearby().startAdvertising(
        _encodedMyIdentity,
        _strategy,
        serviceId: _serviceId,
        onConnectionInitiated: _onConnectionInitiated,
        onConnectionResult: _onConnectionResult,
        onDisconnected: (id) {
          _connectedEndpoints.remove(id);
        },
      );

      await Nearby().startDiscovery(
        _encodedMyIdentity,
        _strategy,
        serviceId: _serviceId,
        onEndpointFound: (id, name, serviceId) {
          final parts = name.split('|');
          final peerName = parts.isNotEmpty ? parts[0] : name;
          final peerDevice = parts.length > 1 ? parts[1] : 'Android';
          if (!mounted) return;
          setState(() {
            _nearbyPeers[id] = NearbyPeer(
              endpointId: id,
              name: peerName,
              device: peerDevice,
            );
          });
          _sheetSetState?.call(() {});
        },
        onEndpointLost: (id) {
          if (id == null || !mounted) return;
          setState(() {
            _nearbyPeers.remove(id);
            _connectedEndpoints.remove(id);
          });
          _sheetSetState?.call(() {});
        },
      );
    } catch (e) {
      debugPrint('Lỗi khởi tạo Nearby: $e');
    }
  }

  // Ngắt kết nối sạch sẽ, tắt service nền và bật lại quảng bá/tìm kiếm nếu đang mở app
  Future<void> _closeAndRestartNearby({int delayMs = 600}) async {
    if (!_isAndroid || _isResetting) return;
    _isResetting = true;
    try {
      await Nearby().stopAllEndpoints();
      await Nearby().stopAdvertising();
      await Nearby().stopDiscovery();
      // [SỬA] Không tắt service nền nếu đang chia sẻ qua điểm phát Wi-Fi
      if (!_hotspotActive) {
        await FlutterForegroundTask.stopService();
      }
    } catch (_) {}

    _connectedEndpoints.clear();
    _nearbyPeers.clear();
    _pendingFiles.clear();
    _resetNotification();
    if (mounted) setState(() {});
    _sheetSetState?.call(() {});

    await Future.delayed(Duration(milliseconds: delayMs));
    _isResetting = false;

    // [SỬA] Dùng _isBusy thay vì _isTransferring
    if (mounted && _isForeground && !_isBusy) {
      await _startAdvertisingAndDiscovery();
    }
  }

  // Gửi tệp (FILE) trước để lấy payloadId, rồi gửi kèm tên + đuôi gốc dạng "payloadId|ten_tep.duoi"
  Future<void> _sendFilesToEndpoint(String endpointId, List<XFile> files) async {
    for (final file in files) {
      final fileName = file.name.contains('.')
          ? file.name
          : file.path.split('/').last;

      final filePayloadId = await Nearby().sendFilePayload(endpointId, file.path);
      _sentFilePayloadIds.add(filePayloadId);
      _sentFileNames[filePayloadId] = fileName;

      await Nearby().sendBytesPayload(
        endpointId,
        Uint8List.fromList(utf8.encode('$filePayloadId|$fileName')),
      );
    }
  }

  void _onConnectionInitiated(String endpointId, ConnectionInfo info) {
    // Dừng quét ngay khi có kết nối tới để tránh xung đột Wi-Fi Direct
    Nearby().stopDiscovery();
    Nearby().stopAdvertising();
    _startKeepAlive();

    Nearby().acceptConnection(
      endpointId,
      onPayLoadRecieved: (endid, payload) async {
        // 1. Nhận gói tên tệp dạng "payloadId|ten_tep.duoi"
        if (payload.type == PayloadType.BYTES && payload.bytes != null) {
          final meta = utf8.decode(payload.bytes!);
          final sepIndex = meta.indexOf('|');
          if (sepIndex != -1) {
            final targetId = int.tryParse(meta.substring(0, sepIndex));
            final fileName = meta.substring(sepIndex + 1);
            if (targetId != null) {
              _pendingPayloadNames[targetId] = fileName;
              await _trySaveReceivedFile(targetId);
            }
          }
          return;
        }

        // 2. Nhận thông tin tệp đang tới -> lưu lại URI theo payload.id, chưa copy vội
        if (payload.type == PayloadType.FILE && payload.uri != null) {
          _pendingPayloadUris[payload.id] = payload.uri!;
        }
      },
      onPayloadTransferUpdate: (endid, update) async {
        if (update.status == PayloadStatus.IN_PROGRESS) {
          _trackProgress(update);
          _updateProgress(update);
        } else if (update.status == PayloadStatus.FAILURE) {
          _finishTransfer(update.id, ok: false);
          _sentFilePayloadIds.remove(update.id);
          _sentFileNames.remove(update.id);
          _pendingPayloadUris.remove(update.id);
          _pendingPayloadNames.remove(update.id);
          _completedFileIds.remove(update.id);
          _showNotify('Truyền tệp thất bại hoặc bị ngắt kết nối.', isError: true);
          if (!_isTransferring) {
            await _closeAndRestartNearby();
          }
          return;
        } else if (update.status == PayloadStatus.SUCCESS) {
          _trackProgress(update);
          _finishTransfer(update.id, ok: true);
        }

        if (update.status != PayloadStatus.SUCCESS) return;

        // Nếu là tệp máy này vừa NHẬN xong 100%
        if (_pendingPayloadUris.containsKey(update.id)) {
          _completedFileIds.add(update.id);
          await _trySaveReceivedFile(update.id);
          return;
        }

        // Nếu là tệp máy này vừa GỬI xong 100%
        if (_sentFilePayloadIds.remove(update.id)) {
          _sentFileNames.remove(update.id);
          _showNotify('Truyền tệp hoàn tất!');
          if (!_isTransferring) {
            // Đợi 1 giây cho máy nhận xử lý xong gói metadata cuối cùng rồi mới ngắt
            await Future.delayed(const Duration(seconds: 1));
            if (!_isTransferring) {
              await _closeAndRestartNearby();
            }
          }
        }
      },
    );
  }

  Future<void> _trySaveReceivedFile(int payloadId) async {
    // Chỉ xử lý khi đã có ĐỦ 3 điều kiện: URI tệp, đã nhận xong 100%, và có tên + đuôi gốc
    if (!_completedFileIds.contains(payloadId) ||
        !_pendingPayloadUris.containsKey(payloadId) ||
        !_pendingPayloadNames.containsKey(payloadId)) {
      return;
    }

    final uri = _pendingPayloadUris.remove(payloadId)!;
    final rawName = _pendingPayloadNames.remove(payloadId)!;
    _completedFileIds.remove(payloadId);

    final originalName = rawName.split('/').last;
    final lowerName = originalName.toLowerCase();
    final isImage = lowerName.endsWith('.jpg') ||
        lowerName.endsWith('.jpeg') ||
        lowerName.endsWith('.png') ||
        lowerName.endsWith('.webp') ||
        lowerName.endsWith('.gif');
    final isVideo = lowerName.endsWith('.mp4') ||
        lowerName.endsWith('.mov') ||
        lowerName.endsWith('.avi') ||
        lowerName.endsWith('.mkv') ||
        lowerName.endsWith('.3gp') ||
        lowerName.endsWith('.webm') ||
        lowerName.endsWith('.m4v');

    final tempPath = '${Directory.systemTemp.path}/$originalName';

    try {
      final copied = await _fileChannel.invokeMethod<bool>(
            'copyFileAndDeleteOriginal',
            {'uri': uri, 'destPath': tempPath},
          ) ??
          false;
      final tempFile = File(tempPath);

      if (!copied || !await tempFile.exists()) {
        _showNotify('Không thể đọc tệp "$originalName".', isError: true);
        return;
      }

      if (isImage) {
        await Gal.putImage(tempPath, album: 'FTFT');
        _showNotify('Đã lưu ảnh "$originalName" vào Thư viện!');
      } else if (isVideo) {
        await Gal.putVideo(tempPath, album: 'FTFT');
        _showNotify('Đã lưu video "$originalName" vào Thư viện!');
      } else {
        final downloadPath = '/storage/emulated/0/Download/$originalName';
        await tempFile.copy(downloadPath);
        _showNotify('Đã lưu "$originalName" vào mục Download!');
      }

      if (await tempFile.exists()) {
        await tempFile.delete();
      }
    } catch (e) {
      _showNotify('Lỗi khi lưu tệp: $e', isError: true);
    } finally {
      // Nhận xong hết tệp thì ngắt kết nối P2P và bật lại trạng thái chờ
      if (!_isTransferring) {
        await _closeAndRestartNearby();
      }
    }
  }

  Future<void> _onConnectionResult(String endpointId, Status status) async {
    if (status == Status.CONNECTED) {
      _connectedEndpoints.add(endpointId);
      if (_pendingFiles.isNotEmpty) {
        final filesToSend = List<XFile>.from(_pendingFiles);
        _pendingFiles.clear();
        await _sendFilesToEndpoint(endpointId, filesToSend);
      }
    } else {
      _connectedEndpoints.remove(endpointId);
      _pendingFiles.clear();
      _showNotify('Không thể kết nối tới thiết bị này.', isError: true);
      await _closeAndRestartNearby();
    }
  }

  // Gửi tới một máy: dừng quét trước khi bắt tay, tự dọn dẹp và thử lại 1 lần nếu lỗi
  Future<void> _sendToPeer(NearbyPeer peer, List<XFile> files,
      {bool isRetry = false}) async {
    await _startKeepAlive();

    // Trường hợp 1: Đã có trong danh sách kết nối -> thử gửi thẳng
    if (_connectedEndpoints.contains(peer.endpointId)) {
      _showNotify('Đang gửi tới ${peer.name} (${peer.device})...');
      try {
        await _sendFilesToEndpoint(peer.endpointId, files);
        return;
      } catch (_) {
        _connectedEndpoints.remove(peer.endpointId);
      }
    }

    // Trường hợp 2: Chưa kết nối -> dừng quét sóng trước rồi mới xin kết nối
    _pendingFiles = files;
    _showNotify('Đang kết nối & gửi tới ${peer.name} (${peer.device})...');
    try {
      await Nearby().stopDiscovery();
      await Nearby().stopAdvertising();
      await Future.delayed(const Duration(milliseconds: 300));

      await Nearby().requestConnection(
        _encodedMyIdentity,
        peer.endpointId,
        onConnectionInitiated: _onConnectionInitiated,
        onConnectionResult: _onConnectionResult,
        onDisconnected: (id) {
          _connectedEndpoints.remove(id);
        },
      );
    } catch (e) {
      final msg = e.toString();

      // 8003: thực tế hai máy vẫn đang kết nối -> gửi thẳng luôn
      if (msg.contains('8003')) {
        _connectedEndpoints.add(peer.endpointId);
        final filesToSend = List<XFile>.from(_pendingFiles);
        _pendingFiles.clear();
        try {
          await _sendFilesToEndpoint(peer.endpointId, filesToSend);
        } catch (sendErr) {
          _connectedEndpoints.remove(peer.endpointId);
          _showNotify('Lỗi gửi tệp: $sendErr', isError: true);
          await _closeAndRestartNearby();
        }
        return;
      }

      // 8007, 8009, 8012: trạng thái kết nối bị rối -> dọn sạch rồi thử lại 1 lần
      final recoverable = msg.contains('8007') ||
          msg.contains('8009') ||
          msg.contains('8012');
      if (recoverable && !isRetry) {
        _pendingFiles.clear();
        _showNotify('Kết nối lỗi, đang dọn dẹp và thử lại...');
        await _closeAndRestartNearby(delayMs: 1000);

        // Đợi máy kia xuất hiện lại (tối đa 8 giây)
        NearbyPeer? again;
        for (var i = 0; i < 16; i++) {
          for (final p in _nearbyPeers.values) {
            if (p.name == peer.name && p.device == peer.device) again = p;
          }
          if (again != null) break;
          await Future.delayed(const Duration(milliseconds: 500));
        }
        if (again == null) {
          _showNotify(
            'Không thấy lại máy kia. Hãy mở app ở máy nhận rồi thử lại.',
            isError: true,
          );
          return;
        }
        await _sendToPeer(again, files, isRetry: true);
        return;
      }

      _pendingFiles.clear();
      _showNotify('Lỗi kết nối: $e', isError: true);
      await _closeAndRestartNearby();
    }
  }

  // Gửi cho máy chưa cài app: web server + mã QR
  //  - Android: tự bật điểm phát Wi-Fi tạm -> 2 mã QR (vào Wi-Fi, mở trang tải)
  //  - Windows: tự bật Mobile Hotspot -> 2 mã QR (vào Wi-Fi, mở trang tải)
  //  - iOS: dùng mạng sẵn có hoặc Điểm truy cập cá nhân -> 1 mã QR (mở trang tải)
  Future<void> _shareViaHotspot(List<XFile> files) async {
    if (_hotspotActive) return;
    final isAndroidHotspot = _isAndroid;

    if (isAndroidHotspot) {
      // Android bắt buộc có quyền Vị trí và bật Vị trí mới tạo được điểm phát
      if (!await Permission.location.isGranted) {
        final r = await Permission.location.request();
        if (!r.isGranted) {
          _showNotify('Cần cấp quyền Vị trí để bật điểm phát Wi-Fi.', isError: true);
          return;
        }
      }
      if (!await Permission.location.serviceStatus.isEnabled) {
        _showNotify('Hãy bật Vị trí (GPS) rồi thử lại.', isError: true);
        return;
      }
    }

    _hotspotActive = true;
    final hs = HotspotShare();
    _hotspot = hs;
    try {
      if (isAndroidHotspot) {
        // Tắt Nearby để nhường sóng cho điểm phát Wi-Fi
        try {
          await Nearby().stopAllEndpoints();
          await Nearby().stopAdvertising();
          await Nearby().stopDiscovery();
        } catch (_) {}
        _connectedEndpoints.clear();
        _nearbyPeers.clear();
        if (mounted) setState(() {});

        await _startKeepAlive();
        _showNotify('Đang bật điểm phát Wi-Fi...');
      } else if (_isWindows &&
          (_winSsid == null || await _getWindowsHotspotIp() == null)) {
        // [Windows] Bật Mobile Hotspot nếu lúc mở app chưa bật được
        _showNotify('Đang bật Mobile Hotspot của Windows...');
        if (await _startWindowsHotspot()) {
          await _waitWindowsHotspotIp();
        }
      }

      final info =
          isAndroidHotspot ? await hs.start(files) : await hs.startLan(files);

      // [Windows] Ghép thông tin Wi-Fi QR của Mobile Hotspot Windows (nếu có)
      String? wifiQr;
      String? ssid;
      String? password;
      String downloadUrl = info.url;

      if (isAndroidHotspot) {
        wifiQr = info.wifiQr;
        ssid = info.ssid;
        password = info.password;
      } else if (_isWindows && _winSsid != null && _winSsid!.isNotEmpty) {
        ssid = _winSsid;
        password = _winPassword;
        wifiQr = _buildWifiQr(ssid!, password);
        final hotspotIp = await _getWindowsHotspotIp();
        if (hotspotIp != null) {
          downloadUrl = Uri.parse(info.url).replace(host: hotspotIp).toString();
        }
      }

      final hasWifiQr = wifiQr != null && wifiQr.isNotEmpty;

      if (isAndroidHotspot) {
        FlutterForegroundTask.updateService(
          notificationText: 'Đang chia sẻ qua mã QR',
        );
      }
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('Gửi cho máy chưa cài app'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasWifiQr) ...[
                  const Text(
                    'Bước 1: máy nhận mở Camera, quét mã này để vào Wi-Fi tạm của bạn.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: 200,
                    height: 200,
                    child: QrImageView(
                      data: wifiQr!,
                      backgroundColor: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  SelectableText('Wi-Fi: $ssid'),
                  if (password != null && password.isNotEmpty)
                    SelectableText('Mật khẩu: $password'),
                  const Divider(height: 28),
                ],
                Text(
                  hasWifiQr
                      ? 'Bước 2: vào Wi-Fi xong, quét tiếp mã này để mở trang tải tệp.'
                      : 'Máy nhận phải ở cùng mạng với iPhone này (cùng Wi-Fi, hoặc vào Điểm truy cập cá nhân bạn đã bật). Sau đó mở Camera, quét mã này để mở trang tải tệp.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: 200,
                  height: 200,
                  child: QrImageView(
                    data: downloadUrl,
                    backgroundColor: Colors.white,
                  ),
                ),
                const SizedBox(height: 4),
                SelectableText(downloadUrl, style: const TextStyle(fontSize: 12)),
                if (!isAndroidHotspot) ...[
                  const SizedBox(height: 8),
                  Text(
                    _isWindows
                        ? 'Giữ ứng dụng mở cho đến khi máy nhận tải xong. Nếu Windows Firewall hỏi quyền, hãy chọn Allow access.'
                        : 'Giữ màn hình sáng và để app ở phía trước cho đến khi máy nhận tải xong.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
                const SizedBox(height: 12),
                ValueListenableBuilder<int>(
                  valueListenable: hs.downloads,
                  builder: (_, n, __) => Text(
                    'Số lượt tải xong: $n',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Dừng chia sẻ'),
            ),
          ],
        ),
      );
    } catch (e) {
      _showNotify('Không thể bắt đầu chia sẻ bằng mã QR: $e', isError: true);
    } finally {
      await hs.stop();
      _hotspot = null;
      _hotspotActive = false;
      await _closeAndRestartNearby();
      if (_isWindows) await _releaseWindowsHotspot(); // [Windows] tắt hotspot do app bật
    }
  }

  // ===================== [PC] Windows nhận file từ điện thoại =====================

  Future<void> _startPcReceiver() async {
    if (!_isWindows) return;
    _pcReceiver ??= PcReceiver(
      deviceName: () => _myName,
      onProgress: _onPcProgress,
      onReceived: _onPcReceived,
      onFailed: _onPcFailed,
    );
    final ok = await _pcReceiver!.start();
    _pcServerOk = ok;
    _pcServerError = ok ? null : _pcReceiver!.lastError;
    if (mounted) setState(() {});
  }

  void _onPcProgress(int id, String name, int received, int total) {
    final info = _transfers.putIfAbsent(
      id,
      () => TransferInfo(id: id, name: name, isSending: false),
    );
    info.name = name;
    info.transferred = received;
    info.total = total;
    if (mounted) setState(() {});
    _pcDialogSetState?.call(() {});
  }

  void _onPcReceived(int id, ReceivedFile f) {
    _pcReceived.insert(0, f);
    _finishTransfer(id, ok: true);
    _pcDialogSetState?.call(() {});
    _showNotify('Đã nhận "${f.name}" (${_mb(f.size)} MB)');
  }

  void _onPcFailed(int id, String name, String reason) {
    _finishTransfer(id, ok: false);
    _pcDialogSetState?.call(() {});
    _showNotify('Nhận "$name" thất bại: $reason', isError: true);
  }

  Future<void> _openPcFolder(String? path) async {
    if (path == null) return;
    try {
      await Process.start('explorer.exe', [path],
          mode: ProcessStartMode.detached);
    } catch (e) {
      _showNotify('Không mở được thư mục: $e', isError: true);
    }
  }

  // Hộp thoại trên Windows: mã QR Wi-Fi + hướng dẫn + danh sách file đã nhận
  Future<void> _showPcReceiveDialog() async {
    if (!_isWindows) return;
    if (!_pcServerOk) await _startPcReceiver(); // thử mở lại nếu trước đó lỗi
    final ips = await pcLocalIps();
    final hotspotIp = await _getWindowsHotspotIp();
    final folder = (await _pcReceiver?.saveDir())?.path;
    if (!mounted) return;

    var hotspotIpNow = hotspotIp; // cập nhật khi người dùng bấm "Bật Mobile Hotspot"
    var starting = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          _pcDialogSetState = setDialogState;
          final hasWifi = _winSsid != null && _winSsid!.isNotEmpty;
          return AlertDialog(
            title: const Text('Nhận file từ điện thoại'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          _pcServerOk ? Icons.check_circle : Icons.error,
                          color: _pcServerOk ? Colors.green : Colors.red,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _pcServerOk
                                ? 'Đang chờ file (cổng $kPcPort)'
                                : (_pcServerError ??
                                    'Chưa mở được máy chủ nhận file'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (hasWifi && hotspotIpNow != null) ...[
                      const Text(
                        'Bước 1: trên điện thoại, mở Camera và quét mã này để vào Wi-Fi của máy tính.',
                      ),
                      const SizedBox(height: 8),
                      Center(
                        child: SizedBox(
                          width: 180,
                          height: 180,
                          child: QrImageView(
                            data: _buildWifiQr(_winSsid!, _winPassword),
                            backgroundColor: Colors.white,
                          ),
                        ),
                      ),
                      Center(child: SelectableText('Wi-Fi: $_winSsid')),
                      if (_winPassword != null && _winPassword!.isNotEmpty)
                        Center(
                          child: SelectableText('Mật khẩu: $_winPassword'),
                        ),
                    ] else ...[
                      const Text(
                        'Mobile Hotspot đang tắt. Bấm nút bên dưới để bật khi cần (app tự tắt khi bạn đóng hộp thoại này). '
                        'Nếu máy tính và điện thoại đã cùng một Wi-Fi thì không cần bật.',
                      ),
                      const SizedBox(height: 8),
                      Center(
                        child: ElevatedButton.icon(
                          onPressed: starting
                              ? null
                              : () async {
                                  setDialogState(() => starting = true);
                                  final ok = await _startWindowsHotspot();
                                  if (ok) {
                                    hotspotIpNow = await _waitWindowsHotspotIp();
                                  }
                                  starting = false;
                                  if (mounted) setState(() {});
                                  _pcDialogSetState?.call(() {});
                                },
                          icon: starting
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.wifi_tethering),
                          label: Text(starting
                              ? 'Đang bật...'
                              : 'Bật Mobile Hotspot'),
                        ),
                      ),
                      if (_winHotspotError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            _winHotspotError!,
                            style: const TextStyle(color: Colors.red, fontSize: 12),
                          ),
                        ),
                    ],
                    const SizedBox(height: 12),
                    const Text(
                      'Bước 2: mở app FTFT trên điện thoại, chọn file rồi bấm "Gửi tới máy tính".',
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Địa chỉ máy tính (nếu app điện thoại hỏi):',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    if (ips.isEmpty)
                      const Text('Chưa có mạng nội bộ nào.')
                    else
                      ...ips.map((ip) => SelectableText(ip)),
                    if (_transfers.isNotEmpty) ...[
                      const Divider(height: 24),
                      _buildTransferCard(),
                    ],
                    if (_pcReceived.isNotEmpty) ...[
                      const Divider(height: 24),
                      const Text(
                        'Đã nhận',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 4),
                      ..._pcReceived.take(8).map(
                            (f) => Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Text(
                                '• ${f.name}  (${_mb(f.size)} MB)',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                    ],
                    if (folder != null) ...[
                      const SizedBox(height: 12),
                      SelectableText(
                        'Lưu tại: $folder',
                        style: const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                    ],
                    const SizedBox(height: 8),
                    const Text(
                      'Nếu điện thoại không kết nối được, hãy cho phép FTFT trong Windows Firewall (chọn cả mạng Private và Public).',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => _openPcFolder(folder),
                child: const Text('Mở thư mục'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Đóng'),
              ),
            ],
          );
        },
      ),
    ).whenComplete(() {
      _pcDialogSetState = null;
      _releaseWindowsHotspot(); // [Windows] đóng hộp thoại thì tắt hotspot do app bật
    });
  }

  // ===================== [PC] Android / iOS gửi file lên máy tính =====================

  // Hộp thoại khi không tự tìm thấy máy tính: hướng dẫn + cho nhập IP thủ công
  Future<String?> _askPcHost(String? initial) async {
    final controller = TextEditingController(text: initial ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Không tìm thấy máy tính'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Hãy kiểm tra:\n'
                '1. Máy tính đang mở app FTFT (bấm "Nhận từ điện thoại" để xem mã Wi-Fi).\n'
                '2. Điện thoại đã quét mã Wi-Fi và đang nối vào Wi-Fi của máy tính '
                '(nếu báo "Không có Internet" hãy chọn Giữ kết nối).\n'
                '3. Thử tắt dữ liệu di động.\n'
                '4. Windows Firewall đã cho phép FTFT.\n\n'
                'Hoặc nhập địa chỉ IP hiện trên màn hình máy tính:',
              ),
              const SizedBox(height: 8),
              TextField(
                controller: controller,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  hintText: kPcDefaultHost,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Hủy'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Thử địa chỉ này'),
          ),
        ],
      ),
    );
    return (result == null || result.isEmpty) ? null : result;
  }

  // Tìm máy tính: tự dò trước, không thấy thì hỏi người dùng nhập IP
  Future<String?> _resolvePcHost(SharedPreferences prefs) async {
    final saved = prefs.getString(_pcHostKey);
    final found = await PcSender.findPc(
      extraHosts: [if (saved != null && saved.isNotEmpty) saved],
    );
    if (found != null) return found;

    if (!mounted) return null;
    final typed = await _askPcHost(saved);
    if (typed == null) return null;
    if (!await PcSender.ping(typed, timeout: const Duration(seconds: 4))) {
      _showNotify('Không kết nối được tới $typed', isError: true);
      return null;
    }
    return typed;
  }

  Future<void> _sendToPc(List<XFile> files) async {
    if (_isWindows || _pcSending || files.isEmpty) return;
    _pcSending = true;
    try {
      if (_isAndroid) {
        // Nhường sóng Wi-Fi cho việc gửi file và giữ app sống khi tắt màn hình
        try {
          await Nearby().stopAllEndpoints();
          await Nearby().stopAdvertising();
          await Nearby().stopDiscovery();
        } catch (_) {}
        _connectedEndpoints.clear();
        _nearbyPeers.clear();
        if (mounted) setState(() {});
        await _startKeepAlive();
      }

      // Android: ép đi qua Wi-Fi (cần thêm code native, không có thì bỏ qua)
      await PcSender.bindWifi();

      _showNotify('Đang tìm máy tính...');
      final prefs = await SharedPreferences.getInstance();
      final host = await _resolvePcHost(prefs);
      if (host == null) return;
      await prefs.setString(_pcHostKey, host);

      var okCount = 0;
      for (final f in files) {
        final name = f.name.isNotEmpty
            ? f.name
            : f.path.split(RegExp(r'[\\/]')).last;
        final id = --_pcUploadSeq;
        final info = TransferInfo(id: id, name: name, isSending: true);
        _transfers[id] = info;
        if (mounted) setState(() {});

        try {
          info.total = await File(f.path).length();
          await PcSender.upload(
            host: host,
            path: f.path,
            name: name,
            onProgress: (sent, total) {
              info.transferred = sent;
              info.total = total;
              if (mounted) setState(() {});
              if (_isAndroid && total > 0) {
                final p = (sent * 100 / total).floor();
                if (p != _lastPercent && p % 5 == 0) {
                  _lastPercent = p;
                  FlutterForegroundTask.updateService(
                    notificationText: 'Đang gửi tới máy tính... $p%',
                  );
                }
              }
            },
          );
          _finishTransfer(id, ok: true);
          okCount++;
        } catch (e) {
          _finishTransfer(id, ok: false);
          _showNotify('Gửi "$name" thất bại: $e', isError: true);
          break;
        }
      }

      if (okCount == files.length) {
        _showNotify('Đã gửi $okCount tệp tới máy tính!');
      }
    } finally {
      _pcSending = false;
      await PcSender.unbindWifi();
      _resetNotification();
      // Android: bật lại quảng bá / quét Nearby
      if (_isAndroid) await _closeAndRestartNearby();
    }
  }

  // Mở bảng chia sẻ của hệ điều hành (Quick Share, AirDrop, Nearby Sharing của Windows...).
  // Các hệ này truyền được cả khi không có internet.
  Future<void> _systemShare(List<XFile> files) async {
    try {
      // iPad bắt buộc phải có vị trí neo cho bảng chia sẻ
      Rect? origin;
      final box = context.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        origin = box.localToGlobal(Offset.zero) & box.size;
      }
      await SharePlus.instance.share(
        ShareParams(files: files, sharePositionOrigin: origin),
      );
    } catch (e) {
      // [Windows] Bắt lỗi phòng trường hợp hệ điều hành không hỗ trợ bảng chia sẻ
      _showNotify('Không thể mở bảng chia sẻ hệ thống: $e', isError: true);
    }
  }

  Future<void> _pickAndShare() async {
    final picked = await FilePicker.pickFiles();
    if (picked.isEmpty) return;

    final files = picked
        .where((f) => f.path != null)
        .map((f) => XFile(f.path!, name: f.name))
        .toList();

    if (files.isEmpty || !mounted) return;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true, // [MỚI] để bảng không bị cắt khi có thêm nút
      // [Windows] Giới hạn chiều ngang bảng chọn để hiển thị gọn trên màn hình máy tính
      constraints: _isWindows ? const BoxConstraints(maxWidth: 520) : null,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            _sheetSetState = setModalState;
            final peers = _nearbyPeers.values.toList();
            return SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_isAndroid) ...[
                      const Text(
                        'Người dùng xung quanh',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 12),
                      if (peers.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 16),
                          child: Row(
                            children: [
                              SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                              SizedBox(width: 12),
                              Text('Đang tìm thiết bị xung quanh...'),
                            ],
                          ),
                        )
                      else
                        SizedBox(
                          height: 110,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: peers.length,
                            separatorBuilder: (_, __) => const SizedBox(width: 16),
                            itemBuilder: (_, index) {
                              final peer = peers[index];
                              return GestureDetector(
                                onTap: () {
                                  Navigator.pop(ctx);
                                  _sendToPeer(peer, files);
                                },
                                child: SizedBox(
                                  width: 92,
                                  child: Column(
                                    children: [
                                      CircleAvatar(
                                        radius: 26,
                                        backgroundColor: Colors.red.shade100,
                                        child: const Icon(Icons.person, color: Colors.red),
                                      ),
                                      const SizedBox(height: 6),
                                      Text(
                                        peer.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                      ),
                                      Text(
                                        peer.device,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: Colors.grey,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                    if (!_isAndroid)
                      const Text(
                        'Chọn cách gửi',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    // [PC] Gửi lên máy tính Windows chạy FTFT (Android và iOS)
                    if (!_isWindows) ...[
                      const Divider(height: 28),
                      const Text(
                        'Gửi tới máy tính',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _sendToPc(files);
                          },
                          icon: const Icon(Icons.computer),
                          label: const Text('Gửi tới máy tính (Windows)'),
                        ),
                      ),
                    ],
                    ...[
                      const Divider(height: 28),
                      const Text(
                        'Chuyển qua ứng dụng',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton.icon(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await _systemShare(files);
                          },
                          icon: const Icon(Icons.share),
                          label: Text(
                            // [Windows] Đổi nhãn cho hệ điều hành Windows
                            _isIOS
                                ? 'Gửi qua AirDrop / chia sẻ của iPhone'
                                : _isWindows
                                    ? 'Gửi qua Nearby Sharing / chia sẻ của Windows'
                                    : 'Gửi qua Quick Share / ứng dụng khác',
                          ),
                        ),
                      ),
                    ],
                    // [MỚI] Nút gửi cho người chưa cài app
                    const Divider(height: 28),
                    const Text(
                      'Máy nhận chưa cài ứng dụng',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _shareViaHotspot(files);
                        },
                        icon: const Icon(Icons.qr_code),
                        label: Text(
                          // [Windows] Windows cũng tự phát Wi-Fi nên không cần cùng mạng ngoài
                          _isIOS
                              ? 'Gửi bằng mã QR (cùng mạng, không cần app)'
                              : 'Gửi bằng mã QR (không cần app)',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    ).whenComplete(() => _sheetSetState = null);
  }

  String _mb(int bytes) => (bytes / 1048576).toStringAsFixed(1);

  void _trackProgress(PayloadTransferUpdate u) {
    final isSending = _sentFilePayloadIds.contains(u.id);
    final isReceiving = _pendingPayloadUris.containsKey(u.id);
    if (!isSending && !isReceiving) return;

    final info = _transfers.putIfAbsent(
      u.id,
      () => TransferInfo(
        id: u.id,
        name: 'Tệp đang truyền',
        isSending: isSending,
      ),
    );
    info.name = _sentFileNames[u.id] ?? _pendingPayloadNames[u.id] ?? info.name;
    info.transferred = u.bytesTransferred;
    info.total = u.totalBytes;

    final now = DateTime.now();
    if (now.difference(_lastUiUpdate).inMilliseconds < 250) return;
    _lastUiUpdate = now;
    if (mounted) setState(() {});
  }

  void _finishTransfer(int id, {required bool ok}) {
    final info = _transfers[id];
    if (info == null) return;
    if (ok) {
      info.transferred = info.total;
      info.done = true;
      info.endedAt = DateTime.now();
      if (mounted) setState(() {});
      Future.delayed(const Duration(seconds: 3), () {
        _transfers.remove(id);
        if (mounted) setState(() {});
      });
    } else {
      _transfers.remove(id);
      if (mounted) setState(() {});
    }
  }

  Widget _buildTransferCard() {
    return Card(
      elevation: 8,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _transfers.values.map((t) {
            final percent = (t.fraction * 100).floor();
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        t.done
                            ? Icons.check_circle
                            : (t.isSending ? Icons.upload : Icons.download),
                        size: 18,
                        color: t.done ? Colors.green : Colors.red,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          t.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      Text(t.done ? 'Xong' : '$percent%'),
                    ],
                  ),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: t.total > 0 ? t.fraction : null,
                    minHeight: 8,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${t.isSending ? "Đang gửi" : "Đang nhận"}: '
                    '${_mb(t.transferred)} / ${_mb(t.total)} MB  •  ${t.speedText}',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  void _showNotify(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.red : Colors.green,
      ),
    );
  }

  // [Windows] Dùng cạnh ngắn nhất (base) để sticker không bị phóng quá to trên màn hình ngang
  Widget _sticker(String file, double left, double top, double width,
    double w, double h, double base) {
  final dpr = MediaQuery.of(context).devicePixelRatio;
  final px = (base * width * dpr).round();
  return Positioned(
    left: w * left,
    top: h * top,
    width: base * width,
    child: RepaintBoundary(
      child: Image.asset(
        'assets/$file',
        cacheWidth: px,                 // giải mã ở đúng kích thước hiển thị
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
      ),
    ),
  );
}

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            final w = box.maxWidth;
            final h = box.maxHeight;
            // [Windows] Trên điện thoại dọc base == w (giữ nguyên 100%), trên PC ngang base == h
            final base = math.min(w, h);
            final btnSize = _isWindows
                ? (base * 0.52).clamp(180.0, 300.0).toDouble()
                : w * 0.62;

            return Stack(
              children: [
                _sticker('s1.gif', 0.06, 0.03, 0.31, w, h, base),
                _sticker('s2.gif', 0.44, 0.03, 0.36, w, h, base),
                _sticker('s3.gif', 0.00, 0.21, 0.33, w, h, base),
                _sticker('s4.gif', 0.70, 0.22, 0.30, w, h, base),
                _sticker('s5.gif', 0.14, 0.65, 0.25, w, h, base),
                _sticker('s6.gif', 0.72, 0.63, 0.25, w, h, base),
                _sticker('s7.gif', 0.05, 0.84, 0.29, w, h, base),
                _sticker('s8.gif', 0.44, 0.81, 0.27, w, h, base),
                Align(
                  alignment: const Alignment(0, -0.1),
                  child: MouseRegion(
                    // [Windows] Hiện con trỏ bàn tay khi rê chuột vào nút tròn
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: _pickAndShare,
                      child: Container(
                        width: btnSize,
                        height: btnSize,
                        alignment: Alignment.center,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [Color(0xFFE53935), Color(0xFF8B0000)],
                          ),
                        ),
                        child: Text(
                          _isWindows ? 'CLICK\nto share' : 'TAP\nto share',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 36,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // [PC] Windows: mở hộp thoại nhận file (mã QR Wi-Fi + danh sách file)
                if (_isWindows)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: ActionChip(
                      backgroundColor: Colors.white,
                      avatar: Icon(
                        _pcServerOk ? Icons.phone_android : Icons.error_outline,
                        size: 16,
                        color: _pcServerOk ? null : Colors.red,
                      ),
                      label: const Text('Nhận từ điện thoại'),
                      onPressed: _showPcReceiveDialog,
                    ),
                  ),
                Positioned(
                  top: 8,
                  right: 8,
                  child: ActionChip(
                    backgroundColor: Colors.white,
                    avatar: const Icon(Icons.edit, size: 16),
                    label: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: w * 0.45),
                      child: Text(
                        _myName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    onPressed: () => _askName(),
                  ),
                ),
                if (_transfers.isNotEmpty)
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 16,
                    child: _buildTransferCard(),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}