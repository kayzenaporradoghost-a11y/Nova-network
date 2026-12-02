import 'package:flutter_test/flutter_test.dart';
import 'package:micro_apk/core/agent_execution_core.dart';

void main() {
  group('NetworkExecutionPolicy', () {
    test('answers a standalone greeting without a model round-trip', () {
      expect(NetworkExecutionPolicy.simpleGreetingReply(' OI! '),
          'Oi! Estou aqui. Pode me dizer o que você precisa.');
      expect(NetworkExecutionPolicy.simpleGreetingReply('oi, abre o WhatsApp'),
          isNull);
    });

    test('parallelizes only independent read tools', () {
      expect(NetworkExecutionPolicy.canRunInParallel('web_search'), isTrue);
      expect(NetworkExecutionPolicy.canRunInParallel('phone_batch'), isFalse);
      expect(NetworkExecutionPolicy.canRunInParallel('ssh_exec'), isFalse);
      expect(NetworkExecutionPolicy.requiresActionEvidence('pesquise na internet'), isTrue);
      expect(NetworkExecutionPolicy.requiresActionEvidence('me explique como funciona'), isFalse);
      expect(NetworkExecutionPolicy.isActionTool('web_search'), isTrue);
      expect(NetworkExecutionPolicy.isActionTool('phone_open_app_window'), isTrue);
      expect(NetworkExecutionPolicy.isActionTool('phone_double_tap'), isTrue);
      expect(NetworkExecutionPolicy.isActionTool('phone_edit_action'), isTrue);
      expect(NetworkExecutionPolicy.isActionTool('phone_volume'), isTrue);
    });
  });

  group('NetworkActionVerifier', () {
    test('detects nested failed actions', () {
      expect(
        NetworkActionVerifier.failureReason({
          'success': true,
          'completed_steps': [
            {'success': true},
            {'success': false, 'error': 'campo não encontrado'},
          ],
        }),
        'campo não encontrado',
      );
    });

    test('does not confuse a null error field with a failure', () {
      expect(NetworkActionVerifier.failureReason({
        'success': true,
        'error': null,
        'result': {'success': true},
      }), isNull);
    });

    test('marks empty output as unverified, not successful', () {
      expect(NetworkActionVerifier.classify(''), 'unverified');
      expect(NetworkActionVerifier.classify({'success': false}), 'failed');
      expect(NetworkActionVerifier.classify(false), 'failed');
      expect(NetworkActionVerifier.classify({'success': true}), 'verified');
    });
  });

  test('fingerprint is stable for the same input', () {
    expect(NetworkTaskJournal.fingerprint('phone_batch|{}'),
        NetworkTaskJournal.fingerprint('phone_batch|{}'));
    expect(NetworkTaskJournal.fingerprint('phone_batch|{}'),
        isNot(NetworkTaskJournal.fingerprint('phone_batch|{"x":1}')));
  });
}
