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

  test('routes clear volume controls directly without an AI call', () {
    expect(AgentIntentRouter.simpleVolumeAction('baixa o som do meu celular'), {'operation':'down','stream':'media'});
    expect(AgentIntentRouter.simpleVolumeAction('aumenta o volume'), {'operation':'up','stream':'media'});
    expect(AgentIntentRouter.simpleVolumeAction('silencia o celular'), {'operation':'mute','stream':'media'});
    expect(AgentIntentRouter.simpleVolumeAction('coloca o volume em 25%'), {'operation':'set','value':25,'stream':'media'});
    expect(AgentIntentRouter.simpleVolumeAction('abaixa o volume do toque'), {'operation':'down','stream':'ring'});
    expect(AgentIntentRouter.simpleVolumeAction('como baixo o volume?'), isNull);
  });

  test('rejects ambiguous or long direct-open prompts', () {
    expect(AgentIntentRouter.simpleOpenApp(''), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abra o aplicativo'), isNull);
    expect(AgentIntentRouter.simpleOpenApp('Abra o WhatsApp e me diga o que está acontecendo nesta conversa'), isNull);
  });
}
