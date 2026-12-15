import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:onnxruntime_v2/onnxruntime_v2.dart' as ort;
import 'package:path_provider/path_provider.dart';
import 'package:piper_phonemize/piper_phonemize.dart' as piper;

/// Lua Nova V1 PT-BR: eSpeak NG -> CFM v5 (2-step) -> BigVGAN 24 kHz.
class LuaNovaTts {
  static const _base = 'https://huggingface.co/oProfM/LuaNovaV1/resolve/main/onnx/';
  static const _cfmName = 'cfm_v5_fast2.onnx';
  static const _vocoderName = 'bigvgan_base_ft.onnx';
  static const _metaName = 'cfm_v5_fast2.meta.json';

  ort.OrtSession? _cfm;
  ort.OrtSession? _vocoder;
  ort.OrtSessionOptions? _options;
  Map<String, dynamic> _meta = {};
  Map<String, int> _symbolIds = {};
  List<String> _phones = [];
  Map<String, List<String>> _fallback = {};
  bool _ready = false;

  Future<void> initialize({void Function(String)? onStatus}) async {
    if (_ready) return;
    onStatus?.call('Preparando fonetizador PT-BR');
    await piper.initBindingsAsync();
    await piper.extractEspeakNgData();
    piper.PiperPhonemize.initialize('');

    final dir = Directory('${(await getApplicationSupportDirectory()).path}/network_voice/lua_nova_v1');
    await dir.create(recursive: true);
    final cfmFile = File('${dir.path}/$_cfmName');
    final vocFile = File('${dir.path}/$_vocoderName');
    final metaFile = File('${dir.path}/$_metaName');
    await _downloadIfNeeded(cfmFile, onStatus, 'Baixando modelo acústico Lua Nova');
    await _downloadIfNeeded(vocFile, onStatus, 'Baixando vocoder BigVGAN');
    await _downloadIfNeeded(metaFile, onStatus, 'Baixando metadados da voz');
    _meta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
    final frontend = _meta['frontend'] as Map<String, dynamic>;
    _phones = (frontend['symbols'] as List).cast<String>();
    _symbolIds = {for (var i = 0; i < _phones.length; i++) _phones[i]: i};
    final rawFallback = frontend['fallback'] as Map<String, dynamic>;
    _fallback = rawFallback.map((key, value) => MapEntry(key, (value as List).cast<String>()));

    onStatus?.call('Carregando Lua Nova V1 no mecanismo ONNX');
    ort.OrtEnv.instance.init();
    _options = ort.OrtSessionOptions()
      ..setIntraOpNumThreads(3)
      ..setInterOpNumThreads(1)
      ..setSessionGraphOptimizationLevel(ort.GraphOptimizationLevel.ortEnableAll);
    _cfm = ort.OrtSession.fromFile(cfmFile, _options!);
    _vocoder = ort.OrtSession.fromFile(vocFile, _options!);
    _ready = true;
  }

  Future<void> _downloadIfNeeded(File file, void Function(String)? status, String label) async {
    final minimumBytes = file.path.endsWith('.json') ? 512 : 1024 * 1024;
    if (await file.exists() && await file.length() > minimumBytes) return;
    status?.call(label);
    await file.parent.create(recursive: true);
    final partial = File('${file.path}.part');
    if (await partial.exists()) await partial.delete();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    try {
      final request = await client.getUrl(Uri.parse('$_base${file.uri.pathSegments.last}'));
      request.headers.set(HttpHeaders.userAgentHeader, 'NETWORK-Android');
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('Download ${file.uri.pathSegments.last}: HTTP ${response.statusCode}');
      }
      final sink = partial.openWrite();
      await response.pipe(sink);
      if (await partial.length() < minimumBytes) {
        throw const FileSystemException('Arquivo do modelo recebido está incompleto.');
      }
      if (await file.exists()) await file.delete();
      await partial.rename(file.path);
    } finally {
      client.close(force: true);
    }
  }

  List<int> _flatten(dynamic value) {
    final out = <int>[];
    void visit(dynamic item) {
      if (item is Iterable) {
        for (final child in item) { visit(child); }
      } else if (item is num) {
        out.add(item.round());
      }
    }
    visit(value);
    return out;
  }

  List<double> _flattenDouble(dynamic value) {
    final out = <double>[];
    void visit(dynamic item) {
      if (item is Iterable) {
        for (final child in item) { visit(child); }
      } else if (item is num) {
        out.add(item.toDouble());
      }
    }
    visit(value);
    return out;
  }

  List<List<int>> _tokenize(String text) {
    final ids = <int>[_symbolIds['<bos>'] ?? 1];
    final stress = <int>[0];
    final phones = _phones.where((p) => !p.startsWith('<') &&
        !const {' ', ',', '.', '?', '!', ';', ':', '"', "'", '(', ')', '-', '—', '…'}.contains(p))
        .toList()..sort((a, b) => b.runes.length.compareTo(a.runes.length));
    const vowels = {
      'a','ɐ','æ','e','ɛ','ə','i','ɪ','y','o','ɔ','u','ʊ',
      'aː','eː','iː','oː','uː','ɐ̃','ã','ẽ','ĩ','õ','ũ','ɐ̃ʊ̃',
      'aɪ','aʊ','eɪ','eʊ','ɛɪ','ɛʊ','iʊ','oɪ','oʊ','ɔɪ','uɪ'
    };
    final runes = text.runes.toList();
    var i = 0;
    var pendingStress = 0;
    var wordHasPhone = false;
    while (i < runes.length) {
      final char = String.fromCharCode(runes[i]);
      if (char == ' ' || char == '\\n' || char == '\\t') {
        if (wordHasPhone && ids.last != (_symbolIds['<sp>'] ?? 3)) {
          ids.add(_symbolIds['<sp>'] ?? 3);
          stress.add(0);
        }
        wordHasPhone = false;
        pendingStress = 0;
        i++;
        continue;
      }
      if (char == 'ˈ' || char == 'ˌ') {
        pendingStress = char == 'ˈ' ? 1 : 2;
        i++;
        continue;
      }
      final punctuation = _symbolIds[char];
      if (punctuation != null && const {',','.','?','!',';',':','"',"'",'(',')','-','—','…'}.contains(char)) {
        ids.add(punctuation);
        stress.add(0);
        wordHasPhone = false;
        pendingStress = 0;
        i++;
        continue;
      }
      String? matched;
      var matchedLength = 0;
      for (final candidate in phones) {
        final candidateRunes = candidate.runes.toList();
        if (i + candidateRunes.length > runes.length) continue;
        var equal = true;
        for (var j = 0; j < candidateRunes.length; j++) {
          if (runes[i + j] != candidateRunes[j]) { equal = false; break; }
        }
        if (equal && candidateRunes.length > matchedLength) {
          matched = candidate;
          matchedLength = candidateRunes.length;
        }
      }
      if (matched == null) {
        String? fallbackKey;
        for (final key in _fallback.keys) {
          final keyRunes = key.runes.toList();
          if (i + keyRunes.length > runes.length) continue;
          var equal = true;
          for (var j = 0; j < keyRunes.length; j++) {
            if (runes[i + j] != keyRunes[j]) { equal = false; break; }
          }
          if (equal && (fallbackKey == null || keyRunes.length > fallbackKey.runes.length)) {
            fallbackKey = key;
          }
        }
        final mapped = fallbackKey == null ? null : _fallback[fallbackKey];
        if (mapped != null) {
          var assignedStress = false;
          for (final item in mapped) {
            ids.add(_symbolIds[item] ?? (_symbolIds['<unk>'] ?? 4));
            stress.add(!assignedStress && vowels.contains(item) ? pendingStress : 0);
            if (vowels.contains(item)) assignedStress = true;
          }
          i += fallbackKey!.runes.length;
        } else {
          ids.add(_symbolIds['<unk>'] ?? 4);
          stress.add(pendingStress);
          i++;
        }
        wordHasPhone = true;
        pendingStress = 0;
        continue;
      }
      ids.add(_symbolIds[matched] ?? (_symbolIds['<unk>'] ?? 4));
      stress.add(vowels.contains(matched) ? pendingStress : 0);
      if (vowels.contains(matched)) pendingStress = 0;
      i += matchedLength;
      wordHasPhone = true;
    }
    while (ids.length > 1 && ids.last == (_symbolIds['<sp>'] ?? 3)) {
      ids.removeLast();
      stress.removeLast();
    }
    ids.add(_symbolIds['<eos>'] ?? 2);
    stress.add(0);
    return [ids, stress];
  }

  Future<void> synthesizeToWav(String text, String outputPath) async {
    if (!_ready) await initialize();
    final phonemeSentences = piper.PiperPhonemize.phonemize(text, voice: 'pt-br');
    if (phonemeSentences.isEmpty) throw StateError('Não foi possível fonemizar o texto em PT-BR.');
    final phonemeText = phonemeSentences.map((sentence) => String.fromCharCodes(sentence)).join(' ');
    final encoded = _tokenize(phonemeText);
    final tokens = encoded[0];
    final stress = encoded[1];
    if (tokens.length < 3) throw StateError('A frase não gerou fonemas válidos para Lua Nova.');
    final tokenTensor = ort.OrtValueTensor.createTensorWithDataList(Int64List.fromList(tokens), [1, tokens.length]);
    final stressTensor = ort.OrtValueTensor.createTensorWithDataList(Int64List.fromList(stress), [1, stress.length]);
    final voiceTensor = ort.OrtValueTensor.createTensorWithDataList(Int64List.fromList([0]), [1]);
    final speedTensor = ort.OrtValueTensor.createTensorWithDataList(Float32List.fromList([1.0]), [1]);
    final pitchShiftTensor = ort.OrtValueTensor.createTensorWithDataList(Float32List.fromList([0.0]), [1]);
    final pitchRangeTensor = ort.OrtValueTensor.createTensorWithDataList(Float32List.fromList([1.05]), [1]);
    final cfmRun = ort.OrtRunOptions();
    List<ort.OrtValue?>? cfmOutputs;
    try {
      cfmOutputs = await _cfm!.runAsync(cfmRun, {
        'tokens': tokenTensor,
        'stress': stressTensor,
        'voice': voiceTensor,
        'speed': speedTensor,
        'pitch_shift': pitchShiftTensor,
        'pitch_range': pitchRangeTensor,
      }, ['phys_mel', 'frame_lengths']);
    } finally {
      tokenTensor.release();
      stressTensor.release();
      voiceTensor.release();
      speedTensor.release();
      pitchShiftTensor.release();
      pitchRangeTensor.release();
      cfmRun.release();
    }
    if (cfmOutputs == null || cfmOutputs.length < 2) {
      throw StateError('Lua Nova não retornou o espectrograma acústico.');
    }
    final mel = _flattenDouble((cfmOutputs[0] as ort.OrtValueTensor).value);
    final frameLengths = _flatten((cfmOutputs[1] as ort.OrtValueTensor).value);
    for (final output in cfmOutputs) { output?.release(); }
    if (frameLengths.isEmpty || frameLengths.first <= 0) {
      throw StateError('Lua Nova retornou uma duração de áudio inválida.');
    }
    final frames = frameLengths.first;
    final melCount = frames * 100;
    if (mel.length < melCount) throw StateError('Espectrograma Lua Nova incompleto.');
    final melTensor = ort.OrtValueTensor.createTensorWithDataList(Float32List.fromList(mel.take(melCount).toList()), [1, frames, 100]);
    final vocRun = ort.OrtRunOptions();
    List<ort.OrtValue?>? vocOutputs;
    try {
      vocOutputs = await _vocoder!.runAsync(vocRun, {'mel': melTensor}, ['audio']);
    } finally {
      melTensor.release();
      vocRun.release();
    }
    if (vocOutputs == null || vocOutputs.isEmpty) {
      throw StateError('BigVGAN não retornou áudio.');
    }
    final samples = _flattenDouble((vocOutputs.first as ort.OrtValueTensor).value);
    for (final output in vocOutputs) { output?.release(); }
    if (samples.isEmpty) throw StateError('BigVGAN retornou áudio vazio.');
    await File(outputPath).writeAsBytes(_wavBytes(samples), flush: true);
  }

  Uint8List _wavBytes(List<double> samples) {
    const sampleRate = 24000;
    const channels = 1;
    const bitsPerSample = 16;
    final dataLength = samples.length * 2;
    final bytes = Uint8List(44 + dataLength);
    final data = ByteData.sublistView(bytes);
    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) { bytes[offset + i] = value.codeUnitAt(i); }
    }
    ascii(0, 'RIFF');
    data.setUint32(4, 36 + dataLength, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little);
    data.setUint16(22, channels, Endian.little);
    data.setUint32(24, sampleRate, Endian.little);
    data.setUint32(28, sampleRate * channels * bitsPerSample ~/ 8, Endian.little);
    data.setUint16(32, channels * bitsPerSample ~/ 8, Endian.little);
    data.setUint16(34, bitsPerSample, Endian.little);
    ascii(36, 'data');
    data.setUint32(40, dataLength, Endian.little);
    for (var i = 0; i < samples.length; i++) {
      final sample = (samples[i].clamp(-1.0, 1.0) * 32767).round();
      data.setInt16(44 + i * 2, sample, Endian.little);
    }
    return bytes;
  }

  void dispose() {
    _cfm?.release();
    _vocoder?.release();
    _options?.release();
    _cfm = null;
    _vocoder = null;
    _options = null;
    _ready = false;
  }
}
