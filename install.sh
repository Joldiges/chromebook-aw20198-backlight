#!/usr/bin/env bash
# install.sh — installs aw20198-backlight on Lenovo Gaming Chromebook 16 (taniks)
# Run as root: sudo bash install.sh

set -euo pipefail

SCRIPT_SRC="$(dirname "$0")/aw20198-backlight"
SCRIPT_DST="/usr/local/bin/aw20198-backlight"
SERVICE_SRC="$(dirname "$0")/systemd/aw20198-backlight.service"
SERVICE_DST="/etc/systemd/system/aw20198-backlight.service"
SLEEP_SRC="$(dirname "$0")/sleep-hook/aw20198-backlight"
SLEEP_DST="/usr/lib/systemd/system-sleep/aw20198-backlight"

if [[ $EUID -ne 0 ]]; then
  echo "Error: run this script with sudo" >&2
  exit 1
fi

echo "=== Installing AW20198 keyboard backlight fix ==="
echo ""

echo "1. Installing control script → $SCRIPT_DST"
install -m 755 "$SCRIPT_SRC" "$SCRIPT_DST"

echo "2. Installing systemd service → $SERVICE_DST"
install -m 644 "$SERVICE_SRC" "$SERVICE_DST"

echo "3. Installing sleep/resume hook → $SLEEP_DST"
install -m 755 "$SLEEP_SRC" "$SLEEP_DST"

echo "4. Reloading systemd and enabling service"
systemctl daemon-reload
systemctl enable aw20198-backlight.service
systemctl start aw20198-backlight.service

echo ""
echo "=== Done! ==="
echo ""
echo "The keyboard backlight will now turn on automatically at boot"
echo "and re-initialize after every suspend/resume cycle."
echo ""
echo "Manual controls:"
echo "  sudo aw20198-backlight                         # full white"
echo "  sudo aw20198-backlight --brightness 60         # 60% white"
echo "  sudo aw20198-backlight --brightness 80 --rgb 255 64 0  # orange"
echo "  sudo aw20198-backlight --off                   # turn off"
echo ""
echo "Service status:"
echo "  systemctl status aw20198-backlight.service"
