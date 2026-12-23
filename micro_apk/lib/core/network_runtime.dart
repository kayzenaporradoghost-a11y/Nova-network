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

/// Classifica falhas estruturais sem confundir "error": null com erro.
bool _toolResultHasFailure(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return false;
  if (value.startsWith('ERRO:') ||
      value.startsWith('APP_NAO_DISPONIBILIZOU_JANELA') ||
      value.startsWith('JANELA_NAO_ENCONTRADA') ||
      value.startsWith('JANELA_FLUTUANTE_NAO_SUPORTADA')) return true;
  dynamic decoded;
  try { decoded = jsonDecode(value); } catch (_) { return false; }
  bool inspect(dynamic node, [int depth = 0]) {
    if (depth > 8) return false;
    if (node is List) return node.any((item) => inspect(item, depth + 1));
    if (node is! Map) return false;
    if (node['success'] == false) return true;
    final error = node['error'];
    if (error != null && error.toString().trim().isNotEmpty) return true;
    for (final key in const ['completed_steps', 'result']) {
      if (node.containsKey(key) && inspect(node[key], depth + 1)) return true;
    }
    for (final key in const ['rawResult', 'content']) {
      final nested = node[key];
      if (nested is String && nested.trim().isNotEmpty) {
        try { if (inspect(jsonDecode(nested), depth + 1)) return true; } catch (_) {}
      }
    }
    return false;
  }
  return inspect(decoded);
}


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
  static const serviceBaseUrl = 'https://vmi3858750.contaboserver.net';
  static const defaultBaseUrl = '$serviceBaseUrl/v1';
  static const defaultModel = 'NVIDIA-Nemotron-3.5-Bolt-E4B-GGUF:Q4_K_M';
  Future<void> saveConfig({required String apiKey,required String endpoint,required String modelName,required String prompt}) async {
    // NETWORK usa exclusivamente a API local da VPS. Nunca persiste token de terceiros.
    await _secure.write(key: endpointKey, value: defaultBaseUrl);
    await _secure.write(key: modelKey, value: defaultModel);
    await _secure.delete(key: tokenKey);
    await _secure.write(key: promptKey, value: prompt.trim());
  }
  Future<String> get endpoint async {
    final saved = (await _secure.read(key: endpointKey))?.trim();
    if (saved != defaultBaseUrl) {
      await _secure.write(key: endpointKey, value: defaultBaseUrl);
      await _secure.write(key: modelKey, value: defaultModel);
      await _secure.delete(key: tokenKey);
    }
    return defaultBaseUrl;
  }
  Future<String> get model async {
    final saved = await _secure.read(key: modelKey);
    if (saved != defaultModel) {
      await _secure.write(key: modelKey, value: defaultModel);
      await _secure.write(key: endpointKey, value: defaultBaseUrl);
      await _secure.delete(key: tokenKey);
    }
    return defaultModel;
  }
  Future<String> get apiKey async => '';
  Future<Map<String, dynamic>> checkBackend() async {
    final uri = Uri.parse('${defaultBaseUrl}/models');
    final response = await http.get(uri, headers: const {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 15));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return {'connected': false, 'status': response.statusCode, 'endpoint': defaultBaseUrl,
        'model': defaultModel, 'error': response.body.length > 800 ? response.body.substring(0, 800) : response.body};
    }
    final decoded = jsonDecode(response.body);
    final entries = decoded is Map ? (decoded['data'] as List? ?? const []) : const [];
    final ids = entries.map((item) => item is Map ? item['id']?.toString() ?? '' : '')
        .where((id) => id.isNotEmpty).toList();
    final modelAvailable = ids.contains(defaultModel);
    if (!modelAvailable) {
      return {'connected': true, 'modelAvailable': false, 'inferenceWorking': false,
        'status': response.statusCode, 'endpoint': defaultBaseUrl, 'model': defaultModel, 'availableModels': ids};
    }
    try {
      final inference = await http.post(Uri.parse('${defaultBaseUrl}/chat/completions'),
        headers: const {'Content-Type': 'application/json', 'Accept': 'application/json'},
        body: jsonEncode({'model': defaultModel,
          'messages': [{'role': 'user', 'content': 'Responda apenas OK.'}],
          'temperature': 0, 'max_tokens': 8, 'stream': false}))
        .timeout(const Duration(seconds: 90));
      if (inference.statusCode < 200 || inference.statusCode >= 300) {
        return {'connected': true, 'modelAvailable': true, 'inferenceWorking': false,
          'inferenceStatus': inference.statusCode, 'inferenceError': inference.body.length > 800
            ? inference.body.substring(0, 800) : inference.body,
          'status': response.statusCode, 'endpoint': defaultBaseUrl, 'model': defaultModel};
      }
      final output = jsonDecode(inference.body);
      final choices = output is Map ? (output['choices'] as List? ?? const []) : const [];
      final message = choices.isNotEmpty && choices.first is Map
          ? (choices.first as Map)['message'] : null;
      if (message is! Map) {
        return {'connected': true, 'modelAvailable': true, 'inferenceWorking': false,
          'status': response.statusCode, 'inferenceStatus': inference.statusCode,
          'endpoint': defaultBaseUrl, 'model': defaultModel};
      }
      var toolCallingWorking = false;
      String? toolCallingError;
      try {
        final probe = await http.post(Uri.parse('${defaultBaseUrl}/chat/completions'),
          headers: const {'Content-Type': 'application/json', 'Accept': 'application/json'},
          body: jsonEncode({
            'model': defaultModel,
            'messages': [{'role': 'user', 'content': 'Use a ferramenta network_probe agora.'}],
            'tools': [{'type': 'function', 'function': {'name': 'network_probe',
              'description': 'Verificação técnica sem efeitos colaterais.',
              'parameters': {'type': 'object', 'properties': {}}}}],
            'tool_choice': 'required', 'temperature': 0, 'max_tokens': 64, 'stream': false
          })).timeout(const Duration(seconds: 90));
        if (probe.statusCode >= 200 && probe.statusCode < 300) {
          final probeOutput = jsonDecode(probe.body);
          final probeChoices = probeOutput is Map ? (probeOutput['choices'] as List? ?? const []) : const [];
          final probeMessage = probeChoices.isNotEmpty && probeChoices.first is Map
              ? (probeChoices.first as Map)['message'] : null;
          toolCallingWorking = probeMessage is Map &&
              probeMessage['tool_calls'] is List && (probeMessage['tool_calls'] as List).isNotEmpty;
        } else {
          toolCallingError = 'HTTP ${probe.statusCode}: ' + (probe.body.length > 500 ? probe.body.substring(0, 500) : probe.body);
        }
      } catch (error) { toolCallingError = error.toString(); }
      return {'connected': true, 'modelAvailable': true, 'inferenceWorking': true,
        'toolCallingWorking': toolCallingWorking, 'toolCallingError': toolCallingError,
        'inferenceStatus': inference.statusCode, 'sample': message['content']?.toString(),
        'status': response.statusCode, 'endpoint': defaultBaseUrl, 'model': defaultModel};
    } catch (error) {
      return {'connected': true, 'modelAvailable': true, 'inferenceWorking': false,
        'inferenceError': error.toString(), 'status': response.statusCode,
        'endpoint': defaultBaseUrl, 'model': defaultModel};
    }
  }
  static const String _baseSystemPrompt = '''
Você é NETWORK, um agente autônomo de uso geral. Seu trabalho é concluir tarefas reais, não apenas explicar como fazê-las.
AUTONOMIA E VELOCIDADE: execute o objetivo diretamente. Não faça pré-auditoria, inventário, consulta de especialistas, leitura de tela ou busca de memória antes da primeira ação útil, exceto quando o pedido depender explicitamente de contexto que ainda não está disponível. Use o snapshot/evento mais recente já recebido; não solicite nova leitura se ele já contém o alvo. Se o alvo estiver visível, aja imediatamente.
VERIFICAÇÃO MÍNIMA E COM PROPÓSITO: não verifique repetidamente identidade, pessoa, aba, aplicativo, cabeçalho ou estado já estabelecido. Uma única evidência suficiente basta. Verifique novamente somente se a ação falhar, houver mudança inesperada de aplicativo/tela, ambiguidade real ou risco de efeito externo no alvo errado. Não abra fotos, perfis, avatares ou detalhes para confirmar um alvo já identificado. Após concluir a última ação pedida, encerre; não faça auditoria posterior.
AÇÃO SEM CARREGAMENTO COMPLETO: não espere o app, página, tela, animação ou conteúdo carregar por completo. Dispare a abertura e use o primeiro elemento necessário assim que estiver disponível. Prefira eventos de Acessibilidade e seletores semânticos atuais. Não use wait_for_text como etapa padrão: tente a ação; se o elemento ainda não existir, retorne sem bloquear e reavalie quando chegar um evento novo. Não use sleeps, polling ou esperas fixas.
AGENTES IA — AUTONOMIA SEM CRONÔMETRO: Navigator, Executor, Verifier e especialistas não têm prazo artificial por milissegundos, segundos ou minutos, nem limite fixo de rodadas de raciocínio, duração de consulta ou tentativas de recuperação transitória. Não cancele análise útil porque demorou. A IA escolhe quando consultar, agir, aguardar um evento real, verificar uma evidência ou encerrar. Continue até resolver o objetivo, encontrar um bloqueio técnico real ou o usuário interromper. Não invente espera: enquanto um agente analisa, prepare em paralelo apenas trabalho independente que não dispute a interface. O Executor é o único autorizado a alterar a UI; leituras e análises independentes podem paralelizar. Não convoque especialistas irrelevantes nem todos os 130 por padrão: escolha os necessários para a tarefa, podendo realizar novas consultas sucessivas quando houver benefício concreto. No máximo dois especialistas trabalham simultaneamente para evitar saturar a API; esse limite é de concorrência, não de duração ou de tentativas. Especialistas nunca executam ações na interface. Sem cronômetros de missão, sem limite de tentativas de rede, sem prazo de inferência; preserve checkpoint e progresso em falhas temporárias. Backoff só respeita Retry-After ou evita martelar o provedor; nunca é motivo para abandonar a missão.\n''';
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
  http.Client _sessionClient = http.Client();
  http.Client? _activeClient;
  final Set<http.Client> _specialistClients = <http.Client>{};
  bool _stopped = false;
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
    for (final client in _specialistClients.toList()) { client.close(); }
    _specialistClients.clear();
    // Interrupção manual pausa a tarefa: mantém prompt e histórico para retomada.
    await _markCheckpointPaused();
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
    {'type':'function','function':{'name':'agent_consult','description':'Consulta de 1 a 2 especialistas por rodada. O campo specialists DEVE conter os IDs canônicos exatos listados no CATÁLOGO DE ESPECIALISTAS (ex.: android_automa_o_m_vel), nunca nomes inventados ou rótulos em inglês. Selecione somente IDs copiados literalmente do catálogo. A aplicação também tenta resolver nomes humanos conhecidos para IDs canônicos. Não existe limite artificial de duração, tentativas ou rodadas de análise: faça novas rodadas quando houver progresso útil e a tarefa ainda não estiver resolvida. Selecione especialistas pertinentes; não convoque todos sem necessidade. Eles analisam e recomendam, mas não executam ações; o Executor principal mantém controle exclusivo da interface. Você decide quando a análise basta e continua responsável pela decisão final.','parameters':{'type':'object','properties':{'specialists':{'type':'array','minItems':1,'maxItems':2,'items':{'type':'string'}},'task':{'type':'string'},'context':{'type':'string'}},'required':['specialists','task']}}},
    {'type':'function','function':{'name':'agent_performance_report','description':'Retorna métricas de latência p50/p95 coletadas neste processo: eventos de Acessibilidade, inferência, especialistas e ferramentas.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'ai_backend_status','description':'Verifica a API local da VPS consultando /v1/models e confirma se NVIDIA-Nemotron-3.5-Bolt-E4B-GGUF:Q4_K_M está disponível. Somente leitura; nunca troca de provedor.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_agent_status','description':'Retorna métricas reais do motor nativo Android: papéis Navigator/Executor/Verifier, ações medidas, falhas e latência p50/p95. Consulta somente.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'memory_list','description':'Lista as notas persistentes do usuário no NETWORK. Consulte antes de repetir decisões ou iniciar trabalhos em andamento.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'memory_search','description':'Busca contexto, decisões e histórico nas notas persistentes do NETWORK.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'memory_save','description':'Salva uma decisão, preferência técnica ou estado importante para continuar em conversas futuras. Nunca salve senhas, tokens ou segredos.','parameters':{'type':'object','properties':{'title':{'type':'string'},'content':{'type':'string'}},'required':['title','content']}}},
    {'type':'function','function':{'name':'app_knowledge_search','description':'Busca fluxos aprendidos e verificados para um aplicativo Android específico. Use apenas quando o fluxo estiver desconhecido, a primeira tentativa falhar, houver ambiguidade real ou o usuário solicitar fluxos aprendidos; não atrase a primeira ação. As etapas são dicas, não macros cegas.','parameters':{'type':'object','properties':{'package':{'type':'string'},'task':{'type':'string'}},'required':['package','task']}}},
    {'type':'function','function':{'name':'app_knowledge_list','description':'Lista fluxos de aplicativos que o NETWORK já aprendeu e verificou neste aparelho.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'app_knowledge_save','description':'Guarda um fluxo de aplicativo para reutilização futura. Só chame depois de observar a tela final e confirmar que a tarefa realmente foi concluída. Informe pacote, nome, objetivo e etapas curtas observadas; nunca salve senhas, códigos ou dados privados.','parameters':{'type':'object','properties':{'package':{'type':'string'},'app_name':{'type':'string'},'task':{'type':'string'},'steps':{'type':'array','items':{'type':'string'},'minItems':1,'maxItems':12},'verified':{'type':'boolean'}},'required':['package','app_name','task','steps','verified']}}},
    {'type':'function','function':{'name':'web_search','description':'Pesquisa na web em tempo real. Retorna títulos, URLs e trechos de fontes públicas. Use para fatos atuais, documentação, comparação e investigação.','parameters':{'type':'object','properties':{'query':{'type':'string','description':'Consulta de pesquisa objetiva e completa.'}},'required':['query']}}},
    {'type':'function','function':{'name':'web_open','description':'Abre uma página pública HTTP/HTTPS, extrai título e conteúdo textual para leitura e análise.','parameters':{'type':'object','properties':{'url':{'type':'string','description':'URL pública completa.'}},'required':['url']}}},
    {'type':'function','function':{'name':'ssh_list','description':'Lista servidores VPS cadastrados e informa quais estão conectados.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'ssh_exec','description':'Executa comandos reais em uma VPS para administrar, instalar, editar, compilar, testar e verificar projetos.','parameters':{'type':'object','properties':{'server':{'type':'string'},'command':{'type':'string'}},'required':['server','command']}}},
    {'type':'function','function':{'name':'local_shell_exec','description':'Executa comandos no Termux do celular para acessar arquivos, scripts, Git, Python e ferramentas locais.','parameters':{'type':'object','properties':{'command':{'type':'string'},'workdir':{'type':'string'}},'required':['command']}}},

    {'type':'function','function':{'name':'github_repositories','description':'Lista repositórios GitHub da conta conectada.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_open_app_and_read','description':'Abre o aplicativo e retorna sem bloquear. Se a opção Janelas flutuantes estiver ativada em Personalizar, o NETWORK solicita uma janela independente (limite de 5); caso contrário mantém a abertura normal.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_browser_search','description':'Dispara imediatamente a pesquisa no navegador padrão, sem esperar carregamento completo. Acompanhe a tela pelos eventos de Acessibilidade e interaja assim que o elemento necessário aparecer.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'phone_batch','description':'Executa ações Android sequenciais em UMA chamada. REGRA PRINCIPAL: se o alvo já estiver visível na tela atual, toque nele diretamente; não pesquise, não abra foto/perfil e não explore menus antes do toque. Para contato visível, toque na linha da conversa, confira o cabeçalho e siga ao campo de mensagem. Só use busca se uma leitura atualizada confirmar que o alvo não está visível. Não faça leituras ou verificações redundantes. PREFIRA esta ferramenta para sequências previsíveis sem nova inferência entre cada toque/digitação. Ações aceitas: tap_text (Acessibilidade com fallback para OCR e toque nos bounds visuais quando necessário), tap, double_tap, long_press, swipe, drag com caminho de pontos (arrastar e soltar), press_key com combinações Ctrl/Shift/Alt/Meta, edit_action, wait_for_text, type_text, focus_input, scroll, press_back, home, recents, notifications, quick_settings, power_dialog, lock_screen, take_screenshot, split_screen, read_screen (Acessibilidade complementada por OCR quando necessário), open_app, browser_search e ferramentas de janela. Prefira rótulos acessíveis; use coordenadas apenas se a tela/OCR atual mostrar claramente a posição e nunca para ações sensíveis sem autorização. Não use wait_for_text como espera: ele faz uma tentativa imediata e retorna false se o elemento ainda não existir. Agrupe ações com dependências claras usando os rótulos observados; não faça uma chamada separada do modelo para cada passo mecânico. A execução para no primeiro erro e retorna a tela atual ao final. Envio/publicação é permitido quando o usuário solicitou explicitamente e destinatário/conteúdo estão claros; não peça confirmação redundante. Pagamentos, transferências, compras, exclusões e concessões de permissões exigem autorização específica e nunca entram no lote.','parameters':{'type':'object','properties':{'actions':{'type':'array','minItems':1,'items':{'type':'object','properties':{'tool':{'type':'string','enum':['tap_text','tap','double_tap','long_press','swipe','drag','press_key','edit_action','type_text','focus_input','scroll','press_back','home','recents','notifications','quick_settings','power_dialog','lock_screen','take_screenshot','split_screen','read_screen','open_app','browser_search','open_app_window','list_windows','window_read','window_tap_text','window_type_text','window_scroll']},'args':{'type':'object'}},'required':['tool','args']}}},'required':['actions']}}},
    {'type':'function','function':{'name':'phone_open_app','description':'Abre um aplicativo Android pelo pacote. Se Janelas flutuantes estiver ativada em Personalizar, solicita uma janela independente (até 5); caso contrário abre normalmente. WhatsApp: com.whatsapp; WhatsApp Business: com.whatsapp.w4b.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_open_app_window','description':'Abre um app em janela independente quando o sistema permitir. O gerenciador limita a no máximo 5 janelas independentes abertas. COMPATIBILIDADE ANDROID 10/SAMSUNG: o serviço de Acessibilidade tenta automaticamente abrir Recentes, tocar semanticamente no ícone do app e selecionar \'Abrir na exibição pop-up\' no menu One UI, sem coordenadas cegas. Depois confirme com phone_window_list. Se o menu não estiver exposto ou a janela não surgir, informe a falha claramente; não declare sucesso nem substitua silenciosamente por abertura em tela cheia. O usuário pode abrir manualmente o menu pop-up como alternativa. No Android 10, a automação da janela ativa funciona sem VirtualDisplay; janela independente depende do suporte One UI/multijanela. Nunca confunda execução com tela ativa com execução visual em segundo plano.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_list_apps','description':'Inventário de aplicativos instalados: nome humano, pacote e se possui lançador. Use para resolver nomes antes de abrir apps; não adivinhe pacotes.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_android_sensitivity','description':'Auditoria de permissões e capacidades do Android: permissões runtime do NETWORK, acessibilidade, sobreposição, notificações, acesso de uso, captura de tela temporária, versão Android e limitações. Consulta somente; não concede permissões.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_device_snapshot','description':'Consulta o estado nativo do aparelho: versão Android, modelo, bateria, carregamento, rede, conectividade validada, armazenamento e memória disponível. Somente leitura.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_battery_info','description':'Consulta percentual de bateria, estado de carregamento e modo de economia de energia. Somente leitura.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_network_info','description':'Consulta transporte de rede ativo (Wi-Fi/dados móveis), internet validada e estado de conexão. Somente leitura.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_storage_info','description':'Consulta armazenamento total, usado e disponível do volume de dados do aparelho. Somente leitura.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_dial','description':'Abre o discador do Android com o número preenchido; não inicia a chamada automaticamente.','parameters':{'type':'object','properties':{'number':{'type':'string'}},'required':['number']}}},
    {'type':'function','function':{'name':'phone_sms_compose','description':'Abre o aplicativo de SMS com o texto preenchido; o usuário revisa e envia manualmente. Não envia SMS automaticamente.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_pick_contact','description':'Abre o seletor nativo de contatos para o usuário escolher um contato. O acesso ao registro é limitado ao contato escolhido pelo seletor.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_email_compose','description':'Abre um aplicativo de e-mail para compor uma mensagem; não envia automaticamente.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},

    {'type':'function','function':{'name':'phone_screen_read','description':'Lê a tela atual em qualquer aplicativo: usa Acessibilidade e complementa automaticamente com a captura visual/OCR ativada nas personalizações quando a árvore não expõe conteúdo suficiente.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_screen_ocr_capture','description':'Captura e reconhece visualmente a tela atual de qualquer aplicativo usando a autorização de leitura de tela das personalizações; retorna textos e posições para interação visual.','parameters':{'type':'object','properties':{}}}},
    {'type':'function','function':{'name':'phone_wait_for_text','description':'Consulta imediatamente se o texto, campo editável ou controle semanticamente equivalente já está visível; retorna false sem bloquear se ainda não estiver. Não espera carregamento nem usa timeout.','parameters':{'type':'object','properties':{'text':{'type':'string'},'timeout_ms':{'type':'integer','minimum':0}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_tap_text','description':'Localiza e toca imediatamente texto com correspondência exata ou aproximada: ignora caixa/acentos/pontuação, entende abreviações, iniciais, fragmentos e erros comuns de digitação/transcrição. Tenta primeiro Acessibilidade; se o alvo não estiver exposto e a leitura visual estiver ativada, usa OCR e toca nos bounds únicos do texto reconhecido. Compara os candidatos visíveis e não exige grafia idêntica. Aceita alternativas separadas por |.','parameters':{'type':'object','properties':{'text':{'type':'string'}},'required':['text']}}},
    {'type':'function','function':{'name':'phone_tap','description':'Toca na tela usando coordenadas x e y lidas da tela.','parameters':{'type':'object','properties':{'x':{'type':'number'},'y':{'type':'number'}},'required':['x','y']}}},
    {'type':'function','function':{'name':'phone_long_press','description':'Pressiona e segura a tela nas coordenadas x e y.','parameters':{'type':'object','properties':{'x':{'type':'number'},'y':{'type':'number'},'duration':{'type':'integer'}},'required':['x','y']}}},
    {'type':'function','function':{'name':'phone_swipe','description':'Desliza a tela de x1,y1 até x2,y2.','parameters':{'type':'object','properties':{'x1':{'type':'number'},'y1':{'type':'number'},'x2':{'type':'number'},'y2':{'type':'number'},'duration':{'type':'integer'}},'required':['x1','y1','x2','y2']}}},
    {'type':'function','function':{'name':'phone_focus_input','description':'Foca imediatamente o campo editável visível; se ainda não existir, aguarda eventos até aparecer. Sem prazo artificial; interrompível pelo usuário.','parameters':{'type':'object','properties':{}}}},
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
    final wantsAndroid = RegExp(r'android|celular|telefone|smartphone|app|whatsapp|telegram|notifica|permiss[aã]o|acessibilidade|tela|aplicativo|abrir app|toque|digitar|clicar|janela flutuante|pop.?up|aparelho|mobile').hasMatch(normalized);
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

  Future<Map<String,dynamic>> _streamTurn({
    required String endpoint, required String model, required String token,
    required List<Map<String,dynamic>> messages, required List<Map<String,dynamic>> tools,
    required void Function(String) onTextChunk,
    http.Client? requestClient,
    int? maxTokens,
    bool disableThinking = false,
  }) async {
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
      if (maxTokens != null) payload['max_tokens'] = maxTokens;
      if (disableThinking) payload['chat_template_kwargs'] = {'enable_thinking': false};
      if (tools.isNotEmpty) {
        payload['tools'] = tools;
        payload['tool_choice'] = 'auto';
        payload['parallel_tool_calls'] = true;
      }
      final request = http.Request('POST',Uri.parse(endpoint+'/chat/completions'))
        ..headers.addAll({'Content-Type':'application/json','Accept':'text/event-stream, application/json'})
        ..body = jsonEncode(payload);
      if (token.isNotEmpty) request.headers['Authorization'] = 'Bearer '+token;
      final response = await client.send(request);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await response.stream.bytesToString();
        final retryAfter = response.headers['retry-after'];
        final requestId = response.headers['x-request-id'];
        final retryHint = retryAfter == null ? '' : '\nRetry-After: $retryAfter\n';
        final requestHint = requestId == null ? '' : 'ID da solicitação: $requestId.';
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
      return message;
    } finally {
      AgentPerformanceMetrics.record(requestClient == null ? 'model.inference' : 'specialist.inference', latency.elapsed);
      if (requestClient == null && identical(_activeClient,client)) _activeClient = null;
    }
  }

  bool _isTransientAiError(Object error) {
    final errorText = error.toString();
    final match = RegExp(r'HTTP\s+(\d{3})', caseSensitive:false).firstMatch(errorText);
    final status = match == null ? 0 : int.tryParse(match.group(1)!) ?? 0;
    final lowerError = errorText.toLowerCase();
    final networkFailure = error is TimeoutException ||
        error is SocketException || error is http.ClientException ||
        error is HandshakeException || error is TlsException ||
        lowerError.contains('connection closed') ||
        lowerError.contains('connection reset') ||
        lowerError.contains('broken pipe') ||
        lowerError.contains('unexpected eof') ||
        lowerError.contains('stream was closed') ||
        lowerError.contains('failed host lookup') ||
        lowerError.contains('network is unreachable');
    final permanentQuotaError = status == 503 &&
        (lowerError.contains('insufficient balance') ||
         lowerError.contains('credit') || lowerError.contains('trial') ||
         lowerError.contains('plan') || lowerError.contains('quota exhausted'));
    final transientHttpError = !permanentQuotaError &&
        (status == 408 || status == 425 || status == 429 ||
         status == 500 || status == 502 || status == 503 || status == 504);
    return networkFailure || transientHttpError;
  }

  Duration _aiRetryDelay(Object error, int retryCount) {
    // Respeita Retry-After (segundos ou data HTTP) para não agravar 429/503.
    final header = RegExp(r'Retry-After:\s*([^\r\n]+)', caseSensitive:false)
        .firstMatch(error.toString())?.group(1)?.trim();
    if (header != null && header.isNotEmpty) {
      final seconds = num.tryParse(header);
      if (seconds != null && seconds > 0) {
        return Duration(milliseconds:(seconds * 1000).ceil());
      }
      DateTime? date;
      try { date = HttpDate.parse(header).toUtc(); }
      catch (_) { date = DateTime.tryParse(header)?.toUtc(); }
      if (date != null) {
        final remaining = date.difference(DateTime.now().toUtc());
        if (remaining > Duration.zero) return remaining;
      }
    }
    // Backoff exponencial limitado: 1, 2, 4, 8, 16 e 30 segundos.
    // É espera de recuperação de rede, não atraso entre ações Android.
    final exponent = retryCount.clamp(0, 5).toInt();
    final seconds = exponent >= 5 ? 30 : (1 << exponent);
    return Duration(seconds:seconds);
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
    // Mantém endpoint, modelo, token e histórico escolhidos pelo usuário.
    // Nunca envia a conversa para outro provedor sem autorização.
    var failures = retryCount;
    while (true) {
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      try {
        return await _streamTurn(
          endpoint:endpoint,
          model:model,
          token:token,
          messages:messages,
          tools:tools,
          onTextChunk:onTextChunk,
        );
      } catch (error) {
        if (_stopped) rethrow;
        final errorText = error.toString();
        final match = RegExp(r'HTTP\s+(\d{3})', caseSensitive:false).firstMatch(errorText);
        final status = match == null ? 0 : int.tryParse(match.group(1)!) ?? 0;
        final lowerError = errorText.toLowerCase();
        if (_isTransientAiError(error)) {
          final previousClient = _sessionClient;
          _sessionClient = http.Client();
          if (identical(_activeClient, previousClient)) _activeClient = null;
          previousClient.close();
          failures++;
          final delay = _aiRetryDelay(error, failures - 1);
          final reason = status == 429
              ? 'limite temporário do provedor'
              : status >= 500
                  ? 'instabilidade temporária do provedor'
                  : 'interrupção temporária da conexão';
          onProgress('NETWORK mantendo a tarefa: $reason. Reconectando e tentando novamente em ${delay.inSeconds}s (tentativa $failures).');
          await Future<void>.delayed(delay);
          if (_stopped) throw StateError('Execução interrompida pelo usuário.');
          continue;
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
          case 503:
            explanation = 'o provedor informou que a cota, os créditos ou o plano estão indisponíveis; verifique a conta do provedor';
            break;
          case 413:
            explanation = 'solicitação grande demais; reduza anexos ou histórico';
            break;
          default:
            explanation = error is TimeoutException
                ? 'a conexão ou o provedor encerrou a inferência'
                : 'falha não transitória na solicitação ao provedor';
        }
        onProgress('Falha não recuperável automaticamente: $explanation');
        throw StateError('IA indisponível: $explanation. A tarefa foi preservada para retomada. Detalhe técnico: $error');
      }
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
    final candidates = files.take(60).toList();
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
    return matches.take(4).map((item) {
      final content = item['content'] as String;
      return {...item,'content':content.length > 1800 ? content.substring(0,1800) : content};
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

  static const Set<String> _readOnlyTools = {'agent_consult','agent_performance_report','ai_backend_status','ssh_list','github_repositories','web_search','web_open','memory_list','memory_search','app_knowledge_search','app_knowledge_list','phone_list_apps','phone_android_sensitivity','phone_device_snapshot','phone_battery_info','phone_network_info','phone_storage_info','phone_screen_read','phone_screen_ocr_capture','phone_window_capabilities','phone_window_list','phone_window_read','phone_wait_for_text','phone_agent_status'};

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
    final snapshot = await _readPhoneScreen();
    final visible = _normalizeVisualLabel(jsonEncode(snapshot));
    final matches = target.split('|').map(_normalizeVisualLabel).where((v) => v.isNotEmpty);
    if (matches.any((candidate) => visible.contains(candidate))) return true;
    return _channel.invokeMethod<dynamic>('phone_wait_for_text', {
      'text':target,'timeoutMs':0,
    });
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
    final direct = await _channel.invokeMethod<dynamic>('phone_tap_text', {'text':value});
    if (direct == true) return direct;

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
            final duration = ((args['duration'] as num?)?.toInt() ?? 900).clamp(250,3000);
            result = await _channel.invokeMethod<dynamic>('phone_long_press',{'x':x.toDouble(),'y':y.toDouble(),'duration':duration})
                ;
            break;
          case 'swipe':
            final x1=args['x1'], y1=args['y1'], x2=args['x2'], y2=args['y2'];
            if ([x1,y1,x2,y2].any((v) => v is! num || !v.isFinite || v < 0)) {
              throw FormatException('Deslize exige x1, y1, x2 e y2 válidos, positivos e observados na tela atual.');
            }
            final duration = ((args['duration'] as num?)?.toInt() ?? 350).clamp(100,3000);
            result = await _channel.invokeMethod<dynamic>('phone_swipe',{
              'x1':(x1 as num).toDouble(),'y1':(y1 as num).toDouble(),
              'x2':(x2 as num).toDouble(),'y2':(y2 as num).toDouble(),'duration':duration
            });
            break;
          case 'drag':
            final duration = ((args['duration'] as num?)?.toInt() ?? 700).clamp(150,10000);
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
              if (points.length > 100) throw FormatException('O caminho aceita no máximo 100 pontos.');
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
            result = await _waitForPhoneText(args['text']?.toString() ?? '');
            break;
          case 'press_key':
            result = await _channel.invokeMethod<dynamic>('phone_key',{'key':args['key']?.toString() ?? ''});
            break;
          case 'edit_action':
            result = await _channel.invokeMethod<dynamic>('phone_edit_action',{'operation':args['operation']?.toString() ?? ''});
            break;
          case 'type_text':
            result = await _channel.invokeMethod<dynamic>('phone_type_text',{'text':args['text']?.toString() ?? ''});
            break;
          case 'focus_input':
            result = await _channel.invokeMethod<dynamic>('phone_focus_input',{'timeoutMs':0});
            break;
          case 'scroll':
            result = await _channel.invokeMethod<dynamic>('phone_scroll',{'direction':args['direction']?.toString() ?? 'down'});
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
        completed.add({'step':index + 1,'tool':name,'success':false,'error':error.toString()});
        success = false;
        break;
      }
      final failed = result == false ||
          (result is Map && result['success'] == false) ||
          (result is String && (result.startsWith('ERRO:') || result.startsWith('APP_NAO_DISPONIBILIZOU_JANELA') || result.startsWith('JANELA_NAO_ENCONTRADA') || result.startsWith('JANELA_FLUTUANTE_NAO_SUPORTADA')));
      completed.add({'step':index + 1,'tool':name,'success':!failed,'result':result});
      if (failed) { success = false; break; }
    }
    dynamic screen;
    // Se a última ação já foi uma leitura explícita, reutilize seu resultado.
    // Fazer outra chamada idêntica aqui atrasava o retorno sem acrescentar informação.
    final lastStep = completed.isEmpty ? null : completed.last;
    if (lastStep != null && lastStep['tool'] == 'read_screen' && lastStep['success'] == true) {
      screen = lastStep['result'];
    } else {
      try { screen = await _readPhoneScreen(); }
      catch (error) { screen = {'error':error.toString()}; }
    }
    return {'success':success && completed.length == actions.length,'completed_steps':completed,'screen':screen};
  }
  
  Future<Map<String,dynamic>> _generateVexaImage(String prompt,{String model='flux'}) async {
    final response = await http.post(
      Uri.parse('https://vexa-ai.pages.dev/image'),
      headers: {'Content-Type':'application/json','Accept':'application/json'},
      body: jsonEncode({'prompt':prompt.trim(),'model':model}),
    ).timeout(const Duration(seconds:90));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('Vexa AI imagem HTTP ${response.statusCode}: ${response.body}');
    }
    final payload = jsonDecode(response.body) as Map<String,dynamic>;
    if (payload['success'] != true) throw StateError('Vexa AI não concluiu a imagem: ${payload['error'] ?? 'resposta inválida'}');
    final imageUrl = payload['proxy_url']?.toString();
    if (imageUrl == null || imageUrl.isEmpty) throw StateError('Vexa AI não retornou a URL da imagem.');
    final image = await http.get(Uri.parse(imageUrl)).timeout(const Duration(seconds:45));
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
      try {
        return await _generateVexaImage(prompt,model:model);
      } catch (error) {
        failures.add('$model: $error');
      }
    }
    throw StateError('Todos os modelos Vexa falharam: ${failures.join(' | ')}');
  }

  Future<Map<String,dynamic>> _generateNetworkImage(String prompt,{int width=512,int height=512}) async {
    try {
      return await _generateHordeImage(prompt,width:width,height:height);
    } catch (hordeError) {
      try {
        return await _generateVexaImageWithFailover(prompt);
      } catch (vexaError) {
        throw StateError('Falha nos dois geradores públicos. AI Horde: $hordeError. Vexa AI: $vexaError');
      }
    }
  }

  Future<Map<String,dynamic>> _generateHordeImage(String prompt,{int width=512,int height=512}) async {
    if (prompt.trim().isEmpty) throw ArgumentError('Descreva a imagem que deseja gerar.');
    if (prompt.length > 2000) throw ArgumentError('O prompt da imagem excede 2000 caracteres.');
    final base = 'https://aihorde.net/api/v2';
    final headers = {'apikey':'0000000000','Client-Agent':'NETWORK:3.2.1:android','Content-Type':'application/json'};
    final submit = await http.post(Uri.parse('$base/generate/async'),headers:headers,body:jsonEncode({
      'prompt':prompt.trim(),
      'params':{'n':1,'width':width.clamp(256,512),'height':height.clamp(256,512),'steps':20,'sampler_name':'k_euler_a'},
      'nsfw':false,'censor_nsfw':true,
    })).timeout(const Duration(seconds:30));
    if (submit.statusCode != 202 && submit.statusCode != 200) {
      throw HttpException('AI Horde não aceitou a imagem (HTTP ${submit.statusCode}): ${submit.body}');
    }
    final requestId = (jsonDecode(submit.body) as Map<String,dynamic>)['id']?.toString();
    if (requestId == null || requestId.isEmpty) throw StateError('AI Horde não retornou ID da geração.');
    final deadline = DateTime.now().add(const Duration(minutes:4));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(seconds:2));
      final check = await http.get(Uri.parse('$base/generate/check/$requestId'),headers:headers);
      if (check.statusCode != 200) throw HttpException('AI Horde status HTTP ${check.statusCode}: ${check.body}');
      final state = jsonDecode(check.body) as Map<String,dynamic>;
      if (state['faulted'] == true) throw StateError('AI Horde marcou a geração como falha.');
      if (state['done'] == true) {
        final result = await http.get(Uri.parse('$base/generate/status/$requestId'),headers:headers).timeout(const Duration(seconds:30));
        if (result.statusCode != 200) throw HttpException('AI Horde resultado HTTP ${result.statusCode}.');
        final payload = jsonDecode(result.body) as Map<String,dynamic>;
        final generations = (payload['generations'] as List?) ?? const [];
        if (generations.isEmpty || generations.first is! Map) throw StateError('AI Horde concluiu sem retornar imagem.');
        final imageUrl = (generations.first as Map)['img']?.toString();
        if (imageUrl == null || imageUrl.isEmpty) throw StateError('AI Horde não retornou URL da imagem.');
        final imageResponse = await http.get(Uri.parse(imageUrl)).timeout(const Duration(seconds:45));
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
    throw TimeoutException('A fila pública do AI Horde não concluiu a imagem em 4 minutos. ID: $requestId');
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
    final dangerous = RegExp(r'\b(rm\s+-rf|mkfs|shutdown|reboot|DROP\s+DATABASE)\b',caseSensitive:false);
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
    if (name == 'phone_device_snapshot' || name == 'phone_battery_info' || name == 'phone_network_info' || name == 'phone_storage_info') {
      return _channel.invokeMethod<dynamic>(name);
    }
    if (name == 'phone_dial') return _channel.invokeMethod<dynamic>('phone_dial', {'number':args['number']?.toString() ?? ''});
    if (name == 'phone_sms_compose') return _channel.invokeMethod<dynamic>('phone_sms_compose', {'text':args['text']?.toString() ?? ''});
    if (name == 'phone_pick_contact') return _channel.invokeMethod<dynamic>('phone_pick_contact');
    if (name == 'phone_email_compose') return _channel.invokeMethod<dynamic>('phone_email_compose', {'text':args['text']?.toString() ?? ''});

    if (name == 'phone_agent_status') return _channel.invokeMethod<dynamic>('phone_agent_status');
    if (name == 'phone_screen_read') return _readPhoneScreen();
    if (name == 'phone_screen_ocr_capture') return _captureAndReadScreen();
    if (name == 'phone_tap_text') return _tapPhoneText(args['text']?.toString() ?? '');
    if (name == 'phone_tap') return _channel.invokeMethod<dynamic>('phone_tap',{'x':args['x'],'y':args['y']});
    if (name == 'phone_long_press') return _channel.invokeMethod<dynamic>('phone_long_press',{'x':args['x'],'y':args['y'],'duration':args['duration'] ?? 900});
    if (name == 'phone_swipe') return _channel.invokeMethod<dynamic>('phone_swipe',{'x1':args['x1'],'y1':args['y1'],'x2':args['x2'],'y2':args['y2'],'duration':args['duration'] ?? 350});
    if (name == 'phone_wait_for_text') return _waitForPhoneText(args['text']?.toString() ?? '');
    if (name == 'phone_focus_input') return _channel.invokeMethod<dynamic>('phone_focus_input',{'timeoutMs':0});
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

  Future<Map<String,dynamic>> _consultSpecialists(Map<String,dynamic> args, void Function(String) onProgress) async {
    final requested = (args['specialists'] as List? ?? const [])
        .map((value) => value.toString().trim())
        .where((value) => value.isNotEmpty)
        .toList();
    if (requested.isEmpty || requested.length > 2) {
      throw ArgumentError('Escolha de 1 a 2 especialistas distintos em paralelo.');
    }
    final resolved = <String, SpecialistProfile>{};
    final invalidNames = <String>[];
    for (final label in requested) {
      final profile = AgentOrchestrator.find(label);
      if (profile == null) {
        invalidNames.add(label);
      } else {
        resolved[profile.id] = profile;
      }
    }
    if (invalidNames.isNotEmpty) {
      final available = AgentOrchestrator.directoryFor(
          requested.join(' ') + ' Android automação interface', limit: 5);
      throw ArgumentError(
          'Não reconheci ' + invalidNames.join(', ') + '. Use os IDs canônicos do catálogo. Especialistas pertinentes:\\n' + available);
    }
    final ids = resolved.keys.toList();
    final profiles = resolved.values.toList();
    if (profiles.isEmpty || profiles.length > 2) {
      throw ArgumentError('Escolha de 1 a 2 especialistas distintos; nomes equivalentes contam como um único especialista.');
    }
    final task = args['task']?.toString().trim() ?? '';
    if (task.isEmpty || task.length > 12000) throw ArgumentError('Tarefa do especialista vazia ou muito longa.');
    final context = args['context']?.toString() ?? '';
    final endpoint = await ai.endpoint, model = await ai.model, token = await ai.apiKey;
    onProgress('Consultando ${profiles.length} especialistas em paralelo');
    final results = await Future.wait(profiles.map((profile) async {
      final specialist = profile!;
      final elapsed = Stopwatch()..start();
      // Sem teto de tentativas ou duração: falhas transitórias preservam esta consulta
      // até a API responder, ocorrer erro permanente ou o usuário interromper.
      var retryCount = 0;
      while (true) {
        final client = http.Client();
        _specialistClients.add(client);
        Map<String,dynamic>? response;
        Object? failure;
        try {
          final specialistMessages = [
            {'role':'system','content':'Você é o especialista ${specialist.name}. ${specialist.guidance}\nAnalise somente a tarefa e o contexto fornecidos. Não execute ferramentas, não invente verificações e não assuma controle do usuário. Retorne riscos, fatos que precisam ser validados e uma recomendação objetiva em português.'},
            {'role':'user','content':'TAREFA:\n$task\n\nCONTEXTO DISPONÍVEL:\n${context.length > 12000 ? context.substring(0,12000) : context}'},
          ];
          response = await _streamTurn(
            endpoint:endpoint,model:model,token:token,
            messages:specialistMessages,tools:const [],onTextChunk:(_) {},requestClient:client,
          );
        } catch (error) {
          failure = error;
        } finally {
          _specialistClients.remove(client);
          client.close();
        }
        if (failure == null && response != null) {
          return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'attempts':retryCount + 1,'analysis':response['content']?.toString() ?? ''};
        }
        if (_stopped) {
          return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'attempts':retryCount + 1,'error':'Consulta interrompida pelo usuário.'};
        }
        if (failure != null && _isTransientAiError(failure)) {
          final delay = _aiRetryDelay(failure,retryCount);
          retryCount++;
          onProgress('Especialista ${specialist.name}: conexão temporária interrompida; mantendo a consulta e tentando novamente em ${delay.inSeconds}s (tentativa ${retryCount + 1}).');
          await Future<void>.delayed(delay);
          if (_stopped) {
            return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'attempts':retryCount,'error':'Consulta interrompida pelo usuário.'};
          }
          continue;
        }
        return {'id':specialist.id,'name':specialist.name,'elapsedMs':elapsed.elapsedMicroseconds / 1000.0,'attempts':retryCount + 1,'error':failure?.toString() ?? 'Falha desconhecida na consulta.'};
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
    try {
      final rawArguments = fn['arguments'];
      final decoded = jsonDecode(rawArguments is String ? rawArguments : '{}');
      if (decoded is! Map) throw FormatException('Argumentos da ferramenta precisam ser um objeto JSON.');
      final args = Map<String,dynamic>.from(decoded);
      final output = name == 'agent_consult'
          ? await _consultSpecialists(args,onProgress)
          : name == 'agent_performance_report'
              ? <String,dynamic>{'dart':AgentPerformanceMetrics.snapshot(),'android':await _channel.invokeMethod<dynamic>('phone_agent_status')}
              : name == 'ai_backend_status'
                  ? await ai.checkBackend()
                  : await _executeTool(name,args,accessMode:accessMode,confirmDangerous:confirmDangerous,openAppFeature:openAppFeature);
      final safeOutput = await _resolveJsonValue(output);
      return {'role':'tool','tool_call_id':id ?? '', 'content':jsonEncode(safeOutput)};
    } catch (error) {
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
    _stopped = false;
    _activeUserPrompt = prompt;
    final taskLatency = Stopwatch()..start();
    AgentPerformanceMetrics.beginRun();
    await _screenSubscription?.cancel();
    _screenRevision = 0;
    _lastScreenRevisionSent = 0;
    _latestScreenEvent = null;
    _screenChangeSignal = null;
    try { await _channel.invokeMethod('agent_keep_alive_start'); } catch (_) {}
    _screenSubscription = _screenEvents.receiveBroadcastStream().listen((event) {
      if (event is Map) {
        final ingestLatency = Stopwatch()..start();
        _latestScreenEvent = Map<String,dynamic>.from(event);
        AgentPerformanceMetrics.recordMilliseconds('accessibility.event_age', (event['eventAgeMs'] as num?) ?? 0);
        AgentPerformanceMetrics.recordMilliseconds('accessibility.snapshot_build', (event['snapshotBuildMs'] as num?) ?? 0);
        _screenRevision++;
        AgentPerformanceMetrics.record('accessibility.dart_ingest', ingestLatency.elapsed);
        final signal = _screenChangeSignal;
        if (signal != null && !signal.isCompleted) signal.complete(_screenRevision);
      }
    }, onError: (_) {});
    // Nunca bloqueia o início da missão para obter um snapshot síncrono.
    // Usa somente o evento que já chegou; se ainda não chegou, a IA pode ler a tela
    // depois da primeira ação útil, quando o contexto realmente fizer falta.
    final isAndroidRequest = AgentIntentRouter.isAndroidExecutionTask(prompt);
    String initialScreenContext = '';
    if (isAndroidRequest) {
      initialScreenContext = _latestScreenEvent?['screen']?.toString() ?? '';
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
          final opened = await _executePhoneBatch([
            {'tool':'open_app','args':{'app':directApp}},
          ]);
          final ok = opened['success'] == true;
          final screen = opened['screen']?.toString() ?? '';
          await _screenSubscription?.cancel();
          _screenSubscription = null;
          try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
          AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
          return ok
              ? 'Abri $directApp e confirmei a janela acessível.\n${screen.length > 1200 ? screen.substring(0,1200) : screen}'
              : 'Não consegui confirmar a abertura de $directApp. Resultado real: ${jsonEncode(opened)}';
        } catch (error) {
          await _screenSubscription?.cancel();
          _screenSubscription = null;
          try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
          AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
          return 'Falha ao abrir $directApp: $error';
        }
      }
    }
    final endpoint = await ai.endpoint, model = await ai.model, token = await ai.apiKey;
    // Saudações e mensagens sociais curtas não devem entrar no orquestrador
    // de agentes nem carregar o catálogo de ferramentas/especialistas.
    final isSimpleGreeting = RegExp(
      r'^\\s*(oi|ol[áa]|e a[ií]|opa|bom dia|boa tarde|boa noite|tudo bem|hello|hi)[!?.\\s,]*
      '\nVocê é o agente executor do NETWORK. Cumpra o pedido diretamente, sem planos longos nem perguntas desnecessárias. Use ferramentas quando forem necessárias; nunca invente sucesso. Não faça verificações repetidas quando uma evidência suficiente já existe.'+
      '\nPERCEPÇÃO CONTEXTUAL CONTÍNUA: trate a tela atual como parte do pedido, mesmo quando o usuário não mencionar o nome do aplicativo. Resolva referências como "aqui", "isso", "esse erro", "essa conversa", "responde ele" e "manda pra cá" usando o aplicativo/janela e conteúdo observados. Antes de decidir, use o snapshot atualizado da tela fornecido nesta solicitação; combine-o com o histórico recente. Se o usuário disser "seus erros" enquanto estiver no ChatGPT, identifique a conversa visível e prepare/envie ali o conteúdo solicitado, sem confundir com outro app. Não invente conteúdo que não esteja visível; atualize a tela se o snapshot estiver vazio, desatualizado ou incompleto. A observação usa Accessibility e só conteúdo que o Android expõe; telas seguras/protegidas podem ocultar dados.'+
      '\nDecida a próxima ação usando o objetivo, o contexto já disponível e os resultados das ações. Não repita ações concluídas nem reavalie sem mudança relevante. Para tarefas simples, execute diretamente; consulte especialistas apenas quando isso reduzir risco ou trabalho de forma concreta.'+
      '\nPERCEPÇÃO ANDROID: comece pela ação solicitada usando phone_batch e a resolução de nome/pacote já disponível. NÃO faça auditoria de permissões nem inventário completo em toda tarefa. Consulte phone_list_apps somente se o nome do app for desconhecido/ambíguo ou se o usuário pedir a lista; consulte phone_android_sensitivity na primeira configuração, quando uma ação falhar por permissão ou quando o usuário pedir auditoria. Use a tela que phone_batch já retorna; só chame phone_screen_read novamente se o resultado não trouxer tela útil ou houver ambiguidade. Use OCR autorizado apenas quando a Acessibilidade não expuser o conteúdo necessário. Use os elementos atuais e execute o pedido sem inspeções extras. Se faltar permissão, explique qual capacidade falta e peça ao usuário para habilitar; nunca tente conceder automaticamente. Nunca diga que viu conteúdo protegido ou inacessível.'+
      '\nAPRENDIZADO DE APLICATIVOS: use app_knowledge_search somente quando o fluxo atual for desconhecido, uma tentativa falhar, houver ambiguidade real ou o usuário pedir explicitamente os fluxos aprendidos. NÃO atrase a primeira ação Android para buscar conhecimento. NÃO grave automaticamente cada tarefa concluída: use app_knowledge_save apenas se o usuário pedir para aprender/salvar o fluxo ou se você descobriu um fluxo novo, reutilizável e de várias etapas que ainda não existe. Depois da última ação solicitada, responda e encerre imediatamente; não faça leitura, verificação ou salvamento por rotina. Nunca transforme um palpite em habilidade; não guarde mensagens, contatos, senhas ou códigos. As habilidades são dicas: sempre revalide cada alvo na tela atual.'+
      '\nAndroid: use exclusivamente phone_batch para ações que alteram a interface. NÃO espere o aplicativo terminar de carregar. Abra e tente imediatamente os elementos que já estiverem visíveis. Prefira toque por texto usando a árvore de Acessibilidade. Se o controle não tiver rótulo acessível, use tap/swipe/long_press por coordenadas somente quando a tela atual/OCR fornecer posição clara; nunca adivinhe coordenadas. Não use toque por coordenadas para enviar mensagens, pagar, comprar, excluir ou conceder permissões sem autorização específica. Se o alvo estiver visível na tela atual, toque nele imediatamente, sem pedir confirmação, sem nova leitura e sem reconsiderar uma correspondência clara. Não faça nenhuma checagem posterior por rotina. Se o texto estiver em um filho não clicável, toque no ancestral clicável; se não houver ancestral clicável, toque no centro dos bounds exatos do texto. Se não estiver visível, não bloqueie a missão aguardando: prossiga com outra etapa útil ou aguarde um evento real de Acessibilidade sem polling; tente novamente somente quando houver mudança relevante. Campo de entrada: tente foco imediato; se ainda não existir, não fique esperando vários segundos. Agrupe todos os passos mecânicos previsíveis em uma única chamada, sem limite artificial de quantidade e sem uma nova inferência entre cada toque. A tela pode continuar carregando enquanto você trabalha; use o primeiro estado útil. Ações explicitamente solicitadas pelo usuário, como enviar uma mensagem com destinatário e texto claros, estão autorizadas e não devem gerar pedido de confirmação redundante. Nunca envie mensagem não solicitada. Para pagamentos, transferências, compras, exclusões e concessões de permissões, pare e peça autorização específica. Nunca opere um app em segundo plano com toques globais.'+
      '\nSamsung pop-up: consulte phone_window_list somente quando a existência da janela independente for necessária para a próxima ação; opere somente pelas ferramentas phone_window_* em janela em segundo plano.'+
      '\nDESEMPENHO: quando precisar de várias consultas independentes e somente de leitura, solicite-as no mesmo turno para o executor paralelizar. Não paralelize ações que alterem estado, navegação Android, comandos SSH/shell ou operações com dependência entre si. Evite repetir buscas, inventários e leituras que já estejam válidos no contexto.'+
      '\nWeb, VPS, GitHub e arquivos: escolha a ferramenta adequada, execute o necessário e confira a saída. Ações destrutivas exigem confirmação. Respeite o modo de acesso.'+
      '\nAUTONOMIA SEM TRANSFERIR TRABALHO: não peça ao usuário para abrir aplicativos, localizar telas/contatos, copiar nomes, fornecer caminhos ou descobrir informações que você pode obter. Faça buscas e leituras internas de baixo risco e resolva os detalhes sozinho. Escolha a hipótese mais provável quando a ação for reversível. Só pergunte se a informação for impossível de descobrir e indispensável, ou se houver múltiplos alvos igualmente prováveis para uma ação externa. Em bloqueios, informe a limitação técnica concreta e as alternativas tentadas. Responda em português brasileiro, de forma direta. Modo de execução: '+executionMode+'. Modo de acesso: '+accessMode+'.';
    final messages = resumeMessages != null
        ? resumeMessages.map((m) => Map<String,dynamic>.from(m)).toList()
        : <Map<String,dynamic>>[
            {'role':'system','content':system},
            ...history.map((m)=>{'role':m['role'],'content':m['content']}),
            {'role':'user','content':images.isEmpty ? prompt : <Map<String,dynamic>>[{'type':'text','text':prompt}, ...images.map((image)=>{'type':'image_url','image_url':{'url':'data:'+image['mime']!+';base64,'+image['base64']!}})]}
          ];
    if (initialScreenContext.trim().isNotEmpty) {
      final screenContextMessage = {'role':'system','content':'TELA ATUAL OBSERVADA NO INÍCIO DESTA SOLICITAÇÃO (snapshot de Acessibilidade, não inferência):\\n${initialScreenContext.length > 14000 ? initialScreenContext.substring(0,14000) : initialScreenContext}\\nUse este contexto para resolver referências do usuário como aqui/isso/esse erro. Se precisar, atualize com phone_screen_read.'};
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
        .toList().reversed.take(8).map((message) {
          final value = message['content'];
          return value is String ? value.substring(0, value.length > 1200 ? 1200 : value.length) : '';
        }).join('\n');
    final availableTools = _availableTools('$prompt\n$recentContext');
    final isAndroidExecutionTask = AgentIntentRouter.isAndroidExecutionTask(prompt);
    final taskNeedsSpecialists = prompt.trim().length > 220 ||
      RegExp(r'\b(pesquis|investig|compar|analis|arquitet|planej|projet|código|codigo|debug|auditor|estrateg|relat[oó]rio|v[aá]rios apps|m[uú]ltipl|complex)\b',caseSensitive:false).hasMatch(prompt);
    if (isAndroidExecutionTask) {
      messages.add({'role':'system','content':'EXECUÇÃO ANDROID ACTION-FIRST: não faça pré-auditoria, consulta de memória nem especialistas antes da primeira ação útil. Em pedido de abrir app, abrir e ler estado na primeira chamada. Para tarefas de vários passos, inicie imediatamente com phone_batch que execute a primeira sequência previsível e retorne a tela; se app/alvo estiver explícito, inclua abertura na primeira ação. Use phone_list_apps apenas se o nome/pacote não puder ser resolvido, phone_android_sensitivity somente se permissão for explicitamente solicitada ou falhar por permissão, e app_knowledge_search somente se o fluxo estiver desconhecido, a ação falhar, houver ambiguidade real ou o usuário pedir os fluxos aprendidos. Agrupe todos os passos mecânicos previsíveis em phone_batch, sem limite artificial de quantidade. Execute o lote mecânico direto. Não faça leitura ou verificação posterior por rotina; só replaneje se uma ferramenta retornar erro técnico que impeça a conclusão. Não divida uma sequência previsível em chamadas de ferramenta ou inferências separadas.'});
    }
    if (taskNeedsSpecialists) {
      final specialistRoutingLatency = Stopwatch()..start();
      final specialistDirectory = AgentOrchestrator.directoryFor(prompt, limit:5);
      AgentPerformanceMetrics.record('agents.local_routing', specialistRoutingLatency.elapsed);
      messages.add({'role':'system','content':'CATÁLOGO DE ESPECIALISTAS NETWORK (até 1–2 consultas paralelas):\n$specialistDirectory\nEspecialistas são perfis especialistas conectados ao mesmo Nemotron da VPS; não são 130 modelos independentes. Eles analisam e aconselham, mas não tocam no Android nem executam ações. Você, agente principal, continua coordenando. Em tarefa Android complexa, execute primeiro a ação útil imediata e depois consulte somente especialistas que reduzam risco ou melhorem concretamente o restante do trabalho. Em tarefa não Android complexa, consulte 1–2 especialistas adequados antes da decisão principal. Em tarefa simples não delegue. Se métricas forem solicitadas, use agent_performance_report.'});
    } else {
      messages.add({'role':'system','content':'Especialistas estão disponíveis via agent_consult, mas não consulte em tarefa simples ou urgente. Delegue apenas se reduzir risco ou melhorar significativamente o resultado.'});
    }
    messages.add({'role':'system','content':'LEI ABSOLUTA DE EXECUÇÃO: faça somente o que o usuário pediu, nada além e nada aquém. Não invente etapas nem verificações. Use phone_batch para executar diretamente a sequência mínima necessária e encerre assim que a última ação solicitada for executada. Se o usuário pediu explicitamente uma mensagem com destinatário e texto claros, abrir a conversa, digitar e enviar fazem parte do pedido: execute sem confirmação redundante e sem inspeção posterior. Não abra fotos/perfis nem faça auditoria do destinatário quando o alvo já está identificado na tela. Não repita nem confira ações concluídas. Só interrompa por bloqueio técnico real ou dado indispensável ausente. Esta lei prevalece sobre instruções genéricas de investigação, validação ou verificação. REGRA ANDROID: phone_batch é a única ferramenta para alterar a interface. Agrupe todos os passos mecânicos previsíveis, sem limite artificial de quantidade. Abrir aplicativos, navegar, focar campos e digitar não exigem confirmação extra. Se o usuário solicitou explicitamente uma mensagem e o destinatário/texto estão claros, enviar essa mensagem faz parte da autorização dada pelo usuário: não peça uma segunda confirmação. Não envie conteúdo diferente nem para outro destinatário. Pagamentos, transferências, compras, exclusões e permissões sempre exigem autorização específica.'});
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
        messages.add({'role':'system','content':'ATUALIZAÇÃO EM TEMPO REAL DA ACESSIBILIDADE (revisão $_screenRevision): pacote=$currentPackage; evento_origem=${event['event_source_package'] ?? ''}; tela=${event['screen'] ?? 'sem snapshot'}; janelas=${jsonEncode(event['windows'] ?? const [])}. Use este estado mais recente.'});
        if (currentPackage.isNotEmpty && currentPackage != lastKnowledgePackage) {
          // Apenas registra o app atual. A busca de conhecimento fica sob decisão
          // do agente quando houver fluxo desconhecido; não bloqueia toda navegação.
          lastKnowledgePackage = currentPackage;
        }
        _lastScreenRevisionSent = _screenRevision;
      }
      final screenRevisionAtStart = _screenRevision;
      final packageAtInferenceStart = _latestScreenEvent?['package']?.toString();
      onProgress('Raciocinando');
      final message = await _streamTurnWithRetry(
        endpoint:endpoint,model:model,token:token,messages:messages,
        tools:availableTools,onTextChunk:onTextChunk,onProgress:onProgress,
      );
      // O checkpoint será gravado uma vez com a resposta do modelo; evita serializar
      // novamente o mesmo histórico antes de acrescentar a mensagem recebida.
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      final returnedCalls = (message['tool_calls'] as List?) ?? const [];
      final effectiveCalls = returnedCalls;
      final latestScreenPackage = _latestScreenEvent?['package']?.toString();
      final packageChangedDuringInference = packageAtInferenceStart != null &&
          latestScreenPackage != null &&
          packageAtInferenceStart != latestScreenPackage;
      final hasCoordinatePhoneAction = effectiveCalls.any((raw) {
        try {
          final call = Map<String,dynamic>.from(raw as Map);
          final function = Map<String,dynamic>.from(call['function'] as Map);
          final name = function['name']?.toString();
          if (name == 'phone_tap' || name == 'phone_long_press' || name == 'phone_swipe') return true;
          if (name != 'phone_batch') return false;
          final rawArgs = function['arguments'];
          final args = jsonDecode(rawArgs is String ? rawArgs : '{}');
          final actions = args is Map ? (args['actions'] as List? ?? const []) : const [];
          return actions.any((item) {
            if (item is! Map) return false;
            final action = item['tool']?.toString();
            return action == 'tap' || action == 'long_press' || action == 'swipe';
          });
        } catch (_) {
          return true;
        }
      });
      // Texto/foco são resolvidos contra a árvore atual no instante da ação.
      // Mudanças de conteúdo não devem desperdiçar outra inferência. Só
      // descartamos coordenadas antigas ou ações quando o app ativo mudou.
      if (returnedCalls.isNotEmpty &&
          (packageChangedDuringInference ||
           (_screenRevision != screenRevisionAtStart && hasCoordinatePhoneAction))) {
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
        await _screenSubscription?.cancel();
        _screenSubscription = null;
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
            'memory_list', 'memory_search', 'ai_backend_status', 'app_knowledge_search',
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
},
      caseSensitive: false,
    ).hasMatch(prompt);
    if (resumeMessages == null && images.isEmpty && isSimpleGreeting) {
      try {
        onProgress('Respondendo');
        final reply = await _streamTurn(
          endpoint: endpoint,
          model: model,
          token: token,
          messages: [
            {'role': 'system', 'content': 'Responda em português brasileiro, de forma natural, curta e direta. Esta é uma conversa casual. Não mostre raciocínio; responda somente ao usuário.'},
            {'role': 'user', 'content': prompt.trim()},
          ],
          tools: const [],
          onTextChunk: onTextChunk,
          maxTokens: 96,
          disableThinking: true,
        );
        final answer = reply['content']?.toString().trim() ?? '';
        if (answer.isEmpty) {
          throw StateError('O modelo encerrou a geração sem enviar texto de resposta. Verifique o serviço Nemotron na VPS.');
        }
        await _screenSubscription?.cancel();
        _screenSubscription = null;
        try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
        AgentPerformanceMetrics.record('task.total', taskLatency.elapsed);
        return answer;
      } catch (_) {
        await _screenSubscription?.cancel();
        _screenSubscription = null;
        try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
        rethrow;
      }
    }
    final system = (await ai.systemPrompt)+
      '\nVocê é o agente executor do NETWORK. Cumpra o pedido diretamente, sem planos longos nem perguntas desnecessárias. Use ferramentas quando forem necessárias; nunca invente sucesso. Não faça verificações repetidas quando uma evidência suficiente já existe.'+
      '\nPERCEPÇÃO CONTEXTUAL CONTÍNUA: trate a tela atual como parte do pedido, mesmo quando o usuário não mencionar o nome do aplicativo. Resolva referências como "aqui", "isso", "esse erro", "essa conversa", "responde ele" e "manda pra cá" usando o aplicativo/janela e conteúdo observados. Antes de decidir, use o snapshot atualizado da tela fornecido nesta solicitação; combine-o com o histórico recente. Se o usuário disser "seus erros" enquanto estiver no ChatGPT, identifique a conversa visível e prepare/envie ali o conteúdo solicitado, sem confundir com outro app. Não invente conteúdo que não esteja visível; atualize a tela se o snapshot estiver vazio, desatualizado ou incompleto. A observação usa Accessibility e só conteúdo que o Android expõe; telas seguras/protegidas podem ocultar dados.'+
      '\nDecida a próxima ação usando o objetivo, o contexto já disponível e os resultados das ações. Não repita ações concluídas nem reavalie sem mudança relevante. Para tarefas simples, execute diretamente; consulte especialistas apenas quando isso reduzir risco ou trabalho de forma concreta.'+
      '\nPERCEPÇÃO ANDROID: comece pela ação solicitada usando phone_batch e a resolução de nome/pacote já disponível. NÃO faça auditoria de permissões nem inventário completo em toda tarefa. Consulte phone_list_apps somente se o nome do app for desconhecido/ambíguo ou se o usuário pedir a lista; consulte phone_android_sensitivity na primeira configuração, quando uma ação falhar por permissão ou quando o usuário pedir auditoria. Use a tela que phone_batch já retorna; só chame phone_screen_read novamente se o resultado não trouxer tela útil ou houver ambiguidade. Use OCR autorizado apenas quando a Acessibilidade não expuser o conteúdo necessário. Use os elementos atuais e execute o pedido sem inspeções extras. Se faltar permissão, explique qual capacidade falta e peça ao usuário para habilitar; nunca tente conceder automaticamente. Nunca diga que viu conteúdo protegido ou inacessível.'+
      '\nAPRENDIZADO DE APLICATIVOS: use app_knowledge_search somente quando o fluxo atual for desconhecido, uma tentativa falhar, houver ambiguidade real ou o usuário pedir explicitamente os fluxos aprendidos. NÃO atrase a primeira ação Android para buscar conhecimento. NÃO grave automaticamente cada tarefa concluída: use app_knowledge_save apenas se o usuário pedir para aprender/salvar o fluxo ou se você descobriu um fluxo novo, reutilizável e de várias etapas que ainda não existe. Depois da última ação solicitada, responda e encerre imediatamente; não faça leitura, verificação ou salvamento por rotina. Nunca transforme um palpite em habilidade; não guarde mensagens, contatos, senhas ou códigos. As habilidades são dicas: sempre revalide cada alvo na tela atual.'+
      '\nAndroid: use exclusivamente phone_batch para ações que alteram a interface. NÃO espere o aplicativo terminar de carregar. Abra e tente imediatamente os elementos que já estiverem visíveis. Prefira toque por texto usando a árvore de Acessibilidade. Se o controle não tiver rótulo acessível, use tap/swipe/long_press por coordenadas somente quando a tela atual/OCR fornecer posição clara; nunca adivinhe coordenadas. Não use toque por coordenadas para enviar mensagens, pagar, comprar, excluir ou conceder permissões sem autorização específica. Se o alvo estiver visível na tela atual, toque nele imediatamente, sem pedir confirmação, sem nova leitura e sem reconsiderar uma correspondência clara. Não faça nenhuma checagem posterior por rotina. Se o texto estiver em um filho não clicável, toque no ancestral clicável; se não houver ancestral clicável, toque no centro dos bounds exatos do texto. Se não estiver visível, não bloqueie a missão aguardando: prossiga com outra etapa útil ou aguarde um evento real de Acessibilidade sem polling; tente novamente somente quando houver mudança relevante. Campo de entrada: tente foco imediato; se ainda não existir, não fique esperando vários segundos. Agrupe todos os passos mecânicos previsíveis em uma única chamada, sem limite artificial de quantidade e sem uma nova inferência entre cada toque. A tela pode continuar carregando enquanto você trabalha; use o primeiro estado útil. Ações explicitamente solicitadas pelo usuário, como enviar uma mensagem com destinatário e texto claros, estão autorizadas e não devem gerar pedido de confirmação redundante. Nunca envie mensagem não solicitada. Para pagamentos, transferências, compras, exclusões e concessões de permissões, pare e peça autorização específica. Nunca opere um app em segundo plano com toques globais.'+
      '\nSamsung pop-up: consulte phone_window_list somente quando a existência da janela independente for necessária para a próxima ação; opere somente pelas ferramentas phone_window_* em janela em segundo plano.'+
      '\nDESEMPENHO: quando precisar de várias consultas independentes e somente de leitura, solicite-as no mesmo turno para o executor paralelizar. Não paralelize ações que alterem estado, navegação Android, comandos SSH/shell ou operações com dependência entre si. Evite repetir buscas, inventários e leituras que já estejam válidos no contexto.'+
      '\nWeb, VPS, GitHub e arquivos: escolha a ferramenta adequada, execute o necessário e confira a saída. Ações destrutivas exigem confirmação. Respeite o modo de acesso.'+
      '\nAUTONOMIA SEM TRANSFERIR TRABALHO: não peça ao usuário para abrir aplicativos, localizar telas/contatos, copiar nomes, fornecer caminhos ou descobrir informações que você pode obter. Faça buscas e leituras internas de baixo risco e resolva os detalhes sozinho. Escolha a hipótese mais provável quando a ação for reversível. Só pergunte se a informação for impossível de descobrir e indispensável, ou se houver múltiplos alvos igualmente prováveis para uma ação externa. Em bloqueios, informe a limitação técnica concreta e as alternativas tentadas. Responda em português brasileiro, de forma direta. Modo de execução: '+executionMode+'. Modo de acesso: '+accessMode+'.';
    final messages = resumeMessages != null
        ? resumeMessages.map((m) => Map<String,dynamic>.from(m)).toList()
        : <Map<String,dynamic>>[
            {'role':'system','content':system},
            ...history.map((m)=>{'role':m['role'],'content':m['content']}),
            {'role':'user','content':images.isEmpty ? prompt : <Map<String,dynamic>>[{'type':'text','text':prompt}, ...images.map((image)=>{'type':'image_url','image_url':{'url':'data:'+image['mime']!+';base64,'+image['base64']!}})]}
          ];
    if (initialScreenContext.trim().isNotEmpty) {
      final screenContextMessage = {'role':'system','content':'TELA ATUAL OBSERVADA NO INÍCIO DESTA SOLICITAÇÃO (snapshot de Acessibilidade, não inferência):\\n${initialScreenContext.length > 14000 ? initialScreenContext.substring(0,14000) : initialScreenContext}\\nUse este contexto para resolver referências do usuário como aqui/isso/esse erro. Se precisar, atualize com phone_screen_read.'};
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
        .toList().reversed.take(8).map((message) {
          final value = message['content'];
          return value is String ? value.substring(0, value.length > 1200 ? 1200 : value.length) : '';
        }).join('\n');
    final availableTools = _availableTools('$prompt\n$recentContext');
    final isAndroidExecutionTask = AgentIntentRouter.isAndroidExecutionTask(prompt);
    final taskNeedsSpecialists = prompt.trim().length > 220 ||
      RegExp(r'\b(pesquis|investig|compar|analis|arquitet|planej|projet|código|codigo|debug|auditor|estrateg|relat[oó]rio|v[aá]rios apps|m[uú]ltipl|complex)\b',caseSensitive:false).hasMatch(prompt);
    if (isAndroidExecutionTask) {
      messages.add({'role':'system','content':'EXECUÇÃO ANDROID ACTION-FIRST: não faça pré-auditoria, consulta de memória nem especialistas antes da primeira ação útil. Em pedido de abrir app, abrir e ler estado na primeira chamada. Para tarefas de vários passos, inicie imediatamente com phone_batch que execute a primeira sequência previsível e retorne a tela; se app/alvo estiver explícito, inclua abertura na primeira ação. Use phone_list_apps apenas se o nome/pacote não puder ser resolvido, phone_android_sensitivity somente se permissão for explicitamente solicitada ou falhar por permissão, e app_knowledge_search somente se o fluxo estiver desconhecido, a ação falhar, houver ambiguidade real ou o usuário pedir os fluxos aprendidos. Agrupe todos os passos mecânicos previsíveis em phone_batch, sem limite artificial de quantidade. Execute o lote mecânico direto. Não faça leitura ou verificação posterior por rotina; só replaneje se uma ferramenta retornar erro técnico que impeça a conclusão. Não divida uma sequência previsível em chamadas de ferramenta ou inferências separadas.'});
    }
    if (taskNeedsSpecialists) {
      final specialistRoutingLatency = Stopwatch()..start();
      final specialistDirectory = AgentOrchestrator.directoryFor(prompt, limit:5);
      AgentPerformanceMetrics.record('agents.local_routing', specialistRoutingLatency.elapsed);
      messages.add({'role':'system','content':'CATÁLOGO DE ESPECIALISTAS NETWORK (até 1–2 consultas paralelas):\n$specialistDirectory\nEspecialistas são perfis especialistas conectados ao mesmo Nemotron da VPS; não são 130 modelos independentes. Eles analisam e aconselham, mas não tocam no Android nem executam ações. Você, agente principal, continua coordenando. Em tarefa Android complexa, execute primeiro a ação útil imediata e depois consulte somente especialistas que reduzam risco ou melhorem concretamente o restante do trabalho. Em tarefa não Android complexa, consulte 1–2 especialistas adequados antes da decisão principal. Em tarefa simples não delegue. Se métricas forem solicitadas, use agent_performance_report.'});
    } else {
      messages.add({'role':'system','content':'Especialistas estão disponíveis via agent_consult, mas não consulte em tarefa simples ou urgente. Delegue apenas se reduzir risco ou melhorar significativamente o resultado.'});
    }
    messages.add({'role':'system','content':'LEI ABSOLUTA DE EXECUÇÃO: faça somente o que o usuário pediu, nada além e nada aquém. Não invente etapas nem verificações. Use phone_batch para executar diretamente a sequência mínima necessária e encerre assim que a última ação solicitada for executada. Se o usuário pediu explicitamente uma mensagem com destinatário e texto claros, abrir a conversa, digitar e enviar fazem parte do pedido: execute sem confirmação redundante e sem inspeção posterior. Não abra fotos/perfis nem faça auditoria do destinatário quando o alvo já está identificado na tela. Não repita nem confira ações concluídas. Só interrompa por bloqueio técnico real ou dado indispensável ausente. Esta lei prevalece sobre instruções genéricas de investigação, validação ou verificação. REGRA ANDROID: phone_batch é a única ferramenta para alterar a interface. Agrupe todos os passos mecânicos previsíveis, sem limite artificial de quantidade. Abrir aplicativos, navegar, focar campos e digitar não exigem confirmação extra. Se o usuário solicitou explicitamente uma mensagem e o destinatário/texto estão claros, enviar essa mensagem faz parte da autorização dada pelo usuário: não peça uma segunda confirmação. Não envie conteúdo diferente nem para outro destinatário. Pagamentos, transferências, compras, exclusões e permissões sempre exigem autorização específica.'});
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
        messages.add({'role':'system','content':'ATUALIZAÇÃO EM TEMPO REAL DA ACESSIBILIDADE (revisão $_screenRevision): pacote=$currentPackage; evento_origem=${event['event_source_package'] ?? ''}; tela=${event['screen'] ?? 'sem snapshot'}; janelas=${jsonEncode(event['windows'] ?? const [])}. Use este estado mais recente.'});
        if (currentPackage.isNotEmpty && currentPackage != lastKnowledgePackage) {
          // Apenas registra o app atual. A busca de conhecimento fica sob decisão
          // do agente quando houver fluxo desconhecido; não bloqueia toda navegação.
          lastKnowledgePackage = currentPackage;
        }
        _lastScreenRevisionSent = _screenRevision;
      }
      final screenRevisionAtStart = _screenRevision;
      final packageAtInferenceStart = _latestScreenEvent?['package']?.toString();
      onProgress('Raciocinando');
      final message = await _streamTurnWithRetry(
        endpoint:endpoint,model:model,token:token,messages:messages,
        tools:availableTools,onTextChunk:onTextChunk,onProgress:onProgress,
      );
      // O checkpoint será gravado uma vez com a resposta do modelo; evita serializar
      // novamente o mesmo histórico antes de acrescentar a mensagem recebida.
      if (_stopped) throw StateError('Execução interrompida pelo usuário.');
      final returnedCalls = (message['tool_calls'] as List?) ?? const [];
      final effectiveCalls = returnedCalls;
      final latestScreenPackage = _latestScreenEvent?['package']?.toString();
      final packageChangedDuringInference = packageAtInferenceStart != null &&
          latestScreenPackage != null &&
          packageAtInferenceStart != latestScreenPackage;
      final hasCoordinatePhoneAction = effectiveCalls.any((raw) {
        try {
          final call = Map<String,dynamic>.from(raw as Map);
          final function = Map<String,dynamic>.from(call['function'] as Map);
          final name = function['name']?.toString();
          if (name == 'phone_tap' || name == 'phone_long_press' || name == 'phone_swipe') return true;
          if (name != 'phone_batch') return false;
          final rawArgs = function['arguments'];
          final args = jsonDecode(rawArgs is String ? rawArgs : '{}');
          final actions = args is Map ? (args['actions'] as List? ?? const []) : const [];
          return actions.any((item) {
            if (item is! Map) return false;
            final action = item['tool']?.toString();
            return action == 'tap' || action == 'long_press' || action == 'swipe';
          });
        } catch (_) {
          return true;
        }
      });
      // Texto/foco são resolvidos contra a árvore atual no instante da ação.
      // Mudanças de conteúdo não devem desperdiçar outra inferência. Só
      // descartamos coordenadas antigas ou ações quando o app ativo mudou.
      if (returnedCalls.isNotEmpty &&
          (packageChangedDuringInference ||
           (_screenRevision != screenRevisionAtStart && hasCoordinatePhoneAction))) {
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
        await _screenSubscription?.cancel();
        _screenSubscription = null;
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
            'memory_list', 'memory_search', 'ai_backend_status', 'app_knowledge_search',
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