#!/bin/bash

# cache entries kept at cache levels low and medium (shader caches are slow to rebuild)
KEEP_CACHES=(mesa_shader_cache mesa_shader_cache_db nvidia 'qtshadercache-*')
# at cache level low, only remove files not modified in this many days
CACHE_AGE=30
# systemd-coredump storage, a variable so the tests can point it elsewhere
COREDUMP_DIR=/var/lib/systemd/coredump

# colors when writing to a terminal, NO_COLOR turns them off (https://no-color.org)
C_RESET='' C_BOLD='' C_DIM='' C_ACCENT='' C_GREEN='' C_YELLOW='' C_ERR='' C_WARN='' C_HANDLE='' C_BRISTLE=''
C_CURSOR=$'\e[7m'  # reverse video highlight without colors
if [ -t 1 ] && [ -z "$NO_COLOR" ] && [ "$TERM" != dumb ]; then
	case $COLORTERM in
		truecolor|24bit) BLUE='2;23;147;209' ;;  # arch blue #1793d1
		*) BLUE='5;32' ;;  # closest 256-color match
	esac
	C_RESET=$'\e[0m'
	C_BOLD=$'\e[1m'
	C_DIM=$'\e[2m'
	C_ACCENT=$'\e[38;'$BLUE'm'
	C_GREEN=$'\e[32m'
	C_YELLOW=$'\e[33m'
	if [ -t 2 ]; then
		C_ERR=$'\e[1;31m'
		C_WARN=$'\e[1;33m'
	fi
	C_CURSOR=$'\e[1;97;48;'$BLUE'm'
	C_HANDLE=$'\e[38;5;137m'
	C_BRISTLE=$'\e[38;5;222m'
fi

# step header, pacman style
msg() {
	echo "$C_ACCENT$C_BOLD==>$C_RESET$C_BOLD $*$C_RESET"
}
error() {
	echo "${C_ERR}error:${C_ERR:+$C_RESET} $*" >&2
}
warning() {
	echo "${C_WARN}warning:${C_WARN:+$C_RESET} $*" >&2
}

# pacman cache levels, how many versions of each package paccache keeps
pacman_keep() {
	case $1 in
		low) echo 3 ;;
		medium) echo 1 ;;
		high) echo 0 ;;
	esac
}
pacman_level_desc() {
	case $1 in
		low) echo "Removes all but the newest 3 versions of each package" ;;
		medium) echo "Removes all but the newest version of each package" ;;
		high) echo "Removes every version, installed ones included" ;;
	esac
}

cache_level_desc() {
	case $1 in
		low) echo "Removes files over $CACHE_AGE days old, keeps shader and AUR helper caches" ;;
		medium) echo "Removes everything except shader caches" ;;
		high) echo "Removes everything, shader caches included" ;;
	esac
}

usage() {
	echo "Usage: ${0##*/} [-y] [-n] [-p LEVEL] [-c LEVEL] [-h]"
	echo "  -y        don't ask, run every step without the checklist"
	echo "  -n        dry run, show what would be removed without removing it"
	echo "  -p LEVEL  how much of the pacman cache to remove:"
	echo "              low     $(pacman_level_desc low) (default)"
	echo "              medium  $(pacman_level_desc medium)"
	echo "              high    $(pacman_level_desc high)"
	echo "  -c LEVEL  how much of ~/.cache to remove:"
	echo "              low     $(cache_level_desc low)"
	echo "              medium  $(cache_level_desc medium) (default)"
	echo "              high    $(cache_level_desc high)"
	echo "  -h        show this help"
}

# usage: confirm KEY PROMPT, KEY is the step's checklist item
confirm() {
	local answer
	if [ "$USE_TUI" = true ]; then
		[ "${SELECTED[$1]}" = 1 ]
		return
	fi
	if [ "$NOCONFIRM" = true ]; then
		return 0
	fi
	if ! read -rp "$C_ACCENT$C_BOLD::$C_RESET$C_BOLD $2$C_RESET [Y/n]: " answer && [ -z "$answer" ]; then
		error "input closed, stopping (steps already run stay done)"
		exit 1
	fi
	[ "$answer" != n ] && [ "$answer" != N ]
}

# run a command, or just print it in dry-run mode
run() {
	if [ "$DRYRUN" = true ]; then
		echo "    ${C_YELLOW}[dry-run]$C_RESET $*"
	else
		"$@"
	fi
}

# record a cleanup step that didn't complete, so the script carries on
step_failed() {
	echo "    $C_ERR!!${C_ERR:+$C_RESET} $1 did not complete, continuing" >&2
	FAILED+=("$1")
}
# pacman, AUR helpers and flatpak also exit non-zero when their own prompt is
# answered no, so that only counts as a failure with no-confirm on
tool_failed() {
	if [ "$NOCONFIRM" = true ]; then
		step_failed "$1"
	else
		echo "    $C_ERR!!${C_ERR:+$C_RESET} $1 declined or failed, continuing" >&2
	fi
}

# ask for the sudo password once, just before the first step that needs root
need_sudo() {
	if [ "$DRYRUN" = false ] && [ "$SUDO_OK" != true ]; then
		if ! sudo -v; then
			FAILED+=("$1")
			error "sudo failed, stopping (steps already run stay done)"
			report_failed
		fi
		SUDO_OK=true
	fi
}

report_failed() {
	if [ ${#FAILED[@]} -gt 0 ]; then
		echo "$C_ERR==> Steps that did not complete:${C_ERR:+$C_RESET}" >&2
		printf '    %s\n' "${FAILED[@]}" >&2
		exit 1
	fi
}

# pacman may have started since the startup check, wait for its lock to go
wait_for_pacman() {
	[ -e "$DB_LOCK" ] || return 0
	echo "    Waiting for pacman to finish..."
	while [ -e "$DB_LOCK" ]; do
		sleep 1
	done
}

# total size of paths in bytes
get_size() {
	if [ $# -eq 0 ]; then
		echo 0
		return
	fi
	du -scb "$@" 2>/dev/null | tail -1 | cut -f1
}
convert_human() {
	numfmt --to=iec -- "$1"
}

# total installed size of all packages in bytes
installed_size() {
	LC_ALL=C pacman -Qi | awk '
		/^Installed Size/ {
			m = 1
			if ($5 == "KiB") m = 1024
			else if ($5 == "MiB") m = 1024 ^ 2
			else if ($5 == "GiB") m = 1024 ^ 3
			else if ($5 == "TiB") m = 1024 ^ 4
			s += $4 * m
		}
		END { printf "%d\n", s }'
}

# bytes freed across the run, each step adds how much what it cleans shrank,
# df would also count snapshots holding on to removed files, btrfs freeing
# space in the background and anything else writing to the disk meanwhile
# usage: measure SIZE_CMD [ARGS...], prints 0 in dry-run mode where nothing is freed
measure() {
	if [ "$DRYRUN" = true ]; then
		echo 0
	else
		"$@"
	fi
}
# usage: add_freed BEFORE AFTER
add_freed() {
	if (( $1 > $2 )); then
		FREED=$(( FREED + $1 - $2 ))
	fi
}

# remove paths, or just report them in dry-run mode
# usage: remove [--sudo] [--count N] PATH..., N is the item count to report
remove() {
	local sudo_cmd=() count
	if [ "$1" = --sudo ]; then
		sudo_cmd=(sudo)
		shift
	fi
	if [ "$1" = --count ]; then
		count=$2
		shift 2
	fi
	if [ $# -eq 0 ]; then
		echo "    ${C_DIM}Nothing to remove.$C_RESET"
		return 0
	fi
	if [ "$DRYRUN" = true ]; then
		echo "    ${C_YELLOW}[dry-run]$C_RESET would remove ${count:-$#} item(s), $(convert_human "$(get_size "$@")")"
	else
		"${sudo_cmd[@]}" rm -rf -- "$@"
	fi
}

# cache entries outside KEEP_CACHES
cache_entries() {
	local entry name keep
	for entry in "$CACHE_HOME"/*; do
		name=${entry##*/}
		for keep in "${KEEP_CACHES[@]}"; do
			# shellcheck disable=SC2053  # unquoted on purpose, KEEP_CACHES can hold globs
			[[ $name == $keep ]] && continue 2
		done
		echo "$entry"
	done
}

# find files older than CACHE_AGE days in cache entries outside KEEP_CACHES,
# extra args are the find action (-printf, -delete, ...)
# mtime is used because atime is not updated on noatime mounts
find_old_cache() {
	local entries=() entry
	while IFS= read -r entry; do
		case ${entry##*/} in
			paru|yay) ;;  # AUR helper clones, deleting old files breaks their git repos
			*) entries+=("$entry") ;;
		esac
	done < <(cache_entries)
	[ ${#entries[@]} -eq 0 ] && return 0
	find "${entries[@]}" -type f -mtime +"$CACHE_AGE" "$@"
}

# bytes cache cleaning would free at CACHE_LEVEL
cache_size() {
	local entries
	case $CACHE_LEVEL in
		low) find_old_cache -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }' ;;
		medium) mapfile -t entries < <(cache_entries); get_size "${entries[@]}" ;;
		high) get_size "$CACHE_HOME"/* ;;
	esac
}

# freedesktop trash spec checks, so rm -rf can't be led by a symlink or
# someone else's dir into files that aren't ours
safe_trash_dir() {
	local dir=$1 d
	if [[ $dir == */.Trash/$UID ]]; then
		# the shared .Trash must be a real dir with the sticky bit
		[ -L "${dir%/*}" ] && return 1
		[ -k "${dir%/*}" ] || return 1
	fi
	for d in "$dir" "$dir/files" "$dir/info" "$dir/expunged"; do
		[ -L "$d" ] && return 1
		if [ -e "$d" ] && [ ! -O "$d" ]; then
			return 1
		fi
	done
	return 0
}

# sets TRASH_DIRS: home trash + .Trash-$UID / .Trash/$UID on mounted drives
find_trash_dirs() {
	local target source dir
	TRASH_DIRS=("$DATA_HOME/Trash")
	TRASH_SKIPPED=false
	while read -r target source; do
		# block devices only, network and FUSE mounts can be slow or hang
		[[ $source == /dev/* ]] || continue
		target=$(printf '%b' "${target%/}")  # findmnt escapes spaces as \x20
		for dir in "$target/.Trash-$UID" "$target/.Trash/$UID"; do
			[ -e "$dir" ] || [ -L "$dir" ] || continue
			if safe_trash_dir "$dir"; then
				TRASH_DIRS+=("$dir")
			else
				warning "skipping $dir, not a safe trash dir (symlink, wrong owner or no sticky bit)"
				TRASH_SKIPPED=true
			fi
		done
	done < <(findmnt -rno TARGET,SOURCE)
}

# sets TRASH_CONTENTS, everything inside the trash dirs, and TRASH_FILES,
# how many trashed items that is (info/ and expunged/ are bookkeeping)
trash_contents() {
	local dir files
	TRASH_CONTENTS=()
	TRASH_FILES=0
	for dir in "${TRASH_DIRS[@]}"; do
		files=("$dir"/files/*)
		TRASH_FILES=$(( TRASH_FILES + ${#files[@]} ))
		TRASH_CONTENTS+=("${files[@]}" "$dir"/info/* "$dir"/expunged/*)
	done
}

# sets DOWNLOAD_DIRS, temp dirs left in the pacman cache by interrupted downloads
download_dirs() {
	local dir
	DOWNLOAD_DIRS=()
	for dir in "${PACMAN_CACHE_DIRS[@]}"; do
		DOWNLOAD_DIRS+=("$dir"/download-*)
	done
}

item_label() {
	case $1 in
		orphans) echo "Remove orphaned packages" ;;
		pacman) echo "Clean pacman cache" ;;
		uninstalled) echo "Remove uninstalled package cache" ;;
		paru|yay) echo "Clean $1 cache" ;;
		flatpak) echo "Remove unused flatpak runtimes" ;;
		pacman_tmp) echo "Remove leftover pacman files" ;;
		coredumps) echo "Remove systemd coredumps" ;;
		cache) echo "Clean ~/.cache" ;;
		trash) echo "Clean system trash" ;;
	esac
}

# sets DESC, two lines about a checklist item (or noconfirm), shown under
# the checklist for the row at the cursor
item_desc() {
	case $1 in
		orphans) DESC=("Removes packages installed as dependencies that nothing" "needs anymore, with pacman -Rns.") ;;
		pacman) DESC=("Removes old pacman cache packages, kept for downgrading." "$C_RESET$C_BOLD$PACMAN_LEVEL:$C_RESET$C_DIM $(pacman_level_desc "$PACMAN_LEVEL")") ;;
		uninstalled) DESC=("Removes cached packages of software no longer installed," "reinstalling one later means downloading it again.") ;;
		paru|yay) DESC=("Cleans AUR build files $1 keeps around, the pacman" "cache is left to the steps above.") ;;
		flatpak) DESC=("Removes runtimes and extensions no installed app uses," "same as flatpak uninstall --unused.") ;;
		pacman_tmp) DESC=("Removes temp dirs left behind by interrupted downloads," "the download-* dirs in the pacman cache.") ;;
		coredumps) DESC=("Removes crash dumps saved by systemd-coredump, only" "needed to debug a crash after the fact.") ;;
		cache) DESC=("Cleans app caches in ~/.cache, apps rebuild them as needed." "$C_RESET$C_BOLD$CACHE_LEVEL:$C_RESET$C_DIM $(cache_level_desc "$CACHE_LEVEL")") ;;
		trash)
			local where="${#TRASH_DIRS[@]} locations"
			[ ${#TRASH_DIRS[@]} -eq 1 ] && where="1 location"
			DESC=("Removes files in the trash, at home and on mounted" "drives ($where), they can't be restored afterwards.")
			;;
		noconfirm) DESC=("Passes --noconfirm to pacman and AUR helpers, -y to" "flatpak, otherwise they list what they remove and ask.") ;;
	esac
}

# cache size at CACHE_LEVEL, each level is measured once
update_cache_size() {
	if [ -z "${CACHE_SIZES[$CACHE_LEVEL]}" ]; then
		CACHE_SIZES[$CACHE_LEVEL]=$(cache_size)
	fi
	SIZES[cache]=${CACHE_SIZES[$CACHE_LEVEL]}
}

# bytes freed by the ticked items
selected_size() {
	local key total=0
	for key in "${ITEMS[@]}"; do
		[ "${SELECTED[$key]}" = 1 ] && total=$(( total + ${SIZES[$key]:-0} ))
	done
	echo "$total"
}

# checklist ui, arrow keys or j/k to move, space to tick, left/right to
# change the level of the row at the cursor, enter to run
# rows are the ITEMS, then the no-confirm option
LEVELS=(low medium high)
# items with a level slider and the variable holding their level
declare -gA LEVEL_VAR=([pacman]=PACMAN_LEVEL [cache]=CACHE_LEVEL)

# glyphs need a UTF-8 locale, plain ASCII otherwise
case ${LC_ALL:-${LC_CTYPE:-$LANG}} in
	*[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*)
		TICK=✓
		SEP=' · '
		# shellcheck disable=SC2054  # the comma is a dust glyph
		DUST_SPECKS=(. · ˙ ,)
		PILE='.·˙'
		;;
	*)
		TICK=x
		SEP=' - '
		# shellcheck disable=SC2054  # the comma is a dust glyph
		DUST_SPECKS=(. , "'" '`')
		PILE=".,'"
		;;
esac

# arch logo, with the title and the tools it cleans next to it
# shellcheck disable=SC1003  # backslashes are part of the drawing
LOGO=(
	'      /\'
	'     /  \'
	'    /\   \'
	'   /      \'
	'  /   ,,   \'
	' /   |  |  -\'
	"/_-''    ''-_\\"
)

TICK_TIME=0.08

# upright broom swinging while it walks along a track the width of the
# checklist, sweeping the dust on the floor row
BROOM_PAUSE=15  # ticks of clean track before the next sweep
# swing frames, left, center and right: the handle's column offset from
# BROOM_X and its glyph for each of the 3 handle rows, then where the 3-wide
# bristles start and what they look like
F_OFF=(-1 -2 -3  0 0 0  1 2 3)
# shellcheck disable=SC1003  # backslashes are glyphs
F_CH=('/' '/' '/'  '|' '|' '|'  '\' '\' '\')
F_HEAD=(-5 -1 3)
# shellcheck disable=SC1003
F_BRISTLES=('///' '/|\' '\\\')
SWING=(0 0 1 1 2 2 1 1)  # frame order, each frame held for 2 ticks
new_dust() {
	local i
	DUST=
	for (( i = 0; i < BROOM_W; i++ )); do
		if (( RANDOM % 6 == 0 )); then
			DUST+=${DUST_SPECKS[RANDOM % ${#DUST_SPECKS[@]}]}
		else
			DUST+=' '
		fi
	done
	BROOM_X=-6  # broom column, starts off the left edge
	SWING_I=0
	SWEPT=0
}
broom_step() {
	local f head i
	SWING_I=$(( (SWING_I + 1) % ${#SWING[@]} ))
	if (( SWING_I % 2 == 0 )); then
		BROOM_X=$(( BROOM_X + 1 ))
	fi
	if (( BROOM_X > BROOM_W + 5 + BROOM_PAUSE )); then
		new_dust
		return
	fi
	# the bristles clear the dust they pass over
	f=${SWING[SWING_I]}
	head=$(( BROOM_X + F_HEAD[f] ))
	for (( i = head; i < head + 3; i++ )); do
		if (( i >= 0 && i < BROOM_W )) && [ "${DUST:i:1}" != ' ' ]; then
			DUST=${DUST:0:i}' '${DUST:i+1}
			SWEPT=$(( SWEPT + 1 ))
		fi
	done
}
# sets BROOM_LINES, each swing flicks a puff of the swept dust out the
# side of the bristles it swings to
broom_lines() {
	local f=${SWING[SWING_I]} r col i j ch color prev='' out='' puff=0
	BROOM_LINES=()
	for r in 0 1 2; do
		col=$(( BROOM_X + F_OFF[f * 3 + r] ))
		if (( col >= 0 && col < BROOM_W )); then
			printf -v "BROOM_LINES[$r]" ' %*s%s' "$col" '' "$C_HANDLE${F_CH[f * 3 + r]}$C_RESET"
		else
			BROOM_LINES[r]=
		fi
	done
	(( f != 1 )) && puff=$(( SWEPT < ${#PILE} ? SWEPT : ${#PILE} ))
	for (( i = 0; i < BROOM_W; i++ )); do
		j=$(( i - BROOM_X - F_HEAD[f] ))
		if (( j >= 0 && j < 3 )); then
			ch=${F_BRISTLES[f]:j:1} color=$C_BRISTLE
		elif (( f == 0 && j < 0 && j >= -puff )); then
			ch=${PILE:(-j-1):1} color=$C_DIM
		elif (( f == 2 && j >= 3 && j < 3 + puff )); then
			ch=${PILE:j-3:1} color=$C_DIM
		else
			ch=${DUST:i:1} color=$C_DIM
		fi
		if [ "$color" != "$prev" ]; then
			out+=$C_RESET$color
			prev=$color
		fi
		out+=$ch
	done
	BROOM_LINES[3]=" $out$C_RESET"
}

# gauge of the selected bytes out of everything the checklist can free,
# GAUGE_PCT eases towards GAUGE_TARGET, both in percent
GAUGE_PCT=0
GAUGE_TARGET=0
update_gauge() {
	local key total=0 selected
	selected=$(selected_size)
	for key in "${ITEMS[@]}"; do
		total=$(( total + ${SIZES[$key]:-0} ))
	done
	if (( total > 0 )); then
		GAUGE_TARGET=$(( (selected * 100 + total / 2) / total ))
	else
		GAUGE_TARGET=0
	fi
	GAUGE_TEXT="$(convert_human "$selected") of $(convert_human "$total")"
}
gauge_step() {
	local diff=$(( GAUGE_TARGET - GAUGE_PCT )) step
	step=$(( diff / 3 ))
	(( step == 0 && diff > 0 )) && step=1
	(( step == 0 && diff < 0 )) && step=-1
	GAUGE_PCT=$(( GAUGE_PCT + step ))
}
# sets GAUGE_LINE, [=======>.....]  35% with no arrow head when empty or full
gauge_line() {
	local cells=$(( GAUGE_PCT * GAUGE_W / 100 )) bar empty pct  # full only at 100%
	printf -v bar '%*s' "$cells" ''
	bar=${bar// /=}
	(( cells > 0 && cells < GAUGE_W )) && bar=${bar%=}'>'
	printf -v empty '%*s' "$(( GAUGE_W - cells ))" ''
	empty=${empty// /.}
	printf -v pct '%3d%%' "$GAUGE_PCT"
	GAUGE_LINE=" ${C_DIM}[$C_RESET$C_ACCENT$C_BOLD$bar$C_RESET$C_DIM$empty]$C_RESET $C_ACCENT$C_BOLD$pct$C_RESET  $C_BOLD$GAUGE_TEXT$C_RESET selected$C_DIM, plus package caches$C_RESET"
}

# index of a level in LEVELS
level_index() {
	local i
	for i in "${!LEVELS[@]}"; do
		[ "${LEVELS[i]}" = "$1" ] && break
	done
	echo "$i"
}

# level slider, [=====|-----] medium with the knob at LEVEL,
# usage: slider LEVEL, sets SLIDER_PLAIN and SLIDER (colored)
SLIDER_W=11
slider() {
	local level=$1 i pos fill empty
	i=$(level_index "$level")
	pos=$(( i * (SLIDER_W - 1) / (${#LEVELS[@]} - 1) ))
	printf -v fill '%*s' "$pos" ''
	fill=${fill// /=}
	printf -v empty '%*s' "$(( SLIDER_W - 1 - pos ))" ''
	empty=${empty// /-}
	SLIDER_PLAIN="[$fill|$empty] $level"
	SLIDER="${C_DIM}[$C_RESET$C_ACCENT$C_BOLD$fill$C_RESET$C_BOLD|$C_RESET$C_DIM$empty]$C_RESET $C_BOLD$level$C_RESET"
}

# narrower terminals wrap the checklist's lines
MIN_COLS=75
# usage: pick_layout ROWS COLS, sets LAYOUT to what fits: full, compact (no
# logo or broom) or small (only a resize message), MIN_ROWS to the height
# compact needs, ANIM_ROW to the first row draw_anim rewrites and the widths
# that stretch the checklist to COLS - 1
pick_layout() {
	ROW_PAD=$(( $2 - 15 ))  # label and padding, row is ' [x] label<pad> size '
	BROOM_W=$(( $2 - 2 ))
	# 40 fixed chars of gauge_line plus a 14-char GAUGE_TEXT at most
	GAUGE_W=$(( $2 - 55 ))
	local list=$(( ${#ITEMS[@]} + 8 )) dry=0  # the list, no-confirm row, description, hints and blank lines
	if [ "$DRYRUN" = true ]; then
		dry=1
	fi
	MIN_ROWS=$(( 3 + dry + list ))  # title, dry-run line, gauge, blank line
	if (( $2 < MIN_COLS || $1 < MIN_ROWS )); then
		LAYOUT=small
	elif (( $1 < ${#LOGO[@]} + 7 + list )); then  # logo, blank line, broom, gauge, blank line
		LAYOUT=compact
		ANIM_ROW=$(( 2 + dry ))
	else
		LAYOUT=full
		ANIM_ROW=$(( ${#LOGO[@]} + 2 ))
	fi
}

# append a line to FRAME, \e[K clears what's left of the previous frame's line
frame_line() {
	FRAME+=$1$'\e[K\n'
	FRAME_LINES=$(( FRAME_LINES + 1 ))
}
# write FRAME over the old one, without the last newline that would scroll
# a full screen, \e[J clears anything below
print_frame() {
	printf '%s\e[J' "${FRAME%$'\n'}"
}

# usage: draw_row ROW TICKED LABEL [SIZE [STYLED]]
# STYLED is LABEL with colors, used on ticked rows outside the cursor
# the padding counts characters, printf's width would count bytes
draw_row() {
	local label=$3 styled=${5:-$3} pad size
	printf -v pad '%*s' "$(( ROW_PAD - ${#label} ))" ''
	printf -v size '%7s' "$4"
	if [ "$1" -eq "$CURSOR" ]; then
		local mark=' '
		[ "$2" = 1 ] && mark=$TICK
		frame_line "$C_CURSOR [$mark] $label$pad $size "$'\e[0m'
	elif [ "$2" = 1 ]; then
		frame_line " ${C_DIM}[$C_RESET$C_GREEN$C_BOLD$TICK$C_RESET$C_DIM]$C_RESET $styled$pad $C_YELLOW$size$C_RESET "
	else
		frame_line " ${C_DIM}[ ] $label$pad $size$C_RESET "
	fi
}

# key hints, usage: hints KEY DESC [KEY DESC...]
hints() {
	local line=
	while [ $# -gt 0 ]; do
		line+=" $C_ACCENT$C_BOLD$1$C_RESET $C_DIM$2$C_RESET "
		shift 2
	done
	frame_line "$line"
}

# the frame is built in FRAME and written in one go over the old one,
# clearing the screen first would make it flicker
draw_menu() {
	local i key size line label styled
	FRAME=$'\e[H' FRAME_LINES=0
	if [ "$LAYOUT" = small ]; then
		frame_line "Terminal too small, resize to at least ${MIN_COLS}x$MIN_ROWS"
		print_frame
		return
	fi
	update_gauge
	if [ "$LAYOUT" = full ]; then
		for i in "${!LOGO[@]}"; do
			printf -v line ' %-14s' "${LOGO[i]}"
			frame_line "$C_ACCENT$C_BOLD$line$C_RESET   ${HEADER[i]}"
		done
		frame_line ''
		broom_lines
		for line in "${BROOM_LINES[@]}"; do
			frame_line "$line"
		done
	else
		frame_line " $TITLE"
		if [ "$DRYRUN" = true ]; then
			frame_line " $DRYRUN_NOTE"
		fi
	fi
	gauge_line
	frame_line "$GAUGE_LINE"
	frame_line ''
	for i in "${!ITEMS[@]}"; do
		key=${ITEMS[i]}
		size=
		[ -n "${SIZES[$key]}" ] && size=$(convert_human "${SIZES[$key]}")
		label=$(item_label "$key") styled=
		if [ -n "${LEVEL_VAR[$key]}" ]; then
			# padded so the sliders line up
			printf -v label '%-18s' "$label"
			slider "${!LEVEL_VAR[$key]}"
			styled="$label  $SLIDER"
			label+="  $SLIDER_PLAIN"
		fi
		draw_row "$i" "${SELECTED[$key]}" "$label" "$size" "$styled"
	done
	frame_line ''
	draw_row "$NOCONFIRM_ROW" "$([ "$NOCONFIRM" = true ] && echo 1)" "No-confirm (package managers won't ask)"
	# pins the description, a blank line and the hints (5 lines) to the bottom
	while (( FRAME_LINES < TERM_ROWS - 5 )); do
		frame_line ''
	done
	if [ "$CURSOR" -eq "$NOCONFIRM_ROW" ]; then
		item_desc noconfirm
	else
		item_desc "${ITEMS[CURSOR]}"
	fi
	for line in "${DESC[@]}"; do
		frame_line " $C_DIM$line$C_RESET"
	done
	frame_line ''
	hints up/down move space tick a all/none left/right level
	hints enter run q quit
	print_frame
}

# animation tick, rewrites only the broom and gauge rows
draw_anim() {
	local line out=
	[ "$LAYOUT" = small ] && return
	if [ "$LAYOUT" = full ]; then
		broom_lines
		for line in "${BROOM_LINES[@]}"; do
			out+=$line$'\e[K\n'
		done
	fi
	gauge_line
	printf '\e[%d;1H%s\e[K' "$ANIM_ROW" "$out$GAUGE_LINE"
}

tui_restore() {
	printf '\e[?25h\e[?1049l'  # show cursor, leave alternate screen
	stty "$STTY_SAVED"
}

menu_abort() {
	tui_restore
	trap - EXIT WINCH
	echo "Aborted, nothing was removed."
	exit 0
}

run_menu() {
	local key rest i all var status helper subtitle redraw=true resized=true
	CURSOR=0
	NOCONFIRM_ROW=${#ITEMS[@]}
	ROWS=$(( ${#ITEMS[@]} + 1 ))
	TITLE="${C_BOLD}arch-cleanup$C_RESET"
	DRYRUN_NOTE="${C_YELLOW}dry run, nothing will be removed$C_RESET"
	subtitle=pacman
	for helper in "${AUR_HELPERS[@]}"; do
		subtitle+=$SEP$helper
	done
	[ "$HAS_FLATPAK" = true ] && subtitle+=${SEP}flatpak
	subtitle+=${SEP}cache${SEP}trash
	HEADER=('' "$TITLE" "$C_DIM$subtitle$C_RESET")
	[ "$DRYRUN" = true ] && HEADER+=("$DRYRUN_NOTE")

	STTY_SAVED=$(stty -g)
	trap tui_restore EXIT
	trap 'resized=true' WINCH
	stty -echo -icanon  # keys pressed between reads would echo over the checklist
	printf '\e[?1049h\e[?25l'  # alternate screen, hide cursor
	while true; do
		if [ "$resized" = true ]; then
			read -r TERM_ROWS TERM_COLS <<< "$(stty size)"
			pick_layout "$TERM_ROWS" "$TERM_COLS"
			new_dust  # the track width changed
			resized=false
			redraw=true
		fi
		if [ "$redraw" = true ]; then
			draw_menu
			redraw=false
		fi
		# wait for a key, or time out and draw the next animation frame
		status=0
		IFS= read -rsn1 -t "$TICK_TIME" key || status=$?
		if [ "$status" -gt 128 ]; then
			broom_step
			gauge_step
			draw_anim
			continue
		elif [ "$status" -ne 0 ]; then
			menu_abort  # input closed
		fi
		redraw=true
		if [ "$key" = $'\e' ]; then
			IFS= read -rsn2 -t 0.05 rest || true
			key+=$rest
		fi
		# only quitting works while the checklist doesn't fit
		if [ "$LAYOUT" = small ]; then
			case $key in
				q|Q) menu_abort ;;
			esac
			continue
		fi
		case $key in
			$'\e[A'|k) CURSOR=$(( (CURSOR + ROWS - 1) % ROWS )) ;;
			$'\e[B'|j) CURSOR=$(( (CURSOR + 1) % ROWS )) ;;
			' ')
				if [ "$CURSOR" -eq "$NOCONFIRM_ROW" ]; then
					[ "$NOCONFIRM" = true ] && NOCONFIRM=false || NOCONFIRM=true
				else
					key=${ITEMS[CURSOR]}
					SELECTED[$key]=$(( 1 - ${SELECTED[$key]} ))
				fi
				;;
			a)
				# untick all if everything is ticked, otherwise tick all
				all=0
				for i in "${ITEMS[@]}"; do
					[ "${SELECTED[$i]}" = 1 ] || all=1
				done
				for i in "${ITEMS[@]}"; do
					SELECTED[$i]=$all
				done
				;;
			$'\e[C'|$'\e[D'|l|h)
				# only rows with a level slider
				[ "$CURSOR" -eq "$NOCONFIRM_ROW" ] && continue
				var=${LEVEL_VAR[${ITEMS[CURSOR]}]}
				[ -z "$var" ] && continue
				i=$(level_index "${!var}")
				case $key in
					$'\e[C'|l) i=$(( i < 2 ? i + 1 : 2 )) ;;
					*) i=$(( i > 0 ? i - 1 : 0 )) ;;
				esac
				printf -v "$var" '%s' "${LEVELS[i]}"
				[ "$var" = CACHE_LEVEL ] && update_cache_size
				;;
			'') break ;;  # enter
			q|Q) menu_abort ;;
		esac
	done
	tui_restore
	trap - EXIT WINCH
}

main() {
	set -e  # stop on setup errors, cleanup steps record failures and carry on
	shopt -s nullglob dotglob  # unmatched globs expand to nothing, * matches dotfiles

	NOCONFIRM=false
	DRYRUN=false
	PACMAN_LEVEL=low
	CACHE_LEVEL=medium
	while getopts "ynp:c:h" opt; do
		case $opt in
			y) NOCONFIRM=true ;;
			n) DRYRUN=true ;;
			p) PACMAN_LEVEL=$OPTARG ;;
			c) CACHE_LEVEL=$OPTARG ;;
			h) usage; exit 0 ;;
			*) usage >&2; exit 1 ;;
		esac
	done

	case $PACMAN_LEVEL in
		low|medium|high) ;;
		*) error "Invalid pacman cache level: $PACMAN_LEVEL"; usage >&2; exit 1 ;;
	esac
	case $CACHE_LEVEL in
		low|medium|high) ;;
		*) error "Invalid cache level: $CACHE_LEVEL"; usage >&2; exit 1 ;;
	esac

	if [ "$EUID" -eq 0 ]; then
		error "Don't run as root, run as your normal user (sudo is used where needed)."
		exit 1
	fi
	if ! command -v paccache >/dev/null; then
		error "paccache not found, install it with: sudo pacman -S pacman-contrib"
		exit 1
	fi

	local dirs
	dirs=$(pacman-conf CacheDir)
	mapfile -t PACMAN_CACHE_DIRS <<< "$dirs"
	PACMAN_CACHE_DIRS=("${PACMAN_CACHE_DIRS[@]%/}")
	DB_LOCK=$(pacman-conf DBPath)
	DB_LOCK=${DB_LOCK%/}/db.lck
	if [ -e "$DB_LOCK" ]; then
		error "pacman is running ($DB_LOCK exists), try again when it's done."
		echo "If no pacman is running, remove the stale lock with: sudo rm $DB_LOCK" >&2
		exit 1
	fi

	# relative XDG paths are invalid per the spec and ignored
	CACHE_HOME=$HOME/.cache
	[[ $XDG_CACHE_HOME == /* ]] && CACHE_HOME=$XDG_CACHE_HOME
	DATA_HOME=$HOME/.local/share
	[[ $XDG_DATA_HOME == /* ]] && DATA_HOME=$XDG_DATA_HOME

	# checklist in a terminal, plain Y/n prompts otherwise (e.g. piped input)
	if [ "$NOCONFIRM" = false ] && [ -t 0 ] && [ -t 1 ]; then
		USE_TUI=true
	else
		USE_TUI=false
	fi

	FAILED=()
	FREED=0
	SUDO_OK=false

	find_trash_dirs
	trash_contents

	FLATPAK_DIRS=(/var/lib/flatpak "$DATA_HOME/flatpak")
	HAS_FLATPAK=false
	command -v flatpak >/dev/null && HAS_FLATPAK=true

	# every installed AUR helper gets its own step, the item key is its name
	AUR_HELPERS=()
	for helper in paru yay; do
		command -v "$helper" >/dev/null && AUR_HELPERS+=("$helper")
	done

	# checklist items in the order the steps run, only those that apply to this system
	ITEMS=(orphans pacman uninstalled)
	ITEMS+=("${AUR_HELPERS[@]}")
	[ "$HAS_FLATPAK" = true ] && ITEMS+=(flatpak)
	ITEMS+=(pacman_tmp coredumps cache trash)

	# everything is ticked to start with, like answering Y to every prompt
	declare -gA SELECTED
	for key in "${ITEMS[@]}"; do
		SELECTED[$key]=1
	done

	# bytes freed per item, where it can be known upfront
	declare -gA SIZES CACHE_SIZES
	download_dirs
	SIZES[pacman_tmp]=$(get_size "${DOWNLOAD_DIRS[@]}")
	SIZES[coredumps]=$(get_size "$COREDUMP_DIR"/*)
	SIZES[trash]=$(get_size "${TRASH_CONTENTS[@]}")
	update_cache_size

	if [ "$USE_TUI" = true ]; then
		run_menu
		ANY_SELECTED=false
		for key in "${ITEMS[@]}"; do
			[ "${SELECTED[$key]}" = 1 ] && ANY_SELECTED=true
		done
		if [ "$ANY_SELECTED" = false ]; then
			echo "Nothing selected."
			exit 0
		fi
	fi

	if [ "$NOCONFIRM" = true ]; then
		NOCONFIRM_FLAG=(--noconfirm)
		FLATPAK_FLAG=(-y)
	else
		NOCONFIRM_FLAG=()
		FLATPAK_FLAG=()
	fi
	if [ "$DRYRUN" = true ]; then
		PACCACHE_OP=d
	else
		PACCACHE_OP=r
	fi

	# prompt mode hasn't asked yet, so every step still counts
	if [ "$USE_TUI" = false ] && [ "$NOCONFIRM" = false ]; then
		msg "Up to $C_YELLOW$(convert_human "$(selected_size)")$C_RESET$C_BOLD can be freed"
	else
		msg "Total directory space to be freed: $C_YELLOW$(convert_human "$(selected_size)")"
	fi

	# orphans first, so the paccache steps also clear their cached packages
	REMOVED_PACKAGES=false
	if confirm orphans "Remove orphaned packages?"; then
		msg "Removing orphaned packages..."
		wait_for_pacman
		mapfile -t ORPHANS < <(pacman -Qtdq)
		if [ ${#ORPHANS[@]} -gt 0 ]; then
			need_sudo "orphaned packages"
			# measured across all packages since -s also removes their unneeded deps
			before=$(measure installed_size)
			run sudo pacman -Rns "${NOCONFIRM_FLAG[@]}" "${ORPHANS[@]}" || tool_failed "orphaned packages"
			if [ "$DRYRUN" = true ]; then
				while IFS= read -r line; do
					echo "      $C_DIM$line$C_RESET"
				done < <(pacman -Rsp "${ORPHANS[@]}")  # -n can't be combined with -p, the list is the same
			fi
			after=$(measure installed_size)
			(( before > after )) && REMOVED_PACKAGES=true
			add_freed "$before" "$after"
		else
			echo "    ${C_DIM}No orphans found.$C_RESET"
		fi
	fi

	if confirm pacman "Clean pacman cache (level: $PACMAN_LEVEL)?"; then
		PACMAN_KEEP=$(pacman_keep "$PACMAN_LEVEL")
		msg "Cleaning pacman cache (level: $PACMAN_LEVEL, keep $PACMAN_KEEP)..."
		wait_for_pacman
		need_sudo "pacman cache"
		before=$(measure get_size "${PACMAN_CACHE_DIRS[@]}")
		paccache -"$PACCACHE_OP"k"$PACMAN_KEEP" || step_failed "pacman cache"
		add_freed "$before" "$(measure get_size "${PACMAN_CACHE_DIRS[@]}")"
	fi

	if confirm uninstalled "Remove uninstalled package cache?"; then
		msg "Removing uninstalled package cache..."
		wait_for_pacman
		need_sudo "uninstalled package cache"
		before=$(measure get_size "${PACMAN_CACHE_DIRS[@]}")
		paccache -"$PACCACHE_OP"uk0 || step_failed "uninstalled package cache"
		add_freed "$before" "$(measure get_size "${PACMAN_CACHE_DIRS[@]}")"
	fi

	# -a: AUR only, the pacman cache is handled by paccache above
	for helper in "${AUR_HELPERS[@]}"; do
		if confirm "$helper" "Clean $helper cache?"; then
			msg "Cleaning $helper cache..."
			before=$(measure get_size "$CACHE_HOME/$helper")
			run "$helper" -Sca "${NOCONFIRM_FLAG[@]}" || tool_failed "$helper cache"
			add_freed "$before" "$(measure get_size "$CACHE_HOME/$helper")"
		fi
	done
	if [ ${#AUR_HELPERS[@]} -eq 0 ] && [ "$USE_TUI" = false ]; then
		echo "No supported aur helpers found :("
	fi

	if [ "$HAS_FLATPAK" = true ] && confirm flatpak "Remove unused flatpak runtimes?"; then
		msg "Removing unused flatpak runtimes..."
		before=$(measure get_size "${FLATPAK_DIRS[@]}")
		run flatpak uninstall --unused "${FLATPAK_FLAG[@]}" || tool_failed "flatpak"
		add_freed "$before" "$(measure get_size "${FLATPAK_DIRS[@]}")"
	fi

	if confirm pacman_tmp "Remove leftover pacman files?"; then
		msg "Removing leftover pacman download temp dirs..."
		wait_for_pacman
		download_dirs
		[ ${#DOWNLOAD_DIRS[@]} -gt 0 ] && need_sudo "leftover pacman files"
		before=$(measure get_size "${DOWNLOAD_DIRS[@]}")
		remove --sudo "${DOWNLOAD_DIRS[@]}" || step_failed "leftover pacman files"
		download_dirs
		add_freed "$before" "$(measure get_size "${DOWNLOAD_DIRS[@]}")"
	fi

	if confirm coredumps "Remove systemd coredumps?"; then
		msg "Removing systemd coredumps..."
		COREDUMPS=("$COREDUMP_DIR"/*)
		[ ${#COREDUMPS[@]} -gt 0 ] && need_sudo coredumps
		before=$(measure get_size "${COREDUMPS[@]}")
		remove --sudo "${COREDUMPS[@]}" || step_failed "coredumps"
		add_freed "$before" "$(measure get_size "$COREDUMP_DIR"/*)"
	fi

	if confirm cache "Clean system cache (level: $CACHE_LEVEL)?"; then
		msg "Cleaning system cache (level: $CACHE_LEVEL)..."
		before=$(measure cache_size)
		case $CACHE_LEVEL in
			low)
				if [ "$DRYRUN" = true ]; then
					echo "    ${C_YELLOW}[dry-run]$C_RESET would remove $(find_old_cache -printf '.' | wc -c) file(s) older than $CACHE_AGE days, $(convert_human "$(cache_size)")"
				else
					find_old_cache -delete || step_failed "system cache"
				fi
				;;
			medium)
				mapfile -t CACHE_ENTRIES < <(cache_entries)
				remove "${CACHE_ENTRIES[@]}" || step_failed "system cache"
				;;
			high)
				remove "$CACHE_HOME"/* || step_failed "system cache"
				;;
		esac
		add_freed "$before" "$(measure cache_size)"
	fi

	if confirm trash "Clean system trash?"; then
		msg "Cleaning system trash (${#TRASH_DIRS[@]} location(s))..."
		trash_contents  # pick up anything trashed while the checklist was open
		before=$(measure get_size "${TRASH_CONTENTS[@]}")
		remove --count "$TRASH_FILES" "${TRASH_CONTENTS[@]}" || step_failed "system trash"
		if [ "$DRYRUN" = false ]; then
			# directorysizes caches the size of trashed dirs, stale once they're gone
			for dir in "${TRASH_DIRS[@]}"; do
				rm -f -- "$dir/directorysizes"
			done
			# KDE keeps its own empty/full state in trashrc, emptying through
			# ktrash updates it, otherwise the trash still shows as full. ktrash
			# empties every trash it knows, so not when one was skipped
			if [ "$TRASH_SKIPPED" = false ]; then
				if command -v ktrash6 >/dev/null; then
					ktrash6 --empty >/dev/null 2>&1 || true
				elif command -v ktrash5 >/dev/null; then
					ktrash5 --empty >/dev/null 2>&1 || true
				fi
			fi
		fi
		trash_contents
		add_freed "$before" "$(measure get_size "${TRASH_CONTENTS[@]}")"
	fi

	if [ "$DRYRUN" = true ]; then
		msg "${C_YELLOW}Dry run, nothing was removed."
	else
		msg "Total space freed: $C_GREEN$(convert_human "$FREED")"
		# snap-pac snapshots around pacman -Rns keep the removed files on disk
		if [ "$REMOVED_PACKAGES" = true ] && command -v snapper >/dev/null; then
			echo "    ${C_DIM}Removed packages stay on disk in snapper snapshots until those are cleaned up.$C_RESET"
		fi
	fi

	report_failed
}

# sourced by the tests, run only when executed
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	main "$@"
fi
