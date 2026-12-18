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

log() {
    printf '%s\n' "$*"
}

warn() {
    printf 'WARN: %s\n' "$*" >&2
}

require_cmd() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'Required command not found: %s\n' "$cmd" >&2
        exit 127
    fi
}

optional_cmd() {
    command -v "$1" >/dev/null 2>&1
}

# curl is required, while jq is optional because get_top_url has a fallback.
require_cmd curl

# ---------------------------------------------------------------------------
# DOWNLOAD HELPERS
# ---------------------------------------------------------------------------
#
is_bad_url() {
    local url="$1"

    if [ -z "$url" ]; then
        return 0
    fi

    case "$url" in
        http://*|https://*) ;;
        *) return 0 ;;
    esac

    # Raw whitespace almost always means a broken pasted URL.
    if printf '%s' "$url" | grep -q '[[:space:]]'; then
        return 0
    fi

    return 1
}

DL() {
    local url="$1"
    local out="$2"
    local dir base
    dir=$(dirname "$out")
    base=$(basename "$out")

    if is_bad_url "$url"; then
        warn "invalid or empty URL for $out: [$url]"
        return 1
    fi

    mkdir -p "$dir"

    log "Downloading: $out"
    log "  from: $url"

    # aria2c is used when it is installed, and curl takes over if it fails.
    if optional_cmd aria2c; then
        aria2c \
            --allow-overwrite=true \
            --auto-file-renaming=false \
            --dir="$dir" \
            --out="$base" \
            --user-agent="Mozilla/5.0" \
            -R -x16 -s32 \
            "$url" && return 0

        warn "aria2c failed for $out; falling back to curl"
    fi

    if curl \
        -fL \
        --retry 3 \
        --retry-delay 3 \
        --connect-timeout 30 \
        --remote-time \
        -A "Mozilla/5.0" \
        "$url" \
        -o "$out"; then
        return 0
    fi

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

    local query="$1" json
    local timerange="${2:-}"
    local service="${3:-}"

    if [ "$timerange" = "week" ]; then
        if [ -z "$query" ]; then
            if [ "$service" = "unsplash" ]; then
                printf '%s\n' "https://source.unsplash.com/featured/3840x1080/weekly"; return 0
            else
                local api_url="https://wallhaven.cc/api/v1/search?sorting=toplist&topRange=7d&atleast=3840x1080"
            fi
        else
            if [ "$service" = "unsplash" ]; then
                printf '%s\n' "https://source.unsplash.com/featured/3840x1080/weekly?${query// /+}"; return 0
            else
                local api_url="https://wallhaven.cc/api/v1/search?q=${query// /+}&sorting=toplist&topRange=7d&atleast=3840x1080"
            fi
        fi
    else
        if [ -z "$query" ]; then
            if [ "$service" = "unsplash" ]; then
                printf '%s\n' "https://source.unsplash.com/featured/3840x1080/daily"; return 0
            else
                local api_url="https://wallhaven.cc/api/v1/search?sorting=toplist&topRange=1d&atleast=3840x1080"
            fi
        else
            if [ "$service" = "unsplash" ]; then
                printf '%s\n' "https://source.unsplash.com/featured/3840x1080/daily?${query// /+}"; return 0
            else
                local api_url="https://wallhaven.cc/api/v1/search?q=${query// /+}&sorting=toplist&topRange=1d&atleast=3840x1080"
            fi
        fi
    fi
    
    # -f fails on HTTP errors, -sS hides progress but keeps errors,
    # and -L follows redirects.
    json="$(curl -fsSL "$api_url")" || return 1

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

    local name="$1" timerange="${2:-}" img_url ext target state_file tmp
    local query="$name"

    # The "all" category has no search term, so it takes the plain top list.
    [ "$name" = "all" ] && query=""

    # File names use "-" instead of spaces, for example "night-sky.jpg".
    # Week wallpapers get a "-week" suffix, for example "night-week.jpg".
    local file_base="${name// /-}${timerange:+-$timerange}"

    # Hidden file that remembers the URL of this category's saved wallpaper.
    state_file="$DEST_DIR/.$file_base.url"

    img_url="$(get_top_url "$query" "$timerange")" || {
        warn "[$file_base] The API request failed."
        return 1
    }
    if [ -z "$img_url" ]; then
        warn "[$file_base] No wallpaper was found."
        return 1
    fi

    # Keep the original extension so the file is named <category>.<ext>.
    ext="${img_url##*.}"
    target="$DEST_DIR/$file_base.$ext"

    # The wallpaper is unchanged when the saved file still exists and the
    # stored URL equals the URL that the API returned now.
    if [ -f "$target" ] && [ -f "$state_file" ] \
                && [ "$(cat "$state_file")" = "$img_url" ]; then
        echo "[$file_base] Unchanged, kept $target"
        return 0
    fi

    # Download to a temporary file first
    # so that a failed download never replaces the previous wallpaper with a broken file
    tmp="$DEST_DIR/.$file_base.part"
    rm -f "$tmp" "$tmp.aria2"

    # DL validates the URL, tries aria2c if present, and falls back to curl.
    if ! DL "$img_url" "$tmp" || [ ! -s "$tmp" ]; then
        rm -f "$tmp" "$tmp.aria2"
        return 1
    fi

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
for i in "${!CATEGORIES[@]}"; do
    # Wait before every request except the first, for the rate limit.
    [ "$i" -gt 0 ] && sleep "$DELAY_SECONDS"
    update_category "${CATEGORIES[$i]}" || failed+=("${CATEGORIES[$i]}")
    # Wait again before the week request, so the two requests stay under the limit.
    sleep "$DELAY_SECONDS"
    update_category "${CATEGORIES[$i]}" "week" || failed+=("${CATEGORIES[$i]}-week")
done

# Print a summary, and exit with an error code if any category failed
if [ "${#failed[@]}" -gt 0 ]; then
    echo "Failed: ${failed[*]}" >&2
    exit 1
fi