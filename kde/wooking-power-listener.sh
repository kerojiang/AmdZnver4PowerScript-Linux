#!/bin/bash
# WOOKING X16：KDE Plasma 电源模式变化时同步 EC TDPF + ryzenadj PPT。
# 纯 bash 实现，无 Python/GI 依赖：
#   事件源: gdbus monitor 监听 power-profiles-daemon 的 PropertiesChanged 信号
#           （KDE 设置插电/断电自动切档、UI 切档、powerprofilesctl 均走这一信号）
#   读档位: busctl get-property ActiveProfile
#   防抖:   0.6s 内排干后续信号后只写一次
# 用法: /usr/local/bin/wooking-power-listener （前台运行，Ctrl-C 退出）
set -u

BUS_NAME="org.freedesktop.UPower.PowerProfiles"
OBJ_PATH="/org/freedesktop/UPower/PowerProfiles"
WOO="/usr/local/bin/wooking-power"
DEBOUNCE=0.6
LAST=""

log() {
    # 仅输出到 stdout（hook 启动时重定向到 /dev/null），不写任何日志文件
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*"
}

notify() {
    command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -a "WOOKING Power" -t 5000 "$1" "$2" \
        >/dev/null 2>&1 || true
}

get_profile() {
    # busctl 输出形如: s "performance"
    busctl get-property "$BUS_NAME" "$OBJ_PATH" "$BUS_NAME" ActiveProfile \
        2>/dev/null | sed -E 's/^s "([^"]+)".*/\1/'
}

apply() {
    local profile="$1" source="$2" name watts out rc
    case "$profile" in
        power-saver) name="省电模式"; watts=35 ;;
        balanced)    name="平衡模式"; watts=45 ;;
        performance) name="性能模式"; watts=55 ;;
        *) log "忽略未知 profile: $profile" ;;
    esac
    [ -n "$name" ] || return 0
    if [ "$profile" = "$LAST" ]; then
        log "profile=$profile 未变化，跳过重复写入"
        return 0
    fi
    LAST="$profile"
    log "profile=$profile source=$source -> 目标 ${watts}W"
    out="$(sudo -n "$WOO" apply "$profile" 2>&1)"
    rc=$?
    log "apply rc=$rc $(echo "$out" | head -c 200 | tr '\n' ' ')"
    if [ "$source" != "startup" ]; then
        if [ $rc -eq 0 ]; then
            notify "电源模式已同步" "$name · 目标功耗 ${watts}W"
        else
            notify "功耗设置失败" "$name · $(echo "$out" | head -c 120)"
        fi
    fi
}

ppd_ready() {
    [ -n "$(get_profile)" ]
}

main() {
    log "已启动，等待 power-profiles-daemon 服务就绪"
    while true; do
        # 等待 PPD 就绪（仅在服务缺席时以 2s 间隔探测，正常状态零轮询）
        until ppd_ready; do
            sleep 2
        done
        log "PPD 已就绪，开始监听 PropertiesChanged ($BUS_NAME)"
        LAST=""
        # 开机恢复：按 EC TDPF 里保留的上次档位写 SMU（PPD 开机总是回到
        # balanced，所以不能用 sync 恢复用户上次的选择）
        out="$(sudo -n "$WOO" restore 2>&1)"
        rc=$?
        log "startup restore rc=$rc $(echo "$out" | head -c 200 | tr '\n' ' ')"
        LAST="$(get_profile)"
        # gdbus monitor 是事件驱动：每个信号一行 stdout
        gdbus monitor --system --dest "$BUS_NAME" \
            --object-path "$OBJ_PATH" 2>/dev/null |
        while IFS= read -r line; do
            case "$line" in
                *PropertiesChanged*)
                    # 防抖：吸干 0.6s 内的后续信号行，静止后再读最终档位
                    while IFS= read -t $DEBOUNCE -r _drain; do :; done
                    apply "$(get_profile)" "dbus"
                    ;;
            esac
        done
        # monitor 断开（PPD 重启/系统总线抖动）则重连
        log "gdbus monitor 断开，2s 后重连"
        sleep 2
    done
}

main "$@"
