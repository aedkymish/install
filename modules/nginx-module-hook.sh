#!/usr/bin/env bash
# modules/nginx-module-hook.sh - rebuild the ModSecurity module automatically when an update
# changes nginx's version (the module only loads into the nginx version it was built for).
#
# Installs an apt hook that runs after every package operation. When nginx's version changed,
# the module is rebuilt in the background, checked with nginx -t, and nginx is restarted only
# if the check passes; otherwise the running nginx is left alone and the error is logged.
#
#   sudo bash modules/nginx-module-hook.sh             install / update the hook
#   sudo bash modules/nginx-module-hook.sh --remove    remove it
#
# Proxy for the source downloads: export http_proxy/https_proxy before running it, or edit
# /etc/wafcontrol/module-rebuild.env. Log: journalctl -t wafcontrol
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/lib/common.sh"
trap 'err "Failed on line $LINENO"' ERR
require_root

LIB_DIR=/usr/local/lib/wafcontrol/installer
APT_HOOK=/etc/apt/apt.conf.d/99-wafcontrol-modsecurity
CONF_DIR=/etc/wafcontrol
ENV_FILE="$CONF_DIR/module-rebuild.env"
LOCK_CONF="$CONF_DIR/apt-lock-wait.conf"
BINS=(/usr/local/sbin/wafcontrol-nginx-module-check /usr/local/sbin/wafcontrol-nginx-module-rebuild)

if [[ "${1:-}" == "--remove" ]]; then
  rm -f "$APT_HOOK" "${BINS[@]}" "$LOCK_CONF"
  rm -rf "$LIB_DIR"
  say "Automatic ModSecurity module rebuild removed (kept: $ENV_FILE)."
  exit 0
fi

command -v nginx >/dev/null 2>&1 || { err "Nginx is not installed."; exit 1; }
mkdir -p "$STATE_DIR"; touch "$STATE_FILE"

# A copy of the build module that survives the installer's temporary checkout.
install -d -m 0755 "$LIB_DIR/lib" "$LIB_DIR/modules"
install -m 0644 "$HERE/lib/common.sh" "$LIB_DIR/lib/common.sh"
install -m 0755 "$HERE/modules/modsecurity-nginx.sh" "$LIB_DIR/modules/modsecurity-nginx.sh"
install -m 0755 "$HERE/hooks/wafcontrol-nginx-module-check" "${BINS[0]}"
install -m 0755 "$HERE/hooks/wafcontrol-nginx-module-rebuild" "${BINS[1]}"

install -d -m 0755 "$CONF_DIR"
# The rebuild waits for the apt run that started it to release its lock.
echo 'DPkg::Lock::Timeout "1800";' > "$LOCK_CONF"
if [[ ! -f "$ENV_FILE" ]] || [[ -n "${https_proxy:-}${HTTPS_PROXY:-}${http_proxy:-}${HTTP_PROXY:-}" ]]; then
  (
    umask 077
    echo "# Environment for wafcontrol-nginx-module-rebuild (source downloads). Edit if the proxy changes."
    for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
      [[ -n "${!v:-}" ]] && printf '%s=%q\n' "$v" "${!v}"
    done
    true
  ) > "$ENV_FILE"
fi

cat > "$APT_HOOK" <<'HOOK'
// WafControl: rebuild the ModSecurity module when an update changes nginx's version.
// Installed by modules/nginx-module-hook.sh; remove with: modules/nginx-module-hook.sh --remove
DPkg::Post-Invoke { "[ -x /usr/local/sbin/wafcontrol-nginx-module-check ] && /usr/local/sbin/wafcontrol-nginx-module-check || true"; };
HOOK

for f in "$APT_HOOK" "${BINS[@]}" "$LIB_DIR" "$LOCK_CONF"; do state_append_array CREATED_FILES "$f"; done

# Existing servers: record the version the module works with now. If nginx -t fails because the
# module was built for another nginx version, leave it unrecorded so a rebuild starts below.
if [[ ! -f "$NGINX_MODULE_STAMP" ]] && nginx -t >/dev/null 2>&1; then
  nginx_module_stamp
fi
say "Automatic ModSecurity module rebuild installed ($APT_HOOK)."
if [[ "$(cat "$NGINX_MODULE_STAMP" 2>/dev/null)" != "$(nginx_version)" ]] && ! is_docker_build; then
  say "The module does not match nginx $(nginx_version): rebuilding now in the background (journalctl -t wafcontrol)."
  "${BINS[0]}"
fi
