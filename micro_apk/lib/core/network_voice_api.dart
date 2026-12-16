import 'dart:async';
import 'dart:convert';

import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:shared_preferences/shared_preferences.dart';

/// Voz do NETWORK: reconhecimento e síntese disponibilizados pelo Android.
/// O Kilo continua responsável pela inteligência e pelo histórico da conversa.
class NetworkVoiceApi {
  final stt.SpeechToText _speech = stt.SpeechToText();
  final FlutterTts _tts = FlutterTts();
  bool _initialized = false;
  bool _deliveringResult = false;
  Future<void> Function()? _onSessionEnded;

  Future<bool> get isConfigured async => _initialize();

  Future<bool> _initialize() async {
    if (_initialized) return true;
    _initialized = await _speech.initialize(
      onStatus: (status) {
        if (status != 'listening' && !_deliveringResult) {
          final callback = _onSessionEnded;
          if (callback != null) unawaited(callback());
        }
      },
      onError: (_) {},
      debugLogging: false,
    );
    await _tts.setLanguage('pt-BR');
    await _tts.setSpeechRate(0.48);
    await _tts.setPitch(1.04);
    await _tts.awaitSpeakCompletion(true);
    await _selectPortugueseFemaleVoice();
    return _initialized;
  }

  Future<void> _selectPortugueseFemaleVoice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedVoice = prefs.getString('network_tts_voice_v1');
      if (savedVoice != null) {
        if (savedVoice.isEmpty) return;
        final decoded = Map<String, dynamic>.from(jsonDecode(savedVoice) as Map);
        await _tts.setVoice({'name': decoded['name'].toString(), 'locale': decoded['locale'].toString()});
        return;
      }
      final voices = await _tts.getVoices;
      if (voices is! List) return;
      final candidates = voices.whereType<Map>().where((voice) {
        final locale = (voice['locale'] ?? '').toString().toLowerCase();
        return locale == 'pt-br' || locale == 'pt_br' || locale.startsWith('pt-');
      }).toList();
      if (candidates.isEmpty) return;
      final female = candidates.where((voice) =>
        (voice['gender'] ?? '').toString().toLowerCase() == 'female'
      ).toList();
      final selected = female.isNotEmpty ? female.first : candidates.first;
      await _tts.setVoice({
        'name': selected['name'].toString(),
        'locale': selected['locale'].toString(),
      });
    } catch (_) {
      // Usa a voz padrão em aparelhos cujo mecanismo não expõe a lista de vozes.
    }
  }

  Future<void> startListening({
    required Future<void> Function(String text) onFinalResult,
    required Future<void> Function() onSessionEnded,
  }) async {
    if (!await _initialize()) {
      throw StateError('O reconhecimento de voz do Android não está disponível. Verifique o serviço de reconhecimento de fala do aparelho.');
    }
    _deliveringResult = false;
    _onSessionEnded = onSessionEnded;
    await _speech.listen(
      localeId: 'pt_BR',
      listenFor: const Duration(minutes: 2),
      pauseFor: const Duration(seconds: 6),
      partialResults: true,
      cancelOnError: true,
      listenMode: stt.ListenMode.dictation,
      onResult: (result) {
        final text = result.recognizedWords.trim();
        if (!result.finalResult || text.isEmpty || _deliveringResult) return;
        _deliveringResult = true;
        unawaited(onFinalResult(text));
      },
    );
  }

  Future<void> stopListening() async {
    if (_speech.isListening) await _speech.stop();
  }

  Future<void> speak(String text) async {
    final value = text.trim();
    if (value.isEmpty) return;
    await _initialize();
    final prefs = await SharedPreferences.getInstance();
    await _tts.setSpeechRate(prefs.getDouble('network_tts_rate_v1') ?? 0.48);
    await _tts.setPitch(prefs.getDouble('network_tts_pitch_v1') ?? 1.04);
    await _selectPortugueseFemaleVoice();
    await _tts.speak(value);
  }

  Future<void> stopSpeaking() async {
    await _tts.stop();
  }

  Future<void> stop() async {
    await stopListening();
    await stopSpeaking();
  }
}
