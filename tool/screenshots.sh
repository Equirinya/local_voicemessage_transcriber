#!/usr/bin/env bash
# Makes all store images: draws the app's pages (no phone or simulator needed), then frames them
# with captions for every App Store and Google Play size. Takes about two minutes.
#
#   tool/screenshots.sh
#
# Results: screenshots/<en|de>/framed/. Needs Flutter and Python with Pillow and numpy.
set -euo pipefail
cd "$(dirname "$0")/.."

export FONT_DIR="${FONT_DIR:-build/fonts}"
mkdir -p "$FONT_DIR"
for w in Bold Medium Regular; do
  [ -f "$FONT_DIR/Poppins-$w.ttf" ] || curl -fsSL -o "$FONT_DIR/Poppins-$w.ttf" \
    "https://raw.githubusercontent.com/google/fonts/main/ofl/poppins/Poppins-$w.ttf"
done

rm -rf screenshots/en screenshots/de
flutter test --no-pub --dart-define=FAKE_TRANSCRIPT=true tool/screenshot_test.dart
for lang in en de; do
  python3 .github/scripts/frame_screenshots.py "screenshots/$lang"
done

# The website shows these three, shrunk so the page loads quickly.
python3 - <<'PY'
from PIL import Image

for page in ("transcript", "start", "models"):
    shot = Image.open(f"screenshots/en/iphone_{page}.png").convert("RGB")
    shot.resize((540, round(540 * shot.height / shot.width)), Image.LANCZOS).save(f"docs/ss_{page}.png", optimize=True)
PY
