#!/bin/bash

# Claude Code runs this again and again during a turn, in each open session, so the cost of
# one render matters more than how it reads (STA-3490). The first version started about 100
# processes for each render (one `jq` for each field) and used 0.5 s of CPU. This one starts
# one `jq` and one `git status`, plus two `git diff` only when tracked files changed.
#
# So: no `$(...)` around a helper. Each one is a fork. A helper puts its result in REPLY.
# It must run on the bash 3.2 of macOS.

# ============================================
# Input: one jq call for every field
# ============================================

# The unit separator cannot be in a path, and unlike a tab it keeps empty fields apart.
SEP=$'\x1f'

IFS="$SEP" read -r MODEL_NAME EFFORT THINKING FAST_MODE CWD SESSION_COST CTX_PCT CTX_TOKENS \
    HAS_5H PCT_5H RESETS_5H HAS_7D PCT_7D RESETS_7D NOW < <(jq -r '
    def window($w): .rate_limits[$w]? as $r
        | if ($r | type) == "object"
          then "1", ($r.used_percentage // 0), ($r.resets_at // "" | if type == "number" then round else . end)
          else "", 0, "" end;
    [
        .model.display_name,
        (.effort.level? // ""),
        (.thinking.enabled? // false),
        (.fast_mode // false),
        .workspace.current_dir,
        .cost.total_cost_usd,
        (.context_window.used_percentage? // 0),
        (.context_window.current_usage? // {}
            | (.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0)),
        window("five_hour"),
        window("seven_day"),
        (now | floor)
    ] | map(if . == null then "null" else tostring end) | join("\u001f")')

# ============================================
# Helpers (each one sets REPLY)
# ============================================

# "Opus 4.5" -> "O4.5"
short_model() {
    local letters="${1//[^a-zA-Z]/}"
    REPLY="$1"
    if [ -n "$letters" ] && [[ "$1" =~ [0-9]+(\.[0-9]+)? ]]; then
        local version="${BASH_REMATCH[0]}"
        case "${letters:0:1}" in
            c) REPLY="C$version" ;; f) REPLY="F$version" ;; h) REPLY="H$version" ;;
            o) REPLY="O$version" ;; s) REPLY="S$version" ;; *) REPLY="${letters:0:1}$version" ;;
        esac
    fi
}

# progress_bar <current_pct> <projected_pct> <width>: █ = now, ▒ = projected, ░ = empty
progress_bar() {
    local current=$1 projected=$2 width=$3 i
    [ "$current" -lt 0 ] 2>/dev/null && current=0
    [ "$current" -gt 100 ] 2>/dev/null && current=100
    [ "$projected" -lt "$current" ] 2>/dev/null && projected=$current
    [ "$projected" -gt 100 ] 2>/dev/null && projected=100
    local filled=$((current * width / 100)) reached=$((projected * width / 100))
    REPLY=""
    for ((i = 0; i < width; i++)); do
        if [ "$i" -lt "$filled" ]; then REPLY+="█"; elif [ "$i" -lt "$reached" ]; then REPLY+="▒"; else REPLY+="░"; fi
    done
}

# Seconds -> "3d5h", "2h30m" or "12m"
format_time_remaining() {
    local days=$(($1 / 86400)) hours=$((($1 % 86400) / 3600)) mins=$((($1 % 3600) / 60))
    if [ "$1" -lt 0 ]; then REPLY="0m"
    elif [ "$days" -gt 0 ]; then REPLY="${days}d${hours}h"
    elif [ "$hours" -gt 0 ]; then REPLY="${hours}h${mins}m"
    else REPLY="${mins}m"; fi
}

# usage_part <used_pct> <resets_at> <window seconds>: the bar, its pace color, and the time left.
# Red at the limit, yellow when the pace reaches the limit before the reset, green if not.
usage_part() {
    local used="${1%.*}" resets_at="$2" window=$3 left="" projected color="2;32"
    projected=$used
    if [[ "$resets_at" =~ ^[0-9]+$ ]]; then
        local seconds=$((resets_at - NOW))
        format_time_remaining "$seconds"
        left=$REPLY
        local elapsed=$((window - seconds))
        if [ "$seconds" -gt 0 ] && [ "$elapsed" -gt 0 ]; then
            projected=$((used * window / elapsed))
            [ "$projected" -gt 100 ] && projected=100
        fi
    fi
    if [ "$used" -ge 100 ]; then color="2;31"; elif [ "$projected" -ge 100 ]; then color="2;33"; fi
    progress_bar "$used" "$projected" 8
    printf -v REPLY '\033[%sm%s\033[0m%s' "$color" "$REPLY" "$left"
}

# Sets GIT_SEGMENT and LINES_SEGMENT, both empty outside a repo.
read_git() {
    GIT_SEGMENT="" LINES_SEGMENT=""
    local line branch="" oid="" ahead=0 behind=0 dirty="" tracked=""
    # --no-optional-locks: without it, this `git status` can hold index.lock while the
    # session itself runs a git command.
    while IFS= read -r line; do
        case "$line" in
            "# branch.oid "*) oid="${line#\# branch.oid }" ;;
            "# branch.head "*) branch="${line#\# branch.head }" ;;
            "# branch.ab "*) line="${line#\# branch.ab +}"; ahead="${line%% *}"; behind="${line##*-}" ;;
            "#"*) ;;
            "? "*) dirty=1 ;;
            *) dirty=1 tracked=1 ;;
        esac
    done < <(git --no-optional-locks -C "$CWD" -c core.useBuiltinFSMonitor=false status --porcelain=v2 --branch 2>/dev/null)
    [ -n "$branch" ] || return
    [ "$branch" = "(detached)" ] && branch=$(git -C "$CWD" rev-parse --short "$oid" 2>/dev/null)

    local color="2;32" remote="" added=0 removed=0 a r _
    [ -n "$dirty" ] && color="2;33"
    [ "$ahead" -gt 0 ] && remote+="↑$ahead"
    [ "$behind" -gt 0 ] && remote+="↓$behind"
    printf -v GIT_SEGMENT ' 🌿 \033[%sm%s%s\033[0m' "$color" "$branch" "$remote"

    # A binary file has "-" for its counts.
    if [ -n "$tracked" ]; then
        while read -r a r _; do
            [ "$a" = "-" ] || { added=$((added + a)); removed=$((removed + r)); }
        done < <(git --no-optional-locks -C "$CWD" diff --numstat 2>/dev/null; git --no-optional-locks -C "$CWD" diff --cached --numstat 2>/dev/null)
    fi
    printf -v LINES_SEGMENT ' ✏️ \033[2;32m+%d\033[0m/\033[2;31m-%d\033[0m' "$added" "$removed"
}

# ============================================
# Build the status line
# ============================================

# Effort suffix, glued to the model name (e.g. "O5·xh"). The colors escalate, so a glance at
# the model says how expensive the session is. Claude Code omits the `effort` key for models
# with no effort control; show nothing for that and for a level this script does not know.
case "$EFFORT" in
    low) EFFORT="lo" EFFORT_COLOR="2;32" ;;
    medium) EFFORT="md" EFFORT_COLOR="2;32" ;;
    high) EFFORT="hi" EFFORT_COLOR="2;33" ;;
    xhigh) EFFORT="xh" EFFORT_COLOR="2;31" ;;
    max) EFFORT="max" EFFORT_COLOR="2;31" ;;
    *) EFFORT="" ;;
esac
short_model "$MODEL_NAME"
printf -v MODEL_SEGMENT '🧠 \033[2;36m%s\033[0m' "$REPLY"
[ -n "$EFFORT" ] && printf -v MODEL_SEGMENT '%s\033[%sm·%s\033[0m' "$MODEL_SEGMENT" "$EFFORT_COLOR" "$EFFORT"
# Thinking and fast mode are live toggles, so only the payload is right: the settings file
# goes stale when a session changes one.
[ "$THINKING" = "true" ] && MODEL_SEGMENT+=" 💭"
[ "$FAST_MODE" = "true" ] && MODEL_SEGMENT+=" 🚀"

DIR_EMOJI="📁"
DISPLAY_DIR="$CWD"
[[ "$CWD" == "$HOME"* ]] && DISPLAY_DIR="~${CWD:${#HOME}}"
if [[ "$DISPLAY_DIR" == "~/.worktrees/"* ]]; then
    DIR_EMOJI="🌲"
    DISPLAY_DIR="${DISPLAY_DIR:13}"
fi
[ ${#DISPLAY_DIR} -gt 30 ] && DISPLAY_DIR="...${DISPLAY_DIR: -27}"
printf -v DIR_SEGMENT ' %s \033[2;34m%s\033[0m' "$DIR_EMOJI" "$DISPLAY_DIR"

read_git

# A window gets a bar only when Claude Code sends it. Plans without a 5h session limit
# (Ultra) omit `five_hour`, and API-key users omit `rate_limits`; an empty bar for a limit
# that does not exist reads as "0% used".
USAGE_SEGMENT=""
if [ -n "$HAS_5H" ]; then usage_part "$PCT_5H" "$RESETS_5H" 18000; USAGE_SEGMENT+=" $REPLY"; fi
if [ -n "$HAS_7D" ]; then usage_part "$PCT_7D" "$RESETS_7D" 604800; USAGE_SEGMENT+=" $REPLY"; fi
[ -n "$USAGE_SEGMENT" ] && USAGE_SEGMENT=" ⚡️$USAGE_SEGMENT"

COST_SEGMENT=""
if [ "$SESSION_COST" != "null" ] && [ "$SESSION_COST" != "0" ]; then
    printf -v COST_SEGMENT ' 💰 \033[2;32m$%.2f\033[0m' "$SESSION_COST"
fi

CTX_PCT="${CTX_PCT%.*}"
CTX_COLOR="2;32"
if [ "$CTX_PCT" -gt 85 ] 2>/dev/null; then CTX_COLOR="2;31"; elif [ "$CTX_PCT" -gt 70 ] 2>/dev/null; then CTX_COLOR="2;33"; fi
progress_bar "$CTX_PCT" "$CTX_PCT" 8
printf -v CTX_SEGMENT '📈 \033[%sm%s\033[0m%dk' "$CTX_COLOR" "$REPLY" "$((CTX_TOKENS / 1000))"

# Line 1: context window, rate limits, session cost
# Line 2: model, directory, git branch, uncommitted changes
printf '%s%s%s\n%s%s%s%s' "$CTX_SEGMENT" "$USAGE_SEGMENT" "$COST_SEGMENT" \
    "$MODEL_SEGMENT" "$DIR_SEGMENT" "$GIT_SEGMENT" "$LINES_SEGMENT"
