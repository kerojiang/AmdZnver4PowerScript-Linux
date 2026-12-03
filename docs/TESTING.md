# 测试与验证方法

本项目区分三种「成功」，混淆它们是排障困难的主要原因：

| 层次 | 含义 | 验证手段 |
| :-- | :-- | :-- |
| 调用成功 | `ryzenadj` 返回 0 | 脚本日志里的 `rc=0` |
| 写入成功 | 限值进入了 SMU 寄存器 | `ryzenadj --info` 的 `PPT LIMIT` 字段 |
| **实际生效** | CPU 真的按新功耗跑 | RAPL `energy_uj` 硬件计数 |

只有第三层才是用户想要的结果。前两层失败容易发现，第三层失败很隐蔽——限值写着 55W，实际跑 45W，日志全绿。

## 验证工具：wooking-verify

安装位置 `/usr/local/bin/wooking-verify`（源文件 `gnome/verify-power`）。

### sample：对照三组数据

```bash
sudo wooking-verify sample
```

输出结构：

```
=== 写入限值 vs 实测功率 ===
STAPM LIMIT      =    55.00 W   <- 写入限值
STAPM VALUE      =    54.20 W   <- SMU 实测
PPT LIMIT FAST   =    55.00 W   <- 写入限值
PPT VALUE FAST   =    53.80 W   <- SMU 实测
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

流程：设 35W → 等 4s 稳定 → 加载 CPU 8s 同时采 RAPL → 设 55W → 重复 → 对比差值 → 恢复原档位。

判定逻辑（`cmd_run` 函数末尾）：

```python
delta = high - low            # 55W 档实测 - 35W 档实测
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

输出 `KEY=VALUE` 格式，供脚本消费。压测脚本里的 `RAPL_PACKAGE_W` 就是这个来源：

```bash
sudo -n wooking-verify sample-kv | sed -n 's/^RAPL_PACKAGE_W=//p'
```

RAPL 采样窗口 2 秒（`rapl_power(2.0)`），不是瞬时值。

## 压测脚本对比

三个脚本都会在 `trap cleanup EXIT INT TERM` 里恢复 55W 档，Ctrl-C 也能正确清理。

### max-power-probe.sh — 探测上限

```bash
sudo bash max-power-probe.sh
```

阶梯 65W → 80W → 100W，每档 CPU 满载 90 秒。**逐档判定，遇到不稳定立即 break**（不再往上试）。

每档的失败条件：

```
Tctl >= 95°C                    → 温度墙，标记不稳定
实际功率 < 目标 × 0.7           → 供电受限，标记不稳定
```

第二个条件很重要：当适配器功率不足时，SMU 的限值虽然写着 80W，实际只能跑到 55W，此时温度不涨但功耗上不去。只判温度会误判为「稳定」。

输出结论形如：

```
插电状态下 CPU 可稳定运行的最大功耗档: 80W（更高档位未通过稳定性判定）
```

若 100W 也通过了，说明上限还没探到，需要改 `STEPS_MW` 继续往上。

### test-65w-stability.sh — 单档验证

```bash
sudo bash test-65w-stability.sh 600
```

**只验证不写入**。前提是先用 `ryzenadj` 手动把四个限值设到 65000：

```bash
sudo /usr/local/lib/wooking/ryzenadj \
    --stapm-limit=65000 --fast-limit=65000 \
    --slow-limit=65000 --apu-slow-limit=65000 --tctl-temp=95
```

负载是 CPU 全核 + `vkcube` ×3（需要图形会话和 `vkcube`）。跑满时长且温度未撞墙 → 判稳定；中途撞 95°C → 判不稳定。

还会统计电池净变化（`charge_now` 差值），判定适配器是否够用。

### full-power-test.sh — 整机功率

```bash
sudo bash full-power-test.sh 600
```

目的是回答「这台机器插电能跑到 100W 吗」。测量 CPU 包功率（RAPL）+ GPU 功率（`amdgpu` hwmon `power1_average`），求 SoC 合计峰值。

判定基准写在脚本输出里，因为这是个**估算**而非直接测量：

```
整机功率判定基准: ACAD 电源接口无电压/电流寄存器可读，无法直接测整机输入功率；
  SoC 合计(CPU包+GPU) + 平台开销(内存/主板/屏幕约 10-15W) ≈ 整机输入功率。
```

结论阈值：SoC >= 100W 判达标；85-100W 判「加上平台开销后接近或达到」；< 85W 判未达标。

## 关于「功率计数器回显限值」

`test-65w-stability.sh` 的输出里有一句提示：

```
提醒: 功率计数器在本机存在回显限值的嫌疑, 最终以墙插功率表为准
```

这不是免责声明，是实测发现的问题：某些情况下 SMU 的 `PPT VALUE` 字段会紧跟 `PPT LIMIT` 变化，但实际 CPU 功耗并未同步变化（可能是 PM table 未刷新，或固件在回显设定值）。

这就是为什么所有实测判定都基于 **RAPL**：`/sys/class/powercap/intel-rapl:0/energy_uj` 是 CPU 内部的独立能量累加器，由硬件维护，不经过 SMU 的报告路径。它测的是真实消耗的能量，无法被固件伪造。

**最可靠的验证仍然是墙插功率表**，尤其是判断「整机是否达到 100W」这类涉及适配器的问题。软件计数器能给出一致的相对结论（55W 比 35W 高），但绝对值的可信度不如外接仪表。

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
