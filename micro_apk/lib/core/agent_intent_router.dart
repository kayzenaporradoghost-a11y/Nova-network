/// Conservative intent routing for direct actions and Android task classification.
class AgentIntentRouter {
  AgentIntentRouter._();

  static bool isAndroidExecutionTask(String input) => RegExp(
    r'android|celular|telefone|smartphone|app|whatsapp|telegram|instagram|facebook|messenger|tiktok|youtube|notifica|permiss[aã]o|acessibilidade|tela|aplicativo|abrir app|toque|digitar|clicar|janela flutuante|pop.?up|aparelho|mobile|mensagem|conversa|manda|enviar|envia|ligar|chamada|verifica|checa|abre|abrir|fecha|navega|pesquisa no celular|volume|som|[áa]udio|silenciar|toque|campainha|alarme',
    caseSensitive: false,
  ).hasMatch(input);

  static Map<String,dynamic>? simpleVolumeAction(String input) {
    final prompt = input.trim().toLowerCase();
    if (prompt.isEmpty || prompt.length > 160 || prompt.contains('?') ||
        RegExp(r'\b(não|nao|nunca|como|explique|explica|qual|quanto|porque)\b').hasMatch(prompt)) {
      return null;
    }
    final hasTarget = RegExp(r'\b(volume|som|áudio|audio|toque|campainha|alarme)\b').hasMatch(prompt);
    if (!hasTarget && !RegExp(r'\b(silencia|silenciar|muta|mutar|desmuta|dessilencia)\b').hasMatch(prompt)) return null;
    final stream = RegExp(r'\b(alarme)\b').hasMatch(prompt)
        ? 'alarm'
        : RegExp(r'\b(toque|campainha)\b').hasMatch(prompt) ? 'ring' : 'media';
    final percent = RegExp(r'\b(\d{1,3})\s*%').firstMatch(prompt);
    if (percent != null) {
      final value = int.tryParse(percent.group(1) ?? '');
      if (value != null && value >= 0 && value <= 100) return {'operation':'set','value':value,'stream':stream};
    }
    if (RegExp(r'\b(silencia|silenciar|muta|mutar|desligar?\s+o\s+som|deixa\s+no\s+mudo)\b').hasMatch(prompt)) {
      return {'operation':'mute','stream':stream};
    }
    if (RegExp(r'\b(desmuta|dessilencia|reativa\s+o\s+som|tira\s+do\s+mudo|restaura\s+o\s+som)\b').hasMatch(prompt)) {
      return {'operation':'unmute','stream':stream};
    }
    if (RegExp(r'\b(abaixa|abaixar|baixa|baixar|diminui|diminuir|reduz|reduzir|desce|descer)\b').hasMatch(prompt)) {
      return {'operation':'down','stream':stream};
    }
    if (RegExp(r'\b(aumenta|aumentar|sobe|subir|eleva|elevar)\b').hasMatch(prompt)) {
      return {'operation':'up','stream':stream};
    }
    return null;
  }

  static String? simpleOpenApp(String input) {
    final prompt = input.trim();
    if (prompt.isEmpty || prompt.length > 80 || prompt.contains('\n')) return null;
    final match = RegExp(
      r'^(?:abre|abrir|abra|open|launch|inicie|iniciar)\s+(?:(?:o|a)\s+)?(?:(?:app|aplicativo|aplicação)\s+(?:do|da|de)?\s*)?(.+?)(?:\s+por favor)?[.!?]*$',
      caseSensitive: false,
    ).firstMatch(prompt);
    if (match == null) return null;
    var app = (match.group(1) ?? '').trim().replaceAll(RegExp(r'[.!?]+$'), '');
    if (app.isEmpty || app.length > 50) return null;
    if ({'app','apps','aplicativo','aplicativos','aplicação','aplicações'}.contains(app.toLowerCase())) return null;
    if (RegExp(r'\b(e|depois|então|mas|manda|enviar|envia|pesquisa|pesquisar|procura|buscar|busca|digita|escreve|abre|fecha|apaga|exclui|compra|paga|transfere|instala|configura|cria|faz|executa|vai|mensagem|conversa|verifica|checa)\b', caseSensitive: false).hasMatch(app)) return null;
    return app;
  }
}
