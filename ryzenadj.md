# ryzenadj

本目录下的 `ryzenadj` 是**预先编译的第三方二进制**，不属于本项目源码。

## 来源

| 项目 | 值 |
| :-- | :-- |
| 上游仓库 | https://github.com/FlyGoat/RyzenAdj |
| 许可证 | LGPL-3.0（https://github.com/FlyGoat/RyzenAdj/blob/master/LICENSE） |
| 文件类型 | `ELF 64-bit LSB pie executable, x86-64, dynamically linked, stripped` |
| 大小 | 68 KB |
| 构建时间 | 2025-11-30（本地文件修改时间） |

## 为什么随仓库分发

安装脚本 `install.sh` 会直接把它复制到 `/usr/local/lib/wooking/ryzenadj`。放在仓库里的原因是避免依赖 AUR（Arch 用户仓库）或现场编译：

- `ryzenadj` 的 AUR 包需要构建工具链，且在有 Secure Boot 或自定义内核的环境里经常编译失败
- 官方 `ryzen_smu` DKMS 模块在较新内核（6.10+）上存在兼容问题
- 这个二进制是用 `/dev/mem` 后端的版本，不需要内核模块即可工作

## 为什么不提供源码

按 LGPL-3.0 要求，本仓库提供了许可证声明与源码获取途径（见 `../LICENSE` 与上游链接），但未内联上游源码。这样做的考虑：

1. 上游源码持续更新，内联会产生版本漂移
2. 本项目未修改上游代码，无需维护 fork
3. 保持仓库体积小

如需审计或重新编译，请直接使用上游仓库：

```bash
git clone https://github.com/FlyGoat/RyzenAdj.git
cd RyzenAdj
mkdir build && cd build
cmake .. -DCMAKE_BUILD_TYPE=Release
make
```

编译产物即为功能等价的 `ryzenadj`。

## 版本识别

该二进制**不支持 `--version`** 参数（实测 `error: unknown option '--version'`）。要判断它是否支持你的平台：

```bash
sudo ./ryzenadj --info
```

正常输出包含 `CPU Family:` 行和 PPT 限值表格。若报 `Unable to init ryzenadj`，说明该构建不支持你的 CPU 或 `/dev/mem` 访问受限。

## 安全说明

该二进制需要 root 权限运行，能直接读写物理内存映射的 SMU 寄存器和 PCI 配置空间。**执行前请确认来源**。若你不信任仓库内的二进制，按上述方法自行编译并在安装时替换即可——脚本只依赖它的命令行接口，不校验哈希。
