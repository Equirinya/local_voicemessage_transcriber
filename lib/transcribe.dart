import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa_onnx;

// ─── Segment model ───────────────────────────────────────────────────────────

class Segment {
  final String text;
  final Duration fromTs;
  final Duration toTs;

  const Segment({required this.text, required this.fromTs, required this.toTs});

  Segment copyWith({String? text, Duration? fromTs, Duration? toTs}) =>
      Segment(text: text ?? this.text, fromTs: fromTs ?? this.fromTs, toTs: toTs ?? this.toTs);
}

// ─── Isolate message types ────────────────────────────────────────────────────

class _TranscribeRequest {
  final String filePath;
  final String modelDirPath;
  final String modelType;
  final SendPort sendPort;
  final bool streaming;
  final String language; // ISO code, used by models that need a fixed language (Cohere)

  const _TranscribeRequest(this.filePath, this.modelDirPath, this.modelType, this.sendPort, this.streaming, this.language);
}

// ─── Public API ──────────────────────────────────────────────────────────────

/// `model_type` value in current_model_urls.json for Cohere Transcribe models.
const cohereModelType = 'cohere_transcribe';

Stream<Segment> transcribeStream(String wavPath, String modelDirPath, String modelType, {bool streaming = true, String language = ''}) async* {
  assert(streaming || await File('$modelDirPath/silero_vad.onnx').exists(), 'Offline mode requires silero_vad.onnx in modelDirPath');
  final receivePort = ReceivePort();
  final isolate = await Isolate.spawn(
    _transcribeIsolateEntry,
    _TranscribeRequest(wavPath, modelDirPath, modelType, receivePort.sendPort, streaming, language),
    errorsAreFatal: true,
  );
  await for (final msg in receivePort) {
    if (msg == null) break;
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
      numThreads: 2,
      modelType: req.modelType,
    ),
    decodingMethod: 'greedy_search',
    enableEndpoint: true,
    rule1MinTrailingSilence: 1.5,
    rule2MinTrailingSilence: 1.2,
    rule3MinUtteranceLength: 90.0,
  );

  final recognizer = sherpa_onnx.OnlineRecognizer(config);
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
      numThreads: 2,
      debug: false,
    );
  } else {
    modelConfig = sherpa_onnx.OfflineModelConfig(
      transducer: sherpa_onnx.OfflineTransducerModelConfig(encoder: p('encoder.onnx'), decoder: p('decoder.onnx'), joiner: p('joiner.onnx')),
      tokens: p('tokens.txt'),
      numThreads: 2,
      modelType: req.modelType,
    );
  }
  final asrConfig = sherpa_onnx.OfflineRecognizerConfig(model: modelConfig, decodingMethod: 'greedy_search');
  final recognizer = sherpa_onnx.OfflineRecognizer(asrConfig);

  final windowSize = vadConfig.sileroVad.windowSize;
  const int pad = (_vadPadSeconds * sampleRate) ~/ 1;

  void decode(int from, int to, int segStart, int segEnd) {
    final stream = recognizer.createStream();
    stream.acceptWaveform(samples: samples.sublist(from, to), sampleRate: sampleRate);
    recognizer.decode(stream);
    final text = recognizer.getResult(stream).text.trim();
    if (text.isNotEmpty) {
      req.sendPort.send(
        Segment(
          text: text,
          fromTs: Duration(milliseconds: (segStart / sampleRate * 1000).round()),
          toTs: Duration(milliseconds: (segEnd / sampleRate * 1000).round()),
        ),
      );
    }
    stream.free();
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

  vad.free();
  recognizer.free();
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

Float32List _convertBytesToFloat32(Uint8List bytes, [Endian endian = Endian.little]) {
  final values = Float32List(bytes.length ~/ 2);
  final data = ByteData.view(bytes.buffer);
  for (var i = 0; i < bytes.length; i += 2) {
    values[i ~/ 2] = data.getInt16(i, endian) / 32768.0;
  }
  return values;
}
