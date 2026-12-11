# 排障

按「现象 → 定位 → 解决」组织。每条都给出可执行的检查命令。

---

## 安装相关

### 安装器报「缺少源文件」

```
缺少源文件: /path/to/gnome/ryzenadj-check
```

KDE 安装器会从 `gnome/` 目录取用两个通用工具（`ryzenadj-check`、`verify-power`）。如果只下载了 `kde/` 目录，会缺文件。解决：克隆完整仓库，不要单独复制子目录。

### 安装报「兼容性检查未通过」

`install-gnome.sh` 和 `install-kde.sh` 在第 4 步会跑 `ryzenadj-check`，失败则中止安装（**故意中止**，因为监听器装了也不会生效）。

看预检输出的具体项：

```bash
sudo python3 gnome/ryzenadj-check
```

逐项对照：

| 输出项 | FAIL 的含义 | 处理 |
| :-- | :-- | :-- |
| 内核 /dev/mem 支持 | 内核没编译 `CONFIG_DEVMEM` | 换内核或重新编译，无解于当前内核 |
| iomem=relaxed 启动参数 | 有 `STRICT_DEVMEM` 但没 relax | 见下节 |
| /dev/mem 设备节点 | 节点不存在或 major/minor 不对 | 检查 `/dev/mem`，可能需要 `mknod` |
| 确定性检查：SMU 写入后端 | `ryzenadj --info` 无 `CPU Family:` | 见「ryzenadj 无法初始化」 |
| PCI 配置空间可写 | 非 root 时正常，root 时是问题 | 检查 IOMMU / 内核锁死配置 |
| EC TDPF 可写 | `write_support` 未开 | 见「EC 写入失败」 |

注意 `PM table 实时监控` 是 `WARN` 不是 `FAIL`——写限值不依赖 PM table，可以继续。

### 如何加 iomem=relaxed

CachyOS / Arch（用 systemd-boot 或 GRUB）：

```bash
# GRUB
sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 iomem=relaxed"/' /etc/default/grub
sudo grub-mkconfig -o /boot/grub/grub.cfg

# systemd-boot
sudo sed -i 's/^options \(.*\)/options \1 iomem=relaxed/' /boot/loader/entries/*.conf
```

验证：

```bash
cat /proc/cmdline | grep -o 'iomem=relaxed'
```

**安全权衡**：这会放宽内核对 `/dev/mem` 的全局限制，所有程序都能更自由地访问物理内存。不只是为这一个工具服务。评估后再决定。

---

## 运行相关

### `Run as root`

`wooking-power` 有硬性检查：

```python
if os.geteuid() != 0:
    print("Run as root", file=sys.stderr)
    return 1
```

用 `sudo`，或通过 sudoers 规则用 `sudo -n`。

### 免密 sudo 失败（提示要密码）

```
sudo: 需要密码
```

sudoers 文件里的用户名是硬编码的 `jie`：

```
jie ALL=(root) NOPASSWD: /usr/local/bin/wooking-power apply performance, ...
```

如果当前用户不是 `jie`，规则不匹配，`sudo -n` 直接失败（不会挂住等输入，这是 `-n` 的作用）。

检查已安装的规则：

```bash
sudo grep -r . /etc/sudoers.d/ | grep wooking
```

修复：把用户名改成你的：

```bash
sed -i "s/\bjie\b/$(whoami)/g" wooking-power.sudoers \
    gnome/wooking-power-gnome.sudoers kde/wooking-power-kde.sudoers
sudo bash install.sh   # 重新安装
```

### `ec_sys write_support` 是 N 或空

```bash
cat /sys/module/ec_sys/parameters/write_support
```

需要是 `Y`。若为空说明 `ec_sys` 没加载或加载时没带参数：

```bash
sudo modprobe -r ec_sys
sudo modprobe ec_sys write_support=1
cat /sys/module/ec_sys/parameters/write_support   # 应为 Y
```

持久化靠两个文件（安装器会写）：

- `/etc/modules-load.d/wooking-ec.conf` → 内容 `ec_sys`
- `/etc/modprobe.d/wooking-ec.conf` → 内容 `options ec_sys write_support=1`

检查是否都存在：

```bash
cat /etc/modules-load.d/wooking-ec.conf /etc/modprobe.d/wooking-ec.conf
```

### EC TDPF 读出来是 `N/A`

`ec_read_tdpf()` 捕获了所有异常返回 `None`。常见原因：

1. `ec_sys` 未加载 → `lsmod | grep ec_sys`
2. debugfs 未挂载 → `mount | grep debugfs`
3. 非 root 运行（`/sys/kernel/debug/ec/ec0/io` 权限是 600 root）→ 检查 `ls -l /sys/kernel/debug/ec/ec0/io`

```bash
sudo ls -l /sys/kernel/debug/ec/ec0/io
sudo dd if=/sys/kernel/debug/ec/ec0/io bs=1 count=1 skip=10 2>/dev/null | xxd
```

最后一条直接读出偏移 `0x0A` 的值，应等于 `23`/`2d`/`37` 之一（十六进制显示）。若不是，说明你的机型 EC 偏移不同，见 [ARCHITECTURE.md](ARCHITECTURE.md#如何确认你自己机器的-ec-偏移)。

### ryzenadj 报 `Unable to get memory access`

```
Unable to get memory access
```

三种可能，按顺序排查：

1. **不是 root**。`ryzenadj` 官方要求 root。用 `sudo` 验证：

```bash
sudo /usr/local/lib/wooking/ryzenadj --info | head -3
```

2. **`/dev/mem` 被限制**。检查内核配置：

```bash
zgrep -E 'CONFIG_(DEVMEM|STRICT_DEVMEM)' /proc/config.gz
```

需要 `CONFIG_DEVMEM=y`。若 `CONFIG_STRICT_DEVMEM=y`，需要 `iomem=relaxed`（见上）。

3. **Secure Boot 干预**。检查：

```bash
bootctl status 2>/dev/null | grep -i secure
```

注意：这条错误**不影响写限值**。`ryzenadj --info` 失败是因为读 PM table 需要额外映射，而写限值走 SMU 服务请求，是另一条路径。`ryzenadj-check` 会分别报告这两件事：

```
[PASS] 确定性检查：SMU 写入后端     ← 写限值能用
[WARN] PM table 实时监控            ← 读实测值不能用
```

只要第一条 PASS，`apply` 就能工作，实测改用 RAPL。

### 桌面切档没反应

按顺序查四件事：

**1. 手动调用能不能工作**

```bash
sudo wooking-power apply performance
sudo wooking-power status
```

如果这一步就失败，问题在 `wooking-power` 本身，不在监听器。

**2. 免密能不能工作**

用普通用户身份（不是 root shell）：

```bash
sudo -n /usr/local/bin/wooking-power apply balanced
echo $status
```

返回 0 才行。失败则是 sudoers 用户名问题（见上）。

**3. PPD 是否在跑**

```bash
powerprofilesctl get
systemctl status power-profiles-daemon
busctl get-property org.freedesktop.UPower.PowerProfiles \
    /org/freedesktop/UPower/PowerProfiles \
    org.freedesktop.UPower.PowerProfiles ActiveProfile
```

第三条应返回 `s "balanced"` 之类。若报「找不到服务」，PPD 没启动。

**4. 监听器是否在跑**

GNOME：

```bash
pgrep -af wooking-power-listener
tail -30 ~/.local/share/wooking-power/listener.log
```

KDE：

```bash
pgrep -af wooking-power-listener
# 前台手动运行看输出
/usr/local/bin/wooking-power-listener
```

Noctalia：

```bash
ls -l ~/.config/noctalia/power-profile-hooks.toml
```

确认 hook 文件存在，且 Quickshell 已重新加载配置。

### 切档后弹「功耗设置失败」通知

监听器调用 `apply` 返回非 0。看日志里的 `rc=` 和后面的错误摘要：

```
apply rc=1 [日志内容]
```

`apply` 返回的是 `ppt_ok`（`set_ppt` 的成功与否），不是 EC 写入结果。所以这个失败意味着 `ryzenadj` 调用失败。单独跑：

```bash
sudo /usr/local/bin/wooking-power apply performance
cat /var/log/wooking-power.log | tail -5
```

日志里会有：

```
apply[manual]: level=0x37 54W ppd=performance ec=True ppt=False ppd_ok=True
```

`ppt=False` 就是 ryzenadj 失败，往上找 `ryzenadj failed rc=` 或 `ryzenadj exception:` 行。

---

## 行为相关

### 开机档位变成 45W

不是 bug，是 PPD 的默认行为。开机时 PPD 强制回到 `balanced`。

如果安装的是 GNOME 或 KDE 版，监听器启动时会自动跑 `restore` 读回 EC 里的档位。检查日志有没有这行（KDE）：

```
startup restore rc=0
```

手动验证 restore 是否工作：

```bash
sudo wooking-power apply performance
sudo wooking-power restore
sudo wooking-power status    # 应该是 54W
```

若 `restore` 落到 `sync`（日志出现 `restore: EC TDPF invalid`），说明 EC 里不是合法档位值，检查 `0x0A` 偏移是否正确。

### 反复跳动 / 频繁切档

正常情况下 `set_ppd()` 的幂等判断会阻止回环：

```python
if read_ppd() == mode:
    return True
```

若仍出现频繁切换，检查：

```bash
# 观察 PPD 是否在被其他东西改
busctl monitor org.freedesktop.UPower.PowerProfiles
```

可能是别的东西（厂商工具、tlp、手动脚本）也在改 PPD，与本项目冲突。**不要同时跑 `tlp` 和 `power-profiles-daemon`**，两者互相冲突。

### 功耗没变化

按三层验证：

```bash
# 第一层：调用成功？
sudo wooking-power apply performance; echo "rc=$status"

# 第二层：写入成功？
sudo wooking-verify sample | grep "LIMIT"

# 第三层：实际生效？
sudo wooking-verify run
```

第三层失败时，可能是：

- **负载不足**。CPU 没跑满，35W 和 54W 实测都在 20W。加大负载时间：`sudo wooking-verify run --load-seconds 30`
- **EC 压回**。EC 在写完之后又把 SMU 刷回 TDPF 的默认值。确认 `apply` 里 EC 写入成功（日志 `ec=True`）
- **适配器不足**。目标 54W 但只能供 45W，实测差值被电源限制抹平。压测脚本会检测电池是否在放电

---

## 压测相关

### 压测脚本卡住或跑不完

三个脚本都有 `trap cleanup EXIT INT TERM`，Ctrl-C 会清理负载并恢复 54W 档。若进程被 `kill -9`（不触发 trap），残留的忙循环进程需要手动清：

```bash
pkill -f "while :; do :; done"
pkill vkcube
sudo wooking-power apply performance   # 恢复档位
```

### `vkcube: command not found`

GPU 负载需要 `vkcube`（`vulkan-tools` 包）。缺失时：

- `full-power-test.sh` 会打印警告并**只测 CPU**，继续运行
- `test-65w-stability.sh` 不会检查，直接 `vkcube &` 失败，GPU 部分为空

安装：

```bash
sudo pacman -S vulkan-tools     # Arch / CachyOS
sudo apt install vulkan-tools   # Debian / Ubuntu
```

还需要 `WAYLAND_DISPLAY` 或 `DISPLAY` 环境变量（要在图形会话里跑）。

### 压测结论说「供电受限」但温度不高

这是 `max-power-probe.sh` 的第二个判定条件触发了：

```
实际功率 < 目标 × 0.7  → 判为供电受限
```

温度不涨但功耗上不去，说明适配器功率不够，SMU 限值写着 80W 但实际只能跑 55W。确认方法：看输出的电池状态列，若出现 `Discharging` 就是适配器在向电池借电。

`full-power-test.sh` 的汇总里也有判定：

```
充电口判定: 功率不足 —— 压测中电池放电补电 N 个采样点
```

### 压测数字与墙插功率表不符

预期之内。脚本测的是 SoC（CPU 包 + GPU），不含内存、主板、屏幕、SSD 等平台开销，通常差 10-15W。而且 SMU 的 `PPT VALUE` 在某些固件上会「回显限值」，不可全信。

**以墙插功率表为准**，尤其是判断适配器是否够用这类问题。脚本的数字适合做相对比较（档位之间、改动前后），不适合当绝对值。

---

## 卸载

```bash
# 停监听器
pkill -f wooking-power-listener

# 移除文件
sudo rm -f /usr/local/bin/wooking-power /usr/local/bin/wooking-power-listener \
           /usr/local/bin/wooking-verify
sudo rm -rf /usr/local/lib/wooking
sudo rm -f /etc/sudoers.d/wooking-power /etc/sudoers.d/wooking-power-gnome \
           /etc/sudoers.d/wooking-power-kde
sudo rm -f /etc/modules-load.d/wooking-ec.conf /etc/modprobe.d/wooking-ec.conf
sudo rm -f /var/log/wooking-power.log

# 移除桌面集成
rm -f ~/.config/autostart/wooking-power-listener.desktop        # GNOME
rm -f ~/.config/plasma-workspace/env/wooking-power.sh            # KDE
rm -f ~/.config/noctalia/power-profile-hooks.toml                 # Noctalia
rm -rf ~/.local/share/wooking-power

# 恢复默认功耗（可选：重启让固件重新初始化 SMU）
sudo reboot
```

重启后 SMU 限值由固件重新初始化，EC TDPF 保留在最后设置的值——如需恢复出厂，请在 BIOS 里重新选择电源模式，或加载 BIOS 默认设置。

## 相关文档

- [README.md](../README.md) — 安装与使用
- [ARCHITECTURE.md](ARCHITECTURE.md) — 工作原理
- [TESTING.md](TESTING.md) — 测试方法
