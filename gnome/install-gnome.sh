#!/bin/bash
# WOOKING X16 GNOME 版安装器：PPD 电源模式变化 -> EC TDPF + ryzenadj PPT。
# 不创建 systemd 服务，也不使用 GNOME Shell 扩展；
# 触发由 XDG autostart 的用户态 Python 监听 D-Bus 信号完成。
# 用法: sudo bash <本脚本所在目录>/install-gnome.sh
set -e
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SRC/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "请以 root 运行: sudo bash $SRC/install-gnome.sh"
    exit 1
fi

for f in "$ROOT/wooking-power" "$ROOT/ryzenadj" "$ROOT/wooking-power.sudoers" \
         "$ROOT/ec-modules-load.conf" "$ROOT/wooking-ec.conf" \
         "$SRC/wooking-power-gnome.sudoers" "$SRC/ryzenadj-check" \
         "$SRC/verify-power" "$SRC/wooking-power-listener.py" \
         "$SRC/wooking-power-listener.desktop"; do
    if [ ! -f "$f" ]; then
        echo "缺少源文件: $f"
        exit 1
    fi
done

echo "=== WOOKING X16 GNOME 安装器（无 systemd 服务、无扩展）==="
echo "[1/7] 安装 ryzenadj、核心脚本与验证工具..."
mkdir -p /usr/local/lib/wooking
install -m 755 "$ROOT/ryzenadj" /usr/local/lib/wooking/ryzenadj
install -m 755 "$ROOT/wooking-power" /usr/local/bin/wooking-power
install -m 755 "$SRC/verify-power" /usr/local/bin/wooking-verify
install -m 755 "$SRC/ryzenadj-check" /usr/local/lib/wooking/ryzenadj-check

echo "[2/7] 安装 sudoers 规则..."
install -m 440 "$ROOT/wooking-power.sudoers" /etc/sudoers.d/wooking-power
install -m 440 "$SRC/wooking-power-gnome.sudoers" /etc/sudoers.d/wooking-power-gnome
if command -v visudo >/dev/null 2>&1; then
    visudo -c -f /etc/sudoers.d/wooking-power
    visudo -c -f /etc/sudoers.d/wooking-power-gnome
fi

echo "[3/7] 配置 ec_sys 写支持..."
install -m 644 "$ROOT/ec-modules-load.conf" /etc/modules-load.d/wooking-ec.conf
install -m 644 "$ROOT/wooking-ec.conf" /etc/modprobe.d/wooking-ec.conf
rmmod ec_sys 2>/dev/null || true
modprobe ec_sys write_support=1
WS=$(cat /sys/module/ec_sys/parameters/write_support 2>/dev/null || echo "?")
echo "  ec_sys write_support = $WS"
if [ "$WS" != "Y" ]; then
    echo "  警告: EC TDPF 写入可能失败"
fi

echo "[4/7] 检查 ryzenadj 与当前内核的兼容性..."
if ! /usr/local/lib/wooking/ryzenadj-check; then
    echo "兼容性检查未通过，未安装自启动监听器。请按上方处理方向修复后重跑本安装器。"
    exit 1
fi

echo "[5/7] 安装 XDG autostart 监听器（非 systemd 服务、非扩展）..."
USER_NAME="${SUDO_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [ -z "$USER_HOME" ]; then
    USER_HOME="/home/$USER_NAME"
fi
install -m 755 "$SRC/wooking-power-listener.py" /usr/local/bin/wooking-power-listener
AUTOSTART_DIR="$USER_HOME/.config/autostart"
mkdir -p "$AUTOSTART_DIR"
install -m 644 "$SRC/wooking-power-listener.desktop" \
    "$AUTOSTART_DIR/wooking-power-listener.desktop"
chown "$USER_NAME":"$(id -gn "$USER_NAME")" \
    "$AUTOSTART_DIR/wooking-power-listener.desktop"
echo "  已写入 $AUTOSTART_DIR/wooking-power-listener.desktop"
echo "  下次登录 GNOME 时自动启动；如需立即启动，运行:"
echo "    /usr/local/bin/wooking-power-listener"

echo "[6/7] 同步当前电源模式..."
/usr/local/bin/wooking-power sync

echo "[7/7] 状态与验证入口..."
/usr/local/bin/wooking-power status
echo
echo "写入限值与实测值对照:"
/usr/local/bin/wooking-verify sample
echo
echo "监听器日志: ~/.local/share/wooking-power/listener.log"
echo
echo "=== 安装完成 ==="
echo "触发方式: GNOME 设置 -> 电源 -> 电源模式 改变时，监听器调用"
echo "  sudo -n /usr/local/bin/wooking-power apply <profile>"
echo "并弹出通知（省电 35W / 平衡 45W / 性能 55W）。"
echo "实测验证（加载 CPU 约 8 秒，对比 35W/55W）:"
echo "  sudo /usr/local/bin/wooking-verify run"
echo "注意: 写入限值成功不等于实测功耗变化，以上 run 命令给出实测结论。"
