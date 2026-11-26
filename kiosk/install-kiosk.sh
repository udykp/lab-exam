#!/bin/bash
# =============================================================================
# SecureLab — Kiosk Session Installer
# -----------------------------------------------------------------------------
# Installs a DEDICATED login session that runs ONLY the SecureLab exam app.
# Because GNOME Shell is not running inside that session, there is no overview,
# no workspaces, no Alt+Tab target and no touchpad gestures — there is simply
# nothing to switch to. This is the real fix for "students switch away from the
# exam window": in-app shortcut blocking cannot win that fight on Wayland, so we
# move the lockdown down to the session layer where it is enforceable.
#
# Installs one GDM session, "SecureLab Exam (Kiosk)" (openbox + Xorg), and makes
# it the kiosk user's default. Electron renders reliably on X11; the exam app
# owns its own fullscreen and the window manager strips its decorations.
#
# Usage:
#   sudo bash kiosk/install-kiosk.sh [--autologin]
#
#   --autologin   also enable GDM autologin into the kiosk now. Recommended to
#                 leave OFF until you have verified the session works on the
#                 real lab hardware (then run: sudo /opt/securelab-kiosk/kiosk-exam-mode.sh).
# =============================================================================
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root:  sudo bash kiosk/install-kiosk.sh"
  exit 1
fi

# The kiosk session runs as the user who invoked sudo (they already have the
# repo, Node/NVM, the Python venv and the MySQL user set up).
KIOSK_USER="${SUDO_USER:-}"
if [ -z "$KIOSK_USER" ] || [ "$KIOSK_USER" = "root" ]; then
  echo "Could not determine the target kiosk user from \$SUDO_USER."
  echo "Re-run from the exam user's account, e.g.:  sudo bash kiosk/install-kiosk.sh"
  exit 1
fi

AUTOLOGIN=0
for arg in "$@"; do
  case "$arg" in
    --autologin) AUTOLOGIN=1 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST=/opt/securelab-kiosk

echo "==============================================="
echo "  SecureLab Kiosk Session Installer"
echo "==============================================="
echo "  Kiosk user : $KIOSK_USER"
echo "  Repo dir   : $REPO_DIR"
echo "  Install to : $DEST"
echo "  Autologin  : $([ "$AUTOLOGIN" -eq 1 ] && echo yes || echo no)"
echo "-----------------------------------------------"

# 1. Dependencies -------------------------------------------------------------
echo "[1/6] Installing kiosk packages (Xorg + openbox + picom)..."
apt-get update -y || true
if ! apt-get install -y xserver-xorg xinit picom openbox nftables; then
  echo "  WARNING: package install failed. Install manually:"
  echo "    sudo apt-get install xserver-xorg xinit picom openbox nftables"
fi

# 2. Stage launch scripts + helpers ------------------------------------------
echo "[2/6] Installing launch scripts to $DEST ..."
install -d -m 0755 "$DEST"
install -m 0755 "$SCRIPT_DIR/launch-x11.sh"       "$DEST/launch-x11.sh"
install -m 0644 "$SCRIPT_DIR/openbox-rc.xml"      "$DEST/openbox-rc.xml"
install -m 0755 "$SCRIPT_DIR/kiosk-exam-mode.sh"  "$DEST/kiosk-exam-mode.sh"
install -m 0755 "$SCRIPT_DIR/kiosk-admin-mode.sh" "$DEST/kiosk-admin-mode.sh"
install -o root -g root -m 0755 "$SCRIPT_DIR/netlock.sh" "$DEST/netlock.sh"

# 3. Record environment for the launchers ------------------------------------
echo "[3/6] Writing $DEST/kiosk.env ..."
# Exam server host for the network lock, taken from server-config.json.
SERVER_HOST=""
if [ -f "$REPO_DIR/server-config.json" ]; then
  SERVER_HOST="$(grep -o '"serverUrl"[[:space:]]*:[[:space:]]*"[^"]*"' "$REPO_DIR/server-config.json" \
    | sed -E 's/.*"([^"]*)"$/\1/; s#^[a-zA-Z]+://##; s#[/?].*$##; s#:[0-9]+$##' || true)"
fi
# Keep admin-edited values across re-installs.
PREV_NET_ALLOW="" PREV_USE_PICOM="" PREV_NET_HOSTS=""
if [ -r "$DEST/kiosk.env" ]; then
  PREV_NET_ALLOW="$(. "$DEST/kiosk.env"; echo "${SECURELAB_NET_ALLOW:-}")"
  PREV_USE_PICOM="$(. "$DEST/kiosk.env"; echo "${SECURELAB_USE_PICOM:-}")"
  PREV_NET_HOSTS="$(. "$DEST/kiosk.env"; echo "${SECURELAB_NET_ALLOW_HOSTS:-}")"
fi
NET_HOSTS="$SERVER_HOST"
for h in $PREV_NET_HOSTS; do
  case " $NET_HOSTS " in *" $h "*) ;; *) NET_HOSTS="$NET_HOSTS $h" ;; esac
done
NET_HOSTS="$(echo $NET_HOSTS)"
# Fixed exam-server IPs from server-config.json ("allowedIps": [...]) are always
# allowed, so the app keeps working even if DNS fails or the lookup changes.
CONFIG_IPS=""
if [ -f "$REPO_DIR/server-config.json" ] && command -v python3 >/dev/null; then
  CONFIG_IPS="$(python3 -I -c 'import json,sys; print(" ".join(str(x) for x in json.load(open(sys.argv[1])).get("allowedIps", [])))' \
    "$REPO_DIR/server-config.json" 2>/dev/null || true)"
fi
for ip in $CONFIG_IPS; do
  case "$ip" in *[!0-9a-fA-F.:/]*) echo "  Skipping invalid allowedIps entry: $ip"; continue ;; esac
  case " $PREV_NET_ALLOW " in *" $ip "*) ;; *) PREV_NET_ALLOW="$PREV_NET_ALLOW $ip" ;; esac
done
PREV_NET_ALLOW="$(echo $PREV_NET_ALLOW)"
cat > "$DEST/kiosk.env" <<EOF
# Generated by install-kiosk.sh on $(date)
SECURELAB_APP_DIR="$REPO_DIR"
SECURELAB_KIOSK_USER="$KIOSK_USER"
# Network lock (netlock.sh): while the exam app runs, the exam user can reach
# ONLY these hosts (space-separated, resolved at lock time) ...
SECURELAB_NET_ALLOW_HOSTS="$NET_HOSTS"
# ... plus these IPs/CIDRs (space-separated), e.g. "10.10.0.0/16".
SECURELAB_NET_ALLOW="$PREV_NET_ALLOW"
EOF
if [ -n "$PREV_USE_PICOM" ]; then
  echo "SECURELAB_USE_PICOM=\"$PREV_USE_PICOM\"" >> "$DEST/kiosk.env"
fi
chown root:root "$DEST/kiosk.env"
chmod 0644 "$DEST/kiosk.env"
echo "      Network lock allow-list: ${NET_HOSTS:-<none>} $PREV_NET_ALLOW"

# Let the exam user toggle the lock (and nothing else) without a password.
# Student code cannot abuse this: it runs with no_new_privs, so sudo refuses.
SUDOERS_TMP="$(mktemp)"
printf '%s ALL=(root) NOPASSWD: %s on, %s off, %s status\n' \
  "$KIOSK_USER" "$DEST/netlock.sh" "$DEST/netlock.sh" "$DEST/netlock.sh" > "$SUDOERS_TMP"
chmod 0440 "$SUDOERS_TMP"
if visudo -cf "$SUDOERS_TMP" >/dev/null; then
  install -o root -g root -m 0440 "$SUDOERS_TMP" /etc/sudoers.d/securelab-netlock
else
  echo "  WARNING: sudoers rule for netlock failed validation; network lock disabled."
fi
unlink "$SUDOERS_TMP"

# 4. Install the GDM session entry -------------------------------------------
echo "[4/6] Installing GDM session entry..."
install -d -m 0755 /usr/share/xsessions
install -m 0644 "$SCRIPT_DIR/securelab-kiosk-x11.desktop"  /usr/share/xsessions/securelab-kiosk-x11.desktop
# Clean up the cage/Wayland session from machines set up by earlier versions.
rm -f /usr/share/wayland-sessions/securelab-kiosk-cage.desktop /opt/securelab-kiosk/launch-cage.sh

# 5. Keep the normal Ubuntu desktop as this user's default session ------------
# The kiosk session is NOT made the default: on a shared machine the laptop
# should behave normally day-to-day and only enter the locked exam environment
# on demand (via exam-mode autologin below, or by picking "SecureLab Exam
# (Kiosk)" from the login gear icon). We pin the default to Ubuntu so students
# and other users get the ordinary desktop without touching the gear icon.
echo "[5/6] Setting '$KIOSK_USER' default session to the normal Ubuntu desktop..."
ASVC="/var/lib/AccountsService/users/$KIOSK_USER"
install -d -m 0755 /var/lib/AccountsService/users
if [ -f "$ASVC" ]; then
  cp -a "$ASVC" "$ASVC.securelab.bak"
  sed -i '/^[[:space:]]*[Xx]\?[Ss]ession[[:space:]]*=/d' "$ASVC"
  grep -q '^\[User\]' "$ASVC" || printf '[User]\n' >> "$ASVC"
else
  printf '[User]\nSystemAccount=false\n' > "$ASVC"
fi
awk '
  /^\[User\]/ { print; print "Session=ubuntu"; print "XSession=ubuntu"; next }
  { print }
' "$ASVC" > "$ASVC.tmp" && mv "$ASVC.tmp" "$ASVC"
chmod 0600 "$ASVC"

# 6. Optional autologin -------------------------------------------------------
if [ "$AUTOLOGIN" -eq 1 ]; then
  echo "[6/6] Enabling GDM autologin for '$KIOSK_USER'..."
  "$DEST/kiosk-exam-mode.sh"
else
  echo "[6/6] Autologin NOT enabled (recommended until the session is verified)."
  echo "      Enable later with:  sudo $DEST/kiosk-exam-mode.sh"
fi

echo "-----------------------------------------------"
echo "Done. Apply with:  sudo systemctl restart gdm   (or reboot)"
echo
echo "At the login screen, '$KIOSK_USER' now defaults to the normal 'Ubuntu' desktop."
echo "To run an exam, arm the kiosk:  sudo /opt/securelab-kiosk/kiosk-exam-mode.sh"
echo "(or pick 'SecureLab Exam (Kiosk)' once from the login gear icon)."
echo
echo "Back to normal afterwards:  sudo /opt/securelab-kiosk/kiosk-admin-mode.sh"
echo "==============================================="
