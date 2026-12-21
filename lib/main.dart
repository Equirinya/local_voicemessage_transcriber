import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:chat_transcribe_shorten/settings_page.dart';
import 'package:chat_transcribe_shorten/transcribe_page.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa_onnx;
import 'package:system_theme/system_theme.dart';
import 'package:file_picker/file_picker.dart';

import 'model_manager.dart';
import 'model_settings.dart';

// also include file picker on app start
// also for web and then include links to appstore playstore and neostore

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  sherpa_onnx.initBindings();
  SystemTheme.fallbackColor = Colors.teal;
  await SystemTheme.accentColor.load();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: SystemTheme.accentColor.accent)),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(seedColor: SystemTheme.accentColor.dark, brightness: Brightness.dark),
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  StreamSubscription<List<SharedMediaFile>>? _intentDataStreamSubscription;

  /// receive_sharing_intent delivers a share that started the app twice, through
  /// getInitialMedia() and the stream. The second one within a few seconds is dropped.
  String? _lastSharedPath;
  DateTime? _lastSharedAt;

  bool initialized = false;

  String? filePath;
  String? transcription;
  String? shortened;
  String? summary;

  int page = 0;
  int selectedText = 0;

  PlayerWaveStyle waveStyle = PlayerWaveStyle(scaleFactor: 120);

  /// The package draws white waves by default, which vanish on the light player card. Use the
  /// card's text colour instead: dimmed for the unplayed part, full for the played part.
  PlayerWaveStyle waveStyleFor(ColorScheme colors) => PlayerWaveStyle(
    scaleFactor: waveStyle.scaleFactor,
    spacing: waveStyle.spacing,
    waveThickness: waveStyle.waveThickness,
    fixedWaveColor: colors.onTertiaryContainer.withValues(alpha: 0.35),
    liveWaveColor: colors.onTertiaryContainer,
    seekLineColor: colors.onTertiaryContainer,
  );
  PlayerController playerController = PlayerController();
  StreamSubscription<PlayerState>? playerStateSubscription;
  StreamSubscription<int>? playerDurationSubscription;
  StreamSubscription<void>? playerCompletionSubscription;

  /// Playback position for the follow-along text; null until playback starts or a word
  /// is tapped, and again after the message has played to the end.
  final ValueNotifier<Duration?> followAlongPosition = ValueNotifier(null);

  /// The follow-along text greys out unplayed words only once playback was started or a word
  /// was tapped; before that the whole transcript is shown normally.
  bool followAlongActive = false;
  Duration playerTime = Duration.zero;
  double playerRate = 1.0;

  @override
  void initState() {
    super.initState();
    asyncInit();
  }

  dispose() {
    super.dispose();
    _intentDataStreamSubscription?.cancel();
    playerStateSubscription?.cancel();
    playerDurationSubscription?.cancel();
    playerCompletionSubscription?.cancel();
    followAlongPosition.dispose();
    final player = playerController;
    _guardPlayer(() async => player.dispose());
  }

  /// audio_waveforms leaves some of its futures without error handlers (waveform
  /// extraction, dispose), so a failure there would surface as an unhandled
  /// exception. Run player calls whose result nobody awaits in a guarded zone.
  void _guardPlayer(Future<void> Function() body) {
    runZonedGuarded(body, (e, _) => debugPrint('Audio player error: $e'));
  }

  void _attachPlayer() {
    playerStateSubscription = playerController.onPlayerStateChanged.listen((playerState) async {
      setState(() {});
      playerTime = Duration(milliseconds: await playerController.getDuration(playerState.isPlaying ? DurationType.current : DurationType.max));
    });
    playerDurationSubscription = playerController.onCurrentDurationChanged.listen((ms) async {
      if (followAlongActive) followAlongPosition.value = Duration(milliseconds: ms);
      setState(() {
        playerTime = Duration(milliseconds: ms);
      });
    });
    playerCompletionSubscription = playerController.onCompletion.listen((_) {
      followAlongActive = false;
      followAlongPosition.value = null;
    });
  }

  void asyncInit() async {
    final active = await ModelManager.getActiveModel();

    // A voice message shared into the app while it is running
    _intentDataStreamSubscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      _handleShared,
      onError: (err) => debugPrint("Share stream error: $err"),
    );

    // A voice message whose share started the app
    ReceiveSharingIntent.instance.getInitialMedia().then((value) {
      _handleShared(value);
      ReceiveSharingIntent.instance.reset();
    }).catchError((err) => debugPrint("Initial share error: $err"));

    _attachPlayer();

    setState(() {
      initialized = true;
    });

    // Ask for a model once the start screen is drawn, so the dialog has the app behind it
    // (not a black screen). Not awaited, so shared files still arrive meanwhile.
    if (active == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ModelDownloadDialog.show(context);
      });
    }
  }

  void reset() async {
    setState(() {
      filePath = null;
      transcription = null;
      shortened = null;
      summary = null;
      selectedText = 0;
    });
  }

  void _handleShared(List<SharedMediaFile> shared) {
    debugPrint("Shared: ${shared.map((f) => f.path).join(",")}");
    final path = shared
        .where((f) => f.type != SharedMediaType.text && f.type != SharedMediaType.url)
        .firstOrNull
        ?.path;
    if (path == null || !mounted) return;
    final now = DateTime.now();
    if (path == _lastSharedPath && _lastSharedAt != null && now.difference(_lastSharedAt!) < const Duration(seconds: 5)) return;
    _lastSharedPath = path;
    _lastSharedAt = now;
    newFile(path);
  }

  Future<void> newFile(String? path) async {
    if (path == null) return;
    // A PlayerController can't load a second file: audio_waveforms 2.0.2 stops the
    // first, already released waveform extractor again and throws "codec is
    // released already". So every file gets a fresh controller. The new one is
    // created before the old one is disposed, which keeps the plugin's shared
    // streams alive.
    final old = playerController;
    playerStateSubscription?.cancel();
    playerDurationSubscription?.cancel();
    playerCompletionSubscription?.cancel();
    // Position updates every 100 ms (default 200) so the follow-along text moves smoothly.
    playerController = PlayerController()..updateFrequency = UpdateFrequency.medium;
    _attachPlayer();
    _guardPlayer(() async => old.dispose());
    followAlongActive = false;
    followAlongPosition.value = null;

    final noOfSamples = waveStyle.getSamplesForWidth(MediaQuery.of(context).size.width * 0.5);
    final player = playerController;
    _guardPlayer(() async {
      await player.preparePlayer(path: path, shouldExtractWaveform: true, noOfSamples: noOfSamples);
      // Keep the player alive at the end (the default releases it), so tapping a word
      // or pressing play still works after the message has been played once.
      await player.setFinishMode(finishMode: FinishMode.pause);
    });
    setState(() {
      reset();
      filePath = path;
      playerTime = Duration.zero;
      playerRate = 1.0;
    });
  }

  void shorten() async {
    if (transcription == null || transcription!.isEmpty) {
      setState(() {
        shortened = null;
      });
      return;
    }

    setState(() {
      shortened = "";
    });

    setState(() {});
  }

  void summarize() async {
    if (transcription == null || transcription!.isEmpty) {
      setState(() {
        summary = null;
      });
      return;
    }
    setState(() {
      summary = "";
    });

    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (!initialized) return const Scaffold(body: Center(child: CupertinoActivityIndicator()));
    return Scaffold(
      body: IndexedStack(
        index: page,
        children: [
          SafeArea(
            child: filePath != null
                ? Column(
                    mainAxisSize: MainAxisSize.max,
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(8.0),
                        child: IntrinsicWidth(
                          child: Card(
                            color: Theme.of(context).colorScheme.tertiaryContainer,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.max,
                                  children: [
                                    IconButton(
                                      onPressed: () async {
                                        playerController.playerState.isPlaying
                                            ? await playerController.pausePlayer()
                                            : await playerController.startPlayer();
                                        followAlongActive = true;
                                        setState(() {});
                                      },
                                      icon: Icon(playerController.playerState.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                                    ),
                                    Expanded(
                                      child: AudioFileWaveforms(
                                        key: ObjectKey(playerController),
                                        playerController: playerController,
                                        waveformType: WaveformType.fitWidth,
                                        animationDuration: const Duration(milliseconds: 100),
                                        playerWaveStyle: waveStyleFor(Theme.of(context).colorScheme),
                                        enableSeekGesture: true,
                                        size: Size(MediaQuery.of(context).size.width * 0.9 - (4 * 48), MediaQuery.of(context).size.height * 0.05),
                                      ),
                                    ),
                                    IconButton(
                                      onPressed: () async {
                                        final current = await playerController.getDuration(DurationType.current);
                                        await playerController.seekTo(max(0, current - 10000));
                                      },
                                      icon: const Icon(Icons.replay_10_rounded),
                                    ),
                                    IconButton(
                                      onPressed: () async {
                                        final current = await playerController.getDuration(DurationType.current);
                                        await playerController.seekTo(current + 10000);
                                      },
                                      icon: const Icon(Icons.forward_10_rounded),
                                    ),
                                    //set Player rate to 1x, 1.5x, 2x
                                    IconButton(
                                      onPressed: () async {
                                        playerRate = playerRate == 1.0
                                            ? 1.5
                                            : playerRate == 1.5
                                            ? 2.0
                                            : 1.0;
                                        await playerController.setRate(playerRate);
                                        setState(() {});
                                      },
                                      icon: Text("${playerRate}x", style: Theme.of(context).textTheme.labelSmall),
                                    ),
                                  ],
                                ),
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8.0),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        filePath!.split("/").last,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.labelSmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                                      ),
                                      Text(
                                        "${playerTime.inHours > 0 ? "${playerTime.inHours}:" : ""}${playerTime.inMinutes.remainder(60).toString().padLeft(2, "0")}:${playerTime.inSeconds.remainder(60).toString().padLeft(2, "0")}",
                                        style: Theme.of(
                                          context,
                                        ).textTheme.labelSmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      // SegmentedButton(
                      //   multiSelectionEnabled: false,
                      //   segments: const <ButtonSegment<int>>[
                      //     ButtonSegment(
                      //       value: 0,
                      //       icon: Icon(Icons.transcribe),
                      //       label: Text("Transcript"),
                      //     ),
                      //     ButtonSegment(
                      //       value: 1,
                      //       icon: Icon(Icons.short_text),
                      //       label: Text("Shortened"),
                      //     ),
                      //     ButtonSegment(
                      //       value: 2,
                      //       icon: Icon(Icons.summarize),
                      //       label: Text("Summary"),
                      //     ),
                      //   ],
                      //   selected: <int>{selectedText},
                      //   onSelectionChanged: (Set<int> newSelection) {
                      //     setState(() {
                      //       selectedText = newSelection.first;
                      //     });
                      //     if (selectedText >= 1 && [transcription, shortened, summary][selectedText] == null) [transcribe, shorten, summarize][selectedText]();
                      //   },
                      // ),
                      Expanded(
                        child: TranscribePage(
                          key: ValueKey(filePath),
                          filePath: filePath!,
                          onTranscriptionComplete: (text) {
                            setState(() {
                              transcription = text;
                            });
                          },
                          audioJumpTo: (int ms) async {
                            followAlongActive = true;
                            followAlongPosition.value = Duration(milliseconds: ms);
                            await playerController.seekTo(ms);
                          },
                          playbackPosition: followAlongPosition,
                        ),
                      ),
                    ],
                  )
                : Column(
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Center(
                              child: SizedBox(
                                width: MediaQuery.of(context).size.width * 0.6,
                                child: Text("Share a voice message to get started or select from your files:", textAlign: TextAlign.center,),
                              ),
                            ),
                            const SizedBox(height: 16),
                            FilledButton.icon(
                              onPressed: () async {
                                // On iOS FileType.audio opens the Apple Music library, which holds
                                // no voice messages, so show the Files app there instead.
                                final result = await FilePicker.pickFiles(type: Platform.isIOS ? FileType.any : FileType.audio, allowMultiple: false);
                                final path = result?.files.single.path;
                                if (path != null) newFile(path);
                              },
                              icon: const Icon(Icons.audio_file),
                              label: const Text("Select File"),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
          ),
          SettingsPage(),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: page,
        onTap: (index) {
          setState(() {
            page = index;
          });
        },
        showSelectedLabels: false,
        showUnselectedLabels: false,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home_rounded), label: "Home"),
          BottomNavigationBarItem(icon: Icon(Icons.settings_rounded), label: "Settings"),
        ],
      ),
    );
  }
}
