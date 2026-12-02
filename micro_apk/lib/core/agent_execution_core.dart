import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Fast local paths and deterministic execution policy shared by the manager
/// (model) and executor (native tools). No extra model or network request.
class NetworkExecutionPolicy {
  NetworkExecutionPolicy._();

  static String? simpleGreetingReply(String input) {
    final value = input.trim().toLowerCase()
        .replaceAll(RegExp(r'[!?.,;:]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ');
    if (RegExp(r'^(oi|ola|olá|e ai|e aí|bom dia|boa tarde|boa noite|hey|hello|hi|tudo bem)$')
        .hasMatch(value)) {
      return 'Oi! Estou aqui. Pode me dizer o que você precisa.';
    }
    return null;
  }

  static const Set<String> parallelReadTools = {
    'memory_list', 'memory_search', 'app_knowledge_search',
    'app_knowledge_list', 'web_search', 'web_open', 'ssh_list',
    'github_repositories', 'phone_list_apps',
    'phone_android_sensitivity', 'phone_screen_read',
    'phone_window_capabilities', 'phone_window_list',
    'phone_window_read', 'phone_wait_for_text',
  };

  static bool canRunInParallel(String toolName) =>
      parallelReadTools.contains(toolName);

  static bool requiresActionEvidence(String prompt) {
    final value = prompt.toLowerCase();
    if (RegExp(r'\b(como|explique|explica|o que e|qual|por que)\b')
        .hasMatch(value)) return false;
    return RegExp(
      r'\b(abre|abrir|abra|fecha|fechar|toque|toca|clicar|clique|seleciona|selecionar|digita|digitar|escreve|envia|enviar|manda|mandar|pesquisa|pesquise|pesquisar|procura|buscar|muda|alterar|altera|configure|configura|instala|cria|criar|gera|gerar|executa|apaga|exclui|salva|compartilha|liga|desliga|ajusta|coloca|remove|transfere|paga|compra|arrasta|arrastar|rola|rolar|pressiona|pressionar|foca|focar|aumenta|diminuir|diminui|silencia|silenciar)\b',
    ).hasMatch(value);
  }

  static bool isActionTool(String name) => const {
    'phone_batch', 'phone_open_app', 'phone_open_app_window',
    'phone_open_app_and_read', 'phone_browser_search', 'phone_tap_text',
    'phone_tap', 'phone_double_tap', 'phone_long_press', 'phone_swipe',
    'phone_drag', 'phone_key', 'phone_edit_action', 'phone_focus_input',
    'phone_type_text', 'phone_scroll', 'phone_press_back', 'phone_volume',
    'phone_window_tap_text', 'phone_window_type_text', 'phone_window_scroll',
    'ssh_exec', 'local_shell_exec', 'media_generate_image',
    'media_generate_video', 'memory_save', 'app_knowledge_save',
    'web_search', 'web_open', 'github_repositories', 'memory_search',
    'app_knowledge_search',
  }.contains(name);
}

/// Classifies actual tool output. A model saying "done" is not evidence;
/// the executor's returned result is the source of truth.
class NetworkActionVerifier {
  NetworkActionVerifier._();

  static String? failureReason(dynamic value, [int depth = 0]) {
    if (depth > 10 || value == null) return null;
    if (value == false) return 'A ferramenta retornou false.';
    if (value is String) {
      final text = value.trim();
      if (text.isEmpty) return null;
      if (text.startsWith('ERRO:') ||
          text.startsWith('APP_NAO_DISPONIBILIZOU_JANELA') ||
          text.startsWith('JANELA_NAO_ENCONTRADA') ||
          text.startsWith('JANELA_FLUTUANTE_NAO_SUPORTADA')) {
        return text;
      }
      try {
        return failureReason(jsonDecode(text), depth + 1);
      } catch (_) {
        return null;
      }
    }
    if (value is List) {
      for (final item in value) {
        final reason = failureReason(item, depth + 1);
        if (reason != null) return reason;
      }
      return null;
    }
    if (value is Map) {
      if (value['success'] == false) {
        return value['error']?.toString() ?? 'A ferramenta retornou success=false.';
      }
      final error = value['error'];
      if (error != null && error.toString().trim().isNotEmpty) {
        return error.toString();
      }
      for (final key in const ['completed_steps', 'result', 'rawResult', 'content']) {
        if (value.containsKey(key)) {
          final reason = failureReason(value[key], depth + 1);
          if (reason != null) return reason;
        }
      }
    }
    return null;
  }

  static String classify(dynamic value) {
    if (failureReason(value) != null) return 'failed';
    if (value == null || (value is String && value.trim().isEmpty)) {
      return 'unverified';
    }
    return 'verified';
  }
}

/// Lightweight durable journal. It stores task identity and tool-call state,
/// not user secrets, full prompts, or raw tool arguments.
class NetworkTaskJournal {
  NetworkTaskJournal();

  static const String _key = 'network_execution_journal_v1';
  Future<void> _tail = Future<void>.value();

  static String fingerprint(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  Future<void> _mutate(void Function(Map<String, dynamic>) change) {
    final next = _tail.catchError((Object _) {}).then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      Map<String, dynamic> state = {};
      if (raw != null && raw.isNotEmpty) {
        try {
          state = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        } catch (_) {}
      }
      change(state);
      state['updatedAt'] = DateTime.now().toIso8601String();
      await prefs.setString(_key, jsonEncode(state));
    });
    _tail = next;
    return next;
  }

  Future<void> begin(String prompt) => _mutate((state) {
    final sameTask = state['promptFingerprint'] == fingerprint(prompt) &&
        (state['status'] == 'running' || state['status'] == 'paused');
    if (!sameTask) {
      state
        ..clear()
        ..['taskId'] = 'network-${DateTime.now().microsecondsSinceEpoch}'
        ..['promptFingerprint'] = fingerprint(prompt)
        ..['createdAt'] = DateTime.now().toIso8601String()
        ..['toolCalls'] = <String, dynamic>{};
    }
    state['status'] = 'running';
  });

  Future<void> recordToolStarted(
    String callId,
    String toolName,
    String argumentFingerprint,
  ) => _mutate((state) {
    final calls = Map<String, dynamic>.from(
      (state['toolCalls'] as Map?) ?? const {},
    );
    calls[callId] = {
      'tool': toolName,
      'argumentFingerprint': argumentFingerprint,
      'state': 'started',
      'startedAt': DateTime.now().toIso8601String(),
    };
    state['toolCalls'] = calls;
  });

  Future<void> recordToolFinished(String callId, String classification) =>
      _mutate((state) {
        final calls = Map<String, dynamic>.from(
          (state['toolCalls'] as Map?) ?? const {},
        );
        final previous = Map<String, dynamic>.from(
          (calls[callId] as Map?) ?? const {},
        );
        previous
          ..['state'] = classification
          ..['finishedAt'] = DateTime.now().toIso8601String();
        calls[callId] = previous;
        state['toolCalls'] = calls;
      });

  Future<void> complete() => _mutate((state) {
    state
      ..['status'] = 'completed'
      ..['completedAt'] = DateTime.now().toIso8601String();
  });

  Future<void> cancel() => _mutate((state) {
    state
      ..['status'] = 'cancelled'
      ..['cancelledAt'] = DateTime.now().toIso8601String();
  });

  Future<void> pause() => _mutate((state) {
    state
      ..['status'] = 'paused'
      ..['pausedAt'] = DateTime.now().toIso8601String();
  });

  Future<bool> hasVerifiedAction() async {
    final state = await snapshot();
    final calls = Map<String, dynamic>.from(
      (state['toolCalls'] as Map?) ?? const {},
    );
    return calls.values.any((raw) {
      if (raw is! Map) return false;
      return raw['state'] == 'verified' &&
          NetworkExecutionPolicy.isActionTool(raw['tool']?.toString() ?? '');
    });
  }

  Future<Map<String, dynamic>> snapshot() async {
    await _tail;
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null || raw.isEmpty) return const {};
    try {
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return const {};
    }
  }
}
