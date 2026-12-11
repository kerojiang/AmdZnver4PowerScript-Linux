#!/bin/bash
# WOOKING X16 power manager installer (hook-driven, no polling daemon)
# Usage: sudo bash <directory-of-this-script>/install.sh
# Source files may live anywhere: EFI partition survives Timeshift restore;
# /home/jie/Data/Projects/woking-powr is the working copy.
set -e
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root: sudo bash $SRC/install.sh"
    exit 1
fi

if [ ! -f "$SRC/wooking-power" ]; then
    echo "ERROR: source files missing in $SRC"
    exit 1
fi

echo "=== WOOKING X16 power manager installer (hook-driven) ==="
echo "Source: $SRC"

echo "[1/7] Installing ryzenadj binary (no AUR package, no DKMS module)..."
mkdir -p /usr/local/lib/wooking
install -m 755 "$SRC/ryzenadj" /usr/local/lib/wooking/ryzenadj

echo "[2/7] Installing wooking-power script..."
install -m 755 "$SRC/wooking-power" /usr/local/bin/wooking-power

echo "[3/7] Installing sudoers rule for Noctalia hooks..."
install -m 440 "$SRC/wooking-power.sudoers" /etc/sudoers.d/wooking-power
if command -v visudo >/dev/null 2>&1; then
    visudo -c -f /etc/sudoers.d/wooking-power
fi

echo "[4/7] Configuring ec_sys write support..."
install -m 644 "$SRC/ec-modules-load.conf" /etc/modules-load.d/wooking-ec.conf
install -m 644 "$SRC/wooking-ec.conf" /etc/modprobe.d/wooking-ec.conf
rmmod ec_sys 2>/dev/null || true
modprobe ec_sys write_support=1
WS=$(cat /sys/module/ec_sys/parameters/write_support 2>/dev/null)
echo "  ec_sys write_support = $WS"
if [ "$WS" != "Y" ]; then
    echo "  WARNING: ec_sys write support not enabled, EC TDPF writes may fail"
fi

echo "[5/7] Installing Noctalia power hooks..."
USER_NAME="${SUDO_USER:-$(id -un)}"
USER_GROUP="$(id -gn "$USER_NAME")"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [ -z "$USER_HOME" ]; then
    USER_HOME="/home/$USER_NAME"
fi
HOOK_DIR="$USER_HOME/.config/noctalia"
mkdir -p "$HOOK_DIR"
# 备份已有的 power-profile-hooks.toml，避免覆盖用户个人配置
if [ -f "$HOOK_DIR/power-profile-hooks.toml" ]; then
    cp -a "$HOOK_DIR/power-profile-hooks.toml" \
        "$HOOK_DIR/power-profile-hooks.toml.bak.$(date +%Y%m%d-%H%M%S)"
    echo "  Backed up existing power-profile-hooks.toml"
fi
install -m 644 -o "$USER_NAME" -g "$USER_GROUP" \
    "$SRC/power-profile-hooks.toml" "$HOOK_DIR/power-profile-hooks.toml"

echo "[6/7] Removing old systemd services..."
systemctl disable --now wooking-power.service 2>/dev/null || true
rm -f /etc/systemd/system/wooking-power.service
systemctl disable --now wooking-power-early.service 2>/dev/null || true
rm -f /etc/systemd/system/wooking-power-early.service
systemctl daemon-reload

echo "[7/7] Syncing current profile..."
/usr/local/bin/wooking-power sync

echo
echo "=== Installation complete ==="
echo "Status:"
/usr/local/bin/wooking-power status
echo
echo "No daemon is installed. Power changes come from:"
echo "  Noctalia hooks in $HOOK_DIR/power-profile-hooks.toml:"
echo "    started               -> 插电 apply performance / 电池 apply balanced"
echo "    power_profile_changed -> sudo -n wooking-power apply <profile>"
echo
echo "Usage:"
echo "  sudo wooking-power apply power-saver   # 35W"
echo "  sudo wooking-power apply balanced      # 45W"
echo "  sudo wooking-power apply performance   # 54W"
echo "  sudo wooking-power sync                # align EC/PPT with active PPD"
echo "  sudo wooking-power status              # show current state"