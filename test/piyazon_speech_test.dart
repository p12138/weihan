// piyazon 维语语音端口单测：全部用假传输，不发任何网络请求。

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:uyghur_interpreter/conversation.dart';
import 'package:uyghur_interpreter/default_speech.dart';
import 'package:uyghur_interpreter/live_asr.dart';
import 'package:uyghur_interpreter/piyazon_speech.dart';
import 'package:uyghur_interpreter/xfyun_speech.dart' show SpeechException;

class _FakeHttp implements PiyazonHttpClient {
  _FakeHttp(this.responses);

  final List<PiyazonHttpResponse> responses;
  final List<String> paths = <String>[];
  final List<Uint8List> bodies = <Uint8List>[];
  final List<String> contentTypes = <String>[];
  int _index = 0;

  @override
  Future<PiyazonHttpResponse> post(
    String path, {
    required Uint8List body,
    required String contentType,
  }) async {
    paths.add(path);
    bodies.add(body);
    contentTypes.add(contentType);
    final PiyazonHttpResponse r =
        responses[_index.clamp(0, responses.length - 1).toInt()];
    _index++;
    return r;
  }
}

class _FakeSocket implements PiyazonSocket {
  _FakeSocket(this.controller);

  final StreamController<Object> controller;
  final List<String> sent = <String>[];
  final List<Uint8List> sentBytes = <Uint8List>[];
  bool closed = false;

  @override
  void send(String text) => sent.add(text);

  @override
  void sendBytes(Uint8List data) => sentBytes.add(data);

  @override
  Stream<Object> get messages => controller.stream;

  @override
  Future<void> close() async {
    closed = true;
    if (!controller.isClosed) {
      controller.close();
    }
  }
}

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('pcmToWav', () {
    test('写入 44 字节标准 WAV 头', () {
      final Uint8List pcm = Uint8List.fromList(<int>[1, 2, 3, 4, 5, 6]);
      final Uint8List wav = pcmToWav(pcm);
      expect(wav.length, 44 + pcm.length);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      final ByteData bd = ByteData.sublistView(wav);
      expect(bd.getUint16(20, Endian.little), 1); // PCM
      expect(bd.getUint16(22, Endian.little), 1); // mono
      expect(bd.getUint32(24, Endian.little), 16000);
      expect(bd.getUint16(34, Endian.little), 16); // 16bit
      expect(bd.getUint32(40, Endian.little), pcm.length);
      expect(wav.sublist(44), pcm);
    });
  });

  group('listen', () {
    test('封装 WAV 并解析 text', () async {
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(200, _utf8('{"text":"ياخشىمۇسىز؟","duration_sec":1.2,"processing_sec":0.3}')),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(
        http: http,
        retryDelay: Duration.zero,
      );
      final String text = await port.listen(
        Uint8List.fromList(<int>[0, 0, 1, 0]),
        Language.uyghur,
      );
      expect(text, 'ياخشىمۇسىز؟');
      expect(http.paths.single, '/v1/transcribe');
      expect(http.contentTypes.single, startsWith('multipart/form-data; boundary='));
      expect(String.fromCharCodes(http.bodies.single.sublist(0, 4)), '--');
    });

    test('空识别抛 SpeechException', () async {
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(200, _utf8('{"text":"  "}')),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: http);
      await expectLater(
        port.listen(Uint8List.fromList(<int>[1, 2]), Language.uyghur),
        throwsA(isA<SpeechException>()),
      );
    });

    test('非维语抛异常', () async {
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: _FakeHttp(<PiyazonHttpResponse>[]));
      await expectLater(
        port.listen(Uint8List.fromList(<int>[1, 2]), Language.chinese),
        throwsA(isA<SpeechException>()),
      );
    });

    test('503 唤醒后重试成功', () async {
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(503, _utf8('{"error":"waking","message":"waking"}')),
        PiyazonHttpResponse(200, _utf8('{"text":"رەھمەت"}')),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(
        http: http,
        retryDelay: Duration.zero,
      );
      expect(
        await port.listen(Uint8List.fromList(<int>[1, 2]), Language.uyghur),
        'رەھمەت',
      );
      expect(http.paths.length, 2);
    });

    test('429 退避后重试成功', () async {
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(429, _utf8('{"error":"rate_limited","message":"slow"}'), retryAfter: '0'),
        PiyazonHttpResponse(200, _utf8('{"text":"ھەئە"}')),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(
        http: http,
        retryDelay: Duration.zero,
      );
      expect(
        await port.listen(Uint8List.fromList(<int>[1, 2]), Language.uyghur),
        'ھەئە',
      );
      expect(http.paths.length, 2);
    });
  });

  group('speak', () {
    test('发出正确 JSON 并返回音频字节', () async {
      final Uint8List audio = _utf8('ID3-fake-mp3');
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(200, audio),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: http);
      final Uint8List result = await port.speak('ياخشىمۇسىز؟', Language.uyghur);
      expect(result, audio);
      expect(http.paths.single, '/v1/tts');
      final Map<String, dynamic> req =
          jsonDecode(utf8.decode(http.bodies.single)) as Map<String, dynamic>;
      expect(req['text'], 'ياخشىمۇسىز؟');
      expect(req['speaker'], 'playful_girl');
      expect(req['format'], 'mp3');
    });

    test('空文本返回空音频', () async {
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: _FakeHttp(<PiyazonHttpResponse>[]));
      expect(await port.speak('   ', Language.uyghur), isEmpty);
    });

    test('非维语抛异常', () async {
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: _FakeHttp(<PiyazonHttpResponse>[]));
      await expectLater(
        port.speak('你好', Language.chinese),
        throwsA(isA<SpeechException>()),
      );
    });

    test('错误 JSON 转为 SpeechException', () async {
      final _FakeHttp http = _FakeHttp(<PiyazonHttpResponse>[
        PiyazonHttpResponse(400, _utf8('{"error":"bad","message":"文本超长"}')),
      ]);
      final PiyazonSpeechPort port = PiyazonSpeechPort(http: http);
      await expectLater(
        port.speak('ياخشىمۇسىز؟', Language.uyghur),
        throwsA(isA<SpeechException>().having(
          (Object e) => (e as SpeechException).message,
          'message',
          '文本超长',
        )),
      );
    });
  });

  group('实时 ASR 会话', () {
    test('add 发送 PCM、finish 发 END、累加 final', () async {
      final StreamController<Object> controller = StreamController<Object>();
      final _FakeSocket socket = _FakeSocket(controller);
      final PiyazonSpeechPort port = PiyazonSpeechPort(
        wsOpener: (String url) async => socket,
      );
      final LiveAsrSession session = port.openLiveAsr(Language.uyghur);
      await Future<void>.delayed(Duration.zero);
      final Uint8List chunk = Uint8List.fromList(<int>[1, 2, 3, 4]);
      session.add(chunk);
      expect(socket.sentBytes, <Uint8List>[chunk]);
      controller.add(_utf8('{"type":"partial","text":"..."}'));
      controller.add(_utf8('{"type":"final","text":"ياخشىمۇسىز"}'));
      controller.add(_utf8('{"type":"final","text":"بۈگۈن"}'));
      controller.add(_utf8('{"type":"done","text":"ياخشىمۇسىز بۈگۈن"}'));
      await controller.close();
      expect(await session.finish(), 'ياخشىمۇسىز بۈگۈن');
      expect(socket.sent, contains('END'));
    });

    test('cancel 不发 END 并关闭连接', () async {
      final StreamController<Object> controller = StreamController<Object>();
      final _FakeSocket socket = _FakeSocket(controller);
      final PiyazonSpeechPort port = PiyazonSpeechPort(
        wsOpener: (String url) async => socket,
      );
      final LiveAsrSession session = port.openLiveAsr(Language.uyghur);
      await Future<void>.delayed(Duration.zero);
      await session.cancel();
      expect(socket.sent, isEmpty);
      expect(socket.closed, isTrue);
    });
  });

  test('ConfigurableSpeechPort 维语侧免 key 可用', () {
    const ConfigurableSpeechPort port = ConfigurableSpeechPort();
    expect(port.isAvailable, isTrue);
  });
}
