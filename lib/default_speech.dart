// 默认语音端口：按语言分流。
// 维语（Language.uyghur）走免 key 的 api.piyazon.top；
// 中文（Language.chinese）继续走讯飞 WebAPI（运行时填写凭证）。
// 每次调用按当前设置重建实现，设置页保存讯飞凭证后立刻生效。

import 'dart:typed_data';

import 'conversation.dart';
import 'live_asr.dart';
import 'piyazon_speech.dart';
import 'speech_config.dart';
import 'xfyun_speech.dart';

class ConfigurableSpeechPort implements SpeechPort, LiveSpeechPort {
  const ConfigurableSpeechPort();

  /// 维语侧 piyazon 免 key 恒可用，故语音入口始终开放；
  /// 中文侧所需讯飞凭证由 XfyunSpeechPort 在使用时检查并提示。
  @override
  bool get isAvailable => true;

  @override
  Future<String> listen(Uint8List audio, Language language) =>
      language == Language.uyghur
          ? PiyazonSpeechPort().listen(audio, language)
          : XfyunSpeechPort(config: speechConfig).listen(audio, language);

  @override
  Future<Uint8List> speak(String text, Language language) =>
      language == Language.uyghur
          ? PiyazonSpeechPort().speak(text, language)
          : XfyunSpeechPort(config: speechConfig).speak(text, language);

  @override
  LiveAsrSession openLiveAsr(Language language) =>
      language == Language.uyghur
          ? PiyazonSpeechPort().openLiveAsr(language)
          : XfyunSpeechPort(config: speechConfig).openLiveAsr(language);
}
