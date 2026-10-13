# Which agent config layout this machine has, for `_chain' and its selftests.
# Sourced, never run.
#
# The detector ships with the agent config, not here, so its answer is
# asked for in this one place. A change to how it answers is then an edit to
# this file alone.
#
# A missing detector means a machine from before the detector existed, so it
# reads as the old layout. A detector that is present but gives no clean
# answer reads as broken, and every caller treats broken as a reason to run
# nothing.

# layout_mode prints old, new or broken.
layout_mode() {
  local det="$HOME/.claude/bin/layout-mode" out
  if [ ! -e "$det" ] && [ ! -L "$det" ]; then
    printf old
    return 0
  fi
  if out="$("$det" 2>/dev/null)"; then
    case "$out" in
      old|new) printf '%s' "$out"; return 0 ;;
    esac
  fi
  printf broken
}

# layout_tool NAME prints the path of the agent tool NAME in this layout. It
# fails, and says so on stderr, when the layout is broken.
layout_tool() {
  case "$(layout_mode)" in
    # layout-mode: old
    old) printf '%s' "$HOME/.claude/skills-personal/bin/$1" ;;
    new) printf '%s' "$HOME/.claude/bin/$1" ;;
    *)
      echo "layout-mode: the agent config layout is broken, so $1 is not run." >&2
      return 1
      ;;
  esac
}
