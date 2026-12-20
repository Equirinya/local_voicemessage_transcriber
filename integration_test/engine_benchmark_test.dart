// On-device speed benchmark of the speech engines (sherpa-onnx vs transcribe.cpp).
//
// Runs the app's own transcription code on every model and audio file found in
//   <app files>/bench/models/<catalog id>/   (same file names as the app's model folders)
//   <app files>/bench/audio/*.wav            (16 kHz mono 16-bit)
// and writes the timings and transcripts to <app files>/bench/results.json.
// The folders are filled over adb (run-as) by tool/phone_bench.sh, which also runs this test.
import 'dart:convert';
import 'dart:io';

import 'package:chat_transcribe_shorten/model_manager.dart';
import 'package:chat_transcribe_shorten/transcribe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa_onnx;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('engine benchmark', (tester) async {
    sherpa_onnx.initBindings();
    final bench = Directory('${(await getApplicationSupportDirectory()).path}/bench');
    final catalog = {for (final d in await ModelManager.fetchCatalog()) d.id: d};
    final audio = (await Directory('${bench.path}/audio').list().where((f) => f.path.endsWith('.wav')).toList())
      ..sort((a, b) => a.path.compareTo(b.path));
    final modelDirs = (await Directory('${bench.path}/models').list().where((e) => e is Directory).cast<Directory>().toList())
      ..sort((a, b) => a.path.compareTo(b.path));
    final threadCounts = const String.fromEnvironment('THREADS', defaultValue: '2,4').split(',').map(int.parse);
    final results = <Map<String, dynamic>>[];

    for (final dir in modelDirs) {
      final def = catalog[dir.path.split('/').last];
      if (def == null) continue;
      for (final threads in threadCounts) {
        // Let the phone cool down, so later models aren't slowed by the heat of earlier ones.
        if (results.isNotEmpty) await Future<void>.delayed(const Duration(seconds: 30));
        for (final wav in audio) {
          TranscribeStats? stats;
          var withWordTimes = 0;
          final segments = <String>[];
          final watch = Stopwatch()..start();
          int? firstSegmentMs;
          await for (final seg in transcribeStream(
            wav.path,
            dir.path,
            def.modelType,
            streaming: def.streaming,
            language: 'de',
            engine: def.engine,
            threads: threads,
            onStats: (s) => stats = s,
          )) {
            firstSegmentMs ??= watch.elapsedMilliseconds;
            segments.add(seg.text);
            if (seg.wordStarts != null) withWordTimes++;
          }
          final row = {
            'model': def.id,
            'engine': def.engine,
            'threads': threads,
            'audio': wav.path.split('/').last,
            'audio_ms': stats?.audioMs,
            'load_ms': stats?.loadMs,
            'decode_ms': stats?.decodeMs,
            'rtf': stats?.rtf,
            'first_segment_ms': firstSegmentMs,
            'total_ms': watch.elapsedMilliseconds,
            'segments': segments.length,
            'segments_with_word_times': withWordTimes,
            'text': segments.join(' '),
          };
          results.add(row);
          // ignore: avoid_print
          print('BENCH ${def.id} t=$threads ${row['audio']}: $stats, first segment after ${firstSegmentMs}ms, '
              'word times $withWordTimes/${segments.length}');
          await File('${bench.path}/results.json').writeAsString(const JsonEncoder.withIndent(' ').convert(results));
        }
      }
    }
    expect(results, isNotEmpty);
  }, timeout: const Timeout(Duration(hours: 2)));
}
