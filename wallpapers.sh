#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# This downloads top wallpapers of the last day as "<category>.<ext>"
# A category is skipped when its top wallpaper is still the one that was saved last time.
# ---------------------------------------------------------------------------

# Stop on unset variables and on failures inside pipelines. "set -e" is left
# out on purpose so that one failed category does not stop the others.
set -uo pipefail

# Directory where the wallpapers and their state files are stored.
#
# A quoted "~" is never expanded by the shell, so $HOME is used instead.
DEST_DIR="${DEST_DIR:-$HOME/Documents/default_wall}"
mkdir -p "$DEST_DIR"

# categories
# "all" is searched without a term, so it gives the plain top list.
CATEGORIES=(
    sun
    moon
    day
    night
    light
    dark
    red
    blue
    green
    sky
    sea
    city
    nature
    digital
    photo
    all
)

# wait this many seconds between categories to stay under limit.
# Wallhaven allows about 45 API requests per minute
DELAY_SECONDS=1.5

# ---------------------------------------------------------------------------
# SETUP DOWNLOADER
# ---------------------------------------------------------------------------

warn() {
    printf 'WARN: %s\n' "$*" >&2
}

# curl is required, while jq is optional because get_top_url has a fallback.
command -v curl >/dev/null 2>&1 || { echo "Required command not found: curl" >&2; exit 127; }

# ---------------------------------------------------------------------------
# DOWNLOAD HELPERS
# ---------------------------------------------------------------------------

is_bad_url() {
    # Raw whitespace almost always means a broken pasted URL.
    ! [[ "$1" =~ ^https?://[^[:space:]]*$ ]]
}

DL() {
    local url="$1" out="$2"

    if is_bad_url "$url"; then
        warn "invalid or empty URL for $out: [$url]"
        return 1
    fi

    mkdir -p "${out%/*}"
    echo "Downloading: $out"
    echo "  from: $url"

    # aria2c is used when it is installed, and curl takes over if it fails.
    if command -v aria2c >/dev/null 2>&1; then
        aria2c --allow-overwrite=true --auto-file-renaming=false --dir="${out%/*}" \
            --out="${out##*/}" --user-agent="Mozilla/5.0" -R -x16 -s32 "$url" && return 0
        warn "aria2c failed for $out; falling back to curl"
    fi

    curl -fL --retry 3 --retry-delay 3 --connect-timeout 30 --remote-time \
        -A "Mozilla/5.0" "$url" -o "$out" && return 0

    warn "download failed: $out <- $url"
    return 1
}

# ---------------------------------------------------------------------------
# SERVICE HELPERS
# ---------------------------------------------------------------------------

get_top_url() {
    # ---------------------------------------------------------------------------
    # Prints the direct image URL of the first toplist result for CATEGORY, or
    # nothing when the search has no results.
    # ---------------------------------------------------------------------------

    local query="$1" json service="${3:-}" days=1d period=daily q=""
    if [ "${2:-}" = week ]; then days=7d; period=weekly; fi
    [ -n "$query" ] && q="q=${query// /+}&"

    # Unsplash has no toplist, so its random featured image is requested for the period.
    if [ "$service" = unsplash ]; then
        printf '%s\n' "https://source.unsplash.com/featured/3840x1080/$period${query:+?${query// /+}}"
        return 0
    fi
    
    # -f fails on HTTP errors, -sS hides progress but keeps errors,
    # and -L follows redirects.
    json="$(curl -fsSL "https://wallhaven.cc/api/v1/search?${q}sorting=toplist&topRange=$days&atleast=3840x1080")" || return 1

    if command -v jq >/dev/null 2>&1; then
        # jq reads data[0].path; "// empty" prints nothing instead of "null".
        printf '%s' "$json" | jq -r '.data[0].path // empty'
    else
        # Fallback without jq: take the first "path":"..." pair, strip the key
        # and quotes, and turn the JSON-escaped "\/" back into "/".
        printf '%s' "$json" \
            | grep -o '"path":"[^"]*"' \
            | head -n 1 \
            | sed -e 's/^"path":"//' -e 's/"$//' -e 's#\\/#/#g' \
            || true   # grep finding no match must not count as a failed request
    fi
}

update_category() {
    # ---------------------------------------------------------------------------
    # Downloads the top wallpaper for CATEGORY as <category>.<ext>
    # unless the saved file already holds that wallpaper
    # ---------------------------------------------------------------------------

    local name="$1" timerange="${2:-}" query="$1" img_url ext target state_file tmp

    # The "all" category has no search term, so it takes the plain top list.
    [ "$name" = all ] && query=""

    # File names use "-" instead of spaces, for example "night-sky.jpg".
    # Week wallpapers get a "-week" suffix, for example "night-week.jpg".
    local file_base="${name// /-}${timerange:+-$timerange}"

    # Hidden file that remembers the URL of this category's saved wallpaper.
    state_file="$DEST_DIR/.$file_base.url"

    img_url="$(get_top_url "$query" "$timerange")" || { warn "[$file_base] The API request failed."; return 1; }
    [ -n "$img_url" ] || { warn "[$file_base] No wallpaper was found."; return 1; }

    # Keep the original extension so the file is named <category>.<ext>.
    ext="${img_url##*.}"
    target="$DEST_DIR/$file_base.$ext"

    # The wallpaper is unchanged when the saved file still exists and the
    # stored URL equals the URL that the API returned now.
    if [ -f "$target" ] && [ "$(cat "$state_file" 2>/dev/null)" = "$img_url" ]; then
        echo "[$file_base] Unchanged, kept $target"
        return 0
    fi

    # Download to a temporary file first
    # so that a failed download never replaces the previous wallpaper with a broken file
    tmp="$DEST_DIR/.$file_base.part"
    rm -f "$tmp" "$tmp.aria2"

    # DL validates the URL, tries aria2c if present, and falls back to curl.
    DL "$img_url" "$tmp" && [ -s "$tmp" ] || { rm -f "$tmp" "$tmp.aria2"; return 1; }

    # Remove this category's older files, because the new wallpaper may have
    # another extension (for example space.png replacing space.jpg). The
    # pattern only matches "<category>.<ext>", so "night.*" never removes
    # files of a category such as "nightlife".
    rm -f "$DEST_DIR/$file_base".*

    # Move the finished download into place and remember its URL.
    mv "$tmp" "$target"
    printf '%s\n' "$img_url" > "$state_file"
    echo "[$file_base] Saved new wallpaper as $target"
}

# loop over all categories
failed=()
for c in "${CATEGORIES[@]}"; do
    # Wait before every request, for the rate limit.
    sleep "$DELAY_SECONDS"
    update_category "$c" || failed+=("$c")
    # Wait again before the week request, so the two requests stay under the limit.
    sleep "$DELAY_SECONDS"
    update_category "$c" week || failed+=("$c-week")
done

# Print a summary, and exit with an error code if any category failed
if [ "${#failed[@]}" -gt 0 ]; then
    echo "Failed: ${failed[*]}" >&2
    exit 1
fi