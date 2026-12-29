#!/bin/bash
# Render draft v2 screenshots: ./render.sh [lang ...]   (default: en zh-Hans ja)
# Output: out/<lang>/slideN.png at 2560x1600.
set -e
cd "$(dirname "$0")"
CHROME="${CHROME:-$(ls -d "$HOME"/Library/Caches/ms-playwright/chromium-*/chrome-mac-arm64/"Google Chrome for Testing.app"/Contents/MacOS/"Google Chrome for Testing" 2>/dev/null | tail -1)}"
[ -x "$CHROME" ] || CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
LANGS=${@:-en zh-Hans ja}
for l in $LANGS; do
  mkdir -p "out/$l"
  for n in 1 2 3 4 5; do
    "$CHROME" --headless --disable-gpu --allow-file-access-from-files --hide-scrollbars \
      --window-size=1280,800 --force-device-scale-factor=2 --virtual-time-budget=1500 \
      --screenshot="$PWD/out/$l/slide$n.png" "file://$PWD/slides.html?lang=$l&n=$n" >/dev/null 2>&1
    echo "ok $l/slide$n.png"
  done
done
