import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:path_provider/path_provider.dart';

/// Inferência S5-nano local, executada pelo JNI/llama.cpp dentro do NETWORK.
class LocalAiRuntime {
  LocalAiRuntime._();
  static final LocalAiRuntime instance = LocalAiRuntime._();

  static const int expectedModelBytes = 2783446688;
  static const String modelUrl =
      'https://huggingface.co/maritaca-ai/S5-nano-GGUF/resolve/main/S5-nano-Q4_K_M.gguf?download=true';
  static const int contextSize = 4096;
  static const int minimumFreeRamBytes = 1200 * 1024 * 1024;

  LlamaController _controller = LlamaController();
  bool _loaded = false;
  bool _loading = false;
  Future<void> _queue = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() action) async {
    final previous = _queue;
    final release = Completer<void>();
    _queue = release.future;
    await previous;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  Future<File> get _modelFile async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory('${support.path}/models');
    if (!await directory.exists()) await directory.create(recursive: true);
    return File('${directory.path}/S5-nano-Q4_K_M.gguf');
  }

  Future<bool> get isModelDownloaded async {
    final file = await _modelFile;
    return await file.exists() && await file.length() == expectedModelBytes;
  }

  Future<bool> get isModelLoaded async {
    if (!_loaded) return false;
    try {
      return await _controller.isModelLoaded();
    } catch (_) {
      _loaded = false;
      return false;
    }
  }

  Future<int?> get freeRamBytes async {
    try {
      return (await _controller.detectGpu()).freeRamBytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> downloadModel({void Function(double progress)? onProgress}) async {
    final target = await _modelFile;
    if (await target.exists() && await target.length() == expectedModelBytes) {
      onProgress?.call(1);
      return;
    }
    if (await target.exists()) await target.delete();

    final partial = File('${target.path}.part');
    var offset = await partial.exists() ? await partial.length() : 0;
    if (offset > expectedModelBytes) {
      await partial.delete();
      offset = 0;
    }
    if (offset == expectedModelBytes) {
      final handle = await partial.open(mode: FileMode.read);
      final magic = await handle.read(4);
      await handle.close();
      if (ascii.decode(magic, allowInvalid: true) == 'GGUF') {
        await partial.rename(target.path);
        onProgress?.call(1);
        return;
      }
      await partial.delete();
      offset = 0;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..idleTimeout = const Duration(seconds: 90);
    try {
      final request = await client.getUrl(Uri.parse(modelUrl));
      if (offset > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
      final response = await request.close();
      final append = offset > 0 && response.statusCode == HttpStatus.partialContent;
      if (response.statusCode != HttpStatus.ok && !append) {
        final detail = await response.transform(utf8.decoder).join();
        final excerpt = detail.length > 500 ? detail.substring(0, 500) : detail;
        throw HttpException('Download do S5-nano falhou (HTTP ${response.statusCode}). $excerpt');
      }
      if (!append) offset = 0;

      var received = offset;
      var lastUpdate = DateTime.fromMillisecondsSinceEpoch(0);
      final sink = partial.openWrite(mode: append ? FileMode.append : FileMode.write);
      try {
        await for (final chunk in response) {
          sink.add(chunk);
          received += chunk.length;
          final now = DateTime.now();
          if (now.difference(lastUpdate).inMilliseconds >= 350) {
            onProgress?.call((received / expectedModelBytes).clamp(0.0, 1.0).toDouble());
            lastUpdate = now;
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      final actual = await partial.length();
      if (actual != expectedModelBytes) {
        throw StateError('Download incompleto: $actual de $expectedModelBytes bytes. O parcial foi mantido para continuar depois.');
      }
      final handle = await partial.open(mode: FileMode.read);
      final magic = await handle.read(4);
      await handle.close();
      if (ascii.decode(magic, allowInvalid: true) != 'GGUF') {
        await partial.delete();
        throw const FormatException('O arquivo baixado não é um modelo GGUF válido.');
      }
      await partial.rename(target.path);
      onProgress?.call(1);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> loadModel({bool force = false}) =>
      _serialized(() => _loadModelInternal(force: force));

  Future<void> _loadModelInternal({bool force = false}) async {
    if (_loaded && await _controller.isModelLoaded()) return;
    if (_loading) throw StateError('O carregamento do S5-nano já está em andamento.');
    final file = await _modelFile;
    if (!await file.exists() || await file.length() != expectedModelBytes) {
      throw StateError('O S5-nano ainda não foi baixado. Abra Configuração da IA e baixe o modelo de 2,78 GB.');
    }

    _loading = true;
    try {
      int? availableRam;
      try {
        availableRam = (await _controller.detectGpu()).freeRamBytes;
      } catch (_) {
        availableRam = null;
      }
      if (!force && availableRam != null && availableRam >= 0 && availableRam < minimumFreeRamBytes) {
        final freeMb = availableRam ~/ (1024 * 1024);
        throw StateError(
          'RAM livre insuficiente para carregar com segurança: $freeMb MB. O S5-nano ocupa 2,78 GB. Use “Tentar mesmo assim” somente se aceitar o risco de o Android encerrar o aplicativo.',
        );
      }
      await _controller.loadModel(
        modelPath: file.path,
        threads: 4,
        contextSize: contextSize,
        gpuLayers: 0,
      );
      _loaded = true;
    } catch (_) {
      _loaded = false;
      rethrow;
    } finally {
      _loading = false;
    }
  }

  Future<void> unloadModel() => _serialized(() async {
        if (_loaded || await _controller.isModelLoaded()) {
          await _controller.dispose();
          _controller = LlamaController();
        }
        _loaded = false;
      });

  Future<void> deleteModel() async {
    await unloadModel();
    final file = await _modelFile;
    final partial = File('${file.path}.part');
    if (await file.exists()) await file.delete();
    if (await partial.exists()) await partial.delete();
  }

  Future<void> stop() async {
    try {
      await _controller.stop();
    } catch (_) {}
  }

  Future<Map<String, dynamic>> generateTurn({
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> tools,
    required void Function(String) onTextChunk,
  }) {
    return _serialized(() async {
      await _loadModelInternal();
      await _controller.clearContext();
      final prompt = _buildPrompt(messages, tools);
      final output = StringBuffer();
      await for (final token in _controller.generate(
        prompt: prompt,
        maxTokens: 768,
        temperature: 0.7,
        topP: 0.8,
        topK: 20,
        minP: 0.0,
        repeatPenalty: 1.0,
        presencePenalty: 1.5,
      )) {
        output.write(token);
      }

      final raw = output.toString();
      final calls = _parseToolCalls(raw, tools);
      if (calls != null && calls.isNotEmpty) {
        return <String, dynamic>{'role': 'assistant', 'content': '', 'tool_calls': calls};
      }
      final answer = _cleanAnswer(raw);
      if (answer.isNotEmpty) onTextChunk(answer);
      return <String, dynamic>{'role': 'assistant', 'content': answer};
    });
  }

  String _buildPrompt(List<Map<String, dynamic>> messages, List<Map<String, dynamic>> tools) {
    final systemMessages = messages
        .where((message) => message['role'] == 'system')
        .map((message) => _messageText(message['content']))
        .where((content) => content.isNotEmpty)
        .toList();
    final systemParts = <String>[];
    if (systemMessages.isNotEmpty) {
      final first = systemMessages.first;
      systemParts.add(first.length > 4500 ? first.substring(0, 4500) : first);
      final recentSystem = systemMessages.length > 4
          ? systemMessages.sublist(systemMessages.length - 4)
          : systemMessages.skip(1).toList();
      for (final item in recentSystem) {
        if (systemParts.length >= 5) break;
        systemParts.add(item.length > 600 ? item.substring(0, 600) : item);
      }
    }

    if (tools.isNotEmpty) {
      final compactTools = tools.map((tool) {
        final function = Map<String, dynamic>.from(tool['function'] as Map);
        final description = function['description']?.toString() ?? '';
        return <String, dynamic>{
          'name': function['name'],
          'description': description.length > 200 ? description.substring(0, 200) : description,
          'parameters': function['parameters'] ?? const <String, dynamic>{},
        };
      }).toList();
      systemParts.add(
        'FERRAMENTAS DISPONÍVEIS (use somente nomes desta lista):\n${jsonEncode(compactTools)}\n'
        'MODO INSTRUCT: não produza raciocínio privado nem tags think. '
        'Se precisar executar ferramenta, responda SOMENTE com JSON válido: '
        '{"tool_calls":[{"name":"nome_exato","arguments":{}}]}. '
        'Pode incluir várias chamadas independentes. Não use Markdown nem texto antes/depois do JSON. '
        'Se nenhuma ferramenta for necessária, responda normalmente em português. Nunca invente ferramentas ou argumentos.',
      );
    } else {
      systemParts.add('MODO INSTRUCT: responda diretamente em português, sem tags think.');
    }

    final selected = messages.where((message) => message['role'] != 'system').toList();
    final recent = selected.length > 4 ? selected.sublist(selected.length - 4) : selected;
    final prompt = StringBuffer();
    final systemText = systemParts.join('\n\n');
    prompt
      ..write('<|im_start|>system\n')
      ..write(systemText.length > 11000 ? systemText.substring(0, 11000) : systemText)
      ..write('<|im_end|>\n');

    for (final message in recent) {
      final role = message['role']?.toString() ?? 'user';
      var content = _messageText(message['content']);
      if (role == 'assistant' && message['tool_calls'] is List) {
        content = '$content\nCHAMADAS DE FERRAMENTA ANTERIORES: ${jsonEncode(message['tool_calls'])}'.trim();
      } else if (role == 'tool') {
        content = 'RESULTADO DA FERRAMENTA ${message['tool_call_id'] ?? ''}:\n$content';
      }
      if (content.length > 600) content = content.substring(content.length - 600);
      final normalizedRole = role == 'tool' ? 'user' : role;
      prompt
        ..write('<|im_start|>$normalizedRole\n')
        ..write(content)
        ..write('<|im_end|>\n');
    }
    prompt.write('<|im_start|>assistant\n');
    return prompt.toString();
  }

  String _messageText(dynamic value) {
    if (value == null) return '';
    if (value is String) return value;
    if (value is List) {
      final parts = <String>[];
      for (final item in value) {
        if (item is! Map) continue;
        if (item['type'] == 'text') {
          parts.add(item['text']?.toString() ?? '');
        } else if (item['type'] == 'image_url') {
          throw StateError('Esta versão local do S5-nano está configurada para texto; o projetor visual ainda não foi instalado.');
        }
      }
      return parts.join('\n');
    }
    return value.toString();
  }

  String _cleanAnswer(String raw) {
    return raw
        .replaceAll(RegExp('<think>[\\s\\S]*?</think>'), '')
        .replaceAll('<|im_end|>', '')
        .replaceAll('<|fim_suffix|>', '')
        .trim();
  }

  List<Map<String, dynamic>>? _parseToolCalls(String raw, List<Map<String, dynamic>> tools) {
    final jsonText = _firstJsonObject(_cleanAnswer(raw));
    if (jsonText == null) return null;
    dynamic decoded;
    try {
      decoded = jsonDecode(jsonText);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    dynamic rawCalls = decoded['tool_calls'];
    if (rawCalls is! List && decoded['name'] != null) {
      rawCalls = [{
        'name': decoded['name'],
        'arguments': decoded['arguments'] ?? decoded['args'] ?? <String, dynamic>{},
      }];
    }
    if (rawCalls is! List) return null;

    final allowed = <String>{};
    for (final tool in tools) {
      final function = tool['function'];
      if (function is Map && function['name'] != null) allowed.add(function['name'].toString());
    }

    final calls = <Map<String, dynamic>>[];
    for (final rawCall in rawCalls) {
      if (rawCall is! Map) continue;
      final nested = rawCall['function'];
      final source = nested is Map ? nested : rawCall;
      final name = source['name']?.toString() ?? '';
      if (name.isEmpty || !allowed.contains(name)) continue;
      final arguments = source['arguments'] ?? source['args'] ?? <String, dynamic>{};
      final argumentsJson = arguments is String ? arguments : jsonEncode(arguments);
      try {
        jsonDecode(argumentsJson);
      } catch (_) {
        continue;
      }
      calls.add({
        'id': 'local-${DateTime.now().microsecondsSinceEpoch}-${calls.length}',
        'type': 'function',
        'function': {'name': name, 'arguments': argumentsJson},
      });
    }
    return calls.isEmpty ? null : calls;
  }

  String? _firstJsonObject(String value) {
    final start = value.indexOf('{');
    if (start < 0) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < value.length; i++) {
      final char = value[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == '\\') {
          escaped = true;
        } else if (char == '"') {
          inString = false;
        }
        continue;
      }
      if (char == '"') {
        inString = true;
      } else if (char == '{') {
        depth++;
      } else if (char == '}') {
        depth--;
        if (depth == 0) return value.substring(start, i + 1);
      }
    }
    return null;
  }
}
