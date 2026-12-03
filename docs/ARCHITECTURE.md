# 架构说明

本文档解释设计上的关键决策、为什么采用当前结构，以及如何移植到其他机型。

## 为什么需要双写（EC + SMU）

AMD 移动平台的功耗上限由**两个独立的层**共同决定：

```
┌─────────────────────────────────────────────┐
│  应用层 / 压测负载                            │
├─────────────────────────────────────────────┤
│  SMU (System Management Unit)  PPT 限值      │  ← ryzenadj 写这里
│   STAPM / FAST / SLOW / APU 四个时间常数     │     经 /dev/mem 写 SMU 邮箱
├─────────────────────────────────────────────┤
│  EC (Embedded Controller)  TDPF 字段         │  ← 直接写 debugfs
│   偏移 0x0A，一个字节，断电不丢               │
├─────────────────────────────────────────────┤
│  固件 / BIOS 默认值                           │
└─────────────────────────────────────────────┘
```

只写 SMU 的结果：EC 会在某些事件（恢复供电、风扇状态变化、S3 唤醒）后把 SMU 限值刷回 TDPF 对应的默认值，表现为「设了 55W，过一会又回到 45W」。

只写 EC 的结果：EC 只改固件层的上限，SMU 里当前生效的 PPT 寄存器还是旧值，在下次 SMU 重置之前不会变。

所以两处都要写。顺序是先写 EC（让固件层认可这个上限），再写 SMU（让内核层实际执行），最后写 PPD（让 UI 显示一致）。

## 为什么用 EC TDPF 存状态

需要跨重启记住「用户上次选的档位」。可选方案：

| 方案 | 问题 |
| :-- | :-- |
| PPD 的 `ActiveProfile` | 每次开机强制重置为 `balanced`，不可靠 |
| 自己写一个状态文件 | 需要设计清理逻辑，且多一层不确定状态 |
| **EC TDPF** | 本来就是固件用来存这个值的，断电保持，无额外状态 |

EC TDPF 是穷举式的三值枚举（`0x23`/`0x2D`/`0x37`），天然不会出现非法值。`detect_level()` 里对非法值做了兜底：回退到读 PPD，再回退到 `0x23`。

## 为什么不用守护进程

最初版本用的是 systemd service + 1 秒轮询。废弃原因：

1. **功耗开销与目的矛盾**。为了省电而运行一个持续唤醒 CPU 的轮询进程。
2. **响应延迟**。1 秒轮询意味着切档后有最多 1 秒的延迟，用户能感知到。
3. **启动时序问题**。systemd service 需要处理「PPD 还没准备好的时候自己先起来了」的竞态。

改为事件驱动后：三种桌面的实现不同，但都是「订阅 PPD 的 `PropertiesChanged` 信号 → 触发时执行一次」。空闲时进程阻塞在 `read()` 上，不占 CPU。

## 三种桌面实现的差异

| | Noctalia (Quickshell) | GNOME | KDE Plasma |
| :-- | :-- | :-- | :-- |
| 事件源 | Noctalia 内置 hook 系统 | GIO `signal_subscribe` | `gdbus monitor` |
| 实现语言 | 配置（TOML） | Python + PyGObject | 纯 bash |
| 启动方式 | Quickshell 配置加载 | XDG autostart | Plasma `plasma-workspace/env` hook |
| 是否需要 Python | 否 | 是（含 GObject 绑定） | 否 |

KDE 版用纯 bash 是为了避免在 Plasma 环境里引入 PyGObject 依赖——很多精简安装的 Plasma 系统没有装 `python-gobject`。代价是 bash 里要用 `read -t 0.6` 做防抖，比 GLib 的 `timeout_add` 粗糙，但够用。

Noctalia 版最简单，因为 Quickshell 自带 hook 机制，只需要一份 TOML 配置。

## 防抖与回环

回环的来源：

```
apply 55
  → ec_write_tdpf(0x37)         # 触发 EC 事件（一般不产生 D-Bus 信号）
  → set_ppt(55000)              # 改 SMU
  → set_ppd("performance")      # ← 这一步会发出 power_profile_changed
      → 监听器收到信号
      → apply 55  ← 回环
```

两道防护：

**第一道：`set_ppd()` 里的幂等判断**

```python
def set_ppd(mode):
    if read_ppd() == mode:
        return True   # 档位没变，不写，也就不发信号
    ...
```

这是最有效的一道。`apply performance` 在档位已经是 `performance` 时，完全不碰 PPD。

**第二道：监听器侧的防抖**

- GNOME：`DEBOUNCE_MS = 600`，用 `GLib.timeout_add`，重复信号会重置计时器。
- KDE：`read -t 0.6` 吸干后续信号行，静止后再读最终档位。
- 两者都有 `LAST` 变量记录上次应用的档位，相同则跳过。

防抖解决的不是回环本身，而是**切档瞬间 PPD 可能连发多个信号**（比如 UI 点击一次触发两三个 `PropertiesChanged`）导致的重复写入。

## 为什么用预编译 ryzenadj 而不是 DKMS 模块

`ryzen_smu` 内核模块提供了更干净的 SMU 访问接口，但：

1. 需要针对每个内核版本重新编译，内核更新后失效。
2. 在较新内核（如 6.10+）上经常因内核 API 变更而编译失败。
3. 需要维护 DKMS 配置和签名（如果启用 Secure Boot）。

`ryzenadj` 的 `/dev/mem` 后端不需要内核模块，只要 `CONFIG_DEVMEM=y` 且没有被 `CONFIG_STRICT_DEVMEM` 严格限制。代价是需要 root 权限（本来就需要）和可能的 `iomem=relaxed` 启动参数。

`ryzenadj-check` 会检查 `ryzen_smu` 是否存在：存在则报告版本号并要求 >= 0.1.7，不存在则说明「将回退到 /dev/mem 后端」——这是正常路径，不是错误。

## 如何确认你自己机器的 EC 偏移

**不要直接照抄 `0x0A`。** 确认方法：

1. **查公开资料**。搜索你的机型 + 「EC register map」或「TDPF」。同系列机型的 EC 布局往往共享。

2. **读原始 EC dump 对比**。在不同电源模式下各 dump 一次全文，diff 出变化的字节：

```bash
# 需要 root，且 ec_sys 已加载（只读不需要 write_support）
sudo dd if=/sys/kernel/debug/ec/ec0/io bs=1 count=256 2>/dev/null | xxd > /tmp/ec_45w.hex
# 切到另一个档位（BIOS 里改，或用厂商工具）
sudo dd if=/sys/kernel/debug/ec/ec0/io bs=1 count=256 2>/dev/null | xxd > /tmp/ec_55w.hex
diff /tmp/ec_45w.hex /tmp/ec_55w.hex
```

变化的那几个字节里，值落在「3 个互不相同的枚举」上的最可能是 TDPF。

3. **交叉验证**。确认找到的字节值与你 BIOS/厂商软件里看到的 TDP 值能对应上（比如 35W 对应某个值，55W 对应另一个）。

4. **改代码**。修改 `wooking-power` 顶部的 `LEVELS` 字典和两个函数里的 `0x0A`：

```python
LEVELS = {
    0x23: (35000, "power-saver"),    # ← 换成你机器的编码
    0x2D: (45000, "balanced"),
    0x37: (55000, "performance"),
}

def ec_read_tdpf():
    ...
    f.seek(0x0A)     # ← 换成你机器的偏移
```

**写之前先在只读状态下验证读取正确**（`sudo wooking-power status` 显示的档位是否与 BIOS 一致）。读对了再写，这是唯一安全的顺序。

## SMU 温度墙

`set_ppt()` 每次都会带 `--tctl-temp=95`，即把 SMU 的温度墙设到 95°C：

```python
cmd = [RYZENADJ,
       f"--stapm-limit={mw}", f"--fast-limit={mw}",
       f"--slow-limit={mw}", f"--apu-slow-limit={mw}",
       "--tctl-temp=95"]
```

这是一个**保护性设计**：如果不显式设置，SMU 可能沿用固件里的更高阈值，55W 档在高负载下会跑到更高的温度。95°C 是 Tjmax 附近但留有余量的值。压测脚本的停止条件也是 95°C，与之一致。

## 四个 PPT 限值的含义

`ryzenadj` 写入四个不同的限值，全部设为同一个值（简化设计）：

| 参数 | SMU 字段 | 含义 |
| :-- | :-- | :-- |
| `--stapm-limit` | STAPM LIMIT | 长时间平均功耗（散热设计功耗） |
| `--fast-limit` | PPT LIMIT FAST | 短时峰值功耗（tau 约几秒） |
| `--slow-limit` | PPT LIMIT SLOW | 中时功耗（tau 约几十秒到几分钟） |
| `--apu-slow-limit` | PPT LIMIT APU | APU 部分（核显）的慢速限值 |

原厂固件通常把它们设成递增关系（fast > slow > stapm），允许短时冲高。本项目全部设成同一个值，行为是「任何时间尺度上都不超过目标瓦数」——更可预测，也更容易验证，代价是失去了短时爆发能力。如果需要爆发性能，可以改成 `fast-limit = 目标 × 1.3` 之类的递增关系，但压测结论会变得难以解释。

## 相关文档

- [README.md](../README.md) — 安装与使用
- [TESTING.md](TESTING.md) — 测试方法
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — 排障
