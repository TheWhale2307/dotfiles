#!/usr/bin/env bash
# compress_media_inplace.sh — Make media files smaller IN PLACE using ffmpeg.
#
# Re-encodes videos and images more efficiently while keeping the same file
# name, extension, codec and timestamps. A file is only replaced if the result
# is at least MIN_SAVINGS smaller; otherwise the original is left untouched.
# It does NOT standardize codecs or quality across the media files.
#
# Usage: ./compress_media_inplace.sh <file|folder>... [--dry-run] [--help]

set -euo pipefail

# ── Configuration ────────────────────────────────────────────────────────────

# Video settings (CRF 24 = high quality; lower = better quality, larger file)
# Codec is detected automatically from the source file via ffprobe.
VIDEO_CRF=24
VIDEO_PRESET="slow"       # slower = better compression ratio
VIDEO_AUDIO_CODEC="copy"  # copy audio unchanged; change to "aac" to re-encode

# Image settings
IMAGE_QUALITY=85          # JPEG/WebP quality (0–100); lower = smaller file

# Temp file marker — inserted before the extension, e.g. video.compress_tmp.mp4
TMP_MARKER=".compress_tmp"

# Minimum bytes saved to consider compression worthwhile (default: 5 KB)
MIN_SAVINGS=5120

# ── Colours ──────────────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
DIM='\033[2m'
RESET='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: $(basename "$0") <file|folder>... [--dry-run] [--help]

In-place media compression: re-encodes videos and images more efficiently
where possible, keeping the same file name, extension, codec and timestamps.
A file is only replaced if it becomes at least $(( MIN_SAVINGS / 1024 )) KB smaller,
so re-running the script is safe. It does not convert or standardize media.

Arguments:
  <file|folder>   One or more files and/or folders (folders are searched
                  recursively). Files and folders can be mixed freely.

Options:
  --dry-run       List what would be processed without changing anything
  --help, -h      Show this help
EOF
    exit 1
}

human_size() {
    local bytes=$1
    if   (( bytes >= 1073741824 )); then printf "%.2f GB" "$(echo "scale=2; $bytes/1073741824" | bc)"
    elif (( bytes >= 1048576    )); then printf "%.2f MB" "$(echo "scale=2; $bytes/1048576"    | bc)"
    elif (( bytes >= 1024       )); then printf "%.2f KB" "$(echo "scale=2; $bytes/1024"       | bc)"
    else printf "%d B" "$bytes"
    fi
}

# ── Progress state ────────────────────────────────────────────────────────────

total_files=0
files_done=0
size_original=0
size_result=0

files_compressed=0
files_skipped=0
files_failed=0
saved_total=0

# Draw the status bar in-place using \r (no cursor movement needed).
# Call this whenever progress state changes.
draw_status() {
    local pct ratio
    if (( total_files > 0 )); then
        pct=$(echo "scale=1; $files_done * 100 / $total_files" | bc)
    else
        pct="0.0"
    fi
    if (( size_original > 0 )); then
        ratio=$(echo "scale=3; $size_result / $size_original" | bc)
    else
        ratio="1.000"
    fi
    # \r returns to start of line; \033[K clears to end — rewrites without scrolling
    printf "\r\033[K${DIM}Progress: %d/%d (%.1f%%)   Compression ratio: %s${RESET}" \
        "$files_done" "$total_files" "$pct" "$ratio"
}

# Print a result line: clear the status bar first, print the line, then redraw the bar.
print_result() {
    printf "\r\033[K"   # clear status bar
    echo -e "$1"        # print result (scrolls up)
    draw_status         # redraw bar on the now-empty current line
}

# Print ffmpeg error lines the same way.
print_error() {
    printf "\r\033[K"
    echo -e "${RED}[ERROR]${RESET} ffmpeg failed on: $1" >&2
    sed 's/^/    /' /tmp/ffmpeg_err.txt >&2
    draw_status
}

# Restore mtime and atime of $1 from the timestamps captured in $2 and $3.
# Works on both Linux (ext4) and NTFS-via-Linux mounts.
# NTFS creation time (born) is not settable from Linux; mtime is what Windows
# Explorer and most tools display as "Date modified", which is preserved here.
restore_timestamps() {
    local target="$1" mtime="$2" atime="$3"
    touch -m -d "$mtime" "$target" 2>/dev/null || true
    touch -a -d "$atime" "$target" 2>/dev/null || true
}

# ── Core functions ────────────────────────────────────────────────────────────

compress_video() {
    local src="$1"
    local ext="${src##*.}"
    local tmp="${src%.*}${TMP_MARKER}.${ext}"

    local src_codec
    src_codec=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=codec_name -of default=noprint_wrappers=1:nokey=1 "$src" 2>/dev/null)

    local encoder
    case "$src_codec" in
        h264|avc)    encoder="libx264" ;;
        hevc|h265)   encoder="libx265" ;;
        vp8)         encoder="libvpx" ;;
        vp9)         encoder="libvpx-vp9" ;;
        av1)         encoder="libaom-av1" ;;
        theora)      encoder="libtheora" ;;
        mpeg4)       encoder="mpeg4" ;;
        mpeg2video)  encoder="mpeg2video" ;;
        wmv2)        encoder="wmv2" ;;
        *)           encoder="libx264" ; src_codec="unknown (→ libx264)" ;;
    esac

    print_result "${CYAN}[VIDEO]${RESET} $src  ${DIM}codec: ${src_codec} → $encoder${RESET}"

    local orig_size orig_mtime orig_atime
    orig_size=$(stat -c%s "$src")
    orig_mtime=$(stat -c%y "$src")
    orig_atime=$(stat -c%x "$src")

    if [[ "$DRY_RUN" == true ]]; then
        (( files_done++ )) || true
        draw_status
        return
    fi

    if ffmpeg -y -i "$src" \
        -c:v "$encoder" -crf "$VIDEO_CRF" -preset "$VIDEO_PRESET" \
        -c:a "$VIDEO_AUDIO_CODEC" \
        -map_metadata 0 \
        "$tmp" \
        -loglevel error 2>/tmp/ffmpeg_err.txt; then

        local tmp_size saved
        tmp_size=$(stat -c%s "$tmp")
        saved=$(( orig_size - tmp_size ))

        if (( saved >= MIN_SAVINGS )); then
            mv -f "$tmp" "$src"
            restore_timestamps "$src" "$orig_mtime" "$orig_atime"
            (( files_compressed++ )) || true
            (( saved_total      += saved      )) || true
            (( size_original    += orig_size  )) || true
            (( size_result      += tmp_size   )) || true
            print_result "  ${GREEN}✔ Compressed${RESET}  $(human_size "$orig_size") → $(human_size "$tmp_size")  (saved $(human_size "$saved"))"
        else
            rm -f "$tmp"
            (( files_skipped++  )) || true
            (( size_original    += orig_size  )) || true
            (( size_result      += orig_size  )) || true
            print_result "  ${YELLOW}✘ Skipped${RESET}   savings too small ($(human_size "$saved") < $(human_size "$MIN_SAVINGS"))"
        fi
    else
        rm -f "$tmp"
        (( files_failed++   )) || true
        (( size_original    += orig_size  )) || true
        (( size_result      += orig_size  )) || true
        print_error "$src"
    fi

    (( files_done++ )) || true
    draw_status
}

compress_image() {
    local src="$1"
    local ext="${src##*.}"
    local ext_lower="${ext,,}"
    local tmp="${src%.*}${TMP_MARKER}.${ext}"

    print_result "${CYAN}[IMAGE]${RESET} $src"

    local orig_size orig_mtime orig_atime
    orig_size=$(stat -c%s "$src")
    orig_mtime=$(stat -c%y "$src")
    orig_atime=$(stat -c%x "$src")

    if [[ "$DRY_RUN" == true ]]; then
        (( files_done++ )) || true
        draw_status
        return
    fi

    local ok=true

    case "$ext_lower" in
        jpg|jpeg)
            ffmpeg -y -i "$src" -q:v 2 -map_metadata 0 "$tmp" \
                -loglevel error 2>/tmp/ffmpeg_err.txt || ok=false ;;
        png)
            ffmpeg -y -i "$src" -compression_level 9 -map_metadata 0 "$tmp" \
                -loglevel error 2>/tmp/ffmpeg_err.txt || ok=false ;;
        webp)
            ffmpeg -y -i "$src" -quality "$IMAGE_QUALITY" -map_metadata 0 "$tmp" \
                -loglevel error 2>/tmp/ffmpeg_err.txt || ok=false ;;
        gif)
            ffmpeg -y -i "$src" \
                -vf "split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer" \
                -map_metadata 0 "$tmp" \
                -loglevel error 2>/tmp/ffmpeg_err.txt || ok=false ;;
        tiff|tif)
            ffmpeg -y -i "$src" -compression_algo deflate -map_metadata 0 "$tmp" \
                -loglevel error 2>/tmp/ffmpeg_err.txt || ok=false ;;
    esac

    if [[ "$ok" == false ]]; then
        rm -f "$tmp"
        (( files_failed++   )) || true
        (( size_original    += orig_size )) || true
        (( size_result      += orig_size )) || true
        print_error "$src"
        (( files_done++ )) || true
        draw_status
        return
    fi

    local tmp_size saved
    tmp_size=$(stat -c%s "$tmp")
    saved=$(( orig_size - tmp_size ))

    if (( saved >= MIN_SAVINGS )); then
        mv -f "$tmp" "$src"
        restore_timestamps "$src" "$orig_mtime" "$orig_atime"
        (( files_compressed++ )) || true
        (( saved_total      += saved      )) || true
        (( size_original    += orig_size  )) || true
        (( size_result      += tmp_size   )) || true
        print_result "  ${GREEN}✔ Compressed${RESET}  $(human_size "$orig_size") → $(human_size "$tmp_size")  (saved $(human_size "$saved"))"
    else
        rm -f "$tmp"
        (( files_skipped++  )) || true
        (( size_original    += orig_size  )) || true
        (( size_result      += orig_size  )) || true
        print_result "  ${YELLOW}✘ Skipped${RESET}   savings too small ($(human_size "$saved") < $(human_size "$MIN_SAVINGS"))"
    fi

    (( files_done++ )) || true
    draw_status
}

# ── Argument parsing ──────────────────────────────────────────────────────────

DRY_RUN=false
TARGETS=()

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --help|-h) usage ;;
        -*) echo "Unknown option: $arg"; usage ;;
        *)  TARGETS+=("$arg") ;;
    esac
done

(( ${#TARGETS[@]} > 0 )) || { echo "Error: no files or folders specified."; usage; }

for t in "${TARGETS[@]}"; do
    [[ -e "$t" ]] || { echo "Error: '$t' does not exist."; exit 1; }
done

command -v ffmpeg  &>/dev/null || { echo "Error: ffmpeg not found in PATH."; exit 1; }
command -v ffprobe &>/dev/null || { echo "Error: ffprobe not found in PATH."; exit 1; }
command -v bc      &>/dev/null || { echo "Error: bc not found in PATH."; exit 1; }

# ── Collect files ─────────────────────────────────────────────────────────────

all_files=()
for t in "${TARGETS[@]}"; do
    if [[ -d "$t" ]]; then
        while IFS= read -r -d '' f; do
            all_files+=("$f")
        done < <(find "$t" -type f -print0 | sort -z)
    else
        all_files+=("$t")
    fi
done

# Keep only media files, skip leftover temp files, and de-duplicate
# (e.g. a file passed explicitly AND located inside a passed folder).
declare -A seen
media_files=()
for f in "${all_files[@]}"; do
    [[ "$f" == *"${TMP_MARKER}"* ]] && continue
    ext_lower="${f##*.}"
    ext_lower="${ext_lower,,}"
    case "$ext_lower" in
        mp4|mkv|mov|avi|wmv|flv|webm|m4v|ts|mts|m2ts|jpg|jpeg|png|webp|gif|tiff|tif)
            key=$(realpath -- "$f")
            [[ -n "${seen[$key]:-}" ]] && continue
            seen[$key]=1
            media_files+=("$f") ;;
    esac
done

total_files=${#media_files[@]}

echo -e "${CYAN}━━━ compress_media_inplace.sh ━━━${RESET}"
echo    "  Targets : ${#TARGETS[@]} (files/folders)"
echo    "  Files   : $total_files media file(s)"
echo -e "  Dry run : $DRY_RUN"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo

draw_status   # initial empty bar

# ── Main loop ─────────────────────────────────────────────────────────────────

for file in "${media_files[@]}"; do
    ext_lower="${file##*.}"
    ext_lower="${ext_lower,,}"
    case "$ext_lower" in
        mp4|mkv|mov|avi|wmv|flv|webm|m4v|ts|mts|m2ts)
            compress_video "$file" ;;
        jpg|jpeg|png|webp|gif|tiff|tif)
            compress_image "$file" ;;
    esac
done

# ── Summary ───────────────────────────────────────────────────────────────────

printf "\r\033[K"   # clear status bar before summary

echo -e "${CYAN}━━━ Summary ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
echo -e "  ${GREEN}Compressed${RESET} : $files_compressed file(s)"
echo -e "  ${YELLOW}Skipped${RESET}    : $files_skipped file(s)"
echo -e "  ${RED}Failed${RESET}     : $files_failed file(s)"
echo -e "  Total saved: $(human_size "$saved_total")"
echo -e "${CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
