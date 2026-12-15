import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

/// External audio services. Kilo remains the only language-model provider.
class NetworkVoiceApi {
  static const _storage = FlutterSecureStorage();
  static const _deepgramKey = 'network_voice_deepgram_key_v1';
  static const _elevenKey = 'network_voice_elevenlabs_key_v1';
  static const _voiceIdKey = 'network_voice_elevenlabs_voice_id_v1';
  static const defaultVoiceId = 'EXAVITQu4vr4xnSDxMaL';

  Future<void> saveConfig({
    required String deepgramKey,
    required String elevenLabsKey,
    required String voiceId,
  }) async {
    if (deepgramKey.trim().isEmpty || elevenLabsKey.trim().isEmpty) {
      throw ArgumentError('Informe as duas chaves de API.');
    }
    if (voiceId.trim().isEmpty) throw ArgumentError('Informe o ID da voz.');
    await _storage.write(key: _deepgramKey, value: deepgramKey.trim());
    await _storage.write(key: _elevenKey, value: elevenLabsKey.trim());
    await _storage.write(key: _voiceIdKey, value: voiceId.trim());
  }

  Future<Map<String, String>> readConfig() async => {
    'deepgram': await _storage.read(key: _deepgramKey) ?? '',
    'elevenlabs': await _storage.read(key: _elevenKey) ?? '',
    'voiceId': await _storage.read(key: _voiceIdKey) ?? defaultVoiceId,
  };

  Future<bool> get isConfigured async {
    final config = await readConfig();
    return config['deepgram']!.isNotEmpty && config['elevenlabs']!.isNotEmpty;
  }

  Future<String> transcribe(File audioFile) async {
    final config = await readConfig();
    final key = config['deepgram']!;
    if (key.isEmpty) throw StateError('Configure a chave Deepgram nas configurações de voz.');
    final uri = Uri.https('api.deepgram.com', '/v1/listen', {
      'model': 'nova-3',
      'language': 'pt-BR',
      'smart_format': 'true',
      'punctuate': 'true',
    });
    final bytes = await audioFile.readAsBytes();
    final response = await http.post(
      uri,
      headers: {
        'Authorization': 'Token $key',
        'Content-Type': 'audio/wav',
      },
      body: bytes,
    );
    if (response.statusCode != 200) {
      throw HttpException('Deepgram HTTP ${response.statusCode}: ${response.body}');
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final results = data['results'] as Map<String, dynamic>?;
    final channels = results?['channels'] as List?;
    if (channels == null || channels.isEmpty) return '';
    final alternatives = (channels.first as Map<String, dynamic>)['alternatives'] as List?;
    if (alternatives == null || alternatives.isEmpty) return '';
    return ((alternatives.first as Map<String, dynamic>)['transcript'] ?? '').toString().trim();
  }

  Future<Uint8List> synthesize(String text) async {
    final config = await readConfig();
    final key = config['elevenlabs']!;
    if (key.isEmpty) throw StateError('Configure a chave ElevenLabs nas configurações de voz.');
    final voiceId = Uri.encodeComponent(config['voiceId']!);
    final uri = Uri.https('api.elevenlabs.io', '/v1/text-to-speech/$voiceId/stream', {
      'output_format': 'mp3_44100_128',
    });
    final response = await http.post(
      uri,
      headers: {
        'xi-api-key': key,
        'Content-Type': 'application/json',
        'Accept': 'audio/mpeg',
      },
      body: jsonEncode({
        'text': text,
        'model_id': 'eleven_flash_v2_5',
        'language_code': 'pt',
        'voice_settings': {
          'stability': 0.45,
          'similarity_boost': 0.8,
          'style': 0.2,
          'use_speaker_boost': true,
        },
      }),
    );
    if (response.statusCode != 200) {
      throw HttpException('ElevenLabs HTTP ${response.statusCode}: ${utf8.decode(response.bodyBytes, allowMalformed: true)}');
    }
    return response.bodyBytes;
  }
}
