import 'dart:io';
import 'dart:math';

import 'package:chat_transcribe_shorten/transcribe.dart';
import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'model_manager.dart';
import 'model_settings.dart';

class TranscribePage extends StatefulWidget {
  const TranscribePage({
    super.key,
    required this.filePath,
    required this.onTranscriptionComplete,
    required this.audioJumpTo,
    required this.playbackPosition,
  });

  final String filePath;
  final Function(String) onTranscriptionComplete;
  final Function(int) audioJumpTo;

  /// Current audio position for the follow-along text: words already played are shown
  /// in full colour, the rest greyed out. Null shows the whole text in full colour.
  final ValueListenable<Duration?> playbackPosition;

  @override
  State<TranscribePage> createState() => _TranscribePageState();
}

/// One transcript word with the audio span it covers, in milliseconds.
class _TimedWord {
  final String text;
  final int startMs;
  final int endMs;

  const _TimedWord(this.text, this.startMs, this.endMs);

  /// How lit the word is at [positionMs], 0 (grey) to 1 (full colour). A word fades in over
  /// the [_leadMs] before it starts, so it is fully lit while it is spoken, and tapping a word
  /// (which seeks to its start) lights that word rather than the one before it.
  double progress(int positionMs) => ((positionMs - startMs + _leadMs) / _leadMs).clamp(0.0, 1.0);

  static const _leadMs = 250;
}

/// Splits segments into words with start and end times. Uses the model's word timestamps
/// where available; otherwise spreads the segment's span over its words by length.
List<_TimedWord> _timedWords(List<Segment> segments) {
  final words = <_TimedWord>[];
  for (final seg in segments) {
    final texts = seg.text.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (texts.isEmpty) continue;
    final segStart = seg.fromTs.inMilliseconds;
    final segEnd = seg.toTs.inMilliseconds;

    final List<int> starts;
    if (seg.wordStarts != null && seg.wordStarts!.length == texts.length) {
      starts = [for (final d in seg.wordStarts!) d.inMilliseconds];
    } else {
      final totalChars = texts.fold<int>(0, (sum, w) => sum + w.length + 1);
      starts = [];
      var chars = 0;
      for (final w in texts) {
        starts.add(segStart + ((segEnd - segStart) * chars / totalChars).round());
        chars += w.length + 1;
      }
    }

    for (var i = 0; i < texts.length; i++) {
      final end = i + 1 < texts.length ? starts[i + 1] : max(segEnd, starts[i]);
      words.add(_TimedWord(texts[i], starts[i], max(end, starts[i] + 1)));
    }
  }
  return words;
}

class _TranscribePageState extends State<TranscribePage> {
  List<Segment> segments = [];
  bool loading = false;

  /// The model that made the current transcript. Transcribing again only makes sense with a
  /// different one, so the refresh button shows only once another model is selected.
  String? transcriptModelId;

  bool get modelChanged {
    final active = ModelStore.instance.activeId;
    return active != null && transcriptModelId != null && active != transcriptModelId;
  }

  void _modelsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    ModelStore.instance.addListener(_modelsChanged);
    // Fake transcript for working on the layout without a model:
    // flutter run --dart-define=FAKE_TRANSCRIPT=true
    if (const bool.fromEnvironment('FAKE_TRANSCRIPT')) {
      loading = true;
      segments = [
        for (int i = 0; i < 20; i++)
          Segment(
            text: 'Das ist ein Testsegment.',
            fromTs: Duration(seconds: i),
            toTs: Duration(seconds: i + 1),
          ),
      ];
    } else {
      transcribe();
    }
  }

  void transcribe() async {
    setState(() {
      segments = [];
      loading = true;
    });

    String? convertedPath;

    var active = await ModelManager.getActiveModel();
    if (active == null) {
      // no model selected or not downloaded → show dialog
      var result = await ModelDownloadDialog.show(context);
      if (result == null) {
        setState(() {
          loading = false;
        });
        return;
      } else {
        active = await ModelManager.getActiveModel();
      }
    }

    try {
      // Convert input to 16 kHz mono PCM WAV — still needed for arbitrary formats.
      final tempDir = await getTemporaryDirectory();
      convertedPath = '${tempDir.path}/converted_audio.wav';

      final convertSession = await FFmpegKit.execute(
        '-y -i "${widget.filePath}" -ar 16000 -ac 1 -sample_fmt s16 -c:a pcm_s16le "$convertedPath"',
      );
      if (!ReturnCode.isSuccess(await convertSession.getReturnCode())) {
        throw Exception('FFmpeg conversion failed');
      }

      // Stream segments as they arrive from the isolate.
      final language = await ModelManager.getTranscriptionLanguage();
      // Behind the lock screen or in the background Android slows the app down a lot (measured
      // 5x), so such a run says nothing about the phone's speed and isn't recorded.
      var inForeground = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      final lifecycle = AppLifecycleListener(
        onStateChange: (s) {
          if (s != AppLifecycleState.resumed) inForeground = false;
        },
      );
      final modelId = active!.def.id;
      transcriptModelId = modelId;
      try {
        await for (final seg in transcribeStream(
          convertedPath,
          active.path,
          active.def.modelType,
          streaming: active.def.streaming,
          language: language,
          engine: active.def.engine,
          onStats: (s) {
            if (kDebugMode) print('Transcription $modelId: $s${inForeground ? '' : ' (in the background, not recorded)'}');
            if (inForeground) ModelStore.instance.recordSpeed(modelId, Duration(milliseconds: s.audioMs), s.rtf);
          },
        )) {
          if (!mounted) break;
          setState(() => segments.add(seg));
        }
      } finally {
        lifecycle.dispose();
      }

      if (mounted) {
        setState(() => loading = false);
        widget.onTranscriptionComplete(segments.map((s) => s.text).join(' '));
      }
    } catch (e, st) {
      if (kDebugMode) {
        print('Error during transcription: $e');
        print('Stack trace: $st');
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error during transcription: $e')));
        setState(() {
          segments = [];
          loading = false;
        });
      }
    } finally {
      // Clean up the converted WAV.
      if (convertedPath != null) {
        final f = File(convertedPath);
        if (await f.exists()) await f.delete();
      }
    }
  }

  @override
  void dispose() {
    ModelStore.instance.removeListener(_modelsChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final words = _timedWords(segments);
    return Card(
      color: Color.alphaBlend(Theme.of(context).colorScheme.surfaceTint.withOpacity(0.05), Theme.of(context).colorScheme.surface),
      surfaceTintColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: SelectionArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: size.width, minHeight: size.height * 0.2, maxWidth: size.width),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 16.0),
                      child: ValueListenableBuilder<Duration?>(
                        valueListenable: widget.playbackPosition,
                        builder: (context, position, _) {
                          final style = Theme.of(context).textTheme.bodyLarge ?? const TextStyle();
                          final played = style.color ?? Theme.of(context).colorScheme.onSurface;
                          final unplayed = played.withValues(alpha: 0.4);
                          final positionMs = position?.inMilliseconds;
                          return Wrap(
                            children: [
                              for (final word in words)
                                GestureDetector(
                                  onTap: () => widget.audioJumpTo(word.startMs),
                                  // Animates between the player's position updates so the colour
                                  // sweeps smoothly instead of stepping.
                                  child: AnimatedDefaultTextStyle(
                                    duration: const Duration(milliseconds: 120),
                                    style: style.copyWith(
                                      color: positionMs == null ? played : Color.lerp(unplayed, played, word.progress(positionMs)),
                                    ),
                                    child: Text('${word.text} '),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                  if (loading)
                    const Center(child: CupertinoActivityIndicator())
                  else if (segments.isEmpty)
                    FilledButton(onPressed: () => transcribe(), child: const Text('Transcribe'))
                  else if (modelChanged)
                    Align(
                      alignment: Alignment.bottomRight,
                      child: IconButton(
                        tooltip: 'Transcribe again with the new model',
                        onPressed: () => transcribe(),
                        icon: const Icon(Icons.refresh),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
