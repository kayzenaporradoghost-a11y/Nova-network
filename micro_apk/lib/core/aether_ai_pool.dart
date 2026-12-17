import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Rotas do motor de IA portado do Aether 3.3.
/// Nunca inclui credenciais embutidas; provedores pagos usam a chave do usuário.
class AiRoute {
  const AiRoute({required this.name, required this.endpoint, required this.model, this.token = '', this.keyless = true});
  final String name;
  final String endpoint;
  final String model;
  final String token;
  final bool keyless;
}

class AetherAiPool {
  static const kilo = 'https://api.kilo.ai/api/gateway';
  static const zen = 'https://opencode.ai/zen/v1';
  static const pollinations = 'https://text.pollinations.ai/openai';
  static const _catalogKey = 'network_aether_free_catalog_v1';
  static const _catalogTimeKey = 'network_aether_free_catalog_time_v1';
  static const _ttl = Duration(hours: 24);
  static List<String>? _kiloFree;
  static List<String>? _zenFree;
  static DateTime? _loadedAt;
  static Future<void>? _loading;

  static Future<void> refreshCatalogs({bool force = false}) async {
    if (!force && _loadedAt != null && DateTime.now().difference(_loadedAt!) < _ttl) return;
    final pending = _loading;
    if (pending != null) { await pending; return; }
    final task = _load(force);
    _loading = task;
    try { await task; } finally { if (identical(_loading, task)) _loading = null; }
  }

  static Future<void> _load(bool force) async {
    final prefs = await SharedPreferences.getInstance();
    if (!force) {
      final raw = prefs.getString(_catalogKey);
      final stamp = prefs.getInt(_catalogTimeKey) ?? 0;
      if (raw != null && DateTime.now().millisecondsSinceEpoch - stamp < _ttl.inMilliseconds) {
        try {
          final data = jsonDecode(raw) as Map<String, dynamic>;
          _kiloFree = (data['kilo'] as List? ?? const []).map((e) => e.toString()).toList();
          _zenFree = (data['zen'] as List? ?? const []).map((e) => e.toString()).toList();
          _loadedAt = DateTime.fromMillisecondsSinceEpoch(stamp);
          return;
        } catch (_) {}
      }
    }
    final client = http.Client();
    try {
      final results = await Future.wait([
        _fetchKilo(client),
        _fetchZen(client),
      ]);
      if (results[0].isNotEmpty) _kiloFree = results[0];
      if (results[1].isNotEmpty) _zenFree = results[1];
      _loadedAt = DateTime.now();
      await prefs.setString(_catalogKey, jsonEncode({'kilo': _kiloFree ?? const [], 'zen': _zenFree ?? const []}));
      await prefs.setInt(_catalogTimeKey, _loadedAt!.millisecondsSinceEpoch);
    } finally { client.close(); }
  }

  static Future<List<String>> _fetchKilo(http.Client client) async {
    try {
      final response = await client.get(Uri.parse('$kilo/models')).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return const [];
      final root = jsonDecode(response.body);
      final data = root is Map ? root['data'] : null;
      if (data is! List) return const [];
      return data.whereType<Map>().where((item) {
        final free = item['isFree'] == true;
        final tools = item['supported_parameters'];
        return free && tools is List && tools.contains('tools');
      }).map((item) => item['id']?.toString() ?? '').where((id) => id.isNotEmpty).toSet().toList();
    } catch (_) { return const []; }
  }

  static Future<List<String>> _fetchZen(http.Client client) async {
    try {
      final response = await client.get(Uri.parse('$zen/models'), headers: const {
        'HTTP-Referer': 'https://github.com/aether-aiagent/aether',
        'X-Title': 'Aether',
        'User-Agent': 'Aether',
      }).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return const [];
      final root = jsonDecode(response.body);
      final data = root is Map ? root['data'] : null;
      if (data is! List) return const [];
      return data.whereType<Map>().where((item) {
        final id = item['id']?.toString() ?? '';
        final lower = id.toLowerCase();
        final parameters = item['supported_parameters'];
        final toolsUnavailable = parameters is List && !parameters.contains('tools');
        return !toolsUnavailable &&
            RegExp(r'^[a-z0-9][a-z0-9.-]*
    } catch (_) { return const []; }
  }

  /// Primary user's connection first, then all Aether keyless offerings.
  static Future<List<AiRoute>> routes({required String endpoint, required String model, required String token}) async {
    // Start catalog refresh in the background: never delay the first chat turn.
    unawaited(refreshCatalogs());
    final routes = <AiRoute>[];
    void add(AiRoute route) {
      if (!routes.any((r) => r.endpoint == route.endpoint && r.model == route.model)) routes.add(route);
    }
    add(AiRoute(name: 'Conexão selecionada', endpoint: endpoint, model: model, token: token, keyless: token.isEmpty));
    add(const AiRoute(name: 'Kilo gratuito', endpoint: kilo, model: 'kilo-auto/free'));
    for (final id in _kiloFree ?? const <String>[]) {
      if (id != 'kilo-auto/free') add(AiRoute(name: 'Kilo', endpoint: kilo, model: id));
    }
    for (final id in _zenFree ?? const <String>[]) {
      add(AiRoute(name: 'OpenCode Zen', endpoint: zen, model: id));
    }
    add(const AiRoute(name: 'Pollinations', endpoint: pollinations, model: 'openai-fast'));
    return routes;
  }
}
).hasMatch(id) &&
            (lower.endsWith('-free') || lower == 'big-pickle') &&
            !lower.startsWith('jev-') && !lower.contains('embed') &&
            !lower.contains('rerank') && !lower.contains('safety');
      }).map((item) => 'opencode/${item['id']}').toSet().toList();
    } catch (_) { return const []; }
  }

  /// Primary user's connection first, then all Aether keyless offerings.
  static Future<List<AiRoute>> routes({required String endpoint, required String model, required String token}) async {
    // Start catalog refresh in the background: never delay the first chat turn.
    unawaited(refreshCatalogs());
    final routes = <AiRoute>[];
    void add(AiRoute route) {
      if (!routes.any((r) => r.endpoint == route.endpoint && r.model == route.model)) routes.add(route);
    }
    add(AiRoute(name: 'Conexão selecionada', endpoint: endpoint, model: model, token: token, keyless: token.isEmpty));
    add(const AiRoute(name: 'Kilo gratuito', endpoint: kilo, model: 'kilo-auto/free'));
    for (final id in _kiloFree ?? const <String>[]) {
      if (id != 'kilo-auto/free') add(AiRoute(name: 'Kilo', endpoint: kilo, model: id));
    }
    for (final id in _zenFree ?? const <String>[]) {
      add(AiRoute(name: 'OpenCode Zen', endpoint: zen, model: id));
    }
    add(const AiRoute(name: 'Pollinations', endpoint: pollinations, model: 'openai-fast'));
    return routes;
  }
}
