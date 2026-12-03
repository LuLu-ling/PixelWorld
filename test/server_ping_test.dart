import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pcl_pw/core/toolbox.dart';

List<int> _varint(int v) {
  final out = <int>[];
  do {
    var b = v & 0x7f;
    v >>= 7;
    if (v != 0) b |= 0x80;
    out.add(b);
  } while (v != 0);
  return out;
}

List<int> _packet(List<int> body) => [..._varint(body.length), ...body];

/// 读一个 VarInt：返回（值，结束位置），字节不够时返回 null
(int, int)? _readVarint(List<int> b, int at) {
  var v = 0;
  for (var i = 0; i < 5; i++) {
    if (at + i >= b.length) return null;
    v |= (b[at + i] & 0x7f) << (7 * i);
    if (b[at + i] & 0x80 == 0) return (v, at + i + 1);
  }
  throw const FormatException('VarInt 太长');
}

List<int> _status() {
  final json = utf8.encode(
    jsonEncode({
      'version': {'name': '1.21'},
      'players': {'online': 1, 'max': 20},
      'description': 'hi',
    }),
  );
  return _packet([..._varint(0), ..._varint(json.length), ...json]);
}

/// 假服务器：连接立即建立（像本机代理）。TCP 可能把客户端的几个包拼在一起或拆开送达，
/// 所以先攒字节、按长度前缀切出完整的包再处理：第 1 个是握手，第 2 个是状态请求，之后的 0x01 是 Ping。
/// [onStatus] 处理状态请求，[onPing] 处理 Ping（参数是 8 字节负载）
Future<ServerSocket> _fake({
  required Future<void> Function(Socket c) onStatus,
  Future<void> Function(Socket c, List<int> payload)? onPing,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((c) {
    final buf = <int>[];
    var count = 0;
    var busy = Future<void>.value();
    c.listen((d) {
      buf.addAll(d);
      while (true) {
        final len = _readVarint(buf, 0);
        if (len == null || buf.length < len.$2 + len.$1) break;
        final body = buf.sublist(len.$2, len.$2 + len.$1);
        buf.removeRange(0, len.$2 + len.$1);
        count++;
        final id = _readVarint(body, 0)!;
        // 按顺序处理（回包有延迟时也不乱序）
        if (count == 2) {
          busy = busy.then((_) => onStatus(c));
        } else if (count > 2 && id.$1 == 1 && onPing != null) {
          final payload = body.sublist(id.$2);
          busy = busy.then((_) => onPing(c, payload));
        }
      }
    });
  });
  return server;
}

void main() {
  test('延迟用 Ping 包的来回时间，不是建立连接或状态请求的时间', () async {
    // 状态立刻回、Pong 延迟 150ms：只有真的量了 Ping → Pong 才会 ≥ 140（退回状态请求的话接近 0）
    final s = await _fake(
      onStatus: (c) async => c.add(_status()),
      onPing: (c, p) async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        c.add(_packet([..._varint(1), ...p]));
      },
    );
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.online, 1);
    expect(st.latency, greaterThanOrEqualTo(140));
  });

  test('负载不一致的回包不算 Pong', () async {
    final s = await _fake(
      onStatus: (c) async => c.add(_status()),
      onPing: (c, p) async {
        c.add(_packet([..._varint(1), 9, 9, 9, 9, 9, 9, 9, 9])); // 错的负载，立刻回
        await Future<void>.delayed(const Duration(milliseconds: 150));
        c.add(_packet([..._varint(1), ...p]));
      },
    );
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.latency, greaterThanOrEqualTo(140));
  });

  test('服务器不回 Pong 就断开时，用状态请求的来回时间', () async {
    final s = await _fake(
      onStatus: (c) async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        c.add(_status());
        await c.close();
      },
    );
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.version, '1.21');
    expect(st.latency, greaterThanOrEqualTo(140));
  });

  test('状态来得晚、Pong 等到总超时也没来时，返回状态而不是报超时', () async {
    // 状态 3.5 秒才回，之后不回 Pong 也不断开：2 秒的等待会越过 5 秒总超时
    final s = await _fake(
      onStatus: (c) async {
        await Future<void>.delayed(const Duration(milliseconds: 3500));
        c.add(_status());
      },
      onPing: (c, p) async {},
    );
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.version, '1.21');
    expect(st.latency, greaterThanOrEqualTo(3400));
  });
}
