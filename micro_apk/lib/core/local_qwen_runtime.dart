import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';

/// Execução local do Qwen3.5-2B. O GGUF é empacotado em assets/bundle
/// e copiado por streaming para o armazenamento privado, sem carregar 1,3 GB
/// de uma vez na memória Dart.
class LocalQwenRuntime {
  LocalQwenRuntime._();
  static final LocalQwenRuntime instance = LocalQwenRuntime._();
  static const MethodChannel _channel = MethodChannel('micro/runtime');
  static const String modelAsset = 'flutter_assets/assets/bundle/Qwen3.5-2B-Q4_K_M.gguf';
  static const String modelFile = 'Qwen3.5-2B-Q4_K_M.gguf';

  final LlamaController _controller = LlamaController();
  Future<void> _tail = Future<void>.value();
  bool _loaded = false;
  bool _loading = false;

  Future<T> _exclusive<T>(Future<T> Function() task) {
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        result.complete(await task());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<void> ensureLoaded({void Function(String)? onProgress}) async {
    if (_loaded && await _controller.isModelLoaded()) return;
    if (_loading) {
      while (_loading) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      if (_loaded && await _controller.isModelLoaded()) return;
    }
    _loading = true;
    try {
      onProgress?.call('Preparando Qwen3.5 local');
      final path = await _channel.invokeMethod<String>(
        'local_ai_prepare_model',
        {'assetPath': modelAsset, 'fileName': modelFile},
      );
      if (path == null || path.isEmpty) {
        throw StateError('O GGUF Qwen3.5 não foi encontrado dentro do APK.');
      }
      onProgress?.call('Carregando Qwen3.5-2B na memória');
      await _controller.loadModel(
        modelPath: path,
        threads: 4,
        contextSize: 2048,
        gpuLayers: 0,
      );
      _loaded = true;
      onProgress?.call('Qwen3.5 local pronto');
    } finally {
      _loading = false;
    }
  }

  Future<Map<String, dynamic>> infer({
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> tools,
    required void Function(String) onTextChunk,
    void Function(String)? onProgress,
  }) {
    return _exclusive(() async {
      await ensureLoaded(onProgress: onProgress);
      await _controller.clearContext();

      final toolNames = <String>{};
      final toolCatalog = <Map<String, dynamic>>[];
      for (final raw in tools) {
        final fn = raw['function'];
        if (fn is Map) {
          final item = Map<String, dynamic>.from(fn);
          final name = item['name']?.toString() ?? '';
          if (name.isNotEmpty) {
            toolNames.add(name);
            toolCatalog.add(item);
          }
        }
      }

      final chat = <ChatMessage>[];
      for (final raw in messages) {
        final role = raw['role']?.toString() ?? 'user';
        final content = raw['content']?.toString() ?? '';
        if (role == 'system' || role == 'user' || role == 'assistant') {
          if (content.isNotEmpty) chat.add(ChatMessage(role: role, content: content));
        } else if (role == 'assistant' && raw['tool_calls'] is List) {
          chat.add(ChatMessage(
            role: 'assistant',
            content: 'Ferramentas solicitadas anteriormente: ${jsonEncode(raw['tool_calls'])}',
          ));
        } else if (role == 'tool') {
          chat.add(ChatMessage(
            role: 'user',
            content: 'RESULTADO DA FERRAMENTA ${raw['tool_call_id'] ?? ''}:\n$content',
          ));
        }
      }

      const localSystem = '''
Responda sempre em português brasileiro natural, salvo se o usuário pedir outro idioma.
Você é o modelo Qwen3.5 executado localmente dentro do NETWORK. Seja direto e converse naturalmente.
Quando precisar executar uma ferramenta, responda SOMENTE com um objeto JSON válido neste formato:
{"tool_calls":[{"name":"NOME_EXATO","arguments":{}}]}
Use apenas ferramentas presentes no catálogo. Não invente nomes nem argumentos.
Quando não precisar de ferramenta, responda normalmente em texto, sem JSON e sem cercas Markdown.
Não diga que executou uma ação antes de receber o resultado real da ferramenta.
''';
      if (toolCatalog.isNotEmpty) {
        final catalogMessage = '$localSystem\n\nCATÁLOGO DE FERRAMENTAS DISPONÍVEIS:\n${jsonEncode(toolCatalog)}';
        if (chat.isNotEmpty && chat.first.role == 'system') {
          chat[0] = ChatMessage(role: 'system', content: '$catalogMessage\n\n${chat.first.content}');
        } else {
          chat.insert(0, ChatMessage(role: 'system', content: catalogMessage));
        }
      } else if (chat.isNotEmpty && chat.first.role == 'system') {
        chat[0] = ChatMessage(role: 'system', content: '$localSystem\n\n${chat.first.content}');
      } else {
        chat.insert(0, ChatMessage(role: 'system', content: localSystem));
      }

      onProgress?.call('Qwen3.5 respondendo localmente');
      final output = StringBuffer();
      await for (final token in _controller.generateChat(
        messages: chat,
        template: 'chatml',
        maxTokens: 384,
        temperature: 0.65,
        topP: 0.85,
        topK: 40,
        repeatPenalty: 1.08,
      )) {
        output.write(token);
      }
      final text = output.toString().trim();
      final decoded = _decodeJsonObject(text);
      if (decoded != null) {
        final rawCalls = decoded['tool_calls'];
        if (rawCalls is List) {
          final calls = <Map<String, dynamic>>[];
          for (final raw in rawCalls) {
            if (raw is! Map) continue;
            final nestedFunction = raw['function'];
            final name = raw['name']?.toString() ??
                (nestedFunction is Map ? nestedFunction['name']?.toString() : null) ?? '';
            if (!toolNames.contains(name)) continue;
            dynamic args = raw['arguments'] ??
                (nestedFunction is Map ? nestedFunction['arguments'] : null) ?? const {};
            if (args is String) {
              try { args = jsonDecode(args); } catch (_) { args = <String, dynamic>{}; }
            }
            if (args is! Map) args = <String, dynamic>{};
            calls.add({
              'id': 'local-${DateTime.now().microsecondsSinceEpoch}-${calls.length}',
              'type': 'function',
              'function': {'name': name, 'arguments': jsonEncode(args)},
            });
          }
          if (calls.isNotEmpty) {
            onProgress?.call('Qwen3.5 solicitou ${calls.length} ferramenta(s)');
            return {'role': 'assistant', 'content': '', 'tool_calls': calls};
          }
        }
      }
      if (text.isNotEmpty) onTextChunk(text);
      return {'role': 'assistant', 'content': text};
    });
  }

  Map<String, dynamic>? _decodeJsonObject(String source) {
    final start = source.indexOf('{');
    if (start < 0) return null;
    var depth = 0;
    var quoted = false;
    var escaped = false;
    for (var i = start; i < source.length; i++) {
      final char = source[i];
      if (quoted) {
        if (escaped) {
          escaped = false;
        } else if (char == r'\') {
          escaped = true;
        } else if (char == '"') {
          quoted = false;
        }
        continue;
      }
      if (char == '"') {
        quoted = true;
      } else if (char == '{') {
        depth++;
      } else if (char == '}') {
        depth--;
        if (depth == 0) {
          try {
            final value = jsonDecode(source.substring(start, i + 1));
            if (value is Map<String, dynamic>) return value;
          } catch (_) {
            return null;
          }
        }
      }
    }
    return null;
  }

  Future<void> stop() => _controller.stop();

  Future<void> dispose() async {
    _loaded = false;
    await _controller.dispose();
  }
}
