// api.piyazon.top 维吾尔语语音端口（免密钥）。
// 仅处理 Language.uyghur；中文侧仍由 XfyunSpeechPort 负责。
// 传输层可注入，单测用假实现回放，不发任何真实网络请求。
// 实时 ASR 要求的 16k/16bit/单声道 PCM 与 device_audio.dart 录音格式一致，无需转码。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show ContentType, HttpClient, HttpClientRequest, HttpClientResponse, WebSocket;
import 'dart:typed_data';

import 'conversation.dart';
import 'live_asr.dart';
import 'xfyun_speech.dart' show SpeechException;

const String piyazonBaseUrl = 'https://api.piyazon.top';
const String piyazonWsUrl = 'wss://api.piyazon.top';

/// 把 16k/16bit/单声道裸 PCM 封装成 44 字节标准 WAV（供 /v1/transcribe 上传）。
Uint8List pcmToWav(Uint8List pcm, {int sampleRate = 16000}) {
  const int channels = 1;
  const int bitsPerSample = 16;
  final int byteRate = sampleRate * channels * bitsPerSample ~/ 8;
  const int blockAlign = channels * bitsPerSample ~/ 8;
  final int dataSize = pcm.length;
  final Uint8List wav = Uint8List(44 + dataSize);
  final ByteData bd = ByteData.view(wav.buffer);
  void putAscii(int offset, String s) {
    for (int i = 0; i < s.length; i++) {
      wav[offset + i] = s.codeUnitAt(i);
    }
  }
  putAscii(0, 'RIFF');
  bd.setUint32(4, 36 + dataSize, Endian.little);
  putAscii(8, 'WAVE');
  putAscii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, byteRate, Endian.little);
  bd.setUint16(32, blockAlign, Endian.little);
  bd.setUint16(34, bitsPerSample, Endian.little);
  putAscii(36, 'data');
  bd.setUint32(40, dataSize, Endian.little);
  wav.setRange(44, 44 + dataSize, pcm);
  return wav;
}

/// HTTP 响应（可注入，便于单测）。
class PiyazonHttpResponse {
  const PiyazonHttpResponse(this.statusCode, this.body, {this.retryAfter});

  final int statusCode;
  final Uint8List body;
  final String? retryAfter;
}

/// HTTP 传输抽象。
abstract class PiyazonHttpClient {
  Future<PiyazonHttpResponse> post(
    String path, {
    required Uint8List body,
    required String contentType,
  });
}

/// WebSocket 传输抽象。
abstract class PiyazonSocket {
  void send(String text);
  void sendBytes(Uint8List data);
  Stream<Object> get messages;
  Future<void> close();
}

class _DartIoPiyazonHttp implements PiyazonHttpClient {
  _DartIoPiyazonHttp(this.baseUrl);

  final String baseUrl;

  @override
  Future<PiyazonHttpResponse> post(
    String path, {
    required Uint8List body,
    required String contentType,
  }) async {
    final HttpClient client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    try {
      final Uri uri = Uri.parse('$baseUrl$path');
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.contentType = ContentType.parse(contentType);
      req.contentLength = body.length;
      req.add(body);
      final HttpClientResponse res =
          await req.close().timeout(const Duration(seconds: 30));
      final Uint8List data = await _collect(res);
      return PiyazonHttpResponse(
        res.statusCode,
        data,
        retryAfter: res.headers.value('retry-after'),
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<Uint8List> _collect(HttpClientResponse res) async {
    final Completer<Uint8List> done = Completer<Uint8List>();
    final BytesBuilder builder = BytesBuilder();
    res.listen(
      builder.add,
      onDone: () => done.complete(builder.takeBytes()),
      onError: done.completeError,
    );
    return done.future;
  }
}

class _DartIoPiyazonSocket implements PiyazonSocket {
  _DartIoPiyazonSocket(this._ws);

  final WebSocket _ws;

  static Future<PiyazonSocket> connect(String url) async {
    final WebSocket ws =
        await WebSocket.connect(url).timeout(const Duration(seconds: 10));
    return _DartIoPiyazonSocket(ws);
  }

  @override
  void send(String text) => _ws.add(text);

  @override
  void sendBytes(Uint8List data) => _ws.add(data);

  @override
  Stream<Object> get messages => _ws.cast<Object>();

  @override
  Future<void> close() => _ws.close();
}

/// piyazon 语音端口：维语 ASR（文件 + 实时流式）与 TTS。
class PiyazonSpeechPort implements SpeechPort, LiveSpeechPort {
  PiyazonSpeechPort({
    String baseUrl = piyazonBaseUrl,
    String wsUrl = piyazonWsUrl,
    String speaker = 'playful_girl',
    PiyazonHttpClient? http,
    Future<PiyazonSocket> Function(String url)? wsOpener,
    Duration? retryDelay,
  })  : _wsUrl = wsUrl,
        _speaker = speaker,
        _http = http ?? _DartIoPiyazonHttp(baseUrl),
        _wsOpener = wsOpener ?? _DartIoPiyazonSocket.connect,
        _retryDelay = retryDelay ?? const Duration(seconds: 3);

  static const String _boundary =
      '----PiyazonFormBoundary7MA4YWxkTrZu0gW';

  final String _wsUrl;
  final String _speaker;
  final PiyazonHttpClient _http;
  final Future<PiyazonSocket> Function(String url) _wsOpener;
  final Duration _retryDelay;

  @override
  bool get isAvailable => true;

  @override
  Future<String> listen(Uint8List audio, Language language) async {
    if (language != Language.uyghur) {
      throw const SpeechException('piyazon 仅支持维吾尔语语音识别');
    }
    if (audio.isEmpty) {
      throw const SpeechException('没有录到声音');
    }
    final Uint8List wav = pcmToWav(audio);
    final Uint8List body = _multipart('file', 'speech.wav', 'audio/wav', wav);
    final PiyazonHttpResponse res = await _postWithRetry(
      '/v1/transcribe',
      body: body,
      contentType: 'multipart/form-data; boundary=$_boundary',
    );
    final Map<String, dynamic> json = _decodeJson(res.body);
    final String text = (json['text'] as String? ?? '').trim();
    if (text.isEmpty) {
      throw const SpeechException('没有识别到语音，请靠近麦克风再试');
    }
    return text;
  }

  @override
  Future<Uint8List> speak(String text, Language language) async {
    if (language != Language.uyghur) {
      throw const SpeechException('piyazon 仅支持维吾尔语语音合成');
    }
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      return Uint8List(0);
    }
    final Uint8List body = Uint8List.fromList(
      utf8.encode(jsonEncode(<String, Object>{
        'text': trimmed,
        'speaker': _speaker,
        'format': 'mp3',
      })),
    );
    final PiyazonHttpResponse res = await _postWithRetry(
      '/v1/tts',
      body: body,
      contentType: 'application/json; charset=utf-8',
    );
    if (res.body.isEmpty) {
      throw const SpeechException('合成返回空音频');
    }
    return res.body;
  }

  @override
  LiveAsrSession openLiveAsr(Language language) {
    return _PiyazonLiveAsrSession(
      url: '$_wsUrl/v1/transcribe/stream',
      opener: _wsOpener,
    );
  }

  Future<PiyazonHttpResponse> _postWithRetry(
    String path, {
    required Uint8List body,
    required String contentType,
  }) async {
    for (int attempt = 0; attempt < 3; attempt++) {
      final PiyazonHttpResponse res = await _http.post(
        path,
        body: body,
        contentType: contentType,
      );
      if (res.statusCode == 200) {
        return res;
      }
      if (res.statusCode == 429 && attempt < 1) {
        final int secs = int.tryParse(res.retryAfter ?? '') ?? 6;
        await Future<void>.delayed(Duration(seconds: secs.clamp(0, 60).toInt()));
        continue;
      }
      if (res.statusCode == 503 && attempt < 2) {
        await Future<void>.delayed(_retryDelay);
        continue;
      }
      throw SpeechException(_errorMessage(res.body, res.statusCode));
    }
    throw const SpeechException('服务繁忙，请稍后重试');
  }

  static Uint8List _multipart(
    String field,
    String filename,
    String mime,
    Uint8List data,
  ) {
    final List<int> head = utf8.encode(
      '--$_boundary\r\n'
      'Content-Disposition: form-data; name="$field"; filename="$filename"\r\n'
      'Content-Type: $mime\r\n\r\n',
    );
    final List<int> tail = utf8.encode('\r\n--$_boundary--\r\n');
    final BytesBuilder builder = BytesBuilder()
      ..add(head)
      ..add(data)
      ..add(tail);
    return builder.takeBytes();
  }

  static Map<String, dynamic> _decodeJson(Uint8List body) {
    final Object decoded = jsonDecode(utf8.decode(body));
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    throw const SpeechException('服务返回格式异常');
  }

  static String _errorMessage(Uint8List body, int status) {
    try {
      final Map<String, dynamic> json = _decodeJson(body);
      final String? msg = json['message'] as String?;
      if (msg != null && msg.isNotEmpty) {
        return msg;
      }
    } on Object catch (_) {}
    return '语音服务请求失败（HTTP $status）';
  }
}

class _PiyazonLiveAsrSession implements LiveAsrSession {
  _PiyazonLiveAsrSession({
    required String url,
    required Future<PiyazonSocket> Function(String url) opener,
  }) : _connecting = opener(url) {
    // 兜底 listener：受.cancel() 后无人 await _done 时不产生 unhandled error。
    unawaited(_done.future.then<void>(
      (String _) {},
      onError: (Object error, StackTrace stack) {},
    ));
    unawaited(_start());
  }

  final Future<PiyazonSocket> _connecting;
  PiyazonSocket? _socket;
  final List<Uint8List> _pending = <Uint8List>[];
  final StringBuffer _finals = StringBuffer();
  final Completer<String> _done = Completer<String>();
  String? _doneText;
  Object? _error;
  bool _cancelled = false;
  bool _ended = false;

  Future<void> _start() async {
    try {
      final PiyazonSocket socket =
          await _connecting.timeout(const Duration(seconds: 10));
      if (_cancelled) {
        await socket.close();
        return;
      }
      _socket = socket;
      for (final Uint8List chunk in _pending) {
        socket.sendBytes(chunk);
      }
      _pending.clear();
      await for (final Object msg in socket.messages) {
        if (msg is! String) {
          continue;
        }
        final Map<String, dynamic> json;
        try {
          json = PiyazonSpeechPort._decodeJson(
            Uint8List.fromList(utf8.encode(msg)),
          );
        } on Object catch (_) {
          continue;
        }
        final String type = json['type'] as String? ?? '';
        if (type == 'final') {
          final String t = json['text'] as String? ?? '';
          if (t.isNotEmpty) {
            if (_finals.isNotEmpty) {
              _finals.write(' ');
            }
            _finals.write(t);
          }
        } else if (type == 'done') {
          final String t = json['text'] as String? ?? '';
          if (t.isNotEmpty) {
            _doneText = t;
          }
        } else if (type == 'error') {
          _error =
              SpeechException(json['message'] as String? ?? '实时识别出错');
        }
      }
      if (!_done.isCompleted) {
        if (_error != null) {
          _done.completeError(_error!);
        } else {
          _done.complete((_doneText ?? _finals.toString()).trim());
        }
      }
    } on Object catch (e) {
      _error = e;
      if (!_done.isCompleted) {
        _done.completeError(e);
      }
    }
  }

  @override
  void add(Uint8List pcm) {
    if (_cancelled || pcm.isEmpty) {
      return;
    }
    final PiyazonSocket? socket = _socket;
    if (socket != null) {
      socket.sendBytes(pcm);
    } else if (_pending.length < 20) {
      _pending.add(pcm);
    }
  }

  @override
  Future<String> finish() async {
    if (_cancelled) {
      throw const SpeechException('录音已取消');
    }
    final PiyazonSocket? socket = _socket;
    if (socket == null) {
      throw const SpeechException('实时识别连接未建立');
    }
    if (!_ended) {
      _ended = true;
      socket.send('END');
    }
    return _done.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () =>
          throw const SpeechException('识别超时（网络或服务端无响应）'),
    );
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    if (!_done.isCompleted) {
      _done.completeError(const SpeechException('录音已取消'));
    }
    await _socket?.close();
  }
}
