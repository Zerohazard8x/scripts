#!/usr/bin/env bash
# Startup launcher and scheduler installation for setup_linux.sh.
# The installer functions use state from setup_linux.sh when sourced.
# shellcheck disable=SC2154

system_script=/usr/local/lib/zerohazard-startup/setup_linux.sh
user_script_relative=.local/lib/zerohazard-startup/setup_linux.sh

valid_pin() {
	[[ ${SETUP_LINUX_COMMIT:-} =~ ^[0-9a-f]{40}$ && ${SETUP_LINUX_SHA256:-} =~ ^[0-9a-f]{64}$ ]] || {
		printf 'Expected a full Git commit and SHA-256 digest in lowercase hex.\n' >&2
		return 1
	}
}

fetch_environment() {
	[[ -n ${SETUP_LINUX_COMMIT:-}${SETUP_LINUX_SHA256:-} ]] || return 0
	valid_pin || return
	printf 'Environment=SETUP_LINUX_COMMIT=%s SETUP_LINUX_SHA256=%s' "$SETUP_LINUX_COMMIT" "$SETUP_LINUX_SHA256"
}

# Replace the launcher and units atomically so active jobs can keep reading their copies.
install_script() {
	local source=$1 target=$2 temporary
	install -d -m 0755 -- "${target%/*}" || return
	temporary=$(mktemp "${target%/*}/.setup_linux.XXXXXX") || return
	if ! install -m 0755 -- "$source" "$temporary" || ! /bin/bash -n "$temporary" ||
		! mv -fT -- "$temporary" "$target"; then
		rm -f -- "$temporary"
		return 1
	fi
}

install_unit() {
	local target=$1 temporary
	temporary=$(mktemp "${target%/*}/.zerohazard.XXXXXX") || return
	if ! cat > "$temporary" || ! chmod 0644 -- "$temporary" || ! mv -fT -- "$temporary" "$target"; then
		rm -f -- "$temporary"
		return 1
	fi
}

install_login() {
	local directory=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
	local launcher=${user_script_relative%/*}/downloader.sh fetch
	fetch=$(fetch_environment) || return
	install_script "${script_path%/*}/downloader.sh" "$HOME/$launcher" &&
		install -d -m 0755 -- "$directory" || return
	install_unit "$directory/$unit_name.service" <<UNIT || return
[Unit]
Description=Zerohazard Linux logon tasks
PartOf=graphical-session.target

[Service]
Type=exec
RemainAfterExit=yes
Nice=10
ExecStart=/bin/bash "%h/$launcher"
$fetch

[Install]
WantedBy=graphical-session.target
UNIT
	systemctl --user daemon-reload && systemctl --user enable "$unit_name.service"
}

install_system() {
	local directory=/etc/systemd/system
	local launcher=${system_script%/*}/downloader.sh fetch
	fetch=$(fetch_environment) || return
	install_script "${script_path%/*}/downloader.sh" "$launcher" || return
	install_unit "$directory/$unit_name.service" <<UNIT || return
[Unit]
Description=Zerohazard Linux system maintenance
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Nice=10
ExecStart=/bin/bash "$launcher"
$fetch
UNIT
	install_unit "$directory/$unit_name.timer" <<UNIT || return
[Unit]
Description=Run Zerohazard Linux system maintenance after boot

[Timer]
OnBootSec=2min
Unit=$unit_name.service

[Install]
WantedBy=timers.target
UNIT
	systemctl daemon-reload && systemctl enable "$unit_name.timer"
}

remove_login() {
	local unit=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$unit_name.service
	if [[ -f $unit ]]; then
		systemctl --user disable "$unit_name.service" &&
			rm -f -- "$unit" "$HOME/$user_script_relative" "$HOME/${user_script_relative%/*}/downloader.sh" &&
			systemctl --user daemon-reload
	fi
}

remove_system() {
	local prefix=/etc/systemd/system/$unit_name
	local state
	if [[ -f $prefix.timer || -f $prefix.service ]]; then
		if [[ -f $prefix.timer ]]; then
			systemctl disable --now "$unit_name.timer" || return
		fi
		# Refuse removal during an in-flight package transaction. Try again after it ends.
		lock_phase /run/zerohazard-setup-linux.lock || return
		state=$(systemctl show --property=ActiveState --value "$unit_name.service") || return
		case $state in
			active|activating|reloading|deactivating)
				warn 'The maintenance service is active. Retry after it finishes.'
				return 1 ;;
		esac
		rm -f -- "$prefix.timer" "$prefix.service" "$system_script" "${system_script%/*}/downloader.sh" && systemctl daemon-reload
	fi
}

request() {
	curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
		--retry 2 --max-time 60 "$@"
}

read_metadata() {
	if command -v jq >/dev/null 2>&1; then
		case $1 in
			commit) jq -er '.commit | .id // .sha' ;;
			blob) jq -er '.tree[] | select(.path == "setup_linux.sh" and .type == "blob" and (.mode == "100644" or .mode == "100755")) | .sha' ;;
		esac
	else
		python3 -I -c '
import json
import sys

data = json.load(sys.stdin)
if sys.argv[1] == "commit":
    commit = data["commit"]
    value = commit.get("id") or commit.get("sha")
else:
    value = next(
        (entry["sha"] for entry in data["tree"]
         if entry["path"] == "setup_linux.sh" and entry["type"] == "blob"
         and entry["mode"] in ("100644", "100755")),
        None,
    )
if not isinstance(value, str):
    sys.exit("Missing startup script metadata.")
print(value)
' "$1"
	fi
}

verify_setup() {
	local algorithm=$1 expected=$2 digest size
	if [[ $algorithm == sha256 ]]; then
		digest=$(sha256sum < "$setup") || return
	else
		# Git hashes a blob header followed by the exact file bytes.
		size=$(stat -c %s -- "$setup") || return
		digest=$({ printf 'blob %s\0' "$size" && cat -- "$setup"; } | sha1sum) || return
	fi
	[[ ${digest%% *} == "$expected" ]] &&
		grep -Fxq -- '# Linux startup and maintenance instructions for downloader.sh' "$setup" &&
		/bin/bash -n "$setup"
}

open_cache() {
	if (( EUID == 0 )); then
		cache_dir=/var/cache/zerohazard-startup
	else
		cache_dir=${XDG_CACHE_HOME:-$HOME/.cache}/zerohazard-startup
	fi
	# The system job must only read scripts from its own cache.
	if [[ ! -L $cache_dir ]] &&
		{ [[ ! -e $cache_dir ]] || [[ -d $cache_dir && -O $cache_dir ]]; } &&
		install -d -m 0700 -- "$cache_dir"; then
		cache=$cache_dir/setup_linux.sh
	else
		printf 'Warning: Could not use the startup script cache at %s.\n' "$cache_dir" >&2
	fi
}

save_cache() {
	[[ -n $cache ]] || return 0
	pending=$(mktemp "$cache_dir/.setup_linux.XXXXXX") || return
	if cp -- "$setup" "$pending" && mv -fT -- "$pending" "$cache"; then
		pending=
		return 0
	fi
	rm -f -- "$pending"
	pending=
	return 1
}

stage_setup() {
	local url=$1 algorithm=$2 expected=$3
	# Verify the run's copy so a concurrent cache update cannot change the file we execute.
	if [[ -n $cache && -f $cache && ! -L $cache ]] &&
		cp -- "$cache" "$setup" && verify_setup "$algorithm" "$expected"; then
		printf 'Using cached setup_linux.sh.\n'
		return 0
	fi

	printf 'Downloading setup_linux.sh from %s.\n' "$url"
	rm -f -- "$setup" && request --output "$setup" "$url" || return
	if ! verify_setup "$algorithm" "$expected"; then
		printf 'Downloaded setup_linux.sh failed verification.\n' >&2
		return 1
	fi
	save_cache || printf 'Warning: Could not update the startup script cache.\n' >&2
}

stage_main() {
	local api=$1 raw_commit_url=$2 revision blob
	revision=$(request "$api/branches/main" | read_metadata commit) || return
	[[ $revision =~ ^[0-9a-f]{40}$ ]] || return 1
	blob=$(request "$api/git/trees/$revision" | read_metadata blob) || return
	[[ $blob =~ ^[0-9a-f]{40}$ ]] || return 1
	stage_setup "$raw_commit_url/$revision/setup_linux.sh" git "$blob"
}

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
set -uo pipefail
launcher=$(realpath -- "$0") || exit
setup=${launcher%/*}/setup_linux.sh
if (($#)); then
	case $1 in
		--install-login|--install-system|--remove-login|--remove-system)
			exec /bin/bash "$setup" "$@"
			;;
		*) printf 'Error: Unknown option %s.\n' "$1" >&2; exit 1 ;;
	esac
fi
if [[ -n ${SETUP_LINUX_COMMIT:-}${SETUP_LINUX_SHA256:-} ]]; then valid_pin || exit 1; fi
if [[ -z ${SETUP_LINUX_COMMIT:-} ]] && ! command -v jq >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
	printf 'Install jq or Python 3 to check the Git hash for setup_linux.sh.\n' >&2
	exit 1
fi
# Remove snapshots left by the earlier installer, keeping the checkout intact.
for installed in "$system_script" "${HOME:-}/$user_script_relative"; do
	if [[ $launcher -ef ${installed%/*}/downloader.sh ]]; then rm -f -- "$installed" || exit; fi
done
staging=$(mktemp -d) || exit
pending=
trap 'rm -rf -- "$staging"; if [[ -n $pending ]]; then rm -f -- "$pending"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
setup=$staging/setup_linux.sh
cache=
open_cache
github=https://raw.githubusercontent.com/Zerohazard8x/scripts
printf '\n=== Now running: checking setup_linux.sh ===\n'
if [[ -n ${SETUP_LINUX_COMMIT:-} ]]; then
	stage_setup "$github/$SETUP_LINUX_COMMIT/setup_linux.sh" sha256 "$SETUP_LINUX_SHA256" || exit 1
elif ! stage_main https://codeberg.org/api/v1/repos/Zerohazard8x/scripts https://codeberg.org/Zerohazard8x/scripts/raw/commit &&
	! stage_main https://api.github.com/repos/Zerohazard8x/scripts "$github"; then
	printf 'Could not verify setup_linux.sh against main on Codeberg or GitHub.\n' >&2
	exit 1
fi
/bin/bash "$setup"
