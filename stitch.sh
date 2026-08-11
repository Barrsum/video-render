#!/bin/bash
# Per-language fan-in for the daily horoscope farm.
#   stitch.sh "<Language>" "<JOB>"
#
# Pulls back the 13 clips that language's render jobs produced, concatenates the
# master with the unmodified 9-aggregate-video.py, pushes it to the share, and
# only then publishes to YouTube.
set -euo pipefail

LANG_NAME="$1"; JOB="$2"

AZ=(--account-name "$STORAGE" --sas-token "$AZURE_SAS" -s "$SHARE")
say() { echo "::group::$*"; }
end() { echo "::endgroup::"; }

fetch()     { az storage file download "${AZ[@]}" -p "$1" --dest "$2" -o none; }
fetch_opt() { az storage file download "${AZ[@]}" -p "$1" --dest "$2" -o none 2>/dev/null || true; }

# Azure Files has no mkdir -p, and `az storage file upload` will not create
# parents. Create each level so we can upload a file straight from where it
# already is, instead of copying multi-GB files around a 14 GB runner disk.
azdir() {
  local path="" seg
  for seg in $(echo "$1" | tr '/' ' '); do
    path="${path:+$path/}$seg"
    az storage directory create "${AZ[@]}" -n "$path" -o none >/dev/null 2>&1 || true
  done
}

ZODIACS=(Aries Taurus Gemini Cancer Leo Virgo Libra Scorpio Sagittarius Capricorn Aquarius Pisces)

echo "=== STITCH $LANG_NAME   (job $JOB) ==="
START=$(date +%s)

WORK="work"
DAY="$WORK/output/Daily_Reports/$JOB"
VIDEOS="$DAY/$LANG_NAME/videos_16_9"
mkdir -p "$VIDEOS" "$WORK/output" "$WORK/tokens" \
         "$WORK/assets/intro" "$WORK/assets/transitions_16_9/$LANG_NAME" \
         "$WORK/thumbnails/$LANG_NAME"

say "Fetching render scripts"
fetch "$JOB/code.zip" .
unzip -oq code.zip -d "$WORK"
end

say "Fetching clips rendered by the matrix"
az storage file download-batch "${AZ[@]}" -d "$VIDEOS" \
  --pattern "$JOB/clips/$LANG_NAME/*" -o none
# download-batch recreates the share's directory tree under -d; flatten it.
find "$VIDEOS" -mindepth 2 -name '*.mp4' -exec mv -f {} "$VIDEOS"/ \;
find "$VIDEOS" -mindepth 1 -type d -empty -delete
ls -lh "$VIDEOS"
end

# 9-aggregate-video.py silently skips any sign whose clip is missing, which
# would publish a master quietly missing a zodiac. Refuse to do that: fail this
# language loudly and leave the other three to publish normally.
say "Verifying all 13 clips are present"
MISSING=()
[ -s "$VIDEOS/00_Intro_16_9.mp4" ] || MISSING+=("intro")
for s in "${ZODIACS[@]}"; do
  [ -s "$VIDEOS/${s}_16_9.mp4" ] || MISSING+=("$s")
done
if [ ${#MISSING[@]} -gt 0 ]; then
  echo "::error::$LANG_NAME is missing ${#MISSING[@]} clip(s): ${MISSING[*]}"
  echo "Re-run the failed render jobs, then re-dispatch with only=$LANG_NAME."
  exit 1
fi
echo "all 13 present"
end

say "Fetching cinematic intro + transitions"
fetch "$JOB/work/output/horoscope_data.json" "$WORK/output"
for c in i1 i2 i3 g1 g2 g3; do
  fetch_opt "assets/intro/${c}.mp4" "$WORK/assets/intro"
done
az storage file download-batch "${AZ[@]}" -d "$WORK/assets/transitions_16_9/$LANG_NAME" \
  --pattern "assets/transitions_16_9/$LANG_NAME/*" -o none
find "$WORK/assets/transitions_16_9/$LANG_NAME" -mindepth 2 -name '*.mp4' \
  -exec mv -f {} "$WORK/assets/transitions_16_9/$LANG_NAME"/ \;
find "$WORK/assets/transitions_16_9/$LANG_NAME" -mindepth 1 -type d -empty -delete
ls "$WORK/assets/intro" "$WORK/assets/transitions_16_9/$LANG_NAME"
end

say "Stitching master"
cd "$WORK"
python 9-aggregate-video.py "$LANG_NAME"
cd ..
MASTER="$DAY/${JOB}_${LANG_NAME}_Master_16_9.mp4"
if [ ! -s "$MASTER" ]; then
  echo "::error::stitch produced no master for $LANG_NAME"
  exit 1
fi
ls -lh "$MASTER"
end

# ------------------------------------------------------------------------
# Save before risking. The master goes to the share BEFORE the upload, so a
# YouTube failure never destroys work that took the whole matrix to produce.
# ------------------------------------------------------------------------
say "Pushing master to the share"
# Uploaded in place. Copying it to an outbox/ first would put a second ~2.5 GB
# on a runner that only has ~14 GB, on top of the 13 clips and the master.
azdir "$JOB/outputs/$LANG_NAME"
az storage file upload "${AZ[@]}" --source "$MASTER" \
  -p "$JOB/outputs/$LANG_NAME/$(basename "$MASTER")" -o none
echo "master is safe on the share regardless of what the upload does"
df -h . | tail -1
end

UPLOAD_STATUS="skipped"
if [ "${DO_UPLOAD:-false}" = "true" ]; then
  say "Publishing to YouTube"
  LOWER=$(echo "$LANG_NAME" | tr '[:upper:]' '[:lower:]')
  fetch     "$JOB/secrets/tokens/token_${LOWER}.json" "$WORK/tokens"
  fetch     "$JOB/secrets/client_secret.json"         "$WORK"
  fetch     "$JOB/work/output/Daily_Reports/$JOB/$LANG_NAME/api_payload.json" "$DAY/$LANG_NAME"
  fetch_opt "$JOB/work/thumbnails/$LANG_NAME/${JOB}.png" "$WORK/thumbnails/$LANG_NAME"

  # Non-fatal on purpose: the master is already on the share, and a quota
  # rejection must not mark the run failed or lose the video.
  set +e
  ( cd "$WORK" && python 11-youtube-publisher.py "$LANG_NAME" ) 2>&1 | tee upload.log
  UP_RC=${PIPESTATUS[0]}
  set -e

  if [ "$UP_RC" -eq 0 ] && grep -q "uploaded successfully" upload.log; then
    UPLOAD_STATUS="uploaded"
    echo "✅ published $LANG_NAME"
  elif grep -qiE "quotaExceeded|uploadLimitExceeded|exceeded your.*quota" upload.log; then
    UPLOAD_STATUS="quota_exceeded"
    echo "::warning::QUOTA EXCEEDED for $LANG_NAME — master is on the share, retry later"
  else
    UPLOAD_STATUS="failed"
    echo "::warning::upload failed for $LANG_NAME (rc=$UP_RC) — master is on the share"
    tail -30 upload.log || true
  fi
  end
else
  echo "DO_UPLOAD not true - skipping YouTube"
fi

say "Recording status"
mkdir -p status
printf '{"language":"%s","status":"%s","stitched":true}\n' "$LANG_NAME" "$UPLOAD_STATUS" \
  > "status/${LANG_NAME}.json"
cat "status/${LANG_NAME}.json"
az storage file upload-batch --account-name "$STORAGE" --sas-token "$AZURE_SAS" \
  --destination "$SHARE" --destination-path "$JOB/status" --source status -o none
end

echo "=== done $LANG_NAME in $(( ($(date +%s) - START) / 60 )) min ($UPLOAD_STATUS) ==="
