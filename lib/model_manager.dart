import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

//reference: https://github.com/k2-fsa/sherpa-onnx/releases/tag/asr-models

const _catalogUrl = 'https://raw.githubusercontent.com/Equirinya/local_voicemessage_transcriber/master/current_model_urls.json';

const _bundledCatalog = 'current_model_urls.json';

const _selectedModelKey = 'selected_model_id';
const _measuredRtfKey = 'measured_rtf';

/// Transcriptions shorter than this aren't used to measure the speed: too noisy.
const minMeasuredAudio = Duration(seconds: 5);

/// How fast [def] will run on this phone, as a real-time factor (recognition time / audio length).
///
/// The catalog's numbers were measured on one phone (Galaxy S22). A model already used here
/// gets its own measurement. Any other model gets its catalog number scaled by how much faster
/// or slower this phone was than the S22 for the models it did use. A phone with no
/// measurements yet gets the catalog number.
({double rtf, bool measured})? estimateRtf(ModelDefinition def, Map<String, double> measured, Iterable<ModelDefinition> catalog) {
  final own = measured[def.id];
  if (own != null) return (rtf: own, measured: true);
  if (def.rtf == null) return null;
  final ratios = [
    for (final d in catalog)
      if (d.rtf != null && d.rtf! > 0 && measured[d.id] != null) measured[d.id]! / d.rtf!,
  ]..sort();
  if (ratios.isEmpty) return (rtf: def.rtf!, measured: false);
  final median = ratios.length.isOdd ? ratios[ratios.length ~/ 2] : (ratios[ratios.length ~/ 2 - 1] + ratios[ratios.length ~/ 2]) / 2;
  return (rtf: def.rtf! * median.clamp(0.2, 10.0), measured: false);
}

// ─── Transcription language ──────────────────────────────────────────────────

const transcriptionLanguageKey = 'transcription_language';

/// Language for models that need it set explicitly (Cohere Transcribe supports exactly these).
/// Models with automatic language detection (Parakeet) ignore it.
const transcriptionLanguages = <String, String>{
  'de': 'Deutsch',
  'en': 'English',
  'fr': 'Français',
  'es': 'Español',
  'it': 'Italiano',
  'pt': 'Português',
  'nl': 'Nederlands',
  'pl': 'Polski',
  'el': 'Ελληνικά',
  'ar': 'العربية',
  'zh': '中文',
  'ja': '日本語',
  'ko': '한국어',
  'vi': 'Tiếng Việt',
};

/// Display name of the phone's language if supported, else English.
String defaultTranscriptionLanguageName() =>
    transcriptionLanguages[PlatformDispatcher.instance.locale.languageCode] ?? transcriptionLanguages['en']!;

// ─── Model definition ────────────────────────────────────────────────────────

/// Lets a test that runs on a desktop see the model list of a phone (tool/screenshot_test.dart).
@visibleForTesting
Abi? debugAbiOverride;

/// Speech engine that runs a model.
const sherpaEngine = 'sherpa';
const transcribeCppEngine = 'transcribe_cpp';

/// Whether this device can run [engine]. transcribe.cpp only ships native builds for 64-bit
/// Android (arm64, x86_64) and iOS, so older 32-bit Android phones only get the sherpa models.
/// [abi] is for tests; it defaults to the ABI the app runs as.
bool engineSupported(String engine, [Abi? abi]) {
  if (engine != transcribeCppEngine) return true;
  abi ??= debugAbiOverride ?? Abi.current();
  return const {Abi.androidArm64, Abi.androidX64, Abi.iosArm64, Abi.iosX64}.contains(abi);
}

/// Quality tiers shown on the slider, in order.
const modelTiers = ['base', 'high', 'ultra'];
const modelTierNames = {'base': 'Base', 'high': 'High', 'ultra': 'Ultra'};

class ModelDefinition {
  final String id;
  final String name;
  final String license;
  final String repository;

  /// [sherpaEngine] (ONNX encoder/decoder/joiner files) or [transcribeCppEngine] (one GGUF file).
  final String engine;
  final String? encoderUrl;
  final String? decoderUrl;
  final String? joinerUrl; // sherpa transducers only
  final String? tokensUrl;
  final String? modelUrl; // transcribe.cpp GGUF
  final String? vadUrl;
  final String modelType;
  final bool streaming;

  /// Quality tier for the slider ('base', 'high', 'ultra'); null = only in the full list.
  final String? tier;

  /// ISO codes of the supported languages.
  final List<String> languages;

  /// Estimated processing time per second of audio on a phone (real-time factor).
  final double? rtf;

  /// Download size in MB, for display before downloading.
  final int? sizeMb;

  const ModelDefinition({
    required this.id,
    required this.name,
    required this.license,
    required this.repository,
    this.engine = sherpaEngine,
    this.encoderUrl,
    this.decoderUrl,
    this.joinerUrl,
    this.tokensUrl,
    this.modelUrl,
    this.vadUrl,
    this.modelType = 'transducer',
    this.streaming = false,
    this.tier,
    this.languages = const [],
    this.rtf,
    this.sizeMb,
  });

  bool get isTranscribeCpp => engine == transcribeCppEngine;

  /// Whether this device can run the model (see [engineSupported]).
  bool get isSupported => engineSupported(engine);

  String get engineName => isTranscribeCpp ? 'transcribe.cpp' : 'sherpa-onnx';

  factory ModelDefinition.fromJson(Map<String, dynamic> j) => ModelDefinition(
    id: j['id'],
    name: j['name'],
    license: j['license'],
    repository: j['repository'],
    engine: j['engine'] as String? ?? sherpaEngine,
    encoderUrl: j['encoder'] as String?,
    decoderUrl: j['decoder'] as String?,
    joinerUrl: j['joiner'] as String?,
    tokensUrl: j['tokens'] as String?,
    modelUrl: j['model'] as String?,
    vadUrl: j['vad'] as String?,
    modelType: j['model_type'] as String? ?? 'transducer',
    streaming: j['streaming'] as bool? ?? false,
    tier: j['tier'] as String?,
    languages: (j['languages'] as List?)?.cast<String>() ?? const [],
    rtf: (j['rtf'] as num?)?.toDouble(),
    sizeMb: (j['size_mb'] as num?)?.toInt(),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'license': license,
    'repository': repository,
    'engine': engine,
    if (encoderUrl != null) 'encoder': encoderUrl,
    if (decoderUrl != null) 'decoder': decoderUrl,
    if (joinerUrl != null) 'joiner': joinerUrl,
    if (tokensUrl != null) 'tokens': tokensUrl,
    if (modelUrl != null) 'model': modelUrl,
    if (vadUrl != null) 'vad': vadUrl,
    'model_type': modelType,
    'streaming': streaming,
    if (tier != null) 'tier': tier,
    'languages': languages,
    if (rtf != null) 'rtf': rtf,
    if (sizeMb != null) 'size_mb': sizeMb,
  };

  List<ModelFile> get files => [
    if (isTranscribeCpp) ModelFile('model.gguf', modelUrl!),
    if (!isTranscribeCpp) ...[
      ModelFile('encoder.onnx', encoderUrl!),
      ModelFile('decoder.onnx', decoderUrl!),
      if (joinerUrl != null) ModelFile('joiner.onnx', joinerUrl!),
      ModelFile('tokens.txt', tokensUrl!),
    ],
    if (vadUrl != null) ModelFile('silero_vad.onnx', vadUrl!),
  ];

  @override
  bool operator ==(Object other) => other is ModelDefinition && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

class ModelFile {
  final String name;
  final String url;
  const ModelFile(this.name, this.url);
}

/// Progress of a model download over all its files, weighted by their sizes.
class DownloadProgress {
  final int receivedBytes;
  final int totalBytes; // 0 if unknown
  final double bytesPerSecond;
  final String file;

  const DownloadProgress(this.receivedBytes, this.totalBytes, this.bytesPerSecond, this.file);

  double? get fraction => totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0, 1) : null;
}

// ─── ModelManager ────────────────────────────────────────────────────────────

class ModelManager {
  static Future<Directory> _dirForId(String id) async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/models/$id');
    await dir.create(recursive: true);
    return dir;
  }

  static Future<File> _metaFileForId(String id) async {
    final dir = await _dirForId(id);
    return File('${dir.path}/meta.json');
  }

  static Future<void> _saveMeta(ModelDefinition def) async {
    final file = await _metaFileForId(def.id);
    await file.writeAsString(jsonEncode(def.toJson()));
  }

  static Future<ModelDefinition?> _loadMeta(String id) async {
    try {
      final file = await _metaFileForId(id);
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return ModelDefinition.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  // ─── Catalog ───────────────────────────────────────────────────────────────

  /// The model list. Debug builds, and release builds made with --dart-define=LOCAL_CATALOG=true,
  /// read the copy bundled with the app, so catalog changes can be tried before they are pushed.
  /// Other builds fetch the live one and fall back to the bundled copy when offline.
  static Future<List<ModelDefinition>> fetchCatalog() async {
    String data;
    if (kDebugMode || const bool.fromEnvironment('LOCAL_CATALOG')) {
      data = await rootBundle.loadString(_bundledCatalog);
    } else {
      try {
        data = (await Dio().get<String>(_catalogUrl)).data!;
      } catch (_) {
        data = await rootBundle.loadString(_bundledCatalog);
      }
    }
    final list = jsonDecode(data) as List;
    // Models this device can't run are left out everywhere: slider, full list and downloads.
    return list.map((e) => ModelDefinition.fromJson(e)).where((d) => d.isSupported).toList();
  }

  static Future<List<ModelDefinition>> fetchCatalogAndRefreshDownloaded() async {
    final catalog = await fetchCatalog();
    final catalogById = {for (final d in catalog) d.id: d};
    final downloaded = await downloadedModels();
    for (final local in downloaded) {
      final remote = catalogById[local.id];
      if (remote != null) await _saveMeta(remote);
    }
    return catalog;
  }

  // ─── Download state ────────────────────────────────────────────────────────

  static Future<bool> isDownloaded(String id, List<ModelFile> files) async {
    final dir = await _dirForId(id);
    for (final f in files) {
      if (!await File('${dir.path}/${f.name}').exists()) return false;
    }
    return true;
  }

  static Future<List<ModelDefinition>> downloadedModels() async {
    try {
      final base = await getApplicationDocumentsDirectory();
      final modelsDir = Directory('${base.path}/models');
      if (!await modelsDir.exists()) return [];

      final result = <ModelDefinition>[];
      await for (final entity in modelsDir.list()) {
        if (entity is! Directory) continue;
        final id = entity.path.split('/').last;
        final def = await _loadMeta(id);
        if (def == null) continue;
        if (await isDownloaded(id, def.files)) result.add(def);
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  static Future<String> downloadedModelsAttribution() async {
    final models = await downloadedModels();
    if (models.isEmpty) return '';
    final entries = models.map((m) => '${m.name} – ${m.license} (${m.repository})');
    return 'Speech Models:\n${entries.join('\n')}';
  }

  // ─── Active model ──────────────────────────────────────────────────────────

  static Future<({ModelDefinition def, String path})?> getActiveModel() async {
    final selectedId = await getSelectedId();
    if (selectedId == null) return null;
    final def = await _loadMeta(selectedId);
    if (def == null || !def.isSupported) return null;
    if (!await isDownloaded(selectedId, def.files)) return null;
    final dir = await _dirForId(selectedId);
    return (def: def, path: dir.path);
  }

  // ─── Download / delete ─────────────────────────────────────────────────────

  /// Size of a remote file. Hugging Face answers with a redirect that names the size in
  /// x-linked-size; otherwise the redirect is followed and content-length is used.
  static Future<int> _remoteSize(Dio dio, String url) async {
    try {
      final r = await dio.head<void>(url);
      final linked = r.headers.value('x-linked-size');
      return int.tryParse(linked ?? r.headers.value(Headers.contentLengthHeader) ?? '') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> downloadModel({
    required ModelDefinition def,
    required void Function(DownloadProgress progress) onProgress,
    CancelToken? cancelToken,
  }) async {
    final dir = await _dirForId(def.id);
    final dio = Dio();
    final files = def.files;

    // Sizes up front, so the bar moves by bytes rather than jumping per file.
    final sizes = await Future.wait(
      files.map((f) async {
        final local = File('${dir.path}/${f.name}');
        if (await local.exists()) return await local.length();
        return _remoteSize(dio, f.url);
      }),
    );
    final total = sizes.every((s) => s > 0) ? sizes.fold<int>(0, (a, b) => a + b) : 0;

    int done = 0; // bytes of finished files
    final watch = Stopwatch()..start();
    int sessionBytes = 0; // bytes received in this run, for the speed
    double speed = 0;
    int lastBytes = 0;
    int lastMs = 0;

    for (int i = 0; i < files.length; i++) {
      final f = files[i];
      final dest = '${dir.path}/${f.name}';
      if (await File(dest).exists()) {
        done += sizes[i];
        onProgress(DownloadProgress(done, total, speed, f.name));
        continue;
      }
      final tmp = '$dest.tmp';
      int fileReceived = 0;
      await dio.download(
        f.url,
        tmp,
        cancelToken: cancelToken,
        onReceiveProgress: (received, _) {
          sessionBytes += received - fileReceived;
          fileReceived = received;
          // Speed over the last ~second.
          final ms = watch.elapsedMilliseconds;
          if (ms - lastMs >= 1000) {
            speed = (sessionBytes - lastBytes) * 1000 / (ms - lastMs);
            lastBytes = sessionBytes;
            lastMs = ms;
          }
          onProgress(DownloadProgress(done + received, total, speed, f.name));
        },
      );
      await File(tmp).rename(dest);
      done += sizes[i] > 0 ? sizes[i] : fileReceived;
      onProgress(DownloadProgress(done, total, speed, f.name));
    }

    await _saveMeta(def);
  }

  static Future<void> deleteModel(String id) async {
    final dir = await _dirForId(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    final selectedId = await getSelectedId();
    if (selectedId == id) await setSelectedId(null);
  }

  static Future<int> sizeOnDisk(String id) async {
    final dir = await _dirForId(id);
    if (!await dir.exists()) return 0;
    int total = 0;
    await for (final f in dir.list()) {
      if (f is File) total += await f.length();
    }
    return total;
  }

  // ─── Persistence ───────────────────────────────────────────────────────────

  /// ISO code of the chosen transcription language (the setting stores the display name).
  static Future<String> getTranscriptionLanguage() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(transcriptionLanguageKey) ?? defaultTranscriptionLanguageName();
    return transcriptionLanguages.entries.firstWhere((e) => e.value == name, orElse: () => const MapEntry('en', '')).key;
  }

  /// Real-time factors measured on this phone, by model id.
  static Future<Map<String, double>> getMeasuredRtf() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_measuredRtfKey);
    if (raw == null) return {};
    try {
      return {for (final e in (jsonDecode(raw) as Map<String, dynamic>).entries) e.key: (e.value as num).toDouble()};
    } catch (_) {
      return {};
    }
  }

  /// Adds one measurement of [modelId] on this phone and returns all of them. Averaged with the
  /// earlier ones, so one run on a hot or busy phone doesn't decide the estimate alone.
  static Future<Map<String, double>> recordMeasuredRtf(String modelId, double rtf) async {
    final all = await getMeasuredRtf();
    final old = all[modelId];
    all[modelId] = old == null ? rtf : old * 0.6 + rtf * 0.4;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_measuredRtfKey, jsonEncode(all));
    return all;
  }

  static Future<String?> getSelectedId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_selectedModelKey);
  }

  static Future<void> setSelectedId(String? id) async {
    final prefs = await SharedPreferences.getInstance();
    if (id == null) {
      await prefs.remove(_selectedModelKey);
    } else {
      await prefs.setString(_selectedModelKey, id);
    }
  }
}
