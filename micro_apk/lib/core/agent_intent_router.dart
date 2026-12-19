/// Conservative intent routing for direct actions and Android task classification.
class AgentIntentRouter {
  AgentIntentRouter._();

  static bool isAndroidExecutionTask(String input) {
    final value = input.trim();
    if (value.isEmpty) return false;

    // First require an unambiguous device/app reference. Generic verbs such as
    // "verifica", "checa", "manda" and "abre" are common in coding/research
    // requests and must never route those requests into Android automation.
    final explicitTarget = RegExp(
      r'\b(android|celular|telefone|smartphone|aparelho|mobile|na tela|nesta tela|no celular|no telefone|no aparelho|no android|aplicativo|aplicação|app do|app da|whatsapp|telegram|instagram|facebook|messenger|tiktok|youtube|chrome|configurações do sistema|acessibilidade|notificações do celular|janela flutuante|pop.?up)\b',
      caseSensitive: false,
    ).hasMatch(value);
    if (explicitTarget) return true;
    if (RegExp(r'\b(enviar|manda|mandar)\s+(uma\s+)?mensagem\s+(para|pra)\b', caseSensitive: false).hasMatch(value)) {
      return true;
    }

    // Natural mobile commands without naming an app are intentionally narrow.
    return RegExp(
      r'\b(abrir|abra|abre|fechar|fecha|toque|toca|clicar|clica|digitar|digita|escrever|escreve|enviar mensagem|manda mensagem|mandar mensagem|ligar para|fazer chamada|atender chamada)\b.{0,70}\b(app|aplicativo|contato|conversa|mensagem|notificação|notificações|tela|ícone)\b',
      caseSensitive: false,
    ).hasMatch(value);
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
