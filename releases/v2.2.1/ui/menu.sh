#!/usr/bin/env bash

# Incremental keyboard menu: arrows or j/k, Enter to select, q/Esc to go back.
# No full-screen clear/redraw is performed while moving the selection.
ui_menu_render_option() {
  local index="$1" selected="$2"
  if (( index == selected )); then
    printf '  %s› %s%s%s\n' "$UI_CYAN" "$UI_BOLD" "${UI_MENU_OPTIONS[$index]}" "$UI_RESET"
  else
    printf '    %s\n' "${UI_MENU_OPTIONS[$index]}"
  fi
}

ui_menu() {
  local title="$1"; shift
  local -a options=("$@")
  local selected=0 key seq i old_selected
  UI_RESULT=-1

  if [[ ! -t 0 || ! -t 1 ]]; then
    printf '\n%s\n' "$title"
    for i in "${!options[@]}"; do printf '  %d) %s\n' "$((i+1))" "${options[$i]}"; done
    printf '  0) Back\n'
    read -r -p "Select: " key || return 1
    [[ "$key" =~ ^[0-9]+$ ]] || return 1
    (( key == 0 )) && return 1
    (( key >= 1 && key <= ${#options[@]} )) || return 1
    UI_RESULT=$((key-1))
    return 0
  fi

  UI_MENU_OPTIONS=("${options[@]}")
  printf '\n  %s%s%s\n\n' "$UI_BOLD" "$title" "$UI_RESET"

  # Save the first option row as the repaint origin. The header and footer
  # remain untouched for the lifetime of this menu.
  printf '\033[s'
  for i in "${!options[@]}"; do ui_menu_render_option "$i" "$selected"; done
  printf '\n'
  ui_rule
  printf '  %s↑/↓ Navigate   Enter Select   q/Esc Back%s\n' "$UI_MUTED" "$UI_RESET"
  printf '\033[?25l'

  while true; do
    key=''
    IFS= read -rsn1 key || { printf '\033[?25h'; return 1; }

    case "$key" in
      $'\x1b')
        # Distinguish a lone Esc (Back) from CSI arrow-key sequences.
        seq=''
        if IFS= read -rsn1 -t 0.08 seq; then
          if [[ "$seq" == "[" ]]; then
            key=''
            IFS= read -rsn1 -t 0.08 key || key=''
            case "$key" in
              A) key="UP" ;;
              B) key="DOWN" ;;
              *) key="BACK" ;;
            esac
          else
            key="BACK"
          fi
        else
          key="BACK"
        fi
        ;;
      k|K) key="UP" ;;
      j|J) key="DOWN" ;;
      q|Q) key="BACK" ;;
      '')  key="SELECT" ;;
      *)   continue ;;
    esac

    case "$key" in
      UP)
        (( selected > 0 )) || continue
        old_selected=$selected
        selected=$((selected - 1))
        ;;
      DOWN)
        (( selected < ${#options[@]}-1 )) || continue
        old_selected=$selected
        selected=$((selected + 1))
        ;;
      SELECT)
        UI_RESULT=$selected
        printf '\033[?25h'
        return 0
        ;;
      BACK)
        printf '\033[?25h'
        return 1
        ;;
    esac

    # Repaint only the old and new option rows; never clear the screen.
    printf '\033[u\033[%dB\033[2K' "$old_selected"
    ui_menu_render_option "$old_selected" -1
    printf '\033[u\033[%dB\033[2K' "$selected"
    ui_menu_render_option "$selected" "$selected"
    printf '\033[u\033[%dB' "$(( ${#options[@]} + 3 ))"
  done
}

ui_prompt() {
  local prompt="$1" destination="$2" value
  printf '%s◇%s %s\n' "$UI_VIOLET" "$UI_RESET" "$prompt"
  read -r -p "│ " value || return 1
  printf -v "$destination" '%s' "$value"
}

ui_password_prompt() {
  local prompt="$1" destination="$2" value
  printf '%s◇%s %s\n' "$UI_VIOLET" "$UI_RESET" "$prompt"
  read -r -s -p "│ " value || return 1
  printf '\n'
  printf -v "$destination" '%s' "$value"
}

ui_confirm() {
  local prompt="$1" answer
  read -r -p "$prompt [y/N]: " answer || return 1
  [[ "$answer" =~ ^[Yy]$ ]]
}

ui_pause() {
  printf '\n'
  read -r -p "Press Enter to continue..." _ || true
}
