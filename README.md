# aimerwrt

基于 **ImmortalWrt 官方 ImageBuilder Docker 镜像** 的声明式、模块化固件构建仓库（借鉴 NixOS 模块思路）。

以 ImmortalWrt 官方基础镜像作为底座，每个功能/软件作为一个独立模块（**软件包 + 配置文件 + 首次开机 UCI 配置脚本** 内聚在一起），各设备只需声明启用的模块与少量参数，即可在 x86 Linux 宿主机上通过 Docker 一键打包出**装好即配好**的固件。

| 目标名 | 适用设备 | 官方 ImageBuilder Tag | Profile |
| :--- | :--- | :--- | :--- |
| `r4s` | FriendlyElec NanoPi R4S | `rockchip-armv8-openwrt-24.10.7` | `friendlyarm_nanopi-r4s` |
| `r5s` | FriendlyElec NanoPi R5S | `rockchip-armv8-openwrt-24.10.7` | `friendlyarm_nanopi-r5s` |
| `x86_64` | 通用 x86_64 虚拟机（PVE / ESXi / VMware / QEMU） | `x86-64-openwrt-24.10.7` | `generic` |
| `armsr_armv8` | M 系列 Mac 虚拟机（UTM / VMware Fusion / Parallels） | `armsr-armv8-openwrt-24.10.7` | `generic` |

---

## 目录结构

```text
aimerwrt/
├── version.env              # 全局配置：ImmortalWrt 版本、默认模块、时区/语言、镜像源等
├── secrets.env.example      # 敏感变量模板（复制为 secrets.env 使用，已加入 .gitignore）
├── targets/                 # 每个设备的声明式定义（主机名、LAN IP、启用的模块等）
│   ├── r4s.env
│   ├── r5s.env
│   ├── x86_64.env
│   └── armsr_armv8.env
├── modules/                 # 类 NixOS 功能模块（包 + 静态文件/模板 + uci-defaults.sh）
│   ├── base/                # 中文 LuCI、基础工具、主机名/时区/LAN IP/密码哈希
│   ├── ssh-keys/            # 自动写入 SSH 公钥、可选关闭密码登录
│   ├── openclash/           # OpenClash（含 dnsmasq-full 替换）
│   ├── passwall/            # PassWall（含中文包、dnsmasq-full 及官方核心依赖）
│   ├── adguardhome/         # AdGuard Home（自带 3000 端口 Web UI）
│   ├── ddns/                # DDNS 动态域名解析（可按需启用各家 DNS 服务商脚本）
│   ├── upnp/                # UPnP 自动端口映射（首次开机自动启用）
│   ├── wireguard/           # WireGuard VPN（填入 WG_PRIVATE_KEY 后自动建口并放行防火墙）
│   ├── ttyd/                # LuCI 网页终端
│   └── vm-guest/            # 虚拟机增强（qemu-ga）
├── files/                   # 可选：额外覆盖文件（files/common/ 或 files/<target>/）
├── web/                     # 本地可视化构建控制台（Python 3 标准库，零外部依赖）
│   ├── server.py
│   └── index.html
└── build.sh                 # 一键组装模块 + 渲染配置 + Docker 出包
```

---

## 本地网页可视化构建（推荐）

无需安装任何额外依赖，直接用 Python 3 启动本地控制台：

```bash
./web/server.py
# 默认监听 http://127.0.0.1:8787，可通过 --host / --port 指定地址和端口
```

在浏览器中打开 `http://127.0.0.1:8787`，即可：
- 可视化切换目标设备（`r4s` / `r5s` / `x86_64` / `armsr_armv8`）并勾选模块
- 覆盖主机名、LAN IP、分区大小、镜像源，或一键保存为设备默认配置
- 点击「预览配置」核对渲染后的 `/etc/uci-defaults/` 脚本
- 点击「开始编译」调用后台 `./build.sh` 并实时查看编译日志、直接下载生成的固件

---

## 命令行快速开始

### 1. 准备敏感配置（可选）

```bash
cp secrets.env.example secrets.env
# 编辑 secrets.env 填入 SSH_PUBLIC_KEYS / ROOT_PASSWORD_HASH 等（不会提交到 Git）
```

### 2. 查看目标、模块并预览渲染后的配置

```bash
./build.sh --list
./build.sh --modules

# 不启动 Docker，直接渲染并打印将注入固件的最终配置文件（便于核对）
./build.sh --inspect r4s
./build.sh --inspect x86_64
```

### 3. 构建固件

```bash
# 构建单个目标
./build.sh r4s
./build.sh r5s
./build.sh x86_64
./build.sh armsr_armv8

# 依次构建全部 4 个目标
./build.sh all

# 强制拉取最新镜像后再构建
./build.sh --pull r4s
```

产物输出到 `output/<target>/`，`.ipk` 下载缓存保存在 `cache/dl/` 以便后续秒级复用。

---

## 如何新增一个软件模块

以新增 `dnsmasq-full` 为例，在 `modules/dnsmasq-full/` 下按需放 1–3 个文件即可：

1. **`packages.txt`**（可选）：每行一个包名，`-包名` 表示从官方默认包中移除：
   ```text
   -dnsmasq
   dnsmasq-full
   ```
2. **`files/`**（可选）：静态文件或模板，目录结构对应固件内 `/` 根目录：
   - 普通文件原样复制进固件（如 `files/etc/dnsmasq.conf`）。
   - 以 `.tmpl` 结尾的文件（如 `files/etc/myservice.conf.tmpl`）会自动用 `envsubst` 渲染变量后去掉 `.tmpl` 后缀。
3. **`uci-defaults.sh`**（可选）：首次开机自动执行的增量配置脚本（自动按模块顺序注入 `/etc/uci-defaults/99-z<序号>-<模块名>`，确保在官方 `99-default-settings*` 之后执行，开机执行一次后自动删除）。适合在保留官方默认配置的基础上用 `uci set` / `uci add_list` / `uci commit` 修改补充配置，且支持 `${LAN_IP}`、`${HOSTNAME}` 等配置变量。

然后把模块名加入 `version.env` 的 `DEFAULT_MODULES`（全局启用）或单个 `targets/<target>.env` 的 `EXTRA_MODULES`（单设备启用）即可。

---

## 变量优先级

加载顺序从低到高（后者覆盖前者）：

1. `version.env`（全局默认）
2. `secrets.env`（本地敏感配置，可选）
3. `targets/<target>.env`（单设备专属配置）

> 为避免误替换 `uci-defaults.sh` 里的普通 shell 变量（如 `$?`、`$1`），`envsubst` 仅替换上述 `.env` 文件中显式声明的变量名。

---

## 虚拟机镜像使用提示

- **`x86_64`**：`output/x86_64/` 会直接产出 `.img.gz`、`.qcow2`、`.vmdk`、`.vdi`、`.vhdx` 与 `.iso`（含 EFI 与 Legacy BIOS 版本），按虚拟化平台直接选用即可。
- **`armsr_armv8`（M 系列 Mac 虚拟机）**：在 `output/armsr_armv8/` 中找到 `combined-efi.img.gz`，解压后在 UTM（Apple Virtualization 或 QEMU ARM64）、VMware Fusion 或 Parallels Desktop 中以 UEFI/EFI 方式挂载启动即可。
