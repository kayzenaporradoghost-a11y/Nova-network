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

class ToolAgentService {
  ToolAgentService(this.ssh,this.github);
  final SshManager ssh;
  final GithubService github;
  final NetworkWebTools _web = NetworkWebTools();
  final AppKnowledgeStore _appKnowledge = AppKnowledgeStore();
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
    // Interrupção manual pausa a tarefa: mantém prompt e histórico para retomada.
    await _markCheckpointPaused();
    try { await _channel.invokeMethod('agent_keep_alive_stop'); } catch (_) {}
    await _screenSubscription?.cancel();
    _screenSubscription = null;
    try { await _channel.invokeMethod<bool>('phone_cancel_pending'); } catch (_) {}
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

  static const Set<String> _readOnlyTools = {'agent_performance_report','ssh_list','github_repositories','web_search','web_open','memory_list','memory_search','app_knowledge_search','app_knowledge_list','phone_list_apps','phone_android_sensitivity','phone_device_snapshot','phone_battery_info','phone_network_info','phone_storage_info','phone_screen_read','phone_screen_ocr_capture','phone_window_capabilities','phone_window_list','phone_window_read','phone_wait_for_text','phone_agent_status'};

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
    if (name == 'agent_performance_report') return AgentPerformanceMetrics.snapshot();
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

  Future<Map<String,dynamic>> _runToolCall(
    dynamic raw, {
    required String accessMode,
    required Future<bool> Function(String) confirmDangerous,
    required void Function(String) onProgress,
    required Future<String> Function(String) openAppFeature,
  }) async {
    final call = Map<String,dynamic>.from(raw as Map);
    final id = call['id']?.toString() ?? '';
    final fn = Map<String,dynamic>.from(call['function'] as Map);
    final name = fn['name']?.toString() ?? 'unknown';
    try {
      final rawArguments = fn['arguments'];
      final decoded = jsonDecode(rawArguments is String ? rawArguments : '{}');
      if (decoded is! Map) throw FormatException('Argumentos inválidos.');
      final result = await _executeTool(name,Map<String,dynamic>.from(decoded),
        accessMode:accessMode,confirmDangerous:confirmDangerous,openAppFeature:openAppFeature);
      return {'role':'tool','tool_call_id':id,'content':jsonEncode(await _resolveJsonValue(result))};
    } catch (error) {
      return {'role':'tool','tool_call_id':id,'content':jsonEncode({'error':error.toString(),'tool':name})};
    }
  }

  static const String _nizyChatEndpoint = 'https://vmi3858750.contaboserver.net/v1/chat/completions';
  static const String _nizyModel = 'LiquidAI/LFM3-Audio-2B-GGUF:BF16';

  static const List<Map<String, dynamic>> _nizyTools = [
    {'type':'function','function':{'name':'phone_batch','description':'Executa ações observadas na interface Android. Leia a tela antes de coordenadas. Nunca envie, publique, compre, pague, apague ou autorize sem pedido explícito.','parameters':{'type':'object','properties':{'actions':{'type':'array','items':{'type':'object','properties':{'tool':{'type':'string'},'args':{'type':'object'}},'required':['tool','args']}}},'required':['actions']}}},
    {'type':'function','function':{'name':'phone_screen_read','description':'Lê a tela atual por acessibilidade e OCR local.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'phone_list_apps','description':'Lista aplicativos instalados.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'phone_open_app','description':'Abre aplicativo instalado pelo nome ou pacote.','parameters':{'type':'object','properties':{'package':{'type':'string'}},'required':['package']}}},
    {'type':'function','function':{'name':'phone_browser_search','description':'Pesquisa no navegador do Android.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'phone_device_snapshot','description':'Obtém informações do dispositivo.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'phone_battery_info','description':'Obtém informações da bateria.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'phone_network_info','description':'Obtém informações de rede.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'phone_storage_info','description':'Obtém informações de armazenamento.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'ssh_list','description':'Lista servidores SSH cadastrados.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'ssh_exec','description':'Executa comando em servidor SSH cadastrado; comandos perigosos exigem confirmação.','parameters':{'type':'object','properties':{'server':{'type':'string'},'command':{'type':'string'}},'required':['server','command']}}},
    {'type':'function','function':{'name':'local_shell_exec','description':'Executa comando no Termux; comandos perigosos exigem confirmação.','parameters':{'type':'object','properties':{'command':{'type':'string'},'workdir':{'type':'string'}},'required':['command']}}},
    {'type':'function','function':{'name':'github_repositories','description':'Lista repositórios da conta GitHub conectada.','parameters':{'type':'object','properties':{},'additionalProperties':false}}},
    {'type':'function','function':{'name':'web_search','description':'Pesquisa informações atuais na web.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'web_open','description':'Abre uma URL.','parameters':{'type':'object','properties':{'url':{'type':'string'}},'required':['url']}}},
    {'type':'function','function':{'name':'memory_search','description':'Pesquisa memórias locais.','parameters':{'type':'object','properties':{'query':{'type':'string'}},'required':['query']}}},
    {'type':'function','function':{'name':'memory_save','description':'Salva nota na memória local quando solicitado.','parameters':{'type':'object','properties':{'title':{'type':'string'},'content':{'type':'string'}},'required':['title','content']}}},
    {'type':'function','function':{'name':'app_knowledge_search','description':'Pesquisa procedimento aprendido para aplicativo.','parameters':{'type':'object','properties':{'package':{'type':'string'},'task':{'type':'string'}},'required':['package','task']}}},
    {'type':'function','function':{'name':'app_knowledge_save','description':'Salva procedimento verificado.','parameters':{'type':'object','properties':{'package':{'type':'string'},'app_name':{'type':'string'},'task':{'type':'string'},'steps':{'type':'array','items':{'type':'string'}},'verified':{'type':'boolean'}},'required':['package','app_name','task','steps','verified']}}},
    {'type':'function','function':{'name':'agent_performance_report','description':'Mostra relatório do agente.','parameters':{'type':'object','properties':{},'additionalProperties':false}}}
  ];

  Future<String> _extractAttachedImageText(List<Map<String, String>> images) async {
    if (images.isEmpty) return '';
    final temp = await getTemporaryDirectory();
    final extracted = <String>[];
    for (var i = 0; i < images.length; i++) {
      final raw = images[i]['base64'];
      if (raw == null || raw.isEmpty) continue;
      final file = File('\${temp.path}/network-ocr-\${DateTime.now().microsecondsSinceEpoch}-$i.png');
      final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
      try {
        await file.writeAsBytes(base64Decode(raw), flush:true);
        final result = await recognizer.processImage(InputImage.fromFilePath(file.path));
        if (result.text.trim().isNotEmpty) extracted.add('Imagem \${i + 1}:\n\${result.text.trim()}');
      } catch (_) {
      } finally {
        await recognizer.close();
        try { if (await file.exists()) await file.delete(); } catch (_) {}
      }
    }
    return extracted.join('\n\n');
  }

  Future<Map<String, dynamic>> _requestNizyRound(
    List<Map<String, dynamic>> messages, {
    required bool allowTools,
    required void Function(String) onTextChunk,
  }) async {
    final client = http.Client();
    try {
      final request = http.Request('POST', Uri.parse(_nizyChatEndpoint))
        ..headers.addAll({'Content-Type':'application/json','Accept':'text/event-stream'})
        ..body = jsonEncode({
          'model':_nizyModel,'messages':messages,
          if (allowTools) 'tools':_nizyTools,
          if (allowTools) 'tool_choice':'auto',
          'parallel_tool_calls':false,'temperature':0.25,'max_tokens':1024,'stream':true,
        });
      final response = await client.send(request).timeout(const Duration(seconds:25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final body = await response.stream.bytesToString();
        throw HttpException('API NIZY HTTP \${response.statusCode}: \${body.length > 600 ? body.substring(0,600) : body}');
      }
      final content = StringBuffer();
      final toolCalls = <int, Map<String,dynamic>>{};
      await for (final line in response.stream.timeout(const Duration(seconds:90)).transform(utf8.decoder).transform(const LineSplitter())) {
        if (_stopped) break;
        if (!line.startsWith('data:')) continue;
        final payload = line.substring(5).trim();
        if (payload.isEmpty || payload == '[DONE]') continue;
        dynamic decoded;
        try { decoded = jsonDecode(payload); } catch (_) { continue; }
        if (decoded is! Map) continue;
        if (decoded['error'] != null) {
          final error = decoded['error'];
          throw StateError(error is Map ? (error['message'] ?? error).toString() : error.toString());
        }
        final choices = decoded['choices'];
        if (choices is! List || choices.isEmpty || choices.first is! Map) continue;
        final delta = (choices.first as Map)['delta'];
        if (delta is! Map) continue;
        final chunk = delta['content'];
        if (chunk is String && chunk.isNotEmpty) { content.write(chunk); onTextChunk(chunk); }
        else if (chunk is List) {
          for (final part in chunk) {
            if (part is Map && part['type'] == 'text' && part['text'] is String) {
              content.write(part['text']); onTextChunk(part['text'] as String);
            }
          }
        }
        final rawCalls = delta['tool_calls'];
        if (rawCalls is List) for (final rawCall in rawCalls) {
          if (rawCall is! Map) continue;
          final index = (rawCall['index'] as num?)?.toInt() ?? 0;
          final call = toolCalls.putIfAbsent(index, () => {'id':'','type':'function','function':{'name':'','arguments':''}});
          if (rawCall['id'] is String) call['id'] = rawCall['id'];
          final fn = rawCall['function'];
          if (fn is Map) {
            final target = call['function'] as Map<String,dynamic>;
            if (fn['name'] is String) target['name'] = (target['name'] as String) + (fn['name'] as String);
            if (fn['arguments'] is String) target['arguments'] = (target['arguments'] as String) + (fn['arguments'] as String);
          }
        }
      }
      return {'content':content.toString(),'tool_calls':toolCalls.values.toList()};
    } finally { client.close(); }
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
    final directApp = resumeMessages == null && history.isEmpty && images.isEmpty &&
        accessMode != 'readOnly' ? AgentIntentRouter.simpleOpenApp(prompt) : null;
    if (directApp != null) {
      onProgress('Abrindo $directApp diretamente');
      try {
        final opened = await _executePhoneBatch([{'tool':'open_app','args':{'app':directApp}}]);
        final screen = opened['screen']?.toString() ?? '';
        return opened['success'] == true
            ? 'Abri $directApp.\n\${screen.length > 1200 ? screen.substring(0,1200) : screen}'
            : 'Não consegui confirmar a abertura de $directApp: \${jsonEncode(opened)}';
      } catch (error) { return 'Falha ao abrir $directApp: $error'; }
    }

    final messages = <Map<String,dynamic>>[
      {
        'role':'system',
        'content':'Você é NIZY, assistente do NETWORK. Responda em português brasileiro, com clareza e objetividade. Não revele raciocínio interno, análise privada, tokens especiais ou metadados. Produza respostas finais completas. Quando o usuário pedir ações no Android, VPS, SSH, GitHub ou web, use ferramentas e confira resultados. Nunca afirme uma ação sem confirmação da ferramenta. Não envie/publice, compre, pague, apague dados, altere segurança ou execute comandos destrutivos sem autorização explícita e confirmação do aplicativo. Para criação de textos, gere diretamente. O modelo não processa imagens visualmente; anexos podem ser lidos por OCR local.'
      },
      if (resumeMessages != null) ...resumeMessages.map((m) => Map<String,dynamic>.from(m)),
      if (resumeMessages == null) ...history.map((item) => <String,dynamic>{'role':item['role'] == 'assistant' ? 'assistant' : 'user','content':item['content'] ?? ''}),
      if (resumeMessages == null) {'role':'user','content':prompt},
    ];
    if (resumeMessages != null && !messages.any((m) => m['role'] == 'user' && m['content']?.toString() == prompt)) {
      messages.add({'role':'user','content':prompt});
    }
    final imageText = await _extractAttachedImageText(images);
    if (imageText.isNotEmpty) {
      final lastUser = messages.lastIndexWhere((m) => m['role'] == 'user');
      if (lastUser >= 0) messages[lastUser]['content'] = '\${messages[lastUser]['content'] ?? prompt}\n\nTEXTO EXTRAÍDO LOCALMENTE DOS ANEXOS:\n$imageText';
    } else if (images.isNotEmpty) {
      onProgress('ANEXOS RECEBIDOS; OCR LOCAL NÃO IDENTIFICOU TEXTO');
    }

    var accumulated = '';
    try {
      for (var round = 0; round < 10; round++) {
        if (_stopped) return accumulated;
        onProgress(round == 0 ? 'CONECTANDO À IA LOCAL DA VPS' : 'PROCESSANDO ETAPA DO AGENTE');
        final result = await _requestNizyRound(
          messages,
          allowTools:accessMode != 'readOnly' || executionMode != 'chat',
          onTextChunk:(chunk) { accumulated += chunk; onTextChunk(chunk); },
        );
        final answer = result['content']?.toString() ?? '';
        final calls = List<Map<String,dynamic>>.from(result['tool_calls'] as List);
        if (calls.isEmpty) {
          if (_stopped) return accumulated;
          if (answer.trim().isEmpty) throw StateError('A VPS respondeu, mas o LFM3 não entregou texto final.');
          await _clearCheckpoint();
          return accumulated.trim().isEmpty ? answer : accumulated;
        }
        messages.add({'role':'assistant','content':answer,'tool_calls':calls});
        for (final call in calls) {
          if (_stopped) return accumulated;
          final fn = call['function'] as Map<String,dynamic>;
          final name = fn['name']?.toString() ?? 'unknown';
          onToolActivity(name,'running','Executando pela NIZY na infraestrutura local.');
          final toolResult = await _runToolCall(
            call,accessMode:accessMode,confirmDangerous:confirmDangerous,
            onProgress:onProgress,openAppFeature:openAppFeature,
          );
          messages.add(toolResult);
          var toolFailed = false;
          try {
            final decodedResult = jsonDecode(toolResult['content']?.toString() ?? 'null');
            toolFailed = decodedResult is Map && decodedResult['error'] != null;
          } catch (_) {}
          onToolActivity(name,toolFailed ? 'error' : 'success',toolResult['content']?.toString());
          await _saveCheckpoint(prompt,messages,phase:'tool:$name',inferenceRounds:round+1);
        }
      }
      throw StateError('O agente atingiu o limite de 10 etapas. A tarefa foi preservada para retomada.');
    } catch (error) {
      if (_stopped) return accumulated;
      onProgress('FALHA NA EXECUÇÃO DA NIZY');
      rethrow;
    }
  }
