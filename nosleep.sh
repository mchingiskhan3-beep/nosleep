#!/bin/bash
# Keeps the Mac awake with the lid closed while Claude Code is actually
# working, and lets it sleep again the moment Claude stops.
#
#   nosleep.sh busy      -> Claude started or continued working
#   nosleep.sh idle      -> Claude stopped and is waiting for the user
#   nosleep.sh pretool   -> PreToolUse: busy, unless the tool is a question
#   nosleep.sh watch     -> LaunchAgent watchdog, owns no session of its own
#
# A marker in sessions/ means "this session is busy". Sleep is disabled while
# any marker exists, so one session going idle never cuts the power out from
# under another that is still working.
#
# Markers are named by the pid of the claude process that owns the session:
# this install runs one claude process per session (verified via the process
# tree), which keeps the name stable across /clear and resume.
#
# Requires a passwordless sudo rule for pmset - see README.md next to this file.

set -u

action="${1:-}"
root="$HOME/.claude/nosleep"
dir="$root/sessions"
log="$root/error.log"
mkdir -p "$dir"

# The claude process owning this session: the nearest ancestor whose executable
# is claude. Two traps here, both found the hard way:
#
#   ps -o comm= (executable only), never -o command= (the whole command line).
#   A hook runs as `/bin/sh -c "$HOME/.claude/nosleep/nosleep.sh" busy`, and
#   that line contains "claude" via the ~/.claude path, so matching the full
#   line picks the throwaway shell and mints a new marker on every tool call.
#
#   Lowercase "claude" on purpose. The session executable ends in /MacOS/claude,
#   while the GUI (/Applications/Claude.app/Contents/MacOS/Claude) and the
#   per-session disclaimer helper do not match, which is exactly what we want.
owner_pid() {
  local pid=$PPID cmd i
  for i in 1 2 3 4 5 6; do
    [ "${pid:-0}" -gt 1 ] 2>/dev/null || break
    cmd=$(ps -o comm= -p "$pid" 2>/dev/null)
    case "$cmd" in
      *claude*) printf '%s' "$pid"; return ;;
    esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  done
  printf '%s' "$PPID"
}

alive() {
  case "$(ps -o comm= -p "$1" 2>/dev/null)" in
    *claude*) return 0 ;;
    *) return 1 ;;
  esac
}

# PreToolUse fires for every tool, AskUserQuestion included, so the busy/idle
# call cannot be decided by the event alone: asking the user IS a stop. Two
# hook groups on one event would race, so the tool name decides here instead.
if [ "$action" = pretool ]; then
  case "$(jq -r '.tool_name // empty' 2>/dev/null)" in
    AskUserQuestion) action=idle ;;
    *)               action=busy ;;
  esac
fi

# Cheap first, expensive second: no default route means offline outright, and
# only then is a packet worth sending. Anthropic's endpoint is deliberately not
# the target - reaching the open internet at all is the question here.
online() {
  route -n get default >/dev/null 2>&1 || return 1
  ping -c 1 -t 2 1.1.1.1 >/dev/null 2>&1
}

# The watchdog LaunchAgent has been observed to vanish from the gui domain on
# its own, with no reboot and without landing in the disabled list. A watchdog
# that quietly stops existing is worse than none, so re-register it whenever it
# is missing. Rate limited to once every 30 minutes: launchctl is not free and
# "idle" runs after every single answer.
ensure_watchdog() {
  local label="com.claude.nosleep-watch"
  local plist="$HOME/Library/LaunchAgents/$label.plist"
  local stamp="$root/.watchdog-checked"
  [ -f "$plist" ] || return 0
  if [ -f "$stamp" ] && [ -z "$(find "$stamp" -mmin +30 2>/dev/null)" ]; then
    return 0
  fi
  : > "$stamp"
  launchctl list "$label" >/dev/null 2>&1 && return 0
  launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>>"$log" \
    && printf '%s watchdog was missing, re-registered\n' "$(date)" >>"$log"
}

lid_closed() {
  ioreg -r -k AppleClamshellState -d 4 2>/dev/null | grep -q '"AppleClamshellState" = Yes'
}

# True only when the built-in panel is the one and only display. Deliberately
# fail-closed: anything unexpected in the output means "do not force sleep",
# because a clamshell setup driving an external monitor must not be cut off.
only_internal_display() {
  local lines total internal
  lines=$(system_profiler SPDisplaysDataType 2>/dev/null | grep "Connection Type:") || return 1
  [ -n "$lines" ] || return 1
  total=$(printf '%s\n' "$lines" | grep -c .)
  internal=$(printf '%s\n' "$lines" | grep -c "Internal")
  [ "$total" = 1 ] && [ "$internal" = 1 ]
}

case "$action" in
  busy|idle|watch) ;;
  *) printf '%s unknown action: %s\n' "$(date)" "$action" >>"$log"; exit 0 ;;
esac

# The watchdog runs from launchd and owns no session, so it has no marker of
# its own to place or clear.
me=""
marker=""
if [ "$action" != watch ]; then
  me=$(owner_pid)
  marker="$dir/p-$me"
fi
have=$(pmset -g 2>/dev/null | awk '/SleepDisabled/{print $2}')

case "$action" in
  busy)
    # Fast path: "busy" fires on every tool call, so bail out early once the
    # state is already what it should be. No cleanup, no extra spawns.
    [ -f "$marker" ] && [ "$have" = 1 ] && exit 0
    tmp="$dir/.tmp.$$"
    printf '%s\n' "$me" > "$tmp" && mv -f "$tmp" "$marker"
    want=1
    ;;
  idle|watch)
    # "idle" drops this session's own marker; "watch" owns none and must leave
    # every live marker alone.
    [ "$action" = idle ] && rm -f "$marker"
    # Cleanup lives here. Going idle is the moment a marker left behind by a
    # crashed session would otherwise keep the machine awake for good.
    for f in "$dir"/*; do
      [ -f "$f" ] || continue
      owner=$(cat "$f" 2>/dev/null)
      case "$owner" in
        ''|*[!0-9]*) rm -f "$f"; continue ;;
      esac
      alive "$owner" || rm -f "$f"
    done
    want=0
    for f in "$dir"/*; do
      [ -f "$f" ] && { want=1; break; }
    done
    # A session can be alive and still unable to finish: with the network gone
    # Claude only retries, so a lid-down Mac would sit awake waiting for a turn
    # that cannot complete. Only the watchdog applies this, and only lid-down,
    # so working offline at the desk is never interrupted.
    if [ "$action" = watch ] && [ "$want" = 1 ] && lid_closed && ! online; then
      want=0
      printf '%s watchdog: no network, releasing sleep\n' "$(date)" >>"$log"
    fi
    ;;
esac

# Cheap, rate limited, and placed before the early exit so a missing watchdog
# is noticed even when the sleep state needs no change at all.
[ "$action" = idle ] && ensure_watchdog

[ "$have" = "$want" ] && exit 0
sudo -n /usr/bin/pmset -a disablesleep "$want" 2>>"$log" || true

# macOS decides "the lid is shut, go to sleep" at the instant the lid closes.
# Clearing disablesleep afterwards does not re-run that decision, so a Mac
# whose lid was closed while Claude was working just sits there awake with the
# panel still lit until the lid is opened and shut by hand. Nudge it - but only
# with the lid genuinely down and the built-in panel the only display.
if [ "$want" = 0 ] && lid_closed && only_internal_display; then
  pmset sleepnow >/dev/null 2>>"$log" \
    || sudo -n /usr/bin/pmset sleepnow >/dev/null 2>>"$log" \
    || true
fi
