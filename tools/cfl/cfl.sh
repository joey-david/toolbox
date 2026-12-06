# Source this file in ~/.zshrc or ~/.bashrc.
# Set CFL_SCRIPT if cfl.py is stored somewhere other than ~/.config/zsh/cfl.py.

cfl() (
  local script="${CFL_SCRIPT:-$HOME/.config/zsh/cfl.py}"
  local previous_sleep
  previous_sleep=$(/usr/bin/pmset -g | /usr/bin/awk '/SleepDisabled/ {print $2}')
  [[ "$previous_sleep" == [01] ]] || return 1
  /usr/bin/sudo /usr/bin/pmset -a disablesleep 1 || return
  # Keep the sudo ticket fresh so the exit trap can restore sleep unattended.
  while /usr/bin/sudo -n -v 2>/dev/null; do /bin/sleep 60; done &
  local keepalive=$!
  trap 'kill $keepalive 2>/dev/null; /usr/bin/sudo /usr/bin/pmset -a disablesleep "$previous_sleep"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  python3 "$script" "$@"
)
