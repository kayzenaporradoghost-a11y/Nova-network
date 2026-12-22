enum NetworkVoiceState {
  idle,
  listening,
  processing,
  speaking,
  interrupted,
}

/// Tracks live-voice turns independently from microphone capture restarts.
/// A new turn invalidates callbacks and audio queued by an older turn.
class NetworkVoiceStateMachine {
  int _turnId = 0;
  NetworkVoiceState _state = NetworkVoiceState.idle;

  int get turnId => _turnId;
  NetworkVoiceState get state => _state;
  bool isCurrentTurn(int turnId) => turnId == _turnId;

  int beginTurn({bool bargeIn = false}) {
    _turnId++;
    if (bargeIn) _state = NetworkVoiceState.interrupted;
    _state = NetworkVoiceState.listening;
    return _turnId;
  }

  void startListening() {
    if (_state == NetworkVoiceState.idle ||
        _state == NetworkVoiceState.interrupted) {
      _state = NetworkVoiceState.listening;
    }
  }

  void markProcessing(int turnId) {
    if (isCurrentTurn(turnId)) _state = NetworkVoiceState.processing;
  }

  void markSpeaking(int turnId) {
    if (isCurrentTurn(turnId)) _state = NetworkVoiceState.speaking;
  }

  void resumeListening(int turnId) {
    if (isCurrentTurn(turnId)) _state = NetworkVoiceState.listening;
  }

  /// Invalidates all in-flight work before the live session is closed.
  void stop() {
    _turnId++;
    _state = NetworkVoiceState.idle;
  }
}
