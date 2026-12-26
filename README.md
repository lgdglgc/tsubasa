<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/cover-dark.png">
    <img src="docs/cover.png" alt="tsubasa: つばさ、つなぐ！ (Tsubasa, tsunagu!)" width="100%">
  </picture>
</p>

# tsubasa（含 3x-ui 风格 Linux 一键管理菜单）

> [!IMPORTANT]
> **原作者与上游项目声明**
>
> 本仓库是 **[AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa)** 的 Fork 仓库，核心隧道引擎、协议设计与全部 Go 源码均由原作者 **[AFK-in-RL](https://github.com/AFK-in-RL)** 开发并维护。
>
> 本仓库**未修改任何上游核心源码**，仅在独立目录 [`tsubasa-manager/`](tsubasa-manager/) 中新增了 **仿 3x-ui 风格的 Linux 一键安装与交互式管理脚本**，并配置了 **GitHub Actions 定时自动同步上游代码**（服务端二进制亦直接从原作者官方 Releases 下载并校验 SHA256）。
>
> - 原作者主仓库：[https://github.com/AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa)
> - 配套桌面/分流客户端：[https://github.com/AFK-in-RL/yamabiko](https://github.com/AFK-in-RL/yamabiko)
> - 原作者文档：[英文 README](https://github.com/AFK-in-RL/tsubasa/blob/main/README.md) | [日本語 README](README.ja.md) | [原理解析](docs/how-it-works.md) | [部署场景](docs/setups.md) | [协议规范](PROTOCOL.md) | [威胁模型](THREAT-MODEL.md)

---

## 一、项目简介

**tsubasa（つばさ）** 是一款使用 Go 编写、专为**劣质、高丢包、乱序、特定包长丢弃或限速/阻断 UDP 链路**设计的新一代 UDP 隧道与 VPN 系统。

在跨国公网等高丢包链路（5%~20% 甚至更高丢包）上，传统 TCP 或普通 VPN（如 WireGuard）一旦丢包就会反复等待 RTT 重传并触发拥塞降速，导致高带宽线路也只能跑出极低速度。tsubasa 通过传输层主动重构解决了这一痛点：

### 核心技术亮点
- **自适应前向纠错（FEC + HARQ）**：基于 GF(256) 随机线性编码，无需等待重传即可在接收端原地重建丢包；根据实时尾部丢包动态调节冗余，并内置 AVX-512+GFNI / AVX2 / NEON 硬件指令集加速。
- **TCP 流化传输（`-streams`）**：配合官方客户端 [yamabiko](https://github.com/AFK-in-RL/yamabiko) 使用时，TCP 连接在客户端本地协议栈终结并通过条带编码（Stripe）可靠流跨隧道传输，彻底消除“TCP-over-TCP”重传与拥塞误判，高丢包下仍能跑满接近物理带宽。
- **自动规避丢包包长窗口与 PMTU 发现**：自动探测运营商中间盒静默丢弃的 UDP 包长区间（精确到字节），在 AEAD 密文内部自动填充（Pad-up）或应用层分片（Split）绕过。
- **多路径并行与多端口选路**：支持客户端多 Socket（`-paths N`）与服务端端口范围（如 `:15300-15307`），利用 ECMP 自动探测并优先调度丢包最低、延迟最优的方向路径。
- **现代加密与后量子混合密钥**：`Argon2id` 密码派生 + `X25519` + `HKDF-SHA256` + `AES-256-GCM`（支持 VAES 加速）+ `ML-KEM-768` 抗量子混合密钥交换，防重放且对未认证探测静默无应答。
- **流量混淆与 Chrome QUIC 伪装**：支持无固定特征字节的密钥流混淆（`obfs=tls`），或直接伪装为 **Chrome HTTP/3 (QUIC)** 握手并将非认证探测流量透明回落至真实网站。
- **伪 TCP 自动回退（Fake-TCP）**：当网络封禁或严重限速 UDP 时，服务端与客户端均支持 `transport = auto` 自动无缝切换至伪 TCP 承载且保持会话不中断。

### 实测性能参考（官方 `lossbench.sh`：100 Mbit/s，120 ms RTT，双向随机丢包）

| 双向丢包率 | 无隧道直连 | WireGuard (CUBIC) | WireGuard (BBR) | `tsubasa-tun` 包模式 (BBR) | **tsubasa 流模式 (`yamabiko` + `-streams`)** |
|---|---|---|---|---|---|
| **0%** | 89.7 Mbit/s | 85.9 Mbit/s | 83.0 Mbit/s | 81.9 Mbit/s | **89.8 Mbit/s** |
| **1%** | 1.6 Mbit/s | 1.0 Mbit/s | 62.8 Mbit/s | 71.4 Mbit/s | **88.3 Mbit/s** |
| **5%** | 0.5 Mbit/s | 0.5 Mbit/s | 43.7 Mbit/s | 64.4 Mbit/s | **87.8 Mbit/s** |
| **10%** | 0.3 Mbit/s | 0.2 Mbit/s | 27.2 Mbit/s | 60.5 Mbit/s | **86.8 Mbit/s** |
| **20%** | 0.1 Mbit/s | 0.1 Mbit/s | 7.8 Mbit/s | 55.5 Mbit/s | **84.7 Mbit/s** |
| **30%** | 0.1 Mbit/s | 0.0 Mbit/s | 0.4 Mbit/s | 53.0 Mbit/s | **82.4 Mbit/s** |
| **40%** | 0.0 Mbit/s | 0.0 Mbit/s | 0.1 Mbit/s | 32.6 Mbit/s | **80.0 Mbit/s** |

> 完整测试方法与细节请参阅原作者的 [原理解析 (`docs/how-it-works.md`)](docs/how-it-works.md)。

---

## 二、本仓库特色：3x-ui 风格一键安装与管理菜单

为了简化 Linux 服务器端部署、多用户管理与日常运维，本仓库在 [`tsubasa-manager/`](tsubasa-manager/) 中提供了开箱即用的交互式 Bash 管理工具。

### 1. 一键安装运行（Linux VPS，root 权限）

```bash
curl -fsSL https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo bash /tmp/tsubasa-mgr.sh
```

> 若已是 `root` 用户也可直接省略 `sudo`；若服务器直连 GitHub 较慢，可附加加速前缀运行：
> ```bash
> curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo GH_PROXY="https://ghfast.top/" bash /tmp/tsubasa-mgr.sh
> ```

运行后选择 **`1. 一键安装 / 重新配置 tsubasa`**，脚本会自动完成：
1. 检测服务器架构（`amd64` / `arm64`）与 `/dev/net/tun` 设备；
2. 自动拉取原作者 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa/releases) 最新预编译包并进行 **SHA256 完整性校验**；
3. 交互引导设置监听端口/端口段、传输模式（`udp` / `auto` / `faketcp`）、伪装模式（`obfs` / `Chrome QUIC`）、IPv6 双栈与带宽上限，默认开启高速 **`streams = true`** 与 **`fec = true`**；
4. 自动创建初始用户、放行防火墙（支持 `ufw` / `firewalld` / `iptables`）、安装强化版 `systemd` 开机自启服务，并输出 `tsubasa://` 分享链接；
5. 自动注册全局快捷命令 `/usr/local/bin/tsubasa`。

### 2. 日常管理命令

安装后在服务器任意目录输入 `sudo tsubasa` 即可呼出交互式菜单，也支持以下快捷子命令：

```bash
sudo tsubasa              # 打开 3x-ui 风格交互式管理菜单
sudo tsubasa status       # 查看服务运行状态
sudo tsubasa log          # 查看实时运行日志
sudo tsubasa link         # 导出全部用户的 tsubasa:// 链接（装有 qrencode 可看二维码）
sudo tsubasa users        # 通过本地 -control API 查看在线用户、实时流量与活跃连接
sudo tsubasa reload       # 无中断热重载用户列表 (/etc/tsubasa/peers.toml)
sudo tsubasa update       # 拉取原作者官方最新 Release 升级核心程序（保留配置与用户）
sudo tsubasa self-update  # 从本仓库更新管理脚本本身
sudo tsubasa restart      # 重启服务
```

### 3. 管理脚本主要功能
- **多用户无中断热重载**：基于 `peers.toml` 与本地 Unix Socket 控制接口（`/run/tsubasa.sock`），支持新增用户（自动分配空闲 `10.9.0.x` / `fd09::x` IP 或纯流模式）、重置密码、禁用/启用、删除，**全程不影响其他在线用户**。
- **服务端参数可视化调整**：随时在菜单中切换单端口/端口段（如 `15300-15307`）、`UDP/Fake-TCP`、`obfs/QUIC 伪装`、`max-rate` 限速、客户端互通与双栈 IPv6。
- **内置流量与连接看板**：直接对接 `tsubasa-tun` 原生 `GET /v1/users` 和 `GET /v1/flows` 接口格式化输出各用户累计上传/下载字节数与实时活跃流。

更多脚本细节请参阅 [`tsubasa-manager/README.md`](tsubasa-manager/README.md)。

---

## 三、客户端如何连接

### 推荐方式：使用官方配套客户端 `yamabiko`（唯一支持高速 TCP 流模式）
1. 前往原作者客户端仓库下载对应系统版本：**[AFK-in-RL/yamabiko Releases](https://github.com/AFK-in-RL/yamabiko/releases)**（支持 Windows 图形面板 `yamabiko_gui.exe`、Linux、macOS、FreeBSD）。
2. 在服务器执行 `sudo tsubasa link` 复制对应用户的 `tsubasa://...` 链接。
3. 打开 `yamabiko` 粘贴链接并启动服务。
4. **速度关键检查**：查看 `yamabiko` 日志确认出现 **`the exit takes streams`**，即代表高速 TCP 流模式已生效。

### 其他用法
- **搭配 Clash Verge（Mihomo）**：Mihomo 内核原生不支持 `tsubasa` 协议；如需复用 Clash Verge 规则，可在本地以无网卡代理模式（`socks-listen = "127.0.0.1:1080"`）运行 `yamabiko`，并在 Clash Verge 中添加指向该地址的 `socks5` 节点（开 TUN 时务必对 `yamabiko` 进程及服务器 IP 做 `DIRECT` 防环路，并建议拦截 `443/UDP` 避免浏览器走 HTTP/3）。
- **纯命令行组网 / 单 UDP 端口加速**：可使用本仓库编译的 `tsubasa-tun`、`tsubasa-client`、`tsubasa-server`、`tsubasa-middle`，详见 [`docs/setups.md`](docs/setups.md)。

---

## 四、如何同步原作者最新代码

本仓库已内置 [`.github/workflows/sync-upstream.yml`](.github/workflows/sync-upstream.yml)：
- **自动定时同步**：在 GitHub 的 **Actions** 页面启用工作流后，每天北京时间 `12:00` 会自动拉取 `AFK-in-RL/tsubasa` 的 `main` 分支并合并（若上游更新了原生 `README.md`，脚本会自动保留本仓库的中文 `README.md` 并完整合并其余全部上游代码，无需手动解冲突）。
- **手动触发同步**：可在 Actions 页面点击 **`Sync Upstream` → `Run workflow`** 立即拉取最新代码。

---

## 五、鸣谢、版权与许可证

- **核心项目与版权归属**：感谢原作者 **[AFK-in-RL](https://github.com/AFK-in-RL)** 创作并开放了优秀的 `tsubasa` 与 `yamabiko` 项目。
- **必备声明（来自上游 [`NOTICE`](NOTICE)）**：
  > Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)
- **许可证（[`LICENSE`](LICENSE)）**：本项目遵循原作者的 **[PolyForm Noncommercial License 1.0.0](https://polyformproject.org/licenses/noncommercial/1.0.0)**（源代码可用，非 OSI 开源协议）：
  - **免费允许**：个人自用、学习研究、测试实验、业余爱好，以及慈善机构、教育机构、公共科研组织和政府机构等一切**非商业用途**。
  - **禁止未经授权商用**：任何商业用途（包括公司/企业内部部署、提供付费节点/VPN 服务或集成进商业产品）须联系原作者 [AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa/issues) 获取商业授权。
