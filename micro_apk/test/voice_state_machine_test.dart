import 'package:flutter_test/flutter_test.dart';
import 'package:micro_apk/core/voice_state_machine.dart';

void main() {
  group('NetworkVoiceStateMachine', () {
    test('tracks one voice turn through processing and speech', () {
      final machine = NetworkVoiceStateMachine();
      final turn = machine.beginTurn();
      expect(machine.state, NetworkVoiceState.listening);
      machine.markProcessing(turn);
      expect(machine.state, NetworkVoiceState.processing);
      machine.markSpeaking(turn);
      expect(machine.state, NetworkVoiceState.speaking);
      machine.resumeListening(turn);
      expect(machine.state, NetworkVoiceState.listening);
    });

    test('a new turn invalidates callbacks from the previous turn', () {
      final machine = NetworkVoiceStateMachine();
      final previous = machine.beginTurn();
      final current = machine.beginTurn(bargeIn: true);
      expect(current, greaterThan(previous));
      machine.markSpeaking(previous);
      expect(machine.state, NetworkVoiceState.listening);
      machine.markProcessing(current);
      expect(machine.state, NetworkVoiceState.processing);
    });

    test('stop invalidates all pending turns', () {
      final machine = NetworkVoiceStateMachine();
      final turn = machine.beginTurn();
      machine.stop();
      machine.markSpeaking(turn);
      expect(machine.state, NetworkVoiceState.idle);
      expect(machine.isCurrentTurn(turn), isFalse);
    });
  });
}
