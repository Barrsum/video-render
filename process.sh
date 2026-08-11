#!/bin/bash
# Per-clip worker for the daily horoscope farm.
#   process.sh "<Language>/<Sign>|<Language>/intro" "<JOB>"
#
# Rebuilds, on a bare runner, the exact workspace layout the Modal container had:
#
#   work/
#     8-unified-video-generator.py   horoscope_config.js   (from code.zip)
#     assets/...                     (only the handful of files THIS clip needs)
#     output/horoscope_data.json     (renderer derives the date folder from it)
#     output/Daily_Reports/<JOB>/... (audio, translations, kundali, panchang)
#
# The renderer is then run completely unmodified. Nothing about the clip differs
# from a Modal render, which is the whole point of the test.
set -euo pipefail

ITEM="$1"; JOB="$2"
LANG_NAME="${ITEM%%/*}"
WHAT="${ITEM##*/}"

AZ=(--account-name "$STORAGE" --sas-token "$AZURE_SAS" -s "$SHARE")
say() { echo "::group::$*"; }
end() { echo "::endgroup::"; }

# --dest must be an EXISTING DIRECTORY - see the note in render.yml.
fetch()     { az storage file download "${AZ[@]}" -p "$1" --dest "$2" -o none; }
fetch_opt() { az storage file download "${AZ[@]}" -p "$1" --dest "$2" -o none 2>/dev/null || true; }

# Azure Files has no mkdir -p, and `az storage file upload` will not create
# parents - it fails with ParentNotFound. Create each level explicitly.
azdir() {
  local path="" seg
  for seg in $(echo "$1" | tr '/' ' '); do
    path="${path:+$path/}$seg"
    az storage directory create "${AZ[@]}" -n "$path" -o none >/dev/null 2>&1 || true
  done
}

echo "=== $LANG_NAME / $WHAT   (job $JOB) ==="
START=$(date +%s)

WORK="work"
DAY="$WORK/output/Daily_Reports/$JOB"
LANGDIR="$DAY/$LANG_NAME"
mkdir -p "$WORK/output" "$LANGDIR" "$DAY/Kundalis" \
         "$WORK/assets/full-vid" "$WORK/assets/Language/English" \
         "$WORK/assets/Language/$LANG_NAME" "$WORK/assets/intro"

# ------------------------------------------------------------------ code
say "Fetching render scripts"
fetch "$JOB/code.zip" .
unzip -oq code.zip -d "$WORK"
ls -1 "$WORK"
end

# ---------------------------------------------------------------- assets
# The renderer picks its background from the weekday of the report date
# (bg1..bg7). Resolving it here means one 2 MB download instead of the whole
# 31 MB full-vid folder on each of ~52 runners.
BG=$(python3 -c "
from datetime import datetime
try:    print(datetime.strptime('$JOB', '%B_%d_%Y').weekday() + 1)
except Exception: print(1)")

say "Fetching assets (bg$BG)"
fetch_opt "assets/full-vid/bg${BG}.png"          "$WORK/assets/full-vid"
fetch     "assets/full-vid/bg1.png"              "$WORK/assets/full-vid"
fetch     "assets/full-vid/kal_chakra.png"       "$WORK/assets/full-vid"
fetch     "assets/full-vid/text-box.png"         "$WORK/assets/full-vid"
fetch_opt "assets/Language/$LANG_NAME/daily-horoscope-box.png" "$WORK/assets/Language/$LANG_NAME"

if [ "$WHAT" = "intro" ]; then
  fetch_opt "assets/QrCode.jpeg" "$WORK/assets"
  # Welcome-hands overlay. Absence only costs the overlay, never the render,
  # so a missing w-series clip must not fail the job.
  for w in w1 w2 w3; do
    fetch_opt "assets/intro/${w}.webm" "$WORK/assets/intro"
  done
else
  fetch "assets/Language/${WHAT}.png"                  "$WORK/assets/Language"
  fetch "assets/Language/English/${WHAT}.png"          "$WORK/assets/Language/English"
  fetch_opt "assets/Language/$LANG_NAME/${WHAT}.png"   "$WORK/assets/Language/$LANG_NAME"
fi
end

# ------------------------------------------------------------------ data
say "Fetching data for $WHAT"
fetch "$JOB/work/output/horoscope_data.json" "$WORK/output"

if [ "$WHAT" = "intro" ]; then
  fetch     "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/intro.json"            "$LANGDIR"
  fetch     "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/Intro_${LANG_NAME}.wav" "$LANGDIR"
  fetch_opt "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/Plug_${LANG_NAME}.wav"  "$LANGDIR"
  fetch_opt "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/panchang_table.png"     "$LANGDIR"
else
  fetch     "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/horoscope_translated.json" "$LANGDIR"
  fetch     "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/${WHAT}.wav"               "$LANGDIR"
  fetch_opt "$JOB/work/output/Daily_Reports/$JOB/Kundalis/${WHAT}.png"                 "$DAY/Kundalis"
fi
echo "--- fetched ---"; ls -lhR "$LANGDIR" | head -30
end

# ---------------------------------------------------------------- render
say "Rendering"
cd "$WORK"
if [ "$WHAT" = "intro" ]; then
  python 8-unified-video-generator.py "$LANG_NAME" intro
  CLIP="output/Daily_Reports/$JOB/$LANG_NAME/videos_16_9/00_Intro_16_9.mp4"
else
  python 8-unified-video-generator.py "$LANG_NAME" zodiac "$WHAT"
  CLIP="output/Daily_Reports/$JOB/$LANG_NAME/videos_16_9/${WHAT}_16_9.mp4"
fi
cd ..
end

if [ ! -s "$WORK/$CLIP" ]; then
  echo "::error::renderer produced no clip for $ITEM (expected $CLIP)"
  exit 1
fi
ls -lh "$WORK/$CLIP"

# ------------------------------------------------------- push the clip back
say "Pushing clip to the share"
# Uploaded in place - no second copy of a ~235 MB clip on the runner disk.
azdir "$JOB/clips/$LANG_NAME"
az storage file upload "${AZ[@]}" --source "$WORK/$CLIP" \
  -p "$JOB/clips/$LANG_NAME/$(basename "$CLIP")" -o none
end

echo "=== done $ITEM in $(( ($(date +%s) - START) / 60 )) min ==="
