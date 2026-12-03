#!/bin/bash
# WOOKING X16：KDE Plasma 会话启动 hook（非 autostart、非 systemd）。
# Plasma 启动时 source ~/.config/plasma-workspace/env/*.sh，
# 本脚本以独立会话拉起监听器：
#   启动即 restore（读 EC TDPF 保留的上次档位写回 SMU，修复开机低频），
#   之后常驻监听 PPD PropertiesChanged（切档/插拔电自动同步功耗）。
setsid nohup /usr/local/bin/wooking-power-listener >/dev/null 2>&1 &
