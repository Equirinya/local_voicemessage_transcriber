import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa_onnx;
import 'package:transcribe_cpp/transcribe_cpp.dart' as tc;
// transcribe_cpp exports only its live-microphone API. The engine classes and raw bindings are
// needed to transcribe a file with a fixed language and word timestamps.
// ignore: implementation_imports
import 'package:transcribe_cpp/src/bindings.g.dart' as tcb;
// ignore: implementation_imports
import 'package:transcribe_cpp/src/engine.dart' as tce;
// ignore: implementation_imports
import 'package:transcribe_cpp/src/library.dart' as tcl;

import 'model_manager.dart' show transcribeCppEngine;

// ─── Segment model ───────────────────────────────────────────────────────────

class Segment {
  final String text;
  final Duration fromTs;
  final Duration toTs;

  /// Start time of each word of [text] (split on whitespace), from the model's token
  /// timestamps. Null when the model gives none (e.g. Cohere) or they don't line up.
  final List<Duration>? wordStarts;

  const Segment({required this.text, required this.fromTs, required this.toTs, this.wordStarts});

  Segment copyWith({String? text, Duration? fromTs, Duration? toTs, List<Duration>? wordStarts}) => Segment(
    text: text ?? this.text,
    fromTs: fromTs ?? this.fromTs,
    toTs: toTs ?? this.toTs,
    wordStarts: wordStarts ?? this.wordStarts,
  );
}

/// Timing of one transcription, for speed estimates and engine comparisons.
class TranscribeStats {
  final int loadMs; // model load
  final int decodeMs; // VAD + recognition
  final int audioMs;

  const TranscribeStats({required this.loadMs, required this.decodeMs, required this.audioMs});

  /// Real-time factor of the recognition (excluding model load); lower is faster.
  double get rtf => audioMs == 0 ? 0 : decodeMs / audioMs;

  @override
  String toString() => 'load ${loadMs}ms, decode ${decodeMs}ms for ${audioMs}ms audio (RTF ${rtf.toStringAsFixed(3)})';
}

// ─── Isolate message types ────────────────────────────────────────────────────

class _TranscribeRequest {
  final String filePath;
  final String modelDirPath;
  final String modelType;
  final String engine;
  final SendPort sendPort;
  final bool streaming;
  final String language; // ISO code, used by models that need a fixed language (Cohere)
  final int threads;

  const _TranscribeRequest(
    this.filePath,
    this.modelDirPath,
    this.modelType,
    this.engine,
    this.sendPort,
    this.streaming,
    this.language,
    this.threads,
  );
}

// ─── Public API ──────────────────────────────────────────────────────────────

/// `model_type` value in current_model_urls.json for Cohere Transcribe models.
const cohereModelType = 'cohere_transcribe';

/// Measured on a Galaxy S22 (1+3 fast, 4 slow cores): 4 threads were up to 1.5x faster than 2.
final int _defaultThreads = Platform.numberOfProcessors >= 8 ? 4 : 2;

Stream<Segment> transcribeStream(
  String wavPath,
  String modelDirPath,
  String modelType, {
  bool streaming = true,
  String language = '',
  String engine = 'sherpa',
  int? threads,
  void Function(TranscribeStats stats)? onStats,
}) async* {
  assert(streaming || await File('$modelDirPath/silero_vad.onnx').exists(), 'Offline mode requires silero_vad.onnx in modelDirPath');
  final receivePort = ReceivePort();
  final isolate = await Isolate.spawn(
    _transcribeIsolateEntry,
    _TranscribeRequest(wavPath, modelDirPath, modelType, engine, receivePort.sendPort, streaming, language, threads ?? _defaultThreads),
    errorsAreFatal: true,
  );
  await for (final msg in receivePort) {
    if (msg == null) break;
    if (msg is TranscribeStats) {
      onStats?.call(msg);
      continue;
    }
    yield msg as Segment;
  }
  receivePort.close();
  isolate.kill();
}

// ─── Isolate entry point ─────────────────────────────────────────────────────

void _transcribeIsolateEntry(_TranscribeRequest req) async {
  sherpa_onnx.initBindings();

  final bytes = await File(req.filePath).readAsBytes();
  final samples = _convertBytesToFloat32(bytes);

  if (req.streaming) {
    // Only sherpa has streaming models.
    await _runOnline(req, samples);
  } else {
    await _runOfflineWithVad(req, samples);
  }

  req.sendPort.send(null);
}

// ─── Online (streaming) path ──────────────────────────────────────────────────

Future<void> _runOnline(_TranscribeRequest req, Float32List samples) async {
  String p(String name) => '${req.modelDirPath}/$name';
  const int sampleRate = 16000;

  final config = sherpa_onnx.OnlineRecognizerConfig(
    model: sherpa_onnx.OnlineModelConfig(
      transducer: sherpa_onnx.OnlineTransducerModelConfig(encoder: p('encoder.onnx'), decoder: p('decoder.onnx'), joiner: p('joiner.onnx')),
      tokens: p('tokens.txt'),
      numThreads: req.threads,
      modelType: req.modelType,
    ),
    decodingMethod: 'greedy_search',
    enableEndpoint: true,
    rule1MinTrailingSilence: 1.5,
    rule2MinTrailingSilence: 1.2,
    rule3MinUtteranceLength: 90.0,
  );

  final loadWatch = Stopwatch()..start();
  final recognizer = sherpa_onnx.OnlineRecognizer(config);
  final loadMs = loadWatch.elapsedMilliseconds;
  final decodeWatch = Stopwatch()..start();
  const int chunkSize = sampleRate ~/ 10;

  // Prepend 0.5 s of silence so the encoder has valid context from the first word.
  const int silencePad = sampleRate ~/ 2;
  final padded = Float32List(silencePad + samples.length);
  padded.setRange(silencePad, padded.length, samples);

  final stream = recognizer.createStream();
  String prevText = '';
  double chunkStartSec = -(silencePad / sampleRate);

  for (int offset = 0; offset < padded.length; offset += chunkSize) {
    final end = (offset + chunkSize).clamp(0, padded.length);
    final chunk = padded.sublist(offset, end);

    stream.acceptWaveform(samples: chunk, sampleRate: sampleRate);
    while (recognizer.isReady(stream)) recognizer.decode(stream);

    if (recognizer.isEndpoint(stream)) {
      final text = recognizer.getResult(stream).text.trim();
      if (text.isNotEmpty && text != prevText) {
        // Clamp fromTs to zero so the silence pad doesn't produce negative timestamps.
        final fromMs = (chunkStartSec * 1000).round().clamp(0, double.maxFinite.toInt());
        final toMs = ((offset + chunk.length - silencePad) / sampleRate * 1000).round().clamp(0, double.maxFinite.toInt());
        req.sendPort.send(
          Segment(
            text: text,
            fromTs: Duration(milliseconds: fromMs),
            toTs: Duration(milliseconds: toMs),
          ),
        );
        prevText = text;
      }
      recognizer.reset(stream);
      chunkStartSec = (offset + chunk.length - silencePad) / sampleRate;
    }
  }

  stream.inputFinished();
  while (recognizer.isReady(stream)) recognizer.decode(stream);
  final finalText = recognizer.getResult(stream).text.trim();
  if (finalText.isNotEmpty && finalText != prevText) {
    final fromMs = (chunkStartSec * 1000).round().clamp(0, double.maxFinite.toInt());
    req.sendPort.send(
      Segment(
        text: finalText,
        fromTs: Duration(milliseconds: fromMs),
        toTs: Duration(milliseconds: (samples.length / sampleRate * 1000).round()),
      ),
    );
  }

  req.sendPort.send(
    TranscribeStats(
      loadMs: loadMs,
      decodeMs: decodeWatch.elapsedMilliseconds,
      audioMs: (samples.length / sampleRate * 1000).round(),
    ),
  );
  stream.free();
  recognizer.free();
}

// ─── Offline + VAD path ───────────────────────────────────────────────────────

// Tuned on real voice messages with asr_bench/ (threshold 0.5 + padding gave the best WER).
const double _vadMinSilence = 1.2;
const double _vadPadSeconds = 0.5;

Future<void> _runOfflineWithVad(_TranscribeRequest req, Float32List samples) async {
  String p(String name) => '${req.modelDirPath}/$name';
  const int sampleRate = 16000;

  final vadConfig = sherpa_onnx.VadModelConfig(
    sileroVad: sherpa_onnx.SileroVadModelConfig(
      model: p('silero_vad.onnx'),
      threshold: 0.5,
      minSpeechDuration: 0.5,
      minSilenceDuration: _vadMinSilence,
      maxSpeechDuration: 15.0,
    ),
    sampleRate: sampleRate,
    numThreads: 2,
  );
  final vad = sherpa_onnx.VoiceActivityDetector(config: vadConfig, bufferSizeInSeconds: 60);

  final loadWatch = Stopwatch()..start();
  final decoder = req.engine == transcribeCppEngine ? _TranscribeCppDecoder(req) : _SherpaDecoder(req);
  final loadMs = loadWatch.elapsedMilliseconds;
  final decodeWatch = Stopwatch()..start();

  final windowSize = vadConfig.sileroVad.windowSize;
  const int pad = (_vadPadSeconds * sampleRate) ~/ 1;

  void decode(int from, int to, int segStart, int segEnd) {
    final result = decoder.decode(samples.sublist(from, to), from / sampleRate);
    if (result.text.isNotEmpty) {
      req.sendPort.send(
        Segment(
          text: result.text,
          fromTs: Duration(milliseconds: (segStart / sampleRate * 1000).round()),
          toTs: Duration(milliseconds: (segEnd / sampleRate * 1000).round()),
          wordStarts: result.wordStarts,
        ),
      );
    }
  }

  // VAD cuts tightly and drops quiet word onsets/endings. Each segment is widened by up to [pad]
  // samples, but never past the midpoint of the gap to its neighbours (otherwise words at the
  // boundary get transcribed twice). The end limit needs the next segment's start, so a segment
  // is decoded once the next one is found (VAD is far faster than ASR, so this adds no visible delay).
  ({int start, int end})? pending;
  int prevEnd = -1;

  void emitPending(int? nextStart) {
    final seg = pending!;
    var from = seg.start - pad;
    if (prevEnd >= 0) from = max(from, (prevEnd + seg.start) ~/ 2);
    var to = seg.end + pad;
    if (nextStart != null) to = min(to, (seg.end + nextStart) ~/ 2);
    decode(max(from, 0), min(to, samples.length), seg.start, seg.end);
    prevEnd = seg.end;
    pending = null;
  }

  void drain() {
    while (!vad.isEmpty()) {
      final s = vad.front();
      final seg = (start: s.start, end: s.start + s.samples.length);
      vad.pop();
      if (pending != null) emitPending(seg.start);
      pending = seg;
    }
  }

  for (int offset = 0; offset < samples.length; offset += windowSize) {
    final end = (offset + windowSize).clamp(0, samples.length);
    vad.acceptWaveform(samples.sublist(offset, end));
    drain();
  }

  vad.flush();
  drain();
  if (pending != null) emitPending(null);

  req.sendPort.send(
    TranscribeStats(
      loadMs: loadMs,
      decodeMs: decodeWatch.elapsedMilliseconds,
      audioMs: (samples.length / sampleRate * 1000).round(),
    ),
  );
  vad.free();
  decoder.free();
}

// ─── Recognizers for the offline path ────────────────────────────────────────

typedef _ChunkResult = ({String text, List<Duration>? wordStarts});

abstract class _ChunkDecoder {
  /// Transcribes one VAD chunk; [offsetSec] is where the chunk starts in the file.
  _ChunkResult decode(Float32List chunk, double offsetSec);

  void free();
}

class _SherpaDecoder implements _ChunkDecoder {
  late final sherpa_onnx.OfflineRecognizer _recognizer;

  _SherpaDecoder(_TranscribeRequest req) {
    String p(String name) => '${req.modelDirPath}/$name';
    final sherpa_onnx.OfflineModelConfig modelConfig;
    if (req.modelType == cohereModelType) {
      // Cohere Transcribe (encoder + decoder, no joiner). Needs the language set explicitly.
      modelConfig = sherpa_onnx.OfflineModelConfig(
        cohereTranscribe: sherpa_onnx.OfflineCohereTranscribeModelConfig(
          encoder: p('encoder.onnx'),
          decoder: p('decoder.onnx'),
          language: req.language,
        ),
        tokens: p('tokens.txt'),
        numThreads: req.threads,
        debug: false,
      );
    } else {
      modelConfig = sherpa_onnx.OfflineModelConfig(
        transducer: sherpa_onnx.OfflineTransducerModelConfig(encoder: p('encoder.onnx'), decoder: p('decoder.onnx'), joiner: p('joiner.onnx')),
        tokens: p('tokens.txt'),
        numThreads: req.threads,
        modelType: req.modelType,
      );
    }
    _recognizer = sherpa_onnx.OfflineRecognizer(sherpa_onnx.OfflineRecognizerConfig(model: modelConfig, decodingMethod: 'greedy_search'));
  }

  @override
  _ChunkResult decode(Float32List chunk, double offsetSec) {
    final stream = _recognizer.createStream();
    stream.acceptWaveform(samples: chunk, sampleRate: 16000);
    _recognizer.decode(stream);
    final result = _recognizer.getResult(stream);
    stream.free();
    final text = result.text.trim();
    return (text: text, wordStarts: _wordStarts(text, result.tokens, result.timestamps, offsetSec));
  }

  @override
  void free() => _recognizer.free();
}

/// transcribe.cpp (GGUF models). Cohere 2.0 gives word timestamps from the model itself.
class _TranscribeCppDecoder implements _ChunkDecoder {
  late final tce.Model _model;
  late final tce.Session _session;
  final String? _language;
  bool _wordTimestamps = true;
  bool _setLanguage = true;

  _TranscribeCppDecoder(_TranscribeRequest req) : _language = req.modelType == cohereModelType ? req.language : null {
    _model = tce.Model.load('${req.modelDirPath}/model.gguf');
    _session = _model.createSession(threads: req.threads);
  }

  /// Like tce.Session.run, but with the language and word timestamps set.
  tc.Transcript _run(Float32List pcm) {
    final buffer = malloc<Float>(pcm.length);
    try {
      buffer.asTypedList(pcm.length).setAll(0, pcm);
      final status = using((arena) {
        final params = arena<tcb.transcribe_run_params>();
        tcl.bindings.transcribe_run_params_init(params);
        if (_wordTimestamps) params.ref.timestampsAsInt = tcb.transcribe_timestamp_kind.TRANSCRIBE_TIMESTAMPS_WORD.value;
        if (_setLanguage && _language != null && _language.isNotEmpty) {
          params.ref.language = _language.toNativeUtf8(allocator: arena).cast();
        }
        return tcl.bindings.transcribe_run(_session.pointer, buffer, pcm.length, params);
      });
      final mapped = tc.TranscribeStatus.fromCode(status.value);
      if (status != tcb.transcribe_status.TRANSCRIBE_OK && !mapped.hasPartialResult) {
        throw tc.TranscribeException(mapped, 'transcribe_run failed', context: 'transcribe_run');
      }
      return _session.readTranscript();
    } finally {
      malloc.free(buffer);
    }
  }

  @override
  _ChunkResult decode(Float32List chunk, double offsetSec) {
    tc.Transcript t;
    try {
      t = _run(chunk);
    } on tc.TranscribeException {
      // The model may not support word timestamps or a fixed language: retry once with defaults
      // and keep them for the rest of the file.
      if (!_wordTimestamps && !_setLanguage) rethrow;
      _wordTimestamps = false;
      _setLanguage = false;
      t = _run(chunk);
    }
    final text = t.text.trim();
    final words = t.words;
    final starts = words.length == text.split(RegExp(r'\s+')).length && text.isNotEmpty
        ? [for (final w in words) Duration(milliseconds: (offsetSec * 1000).round() + w.startMs)]
        : null;
    return (text: text, wordStarts: starts);
  }

  @override
  void free() {
    _session.dispose();
    _model.dispose();
  }
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// Start time of each whitespace-separated word of [text]: a word starts at the first
/// token that has a non-space character after a space (or the SentencePiece '▁').
/// Returns null if the tokens have no timestamps or don't give the same word count.
List<Duration>? _wordStarts(String text, List<String> tokens, List<double> timestamps, double offsetSec) {
  if (tokens.isEmpty || tokens.length != timestamps.length) return null;
  final starts = <Duration>[];
  var afterSpace = true;
  for (var i = 0; i < tokens.length; i++) {
    for (final c in tokens[i].runes) {
      final isSpace = c == 0x2581 || String.fromCharCode(c).trim().isEmpty;
      if (!isSpace && afterSpace) {
        starts.add(Duration(milliseconds: ((offsetSec + timestamps[i]) * 1000).round()));
      }
      afterSpace = isSpace;
    }
  }
  return starts.length == text.split(RegExp(r'\s+')).length ? starts : null;
}

Float32List _convertBytesToFloat32(Uint8List bytes, [Endian endian = Endian.little]) {
  final values = Float32List(bytes.length ~/ 2);
  final data = ByteData.view(bytes.buffer);
  for (var i = 0; i < bytes.length; i += 2) {
    values[i ~/ 2] = data.getInt16(i, endian) / 32768.0;
  }
  return values;
}
