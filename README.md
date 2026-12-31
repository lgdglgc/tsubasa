<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/cover-dark.png">
    <img src="docs/cover.png" alt="tsubasa: つばさ、つなぐ！ (Tsubasa, tsunagu!)" width="100%">
  </picture>
</p>

# tsubasa（落地独立部署 + 多服务器入口中转统一面板）

> [!IMPORTANT]
> **原作者与上游项目声明**
>
> 本仓库是 **[AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa)** 的 Fork 仓库，核心隧道引擎、传输协议与全部 Go 源码均由原作者 **[AFK-in-RL](https://github.com/AFK-in-RL)** 开发并维护。
>
> 本仓库**未修改任何上游核心源码**，仅在独立目录 [`tsubasa-manager/`](tsubasa-manager/) 中提供了 **仿 3x-ui 风格的 Linux 统一一键安装与分类管理脚本**（同时支持 **落地服务端独立部署** 与 **多服务器 VLESS/TCP 入口中转**），并配置了 **GitHub Actions 每日自动同步上游代码**（程序二进制均直接从原作者官方 Releases 下载并校验 SHA256）。
>
> - 原作者主仓库：[https://github.com/AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa)
> - 配套客户端仓库：[https://github.com/AFK-in-RL/yamabiko](https://github.com/AFK-in-RL/yamabiko)
> - 原作者文档：[英文 README](https://github.com/AFK-in-RL/tsubasa/blob/main/README.md) | [日本語 README](README.ja.md) | [原理解析](docs/how-it-works.md) | [部署场景](docs/setups.md) | [协议规范](PROTOCOL.md) | [威胁模型](THREAT-MODEL.md)

---

## 一、项目简介与核心技术

**tsubasa（つばさ）** 是一款使用 Go 编写、专为**高丢包、严重乱序、特定包长被丢弃或 UDP 被限速/阻断的跨国劣质链路**设计的新一代 UDP 隧道与 VPN 系统。

### 核心技术亮点
- **自适应前向纠错（FEC + HARQ）**：基于 GF(256) 随机线性编码原地重建丢包，无需等待 RTT 重传，内置 AVX-512+GFNI / AVX2 / NEON 汇编加速。
- **TCP 流化传输（`-streams`）**：配合 [yamabiko](https://github.com/AFK-in-RL/yamabiko) 将 TCP 连接转为条带编码可靠流跨隧道传输，彻底消除“TCP-over-TCP”重传与拥塞骤降，高丢包下依然跑满接近物理带宽。
- **丢包包长窗口自动规避 & PMTU 发现**：精确到字节探测中间盒丢包尺寸区间，在 AEAD 密文内部自动填充（Pad-up）或应用层分片（Split）。
- **多路径并发与多端口选路**：客户端开多 Socket（`paths = 4`）+ 服务端端口段（如 `:15300-15307`，上限 64 个端口），自动调度丢包最低、延迟最优路径。
- **抗量子混合加密 & Chrome QUIC 伪装**：`Argon2id` + `X25519` + `AES-256-GCM` + `ML-KEM-768` 抗量子密钥升级；支持密钥流混淆（`obfs=tls`）或 Chrome HTTP/3 伪装与真实站点探测回落。
- **Fake-TCP 自动回退（`transport = "auto"`）**：跨国 UDP 被阻断或限速时无缝切换至伪 TCP 承载且保持会话不中断。

### 实测性能对比（官方 `lossbench.sh`：100 Mbit/s，120 ms RTT，双向随机丢包）

| 双向丢包率 | 无隧道直连 | WireGuard (CUBIC) | WireGuard (BBR) | `tsubasa-tun` 包模式 (BBR) | **tsubasa 流模式 (`yamabiko` + `-streams`)** |
|---|---|---|---|---|---|
| **0%** | 89.7 Mbit/s | 85.9 Mbit/s | 83.0 Mbit/s | 81.9 Mbit/s | **89.8 Mbit/s** |
| **1%** | 1.6 Mbit/s | 1.0 Mbit/s | 62.8 Mbit/s | 71.4 Mbit/s | **88.3 Mbit/s** |
| **5%** | 0.5 Mbit/s | 0.5 Mbit/s | 43.7 Mbit/s | 64.4 Mbit/s | **87.8 Mbit/s** |
| **10%** | 0.3 Mbit/s | 0.2 Mbit/s | 27.2 Mbit/s | 60.5 Mbit/s | **86.8 Mbit/s** |
| **20%** | 0.1 Mbit/s | 0.1 Mbit/s | 7.8 Mbit/s | 55.5 Mbit/s | **84.7 Mbit/s** |
| **30%** | 0.1 Mbit/s | 0.0 Mbit/s | 0.4 Mbit/s | 53.0 Mbit/s | **82.4 Mbit/s** |
| **40%** | 0.0 Mbit/s | 0.0 Mbit/s | 0.1 Mbit/s | 32.6 Mbit/s | **80.0 Mbit/s** |

---

## 二、一键安装与统一管理面板使用说明

### 1. 一键运行（落地机与大流量入口中转机通用）

在任意 Linux VPS（Ubuntu / Debian / CentOS / Rocky，需 root 权限）上执行：

```bash
curl -fsSL https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo bash /tmp/tsubasa-mgr.sh
```

> - 若当前已是 `root` 用户，可省略 `sudo`；
> - 若服务器直连 GitHub 较慢，可带加速前缀运行：
>   ```bash
>   curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo GH_PROXY="https://ghfast.top/" bash /tmp/tsubasa-mgr.sh
>   ```
> - **已安装过旧版脚本的服务器**，直接一行更新并打开新版菜单：
>   ```bash
>   sudo tsubasa self-update && sudo tsubasa
>   ```

### 2. 交互面板预览与功能分区（两大模块清晰区分）

运行 `sudo tsubasa` 后进入如下分类交互面板，顶部状态栏同时展示 **[落地端]** 与 **[中转端]** 运行状态，下方按角色清晰分区：

```text
╔══════════════════════════════════════════════════════════════╗
║      tsubasa 统一管理面板（落地独立部署 + 多服务器入口中转）   ║
╠══════════════════════════════════════════════════════════════╣
║  [落地端] 状态: 运行中 | 监听: :15300-15307 (auto) | 用户: 2/64
║  [中转端] 环境: 已就绪 | 转发规则: 3/3 运行中
║  [主  机] 对外地址: example.com | 加速代理: 无
╚══════════════════════════════════════════════════════════════╝

  ▶ 模块 A：落地服务端（独立部署 tsubasa-tun，供客户端或中转机连接）
    1. 一键安装 / 重装落地服务端（支持极速默认 2 步完成）
    2. 落地服务控制（启动 / 停止 / 重启 / 日志 / 升级）
    3. 修改落地配置（端口段 / Fake-TCP / QUIC伪装 / IPv6 / 限速）
    4. 落地用户管理（新增 / 改密 / 禁用 / 删除，无中断热重载）
    5. 查看落地节点链接 (tsubasa://) & 实时在线流量

  ▶ 模块 B：入口中转端（多服务器 VLESS/TCP 转发：yamabiko + gost）
    6. 一键安装 / 升级入口中转环境 (yamabiko + gost)
    7. 多服务器转发管理（新增 / 编辑 / 启停 / 日志 / 删除）
    8. 全部转发规则一键 启停 / 重启

  ▶ 系统与维护
    9. 防火墙一键放行（落地端口 + 全部入口转发端口）
    10. 更新本管理脚本 (lgdglgc/tsubasa)
    11. 卸载管理（可分别卸载落地端 / 中转端 / 全部）
    0. 退出脚本
```

选择 **`7. 多服务器转发管理`** 后进入独立转发列表子菜单：

```text
---------- 多服务器入口转发规则列表 (/etc/tsubasa/relays) ----------
规则名       入口端口   落地目标(VLESS/TCP)      协议     本地SOCKS  运行状态
--------------------------------------------------------------------------------------
us1          :20001     10.9.0.1:443             tcp      127:18101  运行中
jp1          :20002     10.9.0.1:8443            tcp      127:18102  运行中
hk1          :20003     10.9.0.1:2053            tcp      127:18103  运行中
--------------------------------------------------------------------------------------

  1. 新增落地服务器转发规则（支持同时转发多台 VLESS/TCP 服务器）
  2. 编辑已有规则
  3. 启动单条规则
  4. 停止单条规则
  5. 重启单条规则
  6. 查看单条规则日志（确认流模式 & 连接状态）
  7. 删除单条规则
  0. 返回主菜单
```

各模块能力说明：

- **▶ 模块 A：落地服务端（独立部署 `tsubasa-tun`）**
  1. **一键安装 / 重装落地服务端**：支持**极速默认安装**（敲 2 下回车自动部署最新版、8 端口选路 `15300-15307`、`UDP+FakeTCP` 自动切换、高速 `streams + fec`、创建初始用户并直接打印 `tsubasa://` 链接）与**完整自定义安装**；
  2. **落地服务控制**：启动 / 停止 / 重启 / 实时日志 / 升级核心到原作者最新 Release；
  3. **修改落地配置**：单端口或端口段（最多 64 端口）、传输模式（`udp`/`auto`/`faketcp`）、伪装模式（`obfs`/`Chrome QUIC` + 回落站点）、IPv6 双栈、出口限速 `max-rate`、客户端互通；
  4. **落地用户管理**：新增（自动分配空闲内网 IP 或纯流模式）、重置密码、禁用/启用、删除，全程通过 `/run/tsubasa.sock` **无中断热重载**；
  5. **节点链接 & 实时流量**：一键导出 `tsubasa://` 链接与终端二维码，查看在线用户累计流量与活跃连接。

- **▶ 模块 B：入口中转端（多服务器 VLESS / TCP 转发：`yamabiko + gost`）**
  6. **一键安装 / 升级入口中转环境**：自动下载并校验最新 `yamabiko` + `gost v3`，安装 systemd 多实例模板 `tsubasa-relay-yb@%i` 与 `tsubasa-relay-gost@%i`；
  7. **多服务器转发管理**：新增 / 编辑 / 启停 / 重启 / 日志查看 / 删除，**一台海外大流量入口机可同时稳定转发任意多台落地服务器**；
  8. **全部转发规则一键启停 / 重启**。

- **▶ 系统与维护**
  9. **防火墙一键放行**（同步放行落地端口与全部入口转发端口，兼容 `ufw` / `firewalld` / `iptables`）；
  10. **更新本管理脚本**（`self-update`）；
  11. **分类卸载**（支持仅卸载落地端、仅卸载入口中转端、或彻底清理全部）。

---

## 三、两大典型部署场景实战

### 场景一：单台海外 VPS 独立部署（供个人电脑直连）

1. 在海外 VPS 运行一键命令，菜单选 **`1. 一键安装落地服务端`** → 选 **`1. 极速默认安装`**；
2. 回车确认公网 IP 或域名，等待安装完成后复制输出的 **`tsubasa://...`** 链接；
3. 在个人电脑安装客户端 **[yamabiko](https://github.com/AFK-in-RL/yamabiko/releases)**（Windows / Linux / macOS），粘贴链接启动并确认日志出现 **`the exit takes streams`** 即可高速使用。

---

### 场景二：海外大流量入口机 + 多台 VLESS(TCP) 落地机高速转发

适合用一台**海外大流量 / 大带宽中转机**作为统一入口，借助 `tsubasa` 抗丢包流隧道把流量稳定、暴力转发给后端一台或多台 VLESS(TCP) 落地机（如原生 IP / 家宽 / 跨区高丢包落地机）；手机/电脑继续用 **Clash Verge / v2rayN / Shadowrocket** 的原 VLESS(TCP) 节点即可：

```text
手机 / 电脑（原 VLESS 客户端，仅把节点地址改为 大流量入口机IP:入口端口）
   │  直连大流量入口机
   ▼
[海外大流量入口中转机 — 模块 B]
   ├─ 规则 us1: :20001 ─▶ gost ─▶ yamabiko(127.0.0.1:18101) ══ tsubasa 流隧道 ══▶ 落地机 1 (VLESS)
   ├─ 规则 jp1: :20002 ─▶ gost ─▶ yamabiko(127.0.0.1:18102) ══ tsubasa 流隧道 ══▶ 落地机 2 (VLESS)
   └─ 规则 hk1: :20003 ─▶ gost ─▶ yamabiko(127.0.0.1:18103) ══ tsubasa 流隧道 ══▶ 落地机 3 (VLESS)
```

#### 操作步骤
1. **在每台落地机上**：
   - 确保该落地机上的 VLESS(TCP) 服务端（如 3x-ui / Xray）监听在 **`0.0.0.0:VLESS端口`**（不要仅监听 `127.0.0.1`）；
   - 运行本脚本选 **`1`** 安装落地服务端（已装好则跳过），执行 `sudo tsubasa link` 复制该落地机的 `tsubasa://...` 链接（多台或多人共用建议选 `4` 新建专用用户如 `relay1`）。
2. **在海外大流量入口中转机上**：
   - 运行本脚本，选 **`7. 多服务器转发管理`** → **`1. 新增落地服务器转发规则`**（首次会自动安装 `yamabiko` + `gost` 环境）；
   - 按提示依次输入：
     - **规则名称**：如 `us1`（每台落地机一个名字，彼此独立进程、互不干扰）
     - **落地机链接**：粘贴第 1 步复制的 `tsubasa://...`
     - **本机入口端口**：如 `20001`（下一台填 `20002`、`20003`...）
     - **落地机 VLESS 目标**：填 **`10.9.0.1:你的VLESS端口`**（推荐走落地 TUN 内网，落地机甚至无需对公网暴露 VLESS 端口）或 **`落地机公网IP:你的VLESS端口`**
     - **并发路径 `paths`**：建议 `4`~`8`，充分利用大流量入口机的并发与端口段选路能力
   - 启动后脚本会自动检测并提示 **`the exit takes streams`**（高速流模式已生效）；重复添加即可同时承载多台落地服务器。
3. **在你的手机/电脑 VLESS 客户端上**：
   - 复制原 VLESS(TCP) 节点，**仅把服务器地址改为 `入口机IP`、端口改为 `20001`**，其余 UUID / Reality 公钥 / SNI / 指纹 / Flow 全部原样保留。

> [!WARNING]
> **中转避坑提醒**：
> 1. 落地目标地址**切勿填写 `127.0.0.1:端口`**（`tsubasa-tun -streams` 内置 `refuseLocalTarget` 会直接拒绝连接回环地址），脚本已内置拦截提醒，请务必填写 `10.9.0.1:VLESS端口` 或落地公网 IP；
> 2. 入口机上的 `yamabiko` 始终运行在无网卡纯代理模式（`mode = "proxy"`），不创建 TUN 网卡、不修改任何系统路由，不会导致入口机 SSH 失联；
> 3. 若入口机到落地机链路存在 UDP 限速或丢包，确保落地端传输模式设为 `auto`（极速默认安装已自动开启）。

---

## 四、日常快捷管理命令速查

安装完成后系统会自动注册全局命令 `/usr/local/bin/tsubasa`：

```bash
sudo tsubasa              # 打开分类交互式管理面板
sudo tsubasa install      # 快速安装落地服务端
sudo tsubasa relay        # 直接进入多服务器入口转发管理菜单
sudo tsubasa relay-init   # 安装或升级入口中转环境 (yamabiko + gost)
sudo tsubasa status       # 同时查看落地端与全部转发规则运行状态
sudo tsubasa link         # 导出落地用户的 tsubasa:// 链接
sudo tsubasa users        # 查看落地在线用户、活跃流与累计流量
sudo tsubasa reload       # 无中断热重载落地用户列表 (/etc/tsubasa/peers.toml)
sudo tsubasa log          # 实时查看落地服务端日志
sudo tsubasa update       # 升级落地 tsubasa 核心到原作者最新 Release
sudo tsubasa self-update  # 从本仓库更新管理脚本本身
sudo tsubasa uninstall    # 进入分类卸载菜单
```

---

## 五、如何同步原作者最新代码

本仓库内置 [`.github/workflows/sync-upstream.yml`](.github/workflows/sync-upstream.yml)：
- **每日自动同步**：在 GitHub **Actions** 页面启用后，每天北京时间 `12:00` 自动拉取 `AFK-in-RL/tsubasa` 的 `main` 分支并合并（若上游更新原生 `README.md`，工作流会自动保留本仓库的中文 `README.md` 并完整合并其余全部核心代码）；
- **手动触发**：随时在 Actions 页面点击 **`Sync Upstream` → `Run workflow`** 立即同步。

---

## 六、鸣谢、版权与许可证

- **原作者与版权归属**：感谢原作者 **[AFK-in-RL](https://github.com/AFK-in-RL)** 创作并开放了优秀的 `tsubasa` 与 `yamabiko` 项目；中转端口转发组件使用了开源项目 [go-gost/gost](https://github.com/go-gost/gost)。
- **必备声明（来自上游 [`NOTICE`](NOTICE)）**：
  > Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)
- **许可证（[`LICENSE`](LICENSE)）**：本项目遵循原作者的 **[PolyForm Noncommercial License 1.0.0](https://polyformproject.org/licenses/noncommercial/1.0.0)**（源代码可用，非 OSI 开源协议）：
  - **免费允许**：个人自用、学习研究、测试实验、业余爱好，以及慈善机构、教育机构、公共科研组织和政府机构等一切**非商业用途**；
  - **商业使用须授权**：任何商业用途（包括公司/企业内部部署、提供付费节点/VPN 服务或集成进商业产品）须联系原作者 [AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa/issues) 获取商业授权。
