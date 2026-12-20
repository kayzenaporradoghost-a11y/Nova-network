import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Cliente de voz ao vivo da NIZY. O PCM é reproduzido em AudioTrack nativo;
/// nenhum áudio de conversa é gravado em arquivo.
class NizyLiveVoiceService {
  static const _secure = FlutterSecureStorage();
  static const _urlKey = 'nizy_live_tts_ws_url_v1';
  static const _tokenKey = 'nizy_live_tts_token_v1';
  static const _audio = MethodChannel('micro/runtime');

  WebSocket? _socket;
  StreamController<dynamic>? _incoming;
  StreamSubscription<dynamic>? _socketSubscription;
  Future<void>? _connecting;
  Future<void> _queueTail = Future<void>.value();
  String _textBuffer = '';
  int _generation = 0;
  bool _speaking = false;
  bool _mutedGeneration = false;
  bool _disposed = false;
  Completer<void>? _activeSpeakAbort;

  bool get isSpeaking => _speaking;

  static const defaultWebsocketUrl = 'wss://vmi3858750.contaboserver.net/tts';

  Future<String> get websocketUrl async =>
      await _secure.read(key: _urlKey) ?? defaultWebsocketUrl;
  Future<String> get token async => await _secure.read(key: _tokenKey) ?? '';

  Future<bool> get isConfigured async {
    final url = await websocketUrl;
    return url.startsWith('wss://');
  }

  Future<void> saveConfig({required String url, required String secret}) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'wss' || uri.host.isEmpty) {
      throw FormatException('Use um endereço WebSocket seguro começando com wss://');
    }
    await _secure.write(key: _urlKey, value: uri.toString());
    if (secret.trim().isEmpty) {
      await _secure.delete(key: _tokenKey);
    } else {
      await _secure.write(key: _tokenKey, value: secret.trim());
    }
    await disconnect();
  }

  Future<void> connect() {
    if (_disposed) return Future<void>.error(StateError('Serviço de voz encerrado.'));
    if (_socket != null && _socket!.readyState == WebSocket.open) {
      return Future<void>.value();
    }
    final pending = _connecting;
    if (pending != null) return pending;
    final future = _connectInternal();
    _connecting = future;
    return future.whenComplete(() {
      if (identical(_connecting, future)) _connecting = null;
    });
  }

  Future<void> _connectInternal() async {
    if (_disposed) throw StateError('Serviço de voz encerrado.');
    if (_socket != null && _socket!.readyState == WebSocket.open) return;
    final url = await websocketUrl;
    // O endpoint público do Lua Nova não usa mais autenticação. Remove também
    // qualquer token legado salvo por versões anteriores do aplicativo.
    await _secure.delete(key: _tokenKey);
    if (url.isEmpty) throw StateError('Endereço do Lua Nova indisponível.');

    final socket = await WebSocket.connect(url);
    socket.pingInterval = const Duration(seconds: 25);
    final incoming = StreamController<dynamic>.broadcast();
    _socket = socket;
    _incoming = incoming;
    _socketSubscription = socket.listen(
      incoming.add,
      onError: incoming.addError,
      onDone: () { if (!incoming.isClosed) incoming.close(); },
      cancelOnError: false,
    );

    try {
      final greetingFuture = incoming.stream.first.timeout(const Duration(seconds: 20));
      final greeting = await greetingFuture;
      if (greeting is! String ||
          (jsonDecode(greeting) as Map<String, dynamic>)['type'] != 'ready') {
        throw StateError('O serviço Lua Nova não confirmou a conexão.');
      }
    } catch (_) {
      await disconnect();
      rethrow;
    }
  }

  void beginResponse() {
    _generation++;
    // Warm the persistent WebSocket while the Nemotron is generating its first tokens.
    unawaited(connect().catchError((_) {}));
    _mutedGeneration = false;
    _textBuffer = '';
  }

  /// Recebe texto incremental do Nemotron e envia frases completas ao TTS.
  /// A fila mantém a ordem e não espera a resposta inteira do modelo.
  void addTextChunk(String chunk) {
    if (_disposed || _mutedGeneration || chunk.isEmpty) return;
    _textBuffer += chunk;
    while (_textBuffer.isNotEmpty) {
      var punctuation = -1;
      final scanLimit = _textBuffer.length > 72 ? 72 : _textBuffer.length;
      for (var i = 0; i < scanLimit; i++) {
        final char = _textBuffer[i];
        if (char == '.' || char == '?' || char == '!' || char == '\n') punctuation = i;
      }
      // Envia a primeira frase assim que a pontuação chega, mesmo quando ela
      // é curta. Sem pontuação, limita o lote para não esperar o fim do modelo.
      final cut = punctuation >= 2
          ? punctuation + 1
          : (_textBuffer.length > 72 ? _textBuffer.lastIndexOf(' ', 72) : -1);
      if (cut < 0) break;
      final phrase = _textBuffer.substring(0, cut).trim();
      _textBuffer = _textBuffer.substring(cut).trimLeft();
      if (phrase.isNotEmpty) _enqueuePhrase(phrase);
    }
  }

  void _enqueuePhrase(String phrase) {
    final generation = _generation;
    _queueTail = _queueTail.then((_) async {
      if (_disposed || generation != _generation || phrase.isEmpty) return;
      try {
        await speak(phrase);
      } catch (_) {
        // A falha de voz não interrompe a resposta textual do agente.
      }
    });
  }

  Future<void> finishResponse() {
    final remaining = _textBuffer.trim();
    _textBuffer = '';
    if (remaining.isNotEmpty) _enqueuePhrase(remaining);
    return _queueTail;
  }

  Future<void> speak(String text) async {
    if (text.trim().isEmpty) return;
    if (_speaking) throw StateError('Já existe uma frase sendo transmitida.');
    await connect();
    final socket = _socket!;
    final incoming = _incoming!;
    _speaking = true;
    var interrupted = false;
    final abort = Completer<void>();
    _activeSpeakAbort = abort;
    final iterator = StreamIterator<dynamic>(incoming.stream);
    socket.add(jsonEncode({'type': 'speak', 'text': text.trim()}));
    Future<void> receiveAudio() async {
      while (await iterator.moveNext()) {
        final frame = iterator.current;
        if (frame is List<int>) {
          await _audio.invokeMethod<void>(
            'nizy_audio_chunk',
            Uint8List.fromList(frame),
          );
          continue;
        }
        if (frame is! String) continue;
        final message = jsonDecode(frame) as Map<String, dynamic>;
        switch (message['type']) {
          case 'audio_start':
            await _audio.invokeMethod<void>('nizy_audio_start');
            break;
          case 'interrupted':
            interrupted = true;
            await _audio.invokeMethod<void>('nizy_audio_flush');
            break;
          case 'audio_end':
            await _audio.invokeMethod<void>(
              interrupted ? 'nizy_audio_flush' : 'nizy_audio_drain',
            );
            return;
          case 'error':
            throw StateError(message['message']?.toString() ?? 'Erro no Lua Nova.');
          case 'pong':
          case 'ready':
            break;
        }
      }
      throw StateError('Conexão de voz encerrada durante a transmissão.');
    }
    try {
      await Future.any<void>([receiveAudio(), abort.future]);
    } catch (_) {
      await disconnect();
      rethrow;
    } finally {
      await iterator.cancel();
      if (identical(_activeSpeakAbort, abort)) _activeSpeakAbort = null;
      _speaking = false;
    }
  }

  Future<void> interrupt() async {
    _generation++;
    final abort = _activeSpeakAbort;
    if (abort != null && !abort.isCompleted) abort.complete();
    _mutedGeneration = true;
    _textBuffer = '';
    if (_speaking && _socket?.readyState == WebSocket.open) {
      _socket!.add(jsonEncode({'type': 'interrupt'}));
    }
    try { await _audio.invokeMethod<void>('nizy_audio_flush'); } catch (_) {}
  }

  Future<void> disconnect() async {
    final socket = _socket;
    _socket = null;
    _speaking = false;
    await _socketSubscription?.cancel();
    _socketSubscription = null;
    if (_incoming != null && !_incoming!.isClosed) await _incoming!.close();
    _incoming = null;
    try { await socket?.close(WebSocketStatus.normalClosure); } catch (_) {}
    try { await _audio.invokeMethod<void>('nizy_audio_flush'); } catch (_) {}
  }

  Future<void> dispose() async {
    _disposed = true;
    _generation++;
    await disconnect();
  }
}
