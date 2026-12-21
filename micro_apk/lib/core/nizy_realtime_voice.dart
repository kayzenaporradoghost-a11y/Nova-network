import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum NizyVoiceState { idle, listening, processing, speaking, interrupted }

class NizyRealtimeVoice {
  NizyRealtimeVoice({required this.onState, required this.onAssistantStart, required this.onText, required this.onError});
  static const _methods = MethodChannel('micro/runtime');
  static const _pcmEvents = EventChannel('nizy/realtime_pcm');
  static const endpoint = 'wss://vmi3858750.contaboserver.net/v1/realtime?model=LiquidAI%2FLFM3-Audio-2B-GGUF%3ABF16';

  final void Function(NizyVoiceState) onState;
  final VoidCallback onAssistantStart;
  final void Function(String) onText;
  final void Function(String) onError;
  WebSocket? _socket;
  StreamSubscription? _pcmSubscription;
  StreamSubscription? _socketSubscription;
  NizyVoiceState state = NizyVoiceState.idle;
  final List<Uint8List> _preRoll = [];
  int _speechFrames = 0, _silenceFrames = 0, _turnId = 0, _generationId = 0;
  bool _capturingUtterance = false, _closed = false, _responseActive = false;
  String? _activeResponseId;
  String? _discardResponseId;
  int _activeGenerationId = -1;
  bool _cancelPending = false, _queuedResponse = false;
  double _noiseFloor = 260;
  int _reconnectAttempt = 0;
  bool _reconnecting = false;

  void _setState(NizyVoiceState next) { state = next; onState(next); }

  Future<void> start() async {
    _closed = false;
    try {
      _socket = await WebSocket.connect(endpoint, compression: CompressionOptions.compressionOff)
          .timeout(const Duration(seconds: 12));
      _reconnectAttempt = 0;
      _socket!.pingInterval = const Duration(seconds: 15);
      _socketSubscription = _socket!.listen(_onServerEvent, onError: (e) => _fail('WebSocket: $e'),
          onDone: () { if (!_closed) _reconnect(); });
      await _methods.invokeMethod<bool>('nizy_voice_start');
      _pcmSubscription = _pcmEvents.receiveBroadcastStream().listen(_onPcm, onError: (e) => _fail('Microfone: $e'));
      _setState(NizyVoiceState.listening);
    } catch (e) {
      _fail('Não foi possível iniciar voz realtime: $e');
      await stop();
      rethrow;
    }
  }

  void _send(Map<String, dynamic> event) {
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) return;
    socket.add(jsonEncode(event));
  }

  void _onPcm(dynamic event) {
    if (_closed || event is! Map || event['pcm'] is! Uint8List) return;
    final pcm = event['pcm'] as Uint8List;
    final level = _rms(pcm);
    final voiced = level > math.max(560.0, _noiseFloor * 2.35);
    if (!voiced) _noiseFloor = (_noiseFloor * .96) + (level * .04);
    _preRoll.add(pcm);
    if (_preRoll.length > 6) _preRoll.removeAt(0);

    if (voiced) {
      _silenceFrames = 0;
      _speechFrames++;
      if (!_capturingUtterance && _speechFrames >= 2) {
        if (state == NizyVoiceState.speaking || state == NizyVoiceState.processing) _bargeIn();
        _capturingUtterance = true;
        _setState(NizyVoiceState.listening);
        for (final frame in _preRoll) _append(frame);
        _preRoll.clear();
      } else if (_capturingUtterance) {
        _append(pcm);
      }
    } else {
      _speechFrames = 0;
      if (_capturingUtterance) {
        _append(pcm);
        _silenceFrames++;
        if (_silenceFrames >= 24) _finishUtterance();
      }
    }
  }

  double _rms(Uint8List bytes) {
    if (bytes.length < 2) return 0;
    final data = ByteData.sublistView(bytes);
    var sum = 0.0;
    final n = bytes.length ~/ 2;
    for (var i = 0; i < n; i++) { final v = data.getInt16(i * 2, Endian.little).toDouble(); sum += v * v; }
    return math.sqrt(sum / n);
  }

  void _append(Uint8List pcm) {
    _send({'type': 'input_audio_buffer.append', 'audio': base64Encode(pcm)});
  }

  void _finishUtterance() {
    if (!_capturingUtterance) return;
    _capturingUtterance = false;
    _silenceFrames = 0;
    _preRoll.clear();
    _setState(NizyVoiceState.processing);
    _turnId++;
    _generationId++;
    _send({'type': 'input_audio_buffer.commit'});
    if (_cancelPending) {
      _queuedResponse = true;
    } else {
      _send({'type': 'response.create', 'response': {'output_modalities': ['text', 'audio']}});
    }
  }

  Future<void> _bargeIn() async {
    _setState(NizyVoiceState.interrupted);
    _generationId++;
    _turnId++;
    _responseActive = false;
    _discardResponseId = _activeResponseId;
    _activeResponseId = null;
    _cancelPending = true;
    _queuedResponse = false;
    _send({'type': 'response.cancel'});
    try { await _methods.invokeMethod('nizy_voice_flush'); } catch (_) {}
    _setState(NizyVoiceState.listening);
  }

  void _onServerEvent(dynamic raw) {
    if (raw is! String) return;
    Map<String, dynamic> event;
    try { event = Map<String, dynamic>.from(jsonDecode(raw) as Map); } catch (_) { return; }
    final type = event['type']?.toString() ?? '';
    if (type == 'session.created') {
      _send({'type': 'session.update', 'session': {
        'output_modalities': ['text', 'audio'],
        'audio': {
          'input': {'format': {'type': 'audio/pcm', 'rate': 16000}},
          'output': {'format': {'type': 'audio/pcm', 'rate': 24000}}
        },
        'instructions': 'Converse em português brasileiro, com respostas naturais e diretas.'
      }});
    } else if (type == 'response.created') {
      final response = event['response'];
      final responseId = response is Map ? response['id']?.toString() : event['response_id']?.toString();
      if (_cancelPending) {
        _discardResponseId = responseId;
        _responseActive = false;
        return;
      }
      _responseActive = true;
      _activeResponseId = responseId;
      _activeGenerationId = _generationId;
      _setState(NizyVoiceState.speaking);
      onAssistantStart();
    } else if (type == 'response.output_audio.delta' || type == 'response.audio.delta') {
      if (!_responseActive || !_isCurrentResponseEvent(event) || event['response_id']?.toString() == _discardResponseId) return;
      final data = event['delta']?.toString();
      if (data == null || data.isEmpty) return;
      try {
        final pcm = base64Decode(data);
        _methods.invokeMethod('nizy_voice_play', {'pcm': Uint8List.fromList(pcm)});
      } catch (_) {}
    } else if (type == 'response.output_text.delta' || type == 'response.text.delta') {
      if (_responseActive && _isCurrentResponseEvent(event) && event['response_id']?.toString() != _discardResponseId) onText(event['delta']?.toString() ?? '');
    } else if (type == 'response.done') {
      final response = event['response'];
      final doneId = response is Map ? response['id']?.toString() : event['response_id']?.toString();
      if (_cancelPending && (_discardResponseId == null || doneId == _discardResponseId)) {
        _cancelPending = false;
        _discardResponseId = null;
        _responseActive = false;
        _activeResponseId = null;
        _activeGenerationId = -1;
        if (_queuedResponse && !_closed) {
          _queuedResponse = false;
          _setState(NizyVoiceState.processing);
          _send({'type': 'response.create', 'response': {'output_modalities': ['text', 'audio']}});
          return;
        }
      } else if (_activeResponseId != null && (doneId == null || doneId == _activeResponseId)) {
        _responseActive = false;
        _activeResponseId = null;
        _activeGenerationId = -1;
      }
      if (!_closed) _setState(NizyVoiceState.listening);
    } else if (type.endsWith('.error') || type == 'error') {
      final message = (event['error'] is Map ? event['error']['message'] : event['message'])?.toString() ?? 'Erro no servidor de voz.';
      onError(message);
    }
  }

  bool _isCurrentResponseEvent(Map<String, dynamic> event) {
    final incoming = event['response_id']?.toString();
    return _activeResponseId != null && incoming == _activeResponseId && _activeGenerationId == _generationId;
  }

  Future<void> _reconnect() async {
    if (_closed || _reconnecting) return;
    _reconnecting = true;
    while (!_closed) {
      _reconnectAttempt++;
      final exponent = math.min(_reconnectAttempt, 6);
      final delayMs = math.min(30000, 500 * (1 << exponent));
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      if (_closed) break;
      try {
        await _socketSubscription?.cancel();
        _socket = await WebSocket.connect(endpoint, compression: CompressionOptions.compressionOff)
            .timeout(const Duration(seconds: 12));
        _socket!.pingInterval = const Duration(seconds: 15);
        _socketSubscription = _socket!.listen(_onServerEvent,
            onError: (e) => _fail('WebSocket: $e'), onDone: _reconnect);
        _reconnectAttempt = 0;
        _capturingUtterance = false;
        _responseActive = false;
        _activeResponseId = null;
        _activeGenerationId = -1;
        _discardResponseId = null;
        _cancelPending = false;
        _queuedResponse = false;
        _preRoll.clear();
        _setState(NizyVoiceState.listening);
        _reconnecting = false;
        return;
      } catch (_) {}
    }
    _reconnecting = false;
  }

  void _fail(String message) { if (!_closed) { _setState(NizyVoiceState.idle); onError(message); } }

  Future<void> stop() async {
    _closed = true;
    _generationId++;
    _send({'type': 'response.cancel'});
    try { await _methods.invokeMethod('nizy_voice_flush'); } catch (_) {}
    await _pcmSubscription?.cancel();
    await _socketSubscription?.cancel();
    try { await _methods.invokeMethod('nizy_voice_stop'); } catch (_) {}
    try { await _socket?.close(WebSocketStatus.normalClosure); } catch (_) {}
    _socket = null; _capturingUtterance = false; _responseActive = false; _activeResponseId = null; _activeGenerationId = -1; _discardResponseId = null; _cancelPending = false; _queuedResponse = false;
    _setState(NizyVoiceState.idle);
  }
}
