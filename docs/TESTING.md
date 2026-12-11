# 测试与验证方法

本项目区分三种「成功」，混淆它们是排障困难的主要原因：

| 层次 | 含义 | 验证手段 |
| :-- | :-- | :-- |
| 调用成功 | `ryzenadj` 返回 0 | 脚本日志里的 `rc=0` |
| 写入成功 | 限值进入了 SMU 寄存器 | `ryzenadj --info` 的 `PPT LIMIT` 字段 |
| **实际生效** | CPU 真的按新功耗跑 | RAPL `energy_uj` 硬件计数 |

只有第三层才是用户想要的结果。前两层失败容易发现，第三层失败很隐蔽——限值写着 54W，实际跑 45W，日志全绿。

## 验证工具：wooking-verify

安装位置 `/usr/local/bin/wooking-verify`（源文件 `gnome/verify-power`）。

### sample：对照三组数据

```bash
sudo wooking-verify sample
```

输出结构：

```
=== 写入限值 vs 实测功率 ===
STAPM LIMIT      =    54.00 W   <- 写入限值
STAPM VALUE      =    53.20 W   <- SMU 实测
PPT LIMIT FAST   =    54.00 W   <- 写入限值
PPT VALUE FAST   =    52.80 W   <- SMU 实测
...
RAPL(package-0) 实测功率 = 52.340 W   <- 独立硬件计数
```

三列数据的关系：`LIMIT` 是写进去的，`VALUE` 是 SMU 自己算的（依赖 PM table 可读），`RAPL` 是独立于 AMD 体系的硬件计数器。**RAPL 最可信**，因为它不经过 SMU，不存在「回显限值」的可能。

若 PM table 不可读（`/dev/mem` 受限），会显示：

```
SMU PM table 不可用: PM table 内存映射失败（/dev/mem 受限），rc=1
RAPL(package-0) 实测功率 = ...
```

这种情况下 `VALUE` 字段全部缺失，但 RAPL 仍然可用——所以验证仍然能进行。

### run：实测对比两个档位

```bash
sudo wooking-verify run
```

流程：设 35W → 等 4s 稳定 → 加载 CPU 8s 同时采 RAPL → 设 54W → 重复 → 对比差值 → 恢复原档位。

判定逻辑（`cmd_run` 函数末尾）：

```python
delta = high - low            # 54W 档实测 - 35W 档实测
if delta >= threshold:        # 默认 2.0W
    return 0                  # 确认生效
if delta <= -threshold:
    return 1                  # 方向异常
return 1                      # 未能确认
```

「未能确认」和「确认失败」是两种不同结论，脚本分别输出：

- `实测确认：功耗确实随档位变化（依据 RAPL energy_uj 硬件计数）`
- `未找到对应依据，无法确认实测功耗变化；负载不足时 RAPL 不会拉开差距`

**失败最常见的原因不是配置错误，而是负载不足。** 8 秒的 Python 进程负载如果没跑满核心，两个档位的实测功耗都在 20W 左右，差值不足 2W，判定失败。可以用参数加大：

```bash
sudo wooking-verify run --load-seconds 20 --settle-seconds 6 --threshold 1.5
```

### sample-kv：机器可读

```bash
sudo wooking-verify sample-kv
```

输出 `KEY=VALUE` 格式，供脚本消费：

```bash
sudo -n wooking-verify sample-kv | sed -n 's/^RAPL_PACKAGE_W=//p'
```

RAPL 采样窗口 2 秒（`rapl_power(2.0)`），不是瞬时值。

## 关于「功率计数器回显限值」

实测发现的问题：某些情况下 SMU 的 `PPT VALUE` 字段会紧跟 `PPT LIMIT` 变化，但实际 CPU 功耗并未同步变化（可能是 PM table 未刷新，或固件在回显设定值）。

这就是为什么所有实测判定都基于 **RAPL**：`/sys/class/powercap/intel-rapl:0/energy_uj` 是 CPU 内部的独立能量累加器，由硬件维护，不经过 SMU 的报告路径。它测的是真实消耗的能量，无法被固件伪造。

**最可靠的验证仍然是墙插功率表**，尤其是判断「整机是否达到 100W」这类涉及适配器的问题。软件计数器能给出一致的相对结论（54W 比 35W 高），但绝对值的可信度不如外接仪表。

## 测试清单

改动代码后的最小验证流程：

```bash
# 1. 环境预检
sudo python3 gnome/ryzenadj-check

# 2. 只读状态正常
sudo wooking-power status

# 3. 三个档位都能写（不加载，只看限值是否进入 SMU）
for p in power-saver balanced performance; do
    sudo wooking-power apply $p
    sudo wooking-verify sample | grep -E "LIMIT FAST|RAPL"
done

# 4. 实测确认（关键）
sudo wooking-verify run

# 5. 桌面事件链路（在图形会话里操作电源模式，看日志）
#    GNOME: tail -f ~/.local/share/wooking-power/listener.log
#    KDE:   在终端前台运行 /usr/local/bin/wooking-power-listener

# 6. 重启后档位恢复
sudo reboot
# 登录后
sudo wooking-power status
```

第 4 步失败时不要继续后面的步骤——说明功耗没有实际生效，后面的测试都没有意义。

## 相关文档

- [README.md](../README.md) — 安装与使用
- [ARCHITECTURE.md](ARCHITECTURE.md) — 工作原理
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — 排障
