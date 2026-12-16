#!/usr/bin/env bats
# The script runs with a PATH of the stubs plus the few real tools it needs,
# so real pacman, AUR helpers, ktrash or sudo are never reached, and every
# path it cleans points into BATS_TEST_TMPDIR.

SCRIPT="$BATS_TEST_DIRNAME/../arch-cleanup.sh"

setup() {
	T=$BATS_TEST_TMPDIR
	export HOME=$T/home
	export XDG_CACHE_HOME=$HOME/.cache XDG_DATA_HOME=$HOME/.local/share
	export STUB_LOG=$T/log STUB_MOUNTS=$T/mounts
	export STUB_CACHEDIRS=$T/pkg STUB_DBPATH=$T/db
	COREDUMP_DIR=$T/coredump
	export LANG=C.UTF-8
	unset STUB_ORPHANS STUB_RNS_EXIT STUB_LOCK_ONCE STUB_SUDO_V_EXIT NO_COLOR PRE
	mkdir -p "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$T/pkg" "$T/db" "$COREDUMP_DIR" "$T/bin"
	: > "$STUB_LOG"
	: > "$STUB_MOUNTS"
	local tool
	for tool in du tail cut numfmt awk find wc rm sleep stty touch cat; do
		ln -s "$(command -v "$tool")" "$T/bin/$tool"
	done
	STUB_PATH=$BATS_TEST_DIRNAME/stubs:$T/bin
}

# sourced rather than executed, so COREDUMP_DIR, and functions named in PRE,
# can be overridden before main runs
cleanup() {
	PATH=$STUB_PATH CD=$COREDUMP_DIR "$BASH" -c \
		'source "$1"; shift; COREDUMP_DIR=$CD; eval "$PRE"; main "$@"' \
		arch-cleanup.sh "$SCRIPT" "$@"
}

# n answers for the prompts in order: orphans pacman uninstalled paru flatpak
# pacman_tmp coredumps cache trash, plus spares
answers() {
	printf '%s\n' "$@" n n n n n n n n n n
}

old_file() {
	mkdir -p "${1%/*}"
	echo data > "$1"
	touch -d '40 days ago' "$1"
}

@test "low cache level keeps AUR helper clones" {
	old_file "$XDG_CACHE_HOME/foo/old"
	old_file "$XDG_CACHE_HOME/paru/clone/x/.git/objects/ab/old"
	old_file "$XDG_CACHE_HOME/yay/x/.git/objects/ab/old"
	run cleanup -y -c low
	[ "$status" -eq 0 ]
	[ ! -e "$XDG_CACHE_HOME/foo/old" ]
	[ -e "$XDG_CACHE_HOME/paru/clone/x/.git/objects/ab/old" ]
	[ -e "$XDG_CACHE_HOME/yay/x/.git/objects/ab/old" ]
}

@test "closed input in prompt mode stops the run" {
	run cleanup </dev/null
	[ "$status" -eq 1 ]
	[[ $output == *"error: input closed, stopping (steps already run stay done)"* ]]
	[[ $output == *"Up to "*" can be freed"* ]]
	! grep -E '^(sudo|paccache|paru|flatpak)|-Rns' "$STUB_LOG"
}

@test "pacman steps wait for the lock" {
	export STUB_LOCK_ONCE=$T/db/db.lck
	run cleanup -n -y
	[ "$status" -eq 0 ]
	[ "$(grep -c 'Waiting for pacman to finish...' <<< "$output")" -eq 1 ]
	[ "$(grep -c '^paccache' "$STUB_LOG")" -eq 2 ]
	[ ! -e "$T/db/db.lck" ]
}

@test "every pacman step checks the lock" {
	export STUB_ORPHANS=foo
	export PRE='wait_for_pacman() { echo wait >> "$STUB_LOG"; }'
	run cleanup -n -y
	[ "$status" -eq 0 ]
	# orphans, pacman, uninstalled and pacman_tmp
	[ "$(grep -c '^wait$' "$STUB_LOG")" -eq 4 ]
	[ "$(grep -B1 '^pacman -Qtdq' "$STUB_LOG" | head -1)" = wait ]
}

@test "orphans are removed before paccache runs" {
	export STUB_ORPHANS=foo
	run cleanup -y
	[ "$status" -eq 0 ]
	rns=$(grep -n '^pacman -Rns' "$STUB_LOG" | head -1 | cut -d: -f1)
	pc=$(grep -n '^paccache' "$STUB_LOG" | head -1 | cut -d: -f1)
	[ -n "$rns" ] && [ -n "$pc" ] && [ "$rns" -lt "$pc" ]
}

@test "checklist layout fits the terminal size" {
	source "$SCRIPT"
	ITEMS=(a b c d e f g)
	DRYRUN=false
	pick_layout 40 100; [ "$LAYOUT" = full ]
	pick_layout 29 75; [ "$LAYOUT" = full ]
	pick_layout 28 75; [ "$LAYOUT" = compact ]
	pick_layout 24 80; [ "$LAYOUT" = compact ]
	pick_layout 18 75; [ "$LAYOUT" = compact ]
	pick_layout 17 75; [ "$LAYOUT" = small ]
	pick_layout 40 74; [ "$LAYOUT" = small ]
	pick_layout 15 60; [ "$LAYOUT" = small ]
	# the script's own run() replaced bats' run when it was sourced
	out=$(draw_menu)
	[[ $out == *"Terminal too small, resize to at least 75x18"* ]]
	DRYRUN=true
	pick_layout 18 75; [ "$LAYOUT" = small ]
	pick_layout 19 75; [ "$LAYOUT" = compact ]
}

@test "checklist fills the terminal" {
	source "$SCRIPT"
	declare -A SELECTED SIZES
	ITEMS=(orphans pacman_tmp coredumps)
	SELECTED=([orphans]=1 [pacman_tmp]=1)
	# widest gauge text, 1001M of 1010M
	SIZES=([orphans]=1048576000 [pacman_tmp]=1 [coredumps]=10485759)
	CURSOR=0 NOCONFIRM_ROW=3 DRYRUN=false NOCONFIRM=false
	HEADER=('' title)
	TERM_ROWS=40
	pick_layout 40 120
	new_dust
	strip() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }
	mapfile -t lines < <(draw_menu | strip)
	[ "${#lines[@]}" -eq 40 ]
	[[ ${lines[39]} == *"enter run"* ]]
	local cursor gauge dust
	cursor=$(printf '%s\n' "${lines[@]}" | grep 'orphaned packages')
	gauge=$(printf '%s\n' "${lines[@]}" | grep 'selected, plus')
	dust=${lines[${#LOGO[@]} + 4]}
	[[ $gauge == *"1001M of 1010M"* ]]
	[ "${#cursor}" -eq 119 ]
	[ "${#gauge}" -eq 119 ]
	[ "${#dust}" -eq 119 ]
	pick_layout 24 75
	[ "$GAUGE_W" -eq 20 ] && [ "$BROOM_W" -eq 73 ]
	TERM_ROWS=24
	pick_layout 24 80
	[ "$LAYOUT" = compact ]
	mapfile -t lines < <(draw_menu | strip)
	[ "${#lines[@]}" -eq 24 ]
	[[ ${lines[23]} == *"enter run"* ]]
}

@test "one-line descriptions keep the hints on the last row" {
	source "$SCRIPT"
	declare -A SELECTED SIZES
	ITEMS=(orphans coredumps)
	NOCONFIRM_ROW=2 DRYRUN=false NOCONFIRM=false TERM_ROWS=40
	HEADER=('' title)
	pick_layout 40 100
	new_dust
	strip() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }
	local cursor
	for cursor in 0 1 2; do
		CURSOR=$cursor
		mapfile -t lines < <(draw_menu | strip)
		[ "${#lines[@]}" -eq 40 ]
		[[ ${lines[39]} == *"enter run"* ]]
		[[ ${lines[35]} == " Removes "* || ${lines[35]} == " Passes "* ]]
	done
}

@test "tagline is dropped when it would reach the last column" {
	source "$SCRIPT"
	declare -A SELECTED SIZES
	ITEMS=(orphans)
	CURSOR=0 NOCONFIRM_ROW=1 DRYRUN=false NOCONFIRM=false TERM_ROWS=40
	HEADER=('' title)
	strip() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }
	local cols line out
	for cols in 75 78 79 100; do
		pick_layout 40 "$cols"
		[ "$LAYOUT" = full ]
		new_dust
		out=$(draw_menu | strip)
		while IFS= read -r line; do
			[ "${#line}" -lt "$cols" ]
		done <<< "$out"
		if (( cols >= 79 )); then
			[[ $out == *"$TAGLINE"* ]]
		else
			[[ $out != *"$TAGLINE"* ]]
		fi
	done
}

@test "a declined pacman prompt is not a failure without -y" {
	export STUB_ORPHANS=foo STUB_RNS_EXIT=1
	run cleanup < <(answers y)
	[ "$status" -eq 0 ]
	[[ $output == *"orphaned packages declined or failed, continuing"* ]]
	[[ $output != *"did not complete"* ]]
}

@test "a pacman failure with -y is a failure" {
	export STUB_ORPHANS=foo STUB_RNS_EXIT=1
	run cleanup -y
	[ "$status" -eq 1 ]
	[[ $output == *"orphaned packages did not complete"* ]]
}

@test "pacman-conf CacheDir and DBPath are used" {
	export LC_ALL=C  # sizes use a decimal point
	export STUB_CACHEDIRS=$T/pkgA:$T/pkgB
	mkdir -p "$T/pkgA/download-1" "$T/pkgB/download-2"
	head -c 1048576 /dev/zero > "$T/pkgA/download-1/f"
	head -c 1048576 /dev/zero > "$T/pkgB/download-2/f"
	run cleanup -n -y
	[ "$status" -eq 0 ]
	[[ $output == *$'leftover pacman download temp dirs...\n    [dry-run] would remove 2 item(s), 2.0M'* ]]
	touch "$T/db/db.lck"
	run cleanup -n -y
	[ "$status" -eq 1 ]
	[[ $output == *"($T/db/db.lck exists)"* ]]
}

@test "XDG cache and data dirs are used" {
	export XDG_CACHE_HOME=$T/xcache XDG_DATA_HOME=$T/xdata
	mkdir -p "$XDG_CACHE_HOME/foo" "$HOME/.cache/bar" "$XDG_DATA_HOME/Trash/files/a" "$HOME/.local/share/Trash/files/b"
	run cleanup -y
	[ "$status" -eq 0 ]
	[ ! -e "$XDG_CACHE_HOME/foo" ]
	[ -e "$HOME/.cache/bar" ]
	[ ! -e "$XDG_DATA_HOME/Trash/files/a" ]
	[ -e "$HOME/.local/share/Trash/files/b" ]
}

@test "trash is only searched on safe dirs of block devices" {
	m=$T/mnt
	mkdir -p "$m/fuse/.Trash-$UID/files/a" "$m/good/.Trash-$UID/files/a" \
		"$m/elsewhere/$UID/files/a" "$m/nosticky/.Trash/$UID/files/a" \
		"$m/sticky/.Trash/$UID/files/a" "$m/filelink/.Trash-$UID" "$m/link"
	ln -s "$m/elsewhere" "$m/link/.Trash"
	ln -s "$m/elsewhere/$UID/files" "$m/filelink/.Trash-$UID/files"
	chmod +t "$m/sticky/.Trash"
	cat > "$STUB_MOUNTS" <<-EOF
		$m/fuse fuse.sshfs
		$m/good /dev/sda1
		$m/link /dev/sdb1
		$m/nosticky /dev/sdc1
		$m/sticky /dev/sdd1[/@data]
		$m/filelink /dev/sde1
	EOF
	run cleanup -n -y
	[ "$status" -eq 0 ]
	[[ $output == *"Cleaning system trash (3 location(s))"* ]]
	[[ $output == *"warning: skipping $m/link/.Trash/$UID, not a safe trash dir (symlink, wrong owner or no sticky bit)"* ]]
	[[ $output == *"warning: skipping $m/nosticky/.Trash/$UID, not a safe trash dir"* ]]
	[[ $output == *"warning: skipping $m/filelink/.Trash-$UID, not a safe trash dir"* ]]
}

@test "ktrash only runs when no trash dir was skipped" {
	mkdir -p "$T/mnt/.Trash"
	echo "$T/mnt /dev/sda1" > "$STUB_MOUNTS"
	run cleanup -y
	[ "$status" -eq 0 ]
	grep -q '^ktrash6 --empty' "$STUB_LOG"
	mkdir "$T/mnt/.Trash/$UID"
	: > "$STUB_LOG"
	run cleanup -y
	[ "$status" -eq 0 ]
	[[ $output == *"warning: skipping $T/mnt/.Trash/$UID"* ]]
	! grep -q '^ktrash6' "$STUB_LOG"
}

@test "a failed sudo stops with the summary" {
	export STUB_ORPHANS=foo STUB_SUDO_V_EXIT=1
	run cleanup -y
	[ "$status" -eq 1 ]
	[[ $output == *"error: sudo failed, stopping (steps already run stay done)"* ]]
	[[ $output == *$'Steps that did not complete:\n    orphaned packages'* ]]
	[ "$(grep -c '^pacman -Rns\|^paccache' "$STUB_LOG")" -eq 0 ]
	[[ $output != *"Cleaning system cache"* ]]
}

@test "checklist descriptions don't hardcode the cache path" {
	source "$SCRIPT"
	PACMAN_LEVEL=low
	local item
	for item in pacman pacman_tmp; do
		item_desc "$item"
		[[ "${DESC[*]}" != *"/var/cache"* ]]
	done
	item_desc pacman
	[[ "${DESC[*]}" == *"pacman cache"* ]]
}

@test "dry run lists the orphans pacman would remove" {
	export STUB_ORPHANS="foo bar"
	run cleanup -n -y
	[ "$status" -eq 0 ]
	grep -q '^pacman -Rsp foo bar' "$STUB_LOG"
	[[ $output == *$'\n      foo\n      bar'* ]]
}

@test "steps that don't need root don't call sudo" {
	mkdir -p "$XDG_CACHE_HOME/foo" "$XDG_DATA_HOME/Trash/files/a"
	run cleanup < <(answers n n n n n n n y y)
	[ "$status" -eq 0 ]
	[ ! -e "$XDG_CACHE_HOME/foo" ]
	[ ! -e "$XDG_DATA_HOME/Trash/files/a" ]
	! grep -q '^sudo' "$STUB_LOG"
}

@test "trash dry run counts trashed files only" {
	mkdir -p "$XDG_DATA_HOME/Trash/files/a" "$XDG_DATA_HOME/Trash/info" "$XDG_DATA_HOME/Trash/expunged/x"
	touch "$XDG_DATA_HOME/Trash/files/b" "$XDG_DATA_HOME/Trash/files/c"
	touch "$XDG_DATA_HOME/Trash/info/"{a,b,c}.trashinfo
	run cleanup -n -y
	[ "$status" -eq 0 ]
	[[ $output == *"Cleaning system trash"*"would remove 3 item(s)"* ]]
}

@test "usage shows the script name without its path" {
	run "$SCRIPT" -h
	[ "$status" -eq 0 ]
	[[ ${lines[0]} == "Usage: arch-cleanup.sh "* ]]
}

@test "checklist descriptions start with Removes or Cleans" {
	source "$SCRIPT"
	PACMAN_LEVEL=low CACHE_LEVEL=low TRASH_DIRS=(a)
	local item
	for item in orphans pacman uninstalled paru yay flatpak pacman_tmp coredumps cache trash; do
		unset DESC
		item_desc "$item"
		[[ ${DESC[0]} == "Removes "* || ${DESC[0]} == "Cleans "* ]]
	done
}

@test "level descriptions start with Removes and fit 75 columns" {
	source "$SCRIPT"
	local fn level desc line
	for fn in pacman_level_desc cache_level_desc; do
		for level in low medium high; do
			desc=$($fn "$level")
			[[ $desc == "Removes "* ]]
			line=" $level: $desc"
			[ ${#line} -le 75 ]
		done
	done
}
