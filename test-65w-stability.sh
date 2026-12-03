#!/usr/bin/env bash
# WOOKING X16 稳定性验证：CPU 65W 限值 + GPU 满载
# 前提: 已由用户执行 sudo ryzenadj 把四个限值写到 65000（脚本只验证不写入）
# 行为: CPU 16 线程满载 + vkcube x3 GPU 满载，每 5s 采样，
#       Tctl >= 95°C 立即停止并判不稳定；跑满时长判稳定。
#       无论哪种结束方式都自动恢复 55W performance 档。
# 用法: bash test-65w-stability.sh [时长秒，默认600]
set -u
DURATION=${1:-600}
WOO="/usr/local/bin/wooking-power"
VERIFY_KV="/usr/local/bin/wooking-verify sample-kv"

# k10temp 定位（按 name 找，不依赖 hwmon 编号）
TCTL_FILE=""
for d in /sys/class/hwmon/hwmon*; do
    if [ "$(cat "$d/name" 2>/dev/null)" = "k10temp" ]; then
        TCTL_FILE=$(ls "$d"/temp*_input 2>/dev/null | head -1)
        break
    fi
done
[ -n "$TCTL_FILE" ] || TCTL_FILE=/sys/class/hwmon/hwmon6/temp1_input
GPU_PW=$(ls /sys/class/drm/card[0-9]*/device/hwmon/hwmon*/power1_average 2>/dev/null | head -1)
GPU_BUSY=$(ls /sys/class/drm/card[0-9]*/device/gpu_busy_percent 2>/dev/null | head -1)

CPU_PIDS=(); GPU_PIDS=()
PEAK_P=0; SUM_P=0; N=0; PEAK_T=0; PEAK_GPU=0; PEAK_FREQ=0
THROTTLED=0; BATT_DRAINED=0; START=$SECONDS
BATT_CHARGE=/sys/class/power_supply/BATT/charge_now
C1=$(cat "$BATT_CHARGE" 2>/dev/null); C1=${C1:-0}
MIN_BW=0

cleanup() {
    for p in "${CPU_PIDS[@]:-}" "${GPU_PIDS[@]:-}"; do kill "$p" 2>/dev/null; done
    sudo -n "$WOO" apply performance >/dev/null 2>&1
    echo "=== 清理：负载已停，已恢复 55W performance 档 ==="
}
trap cleanup EXIT INT TERM

start_load() {
    local n; n=$(nproc)
    for _ in $(seq "$n"); do
        bash -c 'while :; do :; done' & CPU_PIDS+=($!)
    done
    for _ in 1 2 3; do
        vkcube >/dev/null 2>&1 & GPU_PIDS+=($!)
    done
}

batt_w() {
    local c u
    c=$(cat /sys/class/power_supply/BATT/current_now 2>/dev/null)
    u=$(cat /sys/class/power_supply/BATT/voltage_now 2>/dev/null)
    awk -v c="${c:-0}" -v u="${u:-0}" 'BEGIN{printf "%+.1f", c*u/1000000000000}'
}
batt_status() { cat /sys/class/power_supply/BATT/status 2>/dev/null; }

echo "=== CPU 65W + GPU 满载稳定性验证 (${DURATION}s, 温度墙 95°C) ==="
echo "提醒: 功率计数器在本机存在回显限值的嫌疑, 最终以墙插功率表为准"
echo "开始前温度: $(awk -v t="$(cat $TCTL_FILE)" 'BEGIN{printf "%.1f", t/1000}')°C"
start_load
sleep 5

while [ $((SECONDS - START)) -lt "$DURATION" ]; do
    ELAPSED=$((SECONDS - START))
    P=$(sudo -n $VERIFY_KV 2>/dev/null | sed -n 's/^RAPL_PACKAGE_W=//p')
    P=${P:-0}
    G=$(cat "$GPU_PW" 2>/dev/null); G=${G:-0}
    G=$(awk -v g="$G" 'BEGIN{printf "%.1f", g/1000000}')
    GB=$(cat "$GPU_BUSY" 2>/dev/null); GB=${GB:-0}
    T=$(cat "$TCTL_FILE" 2>/dev/null); T=${T:-0}
    F=$(cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq 2>/dev/null | sort -n | tail -1)
    BW=$(batt_w); BS=$(batt_status)

    SUM_P=$(awk -v s="$SUM_P" -v p="$P" 'BEGIN{printf "%.1f", s+p}')
    N=$((N+1))
    [ "$(awk -v p="$P" -v m="$PEAK_P" 'BEGIN{print (p>m)?1:0}')" = 1 ] && PEAK_P=$P
    [ "$(awk -v t="$T" -v m="$PEAK_T" 'BEGIN{print (t>m)?1:0}')" = 1 ] && PEAK_T=$T
    [ "$(awk -v g="$G" -v m="$PEAK_GPU" 'BEGIN{print (g>m)?1:0}')" = 1 ] && PEAK_GPU=$G
    [ "$(awk -v f="$F" -v m="$PEAK_FREQ" 'BEGIN{print (f>m)?1:0}')" = 1 ] && PEAK_FREQ=$F
    case "$BS" in Discharging*) BATT_DRAINED=1 ;; esac
    # 最深放电功率（负值越大越深）
    if [ "$(awk -v b="$BW" -v m="$MIN_BW" 'BEGIN{print (b<m)?1:0}')" = 1 ]; then
        MIN_BW=$BW
    fi

    printf '[%s] %ds/%ds  CPU包=%sW  GPU=%sW  GPU占用=%s%%  Tctl=%s°C  频率峰=%dMHz  电池=%s %sW\n' \
        "$(date '+%H:%M:%S')" "$ELAPSED" "$DURATION" "$P" "$G" "$GB" \
        "$(awk -v t="$T" 'BEGIN{printf "%.1f", t/1000}')" \
        "$(awk -v f="$F" 'BEGIN{printf "%d", f/1000}')" "$BS" "$BW"

    if [ "$(awk -v t="$T" 'BEGIN{print (t>=95000)?1:0}')" = 1 ]; then
        THROTTLED=1
        echo "!! Tctl 达 $(awk -v t="$T" 'BEGIN{printf "%.1f", t/1000}')°C >= 95°C 温度墙, 提前终止"
        break
    fi
    sleep 5
done

AVG=$(awk -v s="$SUM_P" -v n="$N" 'BEGIN{if(n>0) printf "%.1f", s/n; else print 0}')
echo
echo "=== 稳定性结论 ==="
echo "运行时长:       $((SECONDS - START))s / ${DURATION}s"
if [ "$THROTTLED" = 1 ]; then
    echo "判定:           不稳定 —— Tctl 撞 95°C 温度墙"
else
    echo "判定:           稳定 —— 全程 Tctl 峰值 $(awk -v t="$PEAK_T" 'BEGIN{printf "%.1f", t/1000}')°C < 95°C"
fi
echo "CPU包功率均值:  ${AVG}W (峰值 ${PEAK_P}W)"
echo "GPU功率峰值:    ${PEAK_GPU}W"
echo "频率峰值:       $(awk -v f="$PEAK_FREQ" 'BEGIN{printf "%d", f/1000}')MHz"
if [ "$BATT_DRAINED" = 1 ]; then
    echo "电池:           期间出现过放电（最深 ${MIN_BW}W）—— 适配器功率不足"
else
    echo "电池:           全程未放电（最深瞬时 ${MIN_BW}W）—— 适配器功率充足"
fi
C2=$(cat "$BATT_CHARGE" 2>/dev/null); C2=${C2:-$C1}
awk -v a="$C1" -v b="$C2" 'BEGIN{printf "电池净变化:     %+.1f mAh（正=净充入, 负=净放出, 放电必为负）\n", (b-a)/1000}'
echo "备注: 请对照墙插功率表读数, 计数器数值可能为限值回显"
