#!/usr/bin/env bash
# Speed benchmark of the speech engines on a connected Android phone.
#
#   tool/phone_bench.sh [model ids...]     (default: all models below)
#
# Copies the voice messages from asr_bench/audio and the models from asr_bench/models to the
# phone, runs integration_test/engine_benchmark_test.dart there and pulls the results to
# asr_bench/results/. It uses its own app id (".bench"), so the installed app and its models are
# not touched. The bench app and its ~3.7 GB of files are removed at the end; KEEP=1 keeps them
# for another run.
set -euo pipefail
cd "$(dirname "$0")/.."

export PHONE_BENCH=1 # makes android/app/build.gradle.kts add the .bench suffix
PKG=de.equirinya.chat_transcribe_shorten.bench
B=asr_bench
M=$B/models
REMOTE=files/bench # in the app's private storage, reached with run-as (debug builds only)
STAGE=$B/tools/phone-stage

# catalog id -> "app file name=source file" pairs
declare -A MODELS=(
  [parakeet_tdt_v3_int8]="encoder.onnx=$M/parakeet_v3/encoder.int8.onnx decoder.onnx=$M/parakeet_v3/decoder.int8.onnx joiner.onnx=$M/parakeet_v3/joiner.int8.onnx tokens.txt=$M/parakeet_v3/tokens.txt"
  [cohere2_nano_tc_q8]="model.gguf=$M/nano_tc_q8/model.gguf"
  [cohere2_nano_tc_q4]="model.gguf=$M/nano_tc_q4/model.gguf"
  [cohere2_full_tc_q4]="model.gguf=$M/cohere2_full_q4/model.gguf"
  [kroko_de]="encoder.onnx=$M/kroko_de/encoder.onnx decoder.onnx=$M/kroko_de/decoder.onnx joiner.onnx=$M/kroko_de/joiner.onnx tokens.txt=$M/kroko_de/tokens.txt"
)
IDS=("$@")
[ ${#IDS[@]} -eq 0 ] && IDS=(parakeet_tdt_v3_int8 kroko_de cohere2_nano_tc_q8 cohere2_nano_tc_q4 cohere2_full_tc_q4)

DEVICE=$(adb get-serialno)
echo "Phone: $(adb shell getprop ro.product.model) ($DEVICE)"

locked() { adb shell dumpsys window </dev/null | grep "isKeyguardShowing=true" >/dev/null; }
if locked; then echo "The phone is locked. Unlock it and start again." >&2; exit 1; fi

# 1. Install the bench app first, its private storage has to exist for the files copied below.
flutter build apk --debug
adb install -r build/app/outputs/flutter-apk/app-debug.apk

# 2. Audio as 16 kHz mono WAV.
mkdir -p "$STAGE/audio"
for f in "$B"/audio/*.opus; do
  out="$STAGE/audio/$(basename "${f%.opus}").wav"
  [ -f "$out" ] || ffmpeg -nostdin -loglevel error -y -i "$f" -ar 16000 -ac 1 -sample_fmt s16 -c:a pcm_s16le "$out"
done

# 3. Copy audio and models (only what is missing or changed in size). Streamed straight into the
#    app's storage: files pushed to Android/data belong to the shell and are unreadable for the app.
app() { adb shell "run-as $PKG $1" </dev/null | tr -d '\r'; }
push() { # local remote
  local size
  size=$(stat -Lc %s "$1")
  [ "$size" = "$(app "stat -c %s '$2' 2>/dev/null" || true)" ] && return
  echo "Copying $(basename "$(dirname "$2")")/$(basename "$2") ($((size / 1000000)) MB)"
  adb shell -T "run-as $PKG sh -c 'cat > \"$2\"'" < "$1"
  if [ "$size" != "$(app "stat -c %s '$2'")" ]; then echo "Copy failed: $2" >&2; exit 1; fi
}
app "mkdir -p $REMOTE/audio $REMOTE/models"
app "rm -f $REMOTE/results.json"
for f in "$STAGE"/audio/*.wav; do push "$f" "$REMOTE/audio/$(basename "$f")"; done
# Remove models that are not part of this run.
for d in $(app "ls $REMOTE/models"); do
  [[ " ${IDS[*]} " == *" $d "* ]] || app "rm -rf $REMOTE/models/$d"
done
for id in "${IDS[@]}"; do
  app "mkdir -p $REMOTE/models/$id"
  push "$M/silero_vad.onnx" "$REMOTE/models/$id/silero_vad.onnx"
  for pair in ${MODELS[$id]}; do
    push "${pair#*=}" "$REMOTE/models/$id/${pair%%=*}"
  done
done

# 4. Run, then fetch the results.
# Keep the screen on meanwhile. Behind the lock screen Android gives the app only part of the
# CPU (measured: 5x slower), so such a run is useless: don't start it, and stop it if it happens.
if locked; then echo "The phone is locked. Unlock it and start again." >&2; exit 1; fi
(while sleep 10; do
  if locked; then
    echo "The phone was locked: stopping, the results would be wrong." >&2
    adb shell am force-stop "$PKG" </dev/null
    kill $$
    exit
  fi
  adb shell input keyevent KEYCODE_WAKEUP </dev/null
done) &
WAKE=$!
trap 'kill $WAKE 2>/dev/null' EXIT
# --no-uninstall: otherwise Flutter removes the app, and the results with it, before the pull.
flutter test integration_test/engine_benchmark_test.dart -d "$DEVICE" --no-uninstall \
  --dart-define=THREADS="${THREADS:-2,4}" | grep -E "BENCH|passed|failed|Error|error" || true
out="$B/results/phone-$(date +%Y%m%d-%H%M%S).json"
adb exec-out "run-as $PKG cat $REMOTE/results.json" > "$out"
[ -n "${KEEP:-}" ] || adb uninstall "$PKG"
"$B"/.venv/bin/python tool/score_phone_bench.py "$out"
