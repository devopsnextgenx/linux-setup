#!/bin/bash
# install-avahi-aliases.sh
# Installs a single systemd service that publishes many mDNS aliases
# (e.g. pixtor-zbox.local) pointing at this machine's IPv4 address.

set -euo pipefail

PROG=$(basename "$0")
BIN=/usr/local/bin/avahi-aliases.sh
LIST=/etc/avahi/aliases.list
UNIT=/etc/systemd/system/avahi-aliases.service
HOSTS=/etc/avahi/hosts

ACTION=install
USER_LIST=""
CLEAN_HOSTS=0

usage() {
  cat <<EOF
Usage: sudo $PROG [OPTIONS]

Installs avahi-aliases.service, one systemd unit that publishes every
name in $LIST as an mDNS alias for this host's IPv4 address.
It replaces the per-name avahi-alias@<name>.service instances.

Actions (default is --install):
  -i, --install          Install or update the script, alias list and service,
                         then enable and start it.
  -u, --uninstall        Stop and remove the service and the runtime script.
                         The alias list is kept ($LIST).
  -s, --status           Show service status and the published alias processes.

Options:
  -l, --list FILE        Use FILE as the alias list (copied to $LIST).
                         One name per line, each ending in .local.
                         Lines starting with # and blank lines are ignored.
                         Without this, an existing list is kept; if none
                         exists, a default list is created.
  -c, --clean-hosts      Remove lines from $HOSTS for names in the
                         alias list. Static entries for this machine's own IP
                         cause "Local name collision" in avahi-daemon.
  -h, --help             Show this help and exit.

Examples:
  sudo $PROG                          # install with default or existing list
  sudo $PROG -l ~/my-aliases.txt -c   # install with your own list, clean hosts
  sudo $PROG --status                 # check what is running
  sudo $PROG --uninstall              # remove the service

After editing $LIST, apply changes with:
  sudo systemctl restart avahi-aliases

Notes:
  * Test resolution from ANOTHER device (ping name.local). The publishing
    machine often cannot resolve its own aliases.
  * mDNS resolves names only, not ports.
EOF
}

# ---- argument parsing -------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)        usage; exit 0 ;;
    -i|--install)     ACTION=install ;;
    -u|--uninstall)   ACTION=uninstall ;;
    -s|--status)      ACTION=status ;;
    -c|--clean-hosts) CLEAN_HOSTS=1 ;;
    -l|--list)
      [ $# -ge 2 ] || { echo "error: $1 needs a FILE argument" >&2; exit 2; }
      USER_LIST=$2; shift ;;
    *) echo "error: unknown option '$1'" >&2; echo "Try '$PROG --help'." >&2; exit 2 ;;
  esac
  shift
done

# ---- need root --------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
  exec sudo "$0" "$@"
fi

# ---- actions ----------------------------------------------------------
do_status() {
  systemctl status avahi-aliases.service --no-pager || true
  echo
  echo "Publisher processes: $(pgrep -c avahi-publish || true)"
  pgrep -a avahi-publish || true
}

do_uninstall() {
  systemctl disable --now avahi-aliases.service 2>/dev/null || true
  rm -f "$UNIT" "$BIN"
  systemctl daemon-reload
  systemctl reset-failed avahi-aliases.service 2>/dev/null || true
  echo "Removed service and $BIN. Kept $LIST."
}

write_runtime_script() {
  cat > "$BIN" <<'EOF_RUNTIME'
#!/bin/bash
# avahi-aliases.sh - publish mDNS aliases for this host (run by systemd)

usage() {
  cat <<'EOF_HELP'
Usage: avahi-aliases.sh [-h|--help] [LIST_FILE]

Publishes every name in LIST_FILE as an mDNS address record pointing at this
machine's primary IPv4 address, using avahi-publish. Runs until stopped.
If any publisher dies, the script exits so systemd restarts the whole set.

  LIST_FILE   one name per line, ending in .local
              (default: /etc/avahi/aliases.list)
  -h, --help  show this help
EOF_HELP
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac

LIST=${1:-/etc/avahi/aliases.list}
[ -r "$LIST" ] || { echo "cannot read $LIST" >&2; exit 1; }

IP=""
for _ in $(seq 1 30); do
  IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
  [ -n "$IP" ] && break
  sleep 1
done
[ -n "$IP" ] || { echo "no IPv4 address found" >&2; exit 1; }

trap 'kill $(jobs -p) 2>/dev/null' EXIT TERM INT

count=0
while read -r name; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  if [[ "$name" != *.local ]]; then
    echo "skipping '$name': must end in .local" >&2
    continue
  fi
  avahi-publish -a -R "$name" "$IP" &
  count=$((count + 1))
done < "$LIST"

[ "$count" -gt 0 ] || { echo "no valid names in $LIST" >&2; exit 1; }
echo "publishing $count aliases for $IP"
wait -n
EOF_RUNTIME
  chmod +x "$BIN"
}

write_default_list() {
  cat > "$LIST" <<'EOF_LIST'
vnovel-zbox.local
pixtor-zbox.local
storysite-zbox.local
media-indexer-zbox.local
caption-extractor-zbox.local
profile-zbox.local
mcp-5432-zbox.local
mcp-5433-zbox.local
mcp-6543-zbox.local
jellyfin-zbox.local
plex-zbox.local
EOF_LIST
}

write_unit() {
  cat > "$UNIT" <<EOF_UNIT
[Unit]
Description=Publish all mDNS aliases for this host
After=avahi-daemon.service network-online.target
Requires=avahi-daemon.service
Wants=network-online.target

[Service]
ExecStart=$BIN $LIST
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF_UNIT
}

clean_hosts() {
  [ -f "$HOSTS" ] || return 0
  local removed=0 name
  while read -r name; do
    [[ -z "$name" || "$name" == \#* ]] && continue
    # delete any non-comment line whose hostname field matches exactly
    if grep -Eq "^[^#].*[[:space:]]${name//./\\.}[[:space:]]*$" "$HOSTS"; then
      sed -i -E "/^[^#].*[[:space:]]${name//./\\.}[[:space:]]*$/d" "$HOSTS"
      removed=$((removed + 1))
    fi
  done < "$LIST"
  echo "Removed $removed matching entries from $HOSTS"
}

do_install() {
  command -v avahi-publish >/dev/null || {
    echo "avahi-publish not found. Install it: apt install avahi-utils" >&2
    exit 1
  }

  mkdir -p "$(dirname "$LIST")"
  if [ -n "$USER_LIST" ]; then
    [ -r "$USER_LIST" ] || { echo "cannot read $USER_LIST" >&2; exit 1; }
    cp "$USER_LIST" "$LIST"
    echo "Alias list copied from $USER_LIST"
  elif [ ! -f "$LIST" ]; then
    write_default_list
    echo "Created default alias list at $LIST"
  else
    echo "Keeping existing alias list at $LIST"
  fi

  [ "$CLEAN_HOSTS" -eq 1 ] && clean_hosts

  write_runtime_script
  write_unit

  systemctl restart avahi-daemon
  systemctl daemon-reload
  systemctl enable avahi-aliases.service
  systemctl restart avahi-aliases.service

  sleep 2
  echo
  systemctl --no-pager --lines=0 status avahi-aliases.service || true
  echo "Publisher processes running: $(pgrep -c avahi-publish || true)"
  echo "Edit $LIST and run 'sudo systemctl restart avahi-aliases' to change names."
}

case "$ACTION" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  status)    do_status ;;
esac
