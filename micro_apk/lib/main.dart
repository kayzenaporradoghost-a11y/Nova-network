import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show sqrt;
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';

import 'design/void_design_system.dart';
import 'core/network_runtime.dart';
import 'core/voice_state_machine.dart';
import 'core/agent_orchestrator.dart';
import 'core/agent_performance.dart';
import 'workspaces/advanced_workspaces.dart';

void main() => runApp(const NetworkApplication());

class MicroApp extends NetworkApplication { const MicroApp({super.key}); }

class NetworkApplication extends StatelessWidget {
  const NetworkApplication({super.key});

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([VoidDesignSystem.appName, VoidDesignSystem.accent, VoidDesignSystem.skin, VoidDesignSystem.motion]),
    builder: (context, _) => MaterialApp(
      title: 'NET work',
      debugShowCheckedModeBanner: false,
      theme: VoidDesignSystem.theme,
      home: const NetworkWorkspace(),
    ),
  );
}

enum WorkspaceSection { chat, projects, servers, terminal, browser, memory, settings, connectors, agents, android, performance, aiSettings, localTerminal, tasks, video, focus }

class NetworkWorkspace extends StatefulWidget {
  const NetworkWorkspace({super.key});
  @override State<NetworkWorkspace> createState() => _NetworkWorkspaceState();
}

class _NetworkWorkspaceState extends State<NetworkWorkspace> with WidgetsBindingObserver {
  final BlackChatService _ai = BlackChatService();
  final SshManager _ssh = SshManager();
  final GithubService _github = GithubService();
  late final ToolAgentService _agent = ToolAgentService(_ai, _ssh, _github);
  WorkspaceSection _section = WorkspaceSection.chat;
  String _executionMode = 'automatic';
  String _accessMode = 'full';
  bool _running = false;
  bool _drawerOpen = false;
  String _activity = 'SISTEMA PRONTO';
  final List<Map<String, dynamic>> _toolActivities = [];
  final TextEditingController _composer = TextEditingController();
  final AudioRecorder _recorder = AudioRecorder();
  final AudioPlayer _voicePlayer = AudioPlayer();
  bool _listening = false;
  bool _voiceDetected = false;
  int _voiceSpeechConfirm = 0;
  double _voiceNoiseFloor = 0.004;
  Timer? _voiceSilenceTimer;
  Timer? _voiceMaxTimer;
  BytesBuilder? _voicePcm;
  final List<Uint8List> _voicePreRoll = <Uint8List>[];
  int _voicePreRollBytes = 0;
  StreamSubscription<Uint8List>? _voicePcmSubscription;
  int _voiceSessionId = 0;
  int _voiceOutputEpoch = 0;
  Future<void> _voiceSpeechQueue = Future<void>.value();
  bool _voiceContinuous = false;
  HttpClient? _voiceAsrClient;
  final NetworkVoiceStateMachine _voiceMachine = NetworkVoiceStateMachine();
  String? _queuedVoicePrompt;
  int? _queuedVoiceTurnId;
  StreamSubscription<dynamic>? _voiceCommandSubscription;
  final ScrollController _chatScroll = ScrollController();
  final List<Map<String, dynamic>> _messages = [];
  final List<Map<String, dynamic>> _conversations = [];
  String _activeConversationId = '';
  final List<PlatformFile> _attachments = [];
  static const _historyKey = 'network_void_conversations_v1';
  static const _conversationStoreKey = 'network_void_conversations_store_v2';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voiceCommandSubscription = const EventChannel('micro/voice_events').receiveBroadcastStream().listen(_handleVoiceCommand, onError: (_) {});
    _restoreConversation();
    WidgetsBinding.instance.addPostFrameCallback((_) => _requestFirstLaunchPermissions());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _verifyAccessibilitySetup();
      _ensureFloatingBubble();
      _ensureScreenReading(askIfNeeded: false);
    }
  }

  Future<void> _requestFirstLaunchPermissions() async {
    final prefs = await SharedPreferences.getInstance();
    const runtimePermissionKey = 'network_runtime_permissions_requested_v1';
    if (prefs.getBool(runtimePermissionKey) != true) {
      // Solicita as permissões comuns declaradas no manifesto no primeiro acesso.
      await <Permission>[
        Permission.camera,
        Permission.microphone,
        Permission.contacts,
        Permission.storage,
        Permission.photos,
        Permission.videos,
        Permission.notification,
      ].request();
      await prefs.setBool(runtimePermissionKey, true);
    }

    // Sobreposição exige autorização especial nas configurações do Android.
    if (!mounted) return;
    const channel = MethodChannel('micro/runtime');
    final hasOverlay = await channel.invokeMethod<bool>('hasOverlayPermission') ?? false;
    if (!hasOverlay && mounted) {
      final shouldOpenSettings = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Permitir janela flutuante'),
          content: const Text('O NETWORK precisa da permissão de sobreposição para exibir o assistente flutuante. Toque em continuar e habilite “Permitir sobreposição a outros apps”.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('DEPOIS')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('CONTINUAR')),
          ],
        ),
      ) ?? false;
      if (shouldOpenSettings) await channel.invokeMethod('requestOverlayPermission');
    }

    await _verifyAccessibilitySetup(showPrompt: true);
    await _ensureFloatingBubble();
    await _ensureScreenReading(askIfNeeded: true);
  }

  static const _floatingBubblePreferenceKey = 'network_floating_bubble_enabled_v1';

  static const _screenReadingPreferenceKey = 'network_screen_reading_enabled_v1';

  Future<void> _ensureScreenReading({required bool askIfNeeded}) async {
    if (!mounted) return;
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool(_screenReadingPreferenceKey) ?? true)) return;
    const channel = MethodChannel('micro/runtime');
    try {
      final active = await channel.invokeMethod<bool>('screen_capture_active') ?? false;
      if (active || !askIfNeeded) return;
      final accepted = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Permitir leitura da tela'),
          content: const Text('O NETWORK pode usar a captura de tela do Android para reconhecer textos quando a Acessibilidade não consegue ler algum conteúdo. O Android mostrará uma confirmação própria. Enquanto a leitura estiver ativada, o serviço de captura poderá aparecer nas notificações.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('DESATIVAR')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('CONTINUAR')),
          ],
        ),
      ) ?? false;
      if (!accepted) {
        await prefs.setBool(_screenReadingPreferenceKey, false);
        return;
      }
      await channel.invokeMethod<String>('request_screen_capture_permission');
    } catch (e) {
      // Falha transitória ou recusa não apaga a preferência: o usuário pode
      // autorizar novamente sem precisar reativar a opção manualmente.
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Leitura de tela não autorizada: $e')));
    }
  }

  Future<void> _setScreenReadingEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    const channel = MethodChannel('micro/runtime');
    if (!enabled) {
      await prefs.setBool(_screenReadingPreferenceKey, false);
      await channel.invokeMethod<bool>('stop_screen_capture');
      return;
    }
    await prefs.setBool(_screenReadingPreferenceKey, true);
    try {
      await channel.invokeMethod<String>('request_screen_capture_permission');
    } catch (e) {
      // Mantém a opção ligada para permitir nova tentativa da autorização.
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Não foi possível ativar a leitura da tela: $e')));
    }
  }

  Future<void> _ensureFloatingBubble() async {
    if (!mounted) return;
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool(_floatingBubblePreferenceKey) ?? true)) return;
    if (await Permission.microphone.status != PermissionStatus.granted) return;
    const channel = MethodChannel('micro/runtime');
    try {
      final hasOverlay = await channel.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (hasOverlay) await channel.invokeMethod<bool>('startFloatingBubble');
    } catch (_) {}
  }

  Future<void> _setFloatingBubbleEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_floatingBubblePreferenceKey, enabled);
    const channel = MethodChannel('micro/runtime');
    try {
      if (!enabled) {
        await channel.invokeMethod<bool>('stopFloatingBubble');
        return;
      }
      if (await Permission.microphone.status != PermissionStatus.granted) {
        final status = await Permission.microphone.request();
        if (status != PermissionStatus.granted) throw StateError('Permissão do microfone não concedida.');
      }
      final hasOverlay = await channel.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (!hasOverlay) {
        await channel.invokeMethod<bool>('requestOverlayPermission');
        throw StateError('Autorize a sobreposição do NETWORK nas configurações do Android e volte ao app.');
      }
      await channel.invokeMethod<bool>('startFloatingBubble');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Não foi possível ${enabled ? 'ativar' : 'desativar'} a bolinha: $e')));
      if (enabled) {
        await prefs.setBool(_floatingBubblePreferenceKey, false);
      }
      rethrow;
    }
  }

  void _handleVoiceCommand(dynamic event) {
    if (event == 'toggle' && mounted) _toggleVoiceInput(autoSend: true);
  }

  Future<void> _setFloatingBubbleState(String state) async {
    try { await const MethodChannel('micro/runtime').invokeMethod('setBubbleState', {'state': state}); } catch (_) {}
  }

  Future<void> _verifyAccessibilitySetup({bool showPrompt = false}) async {
    if (!mounted) return;
    final channel = const MethodChannel('micro/runtime');
    final enabled = await channel.invokeMethod<bool>('isAccessibilityEnabled') ?? false;
    final prefs = await SharedPreferences.getInstance();
    if (enabled) {
      await prefs.setBool('network_accessibility_setup_complete_v2', true);
      return;
    }
    if (!showPrompt || !mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Configure o NETWORK'),
        content: const Text('Para a IA enxergar os aplicativos e controlá-los por janelas independentes, ative o serviço de Acessibilidade do NETWORK. O Android abrirá as configurações; selecione NETWORK e habilite o serviço. Essa autorização é necessária para automação, não para a bolha flutuante.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('DEPOIS'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              await channel.invokeMethod('openAccessibilitySettings');
            },
            child: const Text('ATIVAR AGORA'),
          ),
        ],
      ),
    );
  }

  Future<void> _restoreConversation() async {
    final prefs = await SharedPreferences.getInstance();
    _accessMode = prefs.getString('network_agent_access_mode_v1') ?? 'full';
    final savedStore = prefs.getString(_conversationStoreKey);
    if (savedStore != null) {
      try {
        final data = Map<String, dynamic>.from(jsonDecode(savedStore) as Map);
        final rawItems = data['conversations'];
        if (rawItems is List) {
          _conversations.addAll(rawItems.map((e) => Map<String, dynamic>.from(e as Map)));
        }
        _activeConversationId = data['activeId']?.toString() ?? '';
      } catch (_) {}
    }
    // Migra o histórico antigo de um único chat para o novo formato de conversas.
    if (_conversations.isEmpty) {
      final legacy = prefs.getString(_historyKey);
      if (legacy != null) {
        try {
          final items = (jsonDecode(legacy) as List).map((e) => Map<String, dynamic>.from(e)).toList();
          if (items.isNotEmpty) {
            final id = DateTime.now().millisecondsSinceEpoch.toString();
            _conversations.add({'id': id, 'title': _conversationTitle(items), 'updatedAt': DateTime.now().millisecondsSinceEpoch, 'messages': items});
            _activeConversationId = id;
          }
        } catch (_) {}
      }
    }
    if (_conversations.isEmpty) {
      _createConversationData();
    }
    final active = _conversations.firstWhere((e) => e['id']?.toString() == _activeConversationId, orElse: () => _conversations.first);
    _activeConversationId = active['id'].toString();
    final savedMessages = active['messages'];
    if (savedMessages is List) _messages.addAll(savedMessages.map((e) => Map<String, dynamic>.from(e as Map)));
    await _persist();
    final pending = await _agent.pendingTask();
    if (pending != null && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _resumePendingTask(pending));
    } else if (mounted) {
      setState(() {});
    }
  }

  String _conversationTitle(List<Map<String, dynamic>> messages) {
    final first = messages.firstWhere((m) => m['role'] == 'user', orElse: () => <String, dynamic>{});
    final text = (first['content'] ?? '').toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return 'Nova conversa';
    return text.length > 42 ? '${text.substring(0, 42)}…' : text;
  }

  void _createConversationData() {
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    _activeConversationId = id;
    _conversations.insert(0, {'id': id, 'title': 'Nova conversa', 'updatedAt': DateTime.now().millisecondsSinceEpoch, 'messages': <Map<String, dynamic>>[]});
    _messages.clear();
  }

  Future<void> _openConversation(String id) async {
    if (_running) await _stopAgent();
    final target = _conversations.firstWhere((e) => e['id']?.toString() == id);
    setState(() {
      _activeConversationId = id;
      _messages
        ..clear()
        ..addAll((target['messages'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)));
      _attachments.clear();
      _section = WorkspaceSection.chat;
      _drawerOpen = false;
    });
    await _persist();
    _scrollToEnd();
  }

  Future<void> _resumePendingTask(Map<String,dynamic> pending) async {
    if (!mounted || _running) return;
    final prompt = pending['prompt']?.toString() ?? '';
    final rawMessages = pending['messages'];
    if (prompt.isEmpty || rawMessages is! List) return;
    final resumeMessages = rawMessages.map((e) => Map<String,dynamic>.from(e as Map)).toList();
    setState(() {
      if (_messages.isEmpty || _messages.last['role'] != 'assistant') {
        _messages.add({'role':'assistant','content':''});
      }
      _running = true;
      _toolActivities.clear();
      _activity = 'RETOMANDO TAREFA SALVA';
    });
    var lastStreamPersist = DateTime.fromMillisecondsSinceEpoch(0);
    var lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);
    final liveResponse = StringBuffer(_messages.isNotEmpty ? _messages.last['content']?.toString() ?? '' : '');
    try {
      final result = await _agent.run(
        prompt: prompt,
        executionMode: _executionMode,
        accessMode: _accessMode,
        history: const [],
        images: const [],
        resumeMessages: resumeMessages,
        confirmDangerous: _confirmDangerous,
        onProgress: (value) {
          if (mounted) setState(() => _activity = value.toUpperCase());
        },
        onToolActivity: _onToolActivity,
        onTextChunk: (chunk) {
          if (!mounted || _messages.isEmpty) return;
          liveResponse.write(chunk);
          if (_activity != 'GERANDO RESPOSTA') _activity = 'GERANDO RESPOSTA';
          final now = DateTime.now();
          if (now.difference(lastUiUpdate) >= const Duration(milliseconds:50)) {
            lastUiUpdate = now;
            setState(() => _messages.last['content'] = liveResponse.toString());
            _scrollToEnd();
          }
          if (now.difference(lastStreamPersist) >= const Duration(seconds:1)) {
            lastStreamPersist = now;
            _persist();
          }
        },
        openAppFeature: _openFeature,
      );
      if (mounted) setState(() => _messages.last['content'] = result);
    } catch (error) {
      if (mounted) setState(() {
        final previous = _messages.isNotEmpty ? (_messages.last['content']?.toString() ?? '') : '';
        final failure = 'TAREFA PAUSADA — será retomada quando você iniciar novamente.\\n\\n$error';
        _messages.last['content'] = previous.trim().isEmpty
            ? failure
            : previous.contains(error.toString())
                ? previous
                : '$previous\\n\\n$failure';
      });
    } finally {
      if (mounted) setState(() { _running = false; _activity = 'SISTEMA PRONTO'; });
      await _persist();
      _scrollToEnd();
    }
  }

  Future<void> _toggleVoiceInput({bool autoSend = false, bool rearm = false}) async {
    if (!rearm && (_voiceContinuous || _listening)) {
      // Encerrar o modo ao vivo também durante ASR/processamento, quando o
      // microfone pode estar momentaneamente desarmado entre dois turnos.
      _voiceContinuous = false;
      _voiceMachine.stop();
      _voiceAsrClient?.close(force: true);
      _voiceAsrClient = null;
      _voiceOutputEpoch++;
      unawaited(_voicePlayer.stop());
      unawaited(_agent.stop());
      _voiceSessionId++;
      _voiceSilenceTimer?.cancel();
      _voiceMaxTimer?.cancel();
      await _voicePcmSubscription?.cancel();
      _voicePcmSubscription = null;
      try { await _recorder.stop(); } catch (_) {}
      _voicePcm = null;
      _voicePreRoll.clear();
      _voicePreRollBytes = 0;
      if (mounted) setState(() => _listening = false);
      await _setFloatingBubbleState('idle');
      return;
    }
    _voiceContinuous = true;
    _voiceMachine.startListening();
    final micStatus = await Permission.microphone.status;
    if (!micStatus.isGranted) {
      final requested = await Permission.microphone.request();
      if (!requested.isGranted) {
        _voiceContinuous = false;
        _voiceMachine.stop();
        await _setFloatingBubbleState('error');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(requested.isPermanentlyDenied
                ? 'Microfone bloqueado. Ative a permissão do NETWORK nas configurações do Android.'
                : 'Permita o microfone para falar com o NETWORK.'),
          ));
        }
        return;
      }
    }
    _voiceSessionId++;
    final sessionId = _voiceSessionId;
    _voicePcm = BytesBuilder(copy: false);
    _voicePreRoll.clear();
    _voicePreRollBytes = 0;
    _voiceDetected = false;
    _voiceSpeechConfirm = 0;
    _voiceNoiseFloor = 0.004;
    try {
      final stream = await _recorder.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        echoCancel: true,
        noiseSuppress: true,
        autoGain: true,
      ));
      if (mounted) setState(() => _listening = true);
      _voicePcmSubscription = stream.listen(
        (chunk) {
          if (!mounted || sessionId != _voiceSessionId || !_listening) return;
          final level = _pcm16Rms(chunk);
          final rms = level / 32768.0;
          final outputPlaying = _voicePlayer.state == PlayerState.playing || _running ||
              _voiceMachine.state == NetworkVoiceState.processing ||
              _voiceMachine.state == NetworkVoiceState.speaking;
          if (!_voiceDetected && rms < 0.06) {
            _voiceNoiseFloor = (_voiceNoiseFloor * 0.82 + rms * 0.18).clamp(0.0015, 0.06).toDouble();
          }
          final threshold = outputPlaying
              ? (_voiceNoiseFloor * 3.2).clamp(0.032, 1.0)
              : (_voiceNoiseFloor * 2.2).clamp(0.013, 1.0);
          final releaseThreshold = outputPlaying
              ? (_voiceNoiseFloor * 2.5).clamp(0.020, 1.0)
              : (_voiceNoiseFloor * 1.5).clamp(0.009, 1.0);
          final speech = rms > (_voiceDetected ? releaseThreshold : threshold);
          if (speech) {
            _voiceSpeechConfirm++;
            final starting = !_voiceDetected && _voiceSpeechConfirm >= 5;
            if (starting) {
              _voiceDetected = true;
              _voiceMachine.beginTurn(bargeIn: outputPlaying);
              if (mounted) setState(() {});
              // Preserve the leading phonemes with the same eight-frame pre-roll
              // used by the validated NETWORK voice client.
              for (final previous in _voicePreRoll) {
                _voicePcm?.add(previous);
              }
              _voicePreRoll.clear();
              _voicePreRollBytes = 0;
              // Barge-in invalidates pending speech and stops current playback.
              if (outputPlaying) {
                _voiceAsrClient?.close(force: true);
                _voiceAsrClient = null;
                _voiceOutputEpoch++;
                unawaited(_voicePlayer.stop());
                unawaited(_agent.stop());
              }
            }
            if (_voiceDetected) {
              _voicePcm?.add(chunk);
              _voiceSilenceTimer?.cancel();
              _voiceSilenceTimer = Timer(const Duration(milliseconds: 1050), () {
                if (sessionId == _voiceSessionId) _finishVoiceCapture(restartAfterTurn: true);
              });
            }
          } else {
            _voiceSpeechConfirm = 0;
            if (_voiceDetected) {
              _voicePcm?.add(chunk);
              _voiceSilenceTimer?.cancel();
              _voiceSilenceTimer = Timer(const Duration(milliseconds: 1050), () {
                if (sessionId == _voiceSessionId) _finishVoiceCapture(restartAfterTurn: true);
              });
            } else {
              _voicePreRoll.add(Uint8List.fromList(chunk));
              while (_voicePreRoll.length > 8) {
                _voicePreRoll.removeAt(0);
              }
            }
          }
        },
        onError: (Object error) {
          if (sessionId == _voiceSessionId) {
            _finishVoiceCapture(submit: false, restartAfterTurn: false);
            if (mounted) ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Captura de áudio: $error')),
            );
          }
        },
      );
      await _setFloatingBubbleState('listening');
      _voiceMaxTimer = Timer(const Duration(minutes: 2), () {
        if (sessionId == _voiceSessionId) _finishVoiceCapture(restartAfterTurn: true);
      });
    } catch (error) {
      _voiceContinuous = false;
      _voiceSessionId++;
      _voiceMachine.stop();
      await _recorder.stop();
      if (mounted) setState(() => _listening = false);
      await _setFloatingBubbleState('error');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Não foi possível iniciar o microfone: $error')),
      );
    }
  }

  int _pcm16Rms(Uint8List bytes) {
    final samples = bytes.length ~/ 2;
    if (samples == 0) return 0;
    var sum = 0.0;
    for (var i = 0; i < samples; i++) {
      final value = (bytes[i * 2] | (bytes[i * 2 + 1] << 8));
      final sample = value >= 0x8000 ? value - 0x10000 : value;
      sum += sample * sample;
    }
    return sqrt(sum / samples).round();
  }

  Future<void> _finishVoiceCapture({bool submit = true, bool restartAfterTurn = true}) async {
    if (!_listening && _voicePcm == null) return;
    final sessionId = _voiceSessionId;
    _voiceSilenceTimer?.cancel();
    _voiceMaxTimer?.cancel();
    await _voicePcmSubscription?.cancel();
    _voicePcmSubscription = null;
    try { await _recorder.stop(); } catch (_) {}
    final pcm = _voicePcm?.takeBytes() ?? Uint8List(0);
    _voicePcm = null;
    _voicePreRoll.clear();
    _voicePreRollBytes = 0;
    if (mounted) setState(() => _listening = false);
    if (!submit || !_voiceDetected || pcm.length < 3200) {
      await _setFloatingBubbleState('idle');
      if (restartAfterTurn && _voiceContinuous && mounted && sessionId == _voiceSessionId) {
        await _toggleVoiceInput(autoSend: true, rearm: true);
      }
      return;
    }
    final voiceTurnId = _voiceMachine.turnId;
    _voiceMachine.markProcessing(voiceTurnId);
    if (mounted) setState(() {});
    await _setFloatingBubbleState('working');
    // Re-arm the microphone while ASR, Nemotron and Lua Nova are working.
    // This keeps input live during processing/playback so VAD can barge in.
    if (restartAfterTurn && _voiceContinuous && mounted) {
      unawaited(_toggleVoiceInput(autoSend: true, rearm: true));
    }
    try {
      final wav = _pcm16ToWav(pcm, sampleRate: 16000);
      final client = HttpClient();
      _voiceAsrClient = client;
      try {
        final request = await client.postUrl(Uri.parse('${BlackChatService.serviceBaseUrl}/asr'));
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'audio': base64Encode(wav), 'language': 'pt'}));
        final response = await request.close().timeout(const Duration(seconds: 120));
        final body = await response.transform(utf8.decoder).join();
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException('ASR HTTP ${response.statusCode}: $body');
        }
        dynamic decoded;
        try { decoded = jsonDecode(body); } catch (_) { decoded = body; }
        final transcript = decoded is Map
            ? (decoded['text'] ?? decoded['transcript'] ?? decoded['transcription'] ?? '').toString().trim()
            : decoded.toString().trim();
        if (transcript.isEmpty) throw const FormatException('O ASR local não retornou uma transcrição.');
        if (!mounted || !_voiceContinuous || !_voiceMachine.isCurrentTurn(voiceTurnId)) return;
        _composer.text = transcript;
        await _send(speakResponse: true, promptOverride: transcript, voiceTurnId: voiceTurnId);
      } finally {
        if (identical(_voiceAsrClient, client)) _voiceAsrClient = null;
        client.close(force: true);
      }
    } catch (error) {
      _voiceMachine.resumeListening(voiceTurnId);
      if (mounted && _voiceContinuous && _voiceMachine.isCurrentTurn(voiceTurnId)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Falha no reconhecimento local da VPS: $error')),
        );
      }
    } finally {
      await _setFloatingBubbleState('idle');
      if (restartAfterTurn && _voiceContinuous && mounted && sessionId == _voiceSessionId) {
        await _toggleVoiceInput(autoSend: true, rearm: true);
      }
    }
  }

  final StringBuffer _pendingSpeechText = StringBuffer();

  void _queueSpeechFromText(String chunk, {required bool flush, int? turnId}) {
    final expectedTurnId = turnId ?? _voiceMachine.turnId;
    if (!_voiceMachine.isCurrentTurn(expectedTurnId)) return;
    _pendingSpeechText.write(chunk);
    final pending = _pendingSpeechText.toString();
    // Send complete phrases to Lua Nova as soon as the model streams them;
    // keep an unfinished phrase buffered to avoid choppy, token-sized speech.
    final boundary = RegExp(r'[.!?;:](?:["”’)]*)\s+');
    var consumed = 0;
    for (final match in boundary.allMatches(pending)) {
      final phrase = pending.substring(consumed, match.end).trim();
      if (phrase.isNotEmpty) {
        final speechEpoch = _voiceOutputEpoch;
        _voiceSpeechQueue = _voiceSpeechQueue.then((_) => _speakNetworkText(phrase, expectedEpoch: speechEpoch, expectedTurnId: expectedTurnId))
            .catchError((Object error) {
              if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Lua Nova: $error')),
              );
            });
      }
      consumed = match.end;
    }
    if (flush) {
      final tail = pending.substring(consumed).trim();
      if (tail.isNotEmpty) {
        final speechEpoch = _voiceOutputEpoch;
        _voiceSpeechQueue = _voiceSpeechQueue.then((_) => _speakNetworkText(tail, expectedEpoch: speechEpoch, expectedTurnId: expectedTurnId))
            .catchError((Object error) {
              if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Lua Nova: $error')),
              );
            });
      }
      _pendingSpeechText.clear();
    } else if (consumed > 0) {
      _pendingSpeechText
        ..clear()
        ..write(pending.substring(consumed));
    }
  }

  Future<void> _speakNetworkText(String text, {required int expectedEpoch, required int expectedTurnId}) async {
    if (expectedEpoch != _voiceOutputEpoch || !_voiceMachine.isCurrentTurn(expectedTurnId)) return;
    final clean = text
        .replaceAll(RegExp(r'```[\s\S]*?```'), ' ')
        .replaceAll(RegExp(r'[#*_>`]'), ' ')
        .replaceAll(RegExp(r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}]', unicode: true), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return;
    final outputEpoch = expectedEpoch;
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('${BlackChatService.serviceBaseUrl}/tts'),
      );
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'text': clean}));
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('Lua Nova HTTP ${response.statusCode}');
      }
      final bytes = Uint8List.fromList(await response.fold<List<int>>(<int>[], (buffer, chunk) { buffer.addAll(chunk); return buffer; }));
      if (bytes.isEmpty) throw const FormatException('Lua Nova retornou áudio vazio.');
      final isWave = bytes.length >= 12 &&
          bytes[0] == 0x52 && bytes[1] == 0x49 &&
          bytes[2] == 0x46 && bytes[3] == 0x46 &&
          bytes[8] == 0x57 && bytes[9] == 0x41 &&
          bytes[10] == 0x56 && bytes[11] == 0x45;
      final audioBytes = isWave ? bytes : _pcm16ToWav(bytes, sampleRate: 24000);
      // A newer microphone turn invalidates audio still being synthesized.
      if (outputEpoch != _voiceOutputEpoch || !_voiceMachine.isCurrentTurn(expectedTurnId)) return;
      _voiceMachine.markSpeaking(expectedTurnId);
      if (mounted) setState(() {});
      await _voicePlayer.stop();
      final playbackDone = _voicePlayer.onPlayerStateChanged.firstWhere(
        (state) => state == PlayerState.completed || state == PlayerState.stopped,
      ).timeout(
        Duration(milliseconds: ((audioBytes.length / 48000) * 1000).ceil() + 4000),
      );
      await _voicePlayer.play(BytesSource(audioBytes));
      if (outputEpoch == _voiceOutputEpoch && _voiceMachine.isCurrentTurn(expectedTurnId)) {
        await playbackDone;
        if (_voiceContinuous) {
          _voiceMachine.resumeListening(expectedTurnId);
          if (mounted) setState(() {});
        }
      }
    } finally {
      client.close(force: true);
    }
  }

  Uint8List _pcm16ToWav(Uint8List pcm, {required int sampleRate}) {
    final header = ByteData(44);
    final dataLength = pcm.length;
    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        header.setUint8(offset + i, value.codeUnitAt(i));
      }
    }
    ascii(0, 'RIFF');
    header.setUint32(4, 36 + dataLength, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, 1, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, sampleRate * 2, Endian.little);
    header.setUint16(32, 2, Endian.little);
    header.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    header.setUint32(40, dataLength, Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...pcm]);
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    if (_activeConversationId.isEmpty) _createConversationData();
    final activeIndex = _conversations.indexWhere((e) => e['id']?.toString() == _activeConversationId);
    if (activeIndex < 0) {
      _createConversationData();
    }
    final active = _conversations.firstWhere((e) => e['id']?.toString() == _activeConversationId);
    active['messages'] = List<Map<String, dynamic>>.from(_messages);
    active['title'] = _conversationTitle(_messages);
    active['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    _conversations.sort((a,b) => ((b['updatedAt'] as num?)?.toInt() ?? 0).compareTo((a['updatedAt'] as num?)?.toInt() ?? 0));
    await prefs.setString(_conversationStoreKey, jsonEncode({'activeId': _activeConversationId, 'conversations': _conversations}));
    // Mantém compatibilidade com a versão anterior do app.
    await prefs.setString(_historyKey, jsonEncode(_messages));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _voiceCommandSubscription?.cancel();
    _voiceSilenceTimer?.cancel();
    _voiceMaxTimer?.cancel();
    _voicePcmSubscription?.cancel();
    _recorder.dispose();
    _voicePlayer.dispose();
    _composer.dispose();
    _chatScroll.dispose();
    // Keep the agent alive when the chat view is disposed; resume from checkpoint after process death.
    super.dispose();
  }

  void _navigate(WorkspaceSection section) {
    setState(() { _section = section; _drawerOpen = false; });
  }

  Future<void> _newConversation() async {
    if (_running) await _stopAgent();
    setState(() { _createConversationData(); _attachments.clear(); _section = WorkspaceSection.chat; });
    await _persist();
  }

  Future<String> _extractAttachmentText(PlatformFile file) async {
    if (file.path == null || file.size > 20 * 1024 * 1024) {
      return '[' + file.name + ': arquivo sem caminho local ou acima de 20 MB; conteúdo não extraído]';
    }
    final bytes = await File(file.path!).readAsBytes();
    final ext = (file.extension ?? '').toLowerCase();
    if ({'png', 'jpg', 'jpeg', 'webp'}.contains(ext)) {
      final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
      try {
        final result = await recognizer.processImage(InputImage.fromFilePath(file.path!));
        return result.text.trim().isEmpty
            ? '[' + file.name + ': imagem sem texto reconhecível; o Nemotron desta VPS recebe somente texto]'
            : '[IMAGEM ' + file.name + ' — TEXTO EXTRAÍDO POR OCR]\n' + result.text;
      } finally { await recognizer.close(); }
    }
    if (ext == 'pdf') {
      final document = PdfDocument(inputBytes: bytes);
      try {
        final text = PdfTextExtractor(document).extractText();
        return '[PDF ' + file.name + ']\n' +
            (text.trim().isEmpty ? 'Nenhum texto extraível; PDF pode conter somente imagens.' : text);
      } finally { document.dispose(); }
    }
    const textExtensions = {
      'txt','md','markdown','csv','tsv','json','xml','yaml','yml','log',
      'html','htm','css','js','ts','dart','kt','java','py','sh','sql',
      'toml','ini','conf','env','diff','patch','rst'
    };
    if (textExtensions.contains(ext)) {
      return '[ARQUIVO ' + file.name + ']\n' + utf8.decode(bytes, allowMalformed: true);
    }
    if ({'docx','xlsx','pptx','odt'}.contains(ext)) {
      final archive = ZipDecoder().decodeBytes(bytes);
      final selected = archive.files.where((entry) => entry.isFile && (
        (ext == 'docx' && entry.name == 'word/document.xml') ||
        (ext == 'xlsx' && (entry.name == 'xl/sharedStrings.xml' || entry.name.startsWith('xl/worksheets/'))) ||
        (ext == 'pptx' && entry.name.startsWith('ppt/slides/slide') && entry.name.endsWith('.xml')) ||
        (ext == 'odt' && entry.name == 'content.xml')
      ));
      final chunks = <String>[];
      for (final entry in selected) {
        final raw = utf8.decode(List<int>.from(entry.content as List), allowMalformed: true);
        final plain = raw.replaceAll(RegExp(r'<[^>]+>'), ' ')
            .replaceAll('&amp;', '&').replaceAll('&lt;', '<')
            .replaceAll('&gt;', '>').replaceAll('&quot;', '"')
            .replaceAll(RegExp(r'\s+'), ' ').trim();
        if (plain.isNotEmpty) chunks.add(plain);
      }
      final extracted = chunks.join('\n');
      return '[DOCUMENTO ' + file.name + ']\n' +
          (extracted.isEmpty ? 'Não foi possível extrair texto.' : extracted);
    }
    return '[' + file.name + ': formato .' + ext + ' anexado, mas sem extrator textual nesta versão]';
  }

  Future<void> _send({bool speakResponse = false, String? promptOverride, int? voiceTurnId}) async {
    final prompt = (promptOverride ?? _composer.text).trim();
    if (prompt.isEmpty && _attachments.isEmpty) return;
    if (_running) {
      if (promptOverride != null) {
        _queuedVoicePrompt = prompt;
        _queuedVoiceTurnId = voiceTurnId;
      }
      return;
    }
    final files = List<PlatformFile>.from(_attachments);
    // Keep the prompt context bounded: resending the entire chat on every tool turn
    // makes inference progressively slower as the conversation grows.
    final conversationHistory = _messages.where((m) => m['role'] == 'user' || m['role'] == 'assistant')
      .map((m) {
        final content = m['content'].toString();
        return <String, String>{
          'role': m['role'].toString(),
          'content': content.length > 2400 ? content.substring(content.length - 2400) : content,
        };
      }).toList();
    final history = conversationHistory.length > 8
      ? conversationHistory.sublist(conversationHistory.length - 8)
      : conversationHistory;
    final attachmentTexts = <String>[];
    for (final file in files) {
      try {
        attachmentTexts.add(await _extractAttachmentText(file));
      } catch (error) {
        attachmentTexts.add('[' + file.name + ': falha ao extrair conteúdo: ' + error.toString() + ']');
      }
    }
    final request = prompt.isEmpty ? 'Analise os arquivos anexados.' : prompt;
    final allAttachmentText = attachmentTexts.join('\n\n');
    final boundedAttachmentText = allAttachmentText.length > 32000
        ? allAttachmentText.substring(0, 32000) : allAttachmentText;
    final agentPrompt = attachmentTexts.isEmpty ? request :
        request + '\n\nCONTEÚDO DOS ANEXOS EXTRAÍDO LOCALMENTE:\n' + boundedAttachmentText;
    setState(() {
      _messages.add({'role': 'user', 'content': request + (files.isEmpty ? '' : '\n\nAnexos: ${files.map((f) => f.name).join(', ')}')});
      _messages.add({'role': 'assistant', 'content': ''});
      _composer.clear();
      _attachments.clear();
      _running = true;
      _toolActivities.clear();
      _activity = 'PREPARANDO EXECUÇÃO';
    });
    await _persist();
    _scrollToEnd();
    var lastStreamPersist = DateTime.fromMillisecondsSinceEpoch(0);
    var lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);
    final liveResponse = StringBuffer();
    try {
      final result = await _agent.run(
        prompt: agentPrompt,
        executionMode: _executionMode,
        accessMode: _accessMode,
        history: history,
        images: const [],
        confirmDangerous: _confirmDangerous,
        onProgress: (value) {
          if (mounted) setState(() => _activity = value.toUpperCase());
        },
        onToolActivity: _onToolActivity,
        onTextChunk: (chunk) {
          if (!mounted || _messages.isEmpty) return;
          liveResponse.write(chunk);
          if (speakResponse) _queueSpeechFromText(chunk, flush: false, turnId: voiceTurnId);
          if (_activity != 'GERANDO RESPOSTA') _activity = 'GERANDO RESPOSTA';
          final now = DateTime.now();
          if (now.difference(lastUiUpdate) >= const Duration(milliseconds:50)) {
            lastUiUpdate = now;
            setState(() => _messages.last['content'] = liveResponse.toString());
            _scrollToEnd();
          }
          if (now.difference(lastStreamPersist) >= const Duration(seconds:1)) {
            lastStreamPersist = now;
            _persist();
          }
        },
        openAppFeature: _openFeature,
      );
      if (mounted) setState(() => _messages.last['content'] = result);
      if (speakResponse) {
        _queueSpeechFromText('', flush: true, turnId: voiceTurnId);
        await _voiceSpeechQueue;
        if (voiceTurnId != null) _voiceMachine.resumeListening(voiceTurnId);
      }
    } catch (error) {
      if (mounted) setState(() {
        final previous = _messages.isNotEmpty ? (_messages.last['content']?.toString() ?? '') : '';
        final failure = 'FALHA NA EXECUÇÃO\\n\\n$error';
        _messages.last['content'] = previous.trim().isEmpty
            ? failure
            : previous.contains(error.toString())
                ? previous
                : '$previous\\n\\n$failure';
      });
    } finally {
      if (voiceTurnId != null && _voiceMachine.isCurrentTurn(voiceTurnId) &&
          _voiceMachine.state == NetworkVoiceState.processing) {
        _voiceMachine.resumeListening(voiceTurnId);
      }
      if (mounted) setState(() { _running = false; _activity = 'SISTEMA PRONTO'; });
      await _persist();
      _scrollToEnd();
      final queuedPrompt = _queuedVoicePrompt;
      final queuedTurnId = _queuedVoiceTurnId;
      _queuedVoicePrompt = null;
      _queuedVoiceTurnId = null;
      if (queuedPrompt != null && queuedPrompt.trim().isNotEmpty && mounted) {
        Future<void>.microtask(() => _send(speakResponse: true, promptOverride: queuedPrompt, voiceTurnId: queuedTurnId));
      }
    }
  }

  Future<String> _openFeature(String feature) async => 'Ação $feature executada no fluxo do chat; nenhum painel separado será aberto.';
  void _onToolActivity(String name, String status, String? detail) {
    if (!mounted) return;
    setState(() {
      if (status == 'running') {
        _toolActivities.add({'name': name, 'status': status, 'detail': detail ?? '', 'time': DateTime.now().millisecondsSinceEpoch});
        if (_toolActivities.length > 12) _toolActivities.removeAt(0);
      } else {
        final index = _toolActivities.lastIndexWhere((item) => item['name'] == name && item['status'] == 'running');
        if (index >= 0) {
          _toolActivities[index]['status'] = status;
          _toolActivities[index]['detail'] = detail ?? '';
          _toolActivities[index]['finishedAt'] = DateTime.now().millisecondsSinceEpoch;
        } else {
          _toolActivities.add({'name': name, 'status': status, 'detail': detail ?? '', 'time': DateTime.now().millisecondsSinceEpoch, 'finishedAt': DateTime.now().millisecondsSinceEpoch});
        }
      }
    });
    _scrollToEnd();
  }

  String _formatToolReport(dynamic value) {
    if (value == null || value.toString().trim().isEmpty) return 'Nenhum detalhe foi retornado por esta etapa.';
    try { return const JsonEncoder.withIndent('  ').convert(jsonDecode(value.toString())); }
    catch (_) { return value.toString(); }
  }

  void _showToolActivityDetails(Map<String, dynamic> item) {
    final name = item['name']?.toString() ?? 'tool';
    final status = item['status']?.toString() ?? 'done';
    final raw = item['detail']?.toString() ?? '';
    dynamic report;
    try { report = raw.isEmpty ? null : jsonDecode(raw); } catch (_) { report = raw; }
    final data = report is Map ? Map<String, dynamic>.from(report) : <String, dynamic>{'result': report};
    final elapsed = item['finishedAt'] is int && item['time'] is int
        ? ((item['finishedAt'] as int) - (item['time'] as int)) / 1000 : null;
    final failed = status == 'failed';
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Row(children: [
          Icon(failed ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
              color: failed ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(child: Text(_toolActivityLabel(name), style: const TextStyle(fontSize: 16))),
        ]),
        content: SizedBox(width: double.maxFinite, child: SingleChildScrollView(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min,
          children: [
            Text(failed ? 'FALHA NA EXECUÇÃO' : status == 'running' ? 'EM ANDAMENTO' : 'EXECUÇÃO CONCLUÍDA',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold,
                    color: failed ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.primary)),
            if (elapsed != null) ...[
              const SizedBox(height: 5),
              Text('Duração: ${elapsed.toStringAsFixed(2)} s', style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 14),
            const Text('O QUE A IA ENVIOU', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: .8)),
            const SizedBox(height: 6),
            SelectableText(_formatToolReport(data['arguments']), style: const TextStyle(fontFamily: 'monospace', fontSize: 11, height: 1.45)),
            const SizedBox(height: 14),
            Text(failed ? 'ERRO RETORNADO' : 'RESULTADO DA EXECUÇÃO',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: .8,
                    color: failed ? Theme.of(context).colorScheme.error : Theme.of(context).colorScheme.onSurface)),
            const SizedBox(height: 6),
            SelectableText(_formatToolReport(data['result'] ?? data['rawResult']),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11, height: 1.45)),
          ],
        ))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('FECHAR')),
          TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: _formatToolReport(data))),
              child: const Text('COPIAR RELATÓRIO')),
        ],
      ),
    );
  }

  String _toolActivityLabel(String name) {
    if (name.startsWith('github_')) return 'GitHub · ' + name.replaceFirst('github_', '').replaceAll('_', ' ');
    if (name.startsWith('web_')) return name == 'web_search' ? 'Pesquisando na internet' : 'Lendo página da web';
    if (name.startsWith('ssh_')) return name == 'ssh_exec' ? 'Executando comando na VPS' : 'Consultando servidor';
    if (name == 'local_shell_exec') return 'Executando comando local';
    if (name.startsWith('phone_')) return 'Android · ' + name.replaceFirst('phone_', '').replaceAll('_', ' ');
    if (name.startsWith('memory_')) return 'Memória · ' + name.replaceFirst('memory_', '');
    if (name == 'agent_consult') return 'Consultando especialistas';
    if (name == 'agent_performance_report') return 'Analisando desempenho';
    if (name.startsWith('media_generate_')) return name == 'media_generate_image' ? 'Gerando imagem' : 'Gerando vídeo';
    if (name.contains('file') || name.contains('read') || name.contains('write')) return 'Trabalhando com arquivos';
    return name.replaceAll('_', ' ');
  }

  IconData _toolActivityIcon(String name) {
    if (name.startsWith('github_')) return Icons.code_rounded;
    if (name.startsWith('web_')) return Icons.travel_explore_rounded;
    if (name.startsWith('ssh_') || name == 'local_shell_exec') return Icons.terminal_rounded;
    if (name.startsWith('phone_')) return Icons.smartphone_rounded;
    if (name.startsWith('memory_')) return Icons.storage_rounded;
    if (name == 'agent_consult') return Icons.groups_2_outlined;
    if (name.startsWith('media_generate_')) return Icons.auto_awesome_outlined;
    if (name.contains('file') || name.contains('read') || name.contains('write')) return Icons.description_outlined;
    return Icons.extension_outlined;
  }

  Widget _activityTimeline() {
    if (_toolActivities.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final reduceMotion = !VoidDesignSystem.motion.value;
    return AnimatedSize(
      duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      child: Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final item in _toolActivities)
              AnimatedOpacity(
                duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 320),
                opacity: item['status'] == 'running' ? 1 : item['status'] == 'failed' ? .82 : .48,
                child: AnimatedContainer(
                  duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 260),
                  curve: Curves.easeOut,
                  margin: const EdgeInsets.only(bottom: 5),
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                  decoration: BoxDecoration(
                    color: colors.onSurface.withOpacity(item['status'] == 'running' ? .055 : .018),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.outline.withOpacity(item['status'] == 'running' ? .52 : .20)),
                  ),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _showToolActivityDetails(Map<String, dynamic>.from(item)),
                      child: Row(
                    children: [
                      SizedBox(
                        width: 15, height: 15,
                        child: item['status'] == 'running'
                          ? CircularProgressIndicator(strokeWidth: 1.5, color: colors.primary)
                          : Icon(item['status'] == 'failed' ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
                              size: 14, color: item['status'] == 'failed' ? colors.error : colors.secondary),
                      ),
                      const SizedBox(width: 8),
                      Icon(_toolActivityIcon(item['name'].toString()), size: 14, color: colors.onSurface.withOpacity(.72)),
                      const SizedBox(width: 7),
                      Expanded(child: Text(_toolActivityLabel(item['name'].toString()),
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(fontSize: 10.5, color: colors.onSurface.withOpacity(.82)))),
                      const SizedBox(width: 7),
                      Text(item['status'] == 'running' ? 'EM ANDAMENTO' : item['status'] == 'failed' ? 'FALHOU' : 'CONCLUÍDO',
                        style: theme.textTheme.labelSmall?.copyWith(fontSize: 8, letterSpacing: .55,
                          color: colors.onSurface.withOpacity(item['status'] == 'running' ? .62 : .42))),
                    ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _streamingCursor() {
    final theme = Theme.of(context);
    final reduceMotion = !VoidDesignSystem.motion.value;
    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (reduceMotion)
          Container(width: 6, height: 6, decoration: BoxDecoration(color: theme.colorScheme.primary, shape: BoxShape.circle))
        else
          TweenAnimationBuilder<double>(
            tween: Tween(begin: .25, end: 1),
            duration: const Duration(milliseconds: 850),
            curve: Curves.easeInOut,
            builder: (context, value, child) => Opacity(opacity: value, child: child),
            onEnd: () { if (mounted && _running) setState(() {}); },
            child: Container(width: 6, height: 6, decoration: BoxDecoration(color: theme.colorScheme.primary, shape: BoxShape.circle)),
          ),
        const SizedBox(width: 7),
        Text(_activity.toLowerCase().contains('raciocin') ? 'Pensando' : 'Gerando resposta',
          style: theme.textTheme.bodySmall?.copyWith(fontSize: 9, letterSpacing: .35)),
      ]),
    );
  }


  Future<bool> _confirmDangerous(String command) async {
    return await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: const Text('CONFIRMAR AÇÃO'),
      content: SelectableText('O agente solicitou executar a seguinte ação:\n\n$command\n\nDeseja permitir?'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('BLOQUEAR')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('PERMITIR')),
      ],
    )) ?? false;
  }

  Future<void> _stopAgent() async {
    await _agent.stop();
    if (mounted) setState(() { _running = false; _activity = 'EXECUÇÃO INTERROMPIDA'; });
    await _persist();
  }

  Future<void> _pickFiles() async {
    final result = await FilePicker.platform.pickFiles(allowMultiple: true, withData: false);
    if (result == null) return;
    setState(() => _attachments.addAll(result.files));
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScroll.hasClients) _chatScroll.animateTo(
        _chatScroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220), curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    drawer: _navigationDrawer(),
    body: SafeArea(
      child: Column(children: [
        _topBar(),
        Expanded(child: _section == WorkspaceSection.chat ? _chatView() : _sectionView()),
      ]),
    ),
  );

  Widget _topBar() => Container(
    height: 52, padding: const EdgeInsets.symmetric(horizontal: 12),
    decoration: BoxDecoration(color: Theme.of(context).colorScheme.surface, border: Border(bottom: BorderSide(color: Theme.of(context).colorScheme.outline))),
    child: Row(children: [
      Builder(builder: (context) => _squareControl(Icons.menu, 'Abrir menu', () => Scaffold.of(context).openDrawer())),
      const SizedBox(width: 8),
      Text(VoidDesignSystem.appName.value.split(RegExp(r'\s+')).first, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -.6)),
      if (VoidDesignSystem.appName.value.trim().split(RegExp(r'\s+')).length > 1) ...[
        const SizedBox(width: 4), Text(VoidDesignSystem.appName.value.trim().split(RegExp(r'\s+')).skip(1).join(' '), style: TextStyle(fontSize: 14, color: Color(0xFF929292), fontWeight: FontWeight.w500)),
      ],
      const Spacer(),
      _squareControl(Icons.add_comment_outlined, 'Nova tarefa', _newConversation),
      _squareControl(Icons.more_horiz, 'Mais ações', _showActions),
    ]),
  );

  Widget _squareControl(IconData icon, String tooltip, VoidCallback action) => IconButton(
    onPressed: action, tooltip: tooltip, icon: Icon(icon, size: 18, color: const Color(0xFFB5B5B5)),
    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
    padding: EdgeInsets.zero,
    style: IconButton.styleFrom(backgroundColor: Colors.transparent, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5))),
  );

  Widget _navigationDrawer() => Drawer(
    width: 276, backgroundColor: Theme.of(context).colorScheme.surface,
    child: SafeArea(child: Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 13, 12, 15), child: Row(children: [
        const Expanded(child: Text('NET work', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -.6))),
        _squareControl(Icons.search, 'Buscar conversas', _showConversationSearch),
        _squareControl(Icons.close, 'Fechar menu', () => Navigator.pop(context)),
      ])),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: SizedBox(width: double.infinity, height: 38,
        child: TextButton.icon(onPressed: () { Navigator.pop(context); _newConversation(); },
          icon: const Icon(Icons.edit_outlined, size: 15), label: const Align(alignment: Alignment.centerLeft, child: Text('Nova conversa', style: TextStyle(fontSize: 12))),
          style: TextButton.styleFrom(alignment: Alignment.centerLeft, foregroundColor: Theme.of(context).colorScheme.onSurface, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)))))),
      const Padding(padding: EdgeInsets.fromLTRB(18, 15, 12, 5), child: Align(alignment: Alignment.centerLeft, child: Text('CONVERSAS', style: TextStyle(fontSize: 10, color: Color(0xFF707070), fontWeight: FontWeight.w500)))),
      Expanded(child: ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        itemCount: _conversations.length,
        itemBuilder: (ctx, index) {
          final conv = _conversations[index];
          final id = conv['id']?.toString() ?? '';
          final selected = id == _activeConversationId;
          final title = conv['title']?.toString() ?? 'Conversa';
          return Padding(padding: const EdgeInsets.symmetric(vertical: 1), child: Row(children: [
            Expanded(child: TextButton(
              onPressed: () { Navigator.pop(context); if (id != _activeConversationId) _openConversation(id); },
              style: TextButton.styleFrom(alignment: Alignment.centerLeft, padding: const EdgeInsets.symmetric(horizontal: 9), backgroundColor: selected ? Theme.of(context).colorScheme.surfaceContainerHighest : Colors.transparent, foregroundColor: Theme.of(context).colorScheme.onSurface, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5))),
              child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11))),
            ),
            PopupMenuButton<String>(padding: EdgeInsets.zero, iconSize: 16, icon: const Icon(Icons.more_horiz, color: Color(0xFF777777)),
              onSelected: (value) { if (value == 'delete') _deleteConversation(id); },
              itemBuilder: (_) => const [PopupMenuItem(value: 'delete', child: Text('Excluir conversa'))]),
          ]));
        },
      )),
      const Divider(height: 1, color: Color(0xFF151515)),
      
      _navItem(Icons.settings_outlined, 'Personalizar', WorkspaceSection.settings),
      Padding(padding: const EdgeInsets.fromLTRB(18, 8, 18, 14), child: Row(children: [
        Container(width: 6, height: 6, decoration: BoxDecoration(color: _running ? VoidDesignSystem.neon : const Color(0xFF70BB91), shape: BoxShape.circle)),
        const SizedBox(width: 8),
        Expanded(child: Text(_running ? _activity : 'AGENTE DISPONÍVEL', maxLines: 1, overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 9, color: Color(0xFF777777), letterSpacing: .7))),
      ])),
    ])),
  );

Future<void> _deleteConversation(String id) async {
    final confirm = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Excluir conversa?'),
      content: const Text('Esta conversa será removida do histórico deste aparelho.'),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancelar')), FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Excluir'))],
    ));
    if (confirm != true) return;
    if (_running && id == _activeConversationId) await _stopAgent();
    setState(() {
      _conversations.removeWhere((e) => e['id']?.toString() == id);
      if (_activeConversationId == id) {
        _messages.clear();
        if (_conversations.isEmpty) _createConversationData();
        else {
          final next = _conversations.first;
          _activeConversationId = next['id'].toString();
          _messages.addAll((next['messages'] as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)));
        }
      }
    });
    await _persist();
  }

  void _showConversationSearch() {
    final controller = TextEditingController();
    showDialog<void>(context: context, builder: (dialogContext) => AlertDialog(
      title: const Text('Buscar conversas'),
      content: TextField(controller: controller, autofocus: true, decoration: const InputDecoration(hintText: 'Título ou mensagem no histórico')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('FECHAR')),
        FilledButton(onPressed: () {
          final query = controller.text.trim().toLowerCase();
          if (query.isEmpty) { Navigator.pop(dialogContext); return; }
          final found = _conversations.where((conv) {
            final title = conv['title']?.toString().toLowerCase() ?? '';
            final messages = conv['messages'] as List? ?? const [];
            return title.contains(query) || messages.any((m) => m is Map && m['role'] == 'user' && (m['content']?.toString().toLowerCase().contains(query) ?? false));
          }).toList();
          Navigator.pop(dialogContext);
          if (found.isNotEmpty) _openConversation(found.first['id'].toString());
          else ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Nenhuma conversa corresponde à busca.')));
        }, child: const Text('BUSCAR')),
      ],
    )).whenComplete(controller.dispose);
  }

  Widget _navGroup(String title, List<Widget> items) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Padding(padding: const EdgeInsets.fromLTRB(18, 22, 12, 6), child: Text(title, style: const TextStyle(fontSize: 10, color: Color(0xFF707070), fontWeight: FontWeight.w500))),
    ...items,
  ]);

  Widget _navItem(IconData icon, String label, WorkspaceSection section) {
    final selected = _section == section;
    return Padding(padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 1), child: SizedBox(height: 32, child: TextButton(
      style: TextButton.styleFrom(
        alignment: Alignment.centerLeft, padding: const EdgeInsets.symmetric(horizontal: 8),
        backgroundColor: selected ? const Color(0xFF1D1D1D) : Colors.transparent,
        foregroundColor: selected ? const Color(0xFFF7F7F7) : const Color(0xFFDBDBDB),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ),
      onPressed: () { Navigator.pop(context); _navigate(section); },
      child: Row(children: [
        Icon(icon, size: 15, color: selected ? VoidDesignSystem.neon : const Color(0xFF888888)),
        const SizedBox(width: 9), Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500))),
      ]),
    )));
  }

  Widget _chatView() => Column(children: [
    Expanded(child: _messages.isEmpty ? _emptyState() : ListView.builder(
      controller: _chatScroll, padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
      itemCount: _messages.length, itemBuilder: (context, index) => _messageTile(_messages[index]),
    )),
    if (_running) _activityStrip(),
    _composerPanel(),
  ]);

  Widget _emptyState() => Center(child: SingleChildScrollView(padding: const EdgeInsets.all(24), child: ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 560), child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('NET work', style: TextStyle(color: Theme.of(context).colorScheme.primary, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1.8)),
      const SizedBox(height: 18),
      Text('Como posso ajudar?', style: Theme.of(context).textTheme.headlineMedium?.copyWith(fontSize: 27, height: 1.12, fontWeight: FontWeight.w600, letterSpacing: -.8)),
      const SizedBox(height: 12),
      Text('Descreva o que precisa. O NETWORK pode planejar, executar ferramentas e verificar o resultado.', style: Theme.of(context).textTheme.bodyMedium?.copyWith(height: 1.55, fontSize: 12)),
      const SizedBox(height: 22),
      Wrap(spacing: 8, runSpacing: 8, children: [
        _promptChip(Icons.code, 'Criar um aplicativo'), _promptChip(Icons.bug_report_outlined, 'Investigar um erro'),
        _promptChip(Icons.dns_outlined, 'Administrar uma VPS'), _promptChip(Icons.web, 'Construir um site'),
      ]),
    ]),
  )));

  Widget _promptChip(IconData icon, String label) => ActionChip(
    onPressed: _running ? null : () { _composer.text = label; _send(); },
    avatar: Icon(icon, size: 14, color: Theme.of(context).colorScheme.onSurfaceVariant),
    label: Text(label, style: TextStyle(fontSize: 10.5, color: Theme.of(context).colorScheme.onSurface)),
    backgroundColor: Theme.of(context).colorScheme.surface, side: BorderSide(color: Theme.of(context).colorScheme.outline),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
  );

  Widget _messageTile(Map<String, dynamic> message) {
    final user = message['role'] == 'user';
    final content = message['content']?.toString() ?? '';
    if (user) return Padding(padding: const EdgeInsets.only(bottom: 12, top: 7), child: Align(
      alignment: Alignment.centerRight, child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 520),
        child: DecoratedBox(decoration: BoxDecoration(color: Theme.of(context).colorScheme.surface, borderRadius: BorderRadius.circular(11)),
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: SelectableText(content, style: TextStyle(fontSize: 12, height: 1.6, color: Theme.of(context).colorScheme.onSurface)))))));
    final isLatestAssistant = _messages.isNotEmpty && identical(_messages.last, message);
    return Padding(padding: const EdgeInsets.only(bottom: 18, top: 7), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(padding: const EdgeInsets.only(top: 1), child: Icon(Icons.auto_awesome_outlined, size: 15, color: Theme.of(context).colorScheme.primary)),
      const SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SelectionArea(child: GptMarkdown(content.isEmpty ? ' ' : content,
          styleSheet: const GptMarkdownStyleSheet(
            inlineCode: InlineCodeStyle(fontFamily: 'monospace'),
            codeBlock: CodeBlockStyle(borderRadius: Radius.circular(6), showCopyButton: true),
            table: TableStyle(cellPadding: EdgeInsets.all(7)),
          ))),
        if (isLatestAssistant && _toolActivities.isNotEmpty) _activityTimeline(),
        if (isLatestAssistant && _running) _streamingCursor(),
      ])),
    ]));
  }

  Widget _activityStrip() => Container(
    width: double.infinity, padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
    decoration: BoxDecoration(border: Border(top: BorderSide(color: Theme.of(context).colorScheme.outline))),
    child: Row(children: [
      SizedBox(width: 11, height: 11, child: CircularProgressIndicator(strokeWidth: 1.5, color: Theme.of(context).colorScheme.primary)),
      const SizedBox(width: 9),
      Expanded(child: Text(_activity, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 9, letterSpacing: .8))),
      TextButton(onPressed: _stopAgent, child: Text('PARAR', style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.primary, letterSpacing: .7))),
    ]),
  );

  Widget _liveVoiceStatus() {
    final state = _voiceMachine.state;
    final label = switch (state) {
      NetworkVoiceState.listening => 'Ouvindo você',
      NetworkVoiceState.processing => 'Processando sua fala',
      NetworkVoiceState.speaking => 'Lua Nova está falando',
      NetworkVoiceState.interrupted => 'Interrompendo resposta',
      NetworkVoiceState.idle => 'Chat ao vivo ativo',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Theme.of(context).colorScheme.outline),
        ),
        child: Row(children: [
          Icon(state == NetworkVoiceState.speaking ? Icons.graphic_eq : Icons.mic,
            size: 16, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          const Text('AO VIVO', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w800, letterSpacing: 1.1)),
          const SizedBox(width: 9),
          Expanded(child: Text(label, style: const TextStyle(fontSize: 10), maxLines: 1, overflow: TextOverflow.ellipsis)),
          TextButton(
            onPressed: _toggleVoiceInput,
            style: TextButton.styleFrom(minimumSize: Size.zero, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            child: const Text('ENCERRAR', style: TextStyle(fontSize: 9, letterSpacing: .5)),
          ),
        ]),
      ),
    );
  }

  Widget _composerPanel() => Container(
    width: double.infinity, padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
    color: Theme.of(context).colorScheme.surface,
    child: Column(children: [
      if (_voiceContinuous) _liveVoiceStatus(),
      if (_attachments.isNotEmpty) SizedBox(height: 34, child: ListView(scrollDirection: Axis.horizontal, children: _attachments.map((f) =>
        Padding(padding: const EdgeInsets.only(right: 6), child: InputChip(
          label: Text(f.name, style: const TextStyle(fontSize: 10)), onDeleted: () => setState(() => _attachments.remove(f)),
          backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest, side: BorderSide(color: Theme.of(context).colorScheme.outline),
        ))).toList())),
      Container(decoration: BoxDecoration(color: Theme.of(context).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(15), border: Border.all(color: Theme.of(context).colorScheme.outline)),
        child: Column(children: [
          TextField(controller: _composer, enabled: !_running, minLines: 1, maxLines: 5,
            style: TextStyle(fontSize: 12, height: 1.5, color: Theme.of(context).colorScheme.onSurface),
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(hintText: 'Faça qualquer coisa', border: InputBorder.none, enabledBorder: InputBorder.none, focusedBorder: InputBorder.none, fillColor: Colors.transparent, contentPadding: EdgeInsets.fromLTRB(13, 12, 13, 6))),
          Padding(padding: const EdgeInsets.fromLTRB(7, 0, 7, 6), child: Row(children: [
            _composerAction(Icons.add, 'Adicionar anexo', _running ? null : _pickFiles),
            _composerAction(_listening ? Icons.graphic_eq : Icons.mic_none, _voiceContinuous ? 'Encerrar chat ao vivo' : 'Iniciar chat ao vivo', _toggleVoiceInput),
            const Spacer(),
            SizedBox(width: 30, height: 30, child: FilledButton(
              onPressed: _running ? _stopAgent : _send,
              style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.primary, foregroundColor: Theme.of(context).colorScheme.onPrimary, padding: EdgeInsets.zero, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6))),
              child: Icon(_running ? Icons.stop_rounded : Icons.arrow_upward, size: 16))),
          ])),
      ])),
      const SizedBox(height: 5),
      Row(children: [
        _smallSelect(Icons.computer_outlined, _executionMode == 'automatic' ? 'Local' : _executionMode.toUpperCase(), _chooseExecutionMode),
        const Spacer(),
        _smallSelect(Icons.shield_outlined, _accessMode == 'full' ? 'Acesso total' : _accessMode == 'confirm' ? 'Perguntar sempre' : 'Somente leitura', _chooseAccessMode),
      ]),
      const SizedBox(height: 4),
      const Text('A IA pode cometer erros. Confira informações importantes.', style: TextStyle(fontSize: 9, color: Color(0xFF555555))),
    ]),
  );

  Widget _smallSelect(IconData icon, String label, VoidCallback action) => TextButton(
    onPressed: action, style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3), foregroundColor: const Color(0xFFBDBDBD), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, size: 13), const SizedBox(width: 5),
      ConstrainedBox(constraints: const BoxConstraints(maxWidth: 115), child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10))),
      const SizedBox(width: 3), const Icon(Icons.keyboard_arrow_down, size: 12, color: Color(0xFF777777)),
    ]),
  );

  Future<void> _chooseAccessMode() async {
    const modes = {'full':'Acesso total', 'confirm':'Perguntar sempre', 'readOnly':'Somente leitura'};
    final selected = await showModalBottomSheet<String>(context: context, backgroundColor: const Color(0xFF101010), builder: (c) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
      for (final entry in modes.entries)
        ListTile(title: Text(entry.value, style: const TextStyle(fontSize: 12)), trailing: _accessMode == entry.key ? const Icon(Icons.check, color: VoidDesignSystem.neon) : null, onTap: () => Navigator.pop(c, entry.key)),
    ])));
    if (selected == null || !mounted) return;
    setState(() => _accessMode = selected);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('network_agent_access_mode_v1', selected);
  }

  Widget _composerAction(IconData icon, String tooltip, VoidCallback? action) => IconButton(
    onPressed: action, tooltip: tooltip, icon: Icon(icon, size: 18, color: const Color(0xFFDDDDDD)),
    visualDensity: VisualDensity.compact,
  );

  Future<void> _chooseExecutionMode() async {
    const modes = {'automatic': 'Local', 'vps': 'VPS / SSH', 'github': 'GitHub', 'browser': 'Nuvem / navegador', 'plugins': 'Conectores'};
    final selected = await showModalBottomSheet<String>(context: context, backgroundColor: const Color(0xFF101010),
      builder: (context) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: modes.entries.map((entry) =>
        ListTile(title: Text(entry.value, style: const TextStyle(fontSize: 12)), trailing: _executionMode == entry.key ? const Icon(Icons.check, color: VoidDesignSystem.neon) : null,
          onTap: () => Navigator.pop(context, entry.key))).toList())));
    if (selected != null) setState(() => _executionMode = selected);
  }

  Future<void> _showActions() async {
    await showModalBottomSheet(context: context, backgroundColor: const Color(0xFF101010), builder: (context) => SafeArea(child: Column(
      mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: const Icon(Icons.add_comment), title: const Text('Nova tarefa'), onTap: () { Navigator.pop(context); _newConversation(); }),
        ListTile(leading: const Icon(Icons.delete_outline), title: const Text('Excluir conversa atual'), onTap: () { Navigator.pop(context); _deleteConversation(_activeConversationId); }),
        ListTile(leading: const Icon(Icons.tune), title: const Text('Personalizar'), onTap: () { Navigator.pop(context); _navigate(WorkspaceSection.settings); }),
      ],
    )));
  }



  Widget _sectionView() {
    switch (_section) {
      case WorkspaceSection.projects: return const ProjectsWorkspace();
      case WorkspaceSection.servers: return ServersWorkspace(manager: _ssh);
      case WorkspaceSection.terminal: return TerminalWorkspace(manager: _ssh);
      case WorkspaceSection.browser: return const BrowserWorkspace();
      case WorkspaceSection.memory: return const MemoryWorkspace();
      case WorkspaceSection.settings: return SettingsWorkspace(onModeChanged: (v) => setState(() => _executionMode = v), mode: _executionMode, onFloatingBubbleChanged: _setFloatingBubbleEnabled, onScreenReadingChanged: _setScreenReadingEnabled);
      case WorkspaceSection.connectors: return ConnectorsWorkspace(github: _github);
      case WorkspaceSection.agents: return const AgentsWorkspace();
      case WorkspaceSection.android: return const AndroidControlWorkspace();
      case WorkspaceSection.performance: return const AgentPerformanceWorkspace();
      case WorkspaceSection.aiSettings: return AiConfigurationWorkspace(ai: _ai);
      case WorkspaceSection.localTerminal: return const LocalTerminalWorkspace();
      case WorkspaceSection.tasks: return TaskStatusWorkspace(agent: _agent, running: _running, activity: _activity, onStop: _stopAgent);
      case WorkspaceSection.video: return const VideoGenerationWorkspace();
      case WorkspaceSection.focus: return const FocusWorkspace();
      case WorkspaceSection.chat: return _chatView();
    }
  }
}

class SectionFrame extends StatelessWidget {
  const SectionFrame({super.key, required this.kicker, required this.title, required this.description, required this.child});
  final String kicker, title, description;
  final Widget child;
  @override Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Padding(padding: const EdgeInsets.fromLTRB(20, 25, 20, 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(kicker, style: const TextStyle(fontSize: 9, color: VoidDesignSystem.neon, fontWeight: FontWeight.w900, letterSpacing: 2)),
      const SizedBox(height: 9), Text(title, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800, letterSpacing: -.8)),
      const SizedBox(height: 7), Text(description, style: const TextStyle(fontSize: 12, color: VoidDesignSystem.muted, height: 1.5)),
    ])),
    const Divider(height: 1),
    Expanded(child: child),
  ]);
}


class FocusWorkspace extends StatefulWidget {
  const FocusWorkspace({super.key});
  @override State<FocusWorkspace> createState() => _FocusWorkspaceState();
}
class _FocusWorkspaceState extends State<FocusWorkspace> {
  Timer? _timer;
  int _seconds = 25 * 60, _completed = 0;
  bool _running = false, _breakMode = false;
  static const _completedKey = 'network_focus_completed_v1';
  @override void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) setState(() => _completed = prefs.getInt(_completedKey) ?? 0);
  }
  String get _clock => '${(_seconds ~/ 60).toString().padLeft(2, '0')}:${(_seconds % 60).toString().padLeft(2, '0')}';
  void _start() {
    if (_running) return;
    setState(() => _running = true);
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) { timer.cancel(); return; }
      if (_seconds <= 1) {
        timer.cancel();
        setState(() { _running = false; _seconds = 0; });
        _finishSession();
      } else { setState(() => _seconds--); }
    });
  }
  Future<void> _finishSession() async {
    if (!_breakMode) {
      _completed++;
      await (await SharedPreferences.getInstance()).setInt(_completedKey, _completed);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_breakMode ? 'Pausa concluída. Hora de voltar!' : 'Sessão concluída. Faça uma pausa!')));
  }
  void _pause() { _timer?.cancel(); setState(() => _running = false); }
  void _reset() { _timer?.cancel(); setState(() { _running = false; _breakMode = false; _seconds = 25 * 60; }); }
  void _setMode(bool pause) {
    _timer?.cancel();
    setState(() { _running = false; _breakMode = pause; _seconds = (pause ? 5 : 25) * 60; });
  }
  @override void dispose() { _timer?.cancel(); super.dispose(); }
  @override Widget build(BuildContext context) => SectionFrame(
    kicker: 'PRODUCTIVITY / FOCUS', title: 'Foco e produtividade',
    description: 'Ciclos de concentração e pausa que funcionam localmente, sem conta ou serviço externo.',
    child: Center(child: SingleChildScrollView(padding: const EdgeInsets.all(22), child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420), child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 5), decoration: BoxDecoration(color: const Color(0xFF101010), border: Border.all(color: const Color(0xFF252525)), borderRadius: BorderRadius.circular(9)),
          child: Row(children: [
            Expanded(child: TextButton(onPressed: _running ? null : () => _setMode(false), child: Text('FOCO 25 MIN', style: TextStyle(fontSize: 10, color: !_breakMode ? VoidDesignSystem.neon : const Color(0xFF929292))))),
            Expanded(child: TextButton(onPressed: _running ? null : () => _setMode(true), child: Text('PAUSA 5 MIN', style: TextStyle(fontSize: 10, color: _breakMode ? VoidDesignSystem.neon : const Color(0xFF929292))))),
          ])),
        const SizedBox(height: 34),
        SizedBox(width: 230, height: 230, child: Stack(alignment: Alignment.center, children: [
          SizedBox.expand(child: CircularProgressIndicator(value: _seconds / ((_breakMode ? 5 : 25) * 60), strokeWidth: 7, backgroundColor: const Color(0xFF252525), color: VoidDesignSystem.neon)),
          Column(mainAxisSize: MainAxisSize.min, children: [
            Text(_clock, style: const TextStyle(fontSize: 49, fontWeight: FontWeight.w300)),
            const SizedBox(height: 5), Text(_breakMode ? 'PAUSA' : 'CONCENTRAÇÃO', style: const TextStyle(fontSize: 9, letterSpacing: 2, color: Color(0xFF929292))),
          ]),
        ])),
        const SizedBox(height: 28),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          OutlinedButton.icon(onPressed: _reset, icon: const Icon(Icons.refresh, size: 16), label: const Text('REINICIAR')),
          const SizedBox(width: 10),
          FilledButton.icon(onPressed: _running ? _pause : _start, icon: Icon(_running ? Icons.pause : Icons.play_arrow, size: 17), label: Text(_running ? 'PAUSAR' : 'INICIAR')),
        ]),
        const SizedBox(height: 24),
        Text('$_completed sessões de foco concluídas', style: const TextStyle(fontSize: 11, color: Color(0xFF929292))),
      ]),
    ))),
  );
}

class ProjectsWorkspace extends StatefulWidget {
  const ProjectsWorkspace({super.key});
  @override State<ProjectsWorkspace> createState() => _ProjectsWorkspaceState();
}
class _ProjectsWorkspaceState extends State<ProjectsWorkspace> {
  List<Directory> _projects = [];
  bool _loading = true;
  @override void initState() { super.initState(); _refresh(); }
  Future<Directory> _root() async {
    final docs = await getApplicationDocumentsDirectory();
    final root = Directory('${docs.path}/NETWORK/Projects');
    if (!await root.exists()) await root.create(recursive: true);
    return root;
  }
  Future<void> _refresh() async {
    final root = await _root();
    final items = root.listSync().whereType<Directory>().toList();
    if (mounted) setState(() { _projects = items; _loading = false; });
  }
  Future<void> _create() async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: const Text('Novo projeto'), content: TextField(controller: controller, autofocus: true, decoration: const InputDecoration(hintText: 'Nome do projeto')),
      actions: [TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')), FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Criar'))]));
    final name = controller.text.trim().replaceAll(RegExp(r'[^a-zA-Z0-9 _-]'), '').replaceAll(' ', '_');
    controller.dispose();
    if (ok == true && name.isNotEmpty) { final root = await _root(); await Directory('${root.path}/$name').create(recursive: true); await _refresh(); }
  }
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'WORKSPACE / FILE SYSTEM', title: 'Projetos', description: 'Diretórios de trabalho locais do NETWORK.', child: _loading ? const Center(child: CircularProgressIndicator()) : Column(children: [
    Padding(padding: const EdgeInsets.all(16), child: Row(children: [
      Text('${_projects.length} PROJETOS', style: const TextStyle(fontSize: 9, color: VoidDesignSystem.muted, letterSpacing: 1.4)),
      const Spacer(), FilledButton.icon(onPressed: _create, icon: const Icon(Icons.create_new_folder_outlined, size: 16), label: const Text('NOVO PROJETO', style: TextStyle(fontSize: 9))),
    ])),
    Expanded(child: _projects.isEmpty ? const Center(child: Text('Nenhum projeto criado.', style: TextStyle(color: VoidDesignSystem.muted))) : ListView.separated(
      itemCount: _projects.length, separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (c, i) => ListTile(leading: const Icon(Icons.folder_outlined, color: VoidDesignSystem.neon),
        title: Text(_projects[i].path.split('/').last, style: const TextStyle(fontSize: 12)),
        subtitle: Text(_projects[i].path, style: const TextStyle(fontSize: 9, color: VoidDesignSystem.muted)),
        trailing: IconButton(icon: const Icon(Icons.delete_outline, size: 18), onPressed: () async { await _projects[i].delete(recursive: true); await _refresh(); })),
    )),
  ]));
}

class ServersWorkspace extends StatefulWidget {
  const ServersWorkspace({super.key, required this.manager});
  final SshManager manager;
  @override State<ServersWorkspace> createState() => _ServersWorkspaceState();
}
class _ServersWorkspaceState extends State<ServersWorkspace> {
  List<VpsTarget> _targets = [];
  bool _busy = false;
  @override void initState() { super.initState(); _refresh(); }
  Future<void> _refresh() async { final list = await widget.manager.targets(); if (mounted) setState(() => _targets = list); }
  Future<void> _add() async {
    final name = TextEditingController(), host = TextEditingController(), user = TextEditingController(), pass = TextEditingController(), key = TextEditingController();
    final port = TextEditingController(text: '22');
    final ok = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: const Text('Cadastrar servidor'),
      content: SingleChildScrollView(child: Column(children: [
        TextField(controller: name, decoration: const InputDecoration(labelText: 'Identificador (vpsb1)')),
        TextField(controller: host, decoration: const InputDecoration(labelText: 'Host ou IPv6')),
        TextField(controller: user, decoration: const InputDecoration(labelText: 'Usuário SSH')),
        TextField(controller: port, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Porta')),
        TextField(controller: pass, obscureText: true, decoration: const InputDecoration(labelText: 'Senha (opcional)')),
        TextField(controller: key, minLines: 2, maxLines: 4, decoration: const InputDecoration(labelText: 'Chave privada (opcional)')),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')), FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Salvar'))]));
    if (ok == true && name.text.trim().isNotEmpty && host.text.trim().isNotEmpty && user.text.trim().isNotEmpty) {
      await widget.manager.saveTarget(VpsTarget(name: name.text.trim(), host: host.text.trim(), username: user.text.trim(), port: int.tryParse(port.text) ?? 22), password: pass.text, privateKey: key.text);
      await _refresh();
    }
    for (final c in [name, host, user, pass, key, port]) { c.dispose(); }
  }
  Future<void> _connect(String name) async {
    setState(() => _busy = true);
    try { final msg = await widget.manager.connect(name); if (mounted) _notice(msg); }
    catch (e) { if (mounted) _notice('Falha SSH: $e'); }
    finally { if (mounted) setState(() => _busy = false); await _refresh(); }
  }
  void _notice(String value) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(value)));
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'INFRASTRUCTURE / SSH', title: 'Servidores', description: 'Gerencie destinos SSH e conexões ativas.', child: Column(children: [
    Padding(padding: const EdgeInsets.all(16), child: Row(children: [
      Text('${_targets.length} DESTINOS', style: const TextStyle(fontSize: 9, color: VoidDesignSystem.muted, letterSpacing: 1.4)),
      const Spacer(), FilledButton.icon(onPressed: _add, icon: const Icon(Icons.add, size: 16), label: const Text('ADICIONAR', style: TextStyle(fontSize: 9))),
    ])),
    if (_busy) const LinearProgressIndicator(),
    Expanded(child: _targets.isEmpty ? const Center(child: Text('Nenhum servidor cadastrado.', style: TextStyle(color: VoidDesignSystem.muted))) : ListView.separated(
      itemCount: _targets.length, separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (c, i) {
        final t = _targets[i]; final active = widget.manager.connected.contains(t.name);
        return ListTile(
          leading: Icon(Icons.dns_outlined, color: active ? const Color(0xFF78B58A) : VoidDesignSystem.muted),
          title: Text(t.name, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
          subtitle: Text('${t.username}@${t.host}:${t.port}', style: const TextStyle(fontSize: 10, color: VoidDesignSystem.muted)),
          trailing: PopupMenuButton<String>(onSelected: (v) async {
            if (v == 'connect') await _connect(t.name);
            if (v == 'disconnect') { await widget.manager.disconnect(t.name); await _refresh(); }
            if (v == 'remove') { await widget.manager.removeTarget(t.name); await _refresh(); }
          }, itemBuilder: (_) => [
            if (!active) const PopupMenuItem(value: 'connect', child: Text('Conectar')),
            if (active) const PopupMenuItem(value: 'disconnect', child: Text('Desconectar')),
            const PopupMenuItem(value: 'remove', child: Text('Remover')),
          ]),
        );
      },
    )),
  ]));
}

class TerminalWorkspace extends StatefulWidget {
  const TerminalWorkspace({super.key, required this.manager});
  final SshManager manager;
  @override State<TerminalWorkspace> createState() => _TerminalWorkspaceState();
}
class _TerminalWorkspaceState extends State<TerminalWorkspace> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  List<VpsTarget> _targets = [];
  String? _selected;
  String _output = 'NETWORK REMOTE TERMINAL\nSelecione um servidor conectado.\n';
  StreamSubscription<String>? _out, _err;
  bool _busy = false;
  @override void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    _targets = await widget.manager.targets();
    _selected ??= widget.manager.connected.isNotEmpty ? widget.manager.connected.first : (_targets.isNotEmpty ? _targets.first.name : null);
    if (mounted) setState(() {});
  }
  void _append(String value) {
    if (!mounted) return;
    setState(() => _output += value);
    WidgetsBinding.instance.addPostFrameCallback((_) { if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent); });
  }
  Future<void> _connect() async {
    final name = _selected; if (name == null) return;
    setState(() => _busy = true);
    try {
      if (!widget.manager.connected.contains(name)) _append('${await widget.manager.connect(name)}\n');
      await widget.manager.openShell(name);
      await _out?.cancel(); await _err?.cancel();
      _out = widget.manager.shellStdout(name).listen(_append);
      _err = widget.manager.shellStderr(name).listen((s) => _append(s));
      _append('Shell pronto: $name\n');
    } catch (e) { _append('ERRO: $e\n'); }
    finally { if (mounted) setState(() => _busy = false); }
  }
  Future<void> _send() async {
    final value = _input.text, name = _selected;
    if (value.isEmpty || name == null || _busy) return;
    if (!widget.manager.hasShell(name)) { _append('Abra a sessão SSH primeiro.\n'); return; }
    widget.manager.writeShell(name, '$value\n'); _input.clear();
  }
  @override void dispose() { _out?.cancel(); _err?.cancel(); _input.dispose(); _scroll.dispose(); super.dispose(); }
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'REMOTE OPERATIONS / LIVE SHELL', title: 'Terminal', description: 'Sessão SSH interativa com saída em tempo real.', child: Padding(padding: const EdgeInsets.all(14), child: Column(children: [
    Row(children: [
      Expanded(child: DropdownButtonFormField<String>(value: _targets.any((t) => t.name == _selected) ? _selected : null,
        decoration: const InputDecoration(labelText: 'Servidor'), items: _targets.map((t) => DropdownMenuItem(value: t.name, child: Text(t.name))).toList(),
        onChanged: (v) => setState(() => _selected = v))),
      const SizedBox(width: 8), IconButton(onPressed: _load, icon: const Icon(Icons.refresh)),
      FilledButton(onPressed: _busy ? null : _connect, child: const Text('CONECTAR')),
    ]),
    const SizedBox(height: 12),
    Expanded(child: Container(width: double.infinity, padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: const Color(0xFF050505), border: Border.all(color: VoidDesignSystem.line), borderRadius: BorderRadius.circular(8)),
      child: SingleChildScrollView(controller: _scroll, child: SelectableText(_output, style: const TextStyle(fontFamily: 'monospace', fontSize: 11, height: 1.5))))),
    const SizedBox(height: 9),
    Row(children: [
      Expanded(child: TextField(controller: _input, enabled: !_busy, onSubmitted: (_) => _send(), style: const TextStyle(fontFamily: 'monospace', fontSize: 12), decoration: const InputDecoration(hintText: 'Comando SSH...'))),
      const SizedBox(width: 7), IconButton.filled(onPressed: _send, icon: const Icon(Icons.arrow_upward)),
    ]),
  ])));
}

class BrowserWorkspace extends StatefulWidget {
  const BrowserWorkspace({super.key});
  @override State<BrowserWorkspace> createState() => _BrowserWorkspaceState();
}
class _BrowserWorkspaceState extends State<BrowserWorkspace> {
  final TextEditingController _address = TextEditingController();
  final List<String> _recent = [];
  bool _opening = false;
  Future<void> _open([String? value]) async {
    var raw = (value ?? _address.text).trim();
    if (raw.isEmpty) return;
    if (!raw.contains('://')) raw = raw.contains(' ') ? 'https://www.google.com/search?q='+Uri.encodeQueryComponent(raw) : 'https://'+raw;
    final uri = Uri.tryParse(raw);
    if (uri == null || !{'http','https'}.contains(uri.scheme)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Endereço inválido.')));
      return;
    }
    setState(() => _opening = true);
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) throw StateError('Nenhum navegador disponível para abrir o endereço.');
      _address.text = uri.toString();
      setState(() { _recent.remove(uri.toString()); _recent.insert(0, uri.toString()); if (_recent.length > 12) _recent.removeLast(); });
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Navegador: $e')));
    } finally { if (mounted) setState(() => _opening = false); }
  }
  @override void dispose() { _address.dispose(); super.dispose(); }
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'WEB / RESEARCH', title: 'Navegador', description: 'Abra páginas e pesquisas no navegador instalado no Android.', child: Column(children: [
    Padding(padding: const EdgeInsets.all(15), child: Container(
      decoration: BoxDecoration(color: VoidDesignSystem.panel, borderRadius: BorderRadius.circular(9), border: Border.all(color: VoidDesignSystem.line)),
      child: Row(children: [
        const Padding(padding: EdgeInsets.only(left: 12), child: Icon(Icons.lock_outline, size: 16, color: VoidDesignSystem.muted)),
        Expanded(child: TextField(controller: _address, onSubmitted: (_) => _open(), decoration: const InputDecoration(hintText: 'URL ou pesquisa...', border: InputBorder.none, fillColor: Colors.transparent))),
        IconButton(onPressed: _opening ? null : _open, icon: Icon(Icons.arrow_forward, color: VoidDesignSystem.neon)),
      ]),
    )),
    Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: Row(children: [
      const Text('ACESSO RÁPIDO', style: TextStyle(fontSize: 9, color: VoidDesignSystem.muted, letterSpacing: 1.5)),
      const Spacer(), if (_opening) const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.5)),
    ])),
    const SizedBox(height: 8),
    Wrap(spacing: 8, runSpacing: 8, children: [
      _BrowserShortcut(label: 'Google', url: 'https://www.google.com', onOpen: _open),
      _BrowserShortcut(label: 'GitHub', url: 'https://github.com', onOpen: _open),
      _BrowserShortcut(label: 'Documentação Flutter', url: 'https://docs.flutter.dev', onOpen: _open),
    ]),
    const Divider(height: 28),
    const Padding(padding: EdgeInsets.symmetric(horizontal: 16), child: Align(alignment: Alignment.centerLeft, child: Text('RECENTES', style: TextStyle(fontSize: 9, color: VoidDesignSystem.muted, letterSpacing: 1.5)))),
    Expanded(child: _recent.isEmpty ? const Center(child: Text('Nenhuma página aberta nesta sessão.', style: TextStyle(fontSize: 12, color: VoidDesignSystem.muted))) : ListView.builder(
      itemCount: _recent.length,
      itemBuilder: (c,i) => ListTile(leading: const Icon(Icons.language, size: 18, color: VoidDesignSystem.muted),
        title: Text(_recent[i], maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
        onTap: () => _open(_recent[i])),
    )),
  ]));
}
class _BrowserShortcut extends StatelessWidget {
  const _BrowserShortcut({required this.label, required this.url, required this.onOpen});
  final String label, url; final ValueChanged<String> onOpen;
  @override Widget build(BuildContext context) => ActionChip(
    onPressed: () => onOpen(url), label: Text(label, style: const TextStyle(fontSize: 11)),
    backgroundColor: VoidDesignSystem.panel, side: const BorderSide(color: VoidDesignSystem.line),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
  );
}

class MemoryWorkspace extends StatefulWidget {
  const MemoryWorkspace({super.key});
  @override State<MemoryWorkspace> createState() => _MemoryWorkspaceState();
}
class _MemoryWorkspaceState extends State<MemoryWorkspace> {
  final TextEditingController _note = TextEditingController();
  List<File> _files = [];
  Future<Directory> _root() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/NETWORK/Memory');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }
  Future<void> _refresh() async { final d = await _root(); if (mounted) setState(() => _files = d.listSync().whereType<File>().toList()); }
  Future<void> _save() async {
    if (_note.text.trim().isEmpty) return;
    final d = await _root(); await File('${d.path}/${DateTime.now().millisecondsSinceEpoch}.txt').writeAsString(_note.text.trim());
    _note.clear(); await _refresh();
  }
  @override void initState() { super.initState(); _refresh(); }
  @override void dispose() { _note.dispose(); super.dispose(); }
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'LOCAL CONTEXT / NOTES', title: 'Memória', description: 'Notas persistentes armazenadas neste aparelho.', child: Column(children: [
    Padding(padding: const EdgeInsets.all(15), child: Column(children: [
      TextField(controller: _note, minLines: 2, maxLines: 4, decoration: const InputDecoration(hintText: 'Registrar decisão, contexto ou lembrete...')),
      const SizedBox(height: 8), Align(alignment: Alignment.centerRight, child: FilledButton(onPressed: _save, child: const Text('SALVAR NOTA'))),
    ])),
    const Divider(height: 1),
    Expanded(child: _files.isEmpty ? const Center(child: Text('Nenhuma nota salva.', style: TextStyle(color: VoidDesignSystem.muted))) : ListView.builder(
      itemCount: _files.length, itemBuilder: (c, i) => FutureBuilder<String>(future: _files[i].readAsString(), builder: (c, s) =>
        ListTile(title: Text(_files[i].path.split('/').last, style: const TextStyle(fontSize: 11)), subtitle: Text(s.data ?? '', maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, color: VoidDesignSystem.muted)),
          trailing: IconButton(icon: const Icon(Icons.delete_outline), onPressed: () async { await _files[i].delete(); await _refresh(); }))),
    )),
  ]));
}

class SettingsWorkspace extends StatefulWidget {
  const SettingsWorkspace({super.key, required this.mode, required this.onModeChanged, required this.onFloatingBubbleChanged, required this.onScreenReadingChanged});
  final String mode;
  final ValueChanged<String> onModeChanged;
  final Future<void> Function(bool) onFloatingBubbleChanged;
  final Future<void> Function(bool) onScreenReadingChanged;
  @override State<SettingsWorkspace> createState() => _SettingsWorkspaceState();
}
class _SettingsWorkspaceState extends State<SettingsWorkspace> {
  late final TextEditingController _appName = TextEditingController(text: 'NET work');
  bool _loading = true, _saving = false, _multiWindowEnabled = false, _floatingBubbleEnabled = true, _screenReadingEnabled = true;
  static const _appearanceKey = 'network_void_appearance_v1';
  static const _multiWindowKey = 'network_multi_window_mode_v1';
  static const _floatingBubbleKey = 'network_floating_bubble_enabled_v1';
  static const _screenReadingKey = 'network_screen_reading_enabled_v1';
  static const _colors = [VoidDesignSystem.neon, Color(0xFFE4E4E4), Color(0xFF8790A0), Color(0xFFC5A779)];
  @override void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    _multiWindowEnabled = prefs.getBool(_multiWindowKey) ?? false;
    _floatingBubbleEnabled = prefs.getBool(_floatingBubbleKey) ?? true;
    _screenReadingEnabled = prefs.getBool(_screenReadingKey) ?? true;
    final raw = prefs.getString(_appearanceKey);
    if (raw != null) {
      try {
        final data = Map<String,dynamic>.from(jsonDecode(raw) as Map);
        _appName.text = data['appName']?.toString() ?? 'NET work';
        VoidDesignSystem.appName.value = _appName.text;
        final color = int.tryParse(data['accent']?.toString() ?? '');
        if (color != null) VoidDesignSystem.accent.value = color == 0xFFD63A42 || color == 0xFFE53935 ? VoidDesignSystem.neon : Color(color);
        final skin = data['skin']?.toString();
        if (['void','graphite','light'].contains(skin)) VoidDesignSystem.skin.value = skin!; else if (skin == 'red') VoidDesignSystem.skin.value = 'void';
        VoidDesignSystem.motion.value = data['motion'] != false;
      } catch (_) {}
    }
    if (mounted) setState(() => _loading = false);
  }
  Future<void> _saveAppearance() async {
    VoidDesignSystem.appName.value = _appName.text.trim().isEmpty ? 'NET work' : _appName.text.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_appearanceKey, jsonEncode({
      'appName': _appName.text.trim().isEmpty ? 'NET work' : _appName.text.trim(),
      'accent': VoidDesignSystem.accent.value.value,
      'skin': VoidDesignSystem.skin.value,
      'motion': VoidDesignSystem.motion.value,
    }));
  }
  Future<void> _setMultiWindowEnabled(bool enabled) async {
    setState(() => _multiWindowEnabled = enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_multiWindowKey, enabled);
  }
  Future<void> _setFloatingBubbleEnabled(bool enabled) async {
    setState(() => _floatingBubbleEnabled = enabled);
    try {
      await widget.onFloatingBubbleChanged(enabled);
    } catch (_) {
      if (mounted) setState(() => _floatingBubbleEnabled = false);
    }
  }
  Future<void> _setScreenReadingEnabled(bool enabled) async {
    setState(() => _screenReadingEnabled = enabled);
    try {
      await widget.onScreenReadingChanged(enabled);
    } catch (_) {
      if (mounted) setState(() => _screenReadingEnabled = false);
    }
  }
  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await _saveAppearance();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Configurações salvas com segurança.')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Falha ao salvar: $e')));
    } finally { if (mounted) setState(() => _saving = false); }
  }
  @override void dispose() { _appName.dispose(); super.dispose(); }

  Widget _sectionTitle(String title, String number) => Padding(
    padding: const EdgeInsets.only(bottom: 13),
    child: Row(children: [
      Text(title, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.onSurface)), 
      const Spacer(), Text(number, style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.onSurfaceVariant, fontFamily: 'monospace')),
    ]),
  );
  Widget _fieldLabel(String value) => Padding(padding: const EdgeInsets.only(top: 12, bottom: 6), child: Text(value, style: TextStyle(fontSize: 10, color: Theme.of(context).colorScheme.onSurfaceVariant)));
  Widget _palette(String id, String label, Color color) => Expanded(child: InkWell(
    onTap: () { setState(() => VoidDesignSystem.skin.value = id); _saveAppearance(); },
    borderRadius: BorderRadius.circular(6),
    child: Container(height: 61, padding: const EdgeInsets.all(7), decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface, border: Border.all(color: VoidDesignSystem.skin.value == id ? VoidDesignSystem.accent.value : Theme.of(context).colorScheme.outline), borderRadius: BorderRadius.circular(6)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Container(height: 25, width: double.infinity, decoration: BoxDecoration(color: color, border: Border.all(color: const Color(0xFF292929)), borderRadius: BorderRadius.circular(3))),
        Text(label, style: TextStyle(fontSize: 9, color: Theme.of(context).colorScheme.onSurface)),
      ]),
    ),
  ));
  @override Widget build(BuildContext context) => _loading ? const Center(child: CircularProgressIndicator()) : Column(children: [
    Padding(padding: const EdgeInsets.fromLTRB(20, 20, 20, 14), child: Row(children: [
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('NET WORK', style: TextStyle(fontSize: 9, color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w700, letterSpacing: 1.7)),
        const SizedBox(height: 5), const Text('Personalizar', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      ])),
      IconButton(onPressed: _save, icon: const Icon(Icons.check, size: 18), tooltip: 'Salvar configurações'),
    ])),
    const Divider(height: 1),
    Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(22, 4, 22, 24), children: [
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Identidade', '01'),
        _fieldLabel('Nome do app'),
        TextField(controller: _appName, maxLength: 24, onChanged: (v) => VoidDesignSystem.appName.value = v.trim().isEmpty ? 'NET work' : v.trim(), decoration: const InputDecoration(counterText: '', hintText: 'NET work')),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Aparência', '02'),
        Row(children: [
          _palette('void', 'VOID', Colors.black), const SizedBox(width: 8),
          _palette('graphite', 'Graphite', const Color(0xFF202020)), const SizedBox(width: 8),
          _palette('light', 'Claro', const Color(0xFFF5F5F5)),
        ]),
        _fieldLabel('Cor de destaque'),
        Wrap(spacing: 15, children: _colors.map((color) => InkWell(
          onTap: () { setState(() => VoidDesignSystem.accent.value = color); _saveAppearance(); },
          child: Container(width: 20, height: 20, decoration: BoxDecoration(color: color, shape: BoxShape.circle,
            border: Border.all(color: VoidDesignSystem.accent.value == color ? Colors.white : Colors.transparent, width: 2))),
        )).toList()),
        const SizedBox(height: 15),
        OutlinedButton.icon(onPressed: () async {
          final selected = await showDialog<Color>(context: context, builder: (c) => AlertDialog(
            title: const Text('Escolher cor'), content: Wrap(spacing: 12, runSpacing: 12, children: _colors.map((color) => InkWell(
              onTap: () => Navigator.pop(c, color), child: Container(width: 34, height: 34, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
            )).toList()),
          ));
          if (selected != null) { setState(() => VoidDesignSystem.accent.value = selected); _saveAppearance(); }
        }, icon: const Icon(Icons.color_lens_outlined, size: 15), label: const Text('Escolher cor')),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Movimento', '03'),
        SwitchListTile.adaptive(contentPadding: EdgeInsets.zero, title: const Text('Animações', style: TextStyle(fontSize: 11)),
          subtitle: const Text('Transições sutis na interface', style: TextStyle(fontSize: 9, color: Color(0xFF777777))),
          value: VoidDesignSystem.motion.value, onChanged: (v) { setState(() => VoidDesignSystem.motion.value = v); _saveAppearance(); }),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Ambiente padrão', '04'),
        ...{'automatic': 'Local', 'vps': 'VPS / SSH', 'github': 'GitHub', 'browser': 'Nuvem / navegador', 'plugins': 'Conectores'}.entries.map((e) => RadioListTile<String>(
          value: e.key, groupValue: widget.mode, onChanged: (v) { if (v != null) widget.onModeChanged(v); },
          title: Text(e.value, style: const TextStyle(fontSize: 11)), activeColor: VoidDesignSystem.accent.value, contentPadding: EdgeInsets.zero,
        )),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Assistente flutuante', '05'),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Exibir bolinha flutuante', style: TextStyle(fontSize: 11)),
          subtitle: const Text('Mostra ou oculta a bolinha do NETWORK sobre outros aplicativos. Não altera a abertura de apps em janelas flutuantes.', style: TextStyle(fontSize: 9, color: Color(0xFF777777))),
          value: _floatingBubbleEnabled,
          onChanged: _setFloatingBubbleEnabled,
        ),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Leitura da tela', '06'),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Permitir leitura de tela (OCR)', style: TextStyle(fontSize: 11)),
          subtitle: const Text('Autoriza a captura do Android para reconhecer textos quando a Acessibilidade não consegue ler. O indicador/notificação do Android fica visível enquanto a sessão estiver ativa.', style: TextStyle(fontSize: 9, color: Color(0xFF777777))),
          value: _screenReadingEnabled,
          onChanged: _setScreenReadingEnabled,
        ),
      ])),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(vertical: 18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _sectionTitle('Janelas de aplicativos', '07'),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Abrir em janelas flutuantes', style: TextStyle(fontSize: 11)),
          subtitle: const Text('Quando ativado, tenta abrir os apps em janelas independentes. Limite de até 5; depende do suporte do Android e do fabricante. Desativado, mantém a abertura normal.', style: TextStyle(fontSize: 9, color: Color(0xFF777777))),
          value: _multiWindowEnabled,
          onChanged: _setMultiWindowEnabled,
        ),
      ])),
      SizedBox(width: double.infinity, child: FilledButton(onPressed: _saving ? null : _save,
        child: Text(_saving ? 'SALVANDO…' : 'SALVAR ALTERAÇÕES', style: const TextStyle(fontSize: 10, letterSpacing: .8)))),
    ])),
  ]);
}

class ConnectorsWorkspace extends StatefulWidget {
  const ConnectorsWorkspace({super.key, required this.github});
  final GithubService github;
  @override State<ConnectorsWorkspace> createState() => _ConnectorsWorkspaceState();
}
class _ConnectorsWorkspaceState extends State<ConnectorsWorkspace> {
  bool _connected = false, _busy = false;
  String _account = '';
  @override void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    try { final ok = await widget.github.isConfigured; if (mounted) setState(() => _connected = ok); if (ok) { final name = await widget.github.authenticatedUsername(); if (mounted) setState(() => _account = name); } } catch (_) {}
  }
  Future<void> _connect() async {
    final token = TextEditingController();
    final accepted = await showDialog<bool>(context: context, builder: (c) => AlertDialog(
      title: const Text('Conectar GitHub'),
      content: TextField(controller: token, obscureText: true, decoration: const InputDecoration(labelText: 'Personal access token', hintText: 'ghp_…')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancelar')),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Conectar')),
      ],
    ));
    if (accepted != true || token.text.trim().isEmpty) { token.dispose(); return; }
    setState(() => _busy = true);
    try { await widget.github.configureToken(token.text.trim()); await _load(); }
    catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('GitHub: $e'))); }
    finally { token.dispose(); if (mounted) setState(() => _busy = false); }
  }
  @override Widget build(BuildContext context) => SectionFrame(kicker: 'INTEGRATIONS / ACCESS', title: 'Conectores', description: 'Contas e serviços autorizados para o agente.', child: ListView(padding: const EdgeInsets.all(16), children: [
    Container(padding: const EdgeInsets.all(15), decoration: BoxDecoration(color: VoidDesignSystem.panel, border: Border.all(color: VoidDesignSystem.line), borderRadius: BorderRadius.circular(8)),
      child: Row(children: [
        const Icon(Icons.code, size: 25, color: VoidDesignSystem.text), const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('GitHub', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4), Text(_connected ? 'Conectado como @$_account' : 'Autorize o acesso aos seus repositórios.', style: const TextStyle(fontSize: 10, color: VoidDesignSystem.muted)),
        ])),
        if (_connected) IconButton(onPressed: () async { await widget.github.disconnect(); if (mounted) setState(() { _connected = false; _account = ''; }); }, icon: const Icon(Icons.link_off))
        else FilledButton(onPressed: _busy ? null : _connect, child: Text(_busy ? 'AGUARDE' : 'CONECTAR')),
      ])),
  ]));
}
