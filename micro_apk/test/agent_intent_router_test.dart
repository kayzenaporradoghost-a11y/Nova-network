import 'package:flutter_test/flutter_test.dart';
import 'package:micro_apk/core/agent_intent_router.dart';

void main() {
  test('routes only a standalone open-app request', () {
    expect(AgentIntentRouter.simpleOpenApp('Abre o WhatsApp'), 'WhatsApp');
    expect(AgentIntentRouter.simpleOpenApp('abrir app Instagram'), 'Instagram');
    expect(AgentIntentRouter.simpleOpenApp('Open Chrome.'), 'Chrome');
    expect(AgentIntentRouter.simpleOpenApp('Inicie o aplicativo Spotify'), 'Spotify');
  });

  test('does not fast-route requests containing a second action', () {
    expect(AgentIntentRouter.simpleOpenApp('Abre o WhatsApp e manda mensagem'), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abre Instagram e pesquisa reels'), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abre o app e depois configura'), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abra a tela de configurações e ative o Bluetooth'), isNull);
  });

  test('classifies Android tasks for action-first execution', () {
    expect(AgentIntentRouter.isAndroidExecutionTask('Abre o WhatsApp e manda mensagem'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Enviar mensagem para Ana'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Clica e verifica no celular'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Pesquise a história da Roma antiga'), isFalse);
  });

  test('does not misroute generic verification, coding, or research into Android', () {
    expect(AgentIntentRouter.isAndroidExecutionTask('Verifica esse código e corrige o bug'), isFalse);
    expect(AgentIntentRouter.isAndroidExecutionTask('Checa esse relatório para mim'), isFalse);
    expect(AgentIntentRouter.isAndroidExecutionTask('Analisa e verifica a arquitetura do projeto'), isFalse);
    expect(AgentIntentRouter.isAndroidExecutionTask('Pesquise a história da Roma antiga'), isFalse);
  });

  test('detects explicit device actions without generic-verb false positives', () {
    expect(AgentIntentRouter.isAndroidExecutionTask('Abre o WhatsApp'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Verifica as notificações do celular'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Ative a acessibilidade do Android'), isTrue);
    expect(AgentIntentRouter.isAndroidExecutionTask('Manda mensagem para Ana no WhatsApp'), isTrue);
  });

  test('rejects ambiguous or long direct-open prompts', () {
    expect(AgentIntentRouter.simpleOpenApp(''), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abra o aplicativo'), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abra o WhatsApp e me diga o que está acontecendo nesta conversa'), isNull);
  });
}
