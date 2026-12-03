import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

class HotspotInfo {
  final String ssid;
  final String? password;
  final String url;

  HotspotInfo({required this.ssid, required this.password, required this.url});

  // Chuỗi QR chuẩn để camera tự vào Wi-Fi
  String get wifiQr {
    String esc(String s) =>
        s.replaceAllMapped(RegExp(r'([\\;,:"])'), (m) => '\\${m[1]}');
    if (password == null || password!.isEmpty) {
      return 'WIFI:T:nopass;S:${esc(ssid)};;';
    }
    return 'WIFI:T:WPA;S:${esc(ssid)};P:${esc(password!)};;';
  }
}

class HotspotShare {
  static const MethodChannel _channel = MethodChannel('ftft/hotspot');
  HttpServer? _server;
  bool _usedHotspot = false; // chỉ Android mới bật điểm phát

  // Số lượt tải đã hoàn tất (để hiện lên hộp thoại)
  final ValueNotifier<int> downloads = ValueNotifier<int>(0);

  String _nameOf(XFile f) => f.name.isNotEmpty ? f.name : f.path.split('/').last;

  String _randomToken() {
    final r = Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(12, (_) => chars[r.nextInt(chars.length)]).join();
  }

  bool _isPrivate(String ip) {
    if (ip.startsWith('192.168.') || ip.startsWith('10.')) return true;
    return RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip);
  }

  // Bỏ qua mạng di động và giao diện ảo
  bool _isCellularOrVirtual(String n) =>
      n.startsWith('rmnet') ||
      n.startsWith('ccmni') ||
      n.startsWith('dummy') ||
      n.startsWith('tun') ||
      n.startsWith('utun') ||
      n.startsWith('v4-') ||
      n.startsWith('pdp_ip') ||
      n.startsWith('awdl') ||
      n.startsWith('llw');

  // ANDROID: tìm địa chỉ IP của máy này trên điểm phát Wi-Fi vừa bật
  Future<String?> _findHotspotIp() async {
    for (var attempt = 0; attempt < 12; attempt++) {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? fallback;
      for (final i in ifaces) {
        final n = i.name.toLowerCase();
        if (_isCellularOrVirtual(n)) continue;
        for (final a in i.addresses) {
          final ip = a.address;
          if (!_isPrivate(ip)) continue;
          final looksLikeAp = n.startsWith('ap') ||
              n.startsWith('swlan') ||
              n.startsWith('softap') ||
              n == 'wlan1';
          if (looksLikeAp) return ip;
          if (ip.endsWith('.1')) fallback ??= ip;
        }
      }
      if (fallback != null) return fallback;
      await Future.delayed(const Duration(milliseconds: 500));
    }
    return null;
  }

  // iOS / máy tính: tìm IP trên mạng cục bộ có sẵn (Wi-Fi hoặc Điểm truy cập cá nhân)
  Future<String?> _findLanIp() async {
    final ifaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final candidates = <MapEntry<int, String>>[];
    for (final i in ifaces) {
      final n = i.name.toLowerCase();
      if (_isCellularOrVirtual(n)) continue;
      for (final a in i.addresses) {
        final ip = a.address;
        if (!_isPrivate(ip)) continue;
        // Ưu tiên: điểm truy cập cá nhân (bridge*) > Wi-Fi > còn lại
        var score = 2;
        if (n.startsWith('bridge') || n.startsWith('ap') || n.startsWith('swlan')) {
          score = 0;
        } else if (n == 'en0' ||
            n.startsWith('wlan') ||
            n.contains('wi-fi') ||
            n.contains('wifi')) {
          score = 1;
        }
        candidates.add(MapEntry(score, ip));
      }
    }
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => a.key.compareTo(b.key));
    return candidates.first.value;
  }

  // Liệt kê các giao diện mạng để báo lỗi dễ chẩn đoán
  Future<String> _describeInterfaces() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      if (ifaces.isEmpty) return 'không có giao diện mạng nào';
      return ifaces
          .map((i) => '${i.name}=${i.addresses.map((a) => a.address).join(",")}')
          .join('; ');
    } catch (e) {
      return 'không đọc được ($e)';
    }
  }

  Future<HttpServer> _startServer(List<XFile> files, String token) async {
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    server.listen((req) => _handle(req, files, token));
    return server;
  }

  // ANDROID: bật điểm phát Wi-Fi tạm + web server
  Future<HotspotInfo> start(List<XFile> files) async {
    final res = await _channel.invokeMapMethod<String, dynamic>('start');
    _usedHotspot = true;
    final ssid = res?['ssid'] as String?;
    final password = res?['password'] as String?;
    if (ssid == null || ssid.isEmpty) {
      await stop();
      throw Exception('Không đọc được tên Wi-Fi của điểm phát.');
    }

    final ip = await _findHotspotIp();
    if (ip == null) {
      final desc = await _describeInterfaces();
      await stop();
      throw Exception('Không tìm thấy địa chỉ IP của điểm phát. Giao diện mạng: $desc');
    }

    final token = _randomToken();
    final server = await _startServer(files, token);

    return HotspotInfo(
      ssid: ssid,
      password: password,
      url: 'http://$ip:${server.port}/$token/',
    );
  }

  // iOS / máy tính: KHÔNG bật điểm phát, chỉ chạy web server trên mạng đang có
  Future<HotspotInfo> startLan(List<XFile> files) async {
    final ip = await _findLanIp();
    if (ip == null) {
      final desc = await _describeInterfaces();
      throw Exception(
        'Không thấy mạng cục bộ. Hãy nối Wi-Fi hoặc bật Điểm truy cập cá nhân rồi thử lại. '
        'Giao diện mạng: $desc',
      );
    }

    final token = _randomToken();
    final server = await _startServer(files, token);

    return HotspotInfo(
      ssid: '',
      password: null,
      url: 'http://$ip:${server.port}/$token/',
    );
  }

  Future<void> _handle(HttpRequest req, List<XFile> files, String token) async {
    try {
      final segs = req.uri.pathSegments.where((s) => s.isNotEmpty).toList();

      // Sai mã bí mật -> từ chối
      if (segs.isEmpty || segs[0] != token) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }

      // Trang danh sách tệp
      if (segs.length == 1) {
        req.response.headers.contentType = ContentType.html;
        req.response.write(await _page(files, token));
        await req.response.close();
        return;
      }

      // Tải một tệp
      final index = int.tryParse(segs[1]);
      if (index == null || index < 0 || index >= files.length) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final file = File(files[index].path);
      final name = _nameOf(files[index]);
      req.response.headers.contentType = ContentType.binary;
      req.response.headers.set(
        'Content-Disposition',
        "attachment; filename*=UTF-8''${Uri.encodeComponent(name)}",
      );
      req.response.contentLength = await file.length();
      await req.response.addStream(file.openRead());
      await req.response.close();
      downloads.value = downloads.value + 1;
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  String _size(int bytes) {
    if (bytes >= 1048576) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  Future<String> _page(List<XFile> files, String token) async {
    const esc = HtmlEscape();
    final items = StringBuffer();
    for (var i = 0; i < files.length; i++) {
      var size = '';
      try {
        size = _size(await File(files[i].path).length());
      } catch (_) {}
      items.writeln(
        '<li><a href="/$token/$i">${esc.convert(_nameOf(files[i]))}</a>'
        '<span> $size</span></li>',
      );
    }
    return '''<!doctype html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>FTFT Share</title>
<style>
body{font-family:sans-serif;padding:24px;max-width:600px;margin:auto}
h2{color:#c62828}
li{margin:16px 0;font-size:18px;word-break:break-all}
a{color:#1565c0;font-weight:bold}
span{color:#777;font-size:14px}
</style></head>
<body><h2>Tệp được chia sẻ</h2>
<p>Bấm vào tên tệp để tải về.</p>
<ul>$items</ul></body></html>''';
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    if (_usedHotspot) {
      try {
        await _channel.invokeMethod('stop');
      } catch (_) {}
      _usedHotspot = false;
    }
  }
}
