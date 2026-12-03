#!/bin/bash
# WOOKING X16 全功率压测：CPU 全核 + iGPU 满载，验证整机功率能否达到 100W。
#
# 负载:
#   CPU: nproc 个 bash 忙循环（每核一个）
#   GPU: vkcube x3（iGPU 3D 满载，需要当前图形会话）
# 测量（每 5 秒输出一次）:
#   CPU 包功率: RAPL energy_uj（经 sudo -n wooking-verify sample-kv，免密采样 2s）
#   GPU 功率:   amdgpu hwmon power1_average（微瓦）
#   GPU 占用:   gpu_busy_percent
#   CPU 温度:   k10temp Tctl
#   频率峰值:   各核 scaling_cur_freq 最大值
#   SoC 合计:   CPU 包功率 + GPU 功率（不含内存/主板等平台开销）
#   电池状态:   BATT status + 电流方向/功率 -> 判断充电口功率是否不足、电池是否补电
# 停止条件:
#   运行满 DURATION 秒（默认 600 = 10 分钟）或 Tctl >= 95°C 或 Ctrl-C
#
# 用法: full-power-test.sh [运行秒数]
set -u
DURATION="${1:-600}"
INTERVAL=5
TEMP_STOP=95000   # 毫摄氏度

# ---- 定位传感器（动态查找，不硬编码 hwmon 编号）----
find_hwmon_by_name() {
    local n
    for h in /sys/class/hwmon/hwmon*; do
        [ "$(cat "$h/name" 2>/dev/null)" = "$1" ] && { echo "$h"; return 0; }
    done
    return 1
}
K10=$(find_hwmon_by_name k10temp)
GPU_PWR=$(ls /sys/class/drm/card[0-9]*/device/hwmon/hwmon*/power1_average 2>/dev/null | head -1)
GPU_BUSY=$(ls /sys/class/drm/card[0-9]*/device/gpu_busy_percent 2>/dev/null | head -1)
BATT_PSI=/sys/class/power_supply/BATT
VERIFY_KV="/usr/local/bin/wooking-verify"
CPU_PIDS=()
GPU_PIDS=()
PEAK_CPU=0; PEAK_GPU=0; PEAK_SUM=0; PEAK_TEMP=0; PEAK_FREQ=0
REACHED=0
DISCHARGE_COUNT=0; DISCHARGE_MAX_W=0

cleanup() {
    trap - INT TERM EXIT
    echo ""
    echo "=== 停止负载 ==="
    for p in "${CPU_PIDS[@]:-}" "${GPU_PIDS[@]:-}"; do
        kill "$p" 2>/dev/null
    done
    wait 2>/dev/null
    summary
    exit 0
}
trap cleanup INT TERM EXIT

summary() {
    echo "=== 压测结果汇总 ==="
    printf 'CPU 包功率峰值: %.1f W\n' "$PEAK_CPU"
    printf 'GPU 功率峰值:   %.1f W\n' "$PEAK_GPU"
    printf 'SoC 合计峰值(CPU+GPU): %.1f W\n' "$PEAK_SUM"
    printf 'Tctl 温度峰值:  %.1f °C\n' "$(echo "$PEAK_TEMP" | awk '{print $1/1000}')"
    printf '频率峰值:       %d MHz\n' "$(awk -v f="$PEAK_FREQ" 'BEGIN{printf "%d", f/1000}')"
    echo "运行原因: $( [ "$REACHED" = 1 ] && echo "温度达 95°C 上限" || echo "时长结束/Ctrl-C" )"
    if [ "$DISCHARGE_COUNT" -gt 0 ]; then
        echo "充电口判定: 功率不足 —— 压测中电池放电补电 ${DISCHARGE_COUNT} 个采样点，放电功率峰值 ${DISCHARGE_MAX_W}W"
    else
        echo "充电口判定: 功率充足 —— 全程电池未放电（无补电）"
    fi
    echo "整机功率判定基准: ACAD 电源接口无电压/电流寄存器可读，无法直接测整机输入功率；"
    echo "  SoC 合计(CPU包+GPU) + 平台开销(内存/主板/屏幕约 10-15W) ≈ 整机输入功率。"
    awk -v s="$PEAK_SUM" 'BEGIN {
        if (s >= 100)      print "结论: SoC 合计峰值 >= 100W，整机功率达到 100W"
        else if (s >= 85)  print "结论: SoC 合计峰值 " s "W，加上平台开销后整机接近或达到 100W"
        else               print "结论: SoC 合计峰值 " s "W，整机功率未达到 100W"
    }'
}

now_ms() { date +%s; }

echo "=== 全功率压测开始: ${DURATION}s, 每 ${INTERVAL}s 输出, Tctl>=95°C 自动停止 ==="

# 压测前置：切到性能 55W 档（免密）
sudo -n /usr/local/bin/wooking-power apply performance >/dev/null 2>&1
echo "已设置 performance 55W 档"

# CPU 负载：每逻辑核一个忙循环
for _ in $(seq 1 "$(nproc)"); do
    bash -c 'while :; do :; done' &
    CPU_PIDS+=($!)
done

# GPU 负载：vkcube x3（需要图形会话）
if [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ] && command -v vkcube >/dev/null 2>&1; then
    for _ in 1 2 3; do
        vkcube >/dev/null 2>&1 &
        GPU_PIDS+=($!)
    done
    echo "GPU 负载: vkcube x3"
else
    echo "警告: 无图形会话或 vkcube 不可用，仅测 CPU"
fi

START=$(now_ms)
while :; do
    sleep "$INTERVAL"
    ELAPSED=$(( $(now_ms) - START ))

    # CPU 包功率（verify-kv 内部 RAPL 采样 2s）
    RAPL_W=$(sudo -n "$VERIFY_KV" sample-kv 2>/dev/null | sed -n 's/^RAPL_PACKAGE_W=//p')
    [ -n "$RAPL_W" ] || RAPL_W=0

    # GPU 功率（微瓦 -> 瓦）
    GPU_W=0
    [ -n "$GPU_PWR" ] && GPU_W=$(awk -v u="$(cat "$GPU_PWR" 2>/dev/null || echo 0)" 'BEGIN{printf "%.1f", u/1000000}')

    # GPU 占用
    GBUSY=$( [ -n "$GPU_BUSY" ] && cat "$GPU_BUSY" 2>/dev/null || echo "?")

    # 温度
    TEMP=$(cat "$K10/temp1_input" 2>/dev/null || echo 0)

    # 频率峰值
    FREQ=$(cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq 2>/dev/null \
        | sort -n | tail -1)

    # 电池状态：status + 电流方向 -> 充电口是否不足、电池是否补电
    # 电流约定: 多数 EC 放电为负、充电为正；status=Discharging 时按放电计
    BSTAT=$(cat "$BATT_PSI/status" 2>/dev/null || echo "?")
    BI=$(cat "$BATT_PSI/current_now" 2>/dev/null || echo 0)
    BV=$(cat "$BATT_PSI/voltage_now" 2>/dev/null || echo 0)
    BW=$(awk -v i="$BI" -v v="$BV" 'BEGIN{printf "%.1f", i*v/1000000000000}')
    case "$BSTAT" in
        Discharging)
            BTAG="放电补电"
            DISCHARGE_COUNT=$((DISCHARGE_COUNT + 1))
            ABW=$(awk -v w="$BW" 'BEGIN{print (w<0)?-w:w}')
            DISCHARGE_MAX_W=$(awk -v a="$DISCHARGE_MAX_W" -v b="$ABW" 'BEGIN{print (b>a)?b:a}')
            ;;
        Charging)   BTAG="充电中" ;;
        "Not charging")
            # 电流为正=流入电池(未放电)；为负=流出(实际在放电)
            if awk -v w="$BW" 'BEGIN{exit (w<0)?0:1}'; then
                BTAG="放电补电"
                DISCHARGE_COUNT=$((DISCHARGE_COUNT + 1))
                ABW=$(awk -v w="$BW" 'BEGIN{print -w}')
                DISCHARGE_MAX_W=$(awk -v a="$DISCHARGE_MAX_W" -v b="$ABW" 'BEGIN{print (b>a)?b:a}')
            else
                BTAG="未放电"
            fi
            ;;
        Full)       BTAG="已满" ;;
        *)          BTAG="$BSTAT" ;;
    esac

    SUM=$(awk -v a="$RAPL_W" -v b="$GPU_W" 'BEGIN{printf "%.1f", a+b}')

    # 峰值更新
    PEAK_CPU=$(awk -v a="$PEAK_CPU" -v b="$RAPL_W" 'BEGIN{print (b>a)?b:a}')
    PEAK_GPU=$(awk -v a="$PEAK_GPU" -v b="$GPU_W" 'BEGIN{print (b>a)?b:a}')
    PEAK_SUM=$(awk -v a="$PEAK_SUM" -v b="$SUM" 'BEGIN{print (b>a)?b:a}')
    [ "$TEMP" -gt "$PEAK_TEMP" ] && PEAK_TEMP=$TEMP
    [ "$FREQ" -gt "$PEAK_FREQ" ] 2>/dev/null && PEAK_FREQ=$FREQ

    printf '[%s] %ds/%ds  CPU包=%.1fW  GPU=%.1fW  SoC合计=%sW  GPU占用=%s%%  Tctl=%.1f°C  频率峰=%dMHz  电池=%s %sW\n' \
        "$(date '+%H:%M:%S')" "$ELAPSED" "$DURATION" \
        "$RAPL_W" "$GPU_W" "$SUM" "$GBUSY" \
        "$(awk -v t="$TEMP" 'BEGIN{printf "%.1f", t/1000}')" \
        "$(awk -v f="$FREQ" 'BEGIN{printf "%d", f/1000}')" \
        "$BTAG" "$BW"

    # 停止条件
    if [ "$TEMP" -ge "$TEMP_STOP" ]; then
        REACHED=1
        echo "Tctl 达到 95°C，停止压测"
        break
    fi
    if [ "$ELAPSED" -ge "$DURATION" ]; then
        echo "运行时长已满 ${DURATION}s，停止压测"
        break
    fi
done

cleanup
