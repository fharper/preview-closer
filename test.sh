#!/bin/bash
# Regression suite for Preview Closer.
#
# Drives the real installed app against the real Preview. It opens and closes
# Preview repeatedly, so don't run it while you have unsaved work in Preview.
# It never sleeps the display or the machine.

cd "$(dirname "$0")" || exit 1

TMP="$(mktemp -d)"
PDF="$TMP/one.pdf"
PDF2="$TMP/two.pdf"
trap 'rm -rf "$TMP"' EXIT

printf 'Preview Closer test page.\n' > "$TMP/page.txt"
cupsfilter "$TMP/page.txt" > "$PDF" 2>/dev/null
cp "$PDF" "$PDF2"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf '%-56s PASS %s\n' "$1" "${2:-}"; }
bad() { FAIL=$((FAIL+1)); printf '%-56s FAIL %s\n' "$1" "${2:-}"; }

openpdf() { osascript -e "tell application \"Preview\" to open POSIX file \"$1\"" >/dev/null 2>&1; }
docs()    { osascript -e 'tell application "Preview" to count documents' 2>/dev/null; }
closeall() { osascript -e 'tell application "Preview" to close every document' >/dev/null 2>&1; }
killpv()  { osascript -e 'tell application "Preview" to quit' >/dev/null 2>&1; sleep 2; }

# Waits up to $1 seconds for Preview to disappear. Echoes the seconds, or -1.
wait_quit() {
  for i in $(seq 1 "$1"); do
    sleep 1
    pgrep -x Preview >/dev/null || { echo "$i"; return; }
  done
  echo "-1"
}

pgrep -x PreviewCloser >/dev/null || { echo "Preview Closer isn't running."; exit 1; }
killpv

echo "1. last document closed, Preview frontmost"
openpdf "$PDF"; sleep 3
closeall
T=$(wait_quit 12)
if [ "$T" != "-1" ]; then ok "quits after the last document" "(${T}s)"; else bad "quits after the last document" "(timeout)"; fi

echo "2. two documents, one closed"
openpdf "$PDF"; openpdf "$PDF2"; sleep 3
[ "$(docs)" = "2" ] || bad "setup: two documents open" "(got $(docs))"
osascript -e 'tell application "Preview" to close document 1' >/dev/null 2>&1
sleep 8
if pgrep -x Preview >/dev/null; then ok "survives with one document left"; else bad "survives with one document left"; fi
killpv

echo "3. launched with no document"
open -a Preview; sleep 10
if pgrep -x Preview >/dev/null; then ok "a bare launch is left alone"; else bad "a bare launch is left alone"; fi

echo "4. first document of a bare launch, then closed"
openpdf "$PDF"; sleep 3
closeall
T=$(wait_quit 12)
if [ "$T" != "-1" ]; then ok "quits once that document is closed" "(${T}s)"; else bad "quits once that document is closed"; fi

echo "5. Preview in the background"
openpdf "$PDF"; sleep 2
osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1; sleep 2
closeall
T=$(wait_quit 20)
if [ "$T" != "-1" ]; then ok "quits while backgrounded" "(${T}s)"; else bad "quits while backgrounded" "(timeout)"; fi

echo "6. Preview quit and relaunched immediately"
openpdf "$PDF"; sleep 3
osascript -e 'tell application "Preview" to quit' >/dev/null 2>&1
sleep 0.4
openpdf "$PDF"; sleep 4
if pgrep -x Preview >/dev/null && [ "$(docs)" = "1" ]; then
  closeall
  T=$(wait_quit 12)
  if [ "$T" != "-1" ]; then ok "keeps watching across a relaunch" "(${T}s)"; else bad "keeps watching across a relaunch"; fi
else
  bad "keeps watching across a relaunch" "(setup failed, docs=$(docs))"
fi

echo "7. Preview Closer restarted"
pkill -x PreviewCloser; sleep 2
# The app holds its first permission check back 20 s after launch, and
# counts nothing before it, so give it that long before opening a PDF.
open "/Applications/Preview Closer.app"; sleep 22
openpdf "$PDF"; sleep 3
closeall
T=$(wait_quit 12)
if [ "$T" != "-1" ]; then ok "still works, permission persisted" "(${T}s)"; else bad "still works, permission persisted"; fi

echo "8. Pause and Resume"
# Pause and Resume are clicked in the menubar icon's menu. With the icon turned
# off in System Settings > Menu Bar, macOS hides it from scripts too.
menu=$(osascript -e 'tell application "System Events" to count menu bars of process "PreviewCloser"' 2>/dev/null)
if [ "$menu" != "1" ]; then
  bad "Pause and Resume" "(menubar icon hidden, turn it on in System Settings > Menu Bar)"
  echo
  echo "$PASS passed, $FAIL failed"
  exit 1
fi
osascript >/dev/null 2>&1 <<'EOF'
tell application "System Events" to tell process "PreviewCloser"
  click menu bar item 1 of menu bar 1
  delay 0.8
  click menu item "Pause" of menu 1 of menu bar item 1 of menu bar 1
end tell
EOF
sleep 1
openpdf "$PDF"; sleep 3; closeall; sleep 8
if pgrep -x Preview >/dev/null; then ok "paused, Preview left alone"; else bad "paused, Preview left alone"; fi
osascript >/dev/null 2>&1 <<'EOF'
tell application "System Events" to tell process "PreviewCloser"
  click menu bar item 1 of menu bar 1
  delay 0.8
  click menu item "Resume" of menu 1 of menu bar item 1 of menu bar 1
end tell
EOF
sleep 1
openpdf "$PDF"; sleep 3; closeall
T=$(wait_quit 12)
if [ "$T" != "-1" ]; then ok "resumed, quits again" "(${T}s)"; else bad "resumed, quits again"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
