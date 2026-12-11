# WOOKING X16 电源管理脚本（Linux / AMD Zen 4）

在 Linux 上让 AMD Zen 4 笔记本（Ryzen 7 7840H / Radeon 780M）跟随系统电源模式，自动在三档 CPU 功耗之间切换：**35W 省电 / 45W 平衡 / 54W 性能**。

核心思路是**双写同步**：同时设置 BIOS/EC 的 TDPF 字段和 SMU 的 PPT 限值，让「固件层面的功耗上限」和「内核层面的功耗上限」保持一致，而不是只改其中一个导致互相覆盖。

> English summary: A hook-driven (no daemon, no polling) power profile switcher for AMD Zen 4 laptops on Linux. It keeps the EC TDPF byte and the SMU PPT limits in sync with `power-profiles-daemon`'s active profile. Tested on CachyOS with kernel 7.3.7.

---

## 目录

- [特性](#特性)
- [工作原理](#工作原理)
- [已验证环境](#已验证环境)
- [目录结构](#目录结构)
- [安装](#安装)
- [使用方法](#使用方法)
- [验证与压测](#验证与压测)
- [常见问题](#常见问题)
- [安全须知](#安全须知)
- [许可证与致谢](#许可证与致谢)

---

## 特性

- **无守护进程、无轮询**。没有 systemd service，没有 1 秒一次的 while 循环。功耗切换由桌面环境的电源模式事件驱动，空闲时零 CPU 占用。
- **双写同步**。EC TDPF（`0x0A` 字节）与 SMU PPT 四个限值（STAPM / FAST / SLOW / APU）同时写入，避免「写了 SMU 但 EC 又压回去」或反过来的半生效状态。
- **不需要 DKMS 模块**。使用预编译的 `ryzenadj` 二进制直连 `/dev/mem` 访问 SMU，不需要安装 `ryzen_smu` 内核模块（该模块在新内核上常常编译失败）。
- **开机按供电状态设置**。PPD 每次开机都会重置为 `balanced`，无法通过 PPD 恢复用户选择。Noctalia 版在 `started` hook 里读取 `/sys/class/power_supply/ACAD/online`：插电设为 54W performance，电池设为 45W balanced，不依赖 EC 的持久化行为。
- **三种桌面适配**。Noctalia（Quickshell）、GNOME、KDE Plasma 各有一套安装器和事件监听实现。
- **自带验证工具**。区分「写入限值成功」和「实测功耗真的变了」——这两件事经常不一致，脚本提供 RAPL 硬件计数对照来判定。

---

## 工作原理

功耗限制在 AMD 平台上有**两个独立的上限**，必须同时设置才生效：

| 层 | 载体 | 位置 | 由谁写入 |
| :-- | :-- | :-- | :-- |
| 固件层 | EC TDPF 字节 | `/sys/kernel/debug/ec/ec0/io` 偏移 `0x0A` | `wooking-power` 直接写 debugfs |
| 内核层 | SMU PPT 限值 | SMU 邮箱（经 `/dev/mem`） | `ryzenadj` 写四个 limit |

档位映射（`wooking-power` 中 `LEVELS` 常量）：

| 档位 | EC TDPF | SMU 限值 | PPD profile |
| :-- | :-- | :-- | :-- |
| 35W 省电 | `0x23` | 35000 mW | `power-saver` |
| 45W 平衡 | `0x2D` | 45000 mW | `balanced` |
| 54W 性能 | `0x37` | 54000 mW | `performance` |

注：`0x37` 是 EC 固件的档位编码，其 EC 内部 TDP 设定仍为 55W；ryzenadj 写入的 PPT 54W 是更严格的上限，实际生效 `min(EC, PPT) = 54W`。

触发链路（以 GNOME 为例）：

```
GNOME 设置 → 电源 → 电源模式
        ↓
power-profiles-daemon 发出 D-Bus 信号 PropertiesChanged
        ↓
监听器（Python/GIO 或 bash/gdbus）防抖 600ms
        ↓
sudo -n wooking-power apply <profile>
        ↓
同时写 EC TDPF(0x0A) + ryzenadj 四个 PPT 限值 + powerprofilesctl set
        ↓
弹通知（GNOME/KDE 用 notify-send；Noctalia 用 `noctalia msg notification-show`）
```

**Noctalia 方案的链路略有不同**：Noctalia 桌面 shell 在电源模式变化时直接执行 hook（`power_profile_changed`），不经过 D-Bus 监听器，也没有防抖——因为 `set_ppd()` 的幂等判断已经阻断了回环。通知同样在 hook 层发出：hook 运行在用户会话（有 D-Bus），而 `wooking-power` 以 root 运行（`sudo` 会清空 `DBUS_SESSION_BUS_ADDRESS`），所以通知逻辑必须放在 hook 里，不能放进 `wooking-power` 本体。

**为什么要防抖**：`wooking-power apply` 内部会调用 `powerprofilesctl set`，这本身又会发出新的 `power_profile_changed` 信号。若不防抖会形成回环。代码里有两道防护：信号层 600ms 防抖，以及 `set_ppd()` 中「档位未变化则跳过写入」的判断。

详细架构说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 已验证环境

以下信息来自实际运行本项目的机器，非推测：

| 项目 | 值 | 依据 |
| :-- | :-- | :-- |
| CPU | AMD Ryzen 7 7840H w/ Radeon 780M Graphics | `grep 'model name' /proc/cpuinfo` |
| 内核 | `7.3.7-2-cachyos` | `uname -r` |
| 发行版 | CachyOS Linux | `/etc/os-release` 中 `ID=cachyos` |
| EC 写支持 | `write_support = Y` | `/sys/module/ec_sys/parameters/write_support` |
| RAPL 可用 | 是，zone 名 `package-0` | `/sys/class/powercap/intel-rapl:0/name` |
| PPD | `powerprofilesctl` 可执行 | `/usr/bin/powerprofilesctl` |

**其他机型不保证可用。** EC 的 TDPF 偏移 `0x0A` 和档位编码 `0x23/0x2D/0x37` 是特定于这台机器的固件布局，不同型号（甚至同型号不同 BIOS 版本）可能完全不同。移植前请先确认自己的 EC 布局，见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#如何确认你自己机器的-ec-偏移)。

---

## 目录结构

```
.
├── wooking-power                  # 核心控制脚本（Python，写入 EC + SMU + PPD）
├── install.sh                     # 安装器：Noctalia（Quickshell）版
├── ryzenadj                       # 预编译二进制（第三方，LGPL-3.0，见致谢）
├── wooking-power.sudoers          # sudoers 免密规则
├── ec-modules-load.conf           # 开机加载 ec_sys
├── wooking-ec.conf               # ec_sys 启用 write_support=1
├── power-profile-hooks.toml       # Noctalia hook 配置
├── gnome/
│   ├── install-gnome.sh           # 安装器：GNOME 版
│   ├── wooking-power-listener.py  # 监听器（Python + GIO，D-Bus 信号驱动）
│   ├── wooking-power-listener.desktop  # XDG autostart 条目
│   ├── wooking-power-gnome.sudoers     # 验证工具免密规则
│   ├── verify-power               # 验证工具：写入限值 vs 实测功率
│   └── ryzenadj-check             # 兼容性预检（/dev/mem、SMU、PCI、EC 可写）
├── kde/
│   ├── install-kde.sh             # 安装器：KDE Plasma 版
│   ├── wooking-power-listener.sh  # 监听器（纯 bash + gdbus，无 Python 依赖）
│   ├── wooking-power-hook.sh      # Plasma 会话启动 hook
│   └── wooking-power-kde.sudoers  # 验证工具免密规则
├── max-power-probe.sh             # 插电最大稳定功耗探测（65/80/100W 阶梯）
├── test-65w-stability.sh          # 65W 限值 + GPU 满载稳定性验证
└── full-power-test.sh             # 全功率压测（CPU 全核 + iGPU）
```

`gnome/verify-power` 和 `gnome/ryzenadj-check` 是**与桌面环境无关的通用工具**，KDE 安装器直接从 `gnome/` 目录取用，不要删除该目录。

---

## 安装

### 前置条件

- AMD Zen 4（或兼容 SMU 接口）的笔记本
- root 权限
- 已安装 `power-profiles-daemon`（提供 `powerprofilesctl`）
- 内核启用 `CONFIG_DEVMEM=y`，且未开启 `CONFIG_STRICT_DEVMEM` 的限制（或加了 `iomem=relaxed` 启动参数）
- 可选：`vkcube`（压测脚本的 GPU 负载）

先跑兼容性预检，确认环境没问题：

```bash
sudo python3 gnome/ryzenadj-check
```

输出会逐项给出 `PASS` / `WARN` / `FAIL`，最后给出结论。若「SMU 写入后端」为 `FAIL`，安装后也无法生效，请先解决。

### ⚠️ 安装前必改：sudoers 里的用户名

所有 `*.sudoers` 文件都硬编码了用户名 `jie`：

```
jie ALL=(root) NOPASSWD: /usr/local/bin/wooking-power apply performance, ...
```

**安装前必须替换成你自己的用户名**，否则免密规则不生效，监听器会静默失败：

```bash
# 把 jie 换成 $(whoami)
sed -i "s/\bjie\b/$(whoami)/g" wooking-power.sudoers \
    gnome/wooking-power-gnome.sudoers kde/wooking-power-kde.sudoers
```

（`install.sh` 中注释里的 `/home/jie/...` 只是路径备忘，不影响运行。）

### 方案 A：Noctalia（Quickshell）

```bash
sudo bash install.sh
```

安装内容：`ryzenadj` → `/usr/local/lib/wooking/`，`wooking-power` → `/usr/local/bin/`，sudoers 规则，`ec_sys` 写支持配置，Noctalia hook 配置 → `~/.config/noctalia/power-profile-hooks.toml`。

同时会**移除旧的 systemd 服务**（`wooking-power.service`、`wooking-power-early.service`），因为本方案不再需要它们。

Hook 配置内容（`power-profile-hooks.toml`）：

```toml
[hooks]
# 开机：插电 -> 54W performance；电池 -> 45W balanced
started = 'if [ "$(cat /sys/class/power_supply/ACAD/online 2>/dev/null)" = "1" ]; then sudo -n /usr/local/bin/wooking-power apply performance; else sudo -n /usr/local/bin/wooking-power apply balanced; fi'

# 手动切换电源模式：同步 EC/SMU/PPD 并提示
power_profile_changed = 'p="$NOCTALIA_POWER_PROFILE"; case "$p" in power-saver) w=35; n=省电;; balanced) w=45; n=平衡;; performance) w=54; n=性能;; *) w="?"; n="$p" ;; esac; sudo -n /usr/local/bin/wooking-power apply "$p"; noctalia msg notification-show "WOOKING 电源" "$n模式 · CPU 功耗: ${w}W"'

# 运行中插拔电源
battery_charging = "noctalia msg power-set performance"
battery_discharging = "noctalia msg power-set balanced"
```

### 方案 B：GNOME

```bash
sudo bash gnome/install-gnome.sh
```

不用 systemd 服务，也不用 GNOME Shell 扩展。监听器通过 **XDG autostart** 随会话启动（`~/.config/autostart/wooking-power-listener.desktop`），监听 PPD 的 D-Bus 信号。

安装后立即启动（可选，不必重新登录）：

```bash
/usr/local/bin/wooking-power-listener
```

日志：`~/.local/share/wooking-power/listener.log`

### 方案 C：KDE Plasma

```bash
sudo bash kde/install-kde.sh
```

不用 systemd 服务、不用 autostart、不用 Plasma 小部件。利用 Plasma 原生会话 hook：启动时 `source ~/.config/plasma-workspace/env/*.sh`，hook 脚本以 `setsid nohup` 拉起监听器。监听器是**纯 bash 实现**（`gdbus monitor`），不依赖 Python 和 GObject Introspection。

登录后自动执行一次 `restore`（读回 EC 里的上次档位修复开机低频），之后常驻监听。

---

## 使用方法

```bash
sudo wooking-power status                    # 查看当前档位、PPD、AC 状态
sudo wooking-power apply performance         # 54W
sudo wooking-power apply balanced            # 45W
sudo wooking-power apply power-saver         # 35W
sudo wooking-power apply 54                  # 也可直接用瓦数
sudo wooking-power sync                      # 让 EC/PPT 对齐当前 PPD 档位
sudo wooking-power restore                   # 恢复 EC 里保留的上次档位
```

`apply` 的可用参数：`35` / `45` / `54` / `saver` / `power-saver` / `balanced` / `performance` / `0x23` / `0x2d` / `0x37`（旧参数 `55` 仍被兼容接受，等价于 `54`）。不带参数时自动探测当前档位。

状态文件在 `/run/wooking-power.state`，日志在 `/var/log/wooking-power.log`。

四条命令的区别：

| 命令 | 语义 |
| :-- | :-- |
| `apply <level>` | 强制设为指定档位，同时改 EC / SMU / PPD |
| `sync` | 读 PPD 当前档位，反向同步到 EC / SMU |
| `restore` | 读 **EC** 里的档位，同步到 SMU / PPD（用于开机） |
| `status` | 只读，不改任何东西 |

`restore` 用于手动恢复 EC 里的档位（PPD 每次开机重置成 `balanced`）。Noctalia 的 `started` hook 不再依赖它，而是按 AC 状态直接设置；`restore` 保留给手动使用。

---

## 验证与压测

### 区分「写入成功」和「真的生效」

这两件事在 AMD 平台上经常不一致——`ryzenadj` 返回 0 只代表限值写进了 SMU 寄存器，不代表 CPU 实际按这个功耗跑。

```bash
# 对照表：写入限值 vs SMU 实测值 vs RAPL 硬件计数
sudo wooking-verify sample

# 实测对比：加载 CPU 约 8 秒，比较 35W 与 54W 的 RAPL 功率差值
sudo wooking-verify run

# 机器可读输出（供脚本消费）
sudo wooking-verify sample-kv
```

`run` 的判定依据是 RAPL `energy_uj` 硬件计数器（`/sys/class/powercap/intel-rapl:0`），不是软件回显。差值超过阈值（默认 2.0W）才判定「功耗确实随档位变化」。

为什么不信 SMU PM table：本机 `ryzenadj --info` 可能因 `/dev/mem` 受限而无法映射 PM table，此时读到的 `PPT VALUE` 不可用。`verify-power` 会明确区分这两种情况，并在 RAPL 不可用时输出「未找到对应依据，无法确认」。

### 压测脚本

三个脚本的作用不同，都会在退出时（含 Ctrl-C）自动恢复 54W performance 档：

| 脚本 | 用途 | 负载 | 时长 |
| :-- | :-- | :-- | :-- |
| `max-power-probe.sh` | 探测插电时能稳定跑到多少瓦 | CPU 全核忙循环 | 每档 90s，阶梯 65/80/100W |
| `test-65w-stability.sh` | 验证 65W 限值下是否稳定 | CPU 全核 + vkcube ×3 | 默认 600s |
| `full-power-test.sh` | 整机功率压测，判断充电口是否够用 | CPU 全核 + vkcube ×3 | 默认 600s |

```bash
sudo bash max-power-probe.sh
sudo bash test-65w-stability.sh 600
sudo bash full-power-test.sh 600
```

**判定逻辑**（不是「跑完就算过」，而是有明确失败条件）：

- `Tctl >= 95°C` → 判为不稳定，立即停止该档
- 实际功率低于目标值 70% → 判为供电受限，停止该档
- 电池出现 `Discharging` → 适配器功率不足，整机在向电池借电

`test-65w-stability.sh` 只验证不写入，前提是先用 `ryzenadj` 手动把四个限值设到 65000。`full-power-test.sh` 和 `max-power-probe.sh` 会自己写限值。

测量说明：`ACAD` 电源接口没有电压/电流寄存器可读，所以**无法直接测整机输入功率**。脚本用 `SoC 合计（CPU 包 + GPU） + 平台开销（内存/主板/屏幕约 10-15W）` 作为估算基准。`test-65w-stability.sh` 的输出里会提示「功率计数器存在回显限值的嫌疑，最终以墙插功率表为准」——这是实测中发现的真实问题，不要只看脚本数字下结论。

更详细的测试方法见 [docs/TESTING.md](docs/TESTING.md)。

---

## 常见问题

**Q：`wooking-power` 报 `Run as root`**
需要 root。通过 sudoers 免密规则调用时用 `sudo -n`（`-n` 表示不允许交互输密码，失败就报错而不是挂住等待）。

**Q：监听器不工作，切换电源模式没反应**
按顺序查：① sudoers 里的用户名是否已改成你自己的；② `sudo -n wooking-power status` 能否免密执行；③ 监听器日志（GNOME：`~/.local/share/wooking-power/listener.log`）；④ `powerprofilesctl get` 是否有输出。

**Q：开机后档位变成 45W 了，我上次设的是 54W**
Noctalia 版现在按供电状态设置：插电开机是 54W，电池开机是 45W。如果你希望开机固定恢复上次档位，可以改用 `restore`（前提是 EC TDPF 里有合法值）。

**Q：EC TDPF 显示 `N/A` 或写入失败**
`ec_sys` 的 `write_support` 没打开。检查 `/sys/module/ec_sys/parameters/write_support` 是否为 `Y`，以及 `/sys/kernel/debug/ec/ec0/io` 是否可写（需要 root）。

**Q：`ryzenadj` 报 `Unable to get memory access`**
`/dev/mem` 访问被限制。需要内核 `CONFIG_DEVMEM=y`，并且在 `CONFIG_STRICT_DEVMEM=y` 的情况下加 `iomem=relaxed` 启动参数。`ryzenadj-check` 会给出具体是哪一项不通。

**Q：写了限值但实测功耗没变**
用 `sudo wooking-verify run` 判定，不要凭感觉。可能原因：负载不足（CPU 没跑满，功耗上不去）、EC 层压回了 TDPF、或适配器功率不足以支撑目标瓦数。

**Q：能用在别的机型上吗**
脚本本身的逻辑通用，但 EC 偏移和档位编码是机型专属的。需要改 `wooking-power` 里的 `LEVELS` 和 `ec_read_tdpf`/`ec_write_tdpf` 的偏移 `0x0A`。参见过渡说明：[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#如何确认你自己机器的-ec-偏移)。

更多排障细节见 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)。

---

## 安全须知

本项目直接读写 EC 和 SMU 寄存器，属于**高风险操作**：

- **写 EC 是绕过内核驱动的裸寄存器操作。** 写错偏移可能改变风扇曲线、电池充电策略，极端情况下导致机器异常关机。写之前务必确认偏移。
- **解除功耗限制会让硬件超出原厂散热设计。** 54W 及以上档位仅适用于散热足够的场景；压测脚本里的 95°C 是保护阈值，长期在 90°C+ 运行会加速元件老化。
- **`iomem=relaxed` 会放宽内核对 `/dev/mem` 的访问限制**，这是一个全局性的安全权衡，不只是为这一个工具服务。请自行评估。
- **sudoers 免密规则**允许非 root 用户以 root 身份执行 `wooking-power`。规则已限定到具体子命令，但请审阅内容后再安装。
- **风险自负。** 本项目没有在大量机型上验证过，作者不对硬件损坏、数据丢失或保修失效负责。使用前建议先备份重要数据。

---

## 许可证与致谢

本项目的脚本部分（`wooking-power`、各安装器、监听器、验证与压测脚本）由项目作者编写。

**`ryzenadj` 二进制来自第三方项目 [FlyGoat/RyzenAdj](https://github.com/FlyGoat/RyzenAdj)，采用 [LGPL-3.0](https://github.com/FlyGoat/RyzenAdj/blob/master/LICENSE) 许可。** 该二进制为预编译产物，本仓库未修改其源码。若需重新编译或获取源码，请访问上游仓库。

其他依赖：

- [power-profiles-daemon](https://gitlab.freedesktop.org/upower/power-profiles-daemon) — 提供 `powerprofilesctl` 与 D-Bus 电源模式接口
- Linux 内核 `ec_sys` 模块 — 提供 EC 寄存器访问
- `intel-rapl` 功率计数器驱动 — 提供 RAPL `energy_uj` 硬件功率计数（AMD 平台同样可用）

致谢：[RyzenAdj](https://github.com/FlyGoat/RyzenAdj) 作者 FlyGoat 及贡献者，本项目依赖其 SMU 接口实现。
