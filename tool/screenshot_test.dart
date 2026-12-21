// Renders the app's real pages to PNGs for the stores and the website.
//
// No phone, simulator or speech model needed: this is a widget test that draws the app at the
// exact pixel size of each device and only fakes what comes from outside (audio player, file
// storage, the recognised text). Run it through tool/screenshots.sh, which also adds the frames
// and captions, or alone:
//
//   flutter test --dart-define=FAKE_TRANSCRIPT=true tool/screenshot_test.dart
//
// Writes screenshots/<language>/<device>_<page>.png.
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:audio_waveforms/audio_waveforms.dart' show PlayerController;
import 'package:chat_transcribe_shorten/main.dart';
import 'package:chat_transcribe_shorten/model_manager.dart';
import 'package:chat_transcribe_shorten/model_settings.dart' show ModelStore;
import 'package:chat_transcribe_shorten/transcribe.dart';
import 'package:chat_transcribe_shorten/transcribe_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:system_theme/system_theme.dart';

class _Device {
  final String name;
  final Size pixels;
  final double ratio;
  final TargetPlatform platform;

  const _Device(this.name, this.pixels, this.ratio, this.platform);
}

const _devices = [
  _Device('iphone', Size(1206, 2622), 3, TargetPlatform.iOS),
  _Device('ipad', Size(2064, 2752), 2.77, TargetPlatform.iOS), // iPad mini layout, 13" pixels
  _Device('phone', Size(1080, 2280), 2.625, TargetPlatform.android),
  _Device('tablet', Size(1440, 2560), 2.4, TargetPlatform.android), // 600 dp wide, like a 7" tablet
];

/// A made-up voice message: its file name, length and the sentences the app "recognised".
class _Message {
  final String file;
  final int seconds;
  final List<String> sentences;

  const _Message(this.file, this.seconds, this.sentences);
}

const _messages = {
  'en': [
    _Message('Voice message Anna.m4a', 36, [
      "Hey, it's me! I just got off the train, so I should be at yours in about twenty minutes.",
      "Could you put the oven on already? I've got the lasagne with me, it only needs half an hour.",
      "Oh, and I couldn't find the blue folder you asked about, but I took a photo of the two pages you need.",
      'Also, Mia says hi and asks whether Saturday still works for you.',
      'We were thinking brunch around eleven, and then maybe a walk by the lake if the weather holds.',
      'Let me know, see you in a bit!',
    ]),
    _Message('Voice message Ben.m4a', 28, [
      'Hi, quick one about the trip.',
      'I booked the early train on Friday, so we leave at eight fifteen from platform six.',
      'The flat has four beds and a tiny balcony, and the owner says we can drop our bags off before noon.',
      "I'll bring the board games, can you take care of coffee and something for breakfast?",
      "Everything else we can buy there. Can't wait!",
    ]),
  ],
  'de': [
    _Message('Sprachnachricht Anna.m4a', 36, [
      'Hey, ich bin’s! Ich bin gerade aus dem Zug gestiegen und sollte in ungefähr zwanzig Minuten bei dir sein.',
      'Kannst du schon mal den Ofen anmachen? Ich habe die Lasagne dabei, die braucht nur eine halbe Stunde.',
      'Ach ja, den blauen Ordner habe ich nicht gefunden, aber ich habe dir die zwei Seiten abfotografiert.',
      'Und liebe Grüße von Mia, sie fragt, ob Samstag bei dir noch passt.',
      'Wir dachten an Brunch gegen elf und danach vielleicht einen Spaziergang am See, wenn das Wetter hält.',
      'Sag einfach Bescheid, bis gleich!',
    ]),
    _Message('Sprachnachricht Ben.m4a', 28, [
      'Hi, nur kurz wegen der Reise.',
      'Ich habe am Freitag den frühen Zug gebucht, wir fahren also um acht Uhr fünfzehn von Gleis sechs.',
      'Die Wohnung hat vier Betten und einen kleinen Balkon, und unsere Taschen dürfen wir schon vor zwölf abstellen.',
      'Ich bringe die Brettspiele mit, kümmerst du dich um Kaffee und etwas zum Frühstück?',
      'Alles andere kaufen wir dort. Ich freue mich!',
    ]),
  ],
};

/// Models shown as downloaded; the first one is in use.
// The first is the selected one: High, which new users get by default.
const _downloadedIds = ['cohere2_nano_tc_q4', 'parakeet_tdt_v3_int8'];

const _waveforms = MethodChannel('simform_audio_waveforms_plugin/methods');

int _messageMs = 0;
int _waveformBars = 0;

void main() {
  late Directory storage;

  setUpAll(() async {
    await _loadFonts();
    storage = await Directory.systemTemp.createTemp('transcriber_screenshots');
    await _fakeDownloadedModels(storage);
    _fakePlugins(storage);
  });
  tearDownAll(() => storage.delete(recursive: true));

  for (final lang in _messages.keys) {
    for (final device in _devices) {
      testWidgets('$lang ${device.name}', (tester) async {
        // ignore: invalid_use_of_visible_for_testing_member
        SharedPreferences.setMockInitialValues({'selected_model_id': _downloadedIds.first});
        SystemTheme.fallbackColor = Colors.teal; // as in main()
        debugDefaultTargetPlatformOverride = device.platform;
        debugDisableShadows = false;
        tester.view.physicalSize = device.pixels;
        tester.view.devicePixelRatio = device.ratio;
        // Some air at the top instead of a status bar.
        tester.view.padding = FakeViewPadding(top: 14 * device.ratio);

        // The test runs on a desktop, where the transcribe.cpp models would be left out.
        // ignore: invalid_use_of_visible_for_testing_member
        debugAbiOverride = device.platform == TargetPlatform.iOS ? Abi.iosArm64 : Abi.androidArm64;
        await tester.runAsync(ModelStore.instance.load);
        final boundary = GlobalKey();
        await tester.pumpWidget(RepaintBoundary(key: boundary, child: const MyApp()));
        await _settle(tester);

        Future<void> shoot(String page) => _save(tester, boundary, device, 'screenshots/$lang/${device.name}_$page.png');

        await shoot('start');

        // The quality slider and the model list are in Settings.
        await tester.tap(find.byIcon(Icons.settings_rounded));
        await _settle(tester);
        await tester.tap(find.byTooltip('Show all models'));
        await _settle(tester);
        await shoot('models');
        await tester.tap(find.byIcon(Icons.home_rounded));
        await _settle(tester);

        await _open(tester, _messages[lang]![0]);
        await _playTo(tester, 0.45);
        await shoot('transcript');

        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await _open(tester, _messages[lang]![1]);
        await shoot('private');

        // Flutter checks that these are back to normal at the end of a test.
        await tester.pumpWidget(const SizedBox());
        await _settle(tester);
        tester.platformDispatcher.clearPlatformBrightnessTestValue();
        tester.view.reset();
        debugDefaultTargetPlatformOverride = null;
        debugDisableShadows = true;
      });
    }
  }
}

// ─── Driving the app ─────────────────────────────────────────────────────────

/// Lets file access (real time) and animations (test time) finish.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 25; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 4)));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// Opens [message] as if it was shared to the app and puts its text in place of a transcription.
Future<void> _open(WidgetTester tester, _Message message) async {
  _messageMs = message.seconds * 1000;
  final dynamic home = tester.state(find.byType(HomePage));
  home.newFile('/messages/${message.file}');
  await _settle(tester);
  // Sent only now: the waveform widget draws what arrives while it is on screen.
  _sendFromPlayer('onCurrentExtractedWaveformData', {
    'playerKey': (home.playerController as PlayerController).playerKey,
    'progress': 1.0,
    'waveformData': _speechLoudness(_waveformBars),
  });

  final dynamic page = tester.state(find.byType(TranscribePage));
  final length = message.sentences.fold<int>(0, (sum, s) => sum + s.length);
  var at = 0;
  final segments = <Segment>[];
  for (final s in message.sentences) {
    final from = _messageMs * at ~/ length;
    at += s.length;
    segments.add(Segment(text: s, fromTs: Duration(milliseconds: from), toTs: Duration(milliseconds: _messageMs * at ~/ length)));
  }
  // ignore: avoid_dynamic_calls
  page.setState(() {
    page.segments = segments;
    page.loading = false;
  });
  await _settle(tester);
}

/// Starts playback and moves it to [fraction] of the message.
Future<void> _playTo(WidgetTester tester, double fraction) async {
  await tester.tap(find.byIcon(Icons.play_arrow_rounded));
  await _settle(tester);
  final dynamic home = tester.state(find.byType(HomePage));
  final player = home.playerController as PlayerController;
  _sendFromPlayer('onCurrentDuration', {'current': (_messageMs * fraction).round(), 'playerKey': player.playerKey});
  await _settle(tester);
}

/// An event from the native audio player to the app.
void _sendFromPlayer(String method, Map<String, Object?> arguments) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
    _waveforms.name,
    _waveforms.codec.encodeMethodCall(MethodCall(method, arguments)),
    (_) {},
  );
}

Future<void> _save(WidgetTester tester, GlobalKey key, _Device device, String path) async {
  final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: device.ratio);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(png!.buffer.asUint8List());
  });
}

// ─── What the app gets from outside ──────────────────────────────────────────

/// Widget tests draw text as boxes unless the fonts are loaded. iOS text uses Roboto as well,
/// because Apple's system font can't be redistributed.
Future<void> _loadFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT']!;
  final dir = '$flutterRoot/bin/cache/artifacts/material_fonts';
  Future<ByteData> font(String name) async => ByteData.sublistView(await File('$dir/$name').readAsBytes());

  for (final family in ['Roboto', 'CupertinoSystemText', 'CupertinoSystemDisplay', '.SF UI Text', '.SF UI Display']) {
    final loader = FontLoader(family);
    for (final weight in ['Regular', 'Medium', 'Bold']) {
      loader.addFont(font('Roboto-$weight.ttf'));
    }
    await loader.load();
  }
  await (FontLoader('MaterialIcons')..addFont(font('MaterialIcons-Regular.otf'))).load();
}

/// Empty files where the app looks for downloaded models.
Future<void> _fakeDownloadedModels(Directory storage) async {
  final catalog = (jsonDecode(await File('current_model_urls.json').readAsString()) as List)
      .map((e) => ModelDefinition.fromJson(e as Map<String, dynamic>));
  for (final def in catalog.where((d) => _downloadedIds.contains(d.id))) {
    final dir = await Directory('${storage.path}/models/${def.id}').create(recursive: true);
    await File('${dir.path}/meta.json').writeAsString(jsonEncode(def.toJson()));
    for (final f in def.files) {
      await File('${dir.path}/${f.name}').create();
    }
  }
}

void _fakePlugins(Directory storage) {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => storage.path);
  messenger.setMockMethodCallHandler(const MethodChannel('receive_sharing_intent/messages'), (call) async => null);
  messenger.setMockStreamHandler(
    const EventChannel('receive_sharing_intent/events-media'),
    MockStreamHandler.inline(onListen: (_, _) {}),
  );
  messenger.setMockMethodCallHandler(_waveforms, (call) async {
    switch (call.method) {
      case 'getDuration':
        return call.arguments['durationType'] == 0 ? 0 : _messageMs;
      case 'extractWaveformData':
        _waveformBars = call.arguments['noOfSamples'] as int;
        return <double>[];
      case 'finishMode' || 'stopExtraction':
        return null;
      default:
        return true;
    }
  });
}

/// Loudness values that look like someone talking: words of a few bars with short pauses.
List<double> _speechLoudness(int count) {
  final random = Random(7);
  final values = <double>[];
  while (values.length < count) {
    final word = 3 + random.nextInt(5);
    final peak = 0.10 + random.nextDouble() * 0.16;
    for (var i = 0; i < word; i++) {
      values.add(peak * (0.45 + 0.55 * sin(pi * (i + 0.7) / (word + 0.4))) * (0.75 + random.nextDouble() * 0.25));
    }
    values.addAll(List.filled(1 + random.nextInt(2), 0.015));
  }
  return values.sublist(0, count);
}
