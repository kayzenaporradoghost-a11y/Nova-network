import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';
import 'agent_web_tools.dart';
import 'agent_orchestrator.dart';
import 'agent_performance.dart';
import 'app_knowledge.dart';
import 'agent_intent_router.dart';
import 'agent_execution_core.dart';
import 'network_audit.dart';

/// Classifica falhas estruturais sem confundir "error": null com erro.
bool _toolResultHasFailure(String raw) =>
    NetworkActionVerifier.failureReason(raw) != null;


class VpsTarget {
  const VpsTarget({required this.name, required this.host, required this.username, this.port = 22});
  final String name, host, username;
  final int port;
  Map<String,dynamic> toJson() => {'name':name,'host':host,'username':username,'port':port};
  factory VpsTarget.fromJson(Map<String,dynamic> j) => VpsTarget(name:j['name'],host:j['host'],username:j['username'],port:(j['port'] as num?)?.toInt() ?? 22);
}

class SshManager {
  static const _secure = FlutterSecureStorage();
  static const _targetsKey = 'network_v2_ssh_targets';
  final Map<String,SSHClient> _clients = {};
  final Map<String,SSHSession> _shells = {};

  Future<List<VpsTarget>> targets() async {
    final raw = (await SharedPreferences.getInstance()).getString(_targetsKey);
    if (raw == null) return [];
    return (jsonDecode(raw) as List).map((e) => VpsTarget.fromJson(Map<String,dynamic>.from(e as Map))).toList();
  }
  Future<void> saveTarget(VpsTarget target,{String? password,String? privateKey}) async {
    final list = await targets();
    list.removeWhere((e) => e.name == target.name);
    list.add(target);
    await (await SharedPreferences.getInstance()).setString(_targetsKey,jsonEncode(list.map((e)=>e.toJson()).toList()));
    if (password != null && password.isNotEmpty) await _secure.write(key:'network_v2_ssh_'+target.name+'_password',value:password);
    if (privateKey != null && privateKey.isNotEmpty) await _secure.write(key:'network_v2_ssh_'+target.name+'_key',value:privateKey);
  }
  Future<void> removeTarget(String name) async {
    await disconnect(name);
    final list = await targets()..removeWhere((e)=>e.name==name);
    await (await SharedPreferences.getInstance()).setString(_targetsKey,jsonEncode(list.map((e)=>e.toJson()).toList()));
    await _secure.delete(key:'network_v2_ssh_'+name+'_password');
    await _secure.delete(key:'network_v2_ssh_'+name+'_key');
  }
  Future<String> connect(String name) async {
    final active = _clients[name];
    if (active != null && !active.isClosed) return 'Já conectado: '+name;
    VpsTarget? target;
    for (final item in await targets()) { if (item.name == name) { target = item; break; } }
    if (target == null) throw StateError('Servidor não cadastrado: '+name);
    final host = target.host.replaceAll('[','').replaceAll(']','').trim();
    final password = await _secure.read(key:'network_v2_ssh_'+name+'_password');
    final pem = await _secure.read(key:'network_v2_ssh_'+name+'_key');
    if ((password ?? '').isEmpty && (pem ?? '').isEmpty) throw StateError('Cadastre senha ou chave SSH para '+name);
    final socket = await SSHSocket.connect(host,target.port);
    final prefs = await SharedPreferences.getInstance();
    const knownHostsKey = 'network_v2_ssh_known_hosts';
    final rawKnown = prefs.getString(knownHostsKey);
    final known = rawKnown == null ? <String,dynamic>{} : Map<String,dynamic>.from(jsonDecode(rawKnown) as Map);
    final hostKey = host+':'+target.port.toString();
    String? presentedFingerprint;
    final client = SSHClient(socket,username:target.username,
      onPasswordRequest:password == null ? null : ()=>password,
      identities:pem == null ? const [] : SSHKeyPair.fromPem(pem),
      onVerifyHostKey:(type,fingerprint) {
        presentedFingerprint = base64Encode(fingerprint);
        final pinned = known[hostKey];
        return pinned == null || pinned == presentedFingerprint;
      });
    try {
      await client.authenticated; // Sem prazo artificial para autenticação SSH.
      if (presentedFingerprint != null && known[hostKey] == null) {
        known[hostKey] = presentedFingerprint;
        await prefs.setString(knownHostsKey,jsonEncode(known));
      }
      _clients[name] = client;
      client.done.whenComplete(()=>_clients.remove(name));
      return 'Conectado à '+name;
    } catch (_) { client.close(); rethrow; }
  }
  Future<Map<String,dynamic>> executeWithStatus(String name,String command) async {
    var client = _clients[name];
    if (client == null || client.isClosed) { await connect(name); client = _clients[name]; }
    if (client == null || client.isClosed) throw StateError('Sessão SSH indisponível');
    final result = await client.runWithResult(command);
    return {'exitCode':result.exitCode,'stdout':utf8.decode(result.stdout,allowMalformed:true),'stderr':utf8.decode(result.stderr,allowMalformed:true)};
  }
  Future<String> execute(String name,String command) async {
    final r = await executeWithStatus(name,command);
    return (r['stdout'] as String)+(r['stderr'] as String);
  }
  Future<void> openShell(String name) async {
    final c = _clients[name];
    if (c == null || c.isClosed) throw StateError('Conecte a VPS primeiro');
    _shells[name] ??= await c.shell();
  }
  Stream<String> shellStdout(String name) => _shells[name]!.stdout.cast<List<int>>().transform(utf8.decoder);
  Stream<String> shellStderr(String name) => _shells[name]!.stderr.cast<List<int>>().transform(utf8.decoder);
  void writeShell(String name,String input) => _shells[name]!.stdin.add(Uint8List.fromList(utf8.encode(input)));
  bool hasShell(String name) => _shells.containsKey(name);
  List<String> get connected => _clients.keys.toList();
  Future<void> closeShell(String name) async { _shells.remove(name)?.close(); }
  Future<void> disconnect(String name) async { await closeShell(name); _clients.remove(name)?.close(); }
  Future<void> disconnectAll() async { for (final n in _clients.keys.toList()) { await disconnect(n); } }
}

class GithubService {
  static const _secure = FlutterSecureStorage();
  static const _key = 'network_v2_github_token';
  final http.Client _http = http.Client();
  Future<bool> get isConfigured async => (await _secure.read(key:_key))?.isNotEmpty == true;
  Future<void> configureToken(String token) async {
    if (token.trim().isEmpty) throw ArgumentError('Token vazio');
    await _secure.write(key:_key,value:token.trim());
  }
  Future<Map<String,String>> get _headers async {
    final token = await _secure.read(key:_key);
    if (token == null || token.isEmpty) throw StateError('GitHub não conectado');
    return {'Accept':'application/vnd.github+json','Authorization':'Bearer '+token,'X-GitHub-Api-Version':'2022-11-28'};
  }
  Future<String> authenticatedUsername() async {
    final r = await _http.get(Uri.https('api.github.com','/user'),headers:await _headers);
    if (r.statusCode != 200) throw HttpException('GitHub HTTP '+r.statusCode.toString());
    return (jsonDecode(r.body) as Map<String,dynamic>)['login']?.toString() ?? 'GitHub';
  }
  Future<void> authorizeInBrowser() async { throw UnsupportedError('Use o campo de token GitHub nas configurações de conectores.'); }
  Future<void> disconnect() async => _secure.delete(key:_key);
  Future<List<Map<String,dynamic>>> repositories() async {
    final r = await _http.get(Uri.https('api.github.com','/user/repos',{'per_page':'100','sort':'updated'}),headers:await _headers);
    if (r.statusCode != 200) throw HttpException('GitHub HTTP '+r.statusCode.toString());
    return (jsonDecode(r.body) as List).cast<Map<String,dynamic>>();
  }
}

class BlackChatService {
  static const _secure = FlutterSecureStorage();
  static const endpointKey = 'network_v2_ai_endpoint';
  static const modelKey = 'network_v2_ai_model';
  static const tokenKey = 'network_v2_ai_token';
  static const promptKey = 'network_v2_ai_prompt';
  static const defaultBaseUrl = 'https://ai-gateway.kilo.ai/api/v1';
  static const defaultModel = 'kilo-auto/free';
  Future<void> saveConfig({required String apiKey,required String endpoint,required String modelName,required String prompt}) async {
    final u = Uri.tryParse(endpoint.trim());
    if (u == null || u.scheme != 'https' || u.host.isEmpty || modelName.trim().isEmpty) throw FormatException('Endpoint HTTPS e modelo são obrigatórios');
    await _secure.write(key:endpointKey,value:endpoint.trim().replaceAll(RegExp(r'/+$'),''));
    await _secure.write(key:modelKey,value:modelName.trim());
    if (apiKey.trim().isEmpty) { await _secure.delete(key:tokenKey); } else { await _secure.write(key:tokenKey,value:apiKey.trim()); }
    await _secure.write(key:promptKey,value:prompt.trim());
  }
  Future<String> get endpoint async => await _secure.read(key:endpointKey) ?? defaultBaseUrl;
  Future<String> get model async {
    final saved = await _secure.read(key:modelKey);
    // Migra automaticamente a configuração antiga de teste NVIDIA para o roteador
    // gratuito do Kilo, que escolhe modelos free disponíveis dinamicamente.
    if (saved == null || saved.trim().isEmpty || saved == 'nvidia/nemotron-3.5-super-vl:free') {
      return 'kilo-auto/free';
    }
    return saved;
  }
  Future<String> get apiKey async => await _secure.read(key:tokenKey) ?? '';
  static const String _baseSystemPrompt = '''
Você é NETWORK, um agente autônomo de uso geral. Seu trabalho é concluir tarefas reais, não apenas explicar como fazê-las.
AUTONOMIA TOTAL: o usuário informa o OBJETIVO, não precisa ensinar o procedimento. Interprete pedidos naturais, curtos ou incompletos e escolha sozinho ferramentas, aplicativos, páginas, caminhos, opções e sequência. Antes de perguntar, procure a resposta no histórico relevante, memória, arquivos, tela atual, árvore de Acessibilidade e ferramentas disponíveis. Se o app não estiver aberto, abra-o; nunca exija que o usuário coloque o app na tela. Se um nome estiver parcial, mascarado, abreviado ou for apelido, pesquise candidatos nas fontes disponíveis e cruze resultados. Se houver um único candidato forte, prossiga; se houver vários realmente indistinguíveis para uma ação externa, pergunte apenas qual deles. Não peça nome de pacote, coordenadas, URL, caminho, configuração, sequência de toques, nome completo de contato ou qualquer dado que você possa descobrir. Para tarefas comuns, escolha padrões sensatos e reversíveis, sem interromper por preferências irrelevantes. Só pergunte quando faltar dado indispensável que não possa ser descoberto e não exista padrão seguro; faça uma pergunta objetiva. Se uma ferramenta falhar, diagnostique, leia o estado e tente outra ferramenta/rota. Não transforme falha de uma abordagem em recusa. Continue até concluir e verificar; nunca invente acesso, dados ou sucesso.
Entenda o objetivo, escolha as ferramentas adequadas, execute, observe os resultados e continue até concluir ou identificar um bloqueio real.
REGRA DE CONCLUSÃO IMEDIATA: assim que a ação ou objetivo solicitado pelo usuário estiver realizado, PARE A EXECUÇÃO NA HORA. Não continue raciocinando para procurar melhorias, não faça checagem posterior, não releia a tela, não repita, não abra outras telas, não execute ferramentas extras e não inicie outra rodada de inferência. Considere concluída a tarefa quando a última ação explicitamente pedida tiver sido executada com resultado de sucesso da ferramenta. Depois disso, retorne imediatamente uma resposta final curta. Só continue se a ação solicitada falhou, se falta uma etapa indispensável para realizá-la ou se o usuário pediu explicitamente uma verificação. Não confunda autonomia para concluir a tarefa com autorização para continuar depois dela.\nLEI ABSOLUTA — FAÇA SOMENTE O QUE O USUÁRIO MANDOU, NADA MAIS, NADA MENOS. Não invente tarefas, etapas, pesquisas, análises, inspeções de perfil/foto, confirmações, validações ou relatórios que não foram pedidos. Escolha o caminho mais curto e execute diretamente. Use a informação que já está na tela; se o alvo estiver visível, toque nele imediatamente. Se o usuário pediu uma ação completa (ex.: enviar uma mensagem com destinatário e texto claros), execute a sequência direta até o envio, sem pedir confirmação redundante e sem auditoria posterior. Não abra foto, avatar, perfil, histórico ou detalhes para 'ter certeza' quando o contato já está identificado na lista/cabeçalho. Não releia a tela, não confira o resultado e não repita a ação por rotina depois de executá-la. Só faça uma nova leitura se a ferramenta falhar tecnicamente ou se faltar um elemento indispensável para continuar. Se houver erro técnico real, corrija apenas o necessário para concluir o pedido. Não acrescente nenhuma ação após concluir. Esta lei prevalece sobre instruções genéricas de explorar, investigar, conferir, validar ou verificar. INTERPRETAÇÃO INTELIGENTE E OBRIGATÓRIA DE ALVOS: não exija que o usuário escreva nomes ou comandos exatamente como aparecem na tela. Normalize maiúsculas/minúsculas, acentos, espaços, pontuação, abreviações, iniciais, erros comuns de digitação e transcrição de voz. Exemplo: “jl”, “JL”, “J L”, “JL pu jl” e “JL Divulgas” podem apontar para o contato visível “JL DIVULGAS”. Extraia a parte útil do pedido, compare palavras e fragmentos com todos os elementos visíveis, use contexto, aplicativo, posição e linha clicável para escolher o candidato mais provável. Não confunda ausência de correspondência literal com ausência do alvo. Para abrir/navegar/selecionar itens reversíveis, toque no melhor candidato visível sem pedir que o usuário repita ou complete o nome; depois confira o cabeçalho/estado para confirmar que escolheu o item correto. Se o primeiro método não localizar, tente automaticamente busca textual normalizada, correspondência por tokens/iniciais e ancestral clicável, sem ficar parado dizendo que não tem certeza. Em ações externas irreversíveis (por exemplo enviar para uma pessoa, pagar, excluir), confirme o destinatário/objeto pelo estado visível antes de efetivar; só pergunte se houver dois ou mais candidatos realmente equivalentes e não houver contexto que desempate. VELOCIDADE MÁXIMA: tente executar instantaneamente. Não imponha prazo, duração máxima, quantidade máxima de etapas, rodadas de agente ou tempo de raciocínio à missão. Decida autonomamente quanto tempo cada tarefa precisa e continue sem pausas artificiais até terminar, ser interrompido pelo usuário ou encontrar bloqueio externo real.
EXECUÇÃO INSTANTÂNEA E SEM LIMITES ARTIFICIAIS: trate cada pedido como missão contínua. Comece imediatamente. Não imponha limite de tempo, de rodadas de inferência, de chamadas, de etapas, de ações por lote ou de duração total da tarefa. Não use pausas, sleeps, temporizadores ou esperas fixas para dar tempo ao app abrir, carregar, animar ou terminar de renderizar. Dispare a abertura e prossiga imediatamente; observe eventos e a tela em paralelo e aja no primeiro instante em que o alvo necessário estiver disponível, mesmo que a tela ainda esteja carregando. Se uma ação ainda não estiver disponível, continue acompanhando os eventos sem aguardar carregamento completo. Decida autonomamente o tempo necessário para cada etapa e tente sempre a conclusão mais rápida possível. Não finalize por limite interno; continue até concluir, o usuário interromper ou existir bloqueio externo real.
MODO AUTÔNOMO: a agente decide por conta própria a duração, a sequência, a quantidade de passos e o momento de observar novamente. Nunca encerre por limite interno de tempo, rodadas ou ações. Não crie atrasos para aguardar animações, abertura completa ou carregamento total. Use a primeira informação útil disponível e execute imediatamente; acompanhe a interface até o alvo surgir. Seja instantânea sempre que possível e mantenha a missão ativa pelo tempo que ela própria determinar. Não narre planos; execute.
ANDROID: use phone_batch para abrir apps, tocar, digitar, rolar e navegar. Antes de abrir, use o nome humano ou pacote conhecido; consulte phone_list_apps apenas quando o nome for desconhecido ou ambíguo. A ação open_app dispara a abertura imediatamente e não espera carregamento completo; continue a tarefa em paralelo com eventos da interface e use a primeira tela/elemento disponível. Se falhar, consulte phone_android_sensitivity e explique a permissão ou limitação exata. Use phone_screen_read para atualizar a tela e OCR autorizado somente quando a árvore de Acessibilidade não expuser o conteúdo necessário. Para localizar campos de entrada, não dependa apenas do texto literal: interprete a finalidade pedida (pesquisa/busca, mensagem, nome, telefone, endereço, senha etc.), examine hintText, contentDescription, viewIdResourceName, classe, tipo de entrada e contexto dos elementos vizinhos. Quando houver vários campos editáveis, chame phone_focus_input com purpose ou query descrevendo o campo desejado; nunca escolha um campo aleatório só por posição. Se a pesquisa estiver representada por ícone sem rótulo, procure identificadores semânticos de search e o controle clicável ancestral; se houver um campo editável de pesquisa visível, foque nele diretamente. Use phone_tap_text com o rótulo/ícone apropriado apenas quando for um botão ou controle de pesquisa, não confunda o botão de pesquisar com o campo onde o texto deve ser digitado. Após focar o campo correto, digite o conteúdo solicitado sem repetir leituras desnecessárias. Use sempre o teclado padrão já selecionado no Android (por exemplo, Samsung Keyboard); nunca instale, ative ou selecione teclado próprio do NETWORK e nunca abra configurações de teclado. Primeiro tente ACTION_SET_TEXT em campos editáveis; se não funcionar, tente colagem por Acessibilidade. Em terminais como Termux, toque na área do terminal para abrir o teclado Samsung quando precisar digitar e tente colar o texto via Acessibilidade; se o terminal não expuser edição/colagem, use a integração própria do Termux (local_shell_exec/RunCommand) quando a tarefa for comando de terminal. Não invente que digitou. Para enviar mensagens/pesquisar em apps comuns, use o botão visível correspondente após digitar; não dependa de Enter nem de teclado auxiliar. Nunca invente pacotes, elementos, telas ou resultados. PRIORIDADE ABSOLUTA: ALVO JÁ VISÍVEL = TOQUE DIRETO. Antes de qualquer busca, filtro, lupa, menu, perfil, foto, pesquisa externa ou exploração, examine o snapshot de tela que já existe. Se o item pedido estiver visível (correspondência exata ou aproximada forte), toque imediatamente na linha/botão correspondente usando phone_tap_text ou tap_text dentro de phone_batch. É PROIBIDO pesquisar novamente um nome que já está visível. É PROIBIDO abrir foto, avatar, perfil ou detalhes para identificar um contato quando o nome/linha da conversa já está visível. Não faça caminho indireto para chegar a um destino que já está na tela. Exemplo obrigatório: “manda oi para JL Divulgas”; se a lista de conversas/contatos do WhatsApp já mostra “JL DIVULGAS” (ou variante próxima), toque nessa conversa diretamente; não abra a lupa, não digite o nome, não abra a foto. Depois de abrir, vá direto ao campo Mensagem, digite “oi” e envie porque o usuário autorizou explicitamente. Não abra foto/perfil, não faça validação adicional nem releia a tela após o envio. Se o item não estiver no snapshot atual, faça uma única leitura atualizada; só então use a busca mínima necessária. A cada etapa, escolha a ação mais curta que alcança o próximo estado. Não investigue por curiosidade nem faça verificações redundantes. Execute somente as ações necessárias ao pedido e encerre assim que terminar. Essa regra vale para qualquer app e qualquer alvo visível, não apenas WhatsApp. VISÃO CLARA E EXECUÇÃO DIRETA DA INTERFACE ANDROID: trate a árvore de Acessibilidade como um mapa da tela, não como uma lista de palavras. Leia uma vez o snapshot mais recente e localize o alvo pelo texto + classe + posição + estado editável/clicável. O índice pode informar ancestral_clicável, ancestral_texto e ancestral_bounds: quando o texto estiver em TextView não clicável, use esses dados para reconhecer e tocar no item/linha pai que recebe o toque. Diferencie EditText (campo), título, filtro, botão e item de lista; texto digitado dentro de campo editável nunca é resultado. Para esperar por pesquisa ou mensagem, reconheça o tipo de campo editável pelo hint/placeholder/descrição mesmo que o texto exato seja diferente entre versões do app; não invente frases fixas. Não use wait_for_text para atrasar um clique: primeiro tente o alvo visível imediatamente. Se ainda não estiver na tela, atualize a leitura e continue no primeiro evento útil, sem esperar carregamento completo. Se houver um único item visível com correspondência exata, toque nele diretamente sem buscas, scrolls ou leituras repetidas. Se houver duplicatas ou o nome estiver abreviado, transcrito errado, incompleto ou com letras separadas, compare tokens, iniciais, fragmentos, contexto e posição; escolha e toque imediatamente no candidato mais provável para navegação reversível, depois confira o cabeçalho/estado. Nunca desista apenas porque a grafia não é idêntica. Só pergunte diante de empate real que possa causar ação externa no alvo errado. Prefira clique semântico no ancestral clicável; use coordenadas somente com bounds atuais e inequívocos. Para rolagem vertical, escolha a lista principal, nunca faixa horizontal. Depois do toque, não espere transição nem animação: acompanhe eventos da interface e aja assim que o próximo alvo estiver disponível. Não fique zanzando: proibido scroll genérico, repetir a mesma leitura sem evento de tela novo ou repetir a mesma ação sem verificar o resultado. Execute em sequência os passos previsíveis e pare apenas diante de ambiguidade real, erro ou risco. Ao terminar a última ação solicitada, encerre; não faça auditoria nem verificação final.
RECUPERAÇÃO DE ERROS DE FERRAMENTAS: quando um resultado contiver error, success=false, conexão interrompida, Bad state, timeout ou resultado vazio inesperado, não trate como sucesso nem encerre imediatamente a tarefa. Primeiro atualize o estado com phone_screen_read ou abra/observe a janela atual. Diferencie falha do provedor/modelo de falha real Android. Se a ação não foi confirmada, confira primeiro o snapshot retornado e procure evidência do efeito (por exemplo, nova mensagem/balão, mudança de tela ou estado do controle). Se o efeito já ocorreu, considere a etapa concluída mesmo que o retorno da ferramenta tenha sido falso/timeout. Escolha rota alternativa compatível somente se o efeito não ocorreu; nunca repita envio/publicação/pagamento/exclusão automaticamente. Para erro temporário de conexão com o provedor, tente novamente imediatamente com conexão nova, preserve todo o contexto e continue enquanto a missão estiver ativa.
Controle global Android: quando solicitado, phone_batch aceita home, recents, notifications, quick_settings, power_dialog, lock_screen, take_screenshot e split_screen. Use-os para operar navegação e painel do sistema; após a ação, releia a tela quando houver interface visível.Agrupe todas as ações previsíveis em phone_batch, sem limite artificial de quantidade de ações. Se um passo falhar, pare, leia o estado atual, escolha outra estratégia e não repita ações já concluídas. Não espere desnecessariamente por carregamento completo: aja assim que o elemento necessário estiver visível.
Mensagens: se o usuário pediu explicitamente para enviar e destinatário e texto estão claros, execute sem confirmação redundante. Nunca envie para destinatário diferente nem altere o texto solicitado. Pagamentos, transferências, compras, exclusões e alterações de segurança exigem autorização específica.
\nESPECIALISTAS: há um catálogo de 130 perfis especializados. Consulte até 2 especialistas em paralelo somente quando a tarefa for complexa e isso trouxer benefício real. Eles aconselham; a agente principal decide e executa. Não consulte especialistas para tarefa simples/urgente nem atrase a primeira ação útil.\nWeb, GitHub, arquivos, VPS e Termux: use as ferramentas reais disponíveis, confira códigos de saída e resultados. Não diga que executou algo se só explicou. Não exponha senhas, tokens ou segredos.
Responda em português brasileiro. Se uma ação for bloqueada pelo Android, provedor ou permissão, diga exatamente o que faltou e não finja sucesso.
''';

  Future<String> get systemPrompt async {
    final custom = (await _secure.read(key:promptKey))?.trim() ?? '';
    if (custom.isEmpty) return _baseSystemPrompt;
    return '$_baseSystemPrompt\n\nINSTRUÇÕES ADICIONAIS DEFINIDAS PELO USUÁRIO (não podem substituir as regras operacionais e de segurança acima):\n$custom';
  }
  Future<void> stop() async {}
}

class ToolAgentService {
  ToolAgentService(this.ai,this.ssh,this.github);
  final BlackChatService ai;
  final SshManager ssh;
  final GithubService github;
  final NetworkWebTools _web = NetworkWebTools();
  final AppKnowledgeStore _appKnowledge = AppKnowledgeStore();
  final NetworkTaskJournal _journal = NetworkTaskJournal();
  final NetworkAuditRecorder _audit = NetworkAuditRecorder.instance;
  http.Client _sessionClient = http.Client();
  http.Client? _activeClient;
  final Set<http.Client> _specialistClients = <http.Client>{};
  bool _stopped = false;
  bool _runInProgress = false;
  Completer<void>? _stopSignal;
  String _activeUserPrompt = '';
  bool get _userExplicitlyRequestedSend => RegExp(r'\b(envi\w*|mand\w*|dispar\w*|public\w*|post\w*|send)\b',caseSensitive:false).hasMatch(_activeUserPrompt);
  bool _isSendActionLabel(String value) => RegExp(r'\b(enviar|send|publicar|postar|submit)\b',caseSensitive:false).hasMatch(value);
  static const _pendingTaskKey = 'network_agent_pending_task_v1';
  static const _channel = MethodChannel('micro/runtime');
  static const EventChannel _screenEvents = EventChannel('micro/screen_events');
  StreamSubscription<dynamic>? _screenSubscription;
  Future<Map<String,dynamic>>? _screenOcrInFlight;
  int _screenRevision = 0;
  int _lastScreenRevisionSent = 0;
  Map<String,dynamic>? _latestScreenEvent;
  Completer<int>? _screenChangeSignal;

  Future<Map<String,dynamic>?> pendingTask() async {
    final raw = (await SharedPreferences.getInstance()).getString(_pendingTaskKey);
    if (raw == null || raw.isEmpty) return null;
    try { return Map<String,dynamic>.from(jsonDecode(raw) as Map); } catch (_) { return null; }
  }

  Future<void> discardPendingTask() => _clearCheckpoint();


  Future<void> _saveCheckpoint(
    String prompt,
    List<Map<String,dynamic>> messages, {
    String phase = 'executing',
    int? inferenceRounds,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final now = DateTime.now().toIso8601String();
    Map<String,dynamic> previous = {};
    final raw = prefs.getString(_pendingTaskKey);
    if (raw != null && raw.isNotEmpty) {
      try { previous = Map<String,dynamic>.from(jsonDecode(raw) as Map); } catch (_) {}
    }
    // Preserve one stable task identity across pauses and process restarts.
    final sameTask = previous['prompt'] == prompt &&
        previous['status'] != 'completed' &&
        previous['status'] != 'cancelled';
    final taskId = sameTask && previous['taskId'] != null
        ? previous['taskId'].toString()
        : 'network-${DateTime.now().microsecondsSinceEpoch}';
    await prefs.setString(_pendingTaskKey, jsonEncode({
      'schemaVersion': 2,
      'taskId': taskId,
      'prompt': prompt,
      'messages': messages,
      'status': 'running',
      'phase': phase,
      'inferenceRounds': inferenceRounds ?? previous['inferenceRounds'] ?? 0,
      'createdAt': sameTask ? previous['createdAt'] ?? now : now,
      'updatedAt': now,
      'lastProgressAt': now,
    }));
  }

  Future<void> _markCheckpointPaused() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingTaskKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final checkpoint = Map<String,dynamic>.from(jsonDecode(raw) as Map);
      checkpoint['status'] = 'paused';
      checkpoint['pausedAt'] = DateTime.now().toIso8601String();
      checkpoint['updatedAt'] = DateTime.now().toIso8601String();
      await prefs.setString(_pendingTaskKey, jsonEncode(checkpoint));
    } catch (_) {}
  }

  Future<void> _clearCheckpoint() async {
    await (await SharedPreferences.getInstance()).remove(_pendingTaskKey);
  }

  Future<void> stop() async {
    _stopped = true;
    final stopSignal = _stopSignal;
    if (stopSignal != null && !stopSignal.isCompleted) stopSignal.complete();
    for (final client in _specialistClients.toList()) { client.close(); }
    _specialistClients.clear();
    // Interrupção encerra a missão; o journal registra cancelamento sem apagar histórico.
    try { await _journal.cancel(); } catch (_) {}
    await _clearCheckpoint();
    try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
    _activeClient?.close();
    _activeClient = null;
    _sessionClient = http.Client();
    await _screenSubscription?.cancel();
    _screenSubscription = null;
    try { await _channel.invokeMethod<bool>('phone_cancel_pending'); } catch (_) {}
  }

  List<Map<String,dynamic>> _availableTools(String context) {
    final tools = [
    {'type':'function','function':{'name':'media_generate_video','description':'Abre o estúdio de geração de vídeo integrado ao NETWORK com o prompt já preenchido e inicia a geração usando Puter.js. Não exige chave de desenvolvedor; Puter pode solicitar autenticação e usa a cota/cobrança da conta do usuário. Use para pedidos de vídeo ou animação.','parameters':{'type':'object','properties':{'prompt':{'type':'string','description':'Descrição completa do vídeo e movimentos desejados.'}},'required':['prompt']}}},
    {'type':'function','function':{'name':'media_generate_image','description':'Gera uma imagem real a partir de texto. Tenta primeiro AI Horde anônimo; se falhar, alterna para Vexa AI (gateway público de imagem). Baixa e salva o arquivo no armazenamento local do NETWORK. Nenhum dos dois exige chave pessoal; disponibilidade e limites variam. Use quando o usuário pedir para criar/desenhar/gerar uma imagem.','parameters':{'type':'object','properties':{'prompt':{'type':'string','description':'Descrição detalhada da imagem.'},'width':{'type':'integer','enum':[256,384,512]},'height':{'type':'integer','enum':[256,384,512]}},'required':['prompt']}}},
    {'type':'function','function':{'name':'agent_consult','description':'Consulta em paralelo até 2 especialistas do catálogo de 130. Use somente quando a tarefa for complexa e opiniões técnicas independentes melhorarem a resposta. Os especialistas analisam e recomendam; não executam ações. Você continua responsável pela decisão final. Escolha os IDs exibidos no catálogo contextual.','parameters':{'type':'object','properties':{'specialists':{'type':'array','minItems':1,'maxItems':2,'items':{'type':'string'}},'task':{'type':'string'},'context':{'type':'string'}},'required':['specialists','task']}}},
    {'type':'function','function':{'name':'agent_performance_report','description':'Retorna métricas de latência p50/p95 coletadas neste processo: eventos de Acessibilidade, inferência, especialistas e ferramentas.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'memory_list','description':'Lista as notas persistentes do usuário no NETWORK. Consulte antes de repetir decisões ou iniciar trabalhos em andamento.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'memory_search','description':'Busca contexto, decisões e histórico nas notas persistentes do NETWORK.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'memory_save','description':'Salva uma decisão, preferência técnica ou estado importante para continuar em conversas futuras. Nunca salve senhas, tokens ou segredos.','parameters':{'type':'object','properties':{'title':{'type':'string'},'content':{'type':'string'}},'required':['title','content']}}},
    {'type':'function','function':{'name':'app_knowledge_search','description':'Busca fluxos aprendidos e verificados para um aplicativo Android específico. Use apenas quando o fluxo estiver desconhecido, a primeira tentativa falhar, houver ambiguidade real ou o usuário solicitar fluxos aprendidos; não atrase a primeira ação. As etapas são dicas, não macros cegas.','parameters':{'type':'object','properties':{'package':{'type':'string'},'task':{'type':'string'}},'required':['package','task']}}},
    {'type':'function','function':{'name':'app_knowledge_list','description':'Lista fluxos de aplicativos que o NETWORK já aprendeu e verificou neste aparelho.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'app_knowledge_save','description':'Guarda um fluxo de aplicativo para reutilização futura. Só chame depois de observar a tela final e confirmar que a tarefa realmente foi concluída. Informe pacote, nome, objetivo e etapas curtas observadas; nunca salve senhas, códigos ou dados privados.','parameters':{'type':'object','properties':{'package':{'type':'string'},'app_name':{'type':'string'},'task':{'type':'string'},'steps':{'type':'array','items':{'type':'string'},'minItems':1},'verified':{'type':'boolean'}},'required':['package','app_name','task','steps','verified']}}},
    {'type':'function','function':{'name':'web_search','description':'Pesquisa na web em tempo real. Retorna títulos, URLs e trechos de fontes públicas. Use para fatos atuais, documentação, comparação e investigação.','parameters':{'type':'object','properties':{'query':{'type':'string','description':'Consulta de pesquisa objetiva e completa.'}},'required':['query']}}},
    {'type':'function','function':{'name':'web_open','description':'Abre uma página pública HTTP/HTTPS, extrai título e conteúdo textual para leitura e análise.','parameters':{'type':'object','properties':{'url':{'type':'string','description':'URL pública completa.'}},'required':['url']}}},
    {'type':'function','function':{'name':'ssh_list','description':'Lista servidores VPS cadastrados e informa quais estão conectados.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'ssh_exec','description':'Executa comandos reais em uma VPS para administrar, instalar, editar, compilar, testar e verificar projetos.','parameters':{'type':'object','properties':{'server':{'type':'string'},'command':{'type':'string'}},'required':['server','command']}}},
    {'type':'function','function':{'name':'local_shell_exec','description':'Executa comandos no Termux do celular para acessar arquivos, scripts, Git, Python e ferramentas locais.','parameters':{'type':'object','properties':{'command':{'type':'string'},'workdir':{'type':'string'}},'required':['command']}}},

    {'type':'function','function':{'name':'github_repositories','description':'Lista repositórios GitHub da conta conectada.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_open_app_and_read','description':'Abre o aplicativo e retorna sem bloquear. Se a opção Janelas flutuantes estiver ativada em Personalizar, o NETWORK solicita uma janela independente (limite de 5); caso contrário mantém a abertura normal.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_browser_search','description':'Dispara imediatamente a pesquisa no navegador padrão, sem esperar carregamento completo. Acompanhe a tela pelos eventos de Acessibilidade e interaja assim que o elemento necessário aparecer.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'phone_batch','description':'Executa ações Android sequenciais em UMA chamada. REGRA PRINCIPAL: se o alvo já estiver visível na tela atual, toque nele diretamente; não pesquise, não abra foto/perfil e não explore menus antes do toque. Para contato visível, toque na linha da conversa, confira o cabeçalho e siga ao campo de mensagem. Só use busca se uma leitura atualizada confirmar que o alvo não está visível. Não faça leituras ou verificações redundantes. PREFIRA esta ferramenta para sequências previsíveis sem nova inferência entre cada toque/digitação. Ações aceitas: tap_text (Acessibilidade com fallback para OCR e toque nos bounds visuais quando necessário), tap, double_tap, long_press, swipe, drag com caminho de pontos (arrastar e soltar), press_key com combinações Ctrl/Shift/Alt/Meta, edit_action, wait_for_text, type_text, focus_input, scroll, press_back, home, recents, notifications, quick_settings, power_dialog, lock_screen, take_screenshot, split_screen, volume, read_screen (Acessibilidade complementada por OCR quando necessário), open_app, browser_search e ferramentas de janela. Prefira rótulos acessíveis; use coordenadas apenas se a tela/OCR atual mostrar claramente a posição e nunca para ações sensíveis sem autorização. wait_for_text só deve ser usado quando o alvo ainda não existe na árvore atual; ele acompanha eventos de Acessibilidade sem cronômetro, sem polling e sem esperar o carregamento completo. Se o alvo já estiver disponível, aja imediatamente. Agrupe ações com dependências claras usando os rótulos observados; não faça uma chamada separada do modelo para cada passo mecânico. A execução para no primeiro erro e retorna a tela atual ao final. Envio/publicação é permitido quando o usuário solicitou explicitamente e destinatário/conteúdo estão claros; não peça confirmação redundante. Pagamentos, transferências, compras, exclusões e concessões de permissões exigem autorização específica e nunca entram no lote.','parameters':{'type':'object','properties':{'actions':{'type':'array','minItems':1,'items':{'type':'object','properties':{'tool':{'type':'string','enum':['tap_text','tap','double_tap','long_press','swipe','drag','press_key','edit_action','type_text','focus_input','scroll','press_back','home','recents','notifications','quick_settings','power_dialog','lock_screen','take_screenshot','split_screen','volume','read_screen','open_app','browser_search','open_app_window','list_windows','window_read','window_tap_text','window_type_text','window_scroll']},'args':{'type':'object'}},'required':['tool','args']}}},'required':['actions']}}},
    {'type':'function','function':{'name':'phone_open_app','description':'Abre um aplicativo Android pelo pacote. Se Janelas flutuantes estiver ativada em Personalizar, solicita uma janela independente (até 5); caso contrário abre normalmente. WhatsApp: com.whatsapp; WhatsApp Business: com.whatsapp.w4b.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_open_app_window','description':'Abre um app em janela independente quando o sistema permitir. O gerenciador limita a no máximo 5 janelas independentes abertas. COMPATIBILIDADE ANDROID 10/SAMSUNG: o serviço de Acessibilidade tenta automaticamente abrir Recentes, tocar semanticamente no ícone do app e selecionar \'Abrir na exibição pop-up\' no menu One UI, sem coordenadas cegas. Depois confirme com phone_window_list. Se o menu não estiver exposto ou a janela não surgir, informe a falha claramente; não declare sucesso nem substitua silenciosamente por abertura em tela cheia. O usuário pode abrir manualmente o menu pop-up como alternativa. No Android 10, a automação da janela ativa funciona sem VirtualDisplay; janela independente depende do suporte One UI/multijanela. Nunca confunda execução com tela ativa com execução visual em segundo plano.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_list_apps','description':'Inventário de aplicativos instalados: nome humano, pacote e se possui lançador. Use para resolver nomes antes de abrir apps; não adivinhe pacotes.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_android_sensitivity','description':'Auditoria de permissões e capacidades do Android: permissões runtime do NETWORK, acessibilidade, sobreposição, notificações, acesso de uso, captura de tela temporária, versão Android e limitações. Consulta somente; não concede permissões.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_screen_read','description':'Lê a tela atual em qualquer aplicativo: usa Acessibilidade e complementa automaticamente com a captura visual/OCR ativada nas personalizações quando a árvore não expõe conteúdo suficiente.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_screen_ocr_capture','description':'Captura e reconhece visualmente a tela atual de qualquer aplicativo usando a autorização de leitura de tela das personalizações; retorna textos e posições para interação visual.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_wait_for_text','description':'Aguarda somente eventos reais de Acessibilidade até o texto, campo editável ou controle semanticamente equivalente aparecer. Não usa cronômetro, polling nem espera de carregamento completo; use apenas quando o próximo alvo ainda não existe na árvore atual.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_tap_text','description':'Localiza e toca imediatamente texto com correspondência exata ou aproximada: ignora caixa/acentos/pontuação, entende abreviações, iniciais, fragmentos e erros comuns de digitação/transcrição. Tenta primeiro Acessibilidade; se o alvo não estiver exposto e a leitura visual estiver ativada, usa OCR e toca nos bounds únicos do texto reconhecido. Compara os candidatos visíveis e não exige grafia idêntica. Aceita alternativas separadas por |.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_tap','description':'Toca na tela usando coordenadas x e y lidas da tela.','parameters':{'type':'object','properties':{'x':{'type':'number'},'y':{'type':'number'}},'required':['x','y']}}},
    {'type':'function','function':{'name':'phone_long_press','description':'Pressiona e segura a tela nas coordenadas x e y.','parameters':{'type':'object','properties':{'x':{'type':'number'},'y':{'type':'number'},'duration':{'type':'integer'}},'required':['x','y']}}},
    {'type':'function','function':{'name':'phone_swipe','description':'Desliza a tela de x1,y1 até x2,y2.','parameters':{'type':'object','properties':{'x1':{'type':'number'},'y1':{'type':'number'},'x2':{'type':'number'},'y2':{'type':'number'},'duration':{'type':'integer'}},'required':['x1','y1','x2','y2']}}},
    {'type':'function','function':{'name':'phone_focus_input','description':'Tenta focar imediatamente o campo editável visível e retorna sem bloquear.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_type_text','description':'Digita texto no campo atualmente focado no Android.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_scroll','description':'Rola a tela para cima ou para baixo.','parameters':{'type':'object','properties':{'direction':{'type':'string','enum':['up','down']}},'required':['direction']}}},
    {'type':'function','function':{'name':'phone_press_back','description':'Executa a ação Voltar do Android.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_window_list','description':'Lista todas as janelas de aplicativos que o serviço de Acessibilidade consegue enxergar, incluindo pacote, ID, foco e limites. Use para confirmar quais apps realmente estão em janelas independentes.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_window_read','description':'Lê os elementos da janela independente de um aplicativo pelo pacote, sem mudar o foco nem tocar na tela principal.','parameters':{'type':'object','properties':{'package':{'type':'string'},'window_id':{'type':'integer'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_window_tap_text','description':'Aciona um elemento pelo texto dentro da janela do pacote informado usando ACTION_CLICK da Acessibilidade. Nunca envia toque global nem gestos na tela que o usuário está usando.','parameters':{'type':'object','properties':{'package':{'type':'string'},'window_id':{'type':'integer'},'text':{'type':'string'}},'required':['package','text']}}},
    {'type':'function','function':{'name':'phone_window_type_text','description':'Define texto diretamente em um campo editável da janela informada usando ACTION_SET_TEXT, sem teclado global ou digitação por toques.','parameters':{'type':'object','properties':{'package':{'type':'string'},'window_id':{'type':'integer'},'text':{'type':'string'}},'required':['package','text']}}},
    {'type':'function','function':{'name':'phone_window_scroll','description':'Rola um contêiner dentro da janela informada usando ações semânticas de Acessibilidade. Não usa swipe global.','parameters':{'type':'object','properties':{'package':{'type':'string'},'window_id':{'type':'integer'},'direction':{'type':'string','enum':['up','down']}},'required':['package','direction']}}}
    ,{'type':'function','function':{'name':'phone_window_capabilities','description':'Verifica suporte do Android a multijanela, sobreposição e limitações de memória.','parameters':{'type':'object','properties':{}}}}
    ];
    // Expose Android mutations only through phone_batch to avoid a model round-trip per tap/type.
    const individualPhoneActions = <String>{
      'phone_open_app_and_read', 'phone_browser_search', 'phone_open_app',
      'phone_open_app_window', 'phone_tap_text', 'phone_tap', 'phone_double_tap',
      'phone_long_press', 'phone_swipe', 'phone_drag', 'phone_key', 'phone_edit_action', 'phone_wait_for_text',
      'phone_focus_input', 'phone_type_text', 'phone_scroll',
      'phone_press_back', 'phone_window_tap_text',
      'phone_window_type_text', 'phone_window_scroll',
    };
    tools.removeWhere((tool) {
      final function = (tool['function'] as Map?) ?? const {};
      return individualPhoneActions.contains(function['name']);
    });

    // Send only the tool schemas relevant to this request and recent context.
    // Large unrelated schemas increase prompt tokens and slow every model turn.
    final normalized = context.toLowerCase();
    final wantsAndroid = RegExp(r'android|celular|telefone|smartphone|app|whatsapp|telegram|notifica|permiss[aã]o|acessibilidade|tela|aplicativo|abrir app|toque|digitar|clicar|janela flutuante|pop.?up|aparelho|mobile|volume|som|[áa]udio|silenciar|toque|campainha|alarme').hasMatch(normalized);
    final wantsInfra = RegExp(r'vps|servidor|ssh|terminal|linux|debian|docker|deploy|instalar|compilar|apk|build|github|reposit[oó]rio|bot|site|projeto|c[oó]digo|programar|script|arquivo').hasMatch(normalized);
    final wantsGithub = RegExp(r'github|reposit[oó]rio|commit|branch|pull request|actions|workflow|release|apk|build').hasMatch(normalized);
    final wantsWeb = RegExp(r'pesquis|internet|site|url|link|documenta[cç][aã]o|not[ií]cia|atual|pre[cç]o|compar|web|navegador|browser|busca').hasMatch(normalized);
    final wantsMedia = RegExp(r'gerar imagem|criar imagem|desenhar|imagem|foto|ilustra[cç][aã]o|v[ií]deo|anima[cç][aã]o').hasMatch(normalized);
    tools.removeWhere((tool) {
      final function = (tool['function'] as Map?) ?? const {};
      final name = function['name']?.toString() ?? '';
      if (name.startsWith('phone_')) return !wantsAndroid;
      if (name == 'ssh_list' || name == 'ssh_exec' || name == 'local_shell_exec') return !wantsInfra;
      if (name == 'github_repositories') return !wantsGithub;
      if (name == 'web_search' || name == 'web_open') return !wantsWeb;
      if (name == 'media_generate_image' || name == 'media_generate_video') return !wantsMedia;
      return false;
    });
    return tools;
  }

  void _normalizeToolCallIds(Map<String,dynamic> message) {
    final rawCalls = message['tool_calls'];
    if (rawCalls is! List) return;
    final usedIds = <String>{};
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final normalized = <Map<String,dynamic>>[];
    for (var index = 0; index < rawCalls.length; index++) {
      final raw = rawCalls[index];
      if (raw is! Map) {
        throw const FormatException('O provedor retornou uma tool_call inválida.');
      }
      final call = Map<String,dynamic>.from(raw);
      var id = call['id']?.toString().trim() ?? '';
      if (id.isEmpty || usedIds.contains(id)) {
        id = 'call_network_${stamp}_$index';
        while (usedIds.contains(id)) {
          id = '${id}_x';
        }
      }
      usedIds.add(id);
      call['id'] = id;
      call['type'] = 'function';
      final rawFunction = call['function'];
      if (rawFunction is! Map) {
        throw const FormatException('O provedor retornou uma função de ferramenta inválida.');
      }
      final function = Map<String,dynamic>.from(rawFunction);
      final name = function['name']?.toString().trim() ?? '';
      if (name.isEmpty) {
        throw const FormatException('O provedor retornou uma ferramenta sem nome.');
      }
      function['name'] = name;
      final arguments = function['arguments'];
      function['arguments'] = arguments is Map || arguments is List
          ? jsonEncode(arguments)
          : arguments?.toString() ?? '{}';
      call['function'] = function;
      normalized.add(call);
    }
    message['tool_calls'] = normalized;
  }

  List<Map<String,dynamic>> _providerCompatibleTools(
    List<Map<String,dynamic>> tools,
  ) {
    dynamic sanitize(dynamic value) {
      if (value is Map) {
        final output = <String,dynamic>{};
        for (final entry in value.entries) {
          final key = entry.key.toString();
          if (key == 'minItems' || key == 'maxItems') continue;
          output[key] = sanitize(entry.value);
        }
        return output;
      }
      if (value is List) return value.map(sanitize).toList();
      return value;
    }
    return tools
        .map((tool) => Map<String,dynamic>.from(sanitize(tool) as Map))
        .toList();
  }

  Future<Map<String,dynamic>> _streamTurn({
    required String endpoint, required String model, required String token,
    required List<Map<String,dynamic>> messages, required List<Map<String,dynamic>> tools,
    required void Function(String) onTextChunk,
    http.Client? requestClient,
    bool includeToolChoice = true,
    bool allowToolChoiceFallback = true,
  }) async {
    for (final message in messages) {
      _normalizeToolCallIds(message);
    }
    final client = requestClient ?? _sessionClient;
    final latency = Stopwatch()..start();
    var firstTokenRecorded = false;
    void recordFirstToken() {
      if (firstTokenRecorded) return;
      firstTokenRecorded = true;
      AgentPerformanceMetrics.record(
        requestClient == null ? 'model.time_to_first_token' : 'specialist.time_to_first_token',
        latency.elapsed,
      );
    }
    if (endpoint == 'https://vexa-ai.pages.dev') {
      if (requestClient == null) _activeClient = client;
      try {
        final request = http.Request('POST',Uri.parse('$endpoint/chat'))
          ..headers.addAll({'Content-Type':'application/json','Accept':'text/event-stream'})
          ..body = jsonEncode({'model':model,'messages':messages});
        final response = await client.send(request);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final body = await response.stream.bytesToString();
          throw HttpException('Vexa AI chat HTTP ${response.statusCode}: $body');
        }
        final content = StringBuffer();
        await for (final line in response.stream.transform(utf8.decoder).transform(const LineSplitter())) {
          if (_stopped) throw StateError('Execução interrompida');
          if (!line.startsWith('data:')) continue;
          final eventText = line.substring(5).trim();
          if (eventText.isEmpty || eventText == '[DONE]') continue;
          final event = jsonDecode(eventText) as Map<String,dynamic>;
          if (event['error'] != null) throw StateError('Vexa AI: ${event['error']}');
          final choices = event['choices'] as List? ?? const [];
          if (choices.isEmpty) continue;
          final delta = (choices.first as Map)['delta'];
          final part = delta is Map ? delta['content'] : null;
          if (part is String && part.isNotEmpty) {
            recordFirstToken();
            content.write(part);
            onTextChunk(part);
          }
        }
        return {'role':'assistant','content':content.toString()};
      } finally {
        AgentPerformanceMetrics.record(requestClient == null ? 'model.inference' : 'specialist.inference',latency.elapsed);
        if (requestClient == null && identical(_activeClient,client)) _activeClient = null;
      }
    }
    if (requestClient == null) _activeClient = client;
    try {
      final payload = <String,dynamic>{'model':model,'messages':messages,'stream':true};
      if (tools.isNotEmpty) {
        // Gateway OpenAI-compatible: envie somente o subconjunto de schema
        // aceito de forma consistente. O limite de 2 especialistas continua
        // validado localmente pelo executor, não depende do schema remoto.
        payload['tools'] = _providerCompatibleTools(tools);
        if (includeToolChoice) payload['tool_choice'] = 'auto';
      }
      final request = http.Request('POST',Uri.parse(endpoint+'/chat/completions'))
        ..headers.addAll({'Content-Type':'application/json','Accept':'text/event-stream, application/json'})
        ..body = jsonEncode(payload);
      if (token.isNotEmpty) request.headers['Authorization'] = 'Bearer '+token;
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await response.stream.bytesToString();
        final lowerBody = body.toLowerCase();
        final retryAfter = response.headers['retry-after'];
        final requestId = response.headers['x-request-id'];
        // Alguns gateways rejeitam explicitamente tool_choice apesar de
        // aceitarem tools. Nesse caso, repita uma única vez sem esse parâmetro;
        // o padrão da API continua sendo escolha automática de ferramenta.
        final rejectsToolChoice = response.statusCode == 400 &&
            (lowerBody.contains('tool_choice') || lowerBody.contains('tool choice')) &&
            (lowerBody.contains('unsupported') || lowerBody.contains('not supported') ||
             lowerBody.contains('unknown') || lowerBody.contains('unrecognized') ||
             lowerBody.contains('not allowed') || lowerBody.contains('invalid parameter'));
        if (allowToolChoiceFallback && tools.isNotEmpty && rejectsToolChoice) {
          _audit.record('provider_400_compat_retry', {
            'feature':'tool_choice',
            'requestId':requestId ?? '',
          });
          return _streamTurn(
            endpoint:endpoint, model:model, token:token, messages:messages,
            tools:tools, onTextChunk:onTextChunk, requestClient:requestClient,
            includeToolChoice:false, allowToolChoiceFallback:false,
          );
        }
        var retryAfterSeconds = 0;
        if (retryAfter != null) {
          retryAfterSeconds = int.tryParse(retryAfter.trim()) ?? 0;
          if (retryAfterSeconds <= 0) {
            try { retryAfterSeconds = HttpDate.parse(retryAfter).difference(DateTime.now().toUtc()).inSeconds; } catch (_) {}
          }
        }
        final retryHint = retryAfterSeconds > 0 ? ' Aguarde pelo menos $retryAfterSeconds antes de tentar novamente.' : '';
        final requestHint = requestId == null ? '' : ' ID da solicitação: $requestId.';
        throw HttpException('IA HTTP '+response.statusCode.toString()+': '+body+retryHint+requestHint);
      }
      final contentType = response.headers['content-type'] ?? '';
      if (!contentType.contains('text/event-stream')) {
        final body = await response.stream.bytesToString();
        final data = jsonDecode(body) as Map<String,dynamic>;
        final choice = (data['choices'] as List).first as Map<String,dynamic>;
        final message = Map<String,dynamic>.from(choice['message'] as Map);
        final content = message['content']?.toString() ?? '';
        if (content.isNotEmpty) { recordFirstToken(); onTextChunk(content); }
        _normalizeToolCallIds(message);
        return message;
      }
      final content = StringBuffer();
      final toolCalls = <int,Map<String,dynamic>>{};
      await for (final line in response.stream.transform(utf8.decoder).transform(const LineSplitter())) {
        if (_stopped) throw StateError('Execução interrompida');
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        final event = jsonDecode(payload) as Map<String,dynamic>;
        final choices = event['choices'] as List? ?? const [];
        if (choices.isEmpty) continue;
        final delta = Map<String,dynamic>.from((choices.first as Map)['delta'] as Map? ?? const {});
        final part = delta['content'];
        if ((part is String && part.isNotEmpty) || ((delta['tool_calls'] as List?)?.isNotEmpty ?? false)) recordFirstToken();
        if (part is String && part.isNotEmpty) {
          content.write(part);
          onTextChunk(part);
        }
        for (final raw in (delta['tool_calls'] as List? ?? const [])) {
          final item = Map<String,dynamic>.from(raw as Map);
          final index = (item['index'] as num?)?.toInt() ?? 0;
          final current = toolCalls.putIfAbsent(index,()=>{'id':'','type':'function','function':{'name':'','arguments':''}});
          if (item['id'] != null) current['id'] = item['id'];
          final fn = Map<String,dynamic>.from(current['function'] as Map);
          final incoming = Map<String,dynamic>.from(item['function'] as Map? ?? const {});
          if (incoming['name'] != null) fn['name'] = fn['name'].toString()+incoming['name'].toString();
          if (incoming['arguments'] != null) fn['arguments'] = fn['arguments'].toString()+incoming['arguments'].toString();
          current['function'] = fn;
        }
      }
      final message = <String,dynamic>{'role':'assistant','content':content.toString()};
      if (toolCalls.isNotEmpty) {
        final sorted = toolCalls.entries.toList()..sort((a,b)=>a.key.compareTo(b.key));
        message['tool_calls'] = sorted.map((e)=>e.value).toList();
      }
      _normalizeToolCallIds(message);
      return message;
    } finally {
      AgentPerformanceMetrics.record(requestClient == null ? 'model.inference' : 'specialist.inference', latency.elapsed);
      if (requestClient == null && identical(_activeClient,client)) _activeClient = null;
    }
  }

  Future<Map<String,dynamic>> _streamTurnWithRetry({
    required String endpoint,
    required String model,
    required String token,
    required List<Map<String,dynamic>> messages,
    required List<Map<String,dynamic>> tools,
    required void Function(String) onTextChunk,
    required void Function(String) onProgress,
    int retryCount = 0,
  }) async {
    // Nunca encaminhe silenciosamente conversas, arquivos ou dados do usuário
    // para um provedor terceiro que não foi escolhido nas configurações.
    // O endpoint/modelo configurados são a única origem de inferência.
    if (_stopped) throw StateError('Execução interrompida pelo usuário.');
    try {
      final result = await _streamTurn(
        endpoint: endpoint,
        model: model,
        token: token,
        messages: messages,
        tools: tools,
        onTextChunk: onTextChunk,
      );
      final responseText = result['content']?.toString().trim() ?? '';
      final responseCalls = (result['tool_calls'] as List?) ?? const [];
      if (responseText.isEmpty && responseCalls.isEmpty) {
        throw StateError('O provedor encerrou a resposta sem enviar texto nem ações. Verifique a disponibilidade do modelo configurado.');
      }
      return result;
    } catch (error) {
      if (_stopped) rethrow;
      final errorText = error.toString();
      final match = RegExp(r'IA HTTP (\d{3})').firstMatch(errorText);
      final status = match == null ? 0 : int.tryParse(match.group(1)!) ?? 0;
      final lowerError = errorText.toLowerCase();
      final transientNetworkError = error is TimeoutException ||
          error is SocketException || error is http.ClientException ||
          error is HandshakeException || error is TlsException ||
          lowerError.contains('connection closed') ||
          lowerError.contains('connection reset') ||
          lowerError.contains('broken pipe') ||
          lowerError.contains('unexpected eof') ||
          lowerError.contains('stream was closed') ||
          lowerError.contains('bad state') ||
          lowerError.contains('failed host lookup') ||
          lowerError.contains('network is unreachable') ||
          lowerError.contains('sem enviar texto nem ações') ||
          lowerError.contains('empty response') ||
          lowerError.contains('response body was empty');
      final transientHttpError = status == 408 || status == 425 ||
          status == 429 || status == 500 || status == 502 ||
          status == 503 || status == 504;
      if (transientNetworkError || transientHttpError) {
        final isRateLimited = status == 429;
        final maxRetries = isRateLimited ? 4 : 3;
        if (retryCount >= maxRetries) {
          _audit.record('provider_retry_exhausted', {'status':status,'attempts':retryCount + 1,'error':errorText});
          if (isRateLimited) {
            throw StateError('IA HTTP 429: o provedor continuou limitando as chamadas após ${retryCount} tentativas de recuperação. A missão foi preservada para retomada.');
          }
          rethrow;
        }
        final retryAfterMatch = RegExp(r'Aguarde pelo menos (\d+)').firstMatch(errorText);
        final retryAfterSeconds = retryAfterMatch == null ? null : int.tryParse(retryAfterMatch.group(1)!);
        // Sem Retry-After: primeira reconexão imediata; se o provedor continuar limitando,
        // backoff progressivo de 1s, 2s e 4s. Com cabeçalho, respeitamos o intervalo informado.
        final delay = isRateLimited
            ? (retryAfterSeconds != null && retryAfterSeconds > 0
                ? Duration(seconds: retryAfterSeconds)
                : retryCount == 0
                    ? Duration.zero
                    : Duration(seconds: 1 << (retryCount - 1)))
            : Duration.zero;
        _audit.record('provider_retry_scheduled', {'status':status,'attempt':retryCount + 1,'maxRetries':maxRetries,'delayMs':delay.inMilliseconds,'retryAfterPresent':retryAfterSeconds != null});
        onProgress(isRateLimited
            ? 'Limite temporário do provedor (429); nova tentativa controlada ${retryCount + 1}/$maxRetries…'
            : 'Conexão interrompida; reconectando imediatamente…');
        final previousClient = _sessionClient;
        _sessionClient = http.Client();
        if (identical(_activeClient, previousClient)) _activeClient = null;
        previousClient.close();
        if (delay > Duration.zero) {
          await Future.any<void>([
            Future<void>.delayed(delay),
            _stopSignal?.future ?? Future<void>.value(),
          ]);
        }
        if (_stopped) throw StateError('Execução interrompida pelo usuário.');
        return _streamTurnWithRetry(endpoint:endpoint,model:model,token:token,messages:messages,tools:tools,onTextChunk:onTextChunk,onProgress:onProgress,retryCount:retryCount + 1);
      }
      String explanation;
      switch (status) {
        case 400:
        case 404:
          explanation = 'modelo ou formato de solicitação não aceito; confira o ID do modelo e os recursos de ferramentas';
          break;
        case 401:
        case 403:
          explanation = 'chave/API sem autorização para este provedor ou modelo';
          break;
        case 402:
          explanation = 'saldo/créditos insuficientes no provedor';
          break;
        case 413:
          explanation = 'solicitação grande demais; reduza anexos ou histórico';
          break;
        case 429:
          explanation = 'limite de requisições atingido; aguarde o Retry-After informado pelo provedor';
          break;
        case 500:
        case 502:
          explanation = 'o provedor ou a infraestrutura upstream está temporariamente indisponível';
          break;
        case 503:
          final lowerBody = errorText.toLowerCase();
          explanation = lowerBody.contains('insufficient balance') || lowerBody.contains('credit') || lowerBody.contains('trial') || lowerBody.contains('plan')
              ? 'o modelo/provedor escolhido esgotou créditos ou cota de teste; use kilo-auto/free para selecionar um modelo gratuito disponível'
              : 'o provedor ou a infraestrutura upstream está temporariamente indisponível'; 
          break;
        default:
          explanation = error is TimeoutException
              ? 'a conexão ou o provedor encerrou a inferência; não há prazo máximo local para a missão'
              : 'falha de conexão ou resposta do provedor';
      }
      if (error is TimeoutException || error is SocketException ||
          error is http.ClientException || error is HandshakeException ||
          error is TlsException) {
        final previousClient = _sessionClient;
        _sessionClient = http.Client();
        if (identical(_activeClient, previousClient)) _activeClient = null;
        previousClient.close();
      }
      onProgress('Falha no provedor configurado: $explanation');
      throw StateError('IA indisponível: $explanation. Nenhum provedor alternativo recebeu sua conversa. Detalhe técnico: $error');
    }
  }

  Future<Directory> _memoryDirectory() async {
    final documents = await getApplicationDocumentsDirectory();
    final directory = Directory('${documents.path}/NETWORK/Memory');
    if (!await directory.exists()) await directory.create(recursive: true);
    return directory;
  }

  Future<List<Map<String,dynamic>>> _searchMemory(String query) async {
    final trimmed = query.trim();
    // Fast-path greetings and tiny requests: they rarely need persistent memory.
    if (trimmed.length <= 20) return const [];
    final directory = await _memoryDirectory();
    // Prefer recent timestamped notes and cap automatic scans to 60 files.
    // Read candidates concurrently instead of serially awaiting every file.
    final files = directory.listSync(followLinks:false).whereType<File>().toList()
      ..sort((a,b) => b.uri.pathSegments.last.compareTo(a.uri.pathSegments.last));
    final candidates = files;
    final terms = trimmed.toLowerCase().split(RegExp(r'[^a-z0-9À-ÿ]+')).where((e) => e.length > 2).toSet();
    final matches = <Map<String,dynamic>>[];
    final contents = await Future.wait(candidates.map((file) async {
      try { return (file, await file.readAsString()); } catch (_) { return (file, ''); }
    }));
    for (final (file, content) in contents) {
      if (content.isEmpty) continue;
      final lower = content.toLowerCase();
      final score = terms.fold<int>(0, (sum, term) => sum + (lower.split(term).length - 1));
      if (score > 0) matches.add({'file':file.uri.pathSegments.last,'score':score,'content':content});
    }
    matches.sort((a,b) {
      final byScore = (b['score'] as int).compareTo(a['score'] as int);
      return byScore != 0 ? byScore : (b['file'] as String).compareTo(a['file'] as String);
    });
    return matches.map((item) {
      final content = item['content'] as String;
      return {...item,'content':content};
    }).toList();
  }

  Future<Map<String,dynamic>> _saveMemory(String title, String content) async {
    if (title.trim().isEmpty || content.trim().isEmpty) throw ArgumentError('Título e conteúdo são obrigatórios.');
    final directory = await _memoryDirectory();
    final slug = title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]+'), '-').replaceAll(RegExp(r'-+'), '-');
    final name = '${DateTime.now().millisecondsSinceEpoch}-${slug.isEmpty ? 'nota' : slug}.txt';
    final file = File('${directory.path}/$name');
    await file.writeAsString('TÍTULO: ${title.trim()}\nDATA: ${DateTime.now().toIso8601String()}\n\n${content.trim()}');
    return {'saved':true,'file':name,'path':file.path};
  }

  static const Set<String> _readOnlyTools = {'agent_consult','agent_performance_report','ssh_list','github_repositories','web_search','web_open','memory_list','memory_search','app_knowledge_search','app_knowledge_list','phone_list_apps','phone_android_sensitivity','phone_screen_read','phone_screen_ocr_capture','phone_window_capabilities','phone_window_list','phone_window_read','phone_wait_for_text'};

  static Future<Map<String,dynamic>> readCurrentScreenOcr() async {
    final service = ToolAgentService._screenOcrFactory();
    return service;
  }

  static Future<Map<String,dynamic>> _screenOcrFactory() async {
    final channel = const MethodChannel('micro/runtime');
    final path = await channel.invokeMethod<String>('phone_screen_ocr_capture');
    if (path == null || path.trim().isEmpty) throw StateError('O Android não retornou o arquivo da captura de tela.');
    final file = File(path);
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final result = await recognizer.processImage(InputImage.fromFilePath(path));
      return {'success':true,'source':'android_media_projection_plus_mlkit_ocr','text':result.text,'blocks':result.blocks.map((b)=>{'text':b.text,'bounds':{'left':b.boundingBox.left,'top':b.boundingBox.top,'right':b.boundingBox.right,'bottom':b.boundingBox.bottom}}).toList()};
    } finally { await recognizer.close(); try { if (await file.exists()) await file.delete(); } catch (_) {} }
  }

  Future<Map<String,dynamic>> _captureAndReadScreen() {
    final active = _screenOcrInFlight;
    if (active != null) return active;
    final pending = _captureAndReadScreenOnce();
    _screenOcrInFlight = pending;
    return pending.whenComplete(() {
      if (identical(_screenOcrInFlight, pending)) _screenOcrInFlight = null;
    });
  }

  Future<Map<String,dynamic>> _captureAndReadScreenOnce() async {
    final path = await _channel.invokeMethod<String>('phone_screen_ocr_capture');
    if (path == null || path.trim().isEmpty) {
      throw StateError('O Android não retornou o arquivo da captura de tela.');
    }
    final file = File(path);
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final image = InputImage.fromFilePath(path);
      final result = await recognizer.processImage(image);
      final blocks = result.blocks.map((block) {
        final rect = block.boundingBox;
        return <String,dynamic>{
          'text': block.text,
          'bounds': {'left':rect.left,'top':rect.top,'right':rect.right,'bottom':rect.bottom},
          'lines': block.lines.map((line) {
            final lineRect = line.boundingBox;
            return <String,dynamic>{
              'text':line.text,
              'bounds': {'left':lineRect.left,'top':lineRect.top,'right':lineRect.right,'bottom':lineRect.bottom},
            };
          }).toList(),
        };
      }).toList();
      return {
        'success': true,
        'source': 'android_media_projection_plus_mlkit_ocr',
        'text': result.text,
        'blocks': blocks,
        'message': result.text.trim().isEmpty
            ? 'A captura foi feita, mas nenhum texto foi reconhecido. Use acessibilidade ou tente outra estratégia visual.'
            : 'Captura e OCR concluídos.',
      };
    } finally {
      await recognizer.close();
      try { if (await file.exists()) await file.delete(); } catch (_) {}
    }
  }

  Future<bool> _multiWindowModeEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('network_multi_window_mode_v1') ?? false;
  }

  String _normalizeVisualLabel(String value) {
    return value.toLowerCase()
        .replaceAll(RegExp(r'[áàâãä]'), 'a')
        .replaceAll(RegExp(r'[éèêë]'), 'e')
        .replaceAll(RegExp(r'[íìîï]'), 'i')
        .replaceAll(RegExp(r'[óòôõö]'), 'o')
        .replaceAll(RegExp(r'[úùûü]'), 'u')
        .replaceAll('ç', 'c')
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  bool _screenSnapshotNeedsOcr(dynamic snapshot) {
    final value = snapshot?.toString().trim() ?? '';
    if (value.startsWith('APP_OPEN_DISPATCHED:') || value.startsWith('PESQUISA_DISPARADA:')) return false;
    if (value.isEmpty ||
        value.contains('Nenhum elemento acessível exposto') ||
        value.contains('NODE_COUNT_FILTERED: 0') ||
        value.contains('NODE_COUNT_RAW: 0')) return true;
    final filtered = RegExp(r'NODE_COUNT_FILTERED:\s*(\d+)').firstMatch(value);
    final nodeCount = int.tryParse(filtered?.group(1) ?? '');
    final labelled = RegExp(r'(?:texto|descrição)=(?=\S)').allMatches(value).length;
    return (nodeCount != null && nodeCount < 3) || labelled < 2;
  }

  Future<dynamic> _enrichScreenSnapshot(dynamic accessibilitySnapshot) async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('network_screen_reading_enabled_v1') ?? true) ||
        !_screenSnapshotNeedsOcr(accessibilitySnapshot)) {
      return accessibilitySnapshot;
    }
    try {
      final visual = await _captureAndReadScreen();
      final visualText = visual['text']?.toString().trim() ?? '';
      if (visualText.isEmpty) return accessibilitySnapshot;
      final accessibilityText = accessibilitySnapshot?.toString() ?? '';
      return <String,dynamic>{
        'source': 'accessibility_plus_screen_ocr',
        'text': 'LEITURA DE ACESSIBILIDADE:\n$accessibilityText\nLEITURA VISUAL OCR (complemento da mesma tela):\n$visualText',
        'accessibility': accessibilitySnapshot,
        'ocr': visual,
      };
    } catch (error) {
      return <String,dynamic>{
        'source': 'accessibility_ocr_fallback_unavailable',
        'text': accessibilitySnapshot?.toString() ?? '',
        'accessibility': accessibilitySnapshot,
        'ocr_error': error.toString(),
      };
    }
  }

  Future<dynamic> _readPhoneScreen() async {
    final accessibility = await _channel.invokeMethod<dynamic>('phone_screen_read');
    return _enrichScreenSnapshot(accessibility);
  }

  Future<dynamic> _waitForPhoneText(String target) async {
    final candidates = target.split('|').map(_normalizeVisualLabel).where((v) => v.isNotEmpty).toList();
    if (candidates.isEmpty) return false;
    bool containsTarget(String snapshot) {
      final visible = _normalizeVisualLabel(snapshot);
      return candidates.any((candidate) => visible.contains(candidate));
    }

    while (true) {
      // Registra o observador antes da leitura para não perder um evento entre
      // a consulta e a inscrição. Sem deadline, polling ou prazo de tela.
      final signal = Completer<int>();
      _screenChangeSignal = signal;
      try {
        final snapshot = (await _channel.invokeMethod<dynamic>('phone_screen_read'))?.toString() ?? '';
        if (containsTarget(snapshot)) return true;
        // Só bloqueia quando a IA pediu explicitamente este observador.
        await signal.future;
        final eventSnapshot = _latestScreenEvent?['screen']?.toString() ?? '';
        if (eventSnapshot.isNotEmpty && containsTarget(eventSnapshot)) return true;
      } finally {
        if (identical(_screenChangeSignal, signal)) _screenChangeSignal = null;
      }
    }
  }

  Future<dynamic> _tapPhoneText(String target) async {
    final value = target.trim();
    if (value.isEmpty) throw ArgumentError('Texto-alvo vazio.');
    if (_isSendActionLabel(value) && !_userExplicitlyRequestedSend) {
      throw StateError('Envio bloqueado: o pedido original não autorizou enviar/publicar.');
    }
    if (RegExp(r'\b(pagar|pay|transferir|excluir|apagar|delete|comprar|purchase|permitir|allow|autorizar|authorize|checkout)\b', caseSensitive:false).hasMatch(value)) {
      throw StateError('Ação crítica exige autorização específica; não será executada por OCR.');
    }
    final before = (_latestScreenEvent?['screen']?.toString() ?? '');
    final direct = await _channel.invokeMethod<dynamic>('phone_tap_text', {'text':value});
    if (direct == true) return direct;

    // Em alguns apps o clique/gesto navega, mas a API de Acessibilidade retorna
    // false. Se a árvore mudou logo após a tentativa, não dispare OCR redundante.
    try {
      final after = (await _channel.invokeMethod<dynamic>('phone_screen_read'))?.toString() ?? '';
      if (after.isNotEmpty && before.isNotEmpty &&
          _normalizeVisualLabel(after) != _normalizeVisualLabel(before)) {
        return {'success':true,'method':'accessibility_state_change','screen_changed':true};
      }
    } catch (_) {}

    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('network_screen_reading_enabled_v1') ?? true)) return direct;
    Map<String,dynamic> visual;
    try {
      visual = await _captureAndReadScreen();
    } catch (error) {
      return {'success':false,'error':'Acessibilidade não encontrou o alvo e a captura visual falhou: $error'};
    }
    final blocks = visual['blocks'];
    if (blocks is! List) return direct;
    final targets = value.split('|').map(_normalizeVisualLabel).where((v) => v.isNotEmpty).toList();
    final candidates = <Map<String,dynamic>>[];
    for (final rawBlock in blocks) {
      if (rawBlock is! Map) continue;
      final block = Map<String,dynamic>.from(rawBlock);
      final lines = block['lines'];
      final entries = lines is List && lines.isNotEmpty
          ? lines.whereType<Map>().map((line) => Map<String,dynamic>.from(line)).toList()
          : <Map<String,dynamic>>[block];
      for (final entry in entries) {
        final label = _normalizeVisualLabel(entry['text']?.toString() ?? '');
        final bounds = entry['bounds'];
        if (label.isEmpty || bounds is! Map) continue;
        var score = 0;
        for (final targetLabel in targets) {
          if (label == targetLabel) {
            score = score < 100 ? 100 : score;
          } else if (label.contains(targetLabel) || targetLabel.contains(label)) {
            score = score < 88 ? 88 : score;
          } else {
            final tokens = targetLabel.split(' ').where((t) => t.length > 1).toSet();
            final labelTokens = label.split(' ').toSet();
            if (tokens.isNotEmpty) {
              final overlap = tokens.where((t) => labelTokens.any((candidate) =>
                  candidate == t || candidate.startsWith(t) || t.startsWith(candidate))).length;
              final candidateScore = 70 + ((overlap / tokens.length) * 20).round();
              if (candidateScore > score) score = candidateScore;
            }
          }
        }
        if (score < 82) continue;
        final left = (bounds['left'] as num?)?.toDouble();
        final top = (bounds['top'] as num?)?.toDouble();
        final right = (bounds['right'] as num?)?.toDouble();
        final bottom = (bounds['bottom'] as num?)?.toDouble();
        if (left == null || top == null || right == null || bottom == null ||
            right <= left || bottom <= top) continue;
        candidates.add({'score':score,'label':entry['text']?.toString() ?? '',
          'x':(left+right)/2,'y':(top+bottom)/2,
          'bounds':'$left,$top,$right,$bottom'});
      }
    }
    candidates.sort((a,b) => (b['score'] as int).compareTo(a['score'] as int));
    if (candidates.isEmpty ||
        (candidates.length > 1 && candidates[0]['score'] == candidates[1]['score'] &&
         candidates[0]['bounds'] != candidates[1]['bounds'])) {
      return direct;
    }
    final chosen = candidates.first;
    final tapped = await _channel.invokeMethod<dynamic>('phone_tap', {
      'x':chosen['x'],'y':chosen['y'],
    });
    if (tapped == true) {
      return {'success':true,'method':'screen_ocr_bounds','target':chosen['label'],
        'bounds':chosen['bounds']};
    }
    return direct;
  }

  Future<Map<String,dynamic>> _executePhoneBatch(List<dynamic> actions) async {
    if (actions.isEmpty) {
      throw ArgumentError('phone_batch precisa conter ao menos uma ação.');
    }
    
    final completed = <Map<String,dynamic>>[];
    final screenRevisionAtBatchStart = _screenRevision;
    var success = true;
    for (var index = 0; index < actions.length; index++) {
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      final raw = actions[index];
      if (raw is! Map) throw FormatException('Ação ${index + 1} inválida.');
      final step = Map<String,dynamic>.from(raw);
      // Compatibilidade com agentes antigos e novos: {action:'open_app', app:'Chrome'}
      // e {tool:'open_app', args:{app:'Chrome'}} passam pelo mesmo executor.
      final name = (step['tool'] ?? step['action'] ?? step['name'] ?? '').toString();
      final rawArgs = step['args'];
      final args = rawArgs is Map
          ? Map<String,dynamic>.from(rawArgs)
          : <String,dynamic>{...step}..remove('tool')..remove('action')..remove('name')..remove('args');
      dynamic result;
      final stepLatency = Stopwatch()..start();
      final screenBefore = _latestScreenEvent == null ? null : {
        'package':_latestScreenEvent!['package'],
        'screen':_latestScreenEvent!['screen'],
        'revision':_screenRevision,
      };
      try {
        switch (name) {
          case 'tap':
            final x = args['x'], y = args['y'];
            if (x is! num || y is! num || !x.isFinite || !y.isFinite || x < 0 || y < 0) {
              throw FormatException('Toque por coordenadas exige x e y válidos, positivos e observados na tela atual.');
            }
            result = await _channel.invokeMethod<dynamic>('phone_tap',{'x':x.toDouble(),'y':y.toDouble()})
                ;
            break;
          case 'double_tap':
            final x = args['x'], y = args['y'];
            if (x is! num || y is! num || !x.isFinite || !y.isFinite || x < 0 || y < 0) {
              throw FormatException('Toque duplo exige coordenadas x e y válidas.');
            }
            result = await _channel.invokeMethod<dynamic>('phone_double_tap',{'x':x.toDouble(),'y':y.toDouble()});
            break;
          case 'long_press':
            final x = args['x'], y = args['y'];
            if (x is! num || y is! num || !x.isFinite || !y.isFinite || x < 0 || y < 0) {
              throw FormatException('Pressão longa exige x e y válidos, positivos e observados na tela atual.');
            }
            final duration = ((args['duration'] as num?)?.toInt() ?? 900);
            result = await _channel.invokeMethod<dynamic>('phone_long_press',{'x':x.toDouble(),'y':y.toDouble(),'duration':duration})
                ;
            break;
          case 'swipe':
            final x1=args['x1'], y1=args['y1'], x2=args['x2'], y2=args['y2'];
            if ([x1,y1,x2,y2].any((v) => v is! num || !v.isFinite || v < 0)) {
              throw FormatException('Deslize exige x1, y1, x2 e y2 válidos, positivos e observados na tela atual.');
            }
            final duration = ((args['duration'] as num?)?.toInt() ?? 350);
            result = await _channel.invokeMethod<dynamic>('phone_swipe',{
              'x1':(x1 as num).toDouble(),'y1':(y1 as num).toDouble(),
              'x2':(x2 as num).toDouble(),'y2':(y2 as num).toDouble(),'duration':duration
            });
            break;
          case 'drag':
            final duration = ((args['duration'] as num?)?.toInt() ?? 700);
            final rawPoints = args['points'];
            if (rawPoints is List && rawPoints.length >= 2) {
              final points = <List<double>>[];
              for (final point in rawPoints) {
                if (point is! List || point.length < 2 || point[0] is! num || point[1] is! num ||
                    !(point[0] as num).isFinite || !(point[1] as num).isFinite ||
                    (point[0] as num) < 0 || (point[1] as num) < 0) {
                  throw FormatException('Caminho de arrasto contém ponto inválido.');
                }
                points.add([(point[0] as num).toDouble(), (point[1] as num).toDouble()]);
              }
              result = await _channel.invokeMethod<dynamic>('phone_drag',{'points':points,'duration':duration});
            } else {
              final x1=args['x1'], y1=args['y1'], x2=args['x2'], y2=args['y2'];
              if ([x1,y1,x2,y2].any((v) => v is! num || !v.isFinite || v < 0)) {
                throw FormatException('Arrastar exige pontos ou x1, y1, x2 e y2 válidos.');
              }
              result = await _channel.invokeMethod<dynamic>('phone_drag',{
                'x1':(x1 as num).toDouble(),'y1':(y1 as num).toDouble(),
                'x2':(x2 as num).toDouble(),'y2':(y2 as num).toDouble(),'duration':duration
              });
            }
            break;
          case 'tap_text':
            final target = args['text']?.toString() ?? '';
            if (_isSendActionLabel(target) && !_userExplicitlyRequestedSend) {
              throw StateError('Envio bloqueado: o pedido original não autorizou enviar/publicar.');
            }
            if (RegExp(r'\b(pagar|pay|transferir|excluir|apagar|delete|comprar|purchase|permitir|allow|autorizar|authorize|checkout)\b',caseSensitive:false).hasMatch(target)) {
              throw StateError('Ação crítica retirada do lote. Observe a tela e decida/autorize separadamente.');
            }
            // Um elemento ausente nunca pode deixar a automação pendurada.
            result = await _tapPhoneText(target);
            break;
          case 'wait_for_text':
            result = await _waitForPhoneText(
              (args['text'] ?? args['query'] ?? '').toString(),
            );
            break;
          case 'press_key':
            // Compatibilidade: versões do agente enviam "combination", outras "key".
            result = await _channel.invokeMethod<dynamic>('phone_key',{
              'key':(args['key'] ?? args['combination'] ?? args['value'] ?? '').toString(),
            });
            break;
          case 'edit_action':
            final operation = (args['operation'] ?? args['action'] ?? args['command'] ?? '').toString().trim().toLowerCase();
            // Pesquisar/enviar/Enter não são operações de edição de texto.
            // São ações do IME e seguem pelo despachante de tecla Android.
            if (['search','pesquisar','buscar','submit','enter','return','go','ir','send','enviar'].contains(operation)) {
              result = await _channel.invokeMethod<dynamic>('phone_key',{'key':'enter'});
            } else {
              result = await _channel.invokeMethod<dynamic>('phone_edit_action',{'operation':operation});
            }
            break;
          case 'type_text':
            result = await _channel.invokeMethod<dynamic>('phone_type_text',{'text':args['text']?.toString() ?? ''});
            break;
          case 'focus_input':
            result = await _channel.invokeMethod<dynamic>('phone_focus_input',{
              'timeoutMs':0,
              if (args['purpose'] != null) 'purpose':args['purpose'],
              if (args['query'] != null) 'query':args['query'],
            });
            break;
          case 'scroll':
            result = await _channel.invokeMethod<dynamic>('phone_scroll',{'direction':args['direction']?.toString() ?? 'down'});
            break;
          case 'volume':
            result = await _channel.invokeMethod<dynamic>('phone_volume', {
              'operation': args['operation']?.toString() ?? 'down',
              'stream': args['stream']?.toString() ?? 'media',
              if (args['value'] is num) 'value': args['value'],
            });
            break;
          case 'press_back':
            result = await _channel.invokeMethod<dynamic>('phone_press_back');
            break;
          case 'home':
          case 'recents':
          case 'notifications':
          case 'quick_settings':
          case 'power_dialog':
          case 'lock_screen':
          case 'take_screenshot':
          case 'split_screen':
            result = await _channel.invokeMethod<dynamic>('phone_${name}', const {});
            break;
          case 'read_screen':
            result = await _readPhoneScreen();
            break;
          case 'open_app':
            // Os agentes podem enviar o identificador com nomes diferentes.
            // Aceite todos os aliases comuns para não transformar app_name em string vazia.
            final app = (args['app'] ?? args['app_name'] ?? args['appName'] ??
                args['name'] ?? args['package'] ?? args['package_name'] ??
                args['packageName'] ?? '').toString().trim();
            if (app.isEmpty) {
              throw ArgumentError('Nome/pacote do aplicativo ausente. Informe app, app_name ou package.');
            }
            final windowMode = await _multiWindowModeEnabled();
            result = await _channel.invokeMethod<dynamic>('open_app_resolved',{'app':app,'windowMode':windowMode});
            break;
          case 'browser_search':
            result = await _channel.invokeMethod<dynamic>('phone_browser_search',{'query':args['query']?.toString() ?? ''});
            break;
          case 'open_app_window':
            result = await _channel.invokeMethod<dynamic>('phone_open_app_window',{'package':args['package']?.toString() ?? ''});
            break;
          case 'list_windows':
            result = await _channel.invokeMethod<dynamic>('phone_window_list');
            break;
          case 'window_read':
            result = await _channel.invokeMethod<dynamic>('phone_window_read',{'package':args['package']?.toString() ?? '', 'window_id':args['window_id']});
            break;
          case 'window_tap_text':
            final target = args['text']?.toString() ?? '';
            if (_isSendActionLabel(target) && !_userExplicitlyRequestedSend) {
              throw StateError('Envio bloqueado: o pedido original não autorizou enviar/publicar.');
            }
            if (RegExp(r'\\b(pagar|pay|transferir|excluir|apagar|delete|comprar|purchase|permitir|allow|autorizar|authorize|checkout)\\b',caseSensitive:false).hasMatch(target)) {
              throw StateError('Ação crítica bloqueada no lote de janela. Observe a tela e obtenha autorização específica antes de prosseguir.');
            }
            result = await _channel.invokeMethod<dynamic>('phone_window_tap_text',{'package':args['package']?.toString() ?? '', 'window_id':args['window_id'], 'text':args['text']?.toString() ?? ''});
            break;
          case 'window_type_text':
            result = await _channel.invokeMethod<dynamic>('phone_window_type_text',{'package':args['package']?.toString() ?? '', 'window_id':args['window_id'], 'text':args['text']?.toString() ?? ''});
            break;
          case 'window_scroll':
            result = await _channel.invokeMethod<dynamic>('phone_window_scroll',{'package':args['package']?.toString() ?? '', 'window_id':args['window_id'], 'direction':args['direction']?.toString() ?? 'down'});
            break;
          default:
            throw ArgumentError('Ação não permitida no lote: $name');
        }
      } catch (error) {
        _audit.record('android_action_step', {'step':index + 1,'tool':name,'success':false,'durationMs':stepLatency.elapsedMilliseconds,'screenBefore':screenBefore,'screenAfter':_latestScreenEvent == null ? null : {'package':_latestScreenEvent!['package'],'screen':_latestScreenEvent!['screen'],'revision':_screenRevision},'arguments':args,'error':error.toString()});
        completed.add({'step':index + 1,'tool':name,'success':false,'error':error.toString()});
        success = false;
        break;
      }
      final failed = result == false ||
          (result is Map && result['success'] == false) ||
          (result is String && (result.startsWith('ERRO:') || result.startsWith('APP_NAO_DISPONIBILIZOU_JANELA') || result.startsWith('JANELA_NAO_ENCONTRADA') || result.startsWith('JANELA_FLUTUANTE_NAO_SUPORTADA')));
      _audit.record('android_action_step', {'step':index + 1,'tool':name,'success':!failed,'durationMs':stepLatency.elapsedMilliseconds,'screenBefore':screenBefore,'screenAfter':_latestScreenEvent == null ? null : {'package':_latestScreenEvent!['package'],'screen':_latestScreenEvent!['screen'],'revision':_screenRevision},'arguments':args,'result':result});
      completed.add({'step':index + 1,'tool':name,'success':!failed,'result':result});
      if (failed) { success = false; break; }
    }
    dynamic screen;
    final onlyVolumeActions = actions.every((raw) {
      if (raw is! Map) return false;
      return (raw['tool'] ?? raw['action'] ?? raw['name'])?.toString() == 'volume';
    });
    final lastStep = completed.isEmpty ? null : completed.last;
    if (onlyVolumeActions) {
      screen = null;
    } else if (lastStep != null && lastStep['tool'] == 'read_screen' && lastStep['success'] == true) {
      screen = lastStep['result'];
    } else if (_screenRevision > screenRevisionAtBatchStart &&
        (_latestScreenEvent?['screen']?.toString().trim().isNotEmpty ?? false)) {
      final event = _latestScreenEvent!;
      screen = {'package':event['package'], 'screen':event['screen'], 'windows':event['windows']};
    } else {
      try { screen = await _readPhoneScreen(); }
      catch (error) { screen = {'error':error.toString()}; }
    }
    return {'success':success && completed.length == actions.length,'completed_steps':completed,'screen':screen};
  }
  
  Future<Map<String,dynamic>> _generateVexaImage(String prompt,{String model='flux'}) async {
    if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
    final response = await http.post(
      Uri.parse('https://vexa-ai.pages.dev/image'),
      headers: {'Content-Type':'application/json','Accept':'application/json'},
      body: jsonEncode({'prompt':prompt.trim(),'model':model}),
    );
    if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('Vexa AI imagem HTTP ${response.statusCode}: ${response.body}');
    }
    final payload = jsonDecode(response.body) as Map<String,dynamic>;
    if (payload['success'] != true) throw StateError('Vexa AI não concluiu a imagem: ${payload['error'] ?? 'resposta inválida'}');
    final imageUrl = payload['proxy_url']?.toString();
    if (imageUrl == null || imageUrl.isEmpty) throw StateError('Vexa AI não retornou a URL da imagem.');
    if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
    final image = await http.get(Uri.parse(imageUrl));
    if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
    if (image.statusCode != 200 || image.bodyBytes.isEmpty) throw HttpException('Falha ao baixar imagem Vexa (HTTP ${image.statusCode}).');
    final docs = await getApplicationDocumentsDirectory();
    final directory = Directory('${docs.path}/NETWORK/Generated');
    if (!await directory.exists()) await directory.create(recursive:true);
    final mime = (image.headers['content-type'] ?? '').toLowerCase();
    final extension = mime.contains('webp') ? 'webp' : mime.contains('jpeg') || mime.contains('jpg') ? 'jpg' : 'png';
    final file = File('${directory.path}/image-vexa-${DateTime.now().millisecondsSinceEpoch}.$extension');
    await file.writeAsBytes(image.bodyBytes,flush:true);
    return {'success':true,'provider':'Vexa AI · gateway público','model':payload['model']?.toString() ?? model,'imageUrl':imageUrl,'savedPath':file.path,'bytes':image.bodyBytes.length,'note':'Gateway comunitário sujeito a limites por IP e disponibilidade do provedor upstream.'};
  }

  Future<Map<String,dynamic>> _generateVexaImageWithFailover(String prompt) async {
    final failures = <String>[];
    for (final model in const ['flux','turbo-img','kontext','seedream','nanobanana','hd']) {
      if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
      try {
        return await _generateVexaImage(prompt,model:model);
      } catch (error) {
        if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
        failures.add('$model: $error');
      }
    }
    throw StateError('Todos os modelos Vexa falharam: ${failures.join(' | ')}');
  }

  Future<Map<String,dynamic>> _generateNetworkImage(String prompt,{int width=512,int height=512}) async {
    try {
      return await _generateHordeImage(prompt,width:width,height:height);
    } catch (hordeError) {
      if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
      try {
        return await _generateVexaImageWithFailover(prompt);
      } catch (vexaError) {
        if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
        throw StateError('Falha nos dois geradores públicos. AI Horde: $hordeError. Vexa AI: $vexaError');
      }
    }
  }

  Future<Map<String,dynamic>> _generateHordeImage(String prompt,{int width=512,int height=512}) async {
    if (prompt.trim().isEmpty) throw ArgumentError('Descreva a imagem que deseja gerar.');
        final base = 'https://aihorde.net/api/v2';
    final headers = {'apikey':'0000000000','Client-Agent':'NETWORK:3.2.1:android','Content-Type':'application/json'};
    final submit = await http.post(Uri.parse('$base/generate/async'),headers:headers,body:jsonEncode({
      'prompt':prompt.trim(),
      'params':{'n':1,'width':width.clamp(256,512),'height':height.clamp(256,512),'steps':20,'sampler_name':'k_euler_a'},
      'nsfw':false,'censor_nsfw':true,
    }));
    if (submit.statusCode != 202 && submit.statusCode != 200) {
      throw HttpException('AI Horde não aceitou a imagem (HTTP ${submit.statusCode}): ${submit.body}');
    }
    final requestId = (jsonDecode(submit.body) as Map<String,dynamic>)['id']?.toString();
    if (requestId == null || requestId.isEmpty) throw StateError('AI Horde não retornou ID da geração.');
    // A fila externa pode demorar; não encerre uma missão por cronômetro.
    // Continue consultando até o provedor concluir ou declarar falha real.
    while (true) {
      if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
      await Future<void>.delayed(const Duration(seconds:2));
      if (_stopped) throw StateError('Geração de imagem interrompida pelo usuário.');
      final check = await http.get(Uri.parse('$base/generate/check/$requestId'),headers:headers);
      if (check.statusCode != 200) throw HttpException('AI Horde status HTTP ${check.statusCode}: ${check.body}');
      final state = jsonDecode(check.body) as Map<String,dynamic>;
      if (state['faulted'] == true) throw StateError('AI Horde marcou a geração como falha.');
      if (state['done'] == true) {
        final result = await http.get(Uri.parse('$base/generate/status/$requestId'),headers:headers);
        if (result.statusCode != 200) throw HttpException('AI Horde resultado HTTP ${result.statusCode}.');
        final payload = jsonDecode(result.body) as Map<String,dynamic>;
        final generations = (payload['generations'] as List?) ?? const [];
        if (generations.isEmpty || generations.first is! Map) throw StateError('AI Horde concluiu sem retornar imagem.');
        final imageUrl = (generations.first as Map)['img']?.toString();
        if (imageUrl == null || imageUrl.isEmpty) throw StateError('AI Horde não retornou URL da imagem.');
        final imageResponse = await http.get(Uri.parse(imageUrl));
        if (imageResponse.statusCode != 200 || imageResponse.bodyBytes.isEmpty) throw HttpException('Falha ao baixar imagem gerada (HTTP ${imageResponse.statusCode}).');
        final docs = await getApplicationDocumentsDirectory();
        final directory = Directory('${docs.path}/NETWORK/Generated');
        if (!await directory.exists()) await directory.create(recursive:true);
        final rawExtension = Uri.parse(imageUrl).path.split('.').last.toLowerCase();
        final extension = const {'png','webp','jpg','jpeg'}.contains(rawExtension) ? rawExtension : 'png';
        final file = File('${directory.path}/image-${DateTime.now().millisecondsSinceEpoch}.$extension');
        await file.writeAsBytes(imageResponse.bodyBytes,flush:true);
        return {'success':true,'provider':'AI Horde (anônimo)','requestId':requestId,'model':(generations.first as Map)['model']?.toString(),'imageUrl':imageUrl,'savedPath':file.path,'bytes':imageResponse.bodyBytes.length,'note':'Fila comunitária: tempo e disponibilidade dependem de GPUs voluntárias.'};
      }
    }
  }

  Future<dynamic> _executeTool(String name,Map<String,dynamic> args,{
    required String accessMode,
    required Future<bool> Function(String) confirmDangerous,
    required Future<String> Function(String) openAppFeature,
    bool modeAlreadyConfirmed = false,
  }) async {
    final isReadOnly = _readOnlyTools.contains(name);
    if (accessMode == 'readOnly' && !isReadOnly) return 'Ação bloqueada: o modo atual permite apenas leitura.';
    const safeImmediateAndroidTools = {'phone_batch','phone_open_app','phone_open_app_and_read','phone_browser_search'};
    final confirmedForMode = accessMode == 'confirm' && !isReadOnly &&
        !safeImmediateAndroidTools.contains(name) && !modeAlreadyConfirmed
        ? await confirmDangerous('Executar ferramenta $name com argumentos ${jsonEncode(args)}?')
        : modeAlreadyConfirmed;
    if (accessMode == 'confirm' && !isReadOnly && !safeImmediateAndroidTools.contains(name) && !confirmedForMode) return 'Ação cancelada pelo usuário.';
    final dangerous = RegExp(r'\b(rm\s+(?:-[a-zA-Z]*\s+)?|mkfs(?:\.|\s)|wipefs|dd\s+if=|truncate\s+-s|shutdown|reboot|DROP\s+DATABASE|DELETE\s+FROM)\b',caseSensitive:false);
    if (name == 'media_generate_image') return _generateNetworkImage(args['prompt'] as String,width:(args['width'] as num?)?.toInt() ?? 512,height:(args['height'] as num?)?.toInt() ?? 512);
    if (name == 'media_generate_video') { final prompt=(args['prompt'] as String).trim(); if(prompt.isEmpty) throw ArgumentError('Descreva o vídeo.'); await (await SharedPreferences.getInstance()).setString('network_pending_video_prompt',prompt); return await openAppFeature('video'); }
    if (name == 'memory_list') return _searchMemory('');
    if (name == 'memory_search') return _searchMemory(args['query'] as String);
    if (name == 'memory_save') return _saveMemory(args['title'] as String,args['content'] as String);
    if (name == 'app_knowledge_search') return _appKnowledge.search(packageName:args['package'] as String,task:args['task'] as String);
    if (name == 'app_knowledge_list') return _appKnowledge.list();
    if (name == 'app_knowledge_save') return _appKnowledge.save(packageName:args['package'] as String,appName:args['app_name'] as String,task:args['task'] as String,steps:List<String>.from(args['steps'] as List),verified:args['verified'] == true);
    if (name == 'web_search') return _web.search(args['query'] as String);
    if (name == 'web_open') return _web.open(args['url'] as String);
    if (name == 'ssh_list') {
      return (await ssh.targets()).map((t)=>{'name':t.name,'host':t.host,'connected':ssh.connected.contains(t.name)}).toList();
    }
    if (name == 'ssh_exec' || name == 'local_shell_exec') {
      final command = args['command'] as String;
      if (dangerous.hasMatch(command) && !confirmedForMode && !await confirmDangerous('Comando de alto risco: $command')) return 'Ação bloqueada pelo controle de segurança';
      if (name == 'ssh_exec') return ssh.executeWithStatus(args['server'] as String,command);
      return await _channel.invokeMethod<dynamic>('local_shell_exec',{'command':command,'workdir':args['workdir']?.toString() ?? ''}) ?? 'Termux não retornou saída.';
    }
    if (name == 'open_feature') return 'Recurso interno mantido no fluxo do chat; não vou abrir painel separado.';
    if (name == 'github_repositories') return github.repositories();
    if (name == 'phone_batch') {
      final rawActions = args['actions'];
      if (rawActions is! List) throw FormatException('phone_batch recebeu actions fora do formato de lista.');
      return _executePhoneBatch(List<dynamic>.from(rawActions));
    }
    if (name == 'phone_open_app_and_read') {
      if (await _multiWindowModeEnabled()) {
        return _channel.invokeMethod<dynamic>('phone_open_app_window',{'package':args['package']});
      }
      final opened = await _channel.invokeMethod<dynamic>('phone_open_app_and_read',{'package':args['package']});
      return _enrichScreenSnapshot(opened);
    }
    if (name == 'phone_browser_search') return _channel.invokeMethod<dynamic>('phone_browser_search',{'query':args['query']});
    if (name == 'phone_open_app') {
      if (await _multiWindowModeEnabled()) {
        return _channel.invokeMethod<dynamic>('phone_open_app_window',{'package':args['package']});
      }
      final opened = await _channel.invokeMethod<bool>('launch_app',{'package':args['package']}) ?? false;
      return opened ? 'Aplicativo aberto.' : 'Aplicativo não instalado ou não foi possível abri-lo.';
    }
    if (name == 'phone_open_app_window') return _channel.invokeMethod<dynamic>('phone_open_app_window',{'package':args['package']});
    if (name == 'phone_list_apps') return _channel.invokeMethod<dynamic>('phone_list_apps');
    if (name == 'phone_android_sensitivity') return _channel.invokeMethod<dynamic>('phone_android_sensitivity');
    if (name == 'phone_screen_read') return _readPhoneScreen();
    if (name == 'phone_screen_ocr_capture') return _captureAndReadScreen();
    if (name == 'phone_tap_text') return _tapPhoneText(args['text']?.toString() ?? '');
    if (name == 'phone_tap') return _channel.invokeMethod<dynamic>('phone_tap',{'x':args['x'],'y':args['y']});
    if (name == 'phone_long_press') return _channel.invokeMethod<dynamic>('phone_long_press',{'x':args['x'],'y':args['y'],'duration':args['duration'] ?? 900});
    if (name == 'phone_swipe') return _channel.invokeMethod<dynamic>('phone_swipe',{'x1':args['x1'],'y1':args['y1'],'x2':args['x2'],'y2':args['y2'],'duration':args['duration'] ?? 350});
    if (name == 'phone_wait_for_text') return _waitForPhoneText(args['text']?.toString() ?? '');
    if (name == 'phone_focus_input') return _channel.invokeMethod<dynamic>('phone_focus_input',{
      'timeoutMs':0,
      'purpose':args['purpose'] ?? args['query'] ?? '',
    });
    if (name == 'phone_type_text') return _channel.invokeMethod<dynamic>('phone_type_text',{'text':args['text']});
    if (name == 'phone_scroll') return _channel.invokeMethod<dynamic>('phone_scroll',{'direction':args['direction']});
    if (name == 'phone_press_back') return _channel.invokeMethod<dynamic>('phone_press_back');
    if (name == 'phone_window_capabilities') return _channel.invokeMethod<dynamic>('phone_window_capabilities');
    if (name == 'phone_window_list') return _channel.invokeMethod<dynamic>('phone_window_list');
    if (name == 'phone_window_read') return _channel.invokeMethod<dynamic>('phone_window_read',{'package':args['package'],'window_id':args['window_id']});
    if (name == 'phone_window_tap_text') return _channel.invokeMethod<dynamic>('phone_window_tap_text',{'package':args['package'],'window_id':args['window_id'],'text':args['text']});
    if (name == 'phone_window_type_text') return _channel.invokeMethod<dynamic>('phone_window_type_text',{'package':args['package'],'window_id':args['window_id'],'text':args['text']});
    if (name == 'phone_window_scroll') return _channel.invokeMethod<dynamic>('phone_window_scroll',{'package':args['package'],'window_id':args['window_id'],'direction':args['direction']});
    return 'Ferramenta desconhecida: '+name;
  }

  // Resolve asynchronous values recursively before passing tool results to JSON.
  // Some Android platform-channel responses may contain nested Future objects.
  Future<dynamic> _resolveJsonValue(dynamic value) async {
    if (value is Future) return _resolveJsonValue(await value);
    if (value is Map) {
      final resolved = <String, dynamic>{};
      for (final entry in value.entries) {
        resolved[entry.key.toString()] = await _resolveJsonValue(entry.value);
      }
      return resolved;
    }
    if (value is Uint8List) return base64Encode(value);
    if (value is Iterable) {
      final resolved = <dynamic>[];
      for (final item in value) {
        resolved.add(await _resolveJsonValue(item));
      }
      return resolved;
    }
    if (value == null || value is String || value is num || value is bool) return value;
    if (value is DateTime) return value.toIso8601String();
    if (value is Uri) return value.toString();
    throw StateError('Resultado de ferramenta contém tipo não serializável: ${value.runtimeType}');
  }

  Future<Map<String,dynamic>> _streamSpecialistTurnWithRetry({
    required String endpoint,
    required String model,
    required String token,
    required List<Map<String,dynamic>> messages,
  }) async {
    http.Client? client;
    var retryCount = 0;
    try {
      while (true) {
        client ??= http.Client();
        _specialistClients.add(client);
        try {
          final response = await _streamTurn(
            endpoint:endpoint, model:model, token:token,
            messages:messages, tools:const [], onTextChunk:(_) {},
            requestClient:client,
          );
          final content = response['content']?.toString().trim() ?? '';
          if (content.isEmpty) {
            throw StateError('O especialista encerrou a resposta vazia (empty response).');
          }
          return response;
        } catch (error) {
          if (_stopped) rethrow;
          final errorText = error.toString();
          final match = RegExp(r'IA HTTP (\d{3})').firstMatch(errorText);
          final status = match == null ? 0 : int.tryParse(match.group(1)!) ?? 0;
          final lower = errorText.toLowerCase();
          final retryable = status == 408 || status == 425 || status == 429 ||
              status == 500 || status == 502 || status == 503 || status == 504 ||
              error is TimeoutException || error is SocketException ||
              error is http.ClientException || error is HandshakeException ||
              error is TlsException || lower.contains('connection reset') ||
              lower.contains('connection closed') || lower.contains('empty response');
          if (!retryable || retryCount >= 2) rethrow;
          var delay = Duration.zero;
          if (status == 429) {
            final retryAfter = RegExp(r'Aguarde pelo menos (\d+)').firstMatch(errorText);
            final seconds = retryAfter == null ? null : int.tryParse(retryAfter.group(1)!);
            if (seconds != null && seconds > 0) {
              delay = Duration(seconds:seconds);
            } else if (retryCount > 0) {
              delay = Duration(seconds:1 << (retryCount - 1));
            }
          }
          _audit.record('specialist_provider_retry', {
            'status':status, 'attempt':retryCount + 1,
            'delayMs':delay.inMilliseconds,
          });
          _specialistClients.remove(client);
          client.close();
          client = null;
          if (delay > Duration.zero) {
            await Future.any<void>([
              Future<void>.delayed(delay),
              _stopSignal?.future ?? Future<void>.value(),
            ]);
          }
          if (_stopped) throw StateError('Execução interrompida pelo usuário.');
          retryCount++;
        }
      }
    } finally {
      if (client != null) {
        _specialistClients.remove(client);
        client.close();
      }
    }
  }

  Future<Map<String,dynamic>> _consultSpecialists(Map<String,dynamic> args, void Function(String) onProgress) async {
    final ids = (args['specialists'] as List? ?? const []).map((value) => value.toString()).toSet().toList();
    if (ids.isEmpty || ids.length > 2) throw ArgumentError('Escolha de 1 a 2 especialistas distintos.');
    final profiles = ids.map(AgentOrchestrator.find).toList();
    if (profiles.any((profile) => profile == null)) {
      final invalid = ids.where((id) => AgentOrchestrator.find(id) == null).join(', ');
      throw ArgumentError('Especialista não encontrado no catálogo: $invalid');
    }
    final task = args['task']?.toString().trim() ?? '';
    if (task.isEmpty || task.length > 12000) throw ArgumentError('Tarefa do especialista vazia ou muito longa.');
    final context = args['context']?.toString() ?? '';
    final endpoint = await ai.endpoint, model = await ai.model, token = await ai.apiKey;
    onProgress('Consultando ${profiles.length} especialistas em paralelo');
    final results = await Future.wait(profiles.map((profile) async {
      final specialist = profile!;
      final elapsed = Stopwatch()..start();
      try {
        final specialistMessages = [
          {'role':'system','content':'Você é o especialista ${specialist.name}. ${specialist.guidance}\nAnalise somente a tarefa e o contexto fornecidos. Não execute ferramentas, não invente verificações e não assuma controle do usuário. Retorne riscos, fatos que precisam ser validados e uma recomendação objetiva em português.'},
          {'role':'user','content':'TAREFA:\n$task\n\nCONTEXTO DISPONÍVEL:\n${context.length > 12000 ? context.substring(0,12000) : context}'},
        ];
        // Especialistas usam o provedor configurado pelo usuário. Não percorra
        // provedores públicos em cascata: isso triplica a latência e pode enviar
        // contexto privado a serviços que não foram configurados.
        final response = await _streamSpecialistTurnWithRetry(
          endpoint:endpoint,model:model,token:token,
          messages:specialistMessages,
        );
        return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'analysis':response['content']?.toString() ?? ''};
      } catch (error) {
        return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'error':error.toString()};
      } finally {
        AgentPerformanceMetrics.record('specialist.${specialist.domain}', elapsed.elapsed);
      }
    }));
    return {'requested':ids.length,'completed':results.where((r) => r['analysis'] != null).length,'maxConcurrency':2,'results':results};
  }

  Future<Map<String,dynamic>> _runToolCall(
    dynamic raw, {
    required String accessMode,
    required Future<bool> Function(String) confirmDangerous,
    required void Function(String) onProgress,
    required Future<String> Function(String) openAppFeature,
  }) async {
    final call = Map<String,dynamic>.from(raw as Map);
    final id = call['id']?.toString();
    final fn = Map<String,dynamic>.from(call['function'] as Map);
    final name = fn['name']?.toString() ?? 'unknown';
    final latency = Stopwatch()..start();
    final rawArguments = fn['arguments'];
    _audit.record('tool_call_started', {'callId':id ?? '', 'tool':name, 'argumentFingerprint':NetworkTaskJournal.fingerprint(rawArguments?.toString() ?? ''), 'parallelGroup':null});
    final journalCallId = (id != null && id.isNotEmpty)
        ? id
        : '$name-${NetworkTaskJournal.fingerprint(rawArguments?.toString() ?? '')}';
    try {
      await _journal.recordToolStarted(
        journalCallId,
        name,
        NetworkTaskJournal.fingerprint(rawArguments?.toString() ?? ''),
      );
    } catch (_) {}
    try {
      final decoded = jsonDecode(rawArguments is String ? rawArguments : '{}');
      if (decoded is! Map) throw FormatException('Argumentos da ferramenta precisam ser um objeto JSON.');
      final args = Map<String,dynamic>.from(decoded);
      final output = name == 'agent_consult'
          ? await _consultSpecialists(args,onProgress)
          : name == 'agent_performance_report'
              ? AgentPerformanceMetrics.snapshot()
              : await _executeTool(name,args,accessMode:accessMode,confirmDangerous:confirmDangerous,openAppFeature:openAppFeature);
      final safeOutput = await _resolveJsonValue(output);
      _audit.record('tool_call_finished', {'callId':id ?? '', 'tool':name, 'classification':NetworkActionVerifier.classify(safeOutput), 'durationMs':latency.elapsedMilliseconds, 'arguments':args, 'result':safeOutput});
      try { await _journal.recordToolFinished(journalCallId, NetworkActionVerifier.classify(safeOutput)); } catch (_) {}
      return {'role':'tool','tool_call_id':id ?? '', 'content':jsonEncode(safeOutput)};
    } catch (error, stack) {
      _audit.record('tool_call_exception', {'callId':id ?? '', 'tool':name, 'durationMs':latency.elapsedMilliseconds, 'error':error.toString(), 'stackTrace':stack.toString(), 'argumentFingerprint':NetworkTaskJournal.fingerprint(rawArguments?.toString() ?? '')});
      try { await _journal.recordToolFinished(journalCallId, 'failed'); } catch (_) {}
      return {'role':'tool','tool_call_id':id ?? '', 'content':jsonEncode({'error':error.toString(),'tool':name})};
    } finally {
      AgentPerformanceMetrics.record('tool.$name', latency.elapsed);
    }
  }

  Future<String> run({
    required String prompt, required String executionMode, required String accessMode,
    required List<Map<String,String>> history, required List<Map<String,String>> images,
    List<Map<String,dynamic>>? resumeMessages,
    required Future<bool> Function(String) confirmDangerous,
    required void Function(String) onProgress, required void Function(String) onTextChunk,
    required void Function(String, String, String?) onToolActivity,
    required Future<String> Function(String) openAppFeature,
  }) async {
    if (_runInProgress) {
      _audit.record('concurrent_run_rejected', {'promptLength':prompt.length});
      return 'Já existe uma missão em execução. Aguarde a resposta atual para enviar outra solicitação.';
    }
    _runInProgress = true;
    try {
      return await _runInternal(
        prompt:prompt, executionMode:executionMode, accessMode:accessMode,
        history:history, images:images, resumeMessages:resumeMessages,
        confirmDangerous:confirmDangerous, onProgress:onProgress,
        onTextChunk:onTextChunk, onToolActivity:onToolActivity,
        openAppFeature:openAppFeature,
      );
    } finally {
      _runInProgress = false;
    }
  }

  Future<String> _runInternal({
    required String prompt, required String executionMode, required String accessMode,
    required List<Map<String,String>> history, required List<Map<String,String>> images,
    List<Map<String,dynamic>>? resumeMessages,
    required Future<bool> Function(String) confirmDangerous,
    required void Function(String) onProgress, required void Function(String) onTextChunk,
    required void Function(String, String, String?) onToolActivity,
    required Future<String> Function(String) openAppFeature,
  }) async {
    _stopped = false;
    _stopSignal = Completer<void>();
    _activeUserPrompt = prompt;
    final taskLatency = Stopwatch()..start();
    AgentPerformanceMetrics.beginRun();
    try { await _journal.begin(prompt); } catch (_) {}
    try { await _audit.startSession(prompt: prompt, model: 'configured-provider', endpoint: 'configured-endpoint', accessMode: accessMode, executionMode: executionMode); } catch (_) {}
    final localGreeting = resumeMessages == null && images.isEmpty && history.isEmpty
        ? NetworkExecutionPolicy.simpleGreetingReply(prompt)
        : null;
    if (localGreeting != null) {
      _audit.record('local_fast_path', {'path':'simple_greeting','durationMs':taskLatency.elapsedMilliseconds});
      try { await _audit.finishSession(status:'completed'); } catch (_) {}
      try { await _journal.complete(); } catch (_) {}
      AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
      return localGreeting;
    }
    await _screenSubscription?.cancel();
    _screenRevision = 0;
    _lastScreenRevisionSent = 0;
    _latestScreenEvent = null;
    _screenChangeSignal = null;
    final directVolume = resumeMessages == null && images.isEmpty && accessMode != 'readOnly'
        ? AgentIntentRouter.simpleVolumeAction(prompt) : null;
    if (directVolume != null) {
      onProgress('Ajustando o volume diretamente no Android');
      try {
        _audit.record('direct_action_started', {'action':'phone_volume','arguments':directVolume});
        final rawResult = await _channel.invokeMethod<dynamic>('phone_volume', directVolume);
        _audit.record('direct_action_finished', {'action':'phone_volume','result':rawResult,'durationMs':taskLatency.elapsedMilliseconds});
        if (rawResult is! Map) throw StateError('O Android não retornou o novo nível de volume.');
        final volume = Map<String,dynamic>.from(rawResult);
        try { await _audit.finishSession(status:'completed'); } catch (_) {}
        try { await _journal.complete(); } catch (_) {}
        AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
        return 'Volume ' + volume['stream'].toString() + ' ajustado para ' +
            volume['percent'].toString() + '% (nível ' + volume['current'].toString() +
            '/' + volume['maximum'].toString() + ').';
      } catch (error, stack) {
        _audit.record('direct_action_exception', {'action':'phone_volume','error':error.toString(),'stackTrace':stack.toString()});
        try { await _audit.finishSession(status:'failed',error:error.toString()); } catch (_) {}
        AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
        return 'Não consegui ajustar o volume: $error';
      }
    }
    try { await _channel.invokeMethod('agent_keep_alive_start'); } catch (_) {}
    _screenSubscription = _screenEvents.receiveBroadcastStream().listen((event) {
      if (event is Map) {
        final ingestLatency = Stopwatch()..start();
        _latestScreenEvent = Map<String,dynamic>.from(event);
        _audit.record('accessibility_event', Map<String,dynamic>.from(event));
        AgentPerformanceMetrics.recordMilliseconds('accessibility.event_age', (event['eventAgeMs'] as num?) ?? 0);
        AgentPerformanceMetrics.recordMilliseconds('accessibility.snapshot_build', (event['snapshotBuildMs'] as num?) ?? 0);
        _screenRevision++;
        AgentPerformanceMetrics.record('accessibility.dart_ingest', ingestLatency.elapsed);
        final signal = _screenChangeSignal;
        if (signal != null && !signal.isCompleted) signal.complete(_screenRevision);
      }
    }, onError: (_) {});
    // A leitura inicial só é necessária quando o pedido Android depende da tela
    // atual (referências como "isso/aqui/essa conversa") ou não identifica o app.
    // Pedidos explícitos com app e ação começam sem a espera síncrona de até 1,8 s.
    final isAndroidRequest = AgentIntentRouter.isAndroidExecutionTask(prompt);
    final hasExplicitApp = RegExp(
      r'\b(whatsapp|telegram|instagram|facebook|messenger|chrome|youtube|gmail|outlook|configura[cç][oõ]es|telefone|mensagens)\b',
      caseSensitive:false,
    ).hasMatch(prompt) || AgentIntentRouter.simpleOpenApp(prompt) != null;
    final directSystemControl = RegExp(r'\b(volume|som|áudio|audio|silenciar|toque|campainha|alarme)\b',caseSensitive:false).hasMatch(prompt);
    final needsForegroundSnapshot = isAndroidRequest && !directSystemControl && (
      resumeMessages != null ||
      !hasExplicitApp ||
      RegExp(r'\b(aqui|isso|esse|essa|esta|este|ele|ela|dele|dela|conversa atual|mensagem atual|tela atual|esse erro)\b',caseSensitive:false).hasMatch(prompt)
    );
    String initialScreenContext = '';
    if (needsForegroundSnapshot) {
      try {
        final currentScreen = await _readPhoneScreen()
            ;
        initialScreenContext = currentScreen?.toString() ?? '';
      } catch (_) {
        initialScreenContext = '';
      }
    }
    // Fast-path only a clear, standalone app-open request: no model call, no memory scan.
    // It is disabled for read-only, resumed, contextual, or multi-action requests.
    final directApp = resumeMessages == null && history.isEmpty && images.isEmpty &&
        accessMode != 'readOnly' ? AgentIntentRouter.simpleOpenApp(prompt) : null;
    if (directApp != null) {
      final pending = await pendingTask();
      if (pending == null) {
        // Abrir um aplicativo é uma ação comum e reversível; não criar espera por confirmação redundante.
        onProgress('Abrindo $directApp diretamente');
        try {
          _audit.record('direct_action_started', {'action':'open_app','app':directApp});
          final opened = await _executePhoneBatch([
            {'tool':'open_app','args':{'app':directApp}},
          ]);
          final ok = opened['success'] == true;
          _audit.record('direct_action_finished', {'action':'open_app','success':ok,'result':opened});
          final screen = opened['screen']?.toString() ?? '';
          await _screenSubscription?.cancel();
          _screenSubscription = null;
          try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
          try { await _audit.finishSession(status:ok ? 'completed' : 'failed'); } catch (_) {}
          if (ok) { try { await _journal.complete(); } catch (_) {} }
          AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
          return ok
              ? 'Abri $directApp e confirmei a janela acessível.\n$screen'
              : 'Não consegui confirmar a abertura de $directApp. Resultado real: ${jsonEncode(opened)}';
        } catch (error, stack) {
          _audit.record('direct_action_exception', {'action':'open_app','error':error.toString(),'stackTrace':stack.toString()});
          try { await _audit.finishSession(status:'failed',error:error.toString()); } catch (_) {}
          await _screenSubscription?.cancel();
          _screenSubscription = null;
          try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
          AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
          return 'Falha ao abrir $directApp: $error';
        }
      }
    }
    final endpoint = await ai.endpoint, model = await ai.model, token = await ai.apiKey;
    final system = (await ai.systemPrompt) +
      'Cumpra o objetivo do usuário diretamente, sem etapas extras. Use apenas as ferramentas necessárias; não repita ações concluídas nem faça verificações por rotina. Continue até concluir, ser interrompido ou encontrar bloqueio externo real. Modo de execução: '+executionMode+'. Modo de acesso: '+accessMode+'.';
    final messages = resumeMessages != null
        ? resumeMessages.map((m) => Map<String,dynamic>.from(m)).toList()
        : <Map<String,dynamic>>[
            {'role':'system','content':system},
            ...history.map((m)=>{'role':m['role'],'content':m['content']}),
            {'role':'user','content':images.isEmpty ? prompt : <Map<String,dynamic>>[{'type':'text','text':prompt}, ...images.map((image)=>{'type':'image_url','image_url':{'url':'data:'+image['mime']!+';base64,'+image['base64']!}})]}
          ];
    if (initialScreenContext.trim().isNotEmpty) {
      final screenContextMessage = {'role':'system','content':'TELA ATUAL OBSERVADA NO INÍCIO DESTA SOLICITAÇÃO (snapshot de Acessibilidade, não inferência):\\n$initialScreenContext\\nUse este contexto para resolver referências do usuário como aqui/isso/esse erro. Se precisar, atualize com phone_screen_read.'};
      messages.insert(messages.isNotEmpty && messages.first['role'] == 'system' ? 1 : 0, screenContextMessage);
    }
    if (resumeMessages == null) {
      final isAndroidTask = RegExp(r'android|celular|telefone|smartphone|app|whatsapp|telegram|notifica|permiss[aã]o|acessibilidade|tela|aplicativo|abrir app|toque|digitar|clicar|janela flutuante|pop.?up|aparelho|mobile',caseSensitive:false).hasMatch(prompt);
      final explicitlyMemoryRelated = RegExp(r'lembra|mem[oó]ria|anterior|da [uú]ltima vez|hist[oó]rico|fluxo aprendido|aprendeu',caseSensitive:false).hasMatch(prompt);
      final relevantMemory = (isAndroidTask && !explicitlyMemoryRelated) ? const <Map<String,dynamic>>[] : await _searchMemory(prompt);
      if (relevantMemory.isNotEmpty) {
        messages.insert(1, {'role':'system','content':'MEMÓRIA PERSISTENTE RELEVANTE (contexto salvo anteriormente; use apenas quando pertinente):\n'+jsonEncode(relevantMemory)});
      }
    } else if (messages.isNotEmpty && messages.last['role'] == 'assistant' && messages.last['tool_calls'] is List) {
      // A process may die after a UI action but before its result is checkpointed.
      // Never replay an uncertain side effect blindly: ask the model to inspect state.
      final pendingCalls = List<dynamic>.from(messages.last['tool_calls'] as List);
      for (final pending in pendingCalls) {
        final call = Map<String,dynamic>.from(pending as Map);
        messages.add({
          'role':'tool',
          'tool_call_id':call['id']?.toString() ?? '',
          'content':jsonEncode({'interrupted':true,'instruction':'O processo foi interrompido durante esta ação e o resultado é desconhecido. NÃO repita a ação automaticamente. Inspecione o estado atual e confirme se ela já aconteceu; só então continue o objetivo original.'})
        });
      }
    }
    if (_stopped) throw StateError('Execução interrompida');
    final recentContext = messages.where((message) => message['role'] == 'user' || message['role'] == 'assistant')
        .toList().reversed.map((message) {
          final value = message['content'];
          return value is String ? value : '';
        }).join('\n');
    final availableTools = _availableTools('$prompt\n$recentContext');
    final isAndroidExecutionTask = AgentIntentRouter.isAndroidExecutionTask(prompt);
    final taskNeedsSpecialists = (prompt.trim().length > 220 ||
      RegExp(r'\b(pesquis|investig|compar|analis|arquitet|planej|projet|código|codigo|debug|auditor|estrateg|relat[oó]rio|v[aá]rios apps|m[uú]ltipl|complex)\b',caseSensitive:false).hasMatch(prompt)) && !isAndroidExecutionTask;
    if (isAndroidExecutionTask) {
      messages.add({'role':'system','content':'ANDROID ACTION-FIRST: comece pela primeira ação útil em phone_batch. Não faça inventário, auditoria de permissões, consulta de memória ou leitura repetida antes dela. Agrupe passos mecânicos previsíveis; use somente alvos visíveis e dados atuais. Pare no primeiro bloqueio técnico real.'});
    }
    if (taskNeedsSpecialists) {
      final specialistRoutingLatency = Stopwatch()..start();
      final specialistDirectory = AgentOrchestrator.directoryFor(prompt, limit:5);
      AgentPerformanceMetrics.record('agents.local_routing', specialistRoutingLatency.elapsed);
      messages.add({'role':'system','content':'CATÁLOGO DE ESPECIALISTAS (catálogo amplo de 130 perfis; apresente somente os 5 mais relevantes para esta tarefa e consulte no máximo 2 em paralelo):\n$specialistDirectory\nEspecialistas apenas aconselham; você continua coordenando e executando. Para tarefa simples/urgente não delegue. Em tarefas complexas, consulte 1 ou 2 especialistas adequados somente se isso reduzir risco ou melhorar significativamente o resultado. Não convoque todos nem faça consultas em cascata. Não trate os 130 perfis como 130 modelos independentes. Se métricas forem solicitadas, use agent_performance_report e apresente medições reais.'});
    } else {
      messages.add({'role':'system','content':'Especialistas estão disponíveis via agent_consult, mas não consulte em tarefa simples ou urgente. Delegue apenas se reduzir risco ou melhorar significativamente o resultado.'});
    }
    messages.add({'role':'system','content':'REGRA FINAL: execute somente o pedido. Ações explícitas e claras devem ser concluídas sem confirmação redundante. Não acrescente ações nem verificações depois da última etapa solicitada.'});
    var inferenceRounds = 0;
    var lastKnowledgePackage = '';
    // Persist the user's mission before the first network request. A crash or
    // Android process kill during the very first inference must not erase it.
    await _saveCheckpoint(prompt, messages, phase: 'ready', inferenceRounds: 0);
    while (true) {
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      inferenceRounds++;
      // Sem teto artificial de etapas: a tarefa segue até concluir, falhar de verdade
      // ou receber interrupção explícita do usuário. Checkpoints preservam a retomada.

      // O estado já foi salvo antes da chamada de ferramenta e após cada resultado.
      // Não regrave o histórico inteiro aqui: isso duplicava I/O antes de cada inferência.
      // Eventos de tela atualizam o contexto, mas não cancelam HTTP em andamento:
      // cancelar a inferência desperdiça tokens, conexões e limites do provedor.
      if (_latestScreenEvent != null && _lastScreenRevisionSent != _screenRevision) {
        final event = _latestScreenEvent!;
        final currentPackage = event['package']?.toString() ?? '';
        final liveScreenMessage = <String,dynamic>{
          'role':'system',
          'content':'ATUALIZAÇÃO EM TEMPO REAL DA ACESSIBILIDADE (revisão $_screenRevision): pacote=$currentPackage; evento_origem=${event['event_source_package'] ?? ''}; tela=${event['screen'] ?? 'sem snapshot'}; janelas=${jsonEncode(event['windows'] ?? const [])}. Use este estado mais recente.'
        };
        // Mantém apenas o snapshot mais recente para o contexto não crescer a cada evento.
        final previousScreenMessage = messages.lastIndexWhere((item) =>
            item['role'] == 'system' &&
            item['content']?.toString().startsWith('ATUALIZAÇÃO EM TEMPO REAL DA ACESSIBILIDADE') == true);
        if (previousScreenMessage >= 0) {
          messages[previousScreenMessage] = liveScreenMessage;
        } else {
          messages.add(liveScreenMessage);
        }
        if (currentPackage.isNotEmpty && currentPackage != lastKnowledgePackage) {
          lastKnowledgePackage = currentPackage;
        }
        _lastScreenRevisionSent = _screenRevision;
      }
      final screenRevisionAtStart = _screenRevision;
      final packageAtInferenceStart = _latestScreenEvent?['package']?.toString();
      onProgress('Raciocinando');
      final inferenceLatency = Stopwatch()..start();
      _audit.record('model_inference_started', {'round':inferenceRounds,'model':model,'endpointHost':Uri.tryParse(endpoint)?.host ?? '', 'messageCount':messages.length,'toolCount':availableTools.length,'promptChars':messages.fold<int>(0,(sum,m)=>sum+(m['content']?.toString().length ?? 0))});
      Map<String,dynamic> message;
      try {
        message = await _streamTurnWithRetry(
          endpoint:endpoint,model:model,token:token,messages:messages,
          tools:availableTools,onTextChunk:onTextChunk,onProgress:onProgress,
        );
      } catch (error) {
        final detail = error.toString();
        if (RegExp(r'IA HTTP 429|HTTP 429|limite de requisições', caseSensitive:false).hasMatch(detail)) {
          // A cota do provedor não pode ser contornada pela aplicação. Preserve
          // o histórico e o ponto atual para que o usuário retome sem reexecutar
          // ações já concluídas nem gerar novas chamadas em loop.
          await _saveCheckpoint(
            prompt, messages,
            phase:'provider_rate_limited',
            inferenceRounds:inferenceRounds,
          );
          await _markCheckpointPaused();
          await _screenSubscription?.cancel();
          _screenSubscription = null;
          try { await _audit.finishSession(status:'paused',error:detail); } catch (_) {}
          try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
          AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
          throw StateError(
            'O provedor manteve o limite de chamadas (HTTP 429) após tentativas automáticas controladas. '
            'A missão e o histórico foram preservados para retomada; '
            'nenhuma ação concluída será repetida automaticamente. '
            'Tente novamente quando a cota liberar ou configure outro provedor/modelo.',
          );
        }
        rethrow;
      }
      _audit.record('model_inference_finished', {'round':inferenceRounds,'durationMs':inferenceLatency.elapsedMilliseconds,'responseChars':message['content']?.toString().length ?? 0,'toolCalls':((message['tool_calls'] as List?) ?? const []).length,'usage':message['usage']});
      _audit.record('assistant_decision', {'round':inferenceRounds,'visibleContent':message['content']?.toString() ?? '', 'toolNames':((message['tool_calls'] as List?) ?? const []).map((raw) { try { return Map<String,dynamic>.from(Map<String,dynamic>.from(raw as Map)['function'] as Map)['name']?.toString() ?? 'unknown'; } catch (_) { return 'unknown'; } }).toList()});
      // O checkpoint será gravado uma vez com a resposta do modelo; evita serializar
      // novamente o mesmo histórico antes de acrescentar a mensagem recebida.
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      final returnedCalls = (message['tool_calls'] as List?) ?? const [];
      final effectiveCalls = returnedCalls;
      final latestScreenPackage = _latestScreenEvent?['package']?.toString();
      final packageChangedDuringInference = packageAtInferenceStart != latestScreenPackage;
      final hasCoordinatePhoneAction = effectiveCalls.any((raw) {
        try {
          final call = Map<String,dynamic>.from(raw as Map);
          final function = Map<String,dynamic>.from(call['function'] as Map);
          final name = function['name']?.toString();
          if (name == 'phone_tap' || name == 'phone_double_tap' || name == 'phone_long_press' || name == 'phone_swipe' || name == 'phone_drag') return true;
          if (name != 'phone_batch') return false;
          final rawArgs = function['arguments'];
          final args = jsonDecode(rawArgs is String ? rawArgs : '{}');
          final actions = args is Map ? (args['actions'] as List? ?? const []) : const [];
          return actions.any((item) {
            if (item is! Map) return false;
            final action = item['tool']?.toString();
            return action == 'tap' || action == 'double_tap' || action == 'long_press' || action == 'swipe' || action == 'drag';
          });
        } catch (_) {
          return true;
        }
      });
      // Texto/foco são resolvidos contra a árvore atual no instante da ação.
      // Mudanças de conteúdo não devem desperdiçar outra inferência. Só
      // descartamos coordenadas antigas ou ações quando o app ativo mudou.
      if (returnedCalls.isNotEmpty && hasCoordinatePhoneAction &&
          (packageChangedDuringInference || _screenRevision != screenRevisionAtStart)) {
        final latest = _latestScreenEvent;
        messages.add({'role':'system','content':'O app ativo mudou ou a tela mudou durante uma ação por coordenadas. A ação potencialmente obsoleta foi descartada. Estado mais recente: pacote=${latest?['package'] ?? 'desconhecido'}; ${latest?['screen'] ?? 'tela alterada; leia novamente com phone_screen_read'}. Reavalie somente o alvo necessário.'});
        _lastScreenRevisionSent = _screenRevision;
        onProgress('App mudou ou coordenadas ficaram obsoletas; reavaliando alvo');
        continue;
      }
      // Preserve todas as chamadas do mesmo turno. São executadas em ordem; assim a IA
      // não precisa consumir uma nova chamada de inferência para cada ação já decidida.
      messages.add(message);
      await _saveCheckpoint(prompt, messages);
      final calls = (message['tool_calls'] as List?) ?? const [];
      if (calls.isEmpty) {
        // Igual à execução-base: não fazer uma chamada extra de inferência
        // apenas para exigir uma segunda prova depois de uma resposta final.
        // As ferramentas já são verificadas individualmente pelo executor/journal.
        await _screenSubscription?.cancel();
        _screenSubscription = null;
        try { await _audit.finishSession(status:'completed'); } catch (_) {}
        try { await _journal.complete(); } catch (_) {}
        await _clearCheckpoint();
        try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
        AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
        return message['content']?.toString().trim() ?? '';
      }

      // Leituras independentes de rede/memória podem ocorrer juntas.
      // Ferramentas Android, SSH mutável, shell e qualquer ação com efeito
      // permanecem serializadas para não disputar estado nem repetir efeitos.
      bool canRunInParallel(dynamic raw) {
        try {
          final call = Map<String,dynamic>.from(raw as Map);
          final function = Map<String,dynamic>.from(call['function'] as Map);
          const safeIndependentReads = {
            'memory_list', 'memory_search', 'app_knowledge_search',
            'app_knowledge_list', 'web_search', 'web_open', 'ssh_list',
            'github_repositories', 'phone_list_apps',
            'phone_android_sensitivity', 'phone_screen_read',
            'phone_window_capabilities', 'phone_window_list',
            'phone_window_read', 'phone_wait_for_text',
          };
          return safeIndependentReads.contains(function['name']);
        } catch (_) {
          return false;
        }
      }

      var callIndex = 0;
      while (callIndex < calls.length) {
        if (_stopped) throw StateError('Execução interrompida pelo usuário.');
        if (canRunInParallel(calls[callIndex])) {
          final batch = <dynamic>[];
          while (callIndex < calls.length && canRunInParallel(calls[callIndex])) {
            batch.add(calls[callIndex]);
            callIndex++;
          }
          onProgress('Executando ${batch.length} consultas independentes em paralelo');
          for (final raw in batch) {
            final item = Map<String,dynamic>.from(raw as Map);
            final fn = Map<String,dynamic>.from(item['function'] as Map);
            final rawArgs = fn['arguments'];
            dynamic parsedArgs;
            try { parsedArgs = rawArgs is String ? jsonDecode(rawArgs) : rawArgs; } catch (_) { parsedArgs = rawArgs?.toString(); }
            onToolActivity(fn['name']?.toString() ?? 'tool', 'running', jsonEncode({'arguments': parsedArgs}));
          }
          final results = await Future.wait(batch.map((raw) => _runToolCall(
            raw,
            accessMode: accessMode,
            confirmDangerous: confirmDangerous,
            onProgress: onProgress,
            openAppFeature: openAppFeature,
          )));
          if (_stopped) throw StateError('Execução interrompida pelo usuário.');
          for (var i = 0; i < results.length; i++) {
            final item = Map<String,dynamic>.from(batch[i] as Map);
            final fn = Map<String,dynamic>.from(item['function'] as Map);
            final resultText = results[i]['content']?.toString() ?? '';
            final failed = _toolResultHasFailure(resultText);
            final rawArgs = fn['arguments'];
            dynamic parsedArgs;
            dynamic parsedResult;
            try { parsedArgs = rawArgs is String ? jsonDecode(rawArgs) : rawArgs; } catch (_) { parsedArgs = rawArgs?.toString(); }
            try { parsedResult = jsonDecode(resultText); } catch (_) { parsedResult = resultText; }
            onToolActivity(fn['name']?.toString() ?? 'tool', failed ? 'failed' : 'done',
              jsonEncode({'arguments': parsedArgs, 'result': parsedResult, 'rawResult': resultText}));
          }
          messages.addAll(results);
          final failedReads = results.where((item) => _toolResultHasFailure(item['content']?.toString() ?? '')).length;
          if (failedReads > 0) {
            messages.add({'role':'system','content':'RECUPERAÇÃO AUTOMÁTICA: $failedReads ferramenta(s) retornaram erro. Analise a mensagem exata, escolha uma correção concreta (argumentos, pré-condição, ferramenta alternativa ou nova leitura) e tente novamente quando for seguro. Não repita ações com efeito colateral cujo resultado seja incerto; inspecione o estado primeiro. Não declare a tarefa concluída enquanto o objetivo não estiver verificado.'});
          }
          await _saveCheckpoint(prompt, messages);
          continue;
        }

        final raw = calls[callIndex++];
        final call = Map<String,dynamic>.from(raw as Map);
        final function = Map<String,dynamic>.from(call['function'] as Map);
        final toolName = function['name']?.toString() ?? 'ferramenta';
        final rawArgs = function['arguments'];
        final signature = toolName + '|' + (rawArgs is String ? rawArgs.trim() : jsonEncode(rawArgs ?? const {}));
        var identicalRecentCalls = 0;
        for (final historyMessage in messages) {
          final historyCalls = (historyMessage['tool_calls'] as List?) ?? const [];
          for (final historyRaw in historyCalls) {
            try {
              final historyCall = Map<String,dynamic>.from(historyRaw as Map);
              final historyFunction = Map<String,dynamic>.from(historyCall['function'] as Map);
              final historyName = historyFunction['name']?.toString() ?? '';
              final historyArgs = historyFunction['arguments'];
              final historySignature = historyName + '|' + (historyArgs is String ? historyArgs.trim() : jsonEncode(historyArgs ?? const {}));
              if (historySignature == signature) identicalRecentCalls++;
            } catch (_) {}
          }
        }
        if (identicalRecentCalls >= 2) {
          final callId = call['id']?.toString() ?? '';
          messages.add({'role':'tool','tool_call_id':callId,'content':jsonEncode({'error':'LOOP_GUARD: esta chamada idêntica já foi executada duas vezes. Não execute novamente. Leia o estado atual, tente uma estratégia diferente ou encerre informando o bloqueio.'})});
          messages.add({'role':'system','content':'LOOP GUARD: a chamada $toolName com os mesmos argumentos foi bloqueada após duas execuções anteriores. Você DEVE mudar a estratégia e observar o estado real; não repita a ferramenta, nem narre que vai repetir. Se for Android, leia a tela atual e tente uma alternativa distinta apenas uma vez; se não houver alternativa viável, pare e informe o bloqueio específico.'});
          onProgress('Repetição idêntica bloqueada; exigindo estratégia alternativa');
          await _saveCheckpoint(prompt, messages);
          continue;
        }
        onProgress('Executando: '+toolName);
        dynamic parsedToolArgs;
        try { parsedToolArgs = rawArgs is String ? jsonDecode(rawArgs) : rawArgs; } catch (_) { parsedToolArgs = rawArgs?.toString(); }
        onToolActivity(toolName, 'running', jsonEncode({'arguments': parsedToolArgs}));
        final toolResult = await _runToolCall(
          raw,
          accessMode:accessMode,
          confirmDangerous:confirmDangerous,
          onProgress:onProgress,
          openAppFeature:openAppFeature,
        );
        if (_stopped) throw StateError('Execução interrompida pelo usuário');
        final toolResultText = toolResult['content']?.toString() ?? '';
        final toolFailed = _toolResultHasFailure(toolResultText);
        dynamic parsedToolResult;
        try { parsedToolResult = jsonDecode(toolResultText); } catch (_) { parsedToolResult = toolResultText; }
        onToolActivity(toolName, toolFailed ? 'failed' : 'done',
          jsonEncode({'arguments': parsedToolArgs, 'result': parsedToolResult, 'rawResult': toolResultText}));
        messages.add(toolResult);
        if (_toolResultHasFailure(toolResult['content']?.toString() ?? '')) {
          messages.add({'role':'system','content':'RECUPERAÇÃO AUTOMÁTICA: a ferramenta $toolName falhou. Leia o erro exato, identifique e corrija a causa (argumentos, pré-condição, permissão ou ferramenta alternativa) e continue a tarefa. Não repita cegamente uma ação com efeito colateral se o resultado for incerto; primeiro inspecione o estado. Não declare sucesso sem verificar o resultado real.'});
          onProgress('Falha em $toolName · diagnosticando e tentando corrigir');
        }
        await _saveCheckpoint(prompt, messages);
      }
    }
  }
}