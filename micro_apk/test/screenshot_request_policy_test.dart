import 'package:flutter_test/flutter_test.dart';
import 'package:micro_apk/core/screenshot_request_policy.dart';

void main() {
  group('userExplicitlyRequestedScreenshot', () {
    test('accepts explicit Portuguese and English requests', () {
      expect(userExplicitlyRequestedScreenshot('tira um print'), isTrue);
      expect(userExplicitlyRequestedScreenshot('faz captura de tela'), isTrue);
      expect(userExplicitlyRequestedScreenshot('pode capturar de tela agora'), isTrue);
      expect(userExplicitlyRequestedScreenshot('take a screenshot'), isTrue);
      expect(userExplicitlyRequestedScreenshot('uma foto da tela'), isTrue);
    });

    test('does not treat ordinary automation as screenshot permission', () {
      expect(userExplicitlyRequestedScreenshot('abre o WhatsApp'), isFalse);
      expect(userExplicitlyRequestedScreenshot('confere se a mensagem chegou'), isFalse);
      expect(userExplicitlyRequestedScreenshot('clica no botão e continua'), isFalse);
    });
  });
}
