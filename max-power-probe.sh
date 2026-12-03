#!/usr/bin/env bash
# WOOKING X16 插电 CPU 最大稳定功耗探测
# 逐档提升 SMU 功耗限值（65W -> 80W -> 100W），每档 CPU 满载 90s，
# 用 RAPL 硬件计数 + k10temp 温度判断该档是否"稳定"（不撞温度墙）。
# 结束后自动恢复 performance 55W 档。
# 用法: sudo bash max-power-probe.sh
set -u
RYZENADJ=/usr/local/lib/wooking/ryzenadj
VERIFY=/usr/local/bin/wooking-verify
STEP_SEC=90
STEPS_MW=(65000 80000 100000)
LOAD_PIDS=()
CUR_MW=0

TCTL_FILE=""
for d in /sys/class/hwmon/hwmon*; do
    if [ "$(cat "$d/name" 2>/dev/null)" = "k10temp" ]; then
        TCTL_FILE=$(ls "$d"/temp*_input 2>/dev/null | head -1)
        break
    fi
done
[ -n "$TCTL_FILE" ] || TCTL_FILE=/sys/class/hwmon/hwmon6/temp1_input

tctl() {
    cat "$TCTL_FILE" 2>/dev/null || echo 0
}

cleanup() {
    for p in "${LOAD_PIDS[@]:-}"; do kill "$p" 2>/dev/null; done
    if [ "$CUR_MW" -gt 0 ] 2>/dev/null; then
        /usr/local/bin/wooking-power apply performance >/dev/null 2>&1
    fi
    echo "=== 清理完成：负载已停，已恢复 55W performance 档 ==="
}
trap cleanup EXIT INT TERM

start_cpu_load() {
    local n; n=$(nproc)
    for _ in $(seq "$n"); do
        bash -c 'while :; do :; done' &
        LOAD_PIDS+=($!)
    done
}

stop_cpu_load() {
    for p in "${LOAD_PIDS[@]:-}"; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
    LOAD_PIDS=()
}

# RAPL 平均功率：读 energy_uj 差值（root 可直接读）
rapl_w() {
    local e1 e2
    e1=$(cat /sys/class/powercap/intel-rapl:0/energy_uj 2>/dev/null) || { echo 0; return; }
    sleep 5
    e2=$(cat /sys/class/powercap/intel-rapl:0/energy_uj 2>/dev/null) || { echo 0; return; }
    awk -v a="$e1" -v b="$e2" 'BEGIN{printf "%.1f", (b-a)/5000000}'
}

set_limits() {
    local mw=$1
    CUR_MW=$mw
    "$RYZENADJ" --stapm-limit=$mw --fast-limit=$mw \
        --slow-limit=$mw --apu-slow-limit=$mw --tctl-temp=95 >/dev/null 2>&1
}

batt_status() { cat /sys/class/power_supply/BATT/status 2>/dev/null; }
batt_current_w() {
    local c u
    c=$(cat /sys/class/power_supply/BATT/current_now 2>/dev/null)
    u=$(cat /sys/class/power_supply/BATT/voltage_now 2>/dev/null)
    [ -n "$c" ] && [ -n "$u" ] && awk -v c="$c" -v u="$u" 'BEGIN{printf "%+.1f", c*u/1000000000000}'
}

echo "=== 插电 CPU 最大稳定功耗探测（每档 ${STEP_SEC}s，阶梯: 65/80/100W）==="
echo "适配器状态: AC=$(cat /sys/class/power_supply/ACAD/online) 电池=$(batt_status) 电流=$(batt_current_w)W"
echo

BEST=0
for MW in "${STEPS_MW[@]}"; do
    W=$((MW / 1000))
    echo "--- 档位: ${W}W ---"
    set_limits "$MW"
    sleep 1
    # 阶梯判定：该档 RAPL 均值与温度
    SUM=0; N=0; PEAK_T=0; PEAK_P=0; THROTTLED=0
    start_cpu_load
    DEADLINE=$((SECONDS + STEP_SEC))
    while [ $SECONDS -lt $DEADLINE ]; do
        P=$(rapl_w)
        T=$(tctl)
        SUM=$(awk -v s="$SUM" -v p="$P" 'BEGIN{printf "%.1f", s+p}')
        N=$((N + 1))
        [ "$(awk -v p="$P" -v m="$PEAK_P" 'BEGIN{print (p>m)?1:0}')" = 1 ] && PEAK_P=$P
        [ "$(awk -v t="$T" -v m="$PEAK_T" 'BEGIN{print (t>m)?1:0}')" = 1 ] && PEAK_T=$T
        # 撞温度墙判定：Tctl >= 95°C 即节流
        if [ "$(awk -v t="$T" 'BEGIN{print (t>=95000)?1:0}')" = 1 ]; then
            THROTTLED=1
            echo "  Tctl 达 $(awk -v t="$T" 'BEGIN{printf "%.1f", t/1000}')°C，温度墙触发，停止该档"
            break
        fi
        # 实际功率远低于目标（供电/VRM 卡住）
        if [ $N -ge 4 ] && [ "$(awk -v p="$P" -v w="$W" 'BEGIN{print (p < w*0.7)?1:0}')" = 1 ]; then
            echo "  实际功率 ${P}W 远低于目标 ${W}W（疑似供电受限），停止该档"
            THROTTLED=1
            break
        fi
        echo "  [${SECONDS}s] CPU=${P}W  Tctl=$(awk -v t="$T" 'BEGIN{printf "%.1f", t/1000}')°C  电池=$(batt_status) $(batt_current_w)W"
    done
    stop_cpu_load
    AVG=$(awk -v s="$SUM" -v n="$N" 'BEGIN{if(n>0) printf "%.1f", s/n; else print 0}')
    if [ "$THROTTLED" = 0 ]; then
        echo "  => ${W}W 档稳定: 平均 ${AVG}W / 峰值 ${PEAK_P}W / Tctl 峰值 $(awk -v t="$PEAK_T" 'BEGIN{printf "%.1f", t/1000}')°C"
        BEST=$W
    else
        echo "  => ${W}W 档不稳定: 平均 ${AVG}W / 峰值 ${PEAK_P}W / Tctl 峰值 $(awk -v t="$PEAK_T" 'BEGIN{printf "%.1f", t/1000}')°C"
        break
    fi
    echo
    sleep 8   # 档间冷却
done

echo
echo "=== 结论 ==="
if [ "$BEST" -gt 0 ]; then
    NEXT=$((BEST + 15))
    echo "插电状态下 CPU 可稳定运行的最大功耗档: ${BEST}W（更高档位未通过稳定性判定）"
    echo "（若 100W 通过则说明上限还没探到，可修改 STEPS_MW 继续向上探测）"
else
    echo "所有档位都未稳定，请查看上方逐档输出"
fi
echo "电池供电检查: 探测过程全程记录电池状态（若出现 Discharging 即适配器功率不足）"
