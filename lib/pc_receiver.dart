// Gửi file từ điện thoại (Android / iOS) lên máy tính Windows qua HTTP trong mạng cục bộ.
//
//  - PcReceiver : chạy trên Windows, mở cổng cố định và lưu file vào Downloads\FTFT
//  - PcSender   : chạy trên Android / iOS, tìm máy tính rồi đẩy file lên theo luồng
//
// Giao thức rất đơn giản:
//   GET  /ping              -> "FTFT-OK"
//   POST /upload?name=<tên> -> thân yêu cầu là nội dung file (bắt buộc có Content-Length)

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

const int kPcPort = 8765;

// Windows Mobile Hotspot luôn đặt máy tính ở địa chỉ này
const String kPcDefaultHost = '192.168.137.1';

const String _kAuthHeader = 'x-ftft';
const String _kAuthValue = 'file-to-file-v1';
const String _kPingReply = 'FTFT-OK';

bool _isPrivate(String ip) {
  if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
  return RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip);
}

// Các địa chỉ IP cục bộ của máy này (để hiện cho người dùng nhập tay khi cần)
Future<List<String>> pcLocalIps() async {
  final result = <String>[];
  try {
    final ifaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    for (final i in ifaces) {
      for (final a in i.addresses) {
        if (_isPrivate(a.address)) result.add(a.address);
      }
    }
  } catch (_) {}
  // Đưa địa chỉ của Mobile Hotspot lên đầu
  result.sort((a, b) =>
      (a == kPcDefaultHost ? 0 : 1).compareTo(b == kPcDefaultHost ? 0 : 1));
  return result;
}

class ReceivedFile {
  final String name;
  final String path;
  final int size;
  final DateTime time;

  ReceivedFile({
    required this.name,
    required this.path,
    required this.size,
    required this.time,
  });
}

typedef PcProgressCallback = void Function(
    int id, String name, int received, int total);
typedef PcReceivedCallback = void Function(int id, ReceivedFile file);
typedef PcFailedCallback = void Function(int id, String name, String reason);

// =====================================================================
// WINDOWS: máy chủ nhận file
// =====================================================================
class PcReceiver {
  PcReceiver({
    required this.deviceName,
    this.onProgress,
    this.onReceived,
    this.onFailed,
  });

  final String Function() deviceName;
  final PcProgressCallback? onProgress;
  final PcReceivedCallback? onReceived;
  final PcFailedCallback? onFailed;

  HttpServer? _server;
  String? lastError;
  int _nextId = 1;

  bool get running => _server != null;

  // Thư mục lưu: %USERPROFILE%\Downloads\FTFT
  Future<Directory> saveDir() async {
    final home = Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    final sep = Platform.pathSeparator;
    final dir = Directory('$home${sep}Downloads${sep}FTFT');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<bool> start() async {
    if (_server != null) return true;
    try {
      final server = await HttpServer.bind(InternetAddress.anyIPv4, kPcPort);
      _server = server;
      lastError = null;
      server.listen(_handle, onError: (_) {}, cancelOnError: false);
      return true;
    } catch (e) {
      lastError = 'Không mở được cổng $kPcPort: $e';
      return false;
    }
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    try {
      await s?.close(force: true);
    } catch (_) {}
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final path = req.uri.path;

      if (req.method == 'GET' && path == '/ping') {
        res.headers.contentType = ContentType.text;
        res.headers.set('x-ftft-name', Uri.encodeComponent(deviceName()));
        res.write(_kPingReply);
        await res.close();
        return;
      }

      if (req.method == 'POST' && path == '/upload') {
        await _receive(req);
        return;
      }

      res.statusCode = HttpStatus.notFound;
      await res.close();
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _receive(HttpRequest req) async {
    final res = req.response;

    // Chặn các yêu cầu lạ không phải từ app FTFT
    if (req.headers.value(_kAuthHeader) != _kAuthValue) {
      res.statusCode = HttpStatus.forbidden;
      await res.close();
      return;
    }

    final total = req.contentLength;
    if (total < 0) {
      res.statusCode = HttpStatus.lengthRequired;
      await res.close();
      return;
    }

    final rawName = req.uri.queryParameters['name'] ?? 'file';
    final dir = await saveDir();
    final target = await _uniqueFile(dir, _safeName(rawName));
    final shownName = target.path.split(RegExp(r'[\\/]')).last;
    final part = File('${target.path}.part');
    final id = _nextId++;

    var received = 0;
    final clock = Stopwatch()..start();
    onProgress?.call(id, shownName, 0, total);

    IOSink? sink;
    try {
      sink = part.openWrite();
      // Ghi thẳng xuống đĩa từng khúc, không nạp cả file vào RAM
      await sink.addStream(req.map((chunk) {
        received += chunk.length;
        if (clock.elapsedMilliseconds >= 200) {
          clock.reset();
          onProgress?.call(id, shownName, received, total);
        }
        return chunk;
      }));
      await sink.flush();
      await sink.close();
      sink = null;

      if (received != total) {
        throw const HttpException('Tệp nhận về không đủ dung lượng');
      }
      await part.rename(target.path);
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
      onFailed?.call(id, shownName, '$e');
      try {
        res.statusCode = HttpStatus.internalServerError;
        res.write('ERR');
        await res.close();
      } catch (_) {}
      return;
    }

    onReceived?.call(
      id,
      ReceivedFile(
        name: shownName,
        path: target.path,
        size: total,
        time: DateTime.now(),
      ),
    );

    try {
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({'ok': true, 'name': shownName}));
      await res.close();
    } catch (_) {}
  }

  // Tên file an toàn cho Windows: bỏ đường dẫn, ký tự cấm, tên dành riêng
  String _safeName(String raw) {
    var n = raw.split(RegExp(r'[\\/]')).last;
    n = n.replaceAll(RegExp(r'[<>:"|?*\x00-\x1F]'), '_').trim();
    n = n.replaceAll(RegExp(r'[. ]+$'), '');
    if (n.isEmpty) n = 'file';

    var dot = n.lastIndexOf('.');
    final stem = (dot > 0 ? n.substring(0, dot) : n).toUpperCase();
    if (RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$').hasMatch(stem)) {
      n = '_$n';
    }

    if (n.length > 150) {
      dot = n.lastIndexOf('.');
      final ext = (dot > 0 && n.length - dot <= 20) ? n.substring(dot) : '';
      n = n.substring(0, 150 - ext.length) + ext;
    }
    return n;
  }

  // Nếu trùng tên thì thêm " (1)", " (2)"... trước đuôi file
  Future<File> _uniqueFile(Directory dir, String name) async {
    final sep = Platform.pathSeparator;

    Future<bool> free(File f) async =>
        !await f.exists() && !await File('${f.path}.part').exists();

    var candidate = File('${dir.path}$sep$name');
    if (await free(candidate)) return candidate;

    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var i = 1; i < 1000; i++) {
      candidate = File('${dir.path}$sep$base ($i)$ext');
      if (await free(candidate)) return candidate;
    }
    return File('${dir.path}$sep${DateTime.now().millisecondsSinceEpoch}_$name');
  }
}

// =====================================================================
// ANDROID / iOS: tìm máy tính và gửi file lên
// =====================================================================
class PcSender {
  // Kênh native tùy chọn (chỉ Android) để ép app đi qua Wi-Fi dù Wi-Fi không có Internet.
  // Nếu chưa thêm code native thì các hàm này tự bỏ qua, không gây lỗi.
  static const MethodChannel _net = MethodChannel('ftft/network');

  static Future<bool> bindWifi() async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _net
          .invokeMethod<bool>('bindWifi')
          .timeout(const Duration(seconds: 5));
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> unbindWifi() async {
    if (!Platform.isAndroid) return;
    try {
      await _net.invokeMethod<bool>('unbindWifi').timeout(
            const Duration(seconds: 3),
          );
    } catch (_) {}
  }

  // Kiểm tra có đúng máy tính chạy FTFT ở địa chỉ này không
  static Future<bool> ping(
    String host, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.get(host, kPcPort, '/ping').timeout(timeout);
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join().timeout(timeout);
      return res.statusCode == 200 && body.trim() == _kPingReply;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  // Thử lần lượt: IP Mobile Hotspot của Windows, địa chỉ đã lưu, và địa chỉ ".1" cùng lớp mạng
  static Future<String?> findPc({List<String> extraHosts = const []}) async {
    final candidates = <String>[kPcDefaultHost, ...extraHosts];
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final i in ifaces) {
        final n = i.name.toLowerCase();
        if (n.startsWith('rmnet') ||
            n.startsWith('ccmni') ||
            n.startsWith('pdp_ip') ||
            n.startsWith('dummy') ||
            n.startsWith('tun') ||
            n.startsWith('utun') ||
            n.startsWith('v4-') ||
            n.startsWith('awdl') ||
            n.startsWith('llw')) {
          continue;
        }
        for (final a in i.addresses) {
          if (!_isPrivate(a.address)) continue;
          final p = a.address.split('.');
          if (p.length != 4) continue;
          final gateway = '${p[0]}.${p[1]}.${p[2]}.1';
          if (gateway != a.address) candidates.add(gateway);
        }
      }
    } catch (_) {}

    final unique = candidates.toSet().toList();
    final results = await Future.wait(unique.map((h) => ping(h)));
    for (var i = 0; i < unique.length; i++) {
      if (results[i]) return unique[i];
    }
    return null;
  }

  // Đẩy file lên theo luồng (đọc từng khúc từ ổ đĩa, không nạp cả file vào RAM)
  static Future<void> upload({
    required String host,
    required String path,
    required String name,
    required void Function(int sent, int total) onProgress,
  }) async {
    final file = File(path);
    final total = await file.length();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client.post(
        host,
        kPcPort,
        '/upload?name=${Uri.encodeQueryComponent(name)}',
      );
      req.headers.set(_kAuthHeader, _kAuthValue);
      req.headers.contentType = ContentType.binary;
      req.contentLength = total;

      var sent = 0;
      final clock = Stopwatch()..start();
      await req.addStream(file.openRead().map((chunk) {
        sent += chunk.length;
        if (clock.elapsedMilliseconds >= 200) {
          clock.reset();
          onProgress(sent, total);
        }
        return chunk;
      }));

      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      if (res.statusCode != HttpStatus.ok) {
        throw HttpException('Máy tính trả về mã ${res.statusCode} $body');
      }
      onProgress(total, total);
    } finally {
      client.close(force: true);
    }
  }
}