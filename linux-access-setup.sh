#!/usr/bin/env bash
# =============================================================================
#  linux-access-setup.sh
#  Interactive management of groups & users (human / agent), sudo + auditing,
#  SSH hardening and a system baseline (password policy, lockout, /tmp,
#  banner, audit boot) - with a Clack-style terminal UI (pure bash, no deps).
#
#  Supported distros:
#    Debian / Ubuntu, RHEL / Rocky / Alma / CentOS / Fedora,
#    openSUSE / SLES, Arch Linux, Alpine Linux
#
#  One-liner:
#    sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh)"
#
#  Usage:   sudo bash linux-access-setup.sh                 (interactive)
#           sudo bash linux-access-setup.sh --review        (review only, read-only)
#           sudo bash linux-access-setup.sh --review /root/report.txt
#
#  Environment: ADMIN_GROUP / SSHONLY_GROUP / AGENT_GROUP  override group names
#               NO_COLOR=1  disable colors      ASCII=1  ASCII symbols only
# =============================================================================

set -uo pipefail
readonly VERSION="1.0.0"
REPO_URL=https://github.com/ipunkpras/linux-access-setup
RAW_URL=https://raw.githubusercontent.com/ipunkpras/linux-access-setup/main/linux-access-setup.sh
# How to call this script again (file on disk, or the one-liner when run via bash -c / a pipe)
if [ -f "$0" ] && [ "$(basename -- "$0")" != bash ]; then SELF_CMD="sudo bash $0"
else SELF_CMD="sudo bash -c \"\$(curl -fsSL $RAW_URL)\" --"; fi
umask 027

# ---------------------------------------------------------------- configuration
STATE_DIR=/var/lib/linux-access-setup
SETTINGS_FILE=$STATE_DIR/settings      # group names chosen in 'Set up groups & sudo'
GROUPS_FILE=$STATE_DIR/groups.conf     # every group managed by this script + its permissions
_setting() { awk -F= -v k="$1" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$SETTINGS_FILE" 2>/dev/null; }

# Role groups. Priority: environment variable > saved setting > default name.
ADMIN_GROUP="${ADMIN_GROUP:-$(_setting ADMIN_GROUP)}";       ADMIN_GROUP="${ADMIN_GROUP:-sysadmin}"     # human: SSH + sudo
SSHONLY_GROUP="${SSHONLY_GROUP:-$(_setting SSHONLY_GROUP)}"; SSHONLY_GROUP="${SSHONLY_GROUP:-sshusers}" # human: SSH only
AGENT_GROUP="${AGENT_GROUP:-$(_setting AGENT_GROUP)}";       AGENT_GROUP="${AGENT_GROUP:-agents}"       # non-human / agent

SUDOERS_AUDIT=/etc/sudoers.d/05-access-audit

SSHD_MAIN=/etc/ssh/sshd_config
SSHD_DIR=/etc/ssh/sshd_config.d
SSHD_DROPIN=$SSHD_DIR/10-hardening.conf
SSHD_BANNER=/etc/ssh/sshd-banner
MARK_BEGIN="# BEGIN linux-access-setup (managed by script, do not edit manually)"
MARK_END="# END linux-access-setup"

BACKUP_ROOT=/var/backups/linux-access-setup
LOG_FILE=/var/log/linux-access-setup.log
ROLLBACK_SECONDS=180

# =============================================================================
#  UI KIT - Clack-style prompts in pure bash
#  Prompts render on stderr and return their value on stdout, so they can be
#  used as:  answer=$(ask "Question")
# =============================================================================
UI_TTY=0
if [ -t 0 ] && [ -t 2 ]; then UI_TTY=1
elif [ -t 2 ] && [ -z "${UI_IN:-}" ] && { : </dev/tty; } 2>/dev/null; then UI_TTY=1; UI_IN=/dev/tty   # piped: curl ... | sudo bash
fi
UI_IN=${UI_IN:-/dev/stdin}; [ "$UI_TTY" = 1 ] && [ "$UI_IN" = /dev/stdin ] && UI_IN=/dev/tty
# All prompt input is read from one persistent descriptor (fd 9), so keystrokes
# are consumed in order whether input comes from a terminal, a pipe or a file.
# (The braces matter: a bare 'exec 9<x 2>/dev/null' would silence stderr for good.)
ui_open() { { exec 9<"$UI_IN"; } 2>/dev/null || exec 9<&0; }
ui_open
ESC=$(printf '\033')

if [ -z "${NO_COLOR:-}" ] && [ -t 1 ]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[34m'; C_M=$'\e[35m'; C_C=$'\e[36m'
  C_GR=$'\e[90m'; C_DIM=$'\e[2m'; C_BOLD=$'\e[1m'; C_STRIKE=$'\e[9m'; C_0=$'\e[0m'
  C_BADGE=$'\e[1;30;46m'
else
  C_R=; C_G=; C_Y=; C_B=; C_M=; C_C=; C_GR=; C_DIM=; C_BOLD=; C_STRIKE=; C_0=; C_BADGE=
fi

UNI=0
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) UNI=1 ;; esac
[ "${ASCII:-}" = 1 ] && UNI=0
if [ "$UNI" = 1 ]; then
  S_BAR='│' S_START='┌' S_END='└' S_ACTIVE='◆' S_SUBMIT='◇' S_CANCEL='■' S_WARN='▲' S_ERR='■' S_INFO='●'
  S_RADIO_ON='●' S_RADIO_OFF='○' S_CHK_ON='◼' S_CHK_OFF='◻' S_H='─' S_TR='╮' S_BR='╯' S_CL='├'
  S_TICK='✔' S_DOT='•'
  SPIN_FRAMES=('◒' '◐' '◓' '◑')
  HINT_SEL='↑/↓ move · enter select · esc back'
  HINT_MULTI='↑/↓ move · space toggle · a all · enter confirm'
  HINT_CONF='←/→ toggle · y/n · enter confirm'
else
  S_BAR='|' S_START='T' S_END='-' S_ACTIVE='*' S_SUBMIT='o' S_CANCEL='x' S_WARN='!' S_ERR='x' S_INFO='*'
  S_RADIO_ON='(*)' S_RADIO_OFF='( )' S_CHK_ON='[x]' S_CHK_OFF='[ ]' S_H='-' S_TR='+' S_BR='+' S_CL='+'
  S_TICK='+' S_DOT='-'
  SPIN_FRAMES=('-' '\' '|' '/')
  HINT_SEL='up/down move | enter select | esc back'
  HINT_MULTI='up/down move | space toggle | a all | enter confirm'
  HINT_CONF='left/right toggle | y/n | enter confirm'
fi
PB="${C_GR}${S_BAR}${C_0}"   # bar of finished blocks
PA="${C_C}${S_BAR}${C_0}"    # bar of the active prompt
SPIN_LOG=""

# --- low level helpers
repeat()    { local s; printf -v s '%*s' "$2" ''; printf '%s' "${s// /$1}"; }
vlen()      { local s; s=$(printf '%s' "$1" | sed "s/$ESC\[[0-9;]*m//g"); printf '%s' "${#s}"; }
indent()    { local l; while IFS= read -r l || [ -n "$l" ]; do printf '%s  %s\n' "$PB" "$l"; done; }
term_cols() { local c; c=$(stty size <&9 2>/dev/null | awk '{print $2}'); printf '%s' "${c:-100}"; }
cursor_show() { [ "$UI_TTY" = 1 ] && printf '\e[?25h' >&2; return 0; }
cursor_hide() { [ "$UI_TTY" = 1 ] && printf '\e[?25l' >&2; return 0; }

# --- frame
intro() { printf '\n%s%s%s  %s %s %s\n' "$C_GR" "$S_START" "$C_0" "$C_BADGE" "$1" "$C_0"; }
outro() { printf '%s\n%s%s%s  %s\n\n' "$PB" "$C_GR" "$S_END" "$C_0" "$1"; }
ui_cancel() {
  cursor_show; stty sane <&9 2>/dev/null
  printf '\n%s\n%s%s%s  %sOperation cancelled.%s\n\n' "$PB" "$C_GR" "$S_END" "$C_0" "$C_R" "$C_0" >&2
  exit 130
}
trap ui_cancel INT
trap cursor_show EXIT

# --- logs:  │  +  <symbol>  message (multi-line aware)
_log() {
  local col=$1 sym=$2 line first=1; shift 2
  printf '%s\n' "$PB"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ $first = 1 ]; then printf '%s%s%s  %s\n' "$col" "$sym" "$C_0" "$line"; first=0
    else printf '%s  %s\n' "$PB" "$line"; fi
  done <<<"$*"
}
info()    { _log "$C_B" "$S_INFO" "$@"; }
ok()      { _log "$C_G" "$S_ACTIVE" "$@"; }
step()    { _log "$C_G" "$S_SUBMIT" "$@"; }
warn()    { _log "$C_Y" "$S_WARN" "$@" >&2; }
err()     { _log "$C_R" "$S_ERR" "$@" >&2; }
die()     { err "$@"; printf '%s%s%s\n\n' "$C_GR" "$S_END" "$C_0" >&2; exit 1; }
section() { printf '%s\n%s%s%s  %s%s%s\n' "$PB" "$C_G" "$S_SUBMIT" "$C_0" "$C_BOLD" "$*" "$C_0"; }
title()   { section "$@"; }

# --- note box
#   ◇  Title ───────╮
#   │               │
#   │  content      │
#   │               │
#   ├───────────────╯
note() {
  local t=$1 body=$2 line w=0 l lt
  while IFS= read -r line || [ -n "$line" ]; do l=$(vlen "$line"); [ "$l" -gt "$w" ] && w=$l; done <<<"$body"
  lt=$(vlen "$t"); [ "$lt" -gt "$w" ] && w=$lt
  printf '%s\n' "$PB"
  printf '%s%s%s  %s%s%s %s%s%s%s\n' "$C_G" "$S_SUBMIT" "$C_0" "$C_BOLD" "$t" "$C_0" "$C_GR" "$(repeat "$S_H" $((w + 1 - lt)))" "$S_TR" "$C_0"
  printf '%s%s%s%s\n' "$PB" "$(repeat ' ' $((w + 4)))" "$C_GR$S_BAR" "$C_0"
  while IFS= read -r line || [ -n "$line" ]; do
    l=$(vlen "$line")
    printf '%s  %s%s  %s%s%s\n' "$PB" "$line" "$(repeat ' ' $((w - l)))" "$C_GR" "$S_BAR" "$C_0"
  done <<<"$body"
  printf '%s%s%s%s\n' "$PB" "$(repeat ' ' $((w + 4)))" "$C_GR$S_BAR" "$C_0"
  printf '%s%s%s%s%s\n' "$C_GR" "$S_CL" "$(repeat "$S_H" $((w + 4)))" "$S_BR" "$C_0"
}

# wrap_item "<symbol>" "text" width  -> wrapped lines, continuation indented
wrap_item() {
  local first=1 line
  while IFS= read -r line; do
    if [ $first = 1 ]; then printf '%s %s\n' "$1" "$line"; first=0; else printf '  %s\n' "$line"; fi
  done < <(printf '%s\n' "$2" | fold -s -w "$3")
}

# --- text input:  answer=$(ask "Question" [initial value])
ask() {
  local q=$1 def=${2-} a="" p
  if [ "$UI_TTY" = 1 ]; then
    printf '%s\n%s%s%s  %s\n\n%s%s%s\e[1A\r' "$PB" "$C_C" "$S_ACTIVE" "$C_0" "$q" "$C_C" "$S_END" "$C_0" >&2
    p=$'\001'"$C_C"$'\002'"$S_BAR"$'\001'"$C_0"$'\002'"  "
    IFS= read -e -r -i "$def" -p "$p" a <&9 >&2 || true
    a=${a:-$def}
    printf '\e[2A\r\e[J%s%s%s  %s\n%s  %s%s%s\n' "$C_G" "$S_SUBMIT" "$C_0" "$q" "$PB" "$C_DIM" "${a:-(empty)}" "$C_0" >&2
  else
    printf '%s\n%s  %s%s\n%s  ' "$PB" "$S_ACTIVE" "$q" "${def:+ [$def]}" "$S_BAR" >&2
    IFS= read -r a <&9 || true
    a=${a:-$def}
  fi
  printf '%s' "$a"
}

# --- single select:  n=$(choose "Title" default "label|hint" ...)  (returns 1 on esc)
_choose_draw() {
  local i
  printf '%s%s%s  %s\n' "$C_C" "$S_ACTIVE" "$C_0" "$t"
  for i in "${!L[@]}"; do
    if [ "$i" = "$cur" ]; then
      printf '%s  %s%s%s %s%s\n' "$PA" "$C_G" "$S_RADIO_ON" "$C_0" "${L[i]}" "${H[i]:+  $C_DIM${H[i]}$C_0}"
    else
      printf '%s  %s%s %s%s\n' "$PA" "$C_DIM" "$S_RADIO_OFF" "${L[i]}" "$C_0"
    fi
  done
  printf '%s%s%s  %s%s%s' "$C_C" "$S_END" "$C_0" "$C_DIM" "$HINT_SEL" "$C_0"
}
choose() {
  local t=$1 def=$2 o key rest; shift 2
  local -a L=() H=()
  for o in "$@"; do L+=("${o%%|*}"); if [[ $o == *'|'* ]]; then H+=("${o#*|}"); else H+=(""); fi; done
  local n=${#L[@]} cur=$((def - 1)) i
  if [ "$UI_TTY" != 1 ]; then
    printf '%s\n%s  %s\n' "$PB" "$S_ACTIVE" "$t" >&2
    for i in "${!L[@]}"; do printf '%s  %d) %s%s\n' "$S_BAR" $((i + 1)) "${L[i]}" "${H[i]:+  - ${H[i]}}" >&2; done
    while :; do
      printf '%s  Choose [%s]: ' "$S_BAR" "$def" >&2; key=""; IFS= read -r key <&9 || key=$def
      key=${key:-$def}
      if [[ $key =~ ^[0-9]+$ ]] && [ "$key" -ge 1 ] && [ "$key" -le "$n" ]; then printf '%s' "$key"; return 0; fi
      printf '%s  Invalid choice.\n' "$S_BAR" >&2
    done
  fi
  cursor_hide; printf '%s\n' "$PB" >&2; _choose_draw >&2
  while :; do
    key=""; IFS= read -rsn1 key <&9 || key=""
    case $key in
      $'\e') rest=""; IFS= read -rsn2 -t 0.05 rest <&9 || true
             case $rest in
               '[A'|'OA') cur=$(( (cur - 1 + n) % n )) ;;
               '[B'|'OB') cur=$(( (cur + 1) % n )) ;;
               '') printf '\r\e[%dA\e[J%s%s%s  %s\n%s  %s%s%s\n' $((n + 1)) "$C_R" "$S_CANCEL" "$C_0" "$t" \
                     "$PB" "$C_STRIKE$C_DIM" "${L[cur]}" "$C_0" >&2
                   cursor_show; return 1 ;;
             esac ;;
      k|K) cur=$(( (cur - 1 + n) % n )) ;;
      j|J) cur=$(( (cur + 1) % n )) ;;
      [1-9]) [ "$key" -le "$n" ] && cur=$((key - 1)) ;;
      '') break ;;
    esac
    printf '\r\e[%dA\e[J' $((n + 1)) >&2; _choose_draw >&2
  done
  printf '\r\e[%dA\e[J%s%s%s  %s\n%s  %s%s%s\n' $((n + 1)) "$C_G" "$S_SUBMIT" "$C_0" "$t" "$PB" "$C_DIM" "${L[cur]}" "$C_0" >&2
  cursor_show
  printf '%s' $((cur + 1))
}

# --- multi select:  sel=$(mchoose "Title" "1 3" "label|hint" ...)  -> "1 3"  (returns 1 on esc)
_mchoose_draw() {
  local i box lab
  printf '%s%s%s  %s\n' "$C_C" "$S_ACTIVE" "$C_0" "$t"
  for i in "${!L[@]}"; do
    if [ "${S[i]}" = 1 ]; then box="$C_G$S_CHK_ON$C_0"; else box="$S_CHK_OFF"; fi
    if [ "$i" = "$cur" ]; then
      [ "${S[i]}" = 1 ] || box="$C_C$S_CHK_OFF$C_0"
      printf '%s  %s %s%s\n' "$PA" "$box" "${L[i]}" "${H[i]:+  $C_DIM${H[i]}$C_0}"
    else
      if [ "${S[i]}" = 1 ]; then lab="${C_DIM}${L[i]}${C_0}"; else box="$C_DIM$S_CHK_OFF$C_0"; lab="${C_DIM}${L[i]}${C_0}"; fi
      printf '%s  %s %s\n' "$PA" "$box" "$lab"
    fi
  done
  printf '%s%s%s  %s%s%s' "$C_C" "$S_END" "$C_0" "$C_DIM" "$HINT_MULTI" "$C_0"
}
mchoose() {
  local t=$1 pdef=$2 pre=" $2 " o key rest i; shift 2
  local -a L=() H=() S=()
  for o in "$@"; do L+=("${o%%|*}"); if [[ $o == *'|'* ]]; then H+=("${o#*|}"); else H+=(""); fi; done
  for i in "${!L[@]}"; do if [[ $pre == *" $((i + 1)) "* ]]; then S+=(1); else S+=(0); fi; done
  local n=${#L[@]} cur=0 out="" names=""
  if [ "$UI_TTY" != 1 ]; then
    printf '%s\n%s  %s\n' "$PB" "$S_ACTIVE" "$t" >&2
    for i in "${!L[@]}"; do printf '%s  %d) %s%s\n' "$S_BAR" $((i + 1)) "${L[i]}" "${H[i]:+  - ${H[i]}}" >&2; done
    printf '%s  Numbers separated by spaces [%s]: ' "$S_BAR" "${pdef:-none}" >&2
    key=""; IFS= read -r key <&9 || true
    [ -z "$key" ] && key=$pdef
    for i in $key; do [[ $i =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le "$n" ] && out+="$i "; done
    printf '%s' "${out% }"; return 0
  fi
  cursor_hide; printf '%s\n' "$PB" >&2; _mchoose_draw >&2
  while :; do
    key=""; IFS= read -rsn1 key <&9 || key=""
    case $key in
      $'\e') rest=""; IFS= read -rsn2 -t 0.05 rest <&9 || true
             case $rest in
               '[A'|'OA') cur=$(( (cur - 1 + n) % n )) ;;
               '[B'|'OB') cur=$(( (cur + 1) % n )) ;;
               '') printf '\r\e[%dA\e[J%s%s%s  %s\n%s  %scancelled%s\n' $((n + 1)) "$C_R" "$S_CANCEL" "$C_0" "$t" \
                     "$PB" "$C_STRIKE$C_DIM" "$C_0" >&2
                   cursor_show; return 1 ;;
             esac ;;
      k|K) cur=$(( (cur - 1 + n) % n )) ;;
      j|J) cur=$(( (cur + 1) % n )) ;;
      ' ') S[cur]=$(( 1 - S[cur] )) ;;
      a|A) local all=1; for i in "${!S[@]}"; do [ "${S[i]}" = 1 ] || all=0; done
           for i in "${!S[@]}"; do S[i]=$(( 1 - all )); done ;;
      '') break ;;
    esac
    printf '\r\e[%dA\e[J' $((n + 1)) >&2; _mchoose_draw >&2
  done
  for i in "${!L[@]}"; do [ "${S[i]}" = 1 ] && { out+="$((i + 1)) "; names+="${L[i]}, "; }; done
  names=${names%, }
  printf '\r\e[%dA\e[J%s%s%s  %s\n%s  %s%s%s\n' $((n + 1)) "$C_G" "$S_SUBMIT" "$C_0" "$t" "$PB" "$C_DIM" "${names:-none}" "$C_0" >&2
  cursor_show
  printf '%s' "${out% }"
}

# --- confirm:  confirm "Question?" [Y|N]  -> exit status 0 = yes
_confirm_draw() {
  local yes no
  if [ "$v" = 1 ]; then yes="$C_G$S_RADIO_ON$C_0 Yes"; no="$C_DIM$S_RADIO_OFF No$C_0"
  else yes="$C_DIM$S_RADIO_OFF Yes$C_0"; no="$C_G$S_RADIO_ON$C_0 No"; fi
  printf '%s%s%s  %s\n%s  %s %s/%s %s\n%s%s%s  %s%s%s' "$C_C" "$S_ACTIVE" "$C_0" "$q" "$PA" "$yes" "$C_DIM" "$C_0" "$no" \
    "$C_C" "$S_END" "$C_0" "$C_DIM" "$HINT_CONF" "$C_0"
}
confirm() {
  local q=$1 def=${2:-N} v=0 key rest
  [ "$def" = Y ] && v=1
  if [ "$UI_TTY" != 1 ]; then
    printf '%s\n%s  %s %s: ' "$PB" "$S_ACTIVE" "$q" "$([ "$v" = 1 ] && echo '[Y/n]' || echo '[y/N]')" >&2
    key=""; IFS= read -r key <&9 || true
    case ${key:-$def} in [Yy]*) return 0 ;; *) return 1 ;; esac
  fi
  cursor_hide; printf '%s\n' "$PB" >&2; _confirm_draw >&2
  while :; do
    key=""; IFS= read -rsn1 key <&9 || key=""
    case $key in
      $'\e') rest=""; IFS= read -rsn2 -t 0.05 rest <&9 || true
             case $rest in '[C'|'[D'|'OC'|'OD') v=$(( 1 - v )) ;; '') v=0; break ;; esac ;;
      h|l|$'\t') v=$(( 1 - v )) ;;
      y|Y) v=1; break ;;
      n|N) v=0; break ;;
      '') break ;;
    esac
    printf '\r\e[2A\e[J' >&2; _confirm_draw >&2
  done
  printf '\r\e[2A\e[J%s%s%s  %s\n%s  %s%s%s\n' "$C_G" "$S_SUBMIT" "$C_0" "$q" "$PB" "$C_DIM" "$([ "$v" = 1 ] && echo Yes || echo No)" "$C_0" >&2
  cursor_show
  [ "$v" = 1 ]
}

# --- spinner:  spin "Message" command [args...]   (output captured in $SPIN_LOG)
spin() {
  local msg=$1 logf rc pid i=0; shift
  local -a dots=('' '.' '..' '...')
  logf=$(mktemp)
  if [ "$UI_TTY" = 1 ]; then
    ( "$@" ) >"$logf" 2>&1 </dev/null &
    pid=$!
    cursor_hide; printf '%s\n' "$PB" >&2
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r\e[K%s%s%s  %s%s' "$C_M" "${SPIN_FRAMES[i % ${#SPIN_FRAMES[@]}]}" "$C_0" "$msg" "${dots[(i / 3) % 4]}" >&2
      i=$((i + 1)); sleep 0.08
    done
    wait "$pid"; rc=$?
    printf '\r\e[K' >&2; cursor_show
  else
    printf '%s\n' "$PB" >&2
    ( "$@" ) >"$logf" 2>&1 </dev/null; rc=$?
  fi
  if [ "$rc" = 0 ]; then
    printf '%s%s%s  %s\n' "$C_G" "$S_SUBMIT" "$C_0" "$msg" >&2
  else
    printf '%s%s%s  %s %s(failed, exit %s)%s\n' "$C_R" "$S_ERR" "$C_0" "$msg" "$C_DIM" "$rc" "$C_0" >&2
    tail -n 8 "$logf" | indent >&2
  fi
  SPIN_LOG=$(cat "$logf"); rm -f "$logf"
  return "$rc"
}

log_action() {
  printf '%s by=%s %s\n' "$(date '+%F %T')" "${SUDO_USER:-root}" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

# =============================================================================
#  SYSTEM DETECTION & UTILITIES
# =============================================================================
detect_os() {
  local id like
  [ -r /etc/os-release ] || die "/etc/os-release not found, cannot identify the distro."
  id=$(. /etc/os-release; printf '%s' "${ID:-}")
  like=$(. /etc/os-release; printf '%s' "${ID_LIKE:-}")
  OS_NAME=$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-$id}")
  OS_ID=$id
  case " $id $like " in
    *" debian "*|*" ubuntu "*)                       FAMILY=debian ;;
    *" rhel "*|*" fedora "*|*" centos "*)            FAMILY=rhel ;;
    *suse*)                                          FAMILY=suse ;;
    *" arch "*)                                      FAMILY=arch ;;
    *" alpine "*)                                    FAMILY=alpine ;;
    *)                                               FAMILY=unknown ;;
  esac
  case $FAMILY in
    debian)        AUTH_LOG=/var/log/auth.log ;;
    rhel|suse)     AUTH_LOG=/var/log/secure ;;
    alpine)        AUTH_LOG=/var/log/messages ;;
    *)             AUTH_LOG="(journalctl)" ;;
  esac
  [ -f "$AUTH_LOG" ] || AUTH_LOG="(journalctl -u ssh/sshd)"
  HAS_SYSTEMD=0; [ -d /run/systemd/system ] && HAS_SYSTEMD=1
  UID_MIN=$(awk '/^UID_MIN/{print $2}' /etc/login.defs 2>/dev/null); UID_MIN=${UID_MIN:-1000}
}

_pkg_install_raw() {
  case $FAMILY in
    debian) DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
    rhel)   if command -v dnf >/dev/null; then dnf install -y -q "$@"; else yum install -y -q "$@"; fi ;;
    suse)   zypper --non-interactive --quiet install "$@" ;;
    arch)   pacman -S --needed --noconfirm "$@" ;;
    alpine) apk add --no-cache "$@" ;;
    *)      echo "Unknown distro, please install manually: $*"; return 1 ;;
  esac
}
pkg_install() { spin "Installing $*" _pkg_install_raw "$@"; }

svc_enable_start() { # service_name
  if [ "$HAS_SYSTEMD" = 1 ]; then systemctl enable --now "$1"
  elif command -v rc-service >/dev/null; then rc-update add "$1" default >/dev/null 2>&1; rc-service "$1" restart
  else service "$1" restart; fi
}

check_prereqs() {
  [ "$(id -u)" -eq 0 ] || die "Run as root, e.g.: $SELF_CMD"
  [ -n "${BASH_VERSION:-}" ] || die "This script requires bash."
  mkdir -p "$STATE_DIR" "$BACKUP_ROOT"; chmod 700 "$STATE_DIR" "$BACKUP_ROOT"
  touch "$LOG_FILE"; chmod 600 "$LOG_FILE"

  local need=()
  command -v useradd >/dev/null || need+=(shadow)          # Alpine: busybox has no useradd
  command -v sudo    >/dev/null || need+=(sudo)
  if [ ${#need[@]} -gt 0 ]; then
    warn "Missing tools: ${need[*]}"
    if confirm "Install them now?" Y; then pkg_install "${need[@]}" || die "Failed to install ${need[*]}"
    else die "Required tools are not available."; fi
  fi
  command -v visudo >/dev/null || die "visudo not found (broken sudo package?)."
}

new_backup_dir() {
  BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR"
  : >"$BACKUP_DIR/manifest"
}

# backup_file /path  -> recorded in the manifest so it can be rolled back
backup_file() {
  local f=$1
  [ -n "${BACKUP_DIR:-}" ] || new_backup_dir
  if [ -e "$f" ]; then
    cp -a "$f" "$BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')"
    printf 'restore %s\n' "$f" >>"$BACKUP_DIR/manifest"
  else
    printf 'remove %s\n' "$f" >>"$BACKUP_DIR/manifest"
  fi
}

valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
user_exists()    { getent passwd "$1" >/dev/null; }
group_exists()   { getent group "$1" >/dev/null; }
in_group()       { id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx "$2"; }
group_members()  { getent group "$1" | cut -d: -f4; }

# strip characters that break /etc/passwd (colons & newlines)
sanitize_gecos() { printf '%s' "$1" | tr -d '\n\r' | sed 's/:/ -/g'; }

default_shell() {
  if [ -x /bin/bash ]; then printf /bin/bash; else printf /bin/sh; fi
}

ensure_group() {
  if group_exists "$1"; then step "Group ${C_BOLD}$1${C_0} already exists"
  else groupadd "$1" && ok "Group ${C_BOLD}$1${C_0} created" && log_action "groupadd $1"; fi
}

remove_from_group() { # user group
  if command -v gpasswd >/dev/null; then gpasswd -d "$1" "$2" >/dev/null
  else deluser "$1" "$2" >/dev/null; fi
}

# =============================================================================
#  SUDOERS
# =============================================================================
ensure_sudoers_includedir() {
  mkdir -p /etc/sudoers.d; chmod 750 /etc/sudoers.d
  if [ ! -f /etc/sudoers ]; then
    # Newer openSUSE: vendor config in /usr/etc/sudoers, which already reads /etc/sudoers.d
    grep -Eq '^[[:space:]]*[#@]includedir[[:space:]]+/etc/sudoers\.d' /usr/etc/sudoers 2>/dev/null ||
      warn "/etc/sudoers does not exist and /etc/sudoers.d may not be read. Please check manually."
    return
  fi
  if ! grep -Eq '^[[:space:]]*[#@]includedir[[:space:]]+/etc/sudoers\.d' /etc/sudoers; then
    warn "/etc/sudoers does not read /etc/sudoers.d (common on Arch). Adding #includedir."
    local tmp; tmp=$(mktemp)
    cp /etc/sudoers "$tmp"; printf '\n#includedir /etc/sudoers.d\n' >>"$tmp"
    if visudo -cf "$tmp" >/dev/null; then
      backup_file /etc/sudoers; cat "$tmp" >/etc/sudoers; ok "/etc/sudoers updated"
    else
      err "Validation of the new /etc/sudoers failed, left unchanged."
    fi
    rm -f "$tmp"
  fi
}

# Whole sudo configuration (sudoers + every included file) valid?
sudoers_valid()    { LC_ALL=C visudo -c >/dev/null 2>&1; }
# Only the problem lines of 'visudo -c' (drops the "parsed OK" lines)
sudoers_problems() { LC_ALL=C visudo -c 2>&1 | grep -v -e 'parsed OK$' -e '^[[:space:]]*$'; }

# Run before any sudoers change. If the existing configuration is already
# broken, say why, offer to fix wrong owner/mode, otherwise stop safely.
sudoers_precheck() {
  sudoers_valid && return 0
  local out files f fixed=0
  out=$(sudoers_problems)
  err "The current sudo configuration is already invalid (before any change by this script):"
  note "visudo -c" "$out"
  # e.g. "/etc/sudoers.d/agents: bad permissions, should be mode 0440"
  #      "/etc/sudoers.d/agents is owned by uid 1000, should be 0"
  files=$(printf '%s\n' "$out" | grep -Ei 'permissions|owned by|owner' |
          grep -oE '/[^ :]+' | grep -E '^/(usr/)?etc/sudoers' | sort -u)
  if [ -n "$files" ]; then
    if confirm "Fix owner/permissions of these file(s) now? (root:root, mode 0440)" Y; then
      for f in $files; do
        [ -f "$f" ] || continue
        backup_file "$f"
        chown root:root "$f" && chmod 0440 "$f" && { step "Fixed ${C_DIM}$f${C_0}"; fixed=1; }
      done
      [ $fixed = 1 ] && log_action "sudoers permissions fixed: $(printf '%s ' $files)"
      if sudoers_valid; then ok "sudo configuration is valid again"; return 0; fi
      err "Still invalid after fixing permissions:"
      note "visudo -c" "$(sudoers_problems)"
    fi
  fi
  info "Nothing was changed in sudo. Fix the file(s) above, for example:
  ${C_C}visudo -f <file>${C_0}   (edit with syntax check)
  ${C_C}visudo -c${C_0}          (check everything)
then run 'Set up groups & sudo' again."
  return 1
}

# install_sudoers /etc/sudoers.d/name "content"
install_sudoers() {
  local dest=$1 content=$2 tmp prev=""
  tmp=$(mktemp)
  printf '%s\n' "$content" >"$tmp"
  if ! visudo -cf "$tmp" >/dev/null 2>&1; then
    err "Invalid sudoers content for $dest, aborted:
$(visudo -cf "$tmp" 2>&1)"
    rm -f "$tmp"; return 1
  fi
  backup_file "$dest"
  if [ -e "$dest" ]; then prev=$(mktemp); cp -a "$dest" "$prev"; fi
  install -m 0440 -o root -g root "$tmp" "$dest"; rm -f "$tmp"
  if sudoers_valid; then
    ok "Sudoers written ${C_DIM}$dest${C_0}"; log_action "sudoers $dest"
    [ -n "$prev" ] && rm -f "$prev"
    return 0
  fi
  err "The sudo configuration became invalid after writing $dest:"
  note "visudo -c" "$(sudoers_problems)"
  if [ -n "$prev" ]; then cp -a "$prev" "$dest"; rm -f "$prev"; step "Previous $dest restored"
  else rm -f "$dest"; step "Removed $dest again"; fi
  return 1
}

# =============================================================================
#  GROUP REGISTRY
#  $GROUPS_FILE, one line per group:
#    name|kind|ssh|login|fwd|sudo|record|cmds
#    kind    human | agent
#    ssh     yes | no          allowed to SSH (pre-selected for AllowGroups)
#    login   any | key         key = passwords rejected (Match Group)
#    fwd     yes | no          no = port/agent/X11 forwarding disabled (Match Group)
#    sudo    none | password | nopasswd | cmds | cmds-nopasswd | unmanaged
#    record  yes | no          sudo session recording (log_input/log_output)
#    cmds    comma separated commands (only for sudo=cmds*)
# =============================================================================
is_role_group() { [ "$1" = "$ADMIN_GROUP" ] || [ "$1" = "$SSHONLY_GROUP" ] || [ "$1" = "$AGENT_GROUP" ]; }

sudoers_file_for() {
  case $1 in
    "$ADMIN_GROUP") printf '/etc/sudoers.d/10-%s' "$1" ;;
    "$AGENT_GROUP") printf '/etc/sudoers.d/20-%s' "$1" ;;
    *)              printf '/etc/sudoers.d/30-%s' "$1" ;;
  esac
}
_our_sudoers() { [ -f "$1" ] && grep -q '^# Created by linux-access-setup' "$1" 2>/dev/null; }

# sudo policy of a group from files created by earlier versions of this script
detect_sudo() {
  local f
  for f in /etc/sudoers.d/10-"$1" /etc/sudoers.d/20-"$1" /etc/sudoers.d/30-"$1"; do
    [ -f "$f" ] || continue
    if grep -q 'NOPASSWD: ALL' "$f" 2>/dev/null; then echo nopasswd
    elif grep -qE '^%[^ ]+ ALL=\(ALL(:ALL)?\) ALL$' "$f" 2>/dev/null; then echo password
    else echo unmanaged; fi
    return
  done
  echo none
}
detect_rec() {
  if grep -qs 'log_output' /etc/sudoers.d/10-"$1" /etc/sudoers.d/20-"$1" /etc/sudoers.d/30-"$1"; then echo yes; else echo no; fi
}

# All registry lines; the three role groups are always included (with defaults).
reg_lines() {
  local have=""
  if [ -r "$GROUPS_FILE" ]; then
    grep -v -e '^#' -e '^[[:space:]]*$' "$GROUPS_FILE"
    have=$(grep -v '^#' "$GROUPS_FILE" | cut -d'|' -f1)
  fi
  printf '%s\n' "$have" | grep -qx "$ADMIN_GROUP" ||
    printf '%s|human|yes|any|yes|%s|%s|\n' "$ADMIN_GROUP" "$(detect_sudo "$ADMIN_GROUP")" "$(detect_rec "$ADMIN_GROUP")"
  printf '%s\n' "$have" | grep -qx "$SSHONLY_GROUP" ||
    printf '%s|human|yes|any|yes|none|no|\n' "$SSHONLY_GROUP"
  printf '%s\n' "$have" | grep -qx "$AGENT_GROUP" ||
    printf '%s|agent|yes|key|no|%s|%s|\n' "$AGENT_GROUP" "$(detect_sudo "$AGENT_GROUP")" "$(detect_rec "$AGENT_GROUP")"
}
reg_names() { reg_lines | awk -F'|' -v k="${1:-}" 'k=="" || $2==k {print $1}'; }

# reg_get name  -> G_KIND G_SSH G_LOGIN G_FWD G_SUDO G_REC G_CMDS
reg_get() {
  local l
  l=$(reg_lines | awk -F'|' -v n="$1" '$1==n' | head -n1)
  [ -n "$l" ] || return 1
  IFS='|' read -r _ G_KIND G_SSH G_LOGIN G_FWD G_SUDO G_REC G_CMDS <<<"$l"
}

_reg_write() { # stdin = registry lines
  local tmp; tmp=$(mktemp)
  { echo "# linux-access-setup group registry: name|kind|ssh|login|fwd|sudo|record|cmds"; cat; } >"$tmp"
  mkdir -p "$STATE_DIR"; cat "$tmp" >"$GROUPS_FILE"; rm -f "$tmp"; chmod 600 "$GROUPS_FILE"
}
reg_put() { # name (values from G_*)
  local all; all=$(reg_lines | awk -F'|' -v n="$1" '$1!=n')
  { [ -n "$all" ] && printf '%s\n' "$all"
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$1" "$G_KIND" "$G_SSH" "$G_LOGIN" "$G_FWD" "$G_SUDO" "$G_REC" "$G_CMDS"; } | _reg_write
}
reg_del() { reg_lines | awk -F'|' -v n="$1" '$1!=n' | _reg_write; }

save_settings() {
  mkdir -p "$STATE_DIR"
  printf 'ADMIN_GROUP=%s\nSSHONLY_GROUP=%s\nAGENT_GROUP=%s\n' "$ADMIN_GROUP" "$SSHONLY_GROUP" "$AGENT_GROUP" >"$SETTINGS_FILE"
  chmod 600 "$SETTINGS_FILE"
}

# human readable permissions
sudo_label() {
  local n
  case $1 in
    none) echo "no sudo" ;;
    password) echo "all commands · password" ;;
    nopasswd) echo "all commands · no password" ;;
    cmds|cmds-nopasswd)
      n=$(printf '%s' "$2" | tr ',' '\n' | grep -c '[^[:space:]]')
      echo "$n command(s) · $([ "$1" = cmds ] && echo password || echo no password)" ;;
    unmanaged) echo "not managed" ;;
    *) echo "$1" ;;
  esac
}
perm_summary() { # ssh login fwd sudo cmds
  local s
  if [ "$1" = yes ]; then
    s="SSH $([ "$2" = key ] && echo key-only || echo 'key/password')"
    [ "$3" = no ] && s+=", no forwarding"
  else s="no SSH"; fi
  printf '%s · sudo: %s' "$s" "$(sudo_label "$4" "$5")"
}

is_agent_user() {
  local g
  for g in $(reg_names agent); do in_group "$1" "$g" && return 0; done
  return 1
}

# commands: "a, b c" -> validated & escaped for sudoers
_trim() { printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }
cmds_valid() {
  local IFS=, c w n=0
  for c in $1; do
    c=$(_trim "$c"); [ -n "$c" ] || continue
    w=${c%% *}
    case $w in
      /*|sudoedit) ;;
      ALL) warn "Use 'All commands' instead of ALL."; return 1 ;;
      *) warn "'$w' is not an absolute path (example: /usr/bin/systemctl)."; return 1 ;;
    esac
    [ "$w" = sudoedit ] || [ -x "$w" ] || warn "$w does not exist on this server (allowed anyway)."
    n=$((n + 1))
  done
  [ $n -gt 0 ] || { warn "Enter at least one command."; return 1; }
}
cmds_sudoers() {
  local IFS=, c out=""
  for c in $1; do
    c=$(_trim "$c"); [ -n "$c" ] || continue
    c=$(printf '%s' "$c" | sed 's/[:=\\]/\\&/g')
    out+="${out:+, }$c"
  done
  printf '%s' "$out"
}

sudoers_render() { # name (values from G_*)
  local g="%$1"
  printf '# Created by linux-access-setup (group %s, edit via "Manage groups")\n' "$1"
  case $G_SUDO in
    password)      printf '%s ALL=(ALL:ALL) ALL\n' "$g" ;;
    nopasswd)      printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$g" ;;
    cmds)          printf '%s ALL=(ALL:ALL) %s\n' "$g" "$(cmds_sudoers "$G_CMDS")" ;;
    cmds-nopasswd) printf '%s ALL=(ALL:ALL) NOPASSWD: %s\n' "$g" "$(cmds_sudoers "$G_CMDS")" ;;
  esac
  case $G_SUDO in password|cmds) printf 'Defaults:%s !targetpw, !rootpw, !runaspw\n' "$g" ;; esac
  [ "$G_REC" = yes ] && printf 'Defaults:%s log_input, log_output\n' "$g"
  [ "$G_KIND" = agent ] && printf 'Defaults:%s logfile=/var/log/sudo-agents.log\n' "$g"
  return 0
}

# Write / remove the sudoers file of a group according to G_*
apply_group_sudo() {
  local n=$1 dest p f
  dest=$(sudoers_file_for "$n")
  for p in 10 20 30; do               # role changed -> remove our file under the old prefix
    f=/etc/sudoers.d/$p-$n
    [ "$f" = "$dest" ] && continue
    if _our_sudoers "$f"; then backup_file "$f"; rm -f "$f"; step "Removed old ${C_DIM}$f${C_0}"; fi
  done
  case $G_SUDO in
    unmanaged) step "sudo for ${C_BOLD}$n${C_0} left as it is"; return 0 ;;
    none)
      if _our_sudoers "$dest"; then backup_file "$dest"; rm -f "$dest"; fi
      ok "Group ${C_BOLD}$n${C_0} has no sudo rights from this script"; log_action "sudoers none group=$n"
      return 0 ;;
  esac
  install_sudoers "$dest" "$(sudoers_render "$n")"
}

groups_table() {
  local n k s l fw su r cm
  printf '%s%-14s %-6s %-22s %-28s %s%s\n' "$C_DIM" NAME TYPE SSH SUDO MEMBERS "$C_0"
  while IFS='|' read -r n k s l fw su r cm; do
    if [ "$s" = yes ]; then s="yes, $([ "$l" = key ] && echo key-only || echo key/pw)$([ "$fw" = no ] && echo ', no fwd')"; fi
    printf '%s%-14s%s %-6s %-22s %-28s %s\n' "$(is_role_group "$n" && printf '%s' "$C_C")" "$n" "$C_0" "$k" "$s" \
      "$(sudo_label "$su" "$cm" | cut -c1-28)" "$(group_exists "$n" && { group_members "$n" | tr ',' ' ' | cut -c1-24; } || printf '%s(not created)%s' "$C_DIM" "$C_0")"
  done < <(reg_lines)
  printf '\n%sRole groups (cyan) are renamed in "Set up groups & sudo".%s' "$C_DIM" "$C_0"
}

ask_group_name() { # question default
  local v
  while :; do
    v=$(ask "$1" "${2-}")
    valid_username "$v" && { printf '%s' "$v"; return 0; }
    warn "Invalid name: lowercase letters, digits, - or _, max 32 characters."
  done
}

# Interactive permission form. Uses/updates G_* (defaults = current values).
group_form() {
  local n=$1 c d
  d=1; [ "$G_KIND" = agent ] && d=2
  c=$(choose "Type of group '$n'" "$d" \
      "Human|people, one account per person" \
      "Agent|non-human: automation, AI agents, services") || return 1
  [ "$c" = 1 ] && G_KIND=human || G_KIND=agent

  d=1; [ "$G_SSH" = no ] && d=2
  c=$(choose "SSH access for '$n'" "$d" \
      "Allowed|pre-selected in AllowGroups when hardening SSH" \
      "Not allowed|members cannot log in over SSH once AllowGroups is on") || return 1
  if [ "$c" = 1 ]; then
    G_SSH=yes
    d=1; [ "$G_LOGIN" = key ] && d=2
    c=$(choose "SSH login method for '$n'" "$d" \
        "Key or password|follows the global SSH setting" \
        "Key only|passwords always rejected for this group") || return 1
    [ "$c" = 1 ] && G_LOGIN=any || G_LOGIN=key
    if confirm "Allow port / agent / X11 forwarding for '$n'?" "$([ "$G_FWD" = no ] && echo N || echo Y)"; then G_FWD=yes; else G_FWD=no; fi
  else
    G_SSH=no; G_LOGIN=any; G_FWD=yes
  fi

  case $G_SUDO in none) d=1 ;; password) d=2 ;; nopasswd) d=3 ;; cmds|cmds-nopasswd) d=4 ;; *) d=5 ;; esac
  c=$(choose "sudo permission for '$n'" "$d" \
      "No sudo|members only run commands as themselves" \
      "All commands, password|full admin, asks the user's own password" \
      "All commands, no password|full admin, NOPASSWD" \
      "Specific commands only|e.g. /usr/bin/systemctl, /usr/bin/journalctl" \
      "Do not manage|leave any existing sudoers file untouched") || return 1
  case $c in
    1) G_SUDO=none ;;
    2) G_SUDO=password ;;
    3) G_SUDO=nopasswd ;;
    4) while :; do
         G_CMDS=$(ask "Allowed commands ${C_DIM}(absolute paths, comma separated, arguments allowed)${C_0}" "$G_CMDS")
         cmds_valid "$G_CMDS" && break
       done
       G_CMDS=$(printf '%s' "$G_CMDS" | tr -d '|')
       if confirm "Ask the user's password for these commands?" "$([ "$G_SUDO" = cmds-nopasswd ] && echo N || echo Y)"; then
         G_SUDO=cmds; else G_SUDO=cmds-nopasswd; fi ;;
    5) G_SUDO=unmanaged ;;
  esac
  case $G_SUDO in cmds|cmds-nopasswd) ;; *) G_CMDS="" ;; esac

  case $G_SUDO in
    none|unmanaged) G_REC=no ;;
    *) if confirm "Record sudo sessions of '$n'? (replay with sudoreplay)" "$([ "$G_REC" = no ] && echo N || echo Y)"; then G_REC=yes; else G_REC=no; fi ;;
  esac
  return 0
}

# Preview, confirm and apply G_* for group n
group_apply() {
  local n=$1 body
  body="$(printf '%sname%s     %s\n%stype%s     %s\n%saccess%s   %s' "$C_DIM" "$C_0" "$n" "$C_DIM" "$C_0" "$G_KIND" "$C_DIM" "$C_0" \
          "$(perm_summary "$G_SSH" "$G_LOGIN" "$G_FWD" "$G_SUDO" "$G_CMDS")")"
  case $G_SUDO in
    none|unmanaged) ;;
    *) body+=$'\n\n'"${C_DIM}# $(sudoers_file_for "$n")${C_0}"$'\n'"$(sudoers_render "$n")" ;;
  esac
  note "Preview" "$body"
  confirm "Apply?" Y || { step "Cancelled, nothing was changed"; return 1; }

  [ -n "${BACKUP_DIR:-}" ] || new_backup_dir
  ensure_group "$n"
  case $G_SUDO in
    none|unmanaged) apply_group_sudo "$n" ;;
    *) ensure_sudoers_includedir
       sudoers_precheck || { warn "sudo part skipped; permissions were not saved."; return 1; }
       apply_group_sudo "$n" || return 1 ;;
  esac
  reg_put "$n"
  log_action "group $n kind=$G_KIND ssh=$G_SSH login=$G_LOGIN fwd=$G_FWD sudo=$G_SUDO record=$G_REC cmds=\"$G_CMDS\""
  ok "Group ${C_BOLD}$n${C_0} saved"
  if [ "$G_SSH" = yes ] && [ -f "$SSHD_DROPIN" ] && grep -qiE '^AllowGroups ' "$SSHD_DROPIN" &&
     ! grep -iE '^AllowGroups ' "$SSHD_DROPIN" | tr ' ' '\n' | grep -qx "$n"; then
    info "AllowGroups is active and does not include '$n' yet: run ${C_C}Harden SSH${C_0} to add it."
  elif [ "$G_LOGIN" = key ] || [ "$G_FWD" = no ]; then
    info "Key-only / forwarding rules are written to sshd by ${C_C}Harden SSH${C_0}."
  fi
  return 0
}

group_create() {
  local n
  while :; do
    n=$(ask_group_name "New group name")
    if reg_get "$n"; then warn "'$n' is already managed here, use 'Edit a group'."; continue; fi
    break
  done
  if group_exists "$n"; then
    info "System group '$n' already exists ${C_DIM}(members: $(group_members "$n" | tr ',' ' '))${C_0}; it will be used."
  fi
  G_KIND=human G_SSH=yes G_LOGIN=any G_FWD=yes G_SUDO=none G_REC=yes G_CMDS=""
  group_form "$n" || return
  group_apply "$n"
}

_pick_reg_group() { # title [exclude roles]
  local -a names=() opts=(); local n k s l fw su r cm c
  while IFS='|' read -r n k s l fw su r cm; do
    [ "${2:-}" = noroles ] && is_role_group "$n" && continue
    names+=("$n"); opts+=("$n|$k · $(perm_summary "$s" "$l" "$fw" "$su" "$cm")")
  done < <(reg_lines)
  [ ${#names[@]} -gt 0 ] || { info "There are no custom groups yet." >&2; return 1; }
  c=$(choose "$1" 1 "${opts[@]}") || return 1
  printf '%s' "${names[c - 1]}"
}

group_edit() {
  local n
  n=$(_pick_reg_group "Which group should be edited?") || return
  reg_get "$n" || return
  group_form "$n" || return
  group_apply "$n"
}

group_delete() {
  local n m f
  n=$(_pick_reg_group "Which group should be removed?" noroles) || return
  reg_get "$n" || return
  m=$(group_exists "$n" && group_members "$n" | tr ',' ' ')
  note "Remove '$n'" "$(printf 'members    %s\nsudoers    %s\n\nThe sudo rights of this group are removed and it is no longer\nmanaged here. Users are NOT deleted.' "${m:-(none)}" \
    "$(f=$(sudoers_file_for "$n"); _our_sudoers "$f" && echo "$f (will be removed)" || echo '(none from this script)')")"
  confirm "Remove group '$n' from this script's management?" N || return
  [ -n "${BACKUP_DIR:-}" ] || new_backup_dir
  for f in /etc/sudoers.d/10-"$n" /etc/sudoers.d/20-"$n" /etc/sudoers.d/30-"$n"; do
    if _our_sudoers "$f"; then backup_file "$f"; rm -f "$f"; step "Removed ${C_DIM}$f${C_0}"; fi
  done
  reg_del "$n"
  ok "Group ${C_BOLD}$n${C_0} is no longer managed"
  log_action "group removed from registry: $n"
  if group_exists "$n" && confirm "Also delete the system group '$n'? (members lose this group)" N; then
    if groupdel "$n" 2>/dev/null; then ok "System group $n deleted"; log_action "groupdel $n"
    else warn "groupdel failed (is it the primary group of a user?)."; fi
  fi
  if [ -f "$SSHD_DROPIN" ] && grep -iE '^AllowGroups ' "$SSHD_DROPIN" | tr ' ' '\n' | grep -qx "$n"; then
    info "'$n' is still listed in AllowGroups; run ${C_C}Harden SSH${C_0} to update it."
  fi
}

manage_groups() {
  local c
  while :; do
    note "Groups & permissions" "$(groups_table)"
    c=$(choose "Manage groups" 1 \
        "Create a group|choose a name and its permissions" \
        "Edit a group|change SSH / sudo permissions" \
        "Remove a group|stop managing it, remove its sudo rights" \
        "Back|return to the main menu") || return
    case $c in
      1) group_create ;;
      2) group_edit ;;
      3) group_delete ;;
      4) return ;;
    esac
  done
}

# =============================================================================
#  ACTION: group & sudo setup
# =============================================================================
setup_groups() {
  local c a s g
  new_backup_dir
  note "Role groups" "$(printf '%s%-12s%s  human admins   - SSH + sudo\n%s%-12s%s  regular humans - SSH only\n%s%-12s%s  non-human / agents\n\n%sMore groups with their own permissions: "Manage groups".%s' \
    "$C_C" "$ADMIN_GROUP" "$C_0" "$C_C" "$SSHONLY_GROUP" "$C_0" "$C_C" "$AGENT_GROUP" "$C_0" "$C_DIM" "$C_0")"
  c=$(choose "Group names" 1 \
      "Keep these names|$ADMIN_GROUP, $SSHONLY_GROUP, $AGENT_GROUP" \
      "Choose my own names|e.g. ops-admin, developers, bots") || return
  if [ "$c" = 2 ]; then
    reg_lines | _reg_write          # keep the current groups (and their permissions) in the registry
    while :; do
      a=$(ask_group_name "Admin group ${C_DIM}(humans, SSH + sudo)${C_0}" "$ADMIN_GROUP")
      s=$(ask_group_name "SSH-only group ${C_DIM}(humans, no sudo)${C_0}" "$SSHONLY_GROUP")
      g=$(ask_group_name "Agent group ${C_DIM}(non-human accounts)${C_0}" "$AGENT_GROUP")
      [ "$a" != "$s" ] && [ "$a" != "$g" ] && [ "$s" != "$g" ] && break
      warn "The three names must be different."
    done
    local old="$ADMIN_GROUP $SSHONLY_GROUP $AGENT_GROUP"
    ADMIN_GROUP=$a SSHONLY_GROUP=$s AGENT_GROUP=$g
    save_settings
    log_action "role groups renamed: admin=$a sshonly=$s agent=$g"
    for g in $old; do
      is_role_group "$g" || info "Previous group '$g' is kept with its permissions. Remove it in ${C_C}Manage groups${C_0} if unused."
    done
  fi
  reg_lines | _reg_write
  ensure_group "$ADMIN_GROUP"
  ensure_group "$SSHONLY_GROUP"
  ensure_group "$AGENT_GROUP"
  ensure_sudoers_includedir
  if ! sudoers_precheck; then
    warn "Groups are ready, but the sudo part was skipped."
    return
  fi

  install_sudoers "$SUDOERS_AUDIT" "# Created by linux-access-setup
# Per-user sudo session recordings (view with: sudoreplay -l)
Defaults iolog_dir=/var/log/sudo-io/%{user}
Defaults logfile=/var/log/sudo.log" || { warn "Stopped: sudo policies were not changed."; return; }

  reg_get "$ADMIN_GROUP"
  c=$(choose "Sudo policy for '$ADMIN_GROUP' (humans)" "$([ "$G_SUDO" = nopasswd ] && echo 2 || echo 1)" \
      "Password required|all commands, user's own password · recommended" \
      "No password|all commands, NOPASSWD" \
      "Leave unchanged|current: $(sudo_label "$G_SUDO" "$G_CMDS")") || return
  if [ "$c" != 3 ]; then
    [ "$c" = 1 ] && G_SUDO=password || G_SUDO=nopasswd
    G_REC=yes G_CMDS=""
    apply_group_sudo "$ADMIN_GROUP" && reg_put "$ADMIN_GROUP"
  fi

  reg_get "$AGENT_GROUP"
  c=$(choose "Sudo policy for '$AGENT_GROUP' (agents)" "$([ "$G_SUDO" = none ] && echo 2 || echo 1)" \
      "Full sudo, no password|NOPASSWD: ALL" \
      "No sudo|agents run as themselves" \
      "Leave unchanged|current: $(sudo_label "$G_SUDO" "$G_CMDS")") || return
  if [ "$c" != 3 ]; then
    if [ "$c" = 1 ]; then G_SUDO=nopasswd G_REC=yes; else G_SUDO=none G_REC=no; fi
    G_CMDS=""
    apply_group_sudo "$AGENT_GROUP" && reg_put "$AGENT_GROUP"
  fi

  if confirm "Enable auditd? (logs every command by the real login user, even after 'sudo su')" N; then
    setup_auditd
  fi

  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && ! in_group "$SUDO_USER" "$ADMIN_GROUP"; then
    if confirm "Add your user '$SUDO_USER' to '$ADMIN_GROUP'? (recommended before SSH hardening)" Y; then
      usermod -aG "$ADMIN_GROUP" "$SUDO_USER" && ok "$SUDO_USER added to $ADMIN_GROUP ${C_DIM}(takes effect after re-login)${C_0}"
      log_action "usermod -aG $ADMIN_GROUP $SUDO_USER"
    fi
  fi
  step "Backup saved ${C_DIM}$BACKUP_DIR${C_0}"
  if confirm "Create more groups with their own permissions now?" N; then manage_groups; fi
}

_auditd_load() {
  svc_enable_start auditd >/dev/null 2>&1 || true
  if command -v augenrules >/dev/null; then augenrules --load
  else auditctl -R /etc/audit/rules.d/50-linux-access-setup.rules; fi
}
setup_auditd() {
  local pkg=audit; [ "$FAMILY" = debian ] && pkg=auditd
  command -v auditctl >/dev/null || pkg_install "$pkg" || { err "Failed to install $pkg"; return 1; }
  mkdir -p /etc/audit/rules.d
  cat >/etc/audit/rules.d/50-linux-access-setup.rules <<EOF
## Created by linux-access-setup: log every command executed by login users (auid)
-a always,exit -F arch=b64 -S execve -F auid>=$UID_MIN -F auid!=unset -k user_cmd
-a always,exit -F arch=b32 -S execve -F auid>=$UID_MIN -F auid!=unset -k user_cmd
-w /etc/sudoers -p wa -k sudoers_change
-w /etc/sudoers.d/ -p wa -k sudoers_change
-w /etc/ssh/sshd_config -p wa -k sshd_change
-w /etc/ssh/sshd_config.d/ -p wa -k sshd_change
-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
EOF
  case $(uname -m) in
    x86_64) ;;                                                                    # b64 + b32
    aarch64|ppc64le|s390x) sed -i '/arch=b32/d' /etc/audit/rules.d/50-linux-access-setup.rules ;;
    *) sed -i '/arch=b64/d' /etc/audit/rules.d/50-linux-access-setup.rules ;;     # 32-bit
  esac
  spin "Loading audit rules" _auditd_load || true
  info "View logs with ${C_C}ausearch -k user_cmd -ua <user> -i${C_0}"
  log_action "auditd configured"
}

# =============================================================================
#  SSH KEYS
# =============================================================================
# read_pubkey required(0/1) -> sets PUBKEY (empty when skipped)
# Lists .pub files found in root's and the calling admin's ~/.ssh, plus
# "Paste a key", "Path to a .pub file" and (when optional) "Skip".
read_pubkey() {
  local required=$1 src tmp c n f fp home
  local -a files=() opts=()
  PUBKEY=
  for home in /root "$( [ -n "${SUDO_USER:-}" ] && getent passwd "$SUDO_USER" | cut -d: -f6)"; do
    [ -n "$home" ] || continue
    for f in "$home"/.ssh/*.pub; do
      [ -f "$f" ] || continue
      [[ " ${files[*]-} " == *" $f "* ]] && continue
      fp=$(ssh-keygen -lf "$f" 2>/dev/null) || continue
      files+=("$f"); opts+=("$f|$(printf '%s' "${fp#* }" | cut -c1-70)")
    done
  done
  n=${#files[@]}
  opts+=("Paste a public key|e.g. ssh-ed25519 AAAA... user@host")
  opts+=("Path to a .pub file|any other location on this server")
  [ "$required" = 1 ] || opts+=("Skip|no SSH key for now")
  while :; do
    if ! c=$(choose "Public key$([ "$required" = 1 ] && printf ' (required)')" 1 "${opts[@]}"); then
      [ "$required" = 1 ] && { warn "A public key is required for this account."; continue; }
      return 0
    fi
    if [ "$c" -le "$n" ]; then
      src=$(head -n1 "${files[c - 1]}")
    elif [ "$c" -eq $((n + 1)) ]; then
      src=$(ask "Paste the public key")
    elif [ "$c" -eq $((n + 2)) ]; then
      f=$(ask "Path to the .pub file")
      [ -f "$f" ] || { warn "File not found: $f"; continue; }
      src=$(head -n1 "$f")
    else
      return 0
    fi
    [ -n "$src" ] || { warn "Empty key, try again."; continue; }
    tmp=$(mktemp); printf '%s\n' "$src" >"$tmp"
    if ssh-keygen -lf "$tmp" >/dev/null 2>&1; then
      step "Valid key ${C_DIM}$(ssh-keygen -lf "$tmp")${C_0}"; rm -f "$tmp"; PUBKEY=$src; return 0
    fi
    rm -f "$tmp"; warn "Invalid public key, try again."
  done
}

# install_pubkey user "authorized_keys line"
install_pubkey() {
  local u=$1 line=$2 home grp ak blob
  home=$(getent passwd "$u" | cut -d: -f6); grp=$(id -gn "$u")
  ak="$home/.ssh/authorized_keys"
  install -d -m 700 -o "$u" -g "$grp" "$home/.ssh"
  touch "$ak"
  blob=$(printf '%s' "$line" | awk '{for(i=1;i<=NF;i++) if($i ~ /^AAAA/){print $i; exit}}')
  if [ -n "$blob" ] && grep -qF "$blob" "$ak"; then
    warn "This key already exists in $ak, skipped."
  else
    printf '%s\n' "$line" >>"$ak"; ok "Key added ${C_DIM}$ak${C_0}"
  fi
  chown "$u:$grp" "$ak"; chmod 600 "$ak"
  command -v restorecon >/dev/null && restorecon -R "$home/.ssh" 2>/dev/null
  log_action "pubkey added user=$u"
}

# key restriction options (used for agents)
build_key_options() {
  local from opts=()
  from=$(ask "Allow this key only from IP/CIDR (comma separated, empty = anywhere)")
  from=${from// /}
  [ -n "$from" ] && opts+=("from=\"$from\"")
  if confirm "Disable port/agent/X11 forwarding for this key?" Y; then
    opts+=(no-port-forwarding no-agent-forwarding no-X11-forwarding)
  fi
  [ ${#opts[@]} -gt 0 ] || return 0
  local IFS=,; printf '%s' "${opts[*]}"
}

# =============================================================================
#  ACTIONS: add users
# =============================================================================
# gen_password: random password that satisfies the pwquality policy
# (length >= max(20, minlen); always has upper, lower, digit and a symbol)
gen_password() {
  local len m pw
  m=$(pwq_get minlen 2>/dev/null); len=20
  [[ $m =~ ^[0-9]+$ ]] && [ "$m" -gt "$len" ] && len=$m
  while :; do
    pw=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=' </dev/urandom | head -c "$len")
    [[ $pw =~ [A-Z] && $pw =~ [a-z] && $pw =~ [0-9] && $pw =~ [@#%+=] ]] && break
  done
  printf '%s' "$pw"
}
add_user() { # human | agent
  local kind=$1 u comment owner groups shell c pw exp keyopts

  while :; do
    u=$(ask "Username ${C_DIM}(lowercase, digits, - or _)${C_0}")
    if ! valid_username "$u"; then warn "Invalid username."; continue; fi
    if user_exists "$u"; then warn "User '$u' already exists."; continue; fi
    break
  done

  shell=$(default_shell)
  if [ "$kind" = human ]; then
    comment=$(sanitize_gecos "$(ask "Full name / team ${C_DIM}(for auditing)${C_0}")")
    local -a gl=() go=(); local gn gk gs gl2 gf gsu gr gc gdef=1
    while IFS='|' read -r gn gk gs gl2 gf gsu gr gc; do
      [ "$gk" = human ] || continue
      gl+=("$gn"); go+=("$gn|$(perm_summary "$gs" "$gl2" "$gf" "$gsu" "$gc")")
      [ "$gn" = "$ADMIN_GROUP" ] && gdef=${#gl[@]}
    done < <(reg_lines)
    go+=("No group|cannot SSH when AllowGroups is enabled")
    c=$(choose "Group for '$u'" "$gdef" "${go[@]}") || return
    if [ "$c" -le ${#gl[@]} ]; then groups=${gl[c - 1]}; group_exists "$groups" || ensure_group "$groups"
    else groups=; fi
  else
    comment=$(sanitize_gecos "$(ask "Agent name / purpose" "$u")")
    owner=$(sanitize_gecos "$(ask "Owner / person responsible" "${SUDO_USER:-root}")")
    comment="Agent $comment - owner $owner"
    local -a al=(); mapfile -t al < <(reg_names agent)
    if [ ${#al[@]} -gt 1 ]; then
      local -a ao=(); local an
      for an in "${al[@]}"; do reg_get "$an"; ao+=("$an|$(perm_summary "$G_SSH" "$G_LOGIN" "$G_FWD" "$G_SUDO" "$G_CMDS")"); done
      c=$(choose "Group for agent '$u'" 1 "${ao[@]}") || return
      groups=${al[c - 1]}
    else
      groups=${al[0]:-$AGENT_GROUP}
    fi
    group_exists "$groups" || ensure_group "$groups"
  fi

  useradd -m -s "$shell" -c "$comment" ${groups:+-G "$groups"} "$u" || { err "useradd failed."; return 1; }
  ok "User ${C_BOLD}$u${C_0} created"
  log_action "useradd kind=$kind user=$u groups=${groups:-none} comment=\"$comment\""

  if [ "$kind" = human ]; then
    c=$(choose "Password for '$u'" 1 \
        "Type it now|interactive passwd" \
        "Generate a temporary one|random, shown once" \
        "No password|SSH key only · sudo will fail if it needs a password") || c=3
    case $c in
      1) until passwd "$u"; do warn "Try again."; done ;;
      2) pw=$(gen_password)
         printf '%s:%s\n' "$u" "$pw" | chpasswd
         note "Temporary password" "$(printf 'user      %s\npassword  %s%s%s\n\n%sDeliver it over a secure channel. It is not stored anywhere.%s' \
           "$u" "$C_BOLD$C_Y" "$pw" "$C_0" "$C_DIM" "$C_0")" ;;
      3) usermod -p '*' "$u" ;;   # '*' = no password, but not 'locked' (key login still works)
    esac
    if [ "$c" != 3 ] && confirm "Force a password change at first login?" Y; then
      chage -d 0 "$u" && step "Password change required at first login"
    fi
    read_pubkey 0
    [ -n "$PUBKEY" ] && install_pubkey "$u" "$PUBKEY"
  else
    # Agent: no password. Use '*' (not '!' / passwd -l) so key login still works
    # on sshd without PAM (e.g. Alpine), which rejects accounts marked as 'locked'.
    usermod -p '*' "$u"
    step "Password disabled ${C_DIM}(key-only account)${C_0}"
    read_pubkey 1
    keyopts=$(build_key_options)
    install_pubkey "$u" "${keyopts:+$keyopts }$PUBKEY"
    exp=$(ask "Account expiry date ${C_DIM}(YYYY-MM-DD, empty = never)${C_0}")
    if [ -n "$exp" ]; then
      if date -d "$exp" >/dev/null 2>&1; then chage -E "$exp" "$u" && step "Account expires on $exp"
      else warn "Invalid date format, skipped."; fi
    fi
  fi

  note "User $u" "$(printf '%s\n%s' "$(getent passwd "$u")" "$(id "$u")")"
  [ -n "$groups" ] || warn "User is not in any group: if AllowGroups is enabled, this user cannot SSH."
}

# pick_user "Title" filter  -> prints the chosen username (returns 1 on esc)
#   filter: all      every login user
#           others   every login user except yourself
#           active   enabled users except yourself
#           disabled users disabled by this script (or expired)
pick_user() {
  local t=$1 filter=${2:-all} u gecos st grps hint c
  local -a names=() opts=()
  while IFS=: read -r u _ _ _ gecos _ _; do
    [ "$filter" != all ] && [ "$u" = "${SUDO_USER:-}" ] && continue
    st=active
    if [ -f "$STATE_DIR/disabled-$u.groups" ] || [ "$(awk -F: -v u="$u" '$1==u{print $8}' /etc/shadow 2>/dev/null)" = 0 ]; then st=disabled; fi
    case $filter in
      active)   [ "$st" = active ]   || continue ;;
      disabled) [ "$st" = disabled ] || continue ;;
    esac
    grps=$(id -nG "$u" 2>/dev/null | tr ' ' ',')
    hint="${grps:-no groups}"
    [ -n "$gecos" ] && hint+=" · ${gecos:0:32}"
    [ "$st" = disabled ] && hint+=" · disabled"
    names+=("$u"); opts+=("$u|$hint")
  done < <(human_users)
  if [ ${#names[@]} -eq 0 ]; then
    info "No matching users (UID >= $UID_MIN) found."
  fi
  opts+=("Other user...|type a username manually")
  c=$(choose "$t" 1 "${opts[@]}") || return 1
  if [ "$c" -le ${#names[@]} ]; then printf '%s' "${names[c - 1]}"
  else ask "Username"; fi
}

add_key_existing() {
  local u keyopts
  u=$(pick_user "Add an SSH key for which user?" all) || return
  user_exists "$u" || { err "User '$u' does not exist."; return; }
  read_pubkey 1
  keyopts=
  if is_agent_user "$u" || confirm "Add restrictions (from=IP, no forwarding)?" N; then
    keyopts=$(build_key_options)
  fi
  install_pubkey "$u" "${keyopts:+$keyopts }$PUBKEY"
}

# =============================================================================
#  ACTION: SSH hardening
# =============================================================================
sshd_bin() {
  local b; for b in "$(command -v sshd 2>/dev/null)" /usr/sbin/sshd /usr/bin/sshd; do
    [ -n "$b" ] && [ -x "$b" ] && { printf '%s' "$b"; return; }; done
  return 1
}

sshd_restart() {
  local n
  if [ "$HAS_SYSTEMD" = 1 ]; then
    # Ubuntu 22.10+: socket activation, the port lives in ssh.socket (generated from sshd_config)
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
      systemctl daemon-reload && systemctl restart ssh.socket || return 1
      if systemctl is-active --quiet ssh.service 2>/dev/null; then systemctl restart ssh.service; fi
      return 0
    fi
    for n in sshd ssh; do
      if systemctl cat "$n.service" >/dev/null 2>&1; then systemctl reload-or-restart "$n.service"; return; fi
    done
    return 1
  elif command -v rc-service >/dev/null; then rc-service sshd restart
  else service sshd restart || service ssh restart; fi
}

sshd_effective() { mkdir -p /run/sshd 2>/dev/null; "$SSHD" -T "$@" 2>/dev/null; }

_review_ssh_only() { REV_CRIT=(); REV_WARN=(); review_ssh; review_summary; }

# --- helpers for the advanced SSH settings
port_in_use() {
  if command -v ss >/dev/null; then ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
  elif command -v netstat >/dev/null; then netstat -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
  else return 1; fi
}

# pick_supported kex|cipher|mac "preferred list" -> comma list of those this OpenSSH supports
pick_supported() {
  local have a out=""
  have=$(ssh -Q "$1" 2>/dev/null) || return 0
  for a in $2; do printf '%s\n' "$have" | grep -qx "$a" && out+="${out:+,}$a"; done
  printf '%s' "$out"
}

_semanage_port() {
  semanage port -a -t ssh_port_t -p tcp "$1" 2>/dev/null || semanage port -m -t ssh_port_t -p tcp "$1"
}
_firewalld_port() { firewall-cmd --permanent --add-port="$1/tcp" && firewall-cmd --reload; }

# Make a new sshd port usable: SELinux label + host firewall
prepare_port() {
  local p=$1
  if command -v getenforce >/dev/null && [ "$(getenforce 2>/dev/null)" != Disabled ]; then
    if ! command -v semanage >/dev/null; then
      pkg_install policycoreutils-python-utils || pkg_install policycoreutils-python ||
        { err "semanage is needed to allow port $p for sshd in SELinux."; return 1; }
    fi
    if semanage port -l 2>/dev/null | awk '$1=="ssh_port_t"' | grep -qE "[[:space:],]$p(,|[[:space:]]|$)"; then
      step "SELinux already allows port $p for sshd"
    else
      spin "SELinux: allowing port $p for sshd" _semanage_port "$p" || return 1
    fi
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    spin "firewalld: opening $p/tcp" _firewalld_port "$p" || warn "Could not open $p/tcp in firewalld, please check."
  elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    spin "ufw: allowing $p/tcp" ufw allow "$p/tcp" || warn "Could not open $p/tcp in ufw, please check."
  else
    info "No active firewalld / ufw found. If you use nftables / iptables, open TCP $p there."
  fi
  info "Cloud firewall or security group (AWS, GCP, Azure, ...): open TCP $p there too."
  log_action "port $p prepared (selinux/firewall)"
  return 0
}

ssh_hardening() {
  SSHD=$(sshd_bin) || { err "OpenSSH server (sshd) not found."; return; }
  mkdir -p /run/sshd 2>/dev/null

  local ver major minor
  ver=$( { ssh -V 2>&1; "$SSHD" -V 2>&1; } | grep -o 'OpenSSH_[0-9]*\.[0-9]*' | head -n1 | sed 's/OpenSSH_//; s/\./ /')
  read -r major minor <<<"$ver"
  if [ -z "${major:-}" ] || [ "$major" -lt 7 ] || { [ "$major" -eq 7 ] && [ "$minor" -lt 3 ]; }; then
    err "OpenSSH ${major:-?}.${minor:-?} is too old (>= 7.3 required for Include). Please upgrade first."; return
  fi

  if confirm "Review the current SSH configuration first?" Y; then
    spin "Scanning SSH configuration" _review_ssh_only
    printf '%s\n' "$SPIN_LOG"
  fi

  local -a G=() M_AGENT=() M_ADDR=()
  local c v sel cidrs allow_groups="" pw_mode=keep fail2ban=0 g
  local new_port="" port_mode="" allow_users="" deny_users="" banner_text=""

  # 1) root
  c=$(choose "SSH login as root" 1 \
      "no|root cannot SSH at all · recommended" \
      "prohibit-password|root may only use a key" \
      "yes|key & password · not recommended" \
      "Leave unchanged") || return
  case $c in 1) G+=("PermitRootLogin no");; 2) G+=("PermitRootLogin prohibit-password");; 3) G+=("PermitRootLogin yes");; esac

  # 2) login method
  c=$(choose "User login method" 1 \
      "Key or password|password used when the user has no key" \
      "Key only|passwords rejected" \
      "Password from trusted networks only|key required from anywhere else" \
      "Leave unchanged") || return
  case $c in
    1) G+=("PasswordAuthentication yes"); pw_mode=yes ;;
    2) G+=("PasswordAuthentication no");  pw_mode=no ;;
    3) G+=("PasswordAuthentication no");  pw_mode=cidr
       while :; do
         cidrs=$(ask "Trusted networks ${C_DIM}(CIDR, comma separated)${C_0}" "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16")
         cidrs=${cidrs// /}
         [[ $cidrs =~ ^[0-9a-fA-F:./,]+$ ]] && break; warn "Invalid CIDR format."
       done
       M_ADDR=("Match Address $cidrs" "    PasswordAuthentication yes") ;;
  esac
  G+=("PubkeyAuthentication yes" "PermitEmptyPasswords no" "KbdInteractiveAuthentication no")
  # ChallengeResponseAuthentication for OpenSSH < 8.7
  if [ "$major" -lt 8 ] || { [ "$major" -eq 8 ] && [ "$minor" -lt 7 ]; }; then
    G=("${G[@]/KbdInteractiveAuthentication no/ChallengeResponseAuthentication no}")
  fi

  # 3) per-group SSH rules (from "Manage groups")
  local keyg="" fwdg="" _n _k _s _l _f _su _r _c rk=0 rf=0 ri=0 rpre=""
  local -a ro=()
  while IFS='|' read -r _n _k _s _l _f _su _r _c; do
    group_exists "$_n" || continue
    [ "$_s" = yes ] || continue
    [ "$_l" = key ] && keyg+="${keyg:+,}$_n"
    [ "$_f" = no ] && fwdg+="${fwdg:+,}$_n"
  done < <(reg_lines)
  if [ -n "$keyg$fwdg" ]; then
    [ -n "$keyg" ] && { ro+=("Key-only login|groups: ${keyg//,/, }"); ri=$((ri + 1)); rk=$ri; rpre+="$ri "; }
    [ -n "$fwdg" ] && { ro+=("No forwarding|groups: ${fwdg//,/, }"); ri=$((ri + 1)); rf=$ri; rpre+="$ri "; }
    sel=$(mchoose "Per-group rules (set in Manage groups)" "$rpre" "${ro[@]}") || return
    [ $rk -gt 0 ] && [[ " $sel " == *" $rk "* ]] && M_AGENT+=("Match Group $keyg" "    PasswordAuthentication no")
    [ $rf -gt 0 ] && [[ " $sel " == *" $rf "* ]] && M_AGENT+=("Match Group $fwdg" "    AllowTcpForwarding no" "    AllowAgentForwarding no" "    X11Forwarding no")
  fi

  # 4) AllowGroups
  c=$(choose "Who may SSH? (AllowGroups)" 1 \
      "Selected groups only|whitelist · recommended" \
      "Everyone|any user with a password or key" \
      "Leave unchanged") || return
  if [ "$c" = 1 ]; then
    local -a cand=() copt=(); local pre="" i=0 gname gid mem hint sshyes
    sshyes=" $(reg_lines | awk -F"|" '$3=="yes"{printf "%s ", $1}')"
    # Access groups first, then every other non-system group on the server.
    # User private groups (same name as a user, no extra members) are skipped.
    while IFS=: read -r gname _ gid mem; do
      [ -n "$gname" ] || continue
      [[ " ${cand[*]-} " == *" $gname "* ]] && continue
      if [ -z "$mem" ] && getent passwd "$gname" >/dev/null; then continue; fi
      cand+=("$gname"); i=$((i + 1))
      hint=$(printf '%s' "$mem" | tr ',' ' ' | cut -c1-40); [ -n "$hint" ] || hint="no supplementary members"
      copt+=("$gname|$hint")
      [[ $sshyes == *" $gname "* ]] && pre+="$i "
    done < <(
      for g in $(reg_names) wheel sudo admin; do getent group "$g"; done
      getent group | awk -F: -v min="$UID_MIN" '$3>=min && $3<65534' | sort -t: -k1,1
    )
    if [ ${#cand[@]} -gt 0 ]; then
      sel=$(mchoose "Groups allowed to SSH" "$pre" "${copt[@]}") || return
      for i in $sel; do allow_groups+="${cand[i - 1]} "; done
    fi
    if confirm "Add a group that is not in this list?" N; then
      v=$(ask "Group names ${C_DIM}(space separated)${C_0}")
      allow_groups+="$v"
    fi
    allow_groups=$(printf '%s' "$allow_groups" | xargs)
    for g in $allow_groups; do group_exists "$g" || warn "Group '$g' does not exist yet."; done
    if [ -n "$allow_groups" ]; then G+=("AllowGroups $allow_groups")
    else warn "No group selected, AllowGroups not set."; fi
  fi

  # 5) brute force
  v=$(ask "MaxAuthTries ${C_DIM}(login attempts per connection)${C_0}" 3); [[ $v =~ ^[0-9]+$ ]] && G+=("MaxAuthTries $v")
  v=$(ask "LoginGraceTime ${C_DIM}(seconds to complete login)${C_0}" 30); [[ $v =~ ^[0-9]+$ ]] && G+=("LoginGraceTime $v")

  # 6) extras
  sel=$(mchoose "Extra hardening" "1$([ "$pw_mode" = yes ] && printf ' 3')" \
        "Disable X11 forwarding|for all users" \
        "Disconnect idle sessions|after ~10 minutes" \
        "Install fail2ban|ban IPs after repeated failed logins") || return
  [[ " $sel " == *" 1 "* ]] && G+=("X11Forwarding no")
  [[ " $sel " == *" 2 "* ]] && G+=("ClientAliveInterval 300" "ClientAliveCountMax 2")
  [[ " $sel " == *" 3 "* ]] && fail2ban=1

  # 7) advanced settings (optional)
  local cur_ports adv
  cur_ports=$(sshd_effective | awk '$1=="port"{print $2}' | xargs); cur_ports=${cur_ports:-22}
  adv=$(mchoose "Advanced settings (optional)" "1" \
        "Verbose logging|LogLevel VERBOSE: logs which SSH key was used to log in" \
        "Change SSH port|current: $cur_ports · SELinux and firewall are handled" \
        "Modern crypto only|disable old ciphers, key exchanges and MACs" \
        "Login banner|warning text shown before login" \
        "Connection limits|MaxSessions, MaxStartups" \
        "Allow / deny specific users|AllowUsers, DenyUsers") || return

  [[ " $adv " == *" 1 "* ]] && G+=("LogLevel VERBOSE")

  if [[ " $adv " == *" 2 "* ]]; then
    while :; do
      new_port=$(ask "New SSH port ${C_DIM}(1024-65535 recommended)${C_0}" 2222)
      if ! [[ $new_port =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then warn "Invalid port."; continue; fi
      if [[ " $cur_ports " == *" $new_port "* ]]; then warn "sshd already uses port $new_port."; continue; fi
      if port_in_use "$new_port"; then warn "Port $new_port is already used by another program."; continue; fi
      break
    done
    c=$(choose "How to switch to port $new_port?" 1 \
        "Add $new_port, keep $cur_ports for now|safest: remove the old port in a later run" \
        "Replace $cur_ports with $new_port|only the new port stays open") || return
    if [ "$c" = 1 ]; then
      port_mode=add
      # Port lines add up across all files: re-declare the current port(s) only when
      # no other file sets them (otherwise sshd keeps them anyway).
      if ! grep -lisE '^[[:space:]]*Port[[:space:]]' "$SSHD_MAIN" "$SSHD_DIR"/*.conf 2>/dev/null | grep -qvx "$SSHD_DROPIN"; then
        for v in $cur_ports; do G+=("Port $v"); done
      fi
    else port_mode=replace; fi
    G+=("Port $new_port")
  fi

  if [[ " $adv " == *" 3 "* ]]; then
    local kx ci ma
    kx=$(pick_supported kex "mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com curve25519-sha256 curve25519-sha256@libssh.org diffie-hellman-group16-sha512 diffie-hellman-group18-sha512 diffie-hellman-group-exchange-sha256")
    ci=$(pick_supported cipher "chacha20-poly1305@openssh.com aes256-gcm@openssh.com aes128-gcm@openssh.com aes256-ctr aes192-ctr aes128-ctr")
    ma=$(pick_supported mac "hmac-sha2-512-etm@openssh.com hmac-sha2-256-etm@openssh.com umac-128-etm@openssh.com")
    if [ -n "$kx" ] && [ -n "$ci" ] && [ -n "$ma" ]; then
      G+=("KexAlgorithms $kx" "Ciphers $ci" "MACs $ma")
      warn "Very old clients (old PuTTY / WinSCP, old Java or Go SSH libraries) may not connect anymore."
    else
      warn "Could not list the algorithms this OpenSSH supports (ssh -Q); crypto left unchanged."
    fi
  fi

  if [[ " $adv " == *" 4 "* ]]; then
    if ! banner_is_default /etc/issue.net; then
      c=$(choose "Banner text" 1 \
          "Use /etc/issue.net|system baseline banner · $(head -n1 /etc/issue.net | cut -c1-40)" \
          "Standard warning|Authorized access only. All activity is logged and monitored." \
          "Custom text|type your own (one line)") || return
    else
      c=$(choose "Banner text" 1 \
          "Standard warning|Authorized access only. All activity is logged and monitored." \
          "Custom text|type your own (one line)") || return
      c=$((c + 1))
    fi
    case $c in
      1) G+=("Banner /etc/issue.net") ;;
      2) banner_text="Authorized access only. All activity is logged and monitored." ;;
      3) banner_text=$(ask "Banner text") ;;
    esac
    [ -n "$banner_text" ] && G+=("Banner $SSHD_BANNER")
  fi

  if [[ " $adv " == *" 5 "* ]]; then
    v=$(ask "MaxSessions ${C_DIM}(sessions per connection; default 10, VS Code Remote needs several)${C_0}" 10)
    if [[ $v =~ ^[0-9]+$ ]]; then G+=("MaxSessions $v"); else warn "Invalid MaxSessions, skipped."; fi
    v=$(ask "MaxStartups ${C_DIM}(unauthenticated connections, start:rate:full)${C_0}" "10:30:60")
    if [[ $v =~ ^[0-9]+(:[0-9]+:[0-9]+)?$ ]]; then G+=("MaxStartups $v"); else warn "Invalid MaxStartups, skipped."; fi
  fi

  if [[ " $adv " == *" 6 "* ]]; then
    local -a un=() uo=(); local uu upre="" ui=0
    while IFS=: read -r uu _; do
      un+=("$uu"); ui=$((ui + 1))
      uo+=("$uu|$(id -nG "$uu" 2>/dev/null | tr ' ' ',' | cut -c1-40)")
      [ "$uu" = "${SUDO_USER:-}" ] && upre+="$ui "
    done < <(human_users)
    c=$(choose "Allow / deny specific users" 1 \
        "AllowUsers|ONLY the selected users may SSH" \
        "DenyUsers|the selected users may NOT SSH" \
        "Both|an allow list and a deny list") || return
    if [ "$c" != 2 ]; then
      if [ ${#uo[@]} -gt 0 ]; then
        v=$(mchoose "AllowUsers: who may SSH?" "$upre" "${uo[@]}") || return
        for i in $v; do allow_users+="${un[i - 1]} "; done
      fi
      v=$(ask "More AllowUsers ${C_DIM}(user or user@host, space separated, empty = none)${C_0}")
      allow_users=$(printf '%s %s' "$allow_users" "$v" | xargs)
      if [ -n "$allow_users" ]; then
        G+=("AllowUsers $allow_users")
        [ -n "$allow_groups" ] && info "AllowUsers and AllowGroups are both set: a user must match BOTH lists."
      fi
    fi
    if [ "$c" != 1 ]; then
      if [ ${#uo[@]} -gt 0 ]; then
        v=$(mchoose "DenyUsers: who may NOT SSH?" "" "${uo[@]}") || return
        for i in $v; do deny_users+="${un[i - 1]} "; done
      fi
      v=$(ask "More DenyUsers ${C_DIM}(user or user@host, space separated, empty = none)${C_0}")
      deny_users=$(printf '%s %s' "$deny_users" "$v" | xargs)
      [ -n "$deny_users" ] && G+=("DenyUsers $deny_users")
    fi
  fi

  # ---- lockout prevention
  if [ -n "$allow_groups" ]; then
    local me=${SUDO_USER:-} okme=0
    if [ -n "$me" ] && [ "$me" != root ]; then
      for g in $allow_groups; do in_group "$me" "$g" && okme=1; done
      if [ $okme = 0 ]; then
        warn "Your user '$me' is NOT in: $allow_groups -> you would be locked out!"
        if confirm "Add '$me' to '$ADMIN_GROUP' now?" Y; then
          ensure_group "$ADMIN_GROUP"; usermod -aG "$ADMIN_GROUP" "$me"; ok "$me added to $ADMIN_GROUP"
        else
          confirm "Continue anyway (risk of lockout)?" N || return
        fi
      fi
    else
      local found=0
      for g in $allow_groups; do [ -n "$(group_members "$g")" ] && found=1; done
      [ $found = 1 ] || { warn "There are no users in groups: $allow_groups"; confirm "Continue anyway?" N || return; }
    fi
  fi

  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
    if [ -n "$allow_users" ] && ! printf '%s\n' $allow_users | grep -qx "$SUDO_USER"; then
      warn "Your user '$SUDO_USER' is NOT in AllowUsers ($allow_users) -> you would be locked out!"
      confirm "Continue anyway (risk of lockout)?" N || return
    fi
    if [ -n "$deny_users" ] && printf '%s\n' $deny_users | grep -qx "$SUDO_USER"; then
      warn "Your user '$SUDO_USER' is in DenyUsers -> you would be locked out!"
      confirm "Continue anyway (risk of lockout)?" N || return
    fi
  fi

  # ---- build files
  local dropin match_block preview
  dropin=$(printf '%s\n' "# Created by linux-access-setup on $(date '+%F %T')" \
                         "# This file is read first (prefix 10), so its values win over other files." "${G[@]}")
  match_block=""
  if [ ${#M_AGENT[@]} -gt 0 ] || [ ${#M_ADDR[@]} -gt 0 ]; then
    # Match blocks must be at the end of sshd_config. The agent Match Group comes first so
    # agents stay key-only even when connecting from networks allowed to use passwords.
    match_block=$(printf '%s\n' "$MARK_BEGIN" ${M_AGENT[@]+"${M_AGENT[@]}"} ${M_ADDR[@]+"${M_ADDR[@]}"} "$MARK_END")
  fi

  preview="${C_DIM}# $SSHD_DROPIN${C_0}"$'\n'"$(printf '%s\n' "${G[@]}")"
  [ -n "$match_block" ] && preview+=$'\n\n'"${C_DIM}# appended to $SSHD_MAIN${C_0}"$'\n'"$(printf '%s\n' ${M_AGENT[@]+"${M_AGENT[@]}"} ${M_ADDR[@]+"${M_ADDR[@]}"})"
  [ -n "$banner_text" ] && preview+=$'\n\n'"${C_DIM}# $SSHD_BANNER${C_0}"$'\n'"$banner_text"
  [ -n "$new_port" ] && preview+=$'\n\n'"${C_DIM}# port $new_port: SELinux label and firewall rule are added if needed${C_0}"
  [ "$port_mode" = replace ] && preview+=$'\n'"${C_DIM}# active 'Port' lines in $SSHD_MAIN are commented out${C_0}"
  note "Preview" "$preview"
  confirm "Apply this configuration?" N || { step "Cancelled, nothing was changed"; return; }

  # ---- apply
  new_backup_dir
  backup_file "$SSHD_MAIN"
  backup_file "$SSHD_DROPIN"
  [ -n "$banner_text" ] && backup_file "$SSHD_BANNER"

  if [ ! -f "$SSHD_MAIN" ] && [ -f /usr/etc/ssh/sshd_config ]; then
    cp /usr/etc/ssh/sshd_config "$SSHD_MAIN"     # openSUSE: copy vendor config to /etc
    step "Copied /usr/etc/ssh/sshd_config to $SSHD_MAIN"
  fi
  mkdir -p "$SSHD_DIR"
  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$SSHD_MAIN"; then
    sed -i "1i Include $SSHD_DIR/*.conf" "$SSHD_MAIN"
    step "Added 'Include $SSHD_DIR/*.conf' to the top of $SSHD_MAIN"
  fi
  printf '%s\n' "$dropin" >"$SSHD_DROPIN"; chmod 600 "$SSHD_DROPIN"
  if [ -n "$banner_text" ]; then printf '%s\n' "$banner_text" >"$SSHD_BANNER"; chmod 644 "$SSHD_BANNER"; fi
  if [ "$port_mode" = replace ]; then
    sed -i -E 's/^([[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+.*)$/# \1   # disabled by linux-access-setup/' "$SSHD_MAIN"
  fi
  local tmpc; tmpc=$(mktemp)
  awk -v b="$MARK_BEGIN" -v e="$MARK_END" '$0==b{skip=1;next} skip&&$0==e{skip=0;next} !skip' "$SSHD_MAIN" >"$tmpc" &&
    cat "$tmpc" >"$SSHD_MAIN"
  rm -f "$tmpc"
  if [ -n "$match_block" ]; then
    [ -n "$(tail -c1 "$SSHD_MAIN")" ] && echo >>"$SSHD_MAIN"
    printf '%s\n' "$match_block" >>"$SSHD_MAIN"
  fi

  write_rollback_script

  if ! spin "Validating with sshd -t" "$SSHD" -t; then
    bash "$BACKUP_DIR/rollback.sh" norestart
    err "Configuration restored to its previous state."; return
  fi
  log_action "ssh hardening applied backup=$BACKUP_DIR"
  if [ -n "$new_port" ] && ! prepare_port "$new_port"; then
    bash "$BACKUP_DIR/rollback.sh" norestart
    err "Port $new_port could not be prepared; configuration restored."; return
  fi

  verify_effective "${G[@]}"
  if [ "$port_mode" = replace ]; then
    local extra; extra=$(sshd_effective | awk '$1=="port"{print $2}' | grep -vx "$new_port" | xargs)
    [ -n "$extra" ] && warn "sshd would still listen on port(s) $extra, set in:
$(grep -rniE '^[[:space:]]*Port[[:space:]]' "$SSHD_MAIN" "$SSHD_DIR" 2>/dev/null)"
  fi
  [ ${#M_AGENT[@]} -gt 0 ] && verify_agent_match

  if [ $fail2ban = 1 ]; then setup_fail2ban; fi

  if confirm "Reload sshd now to apply?" Y; then
    if ! spin "Reloading sshd" sshd_restart; then
      spin "Rolling back" bash "$BACKUP_DIR/rollback.sh"; return
    fi
    safety_rollback_timer "$new_port"
  else
    info "Not reloaded yet. Reload later and test from a new terminal.
Manual rollback: ${C_C}bash $BACKUP_DIR/rollback.sh${C_0}"
  fi
}

write_rollback_script() {
  {
    echo '#!/usr/bin/env bash'
    echo "# Automatic rollback created by linux-access-setup ($(date '+%F %T'))"
    local act f
    while read -r act f; do
      if [ "$act" = restore ]; then echo "cp -a '$BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')' '$f'"
      else echo "rm -f '$f'"; fi
    done <"$BACKUP_DIR/manifest"
    echo '[ "${1:-}" = norestart ] && exit 0'
    declare -f sshd_restart
    echo "HAS_SYSTEMD=$HAS_SYSTEMD"
    echo 'sshd_restart && echo "Rollback complete, sshd restarted."'
    echo "echo \"\$(date '+%F %T') rollback $BACKUP_DIR\" >> $LOG_FILE"
  } >"$BACKUP_DIR/rollback.sh"
  chmod 700 "$BACKUP_DIR/rollback.sh"
}

# timed_keep seconds -> 0 = keep the new configuration, 1 = roll back
# (chosen "Roll back now", esc, or no answer before the countdown ends)
_timed_draw() {
  local q="$tq" lc=$C_Y
  [ "$left" -le 30 ] && lc=$C_R
  printf '%s%s%s  %s  %s%s rollback in %ss%s\n' "$C_C" "$S_ACTIVE" "$C_0" "$q" "$lc" "$S_WARN" "$left" "$C_0"
  if [ "$cur" = 0 ]; then
    printf '%s  %s%s%s Keep new configuration  %sa new login was tested and works%s\n' "$PA" "$C_G" "$S_RADIO_ON" "$C_0" "$C_DIM" "$C_0"
    printf '%s  %s%s Roll back now%s\n' "$PA" "$C_DIM" "$S_RADIO_OFF" "$C_0"
  else
    printf '%s  %s%s Keep new configuration%s\n' "$PA" "$C_DIM" "$S_RADIO_OFF" "$C_0"
    printf '%s  %s%s%s Roll back now  %srestore the previous configuration%s\n' "$PA" "$C_G" "$S_RADIO_ON" "$C_0" "$C_DIM" "$C_0"
  fi
  printf '%s%s%s  %s%s%s' "$C_C" "$S_END" "$C_0" "$C_DIM" "$HINT_SEL" "$C_0"
}
timed_keep() {
  local left=$1 tq=${2:-Keep the new SSH configuration?} cur=0 key rest rc end res=""
  end=$(( $(date +%s) + left ))
  if [ "$UI_TTY" != 1 ]; then
    printf '%s\n%s  %s Type "keep" within %ss (anything else = roll back): ' "$PB" "$S_ACTIVE" "$tq" "$left" >&2
    key=""; IFS= read -r -t "$left" key <&9 || true
    [ "$key" = keep ]; return
  fi
  cursor_hide; printf '%s\n' "$PB" >&2; _timed_draw >&2
  while :; do
    left=$(( end - $(date +%s) )); [ "$left" -le 0 ] && { res=timeout; break; }
    key=""; IFS= read -rsn1 -t 1 key <&9; rc=$?
    if [ $rc -ne 0 ]; then
      [ $rc -le 128 ] && sleep 1      # EOF on input: just keep counting down
    else
      case $key in
        $'\e') rest=""; IFS= read -rsn2 -t 0.05 rest <&9 || true
               case $rest in
                 '[A'|'OA'|'[B'|'OB') cur=$(( 1 - cur )) ;;
                 '') res=esc; break ;;
               esac ;;
        k|K|j|J) cur=$(( 1 - cur )) ;;
        1) cur=0 ;;
        2) cur=1 ;;
        '') res=$([ "$cur" = 0 ] && echo keep || echo rollback); break ;;
      esac
    fi
    left=$(( end - $(date +%s) )); [ "$left" -lt 0 ] && left=0
    printf '\r\e[3A\e[J' >&2; _timed_draw >&2
  done
  printf '\r\e[3A\e[J' >&2
  case $res in
    keep) printf '%s%s%s  %s\n%s  %sKeep new configuration%s\n' "$C_G" "$S_SUBMIT" "$C_0" "$tq" "$PB" "$C_DIM" "$C_0" >&2 ;;
    rollback) printf '%s%s%s  %s\n%s  %sRoll back now%s\n' "$C_G" "$S_SUBMIT" "$C_0" "$tq" "$PB" "$C_DIM" "$C_0" >&2 ;;
    timeout) printf '%s%s%s  %s\n%s  %sno answer in time, rolling back%s\n' "$C_R" "$S_ERR" "$C_0" "$tq" "$PB" "$C_Y" "$C_0" >&2 ;;
    esc) printf '%s%s%s  %s\n%s  %scancelled, rolling back%s\n' "$C_R" "$S_CANCEL" "$C_0" "$tq" "$PB" "$C_Y" "$C_0" >&2 ;;
  esac
  cursor_show
  [ "$res" = keep ]
}

# Safety net: if the admin does not confirm within N seconds (e.g. the connection
# dropped because of a lockout), a background process restores the configuration.
safety_rollback_timer() {
  local flag="$BACKUP_DIR/confirmed" runner pid a po="${1:+-p $1 }"
  runner="sleep $ROLLBACK_SECONDS; [ -f '$flag' ] || bash '$BACKUP_DIR/rollback.sh' >>'$BACKUP_DIR/rollback.out' 2>&1"
  if command -v setsid >/dev/null; then nohup setsid bash -c "$runner" >/dev/null 2>&1 &
  else nohup bash -c "$runner" >/dev/null 2>&1 & fi
  pid=$!
  disown 2>/dev/null || true
  note "Safety net" "$(printf 'sshd is now running the new configuration.\n\nOpen a %sNEW%s terminal and test a login (keep this one open):\n  %sssh ${po}<user>@<server-ip>%s\n  %sssh ${po}-o PubkeyAuthentication=no <user>@<server-ip>%s\n\nWithout confirmation everything is %srolled back in %ss%s.' \
    "$C_BOLD" "$C_0" "$C_C" "$C_0" "$C_C" "$C_0" "$C_Y" "$ROLLBACK_SECONDS" "$C_0")"
  a=rollback; timed_keep "$ROLLBACK_SECONDS" && a=keep
  touch "$flag"; kill "$pid" 2>/dev/null || true
  if [ "$a" = keep ]; then
    ok "Confirmed, new configuration kept"
    info "Manual rollback stays available: ${C_C}bash $BACKUP_DIR/rollback.sh${C_0}"
    log_action "ssh hardening confirmed"
  else
    spin "Rolling back" bash "$BACKUP_DIR/rollback.sh"
    warn "Configuration restored to its previous state."
    log_action "ssh hardening rolled back"
  fi
}

verify_effective() {
  local line key val eff bad=0 cur w
  cur=$(sshd_effective)
  for line in "$@"; do
    key=$(printf '%s' "$line" | awk '{print tolower($1)}')
    val=$(printf '%s' "$line" | cut -d' ' -f2- | tr 'A-Z' 'a-z')
    case $key in
      port|allowusers|allowgroups|denyusers|denygroups)
        # sshd -T prints one line per value: every value we set must be present
        eff=$(printf '%s\n' "$cur" | awk -v k="$key" '$1==k{print $2}' | tr 'A-Z' 'a-z')
        for w in $val; do
          printf '%s\n' "$eff" | grep -qx -- "$w" && continue
          warn "$key: '$w' is not in effect (effective: $(printf '%s' "$eff" | xargs))."
          bad=1
        done
        continue ;;
    esac
    eff=$(printf '%s\n' "$cur" | awk -v k="$key" '$1==k{ $1=""; sub(/^ /,""); print; exit}' | tr 'A-Z' 'a-z')
    [ "$key" = permitrootlogin ] && [ "$val" = prohibit-password ] && [ "$eff" = without-password ] && eff=$val
    [ "$key" = logingracetime ] && eff=${eff%s}
    if [ -n "$eff" ] && [ "$eff" != "$val" ]; then
      warn "$key: set to '$val' but the effective value is '$eff'. Another file sets it earlier:
$(grep -rniE "^[[:space:]]*$key[[:space:]]" "$SSHD_MAIN" "$SSHD_DIR" 2>/dev/null)"
      bad=1
    fi
  done
  if [ $bad = 0 ]; then ok "All global settings are in effect"; fi
  return 0
}

verify_agent_match() {
  local a; a=$(group_members "$AGENT_GROUP" | cut -d, -f1)
  [ -n "$a" ] || { info "Group $AGENT_GROUP has no members to check yet."; return; }
  info "Effective settings for agent '$a' ${C_DIM}(from external IP 203.0.113.10)${C_0}
$(sshd_effective -C "user=$a,host=agent.test,addr=203.0.113.10" |
    grep -Ei '^(passwordauthentication|allowtcpforwarding|allowagentforwarding|x11forwarding) ')"
}

_fail2ban_start() {
  svc_enable_start fail2ban >/dev/null 2>&1 || true
  sleep 2
  fail2ban-client status sshd
}
setup_fail2ban() {
  if ! command -v fail2ban-client >/dev/null; then
    if [ "$FAMILY" = rhel ] && [ "$OS_ID" != fedora ]; then
      rpm -q epel-release >/dev/null 2>&1 || pkg_install epel-release || warn "Could not install EPEL automatically (RHEL: enable it via subscription-manager)."
    fi
    pkg_install fail2ban || { err "Failed to install fail2ban."; return; }
  fi
  local backend=auto
  if [ ! -f /var/log/auth.log ] && [ ! -f /var/log/secure ] && [ "$HAS_SYSTEMD" = 1 ]; then
    backend=systemd
    [ "$FAMILY" = debian ] && { pkg_install python3-systemd >/dev/null 2>&1 || true; }
  fi
  mkdir -p /etc/fail2ban/jail.d
  cat >/etc/fail2ban/jail.d/50-linux-access-setup.local <<EOF
# Created by linux-access-setup
[sshd]
enabled  = true
backend  = $backend
maxretry = 5
findtime = 10m
bantime  = 1h
EOF
  spin "Starting fail2ban (sshd jail)" _fail2ban_start || warn "fail2ban is not active yet, check: journalctl -u fail2ban"
  log_action "fail2ban configured backend=$backend"
}

# =============================================================================
#  ACTION: access summary
# =============================================================================
show_audit() {
  local g u days LL="" today st exp
  if command -v lastlog2 >/dev/null; then LL=lastlog2; elif command -v lastlog >/dev/null; then LL=lastlog; fi
  today=$(( $(date +%s) / 86400 ))

  section "Access groups"
  for g in $(reg_names); do
    group_exists "$g" && printf '%s  %s%-12s%s %s\n' "$PB" "$C_C" "$g" "$C_0" "$(group_members "$g" | tr ',' ' ')"
  done

  section "Users"
  printf '%s  %s%-16s %-9s %-26s %-8s %s%s\n' "$PB" "$C_DIM" USER STATUS GROUPS SHELL DESCRIPTION "$C_0"
  while IFS=: read -r u _ _ _ gecos _ sh; do
    st="${C_G}active${C_0} "
    exp=$(awk -F: -v u="$u" '$1==u{print $8}' /etc/shadow)
    awk -F: -v u="$u" '$1==u{print $2}' /etc/shadow | grep -q '^!' && st="${C_Y}pw-lock${C_0}"
    [ -n "$exp" ] && [ "$exp" -le "$today" ] && st="${C_R}expired${C_0}"
    printf '%s  %-16s %s  %-26s %-8s %s\n' "$PB" "$u" "$st" "$(id -nG "$u" | tr ' ' ',' | cut -c1-26)" "$(basename "$sh")" "$gecos"
  done < <(getent passwd | awk -F: -v min="$UID_MIN" '$3>=min && $3<65534')

  section "Logged in now"
  { if command -v w >/dev/null; then w; else who; fi; } | indent

  if [ -n "$LL" ]; then
    days=$(ask "Show users inactive for more than N days" 90)
    if [[ $days =~ ^[0-9]+$ ]]; then
      section "Inactive for more than $days days"
      while IFS=: read -r u _; do
        $LL -b "$days" -u "$u" 2>/dev/null | awk 'NR>1'
      done < <(getent passwd | awk -F: -v min="$UID_MIN" '$3>=min && $3<65534') | indent
    fi
  fi

  note "Where to look" "$(printf 'SSH logins      %s\nsudo log        /var/log/sudo.log, /var/log/sudo-agents.log\nsudo sessions   sudoreplay -l user <name>\nauditd          ausearch -k user_cmd -ua <user> -i\nthis script     %s' "$AUTH_LOG" "$LOG_FILE")"
}

# =============================================================================
#  ACTIONS: disable / enable / delete
# =============================================================================
disable_user() {
  local u g removed=() rg=""
  u=$(pick_user "Which user should be disabled?" active) || return; user_exists "$u" || { err "User '$u' does not exist."; return; }
  [ "$u" = "${SUDO_USER:-}" ] && { err "You cannot disable yourself."; return; }
  confirm "Disable '$u'? (kill sessions, lock account, remove from access groups)" N || return
  if command -v loginctl >/dev/null && [ "$HAS_SYSTEMD" = 1 ]; then loginctl terminate-user "$u" 2>/dev/null || true; fi
  pkill -KILL -u "$u" 2>/dev/null || true
  for g in $(reg_names); do
    in_group "$u" "$g" && remove_from_group "$u" "$g" && removed+=("$g")
  done
  [ ${#removed[@]} -gt 0 ] && rg="${removed[*]}"
  printf '%s\n' $rg >"$STATE_DIR/disabled-$u.groups"
  usermod -L "$u"; chage -E 0 "$u"
  ok "${C_BOLD}$u${C_0} disabled ${C_DIM}(groups removed: ${rg:-none})${C_0}"
  log_action "disable user=$u groups=$rg"
}

enable_user() {
  local u g f
  u=$(pick_user "Which user should be re-enabled?" disabled) || return; user_exists "$u" || { err "User '$u' does not exist."; return; }
  usermod -U "$u" 2>/dev/null || true
  chage -E -1 "$u"
  f="$STATE_DIR/disabled-$u.groups"
  if [ -f "$f" ]; then
    while read -r g; do [ -n "$g" ] && usermod -aG "$g" "$u" && step "Re-added to group $g"; done <"$f"
    rm -f "$f"
  else
    info "No record of previous groups, add groups manually if needed."
  fi
  ok "${C_BOLD}$u${C_0} is active again"; log_action "enable user=$u"
}

_find_owned() { find / -xdev -user "$1" -not -path "$2/*" -not -path "$2" 2>/dev/null | head -50; }
delete_user() {
  local u home bk a
  u=$(pick_user "Which user should be deleted PERMANENTLY?" others) || return; user_exists "$u" || { err "User '$u' does not exist."; return; }
  [ "$u" = "${SUDO_USER:-}" ] && { err "You cannot delete yourself."; return; }
  home=$(getent passwd "$u" | cut -d: -f6)
  warn "Tip: disable the user for ~30 days before deleting."
  info "Cron jobs owned by $u:
$(crontab -l -u "$u" 2>/dev/null || echo '(none)')"
  if confirm "Search for files owned by $u outside $home? (may take a while)" N; then
    spin "Searching files owned by $u" _find_owned "$u" "$home"
    [ -n "$SPIN_LOG" ] && printf '%s\n' "$SPIN_LOG" | indent
  fi
  a=$(ask "Type ${C_BOLD}$u${C_0} to confirm permanent deletion")
  [ "$a" = "$u" ] || { step "Cancelled"; return; }
  mkdir -p "$BACKUP_ROOT/deleted-users"
  bk="$BACKUP_ROOT/deleted-users/$u-$(date +%Y%m%d-%H%M%S).tar.gz"
  [ -d "$home" ] && spin "Backing up $home" tar czf "$bk" -C / "${home#/}"
  if command -v loginctl >/dev/null && [ "$HAS_SYSTEMD" = 1 ]; then loginctl terminate-user "$u" 2>/dev/null || true; fi
  pkill -KILL -u "$u" 2>/dev/null || true; sleep 1
  crontab -r -u "$u" 2>/dev/null || true
  userdel -r "$u" 2>/dev/null || userdel "$u"
  rm -f "$STATE_DIR/disabled-$u.groups"
  ok "User ${C_BOLD}$u${C_0} deleted ${C_DIM}(backup: $bk)${C_0}"; log_action "userdel user=$u backup=$bk"
}

# =============================================================================
#  CONFIGURATION REVIEW (read-only: nothing is changed)
# =============================================================================
REV_CRIT=(); REV_WARN=(); LL_CMD=""; SSH_STREAM=""; EFF=""
r_ok()   { printf '%s  %s%s%s %s\n' "$PB" "$C_G" "$S_TICK" "$C_0" "$*"; }
r_info() { printf '%s  %s%s%s %s\n' "$PB" "$C_B" "$S_DOT" "$C_0" "$*"; }
r_warn() { printf '%s  %s%s%s %s\n' "$PB" "$C_Y" "$S_WARN" "$C_0" "$*"; REV_WARN+=("$*"); }
r_crit() { printf '%s  %s%s%s %s\n' "$PB" "$C_R" "$S_ERR" "$C_0" "$*"; REV_CRIT+=("$*"); }
r_sub()  { printf '%s\n%s  %s%s%s\n' "$PB" "$PB" "$C_C" "$*" "$C_0"; }
r_row()  { printf '%s    ' "$PB"; printf "$@"; }

svc_active() {
  if [ "$HAS_SYSTEMD" = 1 ]; then systemctl is-active --quiet "$1" 2>/dev/null
  elif command -v rc-service >/dev/null; then rc-service "$1" status >/dev/null 2>&1
  else service "$1" status >/dev/null 2>&1; fi
}

human_users() { getent passwd | awk -F: -v min="$UID_MIN" '$3>=min && $3<65534'; }
shadow_pw()   { awk -F: -v u="$1" '$1==u{print $2}' /etc/shadow; }
user_home()   { getent passwd "$1" | cut -d: -f6; }

pw_status() {
  case $(shadow_pw "$1") in
    "")                         echo EMPTY ;;
    '*'|'!'|'!!'|'!*'|'*LK*')   echo none ;;
    '!'*)                       echo locked ;;
    *)                          echo set ;;
  esac
}

key_count() {
  local f; f="$(user_home "$1")/.ssh/authorized_keys"
  if [ -f "$f" ]; then grep -cvE '^[[:space:]]*(#|$)' "$f"; else echo 0; fi
}
key_restricted() {
  local f; f="$(user_home "$1")/.ssh/authorized_keys"
  if [ -f "$f" ]; then grep -cE '(^|,)from=' "$f"; else echo 0; fi
}

last_login() {
  local l=""
  [ -n "$LL_CMD" ] && l=$($LL_CMD -u "$1" 2>/dev/null | awk 'NR==2{$1=""; sub(/^ +/,""); print}')
  printf '%s' "${l:-?}" | cut -c1-40
}

# Read the sshd config in the same order sshd does (Include expanded in place).
# Output per line: file<TAB>line_number<TAB>inside_Match(0/1)<TAB>content
sshd_stream() {
  local f=$1 n=0 inm=0 line t kw inc g
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    t=${line#"${line%%[![:space:]]*}"}
    case $t in ''|'#'*) continue ;; esac
    kw=${t%%[[:space:]=]*}; kw=${kw,,}
    if [ "$kw" = include ] && [ $inm = 0 ]; then
      for inc in ${t#*[[:space:]]}; do
        [[ $inc = /* ]] || inc=/etc/ssh/$inc
        for g in $inc; do [ -f "$g" ] && sshd_stream "$g"; done
      done
      continue
    fi
    [ "$kw" = match ] && inm=1
    printf '%s\t%s\t%s\t%s\n' "$f" "$n" "$inm" "$t"
  done <"$f"
}

# file:line where the EFFECTIVE (global) value of a setting is defined
ssh_source() {
  printf '%s\n' "$SSH_STREAM" | awk -F'\t' -v k="$1" \
    '$3==0{split($4,a,/[ \t=]+/); if(tolower(a[1])==k){print $1":"$2; exit}}'
}
eff_get() { printf '%s\n' "$EFF" | awk -v k="$1" '$1==k{$1=""; sub(/^ /,""); out=out (out=="" ? "" : " ") $0} END{print out}'; }

review_ssh() {
  section "SSH server"
  SSHD=$(sshd_bin) || { r_warn "sshd not found (OpenSSH server not installed)."; return; }
  local ver st n main tmp k v src
  ver=$( { ssh -V 2>&1; "$SSHD" -V 2>&1; } | grep -o 'OpenSSH_[0-9][0-9.p]*' | head -n1)
  st="${C_R}not running${C_0}"; for n in sshd ssh; do svc_active "$n" && { st="${C_G}running${C_0} ($n)"; break; }; done
  r_info "Version ${ver:-?} · service $st"
  main=$SSHD_MAIN; [ -f "$main" ] || main=/usr/etc/ssh/sshd_config
  SSH_STREAM=$(sshd_stream "$main")

  r_sub "Config file read order ${C_DIM}(for each setting, the FIRST value wins)${C_0}"
  printf '%s\n' "$SSH_STREAM" | cut -f1 | awk 'NF && !s[$0]++{printf "%d. %s\n", ++i, $0}' | while IFS= read -r v; do r_row '%s\n' "$v"; done

  mkdir -p /run/sshd 2>/dev/null; tmp=$(mktemp)
  if ! EFF=$("$SSHD" -T 2>"$tmp"); then
    r_crit "sshd config is INVALID: $(head -n2 "$tmp" | tr '\n' ' ')"; rm -f "$tmp"; return
  fi
  rm -f "$tmp"

  r_sub "Effective settings"
  r_row "${C_DIM}%-32s %-22s %s${C_0}\n" SETTING VALUE "SET IN"
  for k in port permitrootlogin passwordauthentication pubkeyauthentication kbdinteractiveauthentication \
           challengeresponseauthentication usepam permitemptypasswords authenticationmethods allowgroups \
           allowusers denygroups denyusers maxauthtries logingracetime clientaliveinterval clientalivecountmax \
           x11forwarding allowtcpforwarding allowagentforwarding loglevel banner maxsessions maxstartups \
           kexalgorithms ciphers macs; do
    v=$(eff_get "$k"); [ -n "$v" ] || continue
    src=$(ssh_source "$k")
    [ -z "$src" ] && [ "$k" = kbdinteractiveauthentication ] && src=$(ssh_source challengeresponseauthentication)
    r_row '%-32s %-22s %s\n' "$k" "${v:0:22}" "${src:-${C_DIM}default${C_0}}"
  done

  r_sub "Assessment"
  local prl pa kbd pam ag au mat lgt am f2b=0
  svc_active fail2ban && f2b=1
  prl=$(eff_get permitrootlogin)
  case $prl in
    no) r_ok "root cannot log in over SSH" ;;
    yes) r_crit "root can log in over SSH with a password (PermitRootLogin yes)" ;;
    *) r_warn "root can log in over SSH with a key (PermitRootLogin $prl); 'no' is recommended for per-person auditing" ;;
  esac
  pa=$(eff_get passwordauthentication); pam=$(eff_get usepam)
  kbd=$(eff_get kbdinteractiveauthentication); [ -n "$kbd" ] || kbd=$(eff_get challengeresponseauthentication)
  if [ "$pa" = yes ]; then
    if [ $f2b = 1 ]; then r_info "Password login enabled, fail2ban is active"
    else r_warn "Password login enabled without fail2ban: exposed to brute force"; fi
  else
    r_ok "Password login disabled globally (check Match blocks too)"
    if [ "$kbd" = yes ] && [ "$pam" = yes ]; then
      r_warn "KbdInteractiveAuthentication yes + UsePAM yes: passwords STILL work even though PasswordAuthentication is no"
    fi
  fi
  [ "$(eff_get permitemptypasswords)" = yes ] && r_crit "PermitEmptyPasswords yes: accounts without a password can log in"
  [ "$(eff_get pubkeyauthentication)" = no ] && r_warn "SSH key login is disabled"
  ag=$(eff_get allowgroups); au=$(eff_get allowusers)
  if [ -z "$ag$au" ]; then r_warn "No AllowGroups/AllowUsers: any user with a password or key can SSH"
  else r_ok "SSH whitelist active: ${ag:+AllowGroups=$ag }${au:+AllowUsers=$au}"; fi
  mat=$(eff_get maxauthtries); [[ $mat =~ ^[0-9]+$ ]] && [ "$mat" -gt 4 ] && r_warn "MaxAuthTries $mat (3-4 recommended)"
  lgt=$(eff_get logingracetime); lgt=${lgt%s}
  [[ $lgt =~ ^[0-9]+$ ]] && [ "$lgt" -gt 60 ] && r_warn "LoginGraceTime ${lgt}s (<= 60 recommended)"
  [ "$(eff_get x11forwarding)" = yes ] && r_warn "X11Forwarding yes (usually not needed on servers)"
  local ll kx ci ma bn
  ll=$(eff_get loglevel)
  case $ll in VERBOSE|DEBUG*) r_ok "LogLevel $ll: the SSH key used for each login is logged" ;;
              *) r_info "LogLevel ${ll:-INFO}: set VERBOSE to log which key was used (Advanced settings)" ;; esac
  kx=$(eff_get kexalgorithms); ci=$(eff_get ciphers); ma=$(eff_get macs)
  printf '%s' "$ci" | grep -qiE 'cbc|3des|arcfour' && r_warn "Weak ciphers allowed (CBC / 3DES / arcfour): use 'Modern crypto only'"
  printf '%s' "$kx" | grep -qiE 'sha1' && r_warn "SHA-1 key exchange allowed: use 'Modern crypto only'"
  printf '%s' "$ma" | grep -qiE 'md5|(^|,)hmac-sha1(,|$)|umac-64(,|$)' && r_info "Older MACs allowed (SHA-1 / UMAC-64): 'Modern crypto only' removes them"
  bn=$(eff_get banner)
  if [ -z "$bn" ] || [ "$bn" = none ]; then r_info "No login banner"; else r_ok "Login banner: $bn"; fi
  [ -n "$(eff_get allowusers)" ] && r_info "AllowUsers: $(eff_get allowusers)"
  [ -n "$(eff_get denyusers)" ] && r_info "DenyUsers: $(eff_get denyusers)"
  [ "$(eff_get port)" = 22 ] && r_info "SSH listens on the default port 22 (changing it mostly reduces log noise)"
  am=$(eff_get authenticationmethods)
  [ -n "$am" ] && [ "$am" != any ] && r_info "AuthenticationMethods $am (required login methods, in order)"

  r_sub "Defined in more than one place"
  local dups
  dups=$(printf '%s\n' "$SSH_STREAM" | awk -F'\t' '
    $3==0 { split($4,a,/[ \t=]+/); k=tolower(a[1])
            if (k ~ /^(hostkey|acceptenv|listenaddress|port|setenv|allowusers|allowgroups|denyusers|denygroups|subsystem|hostcertificate)$/) next
            n[k]++; loc[k]=loc[k] (n[k]>1 ? "  |  ignored: " : "") $1":"$2" ("$4")" }
    END { for (k in n) if (n[k]>1) print k "\t" loc[k] }')
  if [ -z "$dups" ]; then r_ok "No duplicate settings"
  else while IFS=$'\t' read -r k v; do r_info "$k -> effective: $v"; done <<<"$dups"; fi

  r_sub "Match blocks ${C_DIM}(apply only under certain conditions)${C_0}"
  local mb
  mb=$(printf '%s\n' "$SSH_STREAM" | awk -F'\t' '$3==1{ if (tolower($4) ~ /^match/) printf "%s:%s  %s\n",$1,$2,$4; else printf "    %s\n",$4 }')
  if [ -n "$mb" ]; then printf '%s\n' "$mb" | while IFS= read -r v; do r_row '%s\n' "$v"; done
  else r_info "No Match blocks"; fi

  if group_exists "$AGENT_GROUP"; then
    local a ap
    a=$(group_members "$AGENT_GROUP" | cut -d, -f1)
    if [ -n "$a" ]; then
      ap=$("$SSHD" -T -C "user=$a,host=review.test,addr=203.0.113.10" 2>/dev/null | awk '$1=="passwordauthentication"{print $2}')
      case $ap in
        yes) r_warn "Agent '$a' can still log in over SSH with a password" ;;
        no)  r_ok "Agent '$a' can only log in over SSH with a key" ;;
      esac
    fi
  fi
}

review_sudo() {
  section "sudo"
  command -v visudo >/dev/null || { r_warn "sudo is not installed"; return; }
  local sf=/etc/sudoers f verr tp=0 n line u out
  [ -f "$sf" ] || sf=/usr/etc/sudoers
  if verr=$(visudo -c 2>&1); then r_ok "All sudoers files are valid"
  else r_crit "sudoers is INVALID: $(printf '%s' "$verr" | grep -v 'parsed OK' | head -n2 | tr '\n' ' ')"; fi

  local files=("$sf")
  for f in /etc/sudoers.d/*; do [ -f "$f" ] && files+=("$f"); done
  grep -hqE '^[[:space:]]*Defaults[[:space:]].*(^|[[:space:],])targetpw' "${files[@]}" 2>/dev/null && tp=1

  r_sub "Rules ${C_DIM}(file:line)${C_0}"
  for f in "${files[@]}"; do
    while IFS=: read -r n line; do
      line=${line#"${line%%[![:space:]]*}"}
      case $line in
        Defaults*|*_Alias*|'@include'*) r_row '%s%s:%s%s  %s\n' "$C_DIM" "$f" "$n" "$C_0" "$line" ;;
        *)
          r_row '%s%s:%s%s  %s%s%s\n' "$C_DIM" "$f" "$n" "$C_0" "$C_BOLD" "$line" "$C_0"
          if [[ $line =~ ^ALL[[:space:]] ]]; then
            if [ $tp = 1 ]; then r_warn "EVERY user can sudo with the root password (targetpw): $f:$n"
            else r_crit "EVERY user can sudo: $f:$n"; fi
          fi
          [[ $line == *NOPASSWD* ]] && r_info "NOPASSWD in $f:$n" ;;
      esac
    done < <(grep -nvE '^[[:space:]]*(#|$)' "$f" 2>/dev/null)
  done

  r_sub "Auditing"
  if grep -hqE 'log_output|log_input' "${files[@]}" 2>/dev/null; then r_ok "sudo session recording (log_input/log_output) is enabled"
  else r_warn "sudo session recording is not enabled (see 'Set up groups & sudo')"; fi
  if grep -hqE '^[[:space:]]*Defaults.*logfile' "${files[@]}" 2>/dev/null; then r_ok "sudo logs to a file"
  else r_info "sudo logs only to syslog/journal"; fi

  r_sub "Who can use sudo"
  while IFS=: read -r u _; do
    out=$(LC_ALL=C sudo -l -U "$u" 2>/dev/null)
    if printf '%s' "$out" | grep -q 'may run the following'; then
      if printf '%s' "$out" | grep -q NOPASSWD; then r_row '%-16s %syes%s %s(NOPASSWD)%s\n' "$u" "$C_Y" "$C_0" "$C_DIM" "$C_0"
      else r_row '%-16s %syes%s %s(password)%s\n' "$u" "$C_G" "$C_0" "$C_DIM" "$C_0"; fi
    else
      r_row '%-16s %sno%s\n' "$u" "$C_DIM" "$C_0"
    fi
  done < <(human_users)
}

review_groups() {
  section "Access groups"
  local g gid list
  for g in sudo wheel admin $(reg_names); do
    group_exists "$g" || continue
    gid=$(getent group "$g" | cut -d: -f3)
    # supplementary members + users whose primary group is this group
    list=$( { group_members "$g" | tr ',' '\n'; awk -F: -v gid="$gid" '$4==gid{print $1}' /etc/passwd; } |
            awk 'NF && !s[$0]++' | paste -sd' ' -)
    printf '%s  %s%-12s%s %s\n' "$PB" "$C_C" "$g" "$C_0" "${list:-${C_DIM}(empty)${C_0}}"
  done | awk '!s[$0]++'
}

check_ssh_perms() { # user home
  local u=$1 d p o
  for d in "$2" "$2/.ssh" "$2/.ssh/authorized_keys"; do
    [ -e "$d" ] || continue
    p=$(stat -c %a "$d" 2>/dev/null) || continue
    [ $(( 8#$p & 8#022 )) -ne 0 ] && r_warn "Permissions of $d = $p (group/other writable): sshd will REJECT key login for '$u'"
    o=$(stat -c %U "$d" 2>/dev/null)
    [ -n "$o" ] && [ "$o" != "$u" ] && [ "$o" != root ] && r_warn "$d is owned by '$o', not '$u'"
  done
  return 0
}

review_users() {
  section "Users & SSH keys"
  local u uid home sh pw e expd kc kr keys prl="" ag="" today g okg pwc
  today=$(( $(date +%s) / 86400 ))
  if [ -z "${SSHD:-}" ]; then SSHD=$(sshd_bin) || SSHD=""; fi
  if [ -n "$SSHD" ]; then
    prl=$("$SSHD" -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2}')
    ag=$("$SSHD" -T 2>/dev/null | awk '$1=="allowgroups"{$1=""; sub(/^ /,""); print}')
  fi

  r_sub "Account checks"
  local bad=0
  while read -r u; do r_crit "User '$u' has UID 0 (equivalent to root)"; bad=1; done < <(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd)
  while read -r u; do r_crit "User '$u' has NO password (empty field): can log in without a password"; bad=1; done < <(awk -F: '$2==""{print $1}' /etc/shadow)
  [ $bad = 0 ] && r_ok "No extra UID 0 accounts and no empty passwords"
  if [ "$(pw_status root)" = set ]; then r_info "root has a password (usable on the console / with su)"
  else r_ok "root password is disabled (root access only via sudo)"; fi
  kc=$(key_count root)
  if [ "$kc" -gt 0 ]; then
    if [ -n "$prl" ] && [ "$prl" != no ]; then r_warn "root has $kc SSH key(s) and PermitRootLogin=$prl: those keys can log in directly as root"
    else r_info "root has $kc SSH key(s) (unusable because PermitRootLogin=no)"; fi
  fi

  r_sub "Login users ${C_DIM}(UID >= $UID_MIN)${C_0}"
  r_row "${C_DIM}%-14s %-6s %-6s %-8s %-11s %-10s %-22s %s${C_0}\n" USER UID SHELL PASSWORD EXPIRES "SSH KEYS" GROUPS LAST-LOGIN
  while IFS=: read -r u _ uid _ _ home sh; do
    pw=$(pw_status "$u")
    case $pw in set) pwc=$C_G ;; EMPTY) pwc=$C_R ;; *) pwc=$C_DIM ;; esac
    e=$(awk -F: -v u="$u" '$1==u{print $8}' /etc/shadow); expd="-"
    if [ -n "$e" ]; then
      if [ "$e" -le "$today" ]; then expd=EXPIRED; else expd=$(date -d "@$((e * 86400))" +%F 2>/dev/null || echo "$e"); fi
    fi
    kc=$(key_count "$u"); kr=$(key_restricted "$u"); keys=$kc; [ "$kc" -gt 0 ] && keys="$kc ($kr from=)"
    r_row "%-14s %-6s %-6s ${pwc}%-8s${C_0} %-11s %-10s %-22s %s\n" "$u" "$uid" "$(basename "$sh")" "$pw" "$expd" "$keys" \
      "$(id -nG "$u" | tr ' ' ',' | cut -c1-22)" "$(last_login "$u")"
  done < <(human_users)

  r_sub "Per-user notes"
  local notes=0
  while IFS=: read -r u _ uid _ _ home sh; do
    check_ssh_perms "$u" "$home"
    pw=$(pw_status "$u"); kc=$(key_count "$u")
    case $sh in */nologin|*/false) continue ;; esac
    if [ "$pw" != set ] && [ "$kc" -eq 0 ]; then r_info "'$u' has neither a password nor an SSH key: cannot log in"; notes=1; fi
    if [ -n "$ag" ]; then
      okg=0; for g in $ag; do in_group "$u" "$g" && okg=1; done
      [ $okg = 0 ] && { r_info "'$u' is not in AllowGroups ($ag): cannot SSH"; notes=1; }
    fi
    if is_agent_user "$u" && [ "$kc" -gt 0 ] && [ "$(key_restricted "$u")" -eq 0 ]; then
      r_warn "Agent '$u' has SSH key(s) without a from=IP restriction"; notes=1
    fi
  done < <(human_users)
  [ $notes = 0 ] && r_ok "Nothing to report"

  r_sub "System accounts ${C_DIM}(UID < $UID_MIN)${C_0}"
  local found=0
  while IFS=: read -r u _ uid _ _ home sh; do
    case $sh in */nologin|*/false|*/sync|*/shutdown|*/halt|"") continue ;; esac
    if [ "$(pw_status "$u")" = set ]; then r_warn "System account '$u' has a login shell ($sh) and an active password"; found=1; fi
    if [ "$(key_count "$u")" -gt 0 ]; then r_warn "System account '$u' has SSH key(s) in authorized_keys"; found=1; fi
  done < <(awk -F: -v min="$UID_MIN" '$3>0 && $3<min' /etc/passwd)
  [ $found = 0 ] && r_ok "No system accounts can log in with a password or key"
  return 0
}

review_security() {
  section "Security services"
  local b rc fw="" ml
  if command -v fail2ban-client >/dev/null; then
    if svc_active fail2ban; then
      b=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/[ \t]/,"",$2); print $2}')
      if [ -n "$b" ]; then r_ok "fail2ban active, sshd jail running ($b IP(s) banned now)"
      else r_warn "fail2ban is active but the sshd jail is not running"; fi
    else r_warn "fail2ban is installed but not active"; fi
  else
    r_info "fail2ban is not installed"
  fi
  if command -v auditctl >/dev/null && svc_active auditd; then
    rc=$(auditctl -l 2>/dev/null | grep -vc '^No rules')
    r_ok "auditd active ($rc rules)"
  else
    r_info "auditd is not active (optional, see 'Set up groups & sudo')"
  fi
  if svc_active firewalld; then fw=firewalld
  elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then fw=ufw
  elif command -v nft >/dev/null && [ "$(nft list ruleset 2>/dev/null | grep -c 'chain ')" -gt 0 ]; then fw=nftables
  elif command -v iptables >/dev/null && [ "$(iptables -S 2>/dev/null | grep -vc '^-P')" -gt 0 ]; then fw=iptables
  fi
  if [ -n "$fw" ]; then r_info "Firewall rules present: $fw (check whether the SSH port is restricted)"
  else r_warn "No active firewall detected"; fi
  command -v getenforce >/dev/null && r_info "SELinux: $(getenforce 2>/dev/null)"
  command -v aa-enabled >/dev/null && r_info "AppArmor: $(aa-enabled 2>/dev/null || echo not enabled)"
  ml=$(grep -E '^[[:space:]]*minlen' /etc/security/pwquality.conf 2>/dev/null | tail -n1 | tr -d ' ')
  if [ -n "$ml" ]; then r_info "Password policy: $ml"; else r_info "Minimum password length (pwquality minlen) is not set"; fi
}

review_sessions() {
  section "Sessions & login history"
  local w
  r_sub "Logged in now"
  w=$(who 2>/dev/null)
  if [ -n "$w" ]; then printf '%s\n' "$w" | while IFS= read -r l; do r_row '%s\n' "$l"; done
  else r_row '%s(none)%s\n' "$C_DIM" "$C_0"; fi
  if command -v last >/dev/null; then
    r_sub "Last 10 logins"
    last 2>/dev/null | grep -v '^$' | head -n 10 | while IFS= read -r l; do r_row '%s\n' "$l"; done
  fi
  command -v lastb >/dev/null && r_info "Recorded failed login attempts: $(lastb 2>/dev/null | grep -cvE '^$|btmp begins')"
  r_info "SSH login log: $AUTH_LOG"
}

review_state() {
  section "This script's history"
  if [ -d "$BACKUP_ROOT" ] && [ -n "$(ls -A "$BACKUP_ROOT" 2>/dev/null)" ]; then
    r_info "Latest backups in $BACKUP_ROOT"
    ls -1t "$BACKUP_ROOT" | head -n 5 | while IFS= read -r l; do r_row '%s\n' "$l"; done
  else
    r_info "No backups from this script yet"
  fi
  if [ -s "$LOG_FILE" ]; then
    r_sub "Last 5 actions"
    tail -n 5 "$LOG_FILE" | while IFS= read -r l; do r_row '%s\n' "$l"; done
  fi
}

review_summary() {
  local nc=${#REV_CRIT[@]} nw=${#REV_WARN[@]} body x w
  w=$(( $(term_cols) - 14 )); [ "$w" -lt 40 ] && w=40
  if [ $((nc + nw)) -eq 0 ]; then
    ok "No findings ${C_DIM}(read-only review, nothing was changed)${C_0}"; return 0
  fi
  body="${C_R}${S_ERR} ${nc} critical${C_0}   ${C_Y}${S_WARN} ${nw} warning(s)${C_0}"$'\n'
  for x in ${REV_CRIT[@]+"${REV_CRIT[@]}"}; do body+=$'\n'"$(wrap_item "$C_R$S_ERR$C_0" "$x" "$w")"; done
  for x in ${REV_WARN[@]+"${REV_WARN[@]}"}; do body+=$'\n'"$(wrap_item "$C_Y$S_WARN$C_0" "$x" "$w")"; done
  note "Findings" "$body"
  step "${C_DIM}Read-only review, nothing was changed${C_0}"
  return 0
}

review_run() { # all | ssh | sudo | users | security | baseline
  REV_CRIT=(); REV_WARN=(); SSHD=""
  if command -v lastlog2 >/dev/null; then LL_CMD=lastlog2; elif command -v lastlog >/dev/null; then LL_CMD=lastlog; else LL_CMD=""; fi
  case $1 in
    all)      review_ssh; review_sudo; review_groups; review_users; review_security; review_sessions; review_state; bl_compliance ;;
    baseline) bl_compliance ;;
    ssh)      review_ssh ;;
    sudo)     review_sudo; review_groups ;;
    users)    review_groups; review_users ;;
    security) review_security; review_sessions ;;
  esac
  review_summary
}

strip_ansi() { sed "s/$ESC\[[0-9;]*m//g"; }

review_menu() {
  local c sec f
  c=$(choose "What should be reviewed?" 1 \
      "Everything|SSH, sudo, users, services, sessions, baseline" \
      "SSH server" "sudo & groups" "Users & SSH keys" "Security services & sessions" \
      "Baseline compliance|PASS / FAIL against the hardening baseline") || return
  case $c in 1) sec=all ;; 2) sec=ssh ;; 3) sec=sudo ;; 4) sec=users ;; 5) sec=security ;; 6) sec=baseline ;; esac
  spin "Scanning configuration" review_run "$sec"
  printf '%s\n' "$SPIN_LOG"
  if confirm "Save this report to a file?" N; then
    f=$(ask "File path" "/root/access-review-$(hostname -s 2>/dev/null || echo host)-$(date +%Y%m%d-%H%M).txt")
    {
      printf 'ACCESS CONFIGURATION REVIEW  host=%s  distro=%s  time=%s\n' "$(hostname 2>/dev/null)" "$OS_NAME" "$(date '+%F %T')"
      printf '%s\n' "$SPIN_LOG" | strip_ansi
    } >"$f" && chmod 600 "$f" && ok "Report saved ${C_DIM}$f${C_0}"
  fi
}

# =============================================================================
#  SYSTEM BASELINE
#  Follows a simple Ubuntu 22.04 hardening baseline (see docs/BASELINE.md):
#  password policy, account lockout, temporary directories, sticky bit,
#  login banner, audit boot and a compliance check. Works on Debian/Ubuntu
#  (pam-auth-update) and the RHEL family (authselect); other distros get
#  the parts that do not touch PAM.
# =============================================================================
BL_MINLEN=${BL_MINLEN:-16}; BL_REMEMBER=${BL_REMEMBER:-10}
BL_DENY=${BL_DENY:-10};     BL_UNLOCK=${BL_UNLOCK:-900}; BL_BACKLOG=${BL_BACKLOG:-8192}
PAM_CONFIGS=/usr/share/pam-configs
PROF_HIST=linux-access-setup-pwhistory
PROF_FL=linux-access-setup-faillock
PROF_FLN=linux-access-setup-faillock-notify
BANNER_STD="WARNING: This system is for authorized users only.
All activity on this system is monitored and logged.
Unauthorized use may result in disciplinary and/or legal action."

# ---------------------------------------------------------------- helpers
# set_kv file key value: "key = value" style; replaces the first (commented or
# not) occurrence of the key, otherwise appends it.
set_kv() {
  local f=$1 k=$2 v=$3 tmp
  [ -f "$f" ] || : >"$f"
  tmp=$(mktemp)
  awk -v k="$k" -v v="$v" '
    !done && $0 ~ ("^[[:space:]]*#?[[:space:]]*" k "[[:space:]]*(=|$)") { print k " = " v; done=1; next }
    { print }
    END { if (!done) print k " = " v }' "$f" >"$tmp" && cat "$tmp" >"$f"
  rm -f "$tmp"
}
get_kv() { # file... key -> last uncommented value (missing files are skipped)
  local k=${!#} n=$(($# - 1)) f; local -a ex=()
  for f in "${@:1:$n}"; do [ -r "$f" ] && ex+=("$f"); done
  [ ${#ex[@]} -gt 0 ] || return 0
  awk -v k="$k" '$0 ~ ("^[[:space:]]*" k "[[:space:]]*=") { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); v=$0 } END { print v }' \
    "${ex[@]}" 2>/dev/null
}
pwq_get() { get_kv /etc/security/pwquality.conf /etc/security/pwquality.conf.d/*.conf "$1"; }

pam_stack_files() {
  local f
  for f in /etc/pam.d/common-auth /etc/pam.d/common-account /etc/pam.d/common-password \
           /etc/pam.d/system-auth /etc/pam.d/password-auth; do
    [ -e "$f" ] && printf '%s\n' "$f"
  done
}
# pam_has auth|account|password "regex"
pam_has() {
  local files; files=$(pam_stack_files); [ -n "$files" ] || return 1
  # shellcheck disable=SC2086
  grep -hE "^[[:space:]]*-?$1[[:space:]]" $files 2>/dev/null | grep -qE -- "$2"
}
pam_line() { local files; files=$(pam_stack_files); [ -n "$files" ] || return 0
  # shellcheck disable=SC2086
  grep -hE "^[[:space:]]*-?$1[[:space:]]" $files 2>/dev/null | grep -E -- "$2" | head -n1; }
pam_module_exists() {
  local d
  for d in /lib/security /lib64/security /usr/lib/security /usr/lib64/security \
           /lib/*-linux-gnu/security /usr/lib/*-linux-gnu/security; do
    [ -e "$d/$1" ] && return 0
  done
  return 1
}
pam_backend() {
  if [ "$FAMILY" = debian ] && command -v pam-auth-update >/dev/null; then echo pam-auth-update
  elif command -v authselect >/dev/null && authselect current >/dev/null 2>&1; then echo authselect
  else echo none; fi
}
pam_unsupported() {
  err "Automatic PAM changes are supported on Debian/Ubuntu (pam-auth-update) and on the
RHEL family when authselect is in use. Nothing was changed."
  info "See docs/BASELINE.md in the project repository for the manual steps."
}

# --- backups / rollback for baseline changes
bl_begin() { new_backup_dir; BL_EXTRA=(); }
# bl_tar path... : archive paths so that rollback restores them as a whole
bl_tar() {
  local p; local -a rel=()
  for p in "$@"; do [ -e "$p" ] && rel+=("${p#/}"); done
  [ ${#rel[@]} -gt 0 ] || return 0
  tar -czpf "$BACKUP_DIR/files.tgz" -C / "${rel[@]}" 2>/dev/null &&
    BL_EXTRA+=("tar -xzpf '$BACKUP_DIR/files.tgz' -C /")
}
bl_write_rollback() {
  local act f c
  {
    echo '#!/usr/bin/env bash'
    echo "# Rollback created by linux-access-setup ($(date '+%F %T'))"
    while read -r act f; do
      [ -n "$act" ] || continue
      if [ "$act" = restore ]; then echo "cp -a '$BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')' '$f'"
      else echo "rm -f '$f'"; fi
    done <"$BACKUP_DIR/manifest"
    for c in ${BL_EXTRA[@]+"${BL_EXTRA[@]}"}; do printf '%s\n' "$c"; done
    echo "echo \"\$(date '+%F %T') rollback $BACKUP_DIR\" >> $LOG_FILE"
    echo 'echo "Rollback complete."'
  } >"$BACKUP_DIR/rollback.sh"
  chmod 700 "$BACKUP_DIR/rollback.sh"
}
# Countdown + background auto-rollback (same idea as the SSH safety net)
bl_safety_net() { # title body
  local flag="$BACKUP_DIR/confirmed" runner pid kept=1
  runner="sleep $ROLLBACK_SECONDS; [ -f '$flag' ] || bash '$BACKUP_DIR/rollback.sh' >>'$BACKUP_DIR/rollback.out' 2>&1"
  if command -v setsid >/dev/null; then nohup setsid bash -c "$runner" >/dev/null 2>&1 &
  else nohup bash -c "$runner" >/dev/null 2>&1 & fi
  pid=$!
  disown 2>/dev/null || true
  note "$1" "$2"
  timed_keep "$ROLLBACK_SECONDS" "Keep the new configuration?" || kept=0
  touch "$flag"; kill "$pid" 2>/dev/null || true
  if [ $kept = 1 ]; then
    ok "Confirmed, new configuration kept"
    info "Manual rollback stays available: ${C_C}bash $BACKUP_DIR/rollback.sh${C_0}"
    return 0
  fi
  spin "Rolling back" bash "$BACKUP_DIR/rollback.sh"
  warn "Restored to the previous state."
  return 1
}
_pam_auth_update() { DEBIAN_FRONTEND=noninteractive pam-auth-update --enable "$@"; }

# ---------------------------------------------------------------- 1. password policy
bl_password() {
  local be minlen sel d=0 u=0 l=0 hist=0 remember=$BL_REMEMBER pwf=/etc/security/pwquality.conf body pkg
  be=$(pam_backend)
  minlen=$(ask "Minimum password length ${C_DIM}(minlen)${C_0}" "$BL_MINLEN")
  { [[ $minlen =~ ^[0-9]+$ ]] && [ "$minlen" -ge 8 ]; } || { warn "minlen must be a number of at least 8."; return; }
  sel=$(mchoose "Every password must contain" "1 2 3" \
        "At least one digit|dcredit = -1" \
        "At least one uppercase letter|ucredit = -1" \
        "At least one lowercase letter|lcredit = -1") || return
  [[ " $sel " == *" 1 "* ]] && d=-1
  [[ " $sel " == *" 2 "* ]] && u=-1
  [[ " $sel " == *" 3 "* ]] && l=-1
  if confirm "Enable password history? (old passwords cannot be reused)" Y; then
    hist=1
    remember=$(ask "How many old passwords are remembered?" "$BL_REMEMBER")
    [[ $remember =~ ^[0-9]+$ ]] && [ "$remember" -ge 1 ] || { warn "Invalid number."; return; }
  fi

  body="${C_DIM}# $pwf${C_0}"$'\n'"minlen = $minlen"$'\n'"dcredit = $d"$'\n'"ucredit = $u"$'\n'"lcredit = $l"
  if [ $hist = 1 ]; then
    body+=$'\n\n'"${C_DIM}# password history: remember $remember${C_0}"$'\n'
    if pam_has password 'pam_pwhistory'; then body+="pam_pwhistory is already active: only 'remember' is updated"
    else
      case $be in
        pam-auth-update) body+="new PAM profile $PAM_CONFIGS/$PROF_HIST"$'\n'"password requisite pam_pwhistory.so remember=$remember use_authtok" ;;
        authselect)      body+="authselect enable-feature with-pwhistory"$'\n'"/etc/security/pwhistory.conf: remember = $remember" ;;
        *)               body+="${C_Y}not supported on this system, skipped${C_0}"; hist=0 ;;
      esac
    fi
  fi
  pam_has password 'pam_permit\.so.*remember=' &&
    body+=$'\n\n'"${C_Y}${S_WARN} 'remember=' found on pam_permit.so: it has no effect there.${C_0}"
  note "Preview: password policy" "$body"
  confirm "Apply?" Y || { step "Cancelled, nothing was changed"; return; }

  bl_begin
  bl_tar /etc/pam.d /etc/security /etc/authselect /var/lib/pam "$PAM_CONFIGS"
  backup_file /etc/security/pwquality.conf; backup_file /etc/security/pwhistory.conf; backup_file /etc/security/faillock.conf
  if ! pam_module_exists pam_pwquality.so; then
    case $FAMILY in debian) pkg=libpam-pwquality ;; suse) pkg=pam_pwquality ;; *) pkg=libpwquality ;; esac
    pkg_install "$pkg" || { err "Could not install $pkg."; return; }
  fi
  [ -f "$pwf" ] || { mkdir -p /etc/security; : >"$pwf"; }
  set_kv "$pwf" minlen "$minlen"
  set_kv "$pwf" dcredit "$d"
  set_kv "$pwf" ucredit "$u"
  set_kv "$pwf" lcredit "$l"
  step "Written ${C_DIM}$pwf${C_0}"
  if ! pam_has password 'pam_pwquality'; then
    case $be in
      pam-auth-update) [ -f "$PAM_CONFIGS/pwquality" ] && spin "Enabling pam_pwquality" _pam_auth_update pwquality ;;
      *) warn "pam_pwquality is not in the PAM password stack; the rules above only apply once it is." ;;
    esac
  fi

  if [ $hist = 1 ]; then
    if pam_has password 'pam_pwhistory'; then
      set_kv /etc/security/pwhistory.conf remember "$remember"
      pam_has password 'pam_pwhistory.*remember=' &&
        warn "pam_pwhistory has 'remember=' on its PAM line, which wins over pwhistory.conf:
$(pam_line password 'pam_pwhistory')"
    else
      case $be in
        pam-auth-update)
          backup_file "$PAM_CONFIGS/$PROF_HIST"
          printf 'Name: Password history, remember %s (linux-access-setup)\nDefault: yes\nPriority: 1000\nPassword-Type: Primary\nPassword:\n\trequisite\t\t\tpam_pwhistory.so remember=%s use_authtok\nPassword-Initial:\n\trequisite\t\t\tpam_pwhistory.so remember=%s\n' \
            "$remember" "$remember" "$remember" >"$PAM_CONFIGS/$PROF_HIST"
          spin "Enabling password history (pam-auth-update)" _pam_auth_update "$PROF_HIST" ;;
        authselect)
          set_kv /etc/security/pwhistory.conf remember "$remember"
          spin "Enabling password history (authselect)" authselect enable-feature with-pwhistory ;;
      esac
    fi
  fi
  bl_write_rollback
  log_action "baseline password policy minlen=$minlen d=$d u=$u l=$l history=$hist remember=$remember"

  if pam_has password 'pam_pwquality'; then ok "pam_pwquality active"; else warn "pam_pwquality not found in the PAM password stack"; fi
  if [ $hist = 1 ]; then
    if pam_has password 'pam_pwhistory|pam_unix.*remember='; then ok "Password history active"; else warn "Password history not found in the PAM password stack"; fi
  fi
  bl_safety_net "Test it now" "$(printf 'Keep this session open. In a %sNEW%s terminal:\n  1. log in as your user\n  2. %ssudo -k; sudo -v%s   (your password must still work)\n  3. optional: %spasswd%s with a weak password -> must be rejected\n\nWithout confirmation the PAM files are %srestored in %ss%s.' \
    "$C_BOLD" "$C_0" "$C_C" "$C_0" "$C_C" "$C_0" "$C_Y" "$ROLLBACK_SECONDS" "$C_0")"
}

# ---------------------------------------------------------------- 2. account lockout
bl_lockout() {
  local be deny unlock body fl=/etc/security/faillock.conf already=0
  be=$(pam_backend)
  pam_module_exists pam_faillock.so || { err "pam_faillock is not available here (needs Linux-PAM 1.4+, e.g. Ubuntu 22.04 / RHEL 8.2+)."; return; }
  case $be in pam-auth-update|authselect) ;; *) pam_unsupported; return ;; esac
  pam_has auth 'pam_faillock' && pam_has account 'pam_faillock' && already=1
  deny=$(ask "Lock an account after how many failed attempts? ${C_DIM}(deny)${C_0}" "$BL_DENY")
  unlock=$(ask "Unlock automatically after how many seconds? ${C_DIM}(unlock_time, 0 = admin must unlock)${C_0}" "$BL_UNLOCK")
  [[ $deny =~ ^[0-9]+$ ]] && [ "$deny" -ge 1 ] && [[ $unlock =~ ^[0-9]+$ ]] || { warn "Invalid number."; return; }

  body="${C_DIM}# $fl${C_0}"$'\n'"deny = $deny"$'\n'"unlock_time = $unlock"$'\n\n'
  if [ $already = 1 ]; then
    body+="${C_DIM}pam_faillock is already in the PAM stack: only the values above change.${C_0}"
  else
    case $be in
      pam-auth-update) body+="${C_DIM}# new PAM profiles in $PAM_CONFIGS${C_0}"$'\n'"auth     requisite      pam_faillock.so preauth"$'\n'"auth     [default=die]  pam_faillock.so authfail"$'\n'"account  required       pam_faillock.so" ;;
      authselect)      body+="authselect enable-feature with-faillock" ;;
    esac
  fi
  body+=$'\n\n'"${C_DIM}Notes: wrong sudo passwords count too. root is not locked (even_deny_root"$'\n'"is off). Key-only accounts such as agents are not affected.${C_0}"
  note "Preview: account lockout" "$body"
  warn "A broken PAM stack can block ALL logins and sudo. Keep this session open until you have tested."
  confirm "Apply?" N || { step "Cancelled, nothing was changed"; return; }

  bl_begin
  bl_tar /etc/pam.d /etc/security /etc/authselect /var/lib/pam "$PAM_CONFIGS"
  backup_file /etc/security/pwquality.conf; backup_file /etc/security/pwhistory.conf; backup_file /etc/security/faillock.conf
  [ -f "$fl" ] || : >"$fl"
  set_kv "$fl" deny "$deny"
  set_kv "$fl" unlock_time "$unlock"
  step "Written ${C_DIM}$fl${C_0}"
  if [ $already = 0 ]; then
    case $be in
      pam-auth-update)
        backup_file "$PAM_CONFIGS/$PROF_FL"; backup_file "$PAM_CONFIGS/$PROF_FLN"
        printf 'Name: Lock accounts after failed logins (linux-access-setup)\nDefault: yes\nPriority: 0\nAuth-Type: Primary\nAuth:\n\t[default=die]\tpam_faillock.so authfail\n' >"$PAM_CONFIGS/$PROF_FL"
        printf 'Name: Count failed logins, reset on success (linux-access-setup)\nDefault: yes\nPriority: 1024\nAuth-Type: Primary\nAuth:\n\trequisite\tpam_faillock.so preauth\nAccount-Type: Primary\nAccount:\n\trequired\tpam_faillock.so\n' >"$PAM_CONFIGS/$PROF_FLN"
        spin "Enabling faillock (pam-auth-update)" _pam_auth_update "$PROF_FL" "$PROF_FLN" ;;
      authselect)
        spin "Enabling faillock (authselect)" authselect enable-feature with-faillock ;;
    esac
  fi
  bl_write_rollback
  if ! { pam_has auth 'pam_faillock' && pam_has account 'pam_faillock'; }; then
    err "pam_faillock did not end up in the PAM stack, rolling back."
    spin "Rolling back" bash "$BACKUP_DIR/rollback.sh"; return
  fi
  ok "pam_faillock active ${C_DIM}(deny=$deny, unlock_time=$unlock)${C_0}"
  log_action "baseline faillock deny=$deny unlock_time=$unlock backend=$be"
  bl_safety_net "Test it now" "$(printf 'Keep this session open. In a %sNEW%s terminal:\n  1. log in (with a password if your SSH allows it)\n  2. %ssudo -k; sudo -v%s   (your password must still work)\n  3. %sfaillock --user <name>%s shows failed attempts\n     %sfaillock --user <name> --reset%s unlocks an account\n\nWithout confirmation the PAM files are %srestored in %ss%s.' \
    "$C_BOLD" "$C_0" "$C_C" "$C_0" "$C_C" "$C_0" "$C_C" "$C_0" "$C_Y" "$ROLLBACK_SECONDS" "$C_0")"
}

# ---------------------------------------------------------------- 3. temporary directories
# fstab_add_opts mountpoint "o1,o2": 0 = entry found and updated, 1 = no entry
fstab_add_opts() {
  local mp=$1 add=$2 tmp
  awk -v mp="$mp" '$1 !~ /^#/ && $2==mp {f=1} END {exit !f}' /etc/fstab 2>/dev/null || return 1
  tmp=$(mktemp)
  awk -v mp="$mp" -v add="$add" 'BEGIN { OFS="\t" }
    $1 !~ /^#/ && $2==mp && NF>=4 {
      n=split(add, a, ","); o=$4
      for (i=1; i<=n; i++) if (("," o ",") !~ ("," a[i] ",")) o=o "," a[i]
      $4=o
    }
    { print }' /etc/fstab >"$tmp" && cat "$tmp" >/etc/fstab
  rm -f "$tmp"
  return 0
}
mount_opts() { findmnt -n -o OPTIONS --target "$1" 2>/dev/null | head -n1; }
is_mountpoint() { [ "$(findmnt -n -o TARGET --target "$1" 2>/dev/null | head -n1)" = "$1" ]; }

bl_tmpdirs() {
  local sel shm="nosuid,nodev" src unit=/etc/systemd/system/tmp.mount v body="" errs
  sel=$(mchoose "Temporary directories" "1 3" \
        "/tmp: nosuid,nodev,noexec|tmpfs via tmp.mount · needs a reboot · some installers / Java may break" \
        "/var/tmp: bind-mounted to /tmp|inherits noexec · contents no longer survive a reboot" \
        "/dev/shm: nosuid,nodev|applied now (remount) and at boot" \
        "/dev/shm: also noexec|stricter · a few applications need exec here") || return
  [ -n "$sel" ] || return
  [[ " $sel " == *" 4 "* ]] && shm="nosuid,nodev,noexec"

  [[ " $sel " == *" 1 "* ]] && {
    if awk '$1 !~ /^#/ && $2=="/tmp" {f=1} END {exit !f}' /etc/fstab 2>/dev/null; then body+="/etc/fstab: add nosuid,nodev,noexec to the /tmp entry"$'\n'
    elif [ "$HAS_SYSTEMD" = 1 ]; then body+="$unit: Options=mode=1777,strictatime,nosuid,nodev,noexec"$'\n'"systemctl enable tmp.mount"$'\n'
    else body+="/etc/fstab: tmpfs /tmp tmpfs defaults,nosuid,nodev,noexec,mode=1777 0 0"$'\n'; fi
  }
  [[ " $sel " == *" 2 "* ]] && body+="/etc/fstab: /tmp /var/tmp none rw,nosuid,nodev,noexec,bind 0 0"$'\n'
  [[ " $sel " == *" 3 "* || " $sel " == *" 4 "* ]] && body+="/etc/fstab: /dev/shm with $shm"$'\n'"mount -o remount,$shm /dev/shm"$'\n'
  note "Preview: temporary directories" "${body%$'\n'}"
  [[ " $sel " == *" 1 "* ]] && warn "noexec on /tmp can break installers, update scripts, Java or monitoring agents. Test on non-production first."
  confirm "Apply?" Y || { step "Cancelled, nothing was changed"; return; }

  bl_begin
  backup_file /etc/fstab
  if [[ " $sel " == *" 1 "* ]]; then
    if fstab_add_opts /tmp nosuid,nodev,noexec; then step "/tmp entry in /etc/fstab updated"
    elif [ "$HAS_SYSTEMD" = 1 ]; then
      backup_file "$unit"
      src=""; for v in /usr/share/systemd/tmp.mount /usr/lib/systemd/system/tmp.mount /lib/systemd/system/tmp.mount; do [ -f "$v" ] && { src=$v; break; }; done
      if [ -n "$src" ]; then
        sed -E 's/^Options=.*/Options=mode=1777,strictatime,nosuid,nodev,noexec/' "$src" >"$unit"
      else
        printf '[Unit]\nDescription=Temporary Directory /tmp\nConditionPathIsSymbolicLink=!/tmp\nDefaultDependencies=no\nConflicts=umount.target\nBefore=local-fs.target umount.target\nAfter=swap.target\n\n[Mount]\nWhat=tmpfs\nWhere=/tmp\nType=tmpfs\nOptions=mode=1777,strictatime,nosuid,nodev,noexec\n\n[Install]\nWantedBy=local-fs.target\n' >"$unit"
      fi
      systemctl unmask tmp.mount >/dev/null 2>&1 || true
      systemctl daemon-reload && systemctl enable tmp.mount >/dev/null 2>&1 && step "tmp.mount enabled ${C_DIM}($unit)${C_0}"
      BL_EXTRA+=("systemctl disable tmp.mount >/dev/null 2>&1; systemctl daemon-reload")
    else
      printf 'tmpfs\t/tmp\ttmpfs\tdefaults,nosuid,nodev,noexec,mode=1777\t0 0\n' >>/etc/fstab; step "/tmp tmpfs added to /etc/fstab"
    fi
  fi
  if [[ " $sel " == *" 2 "* ]]; then
    if fstab_add_opts /var/tmp nosuid,nodev,noexec; then step "/var/tmp entry in /etc/fstab updated"
    else printf '/tmp\t/var/tmp\tnone\trw,nosuid,nodev,noexec,bind\t0 0\n' >>/etc/fstab; step "/var/tmp bind mount added to /etc/fstab"; fi
  fi
  if [[ " $sel " == *" 3 "* || " $sel " == *" 4 "* ]]; then
    if fstab_add_opts /dev/shm "$shm"; then step "/dev/shm entry in /etc/fstab updated"
    else printf 'tmpfs\t/dev/shm\ttmpfs\tdefaults,%s\t0 0\n' "$shm" >>/etc/fstab; step "/dev/shm added to /etc/fstab"; fi
    BL_EXTRA+=("mount -o remount,suid,dev,exec /dev/shm 2>/dev/null")
  fi
  [ "$HAS_SYSTEMD" = 1 ] && BL_EXTRA+=("systemctl daemon-reload")
  bl_write_rollback

  if command -v findmnt >/dev/null; then
    errs=$(findmnt --verify --tab-file /etc/fstab 2>&1 | grep -F '[E]')
    if [ -n "$errs" ]; then
      err "/etc/fstab check failed, restoring it:"; note "findmnt --verify" "$errs"
      bash "$BACKUP_DIR/rollback.sh" >/dev/null 2>&1; return
    fi
    step "/etc/fstab verified ${C_DIM}(findmnt --verify)${C_0}"
  fi
  [ "$HAS_SYSTEMD" = 1 ] && systemctl daemon-reload
  if [[ " $sel " == *" 3 "* || " $sel " == *" 4 "* ]]; then
    if mount -o "remount,$shm" /dev/shm 2>/dev/null; then ok "/dev/shm now: ${C_DIM}$(mount_opts /dev/shm)${C_0}"
    else warn "Remount of /dev/shm failed; the options apply after a reboot."; fi
  fi
  log_action "baseline tmpdirs sel=\"$sel\" backup=$BACKUP_DIR"
  [[ " $sel " == *" 1 "* || " $sel " == *" 2 "* ]] &&
    note "Reboot needed" "$(printf '/tmp and /var/tmp get their new mount options after a reboot.\nAfter the reboot check:\n  %sfindmnt /tmp%s and %sfindmnt /var/tmp%s\n  that you can still log in and monitoring is UP\n\nUndo: %sbash %s/rollback.sh%s, then reboot.' \
      "$C_C" "$C_0" "$C_C" "$C_0" "$C_C" "$BACKUP_DIR" "$C_0")"
  return 0
}

# ---------------------------------------------------------------- 4. sticky bit
_sticky_find() {
  df --local -P 2>/dev/null | awk 'NR>1 {print $6}' | while IFS= read -r m; do
    find "$m" -xdev -type d \( -perm -0002 -a ! -perm -1000 \) 2>/dev/null
  done | sort -u
}
bl_sticky() {
  local list n d
  spin "Searching world-writable directories without the sticky bit" _sticky_find
  list=$SPIN_LOG
  if [ -z "$list" ]; then ok "All world-writable directories already have the sticky bit"; return; fi
  n=$(printf '%s\n' "$list" | wc -l | tr -d ' ')
  note "Missing sticky bit ($n)" "$(printf '%s\n' "$list" | head -n 15)$([ "$n" -gt 15 ] && printf '\n%s... and %s more%s' "$C_DIM" $((n - 15)) "$C_0")"
  confirm "Add the sticky bit (chmod a+t) to these directories?" Y || return
  bl_begin
  printf '%s\n' "$list" >"$BACKUP_DIR/sticky-dirs.txt"
  BL_EXTRA+=("while IFS= read -r d; do chmod a-t \"\$d\"; done < '$BACKUP_DIR/sticky-dirs.txt'")
  while IFS= read -r d; do chmod a+t "$d"; done <<<"$list"
  bl_write_rollback
  ok "Sticky bit added to $n director$([ "$n" = 1 ] && echo y || echo ies)"
  log_action "baseline sticky bit on $n dirs backup=$BACKUP_DIR"
}

# ---------------------------------------------------------------- 5. login banner
banner_is_default() { # file: empty, missing or the distro default text
  [ -s "$1" ] || return 0
  grep -qE '\\[SrnlmvO]|Ubuntu|Debian|Kernel|Red Hat|Rocky|AlmaLinux|CentOS|Fedora|openSUSE|SUSE|Arch Linux|Welcome to Alpine' "$1"
}
ssh_dropin_set() { # key value -> sets one global option in our sshd drop-in
  local k=$1 v=$2 tmp
  mkdir -p "$SSHD_DIR"
  if [ -f "$SSHD_DROPIN" ]; then
    tmp=$(mktemp)
    awk -v k="$k" -v v="$v" 'tolower($1)==tolower(k) { if (!d) print k " " v; d=1; next } { print } END { if (!d) print k " " v }' \
      "$SSHD_DROPIN" >"$tmp" && cat "$tmp" >"$SSHD_DROPIN"
    rm -f "$tmp"
  else
    printf '# Created by linux-access-setup on %s\n%s %s\n' "$(date '+%F %T')" "$k" "$v" >"$SSHD_DROPIN"
  fi
  chmod 600 "$SSHD_DROPIN"
}
bl_banner() {
  local c text="" line n f sel ssh=0 eff_b="" t
  local -a opts=("Standard warning|short 'authorized use only' text" \
                 "Load from a file|e.g. your company's official banner (.txt)" \
                 "Type it line by line|finish with an empty line")
  banner_is_default /etc/issue.net || opts=("Keep current /etc/issue.net text|$(head -n1 /etc/issue.net | cut -c1-50)" "${opts[@]}")
  c=$(choose "Banner text" 1 "${opts[@]}") || return
  [ ${#opts[@]} = 4 ] && c=$((c - 1))
  case $c in
    0) text=$(cat /etc/issue.net) ;;
    1) text=$BANNER_STD ;;
    2) while :; do
         f=$(ask "Path to the banner text file")
         [ -r "$f" ] && [ -s "$f" ] && break
         warn "Cannot read '$f'."
       done
       text=$(tr -d '\r' <"$f") ;;
    3) n=1
       while :; do
         line=$(ask "Line $n ${C_DIM}(empty = done)${C_0}")
         [ -z "$line" ] && [ $n -gt 1 ] && break
         [ -z "$line" ] && continue
         text+="${text:+$'\n'}$line"; n=$((n + 1))
       done ;;
  esac
  sel=$(mchoose "Show it in" "1 2" \
        "/etc/issue|local console, before login" \
        "/etc/issue.net|before SSH login") || return
  [ -n "$sel" ] || return
  if [[ " $sel " == *" 2 "* ]] && [ -n "$(sshd_bin 2>/dev/null)" ]; then
    SSHD=$(sshd_bin); eff_b=$(sshd_effective | awk '$1=="banner"{print $2}')
    if [ "$eff_b" != /etc/issue.net ]; then
      confirm "Show it before SSH login too? (Banner /etc/issue.net in sshd, then reload)" Y && ssh=1
    fi
  fi
  note "Preview: banner" "$(printf '%s\n' "$text" | head -n 20 | cut -c1-90)$([ "$(printf '%s\n' "$text" | wc -l)" -gt 20 ] && printf '\n%s...%s' "$C_DIM" "$C_0")"
  confirm "Apply?" Y || { step "Cancelled, nothing was changed"; return; }

  bl_begin
  for t in /etc/issue /etc/issue.net; do
    case $t in /etc/issue) [[ " $sel " == *" 1 "* ]] || continue ;; *) [[ " $sel " == *" 2 "* ]] || continue ;; esac
    backup_file "$t"
    rm -f "$t"      # a symlink to a vendor file is replaced by a regular file
    if [ "$t" = /etc/issue ]; then printf '%s\n' "$text" | sed 's/\\/\\\\/g' >"$t"   # agetty expands \x escapes
    else printf '%s\n' "$text" >"$t"; fi
    chown root:root "$t"; chmod 644 "$t"
    step "Written ${C_DIM}$t${C_0} (root:root 644)"
  done
  if [ $ssh = 1 ]; then
    if [ -f "$SSHD_MAIN" ] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$SSHD_MAIN"; then
      warn "sshd_config has no Include for $SSHD_DIR; use 'Harden SSH' > Login banner instead."
    else
      backup_file "$SSHD_DROPIN"
      ssh_dropin_set Banner /etc/issue.net
      if spin "Validating with sshd -t" "$SSHD" -t; then
        spin "Reloading sshd" sshd_restart && ok "SSH shows the banner before login"
        BL_EXTRA+=("$(declare -f sshd_restart)" "HAS_SYSTEMD=$HAS_SYSTEMD" "sshd_restart")
      else
        bl_write_rollback; bash "$BACKUP_DIR/rollback.sh" >/dev/null 2>&1
        err "sshd rejected the change, everything restored."; return
      fi
    fi
  fi
  bl_write_rollback
  log_action "baseline banner files=\"$sel\" ssh=$ssh backup=$BACKUP_DIR"
}

# ---------------------------------------------------------------- 6. audit boot
grub_cmdline() { grep -E '^GRUB_CMDLINE_LINUX=' /etc/default/grub 2>/dev/null | tail -n1 | sed -E "s/^GRUB_CMDLINE_LINUX=//; s/^\"(.*)\"\$/\\1/; s/^'(.*)'\$/\\1/"; }
grub_regen_cmd() {
  if command -v grubby >/dev/null && [ -d /boot/loader/entries ]; then echo grubby
  elif command -v update-grub >/dev/null; then echo "update-grub"
  elif command -v grub2-mkconfig >/dev/null && [ -d /boot/grub2 ]; then echo "grub2-mkconfig -o /boot/grub2/grub.cfg"
  elif command -v grub-mkconfig >/dev/null && [ -d /boot/grub ]; then echo "grub-mkconfig -o /boot/grub/grub.cfg"
  fi
}
bl_auditboot() {
  local bl cur new regen tmp extra old_args=""
  [ -f /etc/default/grub ] || { err "/etc/default/grub not found (this system may not boot with GRUB)."; return; }
  regen=$(grub_regen_cmd)
  [ -n "$regen" ] || { err "No GRUB tool found (update-grub, grub2-mkconfig, grubby)."; return; }
  bl=$(ask "audit_backlog_limit" "$BL_BACKLOG")
  [[ $bl =~ ^[0-9]+$ ]] || { warn "Invalid number."; return; }
  cur=$(grub_cmdline)
  new=$(printf '%s' "$cur" | sed -E 's/(^|[[:space:]])audit=[^[:space:]]*//g; s/(^|[[:space:]])audit_backlog_limit=[^[:space:]]*//g' | xargs)
  new="${new:+$new }audit=1 audit_backlog_limit=$bl"
  extra=$(grep -lE '^GRUB_CMDLINE_LINUX=' /etc/default/grub.d/*.cfg 2>/dev/null | xargs)
  note "Preview: audit boot" "$(printf '%s# /etc/default/grub%s\nbefore  GRUB_CMDLINE_LINUX="%s"\nafter   GRUB_CMDLINE_LINUX="%s"\n\nthen:   %s\nreboot needed; check with: cat /proc/cmdline' \
    "$C_DIM" "$C_0" "$cur" "$new" "$([ "$regen" = grubby ] && echo "grubby --update-kernel=ALL --args=\"audit=1 audit_backlog_limit=$bl\"" || echo "$regen")")"
  [ -n "$extra" ] && warn "GRUB_CMDLINE_LINUX is also set in: $extra (it may override /etc/default/grub)."
  command -v auditctl >/dev/null || info "auditd is not installed yet: enable it in 'Set up groups & sudo'."
  confirm "Apply?" Y || { step "Cancelled, nothing was changed"; return; }

  bl_begin
  backup_file /etc/default/grub
  tmp=$(mktemp)
  # one single GRUB_CMDLINE_LINUX line (a second line would override the first)
  awk -v nl="GRUB_CMDLINE_LINUX=\"$new\"" '/^GRUB_CMDLINE_LINUX=/ { if (!d) print nl; d=1; next } { print } END { if (!d) print nl }' \
    /etc/default/grub >"$tmp" && cat "$tmp" >/etc/default/grub
  rm -f "$tmp"
  step "Written ${C_DIM}/etc/default/grub${C_0}"
  if [ "$regen" = grubby ]; then
    grep -qw 'audit=1' /proc/cmdline 2>/dev/null && old_args=1
    spin "Updating boot entries (grubby)" grubby --update-kernel=ALL --args="audit=1 audit_backlog_limit=$bl" ||
      { bl_write_rollback; bash "$BACKUP_DIR/rollback.sh" >/dev/null 2>&1; err "grubby failed, restored."; return; }
    [ -z "$old_args" ] && BL_EXTRA+=("grubby --update-kernel=ALL --remove-args='audit audit_backlog_limit'")
  else
    # shellcheck disable=SC2086
    spin "Regenerating GRUB config ($regen)" $regen ||
      { bl_write_rollback; bash "$BACKUP_DIR/rollback.sh" >/dev/null 2>&1; err "GRUB regeneration failed, /etc/default/grub restored."; return; }
    BL_EXTRA+=("$regen")
  fi
  bl_write_rollback
  ok "Audit boot configured ${C_DIM}(active after the next reboot)${C_0}"
  log_action "baseline audit boot backlog=$bl backup=$BACKUP_DIR"
}

# ---------------------------------------------------------------- 7. compliance check
bl_row() { # PASS|WARN|FAIL|INFO check details
  local c sym
  case $1 in
    PASS) c=$C_G; sym=$S_TICK; BLP=$((BLP + 1)) ;;
    WARN) c=$C_Y; sym=$S_WARN; BLW=$((BLW + 1)); REV_WARN+=("Baseline: $2 - $3") ;;
    FAIL) c=$C_R; sym=$S_ERR;  BLF=$((BLF + 1)); REV_WARN+=("Baseline FAIL: $2 - $3") ;;
    *)    c=$C_B; sym=$S_DOT ;;
  esac
  printf '%s  %s%s %-4s%s  %-24s %s\n' "$PB" "$c" "$sym" "$1" "$C_0" "$2" "$3"
}
_opts_missing() { # "opts" want... -> missing ones
  local o=",$1," w out=""
  shift
  for w in "$@"; do [[ $o == *",$w,"* ]] || out+="$w "; done
  printf '%s' "${out% }"
}
_se() { printf '%s\n' "$BL_SE" | awk -v k="$1" '$1==k {print $2; exit}'; }

bl_compliance() {
  local m d u l r miss o f st n v BL_SE=""
  BLP=0 BLW=0 BLF=0
  section "Baseline compliance ${C_DIM}(Ubuntu 22.04 hardening baseline)${C_0}"
  printf '%s  %s%-10s %-24s %s%s\n' "$PB" "$C_DIM" RESULT CHECK DETAILS "$C_0"

  # --- passwords
  m=$(pwq_get minlen); d=$(pwq_get dcredit); u=$(pwq_get ucredit); l=$(pwq_get lcredit)
  if pam_has password 'pam_pwquality'; then
    if [ "${m:-0}" -ge "$BL_MINLEN" ] 2>/dev/null; then bl_row PASS "Password length" "minlen=$m"
    else bl_row FAIL "Password length" "minlen=${m:-default 8}, baseline $BL_MINLEN"; fi
    miss=""
    [ "${d:-0}" -le -1 ] 2>/dev/null || miss+="digit "
    [ "${u:-0}" -le -1 ] 2>/dev/null || miss+="uppercase "
    [ "${l:-0}" -le -1 ] 2>/dev/null || miss+="lowercase "
    if [ -z "$miss" ]; then bl_row PASS "Password complexity" "digit, uppercase and lowercase required"
    else bl_row FAIL "Password complexity" "not required: ${miss% }"; fi
  else
    bl_row FAIL "Password quality" "pam_pwquality is not in the PAM password stack"
  fi
  r=""
  if pam_has password 'pam_pwhistory'; then
    r=$(pam_line password 'pam_pwhistory' | grep -oE 'remember=[0-9]+' | cut -d= -f2)
    [ -n "$r" ] || r=$(get_kv /etc/security/pwhistory.conf remember); r=${r:-10}
  elif pam_has password 'pam_unix\.so.*remember='; then
    r=$(pam_line password 'pam_unix\.so.*remember=' | grep -oE 'remember=[0-9]+' | cut -d= -f2)
  fi
  if [ -z "$r" ]; then bl_row FAIL "Password history" "no pam_pwhistory / pam_unix remember="
  elif [ "$r" -ge "$BL_REMEMBER" ]; then bl_row PASS "Password history" "remember=$r"
  else bl_row FAIL "Password history" "remember=$r, baseline $BL_REMEMBER"; fi
  pam_has password 'pam_permit\.so.*remember=' && bl_row WARN "Password history" "remember= on pam_permit.so has no effect"

  # --- lockout
  if pam_has auth 'pam_faillock' && pam_has account 'pam_faillock'; then
    d=$(get_kv /etc/security/faillock.conf deny); u=$(get_kv /etc/security/faillock.conf unlock_time)
    d=${d:-3}; u=${u:-600}
    if [ "$d" -le "$BL_DENY" ] 2>/dev/null; then bl_row PASS "Account lockout" "deny=$d unlock_time=$u"
    else bl_row WARN "Account lockout" "deny=$d (baseline $BL_DENY) unlock_time=$u"; fi
  else
    bl_row FAIL "Account lockout" "pam_faillock is not in the auth + account stack"
  fi
  pam_has auth 'pam_unix\.so.*nullok' && bl_row INFO "pam_unix nullok" "accounts with an EMPTY password could log in"

  # --- SSH
  SSHD=$(sshd_bin 2>/dev/null) || SSHD=""
  if [ -n "$SSHD" ]; then
    BL_SE=$(sshd_effective)
    v=$(_se permitrootlogin)
    if [ "$v" = no ]; then bl_row PASS "SSH root login" "PermitRootLogin no"; else bl_row FAIL "SSH root login" "PermitRootLogin ${v:-?}"; fi
    v=$(_se maxauthtries)
    if [ "${v:-6}" -le 3 ] 2>/dev/null; then bl_row PASS "SSH MaxAuthTries" "$v"; else bl_row FAIL "SSH MaxAuthTries" "${v:-?} (baseline 3)"; fi
    v=$(_se logingracetime); v=${v%s}
    if [ "${v:-120}" -le 30 ] 2>/dev/null && [ "${v:-0}" -gt 0 ]; then bl_row PASS "SSH LoginGraceTime" "${v}s"; else bl_row FAIL "SSH LoginGraceTime" "${v:-?}s (baseline 30)"; fi
    v=$(_se x11forwarding)
    if [ "$v" = no ]; then bl_row PASS "SSH X11Forwarding" "no"; else bl_row FAIL "SSH X11Forwarding" "${v:-?}"; fi
    v=$(_se clientaliveinterval); o=$(_se clientalivecountmax)
    if [ "${v:-0}" -gt 0 ] 2>/dev/null && [ "$v" -le 300 ] && [ "${o:-3}" -ge 1 ] && [ "${o:-3}" -le 2 ]; then
      bl_row PASS "SSH idle timeout" "ClientAlive $v x $o"
    else bl_row FAIL "SSH idle timeout" "ClientAliveInterval ${v:-0}, CountMax ${o:-3} (baseline 300 x 2)"; fi
    v=$(_se banner)
    if [ -n "$v" ] && [ "$v" != none ]; then bl_row PASS "SSH banner" "$v"; else bl_row FAIL "SSH banner" "no Banner"; fi
    if [ -e "$SSHD_MAIN" ]; then
      st=$(stat -L -c '%U %a' "$SSHD_MAIN" 2>/dev/null)
      if [ "${st%% *}" = root ] && [ $(( 8#${st##* } & 8#077 )) -eq 0 ]; then bl_row PASS "sshd_config permissions" "$st"
      else bl_row FAIL "sshd_config permissions" "$st (baseline: root, og-rwx)"; fi
    fi
  else
    bl_row INFO "SSH" "sshd not installed"
  fi

  # --- audit
  if svc_active auditd; then bl_row PASS "auditd" "active"; else bl_row FAIL "auditd" "not active"; fi
  if grep -qw 'audit=1' /proc/cmdline 2>/dev/null; then
    bl_row PASS "Audit boot" "audit=1 $(grep -oE 'audit_backlog_limit=[0-9]+' /proc/cmdline)"
  elif grub_cmdline | grep -qw 'audit=1'; then bl_row WARN "Audit boot" "configured in GRUB, needs a reboot"
  else bl_row FAIL "Audit boot" "audit=1 not on the kernel command line"; fi

  # --- temporary directories
  if is_mountpoint /tmp; then
    miss=$(_opts_missing "$(mount_opts /tmp)" nosuid nodev noexec)
    if [ -z "$miss" ]; then bl_row PASS "/tmp mount" "nosuid,nodev,noexec"; else bl_row FAIL "/tmp mount" "missing: $miss"; fi
  elif systemctl is-enabled tmp.mount 2>/dev/null | grep -q enabled || awk '$1 !~ /^#/ && $2=="/tmp" {f=1} END {exit !f}' /etc/fstab 2>/dev/null; then
    bl_row WARN "/tmp mount" "configured, needs a reboot"
  else bl_row FAIL "/tmp mount" "/tmp is not a separate mount"; fi
  if is_mountpoint /var/tmp; then
    miss=$(_opts_missing "$(mount_opts /var/tmp)" nosuid nodev noexec)
    if [ -z "$miss" ]; then bl_row PASS "/var/tmp mount" "nosuid,nodev,noexec"; else bl_row WARN "/var/tmp mount" "missing: $miss"; fi
  else bl_row INFO "/var/tmp mount" "not a separate mount"; fi
  if is_mountpoint /dev/shm; then
    o=$(mount_opts /dev/shm); miss=$(_opts_missing "$o" nosuid nodev)
    if [ -z "$miss" ]; then bl_row PASS "/dev/shm mount" "nosuid,nodev$([[ ",$o," == *",noexec,"* ]] && echo ',noexec')"
    else bl_row FAIL "/dev/shm mount" "missing: $miss"; fi
  fi
  n=$(_sticky_find | grep -c .)
  if [ "$n" = 0 ]; then bl_row PASS "Sticky bit" "all world-writable directories"
  else bl_row FAIL "Sticky bit" "$n world-writable director$([ "$n" = 1 ] && echo y || echo ies) without it"; fi

  # --- banner
  for f in /etc/issue /etc/issue.net; do
    if banner_is_default "$f"; then bl_row FAIL "Banner $f" "empty or distro default text"; continue; fi
    st=$(stat -L -c '%U %a' "$f" 2>/dev/null)
    if [ "${st%% *}" = root ] && [ $(( 8#${st##* } & 8#133 )) -eq 0 ]; then bl_row PASS "Banner $f" "custom text, $st"
    else bl_row FAIL "Banner $f" "permissions $st (baseline: root, u-x,go-wx)"; fi
  done

  # --- fail2ban
  if command -v fail2ban-client >/dev/null && svc_active fail2ban && fail2ban-client status sshd >/dev/null 2>&1; then
    bl_row PASS "Fail2ban" "sshd jail active"
  else bl_row WARN "Fail2ban" "not active (optional when SSH only comes from a bastion with keys)"; fi

  printf '%s\n%s  %s%s %s PASS%s   %s%s %s WARN%s   %s%s %s FAIL%s\n' "$PB" "$PB" \
    "$C_G" "$S_TICK" "$BLP" "$C_0" "$C_Y" "$S_WARN" "$BLW" "$C_0" "$C_R" "$S_ERR" "$BLF" "$C_0"
  return 0
}

# ---------------------------------------------------------------- menu
_bl_hint_pw() {
  if pam_has password 'pam_pwquality'; then printf 'minlen=%s' "$(pwq_get minlen | grep . || echo 8)"; else printf 'not active'; fi
  if pam_has password 'pam_pwhistory|pam_unix\.so.*remember='; then printf ', history on'; else printf ', no history'; fi
}
_bl_hint_lock() {
  if pam_has auth 'pam_faillock'; then printf 'on, deny=%s' "$(get_kv /etc/security/faillock.conf deny | grep . || echo 3)"; else printf 'off'; fi
}
_bl_hint_tmp() {
  if is_mountpoint /tmp && [[ ",$(mount_opts /tmp)," == *",noexec,"* ]]; then printf '/tmp noexec'; else printf '/tmp exec allowed'; fi
}
_bl_hint_banner() { if banner_is_default /etc/issue.net; then printf 'default'; else printf 'custom'; fi; }
_bl_hint_audit() {
  if grep -qw 'audit=1' /proc/cmdline 2>/dev/null; then printf 'on'
  elif grub_cmdline | grep -qw 'audit=1'; then printf 'after next reboot'
  else printf 'off'; fi
}

baseline_menu() {
  local c
  note "Before you start" "$(printf '1. Take a %sVM snapshot%s (asset owner).\n2. Keep a %ssecond SSH session%s open as a fallback.\n3. Every module shows a preview and saves a rollback script\n   in %s/<date-time>/rollback.sh.\n\nReference: docs/BASELINE.md in the project repository.' \
    "$C_BOLD" "$C_0" "$C_BOLD" "$C_0" "$BACKUP_ROOT")"
  while :; do
    c=$(choose "System baseline" 1 \
        "Password policy|pwquality + history · now: $(_bl_hint_pw)" \
        "Account lockout|faillock · now: $(_bl_hint_lock)" \
        "Temporary directories|/tmp, /var/tmp, /dev/shm · now: $(_bl_hint_tmp)" \
        "Sticky bit|world-writable directories" \
        "Login banner|/etc/issue, /etc/issue.net · now: $(_bl_hint_banner)" \
        "Audit boot|audit=1 on the kernel command line · now: $(_bl_hint_audit)" \
        "Compliance check|read-only PASS / WARN / FAIL table" \
        "Back|return to the main menu") || return
    case $c in
      1) bl_password ;;
      2) bl_lockout ;;
      3) bl_tmpdirs ;;
      4) bl_sticky ;;
      5) bl_banner ;;
      6) bl_auditboot ;;
      7) REV_CRIT=(); REV_WARN=()
         spin "Checking the baseline" bl_compliance
         printf '%s\n' "$SPIN_LOG" ;;
      8) return ;;
    esac
  done
}

# =============================================================================
#  HELP
# =============================================================================
HELP_TOPICS=(
  "Review configuration|read-only health check"
  "Set up groups & sudo|role groups, names, sudo policy"
  "Manage groups|custom groups and their permissions"
  "Add human user|one account per person"
  "Add agent user|non-human, key-only"
  "Add SSH key to a user|authorized_keys"
  "Harden SSH|sshd settings, port, crypto, banner"
  "System baseline|password, lockout, /tmp, banner, audit"
  "Access summary|who has access, who is idle"
  "Disable user|reversible lock"
  "Re-enable user|undo a disable"
  "Delete user|permanent removal"
  "Files, logs & backups|where everything is stored"
  "Keys & options|navigation, CLI flags, environment"
)

help_body() {
  local h=$C_C d=$C_DIM b=$C_BOLD z=$C_0 me
  me=$SELF_CMD; [[ $me == *curl* ]] && me="sudo bash linux-access-setup.sh"   # keep the help boxes narrow
  case $1 in
    1) cat <<EOF
Scans the current configuration and reports problems.
${b}Nothing is changed${z}, so it is safe to run first on any server.

${h}SSH${z}       effective value of each setting and the file:line it
          comes from, file read order, duplicate settings that
          are ignored, Match blocks, agent password check
${h}sudo${z}      every rule (file:line), NOPASSWD, session recording,
          which users can actually run sudo
${h}Users${z}     UID 0 accounts, empty passwords, password status,
          SSH keys, expiry, last login, bad ~/.ssh permissions
${h}Services${z}  fail2ban, auditd, firewall, SELinux / AppArmor
${h}Sessions${z}  who is logged in, recent and failed logins

Ends with a ${b}Findings${z} box (${C_R}${S_ERR} critical${z} / ${C_Y}${S_WARN} warning${z}).
The report can be saved to a file.
Non-interactive: ${h}$me --review [file]${z}
EOF
    ;;
    2) cat <<EOF
Prepares group-based access so every person keeps their own,
auditable account. You can keep the default names or choose
your own (saved for the next runs).

${h}Groups${z}    ${b}$ADMIN_GROUP${z}  humans with SSH + sudo
          ${b}$SSHONLY_GROUP${z}  humans with SSH only
          ${b}$AGENT_GROUP${z}    non-human / agent accounts
${h}sudo${z}      policy per group: password required or NOPASSWD
          (agents: full NOPASSWD or no sudo at all)
${h}Audit${z}     records every sudo session (replay with sudoreplay)
          and writes sudo logs to a file
${h}auditd${z}    optional: logs every command by the real login user,
          even after 'sudo su'

Every sudoers file is validated with visudo before it is used.
It also offers to add your own user to ${b}$ADMIN_GROUP${z}, which you
need before enabling AllowGroups in Harden SSH.
EOF
    ;;
    3) cat <<EOF
Create your own groups, each with its own permissions.
Members inherit everything from the group.

${h}Type${z}      Human (people) or Agent (non-human accounts)
${h}SSH${z}       allowed / not allowed  (pre-selected in AllowGroups)
          login: key or password / key only
          forwarding: allowed / disabled
${h}sudo${z}      no sudo
          all commands, with the user's password
          all commands, no password
          specific commands only, e.g.
            /usr/bin/systemctl, /usr/bin/journalctl
          do not manage (leave existing sudoers alone)
${h}Record${z}    sudo session recording on / off

sudo rules go to /etc/sudoers.d/30-<group> (checked with visudo).
SSH rules (key only, forwarding) are written by ${b}Harden SSH${z}.
Removing a group never deletes its users.
Saved in $GROUPS_FILE
EOF
    ;;
    4) cat <<EOF
Creates an account for one person.

${h}Asks for${z}  username, full name / team (stored for auditing)
${h}Group${z}     any human group (role or custom), or no group
${h}Password${z}  type it now, generate a temporary one (shown once),
          or none (SSH key only)
          optional: force a password change at first login
${h}SSH key${z}   optional, picked from the list or pasted

${d}Tip: never share accounts. One account per person is what
makes sudo logs and audit trails meaningful.${z}
EOF
    ;;
    5) cat <<EOF
Creates an account for an automation / AI agent / service.

${h}Group${z}     ${b}$AGENT_GROUP${z} or another agent group (asked if there are several)
${h}Password${z}  none: the account can only log in with a key
${h}SSH key${z}   required; optional restrictions:
          from="IP/CIDR"  key only works from those addresses
          no forwarding   no port / agent / X11 forwarding
${h}Owner${z}     the person responsible is stored in the comment
${h}Expiry${z}    optional date after which the account stops working

${d}Tip: give each agent its own account and key, so its actions
can be told apart from humans in the logs.${z}
EOF
    ;;
    6) cat <<EOF
Adds a public key to an existing user's ~/.ssh/authorized_keys.

1. Pick the user from the list
2. Pick a .pub file found on the server, paste a key,
   or give a path to a .pub file
3. For agents: optional from=IP and no-forwarding restrictions

The key is validated with ssh-keygen, duplicates are skipped,
and permissions are fixed (~/.ssh 700, authorized_keys 600,
SELinux context restored when needed).
EOF
    ;;
    7) cat <<EOF
Tightens the SSH server step by step. You choose each option:

${h}1${z} root login           ${h}4${z} who may SSH (AllowGroups)
${h}2${z} password vs key      ${h}5${z} MaxAuthTries, LoginGraceTime
${h}3${z} per-group rules      ${h}6${z} X11, idle timeout, fail2ban
${h}7${z} advanced (optional):
    verbose logging    LogLevel VERBOSE, logs which key was used
    SSH port           SELinux label, firewalld / ufw, ssh.socket
    modern crypto      only strong KEX / ciphers / MACs
    login banner       $SSHD_BANNER or /etc/issue.net (baseline)
    connection limits  MaxSessions, MaxStartups
    users              AllowUsers / DenyUsers

${h}Writes${z}    $SSHD_DROPIN
          (read first, so it wins over e.g. 50-cloud-init.conf)
          Match blocks go to the end of $SSHD_MAIN

${b}Safety${z}
  ${S_DOT} warns if your own user would be locked out
  ${S_DOT} shows a preview and asks before changing anything
  ${S_DOT} validates with 'sshd -t', restores on error
  ${S_DOT} after reload: ${b}auto-rollback in ${ROLLBACK_SECONDS}s${z} unless you confirm
    that a NEW login works (also if your connection drops)
EOF
    ;;
    8) cat <<EOF
Applies a simple Ubuntu 22.04 hardening baseline, one module at a time.
Each module shows a preview, keeps a backup and writes a rollback
script to $BACKUP_ROOT/<date-time>/rollback.sh.

${h}Password policy${z}   pwquality minlen ${BL_MINLEN}, digit + upper + lower,
                  history: last ${BL_REMEMBER} passwords cannot be reused
${h}Account lockout${z}   faillock: lock after ${BL_DENY} failures for ${BL_UNLOCK}s
${h}Temp directories${z}  /tmp nosuid,nodev,noexec (tmp.mount), /var/tmp
                  bound to /tmp, /dev/shm nosuid,nodev(,noexec)
${h}Sticky bit${z}        on every world-writable directory
${h}Login banner${z}      /etc/issue + /etc/issue.net (root, 644),
                  optionally shown before SSH login
${h}Audit boot${z}        audit=1 audit_backlog_limit=${BL_BACKLOG} in GRUB
${h}Compliance check${z}  read-only PASS / WARN / FAIL table
                  (also part of Review > Everything)

${b}PAM${z}  Debian/Ubuntu: pam-auth-update profiles (no manual edits
     of common-*). RHEL family: authselect features.
${b}Safety${z}
  ${S_DOT} take a VM snapshot first, keep a second session open
  ${S_DOT} PAM modules: ${b}auto-rollback in ${ROLLBACK_SECONDS}s${z} unless you confirm
    that a NEW login and sudo still work
  ${S_DOT} /tmp, /var/tmp and audit boot need a reboot
  ${S_DOT} noexec on /tmp can break installers, Java and agents
EOF
    ;;
    9) cat <<EOF
A quick overview of who has access.

${h}Groups${z}    members of $ADMIN_GROUP / $SSHONLY_GROUP / $AGENT_GROUP
${h}Users${z}     status (active, pw-lock, expired), groups, shell,
          description
${h}Now${z}       users logged in right now
${h}Idle${z}      users who have not logged in for N days
          (candidates to disable or delete)

Also lists where to find SSH, sudo and audit logs.
EOF
    ;;
    10) cat <<EOF
Blocks a user ${b}without deleting anything${z}. Fully reversible.

  ${S_DOT} ends the user's running sessions and processes
  ${S_DOT} locks the password and expires the account
    (this blocks SSH key logins too)
  ${S_DOT} removes the user from the access groups
    (remembered, so they can be restored later)

Home directory, files and cron jobs are kept.
${d}Tip: disable first, delete after ~30 days if nobody complains.${z}
EOF
    ;;
    11) cat <<EOF
Undoes 'Disable user'.

  ${S_DOT} unlocks the password and removes the expiry date
  ${S_DOT} puts the user back into the groups it had before

Only users disabled earlier (or expired) are listed.
EOF
    ;;
    12) cat <<EOF
Removes a user ${b}permanently${z}.

  ${S_DOT} shows the user's cron jobs
  ${S_DOT} optional: lists files owned by the user outside home
  ${S_DOT} asks you to type the username again to confirm
  ${S_DOT} backs up the home directory to
    $BACKUP_ROOT/deleted-users/
  ${S_DOT} ends sessions, removes cron jobs, runs userdel -r

You cannot delete the account you are using right now.
EOF
    ;;
    13) cat <<EOF
${h}Script log${z}      $LOG_FILE
                every change, with who ran it
${h}Backups${z}         $BACKUP_ROOT/<date-time>/
                copies of changed files + rollback.sh
${h}State${z}           $STATE_DIR
                group registry, saved group names, disabled users
${h}sudo log${z}        /var/log/sudo.log, /var/log/sudo-agents.log
${h}sudo replay${z}     sudoreplay -l user <name>
${h}auditd${z}          ausearch -k user_cmd -ua <user> -i
${h}SSH logins${z}      ${AUTH_LOG:-/var/log/secure or journalctl}

${h}Manual rollback${z} of an SSH or baseline change:
  bash $BACKUP_ROOT/<date-time>/rollback.sh
EOF
    ;;
    14) cat <<EOF
${h}Lists${z}          ${HINT_SEL}, 1-9 jump
${h}Multi-select${z}   ${HINT_MULTI}
${h}Yes / No${z}       ${HINT_CONF}
${h}Anywhere${z}       Ctrl+C quits safely

${h}Command line${z}
  $me
      interactive
  $me --review
      read-only report
  $me --review FILE
      also save the report
  ... --help / --version
      usage, version

${h}Environment${z}
  ADMIN_GROUP / SSHONLY_GROUP / AGENT_GROUP   rename groups
  NO_COLOR=1  no colors        ASCII=1  plain ASCII symbols
  BL_MINLEN BL_REMEMBER BL_DENY BL_UNLOCK BL_BACKLOG  baseline defaults
EOF
    ;;
  esac
}

help_menu() {
  local c n=${#HELP_TOPICS[@]} last=1
  while :; do
    c=$(choose "Help: what would you like to know about?" "$last" "${HELP_TOPICS[@]}" "Back|return to the main menu") || return
    [ "$c" -gt "$n" ] && return
    last=$c
    note "${HELP_TOPICS[c - 1]%%|*}" "$(help_body "$c")"
  done
}

# =============================================================================
#  MAIN
# =============================================================================
system_note() {
  note "System" "$(printf '%shost%s     %s\n%sdistro%s   %s\n%sfamily%s   %s · %s\n%sgroups%s   admin=%s%s%s  ssh-only=%s%s%s  agent=%s%s%s' \
    "$C_DIM" "$C_0" "$(hostname 2>/dev/null || cat /etc/hostname)" \
    "$C_DIM" "$C_0" "$OS_NAME" \
    "$C_DIM" "$C_0" "$FAMILY" "$([ "$HAS_SYSTEMD" = 1 ] && echo systemd || echo openrc/sysv)" \
    "$C_DIM" "$C_0" "$C_C" "$ADMIN_GROUP" "$C_0" "$C_C" "$SSHONLY_GROUP" "$C_0" "$C_C" "$AGENT_GROUP" "$C_0")"
}

main_menu() {
  local c
  while :; do
    c=$(choose "What would you like to do?" 1 \
        "Review configuration|read-only · recommended first" \
        "Set up groups & sudo|role groups & names, sudo policy, auditd" \
        "Manage groups|custom groups with their own SSH / sudo permissions" \
        "Add human user|pick any human group" \
        "Add agent user|non-human, key-only" \
        "Add SSH key to a user" \
        "Harden SSH|login rules, port, crypto, banner · auto-rollback" \
        "System baseline|password policy, lockout, /tmp, banner, audit boot" \
        "Access summary|members, status, sessions, inactive users" \
        "Disable user|reversible" \
        "Re-enable user" \
        "Delete user|permanent, home is backed up" \
        "Help|what each feature does" \
        "Exit") || break
    case $c in
      1) review_menu ;;
      2) setup_groups ;;
      3) manage_groups ;;
      4) add_user human ;;
      5) add_user agent ;;
      6) add_key_existing ;;
      7) ssh_hardening ;;
      8) baseline_menu ;;
      9) show_audit ;;
      10) disable_user ;;
      11) enable_user ;;
      12) delete_user ;;
      13) help_menu ;;
      14) break ;;
    esac
  done
  outro "All set. Every action is logged to ${C_C}$LOG_FILE${C_0}"
}

usage() {
  cat <<EOF
linux-access-setup $VERSION
Interactive management of groups & users (human / agent), sudo + auditing,
SSH hardening and a system baseline - Clack-style terminal UI, pure bash.

One-liner (no download, no git clone):
  sudo bash -c "\$(curl -fsSL $RAW_URL)"
  sudo bash -c "\$(curl -fsSL $RAW_URL)" -- --review

From a file:
  sudo bash linux-access-setup.sh                 interactive
  sudo bash linux-access-setup.sh --review        read-only report
  sudo bash linux-access-setup.sh --review FILE   also save it to FILE
  bash linux-access-setup.sh --help | --version

Environment:
  ADMIN_GROUP / SSHONLY_GROUP / AGENT_GROUP   override group names
  BL_MINLEN BL_REMEMBER BL_DENY BL_UNLOCK BL_BACKLOG   baseline defaults
  NO_COLOR=1  no colors     ASCII=1  plain ASCII symbols

Project: $REPO_URL
EOF
}

case "${1:-}" in
  -h|--help)
    usage; exit 0 ;;
  -v|--version)
    echo "linux-access-setup $VERSION"; exit 0 ;;
  --review)
    # Non-interactive mode: read-only, installs/changes nothing.
    [ "$(id -u)" -eq 0 ] || { intro "linux-access-setup"; die "Run as root, e.g.: $SELF_CMD --review"; }
    detect_os
    intro "linux-access-setup · review"
    system_note
    spin "Scanning configuration" review_run all
    printf '%s\n' "$SPIN_LOG"
    if [ -n "${2:-}" ]; then
      {
        printf 'ACCESS CONFIGURATION REVIEW  host=%s  distro=%s  time=%s\n' "$(hostname 2>/dev/null)" "$OS_NAME" "$(date '+%F %T')"
        printf '%s\n' "$SPIN_LOG" | strip_ansi
      } >"$2" && chmod 600 "$2" && ok "Report saved ${C_DIM}$2${C_0}"
    fi
    outro "Review complete"
    exit 0 ;;
esac

intro "linux-access-setup"
detect_os
check_prereqs
system_note
[ "$FAMILY" = unknown ] && warn "Unknown distro; automatic package installation is not available."
main_menu
