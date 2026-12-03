#!/bin/bash
# WOOKING X16 KDE 版安装器：PPD 电源模式变化 -> EC TDPF + ryzenadj PPT。
# 不创建 systemd 服务，不使用 autostart，不使用 Plasma 小部件；
# 触发用 KDE 原生会话 hook：Plasma 启动时 source ~/.config/plasma-workspace/env/
# 下的 hook 脚本，拉起 bash 监听器（gdbus monitor 事件驱动），
# 登录即执行一次 startup restore 修正 SMU 限值，之后常驻监听电源模式变化。
set -e
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SRC/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "请以 root 运行: sudo bash $SRC/install-kde.sh"
    exit 1
fi

for f in "$ROOT/wooking-power" "$ROOT/ryzenadj" "$ROOT/wooking-power.sudoers" \
         "$ROOT/ec-modules-load.conf" "$ROOT/wooking-ec.conf" \
         "$SRC/wooking-power-kde.sudoers" "$SRC/wooking-power-listener.sh" \
         "$SRC/wooking-power-hook.sh"; do
    if [ ! -f "$f" ]; then
        echo "缺少源文件: $f"
        exit 1
    fi
done

# ryzenadj-check 与 verify-power 是与桌面环境无关的通用工具，复用 gnome 目录副本
CHECK="$ROOT/gnome/ryzenadj-check"
VERIFY="$ROOT/gnome/verify-power"
for f in "$CHECK" "$VERIFY"; do
    if [ ! -f "$f" ]; then
        echo "缺少源文件: $f （通用工具位于 gnome/ 目录，请勿删除）"
        exit 1
    fi
done

echo "=== WOOKING X16 KDE 安装器（无 systemd 服务、无自启动、无小部件）==="
echo "[1/8] 安装 ryzenadj、核心脚本与验证工具..."
mkdir -p /usr/local/lib/wooking
install -m 755 "$ROOT/ryzenadj" /usr/local/lib/wooking/ryzenadj
install -m 755 "$ROOT/wooking-power" /usr/local/bin/wooking-power
install -m 755 "$VERIFY" /usr/local/bin/wooking-verify
install -m 755 "$CHECK" /usr/local/lib/wooking/ryzenadj-check

echo "[2/8] 安装 sudoers 规则..."
install -m 440 "$ROOT/wooking-power.sudoers" /etc/sudoers.d/wooking-power
install -m 440 "$SRC/wooking-power-kde.sudoers" /etc/sudoers.d/wooking-power-kde
if command -v visudo >/dev/null 2>&1; then
    visudo -c -f /etc/sudoers.d/wooking-power
    visudo -c -f /etc/sudoers.d/wooking-power-kde
fi

echo "[3/8] 配置 ec_sys 写支持..."
install -m 644 "$ROOT/ec-modules-load.conf" /etc/modules-load.d/wooking-ec.conf
install -m 644 "$ROOT/wooking-ec.conf" /etc/modprobe.d/wooking-ec.conf
rmmod ec_sys 2>/dev/null || true
modprobe ec_sys write_support=1
WS=$(cat /sys/module/ec_sys/parameters/write_support 2>/dev/null || echo "?")
echo "  ec_sys write_support = $WS"
if [ "$WS" != "Y" ]; then
    echo "  警告: EC TDPF 写入可能失败"
fi

echo "[4/8] 检查 ryzenadj 与当前内核的兼容性..."
if ! /usr/local/lib/wooking/ryzenadj-check; then
    echo "兼容性检查未通过，未安装自启动监听器。请按上方处理方向修复后重跑本安装器。"
    exit 1
fi

echo "[5/8] 安装监听器本体..."
install -m 755 "$SRC/wooking-power-listener.sh" /usr/local/bin/wooking-power-listener

echo "[6/8] 安装 KDE 会话启动 hook（~/.config/plasma-workspace/env/，非 autostart）..."
USER_NAME="${SUDO_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
if [ -z "$USER_HOME" ]; then
    USER_HOME="/home/$USER_NAME"
fi
HOOK_DIR="$USER_HOME/.config/plasma-workspace/env"
mkdir -p "$HOOK_DIR"
install -m 755 "$SRC/wooking-power-hook.sh" "$HOOK_DIR/wooking-power.sh"
chown "$USER_NAME":"$(id -gn "$USER_NAME")" "$HOOK_DIR/wooking-power.sh"
echo "  已写入 $HOOK_DIR/wooking-power.sh"
echo "  Plasma 启动时自动拉起监听器（restore + 常驻监听）"

echo "[7/8] 同步当前电源模式..."
/usr/local/bin/wooking-power sync

echo "[8/8] 状态与验证入口..."
/usr/local/bin/wooking-power status
echo
echo "写入限值与实测值对照:"
/usr/local/bin/wooking-verify sample
echo
echo "=== 安装完成 ==="
echo "触发方式: Plasma 系统设置 -> 电源管理（或电池小程序）切档时，监听器调用"
echo "  sudo -n /usr/local/bin/wooking-power apply <profile>"
echo "并弹出通知（省电 35W / 平衡 45W / 性能 55W）。"
echo "实测验证（加载 CPU 约 8 秒，对比 35W/55W）:"
echo "  sudo /usr/local/bin/wooking-verify run"
echo "注意: 写入限值成功不等于实测功耗变化，以上 run 命令给出实测结论。"
