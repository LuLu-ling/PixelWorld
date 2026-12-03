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

/// 假服务器：连接立即建立（像本机代理），状态和 Pong 各延迟 [delay] 才回；[pong] 为 false 时回完状态就断开
Future<ServerSocket> _fake({required Duration delay, bool pong = true}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((c) {
    var sentStatus = false;
    c.listen((d) async {
      if (!sentStatus) {
        sentStatus = true;
        await Future<void>.delayed(delay);
        final json = utf8.encode(
          jsonEncode({
            'version': {'name': '1.21'},
            'players': {'online': 1, 'max': 20},
            'description': 'hi',
          }),
        );
        c.add(_packet([..._varint(0), ..._varint(json.length), ...json]));
        if (!pong) await c.close();
      } else if (pong && d.length >= 2 && d[0] == 9 && d[1] == 1) {
        // Ping 包：长度 9、编号 1、8 字节负载
        await Future<void>.delayed(delay);
        c.add(_packet([..._varint(1), ...d.sublist(2, 10)])); // 原样返回负载
      }
    });
  });
  return server;
}

void main() {
  test('延迟用 Ping 包的来回时间，不是建立连接的时间', () async {
    final s = await _fake(delay: const Duration(milliseconds: 150));
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.online, 1);
    expect(st.latency, greaterThanOrEqualTo(140));
  });

  test('负载不一致的回包不算 Pong', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((c) {
      var sent = false;
      c.listen((d) async {
        if (!sent) {
          sent = true;
          final json = utf8.encode(
            jsonEncode({
              'version': {'name': '1.21'},
              'players': {'online': 0, 'max': 1},
              'description': '',
            }),
          );
          c.add(_packet([..._varint(0), ..._varint(json.length), ...json]));
        } else if (d.length >= 2 && d[0] == 9 && d[1] == 1) {
          c.add(_packet([..._varint(1), 9, 9, 9, 9, 9, 9, 9, 9])); // 错的负载，立刻回
          await Future<void>.delayed(const Duration(milliseconds: 150));
          c.add(_packet([..._varint(1), ...d.sublist(2, 10)]));
        }
      });
    });
    final st = await queryServer('127.0.0.1:${server.port}');
    expect(st.latency, greaterThanOrEqualTo(140));
  });

  test('服务器不回 Pong 就断开时，用状态请求的来回时间', () async {
    final s = await _fake(delay: const Duration(milliseconds: 150), pong: false);
    addTearDown(s.close);
    final st = await queryServer('127.0.0.1:${s.port}');
    expect(st.version, '1.21');
    expect(st.latency, greaterThanOrEqualTo(140));
  });
}
