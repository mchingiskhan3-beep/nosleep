# nosleep

Keeps your Mac awake with the lid closed while Claude Code is actually working, and lets it sleep again the moment Claude stops. Start a long task, close the lid, and never type `pmset` by hand.

macOS only. Needs `jq` (`brew install jq`). Russian documentation: [README.ru.md](README.ru.md).

## Install

```bash
git clone https://github.com/mchingiskhan3-beep/nosleep.git
cd nosleep
./install.sh
```

The installer asks for your password once, to write a narrow sudoers rule that allows exactly two commands: `pmset -a disablesleep 0` and `pmset -a disablesleep 1`. Hooks run without a terminal and cannot type a password, which is why the rule is needed. Restart Claude Code afterwards. The installer's messages are in Russian.

Undo everything:

```bash
./install.sh remove
```

## How it works

| Claude Code event | Action | Meaning |
|---|---|---|
| `UserPromptSubmit` | `busy` | a prompt was sent, work started |
| `PreToolUse` | `pretool` | a tool call: busy, unless the tool is a question |
| `PostToolUse` | `busy` | a tool finished |
| `Stop` | `idle` | the answer is done, waiting for the human |
| `Notification` | `idle` | any notification |
| `PermissionRequest` | `idle` | waiting for approval |
| `SessionStart`, `SessionEnd` | `idle` | the base state |

Any wait for the human counts as a stop. Sleep is switched with `pmset -a disablesleep`.

## Three things learned the hard way

**macOS does not revisit the sleep decision.** It is made at the moment the lid closes. Lift the ban later and the Mac stays awake with the screen lit until you open and close the lid again. So when sleep comes back, the script nudges it with `pmset sleepnow`, but only if the lid is really closed (`AppleClamshellState` in `ioreg`) and the built-in panel is the only display (`system_profiler`). The second condition matters: a closed-lid setup driving an external monitor must never be put to sleep.

**Find the session owner only with `ps -o comm=`.** A hook runs as `/bin/sh -c "$HOME/.claude/nosleep/nosleep.sh" busy`, and that line contains "claude" from the `~/.claude` path. Matching the full command line picks the throwaway shell and creates a new marker on every tool call.

**`PreToolUse` also fires for `AskUserQuestion`,** which is really a stop. Two hook groups on one event would race, so the `pretool` action reads `tool_name` and decides itself.

## Parallel sessions

A marker in `sessions/` means "this session is busy", named by the pid of its `claude` process. Sleep stays disabled while any marker exists, so one session going idle never puts the Mac to sleep under another that is still working.

## Watchdog

A LaunchAgent runs every 5 minutes and covers the two cases where no hook will ever fire: Claude crashed (the marker's process is dead), or the network is gone (the process is alive but can only retry). The network rule applies only with the lid closed, so working offline at your desk is never interrupted.

The agent has been seen vanishing from the `gui` domain without a reboot, so the `idle` action checks that it is there and re-registers it, at most once every 30 minutes. `watchdog was missing, re-registered` in `error.log` is self-repair, not an error.

## Cost

Measured on an M-series MacBook Pro: about 35 seconds of CPU time per day of active work, a few hundredths of a percent of one core. The only noticeable cost is about 46 ms per tool call, because the hooks are synchronous to guarantee ordering.

## Worth knowing

- With the lid closed and sleep disabled, the Mac keeps heating up while the keyboard vent is blocked. Don't put it in a bag under load for no reason.
- The screen stays lit with the lid closed. This could be turned off with `pmset displaysleepnow`; it is deliberately not done here.
- A permission prompt also counts as a stop. After you approve, the state stays "idle" until the tool finishes, because `PreToolUse` comes before `PermissionRequest` and there is no "permission granted" event. Close the lid right after approving a long command and the Mac may sleep in the middle of it.

## Privacy

nosleep sends nothing about you anywhere. From the hook payload it reads only `tool_name`. Its one network action is the watchdog's connectivity check, a single ping to `1.1.1.1`, made only when the lid is closed and a session is busy.

## Diagnostics

```bash
pmset -g | grep SleepDisabled        # 1 = sleep disabled
ls ~/.claude/nosleep/sessions/       # busy sessions, at most one per session
cat ~/.claude/nosleep/error.log      # sudo refusals and the like
launchctl list | grep nosleep        # the watchdog is loaded
```

Stuck with no sessions left and sleep still disabled? `sudo pmset -a disablesleep 0`.

Built with Claude Code. MIT license.
