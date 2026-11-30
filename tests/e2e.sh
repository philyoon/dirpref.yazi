#!/usr/bin/env bash
# End-to-end test: run a real Yazi in a detached tmux session, press keys with
# `tmux send-keys` (the plugin listens for key-sort / key-hidden, which only real keys
# fire), and check the JSON store and the screen. Needs yazi + ya, tmux, jq.
#
#   tests/e2e.sh
#   E2E_DELAY=1 tests/e2e.sh    slower machines: seconds to wait after each key (default 0.4)
#
# Everything lives in a fresh temp folder: Yazi config (only this plugin, default keymap),
# XDG_STATE_HOME for the store, and two test folders A and B.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dirpref-e2e.XXXXXX")
WORK=$(cd "$WORK" && pwd -P) # macOS: /var -> /private/var, so paths match Yazi's
SOCK="dirpref-e2e-$$"
ID=$(((RANDOM << 15 | RANDOM) + 100000))
STORE="$WORK/state/yazi/dirpref.json"
A="$WORK/A"
B="$WORK/B"
DELAY=${E2E_DELAY:-0.4}

passed=0
failed=0

cleanup() {
	tmux -L "$SOCK" kill-server >/dev/null 2>&1
	if [ "$failed" -eq 0 ] && [ -z "${E2E_KEEP:-}" ]; then
		rm -rf -- "$WORK"
	else
		echo "Work folder kept: $WORK"
	fi
}
trap cleanup EXIT

# --- setup --------------------------------------------------------------------------------

mkdir -p "$WORK"/{cfg/plugins,state,tmp} "$A" "$B"
ln -s "$ROOT" "$WORK/cfg/plugins/dirpref.yazi"
echo 'require("dirpref"):setup()' >"$WORK/cfg/init.lua"

# In A, alphabetical order is a_old, z_new; newest first is z_new, a_old.
printf 'x%.0s' {1..5000} >"$A/a_old" # 4.9K, so the size linemode is easy to spot
touch -t 202001010000 "$A/a_old"
echo hi >"$A/z_new"
touch "$A/.hid" "$B/b1" "$B/.bhid"

start() {
	tmux -L "$SOCK" new-session -d -x 120 -y 15 \
		"cd '$1' && YAZI_CONFIG_HOME='$WORK/cfg' XDG_STATE_HOME='$WORK/state' TMPDIR='$WORK/tmp/' yazi --client-id $ID"
	wait_for "Yazi to start" pane_has "$(basename "$1")"
	sleep "$DELAY" # let the plugin's load job finish
}

stop() {
	tmux -L "$SOCK" kill-server >/dev/null 2>&1
	sleep 0.3
}

keys() {
	tmux -L "$SOCK" send-keys "$@"
	sleep "$DELAY"
}

emit() {
	TMPDIR="$WORK/tmp/" ya emit-to "$ID" "$@"
	sleep "$DELAY"
}

# The current-folder column: the text between the first and second │ of each line.
column() { tmux -L "$SOCK" capture-pane -p | sed -n '2,$p' | awk -F'│' '{ print $2 }'; }
# Names only: Yazi puts an icon glyph (not whitespace) before each one.
first_file() { column | grep -oE '[A-Za-z0-9_.]+' | head -1; }
pane_has() { tmux -L "$SOCK" capture-pane -p | grep -qF -- "$1"; }
column_has() { column | grep -qF -- "$1"; }
quit_done() { ! tmux -L "$SOCK" has-session 2>/dev/null; }
header_has() { tmux -L "$SOCK" capture-pane -p | sed -n 1p | grep -qF -- "$1"; }

# jq expression against the store; prints "(no file)" when it's missing.
store() { [ -f "$STORE" ] && jq -c "$1" "$STORE" || echo "(no file)"; }

wait_for() {
	local what=$1
	shift
	for _ in $(seq 50); do
		"$@" && return 0
		sleep 0.1
	done
	echo "  (timed out waiting for $what)"
	return 1
}

check() {
	local name=$1
	shift
	if "$@"; then
		passed=$((passed + 1))
		echo "ok   $name"
	else
		failed=$((failed + 1))
		echo "FAIL $name"
		echo "     store: $(store .)"
		column | sed -n '1,6p' | sed 's/^/     | /'
	fi
}

eq() { [ "$1" = "$2" ] || { echo "     expected [$2], got [$1]"; return 1; }; }
not() { ! "$@"; }

# --- tests --------------------------------------------------------------------------------

start "$A"
check "starts with the defaults (alphabetical, hidden off)" \
	eval 'eq "$(first_file)" a_old && not column_has .hid && eq "$(store .)" "(no file)"'
check "no [pref] marker without an entry" not header_has "[pref]"

keys , M # sort mtime --reverse, linemode mtime (default keymap)
check "sort change is saved right away" \
	eq "$(store ".[\"$A\"] | [.sort_by, .sort_reverse]")" '["mtime",true]'
check "the header shows [pref] once the folder has an entry" wait_for "the marker" header_has "[pref]"

keys .
check "hidden change is saved right away" eq "$(store ".[\"$A\"].show_hidden")" true

keys m s
check "linemode change waits until leaving the folder" eq "$(store ".[\"$A\"].linemode")" '"mtime"'

emit cd "$B"
check "leaving the folder saves its linemode" eq "$(store ".[\"$A\"].linemode")" '"size"'
check "a folder with no entry gets the defaults" \
	eval 'not column_has .bhid && not column_has 0B && eq "$(store "has(\"$B\")")" false && not header_has "[pref]"'

echo new >"$A/m_mid"
emit cd "$A"
check "entering the folder applies its prefs" \
	eval 'eq "$(first_file)" m_mid && column_has .hid && column_has 4.9K && header_has "[pref]"'

stop
start "$A"
check "prefs survive a restart" \
	eval 'eq "$(first_file)" m_mid && column_has .hid && column_has 4.9K'

echo n >"$A/n_newest"
wait_for "the new file" column_has n_newest
check "a file change in the folder keeps its prefs" eval 'eq "$(first_file)" n_newest && column_has .hid'

keys , a # sort alphabetical (keeps the linemode)
keys .
keys m n # linemode none
emit cd "$B"
check "setting a folder back to the defaults removes its entry" eq "$(store .)" '{}'

emit cd "$A"
keys , M
keys .
keys m s # not saved yet: clear must reset it too
emit plugin dirpref clear
check "clear removes the entry and puts the defaults back" \
	eval 'eq "$(store .)" "{}" && eq "$(first_file)" a_old && not column_has .hid && not column_has 4.9K && not header_has "[pref]"'

keys m s
keys q
wait_for "Yazi to quit" quit_done
check "quitting saves a linemode change" eq "$(store ".[\"$A\"].linemode")" '"size"'

start "$A"
keys m n
keys C-c # close: quits on the last tab
wait_for "Yazi to quit" quit_done
check "closing the last tab saves a linemode change" eq "$(store .)" '{}'

# Another Yazi window saved C while this one was running: its entry must survive.
stop
echo '{"/elsewhere/C":{"sort_by":"size"}}' >"$STORE"
start "$A"
keys , M
check "a save keeps entries written by another window" \
	eq "$(store "[.\"/elsewhere/C\".sort_by, .[\"$A\"].sort_by]")" '["size","mtime"]'

stop
echo 'not json' >"$STORE"
start "$A"
keys , M
check "an unparsable store is left alone" eq "$(cat "$STORE")" 'not json'
check "an unparsable store is reported" pane_has "Can't parse"

stop
echo '{}' >"$STORE"
chmod 555 "$WORK/state/yazi"
start "$A"
keys , M
check "a failed save is reported" wait_for "the error" pane_has "Can't save"
chmod 755 "$WORK/state/yazi"

# A store that can't be read must not turn `q` into a dead key (an error in a hook
# cancels the action).
stop
rm -f "$STORE"
mkdir "$STORE"
start "$A"
keys m s
keys q
check "quitting still works when saving fails" wait_for "Yazi to quit" quit_done
rmdir "$STORE"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
