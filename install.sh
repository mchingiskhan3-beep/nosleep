#!/bin/bash
# nosleep installer. Wires Claude Code hooks that keep a Mac awake while Claude
# is working and let it sleep the moment Claude stops.
#
# Usage:  ./install.sh          install or update
#         ./install.sh remove   undo everything

set -uo pipefail

LABEL="com.claude.nosleep-watch"
ROOT="$HOME/.claude/nosleep"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SETTINGS="$HOME/.claude/settings.json"
SUDOERS="/etc/sudoers.d/claude-nosleep"
SRC="$(cd "$(dirname "$0")" && pwd)"
UID_NUM="$(id -u)"
USER_NAME="$(id -un)"

say()  { printf '  %s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }
die()  { printf '\nОшибка: %s\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "это только для macOS"

# ---------------------------------------------------------------- remove
if [ "${1:-}" = "remove" ]; then
  step "Снимаю"
  launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null && say "агент выгружен" || say "агент не был загружен"
  rm -f "$PLIST" && say "plist удалён"
  if [ -f "$SETTINGS" ]; then
    cp "$SETTINGS" "$SETTINGS.bak"
    jq 'if .hooks then .hooks |= with_entries(
          .value |= map(select((.hooks | map(.command // "") | join(" ") | contains("nosleep.sh")) | not))
        ) | .hooks |= with_entries(select(.value | length > 0)) else . end' \
       "$SETTINGS" > "$SETTINGS.new" && mv "$SETTINGS.new" "$SETTINGS" && say "хуки убраны (копия в settings.json.bak)"
  fi
  sudo rm -f "$SUDOERS" && say "правило sudoers удалено"
  sudo pmset -a disablesleep 0 && say "сон возвращён"
  rm -rf "$ROOT/sessions" "$ROOT/.watchdog-checked"
  say "готово. Сам каталог $ROOT оставлен, удали вручную если не нужен"
  exit 0
fi

# ---------------------------------------------------------------- checks
step "Проверяю окружение"
command -v jq >/dev/null 2>&1 || die "нужен jq. Поставь: brew install jq"
say "jq на месте"
[ -f "$SRC/nosleep.sh" ] || die "рядом с установщиком нет nosleep.sh"
say "исходники на месте"

# ---------------------------------------------------------------- files
step "Ставлю файлы"
mkdir -p "$ROOT/sessions" "$HOME/Library/LaunchAgents"
install -m 755 "$SRC/nosleep.sh" "$ROOT/nosleep.sh" || die "не смог скопировать скрипт"
[ -f "$SRC/README.md" ] && cp "$SRC/README.md" "$ROOT/README.md"
say "$ROOT/nosleep.sh"

# ---------------------------------------------------------------- sudoers
step "Правило sudo"
if sudo -n -l /usr/bin/pmset -a disablesleep 1 >/dev/null 2>&1; then
  say "уже разрешено без пароля"
else
  say "pmset требует root, а хуки пароль ввести не могут."
  say "Правило разрешает без пароля ровно две команды и ничего больше."
  RULE="$USER_NAME ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
  # Записывается внутри sh -c от root намеренно: вариант "printf | sudo tee"
  # ломается, если sudo решит спросить пароль и заберёт пайп себе.
  sudo sh -c "printf '%s\n' '$RULE' > '$SUDOERS' && chmod 440 '$SUDOERS' && visudo -cf '$SUDOERS'" \
    || die "не удалось записать правило sudoers"
  sudo -n -l /usr/bin/pmset -a disablesleep 1 >/dev/null 2>&1 \
    && say "работает без пароля" || die "правило записано, но sudo всё ещё просит пароль"
fi

# ---------------------------------------------------------------- agent
step "Сторож"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$ROOT/nosleep.sh</string>
        <string>watch</string>
    </array>
    <key>StartInterval</key>
    <integer>300</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>$ROOT/error.log</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$HOME</string>
        <key>PATH</key>
        <string>/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
</dict>
</plist>
PLISTEOF
plutil -lint "$PLIST" >/dev/null || die "plist получился неверным"
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null
launchctl bootstrap "gui/$UID_NUM" "$PLIST" || die "launchctl не принял агента"
launchctl list | grep -q "$LABEL" && say "загружен, проверка раз в 5 минут" || die "агент не виден в списке"

# ---------------------------------------------------------------- hooks
step "Хуки Claude Code"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
jq -e . "$SETTINGS" >/dev/null 2>&1 || die "$SETTINGS не разбирается как JSON, почини его сначала"
cp "$SETTINGS" "$SETTINGS.bak"
BUSY="\"\$HOME/.claude/nosleep/nosleep.sh\" busy 2>>\"\$HOME/.claude/nosleep/error.log\" || true"
IDLE="\"\$HOME/.claude/nosleep/nosleep.sh\" idle 2>>\"\$HOME/.claude/nosleep/error.log\" || true"
PRE="\"\$HOME/.claude/nosleep/nosleep.sh\" pretool 2>>\"\$HOME/.claude/nosleep/error.log\" || true"
jq --arg busy "$BUSY" --arg idle "$IDLE" --arg pre "$PRE" '
  def strip: map(select((.hooks | map(.command // "") | join(" ") | contains("nosleep.sh")) | not));
  def grp($cmd): {hooks: [{type:"command", command:$cmd, timeout:10}]};
  .hooks              //= {}
| .hooks.SessionStart      = ((.hooks.SessionStart      // []) | strip) + [grp($idle)]
| .hooks.SessionEnd        = ((.hooks.SessionEnd        // []) | strip) + [grp($idle)]
| .hooks.Stop              = ((.hooks.Stop              // []) | strip) + [grp($idle)]
| .hooks.Notification      = ((.hooks.Notification      // []) | strip) + [grp($idle)]
| .hooks.PermissionRequest = ((.hooks.PermissionRequest // []) | strip) + [grp($idle)]
| .hooks.UserPromptSubmit  = ((.hooks.UserPromptSubmit  // []) | strip) + [grp($busy)]
| .hooks.PreToolUse        = ((.hooks.PreToolUse        // []) | strip) + [grp($pre)]
| .hooks.PostToolUse       = ((.hooks.PostToolUse       // []) | strip) + [grp($busy)]
' "$SETTINGS" > "$SETTINGS.new" || die "не смог собрать новый settings.json"
jq -e . "$SETTINGS.new" >/dev/null || die "получился неверный JSON, ничего не менял"
mv "$SETTINGS.new" "$SETTINGS"
N=$(jq -r '[.hooks|to_entries[]|.value[]|.hooks[]|select(.command|contains("nosleep"))]|length' "$SETTINGS")
say "подключено к $N событиям (копия старого файла: settings.json.bak)"

# ---------------------------------------------------------------- done
step "Проверка"
"$ROOT/nosleep.sh" idle
say "SleepDisabled=$(pmset -g | awk '/SleepDisabled/{print $2}') (0 = сон разрешён, всё верно в покое)"
printf '\nГотово. Перезапусти Claude Code, чтобы хуки подхватились.\n'
printf 'Проверить в работе: pmset -g | grep SleepDisabled\n'
printf 'Снять всё: ./install.sh remove\n\n'
