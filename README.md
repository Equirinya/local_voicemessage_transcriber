# Voice Message Transcriber

Turns voice messages and other audio files into text, entirely on your device. No account, no cloud, no tracking.

[Website](https://equirinya.github.io/local_voicemessage_transcriber/) · [Privacy policy](https://equirinya.github.io/local_voicemessage_transcriber/privacy.html)

<p>
  <img src="docs/ss_transcript.png" width="220" alt="Transcript with the words highlighted during playback">
  <img src="docs/ss_start.png" width="220" alt="Start screen">
  <img src="docs/ss_models.png" width="220" alt="Quality slider and model list">
</p>

## Features

- Share a voice message from another app, or open an audio file
- Follow the text word by word during playback, and tap a word to jump there
- Playback at 1.5x or 2x speed
- Works offline once a speech model is downloaded

## Models

| Quality | Model | Languages | Download | Engine | License |
| --- | --- | --- | --- | --- | --- |
| Base | [Parakeet v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) | 25 | 674 MB | sherpa-onnx | CC-BY-4.0 |
| High (default) | [Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) | 14 | 337 MB | transcribe.cpp | Apache-2.0 |
| Ultra | [Cohere Transcribe 2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) | 14 | 1.4 GB | transcribe.cpp | Apache-2.0 |

More models are in the full list in the app's settings. The list comes from [`current_model_urls.json`](current_model_urls.json). To suggest a model, open an issue.

## Build

Android, or iOS 16 and later. With [Flutter](https://docs.flutter.dev/get-started/install) installed:

```bash
flutter pub get
flutter run
```

`tool/screenshots.sh` renders the store screenshots. It needs no phone or emulator.
