#!/usr/bin/env bash
#
# convert-photos.sh
# Sort photos by capture time (EXIF/XMP), convert to PNG,
# rename to IMG_xxxx.png into <TARGET>/Pics.
# Originals are NOT deleted unless -D is given.
#
# Usage:
#   ./convert-photos.sh [options] [TARGET_DIR]
#
# Options:
#   -t DIR    Target dir. Default: /DATA/nas/NAS-CASAOS/Photos
#   -o NAME   Output subfolder name. Default: Pics
#   -n        Dry run (do not write files)
#   -D        Delete originals after successful conversion
#   -h        Help
#

set -u
set -o pipefail

# ---------- DEFAULTS ----------
TARGET="/DATA/nas/NAS-CASAOS/Photos"
OUTSUB="Pics"
DRYRUN=0
DELETE_ORIG=0

# ---------- ARGS ----------
while getopts ":t:o:nDh" opt; do
  case "$opt" in
    t) TARGET="$OPTARG" ;;
    o) OUTSUB="$OPTARG" ;;
    n) DRYRUN=1 ;;
    D) DELETE_ORIG=1 ;;
    h)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    \?)
      echo "Unknown option: -$OPTARG" >&2
      exit 2
      ;;
    :)
      echo "Option -$OPTARG requires an argument." >&2
      exit 2
      ;;
  esac
done
shift $((OPTIND - 1))
[ $# -gt 0 ] && TARGET="$1"

TARGET="${TARGET%/}"
PICS="${TARGET}/${OUTSUB}"
MANIFEST="${PICS}/_processed.txt"

# ---------- EXTENSIONS ----------
IMG_EXT=" jpg jpeg png bmp gif webp tiff tif heic heif avif raw cr2 nef arw "
VID_EXT=" mp4 mov avi mkv wmv flv webm m4v 3gp mpg mpeg "

# ---------- CHECKS ----------
[ -d "$TARGET" ] || { echo "ERROR: target not found: $TARGET" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1; }

if need exiftool; then HAVE_EXIFTOOL=1; else
  HAVE_EXIFTOOL=0
  echo "WARN: exiftool not found -> will fallback to mtime" >&2
fi

if need magick; then CONVERT_CMD="magick"
elif need convert; then CONVERT_CMD="convert"
else
  CONVERT_CMD=""
  echo "ERROR: ImageMagick (magick/convert) is required" >&2
  exit 1
fi

# ---------- HELPERS ----------
is_img_ext() {
  local e="${1##*.}"; e="${e,,}"
  [[ "$IMG_EXT" == *" $e "* ]]
}
is_vid_ext() {
  local e="${1##*.}"; e="${e,,}"
  [[ "$VID_EXT" == *" $e "* ]]
}

# Read capture time. Prints: "<epoch>\t<source>"
# Priority: DateTimeOriginal > CreateDate > ModifyDate > mtime
get_capture_time() {
  local f="$1" raw="" ts="" src=""
  if [ "$HAVE_EXIFTOOL" -eq 1 ]; then
    raw=$(exiftool -s3 -j \
            -DateTimeOriginal -CreateDate -ModifyDate \
            -d "%Y-%m-%dT%H:%M:%S" -- "$f" 2>/dev/null || true)
    if [ -n "$raw" ]; then
      # Use jq if available, else crude parse
      if need jq; then
        for key in DateTimeOriginal CreateDate ModifyDate; do
          ts=$(printf '%s' "$raw" | jq -r --arg k "$key" '.[0][$k] // empty')
          if [ -n "$ts" ] && [ "$ts" != "null" ]; then
            src="$key"; break
          fi
        done
      else
        # crude: find first of keys in JSON order exiftool emits
        ts=$(printf '%s' "$raw" | sed -n 's/.*"DateTimeOriginal"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
        if [ -n "$ts" ]; then src="DateTimeOriginal"; else
          ts=$(printf '%s' "$raw" | sed -n 's/.*"CreateDate"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
          [ -n "$ts" ] && src="CreateDate"
        fi
        if [ -z "$ts" ]; then
          ts=$(printf '%s' "$raw" | sed -n 's/.*"ModifyDate"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
          [ -n "$ts" ] && src="ModifyDate"
        fi
      fi
    fi
  fi

  if [ -n "$ts" ]; then
    local epoch
    epoch=$(date -d "$ts" +%s 2>/dev/null || echo "")
    if [ -n "$epoch" ]; then
      printf '%s\t%s\n' "$epoch" "$src"
      return
    fi
  fi

  local mtime
  mtime=$(stat -c '%Y' -- "$f" 2>/dev/null || echo 0)
  printf '%s\t%s\n' "$mtime" "mtime"
}

convert_to_png() {
  local src="$1" dst="$2"
  # PNG24 keeps full RGB; use PNG32 for alpha if source has alpha
  "$CONVERT_CMD" -- "$src" "PNG24:$dst" 2>/dev/null && [ -s "$dst" ]
}

# ---------- PREPARE ----------
if [ "$DRYRUN" -eq 0 ]; then
  mkdir -p -- "$PICS" || { echo "ERROR: cannot create $PICS" >&2; exit 1; }
fi

# Load manifest into an associative array (idempotent)
declare -A PROCESSED
if [ -f "$MANIFEST" ]; then
  while IFS= read -r line; do
    [ -n "$line" ] && PROCESSED["$line"]=1
  done < "$MANIFEST"
  echo "Manifest: ${#PROCESSED[@]} files already processed (will skip)."
fi

# ---------- SCAN ----------
echo "Scanning: $TARGET ..."
images=()
video_count=0
other_count=0
skip_count=0

# Use find -print0 to handle spaces/newlines safely
while IFS= read -r -d '' f; do
  # skip files inside Pics/
  case "$f" in
    "$PICS"/*) continue ;;
  esac
  if is_vid_ext "$f"; then
    video_count=$((video_count + 1))
    continue
  fi
  if is_img_ext "$f"; then
    if [ -n "${PROCESSED[$f]:-}" ]; then
      skip_count=$((skip_count + 1))
      continue
    fi
    images+=("$f")
  else
    other_count=$((other_count + 1))
  fi
done < <(find "$TARGET" -type f -print0 2>/dev/null)

echo "Found: ${#images[@]} new images | $video_count videos | $other_count other | $skip_count already processed"

if [ "${#images[@]}" -eq 0 ]; then
  echo "No new images to process."
  exit 0
fi

# ---------- READ METADATA ----------
echo "Reading capture time metadata..."
# Build a tab-separated list: epoch <TAB> source <TAB> path
meta_file=$(mktemp)
trap 'rm -f "$meta_file"' EXIT

for f in "${images[@]}"; do
  read -r epoch source < <(get_capture_time "$f")
  printf '%s\t%s\t%s\n' "$epoch" "$source" "$f" >> "$meta_file"
done

# ---------- SORT ----------
# Sort by epoch asc, then by basename asc (stable tie-break)
sorted_file=$(mktemp)
trap 'rm -f "$meta_file" "$sorted_file"' EXIT

# Use awk to add basename for tie-break, sort numerically on epoch then text on basename
awk -F '\t' '{ n=$3; sub(".*/", "", n); printf "%s\t%s\t%s\t%s\n", $1, n, $2, $3 }' "$meta_file" \
  | sort -t $'\t' -k1,1n -k2,2 \
  > "$sorted_file"

# ---------- PROCESS ----------
# Determine next index based on existing IMG_*.png in Pics
next_index=1
if [ -d "$PICS" ]; then
  max=$(find "$PICS" -maxdepth 1 -type f -name 'IMG_*.png' -printf '%f\n' 2>/dev/null \
        | sed -n 's/^IMG_\([0-9]\{4,\}\)\.png$/\1/p' \
        | sort -n | tail -n1)
  if [ -n "$max" ]; then
    next_index=$((10#$max + 1))
  fi
fi

success=0
errors=0
declare -a err_list
declare -a mapping_lines

while IFS=$'\t' read -r epoch basename source fullpath; do
  # Find next free index (never overwrite)
  while :; do
    newname=$(printf 'IMG_%04d.png' "$next_index")
    dest="${PICS}/${newname}"
    [ -e "$dest" ] || break
    next_index=$((next_index + 1))
  done

  # Human-readable time
  tstr=$(date -d "@$epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$epoch")

  if [ "$DRYRUN" -eq 1 ]; then
    printf '[DRY-RUN] %s | %s [%s] -> %s\n' "$basename" "$tstr" "$source" "$newname"
    mapping_lines+=("${basename}	${tstr}	${source}	${newname}	${fullpath}")
    success=$((success + 1))
    next_index=$((next_index + 1))
    continue
  fi

  if convert_to_png "$fullpath" "$dest"; then
    printf '[OK] %s | %s [%s] -> %s\n' "$basename" "$tstr" "$source" "$newname"
    mapping_lines+=("${basename}	${tstr}	${source}	${newname}	${fullpath}")
    PROCESSED["$fullpath"]=1
    success=$((success + 1))
    next_index=$((next_index + 1))

    if [ "$DELETE_ORIG" -eq 1 ]; then
      if ! rm -f -- "$fullpath"; then
        echo "WARN: could not delete original: $fullpath" >&2
      fi
    fi
  else
    printf '[FAIL] %s\n' "$basename" >&2
    err_list+=("$basename")
    errors=$((errors + 1))
  fi
done < "$sorted_file"

# ---------- SAVE MANIFEST ----------
if [ "$DRYRUN" -eq 0 ] && [ "$success" -gt 0 ]; then
  # Rebuild manifest deterministically
  {
    for k in "${!PROCESSED[@]}"; do
      printf '%s\n' "$k"
    done | sort
  } > "$MANIFEST.tmp" && mv -f -- "$MANIFEST.tmp" "$MANIFEST"
fi

# ---------- SAVE MAPPING CSV ----------
if [ "${#mapping_lines[@]}" -gt 0 ]; then
  csv="${PICS}/_mapping_$(date +%Y%m%d_%H%M%S).csv"
  if [ "$DRYRUN" -eq 0 ]; then
    {
      printf 'Old,Time,Source,New,FullPath\n'
      for line in "${mapping_lines[@]}"; do
        # Convert tabs -> commas, quote fields
        printf '%s\n' "$line" | awk -F '\t' '{
          for (i=1;i<=NF;i++) {
            gsub(/"/, "\"\"", $i)
            printf "%s\"%s\"", (i>1?",":""), $i
          }
          printf "\n"
        }'
      done
    } > "$csv"
    echo "Mapping CSV: $csv"
  fi
fi

# ---------- REPORT ----------
echo
echo "===== REPORT ====="
echo "Images converted     : $success"
echo "Images failed        : $errors"
echo "Videos skipped       : $video_count"
echo "Other files skipped  : $other_count"
echo "Already processed    : $skip_count"
echo "Output folder        : $PICS"
if [ "$DELETE_ORIG" -eq 1 ] && [ "$DRYRUN" -eq 0 ]; then
  echo "Originals            : DELETED (per -D flag)"
else
  echo "Originals            : KEPT"
fi

if [ "$errors" -gt 0 ]; then
  echo
  echo "Failed files:"
  for e in "${err_list[@]}"; do echo "  - $e"; done
fio
