#!/usr/bin/env bash
# Tempest Inky Dashboard — Raspberry Pi installer
# Run from inside the tempest-inky directory: bash install.sh

set -euo pipefail

# Resolve the directory containing this script regardless of where it is called from
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Determine the real user even when called with sudo
APP_USER="${SUDO_USER:-$USER}"
APP_HOME="$(getent passwd "$APP_USER" | cut -d: -f6)"
if [ -z "$APP_HOME" ]; then
    echo "ERROR: Could not determine home directory for $APP_USER."
    exit 1
fi

echo "========================================"
echo "  Tempest Inky Dashboard Setup          "
echo "========================================"
echo ""
echo "  Install directory : $SCRIPT_DIR"
echo "  User account      : $APP_USER"
echo ""

# ── Sanity checks ─────────────────────────────────────────────────────────────

if ! command -v apt-get &>/dev/null; then
    echo "ERROR: apt-get not found. This installer requires Raspberry Pi OS (Debian-based)."
    exit 1
fi

if [[ "$EUID" -eq 0 && -z "${SUDO_USER:-}" ]]; then
    echo "ERROR: Do not run as root directly. Use: bash install.sh"
    exit 1
fi

# ── Step 1: System packages ───────────────────────────────────────────────────

echo "[1/8] Installing system packages..."
sudo apt-get update -q
sudo apt-get install -y \
    git \
    python3 \
    python3-venv \
    python3-pip \
    python3-numpy \
    python3-pil \
    python3-requests \
    libopenblas0

echo "  Done."

# ── Step 2: Enable SPI and I2C ────────────────────────────────────────────────

echo "[2/8] Enabling SPI and I2C interfaces..."
CONFIG_FILE=""
for candidate in /boot/firmware/config.txt /boot/config.txt; do
    if [ -f "$candidate" ]; then
        CONFIG_FILE="$candidate"
        break
    fi
done

# SPI, I2C and the chip-select overlay (step 4) only take effect at boot.
# Until then the panel cannot be driven, so step 7 holds the timer back.
REBOOT_PENDING=false
if [ -n "$CONFIG_FILE" ]; then
    for param in "dtparam=spi=on" "dtparam=i2c_arm=on"; do
        if ! grep -q "^$param" "$CONFIG_FILE"; then
            REBOOT_PENDING=true
        fi
    done
fi

if command -v raspi-config &>/dev/null; then
    sudo raspi-config nonint do_spi 0
    sudo raspi-config nonint do_i2c 0
    echo "  SPI and I2C enabled."
else
    echo "  WARNING: raspi-config not found. Enable SPI and I2C manually via /boot/firmware/config.txt"
fi

# ── Step 3: Hardware group membership ────────────────────────────────────────

echo "[3/8] Checking hardware group membership for $APP_USER..."
NEEDS_GROUP_REBOOT=false
for grp in spi i2c gpio; do
    if getent group "$grp" &>/dev/null; then
        if ! id -nG "$APP_USER" | grep -qw "$grp"; then
            sudo usermod -aG "$grp" "$APP_USER"
            echo "  Added $APP_USER to group: $grp"
            NEEDS_GROUP_REBOOT=true
        fi
    fi
done
if ! $NEEDS_GROUP_REBOOT; then
    echo "  Group membership OK."
fi

# ── Step 4: Bookworm SPI chip-select overlay fix ──────────────────────────────

echo "[4/8] Checking SPI overlay config..."
if [ -n "$CONFIG_FILE" ]; then
    if grep -q "dtparam=spi=on" "$CONFIG_FILE" && ! grep -q "dtoverlay=spi0-0cs" "$CONFIG_FILE"; then
        echo "  Applying Bookworm SPI chip-select fix to $CONFIG_FILE..."
        sudo sed -i '/dtparam=spi=on/a dtoverlay=spi0-0cs' "$CONFIG_FILE"
        REBOOT_PENDING=true
    else
        echo "  SPI overlay config OK."
    fi
else
    echo "  WARNING: Could not locate config.txt. Apply the SPI overlay fix manually if the display does not work."
fi

# ── Step 5: Python virtual environment ───────────────────────────────────────
# Self-contained venv with piwheels for fast ARM wheel delivery.
# Only rebuild from scratch if the Python version has changed; otherwise
# just upgrade packages in place — much faster on a Pi Zero 2W.

echo "[5/8] Setting up Python virtual environment..."
VENV_STAMP="$SCRIPT_DIR/venv/.python_stamp"
CURRENT_PY=$(python3 -c "import sys; print(sys.version_info[:2])")

needs_rebuild=true
if [ -f "$VENV_STAMP" ] && grep -qF "$CURRENT_PY" "$VENV_STAMP" 2>/dev/null; then
    needs_rebuild=false
fi

if $needs_rebuild; then
    echo "  Building fresh venv (Python version changed or first install)..."
    rm -rf "$SCRIPT_DIR/venv"
    python3 -m venv "$SCRIPT_DIR/venv"
    "$SCRIPT_DIR/venv/bin/pip" install --quiet --upgrade pip
    echo "$CURRENT_PY" > "$VENV_STAMP"
else
    echo "  Venv OK — upgrading packages..."
fi

"$SCRIPT_DIR/venv/bin/pip" install \
    --quiet \
    --upgrade \
    --extra-index-url https://www.piwheels.org/simple \
    -r "$SCRIPT_DIR/requirements.txt"

echo "  Packages ready."

# ── Step 6: API credentials ───────────────────────────────────────────────────

echo "[6/8] Configuring Tempest API credentials..."
SECRETS_FILE="$APP_HOME/secrets.py"
LEGACY_SECRETS_FILE="$SCRIPT_DIR/secrets.py"

if [ ! -f "$SECRETS_FILE" ] && [ -f "$LEGACY_SECRETS_FILE" ]; then
    cp -p "$LEGACY_SECRETS_FILE" "$SECRETS_FILE"
    chmod 600 "$SECRETS_FILE"
    echo "  Existing repo-local secrets.py copied to $SECRETS_FILE."
fi

if [ ! -f "$SECRETS_FILE" ]; then
    echo ""
    read -rp "  Enter your Tempest Station ID : " station_id
    read -rp "  Enter your Tempest API Token  : " api_token
    cat > "$SECRETS_FILE" <<EOF
STATION_ID = "$station_id"
TOKEN = "$api_token"

# ── Government weather alerts (optional) ─────────────────────────────────────
# Left alone, the panel reads your station's own coordinates and timezone
# from the Tempest API and picks the right national feed by itself.
#
# ALERT_REGION  "auto" (default), "ca", "us", "uk", or "none" to switch the
#               feed off entirely.
# LATITUDE /    Override the station's coordinates, e.g. if the panel is
# LONGITUDE     somewhere other than the station.
# ALERT_AREA    UK only — the Met Office region feed to read: "uk" for the
#               national one, or a region code such as "wl" or "se".
#
# ALERT_REGION = "auto"
# LATITUDE = 43.6532
# LONGITUDE = -79.3832
# ALERT_AREA = "uk"
EOF
    chmod 600 "$SECRETS_FILE"
    echo "  secrets.py created at $SECRETS_FILE."
else
    echo "  $SECRETS_FILE already exists — skipping."
fi

# ── Step 7: systemd service + timer ──────────────────────────────────────────
# Using systemd instead of cron gives: persistent logs across reboots (journald),
# network-online dependency (waits for WiFi before first run), and a 5-minute
# timeout that kills a hung display write rather than blocking forever.

echo "[7/8] Installing systemd service and timer..."

sudo tee /etc/systemd/system/tempest-inky.service > /dev/null <<EOF
[Unit]
Description=Tempest Inky Weather Dashboard
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$APP_USER
WorkingDirectory=$SCRIPT_DIR
ExecStart=$SCRIPT_DIR/venv/bin/python3 $SCRIPT_DIR/main.py
StandardOutput=journal
StandardError=journal
TimeoutStartSec=300
SyslogIdentifier=tempest-inky

# Unbuffered, so journalctl shows each step as it happens rather than all
# of them at once when the run ends.
Environment=PYTHONUNBUFFERED=1

# Run at lower priority so SSH and system processes always stay responsive
Nice=10
IOSchedulingClass=idle

# Hard memory cap: if the process exceeds this it is killed cleanly
# rather than the kernel OOM-killing sshd and other critical services
MemoryMax=350M
MemorySwapMax=0

# Make this process the first candidate for OOM killing if the system
# ever gets into trouble, protecting the rest of the OS
OOMScoreAdjust=500
EOF

# The timer ticks every 5 minutes; main.py decides whether a tick is due.
# Cadence is adaptive — 30 min overnight, 15 min normally, 10 min when rain
# is likely in the next hour — and the service runs as the app user, which
# cannot rewrite a unit file in /etc. A tick that is not due exits in under
# a second without touching the network or the panel.
sudo tee /etc/systemd/system/tempest-inky.timer > /dev/null <<EOF
[Unit]
Description=Tempest Inky refresh — adaptive, 10-30 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

sudo systemctl daemon-reload
if $REBOOT_PENDING; then
    # Starting the timer now would fire a run straight away (OnBootSec has
    # long passed) that cannot reach the panel until the reboot, leaving a
    # misleading error in the log. It starts on the next boot instead.
    sudo systemctl enable tempest-inky.timer
    echo "  Timer enabled. It starts on the next boot."
else
    sudo systemctl enable --now tempest-inky.timer
    echo "  Timer enabled and running."
fi

# ── Configure journald volatile storage to reduce SD card writes ──────────────

sudo mkdir -p /etc/systemd/journald.conf.d
sudo tee /etc/systemd/journald.conf.d/volatile.conf > /dev/null <<EOF
[Journal]
Storage=volatile
EOF
sudo systemctl restart systemd-journald

# ── Step 8: Keep Wi-Fi working after a power cut ─────────────────────────────
# NetworkManager rewrites its saved Wi-Fi network from time to time. If the
# power goes before that write reaches the SD card, the file is left empty and
# the Pi never joins Wi-Fi again, even after a reboot. netplan-guard runs at
# every boot before NetworkManager, and restores the last good copy if that
# has happened. See "Wi-Fi gone after a power cut" in the README.

echo "[8/8] Protecting Wi-Fi settings against power cuts..."
if systemctl cat NetworkManager.service &>/dev/null; then
    sudo install -m 755 -o root -g root "$SCRIPT_DIR/system/netplan-guard" /usr/local/sbin/netplan-guard
    sudo install -m 644 -o root -g root "$SCRIPT_DIR/system/netplan-guard.service" /etc/systemd/system/netplan-guard.service
    sudo systemctl daemon-reload
    sudo systemctl enable netplan-guard.service >/dev/null 2>&1
    # One run now takes the first backup of the working Wi-Fi settings.
    sudo /usr/local/sbin/netplan-guard
    if sudo sh -c 'ls /var/backups/netplan/np/* /var/backups/netplan/nm/* >/dev/null 2>&1'; then
        echo "  Wi-Fi settings backed up; they will be restored at boot if a power cut empties them."
    else
        echo "  WARNING: no saved Wi-Fi network found to back up (wired-only, or configured some other way)."
    fi
else
    echo "  NetworkManager not in use — skipping."
fi

# ── Done ──────────────────────────────────────────────────────────────────────

echo ""
echo "========================================"
echo "  Setup Complete!"
echo ""
echo "  The display will update 2 minutes after reboot, then on an"
echo "  adaptive schedule: every 15 minutes normally, 10 when rain is"
echo "  likely within the hour, and 30 overnight (22:00-06:00)."
echo ""
echo "  Useful commands:"
echo "    Check status : systemctl status tempest-inky.timer"
echo "    View logs    : journalctl -u tempest-inky.service -n 50"
echo "    Run a tick   : sudo systemctl start tempest-inky.service  (skips if not due)"
echo "    Force refresh: sudo -u $APP_USER $SCRIPT_DIR/venv/bin/python3 $SCRIPT_DIR/main.py --force"
echo ""
echo "  IMPORTANT: Reboot now to activate SPI/I2C and group changes."
echo "  Command: sudo reboot"
echo "========================================"
