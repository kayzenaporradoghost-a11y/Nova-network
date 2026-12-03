import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Non-blocking execution trace. Sensitive argument keys are redacted by default.
class NetworkAuditRecorder {
  NetworkAuditRecorder._();
  static final NetworkAuditRecorder instance = NetworkAuditRecorder._();

  static const int _maxEvents = 12000;
  static const int _maxValueChars = 24000;
  Future<void> _queue = Future<void>.value();
  File? _activeFile;
  String? _sessionId;
  int _eventCount = 0;
  DateTime? _startedAt;

  bool get isRecording => _activeFile != null;

  Future<void> startSession({
    required String prompt,
    required String model,
    required String endpoint,
    required String accessMode,
    required String executionMode,
  }) async {
    await finishSession(status: 'replaced');
    final root = await _directory();
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    final file = File('${root.path}/session-$id.jsonl');
    _activeFile = file;
    _sessionId = id;
    _eventCount = 0;
    _startedAt = DateTime.now();
    await File('${root.path}/latest.txt').writeAsString(file.path, flush: true);
    record('session_started', {
      'sessionId': id,
      'prompt': _clip(prompt, 12000),
      'model': model,
      'endpointHost': _safeHost(endpoint),
      'accessMode': accessMode,
      'executionMode': executionMode,
      'startedAt': _startedAt!.toIso8601String(),
      'device': Platform.operatingSystem,
    });
    await _queue;
  }

  void record(String type, Map<String, dynamic> data) {
    if (_activeFile == null || _eventCount >= _maxEvents) return;
    _eventCount++;
    final file = _activeFile;
    if (file == null) return;
    final event = <String, dynamic>{
      'type': type,
      'at': DateTime.now().toIso8601String(),
      'elapsedMs': _startedAt == null
          ? null
          : DateTime.now().difference(_startedAt!).inMicroseconds / 1000.0,
      ..._sanitizeMap(data),
    };
    // Queue disk writes outside the action path; never await this from a UI action.
    _queue = _queue.catchError((Object _) {}).then((_) async {
      await file.writeAsString(jsonEncode(event) + '\n', mode: FileMode.append, flush: false);
    });
  }

  Future<void> finishSession({required String status, String? error}) async {
    final file = _activeFile;
    if (file == null) return;
    record('session_finished', {
      'status': status,
      if (error != null) 'error': error,
      'eventCountBeforeFinish': _eventCount,
      'durationMs': _startedAt == null
          ? null
          : DateTime.now().difference(_startedAt!).inMilliseconds,
    });
    _activeFile = null;
    await _queue;
    // Keep a small manifest for quick report discovery.
    final root = await _directory();
    await File('${root.path}/latest.txt').writeAsString(file.path, flush: true);
  }

  Future<List<File>> reports() async {
    final root = await _directory();
    if (!await root.exists()) return [];
    final files = root.listSync().whereType<File>()
        .where((f) => f.path.endsWith('.jsonl'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    return files;
  }

  Future<Map<String, dynamic>> exportLatest() async {
    await _queue;
    final root = await _directory();
    final latestFile = File('${root.path}/latest.txt');
    File? source;
    if (await latestFile.exists()) {
      final path = (await latestFile.readAsString()).trim();
      if (path.isNotEmpty) source = File(path);
    }
    source ??= (await reports()).firstOrNull;
    if (source == null || !await source.exists()) {
      throw StateError('Ainda não existe uma sessão de auditoria concluída.');
    }
    final raw = await source.readAsString();
    final events = raw.split('\n').where((line) => line.trim().isNotEmpty)
        .map((line) => jsonDecode(line) as Map<String, dynamic>).toList();
    final jsonFile = File('${root.path}/${source.uri.pathSegments.last}.json');
    await jsonFile.writeAsString(jsonEncode({
      'format': 'NETWORK execution audit v1',
      'source': source.path,
      'eventCount': events.length,
      'events': events,
    }), flush: true);
    final html = StringBuffer()
      ..write('<!doctype html><html lang="pt-BR"><meta charset="utf-8"><title>NETWORK - Auditoria</title>')
      ..write('<style>body{font:14px system-ui;background:#101114;color:#eee;margin:24px}h1{font-size:22px}article{border:1px solid #34363d;border-radius:8px;padding:12px;margin:10px 0}small{color:#aaa}pre{white-space:pre-wrap;overflow-wrap:anywhere;color:#d9d9d9}</style>')
      ..write('<h1>NETWORK — Auditoria completa</h1><p>Eventos: ${events.length}</p>');
    for (final event in events) {
      html.write('<article><b>${_html(event['type']?.toString() ?? 'evento')}</b> <small>${_html(event['at']?.toString() ?? '')} · ${_html(event['elapsedMs']?.toString() ?? '')} ms</small><pre>${_html(const JsonEncoder.withIndent('  ').convert(event))}</pre></article>');
    }
    html.write('</html>');
    final htmlFile = File('${root.path}/${source.uri.pathSegments.last}.html');
    await htmlFile.writeAsString(html.toString(), flush: true);
    return {
      'jsonPath': jsonFile.path,
      'htmlPath': htmlFile.path,
      'events': events.length,
      'sessionFile': source.path,
    };
  }

  Future<Directory> _directory() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/NETWORK/Diagnostics');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Map<String, dynamic> _sanitizeMap(Map<String, dynamic> input) =>
      input.map((key, value) => MapEntry(key, _sanitize(key, value)));

  dynamic _sanitize(String key, dynamic value) {
    if (RegExp(r'(password|passwd|token|secret|authorization|api.?key|private.?key|cookie|credential)', caseSensitive: false).hasMatch(key)) {
      return '[REDACTED]';
    }
    if (value is Map) {
      return value.map((k, v) => MapEntry(k.toString(), _sanitize(k.toString(), v)));
    }
    if (value is Iterable) return value.map((v) => _sanitize('', v)).toList();
    if (value is String) return _clip(value, _maxValueChars);
    if (value == null || value is num || value is bool) return value;
    return _clip(value.toString(), 4000);
  }

  String _clip(String value, int limit) {
    final redacted = value.replaceAll(
      RegExp(r'(password|passwd|senha|token|api[_ -]?key|authorization|secret)\s*[:=]\s*[^\s,;]+', caseSensitive: false),
      r'$1=[REDACTED]',
    );
    return redacted.length <= limit ? redacted : '${redacted.substring(0, limit)}…[truncated]';
  }

  String _safeHost(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    return uri?.host ?? 'unknown';
  }

  String _html(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

extension _FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
