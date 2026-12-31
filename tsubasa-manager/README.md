# tsubasa 统一一键安装与交互式管理脚本（落地独立部署 + 多服务器入口中转）

基于官方 [AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa) 与 [AFK-in-RL/yamabiko](https://github.com/AFK-in-RL/yamabiko) Release 二进制外挂封装的 Linux 管理面板（**不修改官方源码，可随上游平滑升级**）。

> **合规提醒**：`tsubasa` / `yamabiko` 采用 `PolyForm Noncommercial License 1.0.0` 非商业许可证，本脚本及部署的服务仅供个人自用、学习研究与非商业用途。

---

## 一键运行（Linux VPS）

```bash
curl -fsSL https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo bash /tmp/tsubasa-mgr.sh
```

> 若已是 `root` 用户可省略 `sudo`；若服务器直连 GitHub 较慢，可带加速前缀运行：
> ```bash
> curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo GH_PROXY="https://ghfast.top/" bash /tmp/tsubasa-mgr.sh
> ```

---

## 交互面板两大模块（清晰区分，互不干扰）

### ▶ 模块 A：落地服务端（独立部署 `tsubasa-tun`）
适合部署在海外落地 VPS，直接供个人客户端 `yamabiko` 使用，或作为国内入口中转机的落地出口：
- **极速 2 步安装**：默认拉取原作者最新版、开启 8 端口选路（`15300-15307`）、`UDP + Fake-TCP` 自动切换、高速 `streams = true` 与 `fec = true`，也支持完整自定义模式；
- **多用户无中断热重载**：基于 `peers.toml` 与 `/run/tsubasa.sock`（`POST /v1/reload`），随时增删改禁用户不掉线；
- **节点导出与实时监控**：一键生成 `tsubasa://` 链接与二维码，查看在线用户流量与活跃连接。

### ▶ 模块 B：入口中转端（多服务器 VLESS / TCP 稳定转发：`yamabiko + gost`）
适合部署在国内入口机 / 中转机，将普通 VLESS(TCP) 等服务通过 tsubasa 抗丢包流隧道转发到**任意多台海外落地服务器**：
- **多服务器同时并行转发**：基于 systemd 多实例模板（`tsubasa-relay-yb@<规则名>` + `tsubasa-relay-gost@<规则名>`），每台落地机独立分配本地 SOCKS5 端口与隧道进程，互不影响；
- **零侵入安全运行**：`yamabiko` 运行在纯代理模式（`mode = "proxy"`），**不创建 TUN 网卡、不改系统路由**，绝不会搞断入口机 SSH；
- **自动防踩坑与流模式验活**：自动拦截误填 `127.0.0.1`（`tsubasa-tun -streams` 会拒绝回环地址，引导填 `10.9.0.1:VLESS端口` 或落地公网 IP），启动后自动检测 `the exit takes streams` 确认高速流模式已生效；
- **客户端零改动**：手机/电脑端继续用 Clash Verge / v2rayN / Shadowrocket 的原 VLESS(TCP) 节点，仅需把地址和端口改为 `入口机IP:入口端口` 即可。

---

## 快捷管理命令

安装完成后自动注册 `/usr/local/bin/tsubasa`，随时运行：

```bash
sudo tsubasa              # 打开分类交互主菜单
sudo tsubasa install      # 快速安装落地服务端
sudo tsubasa relay        # 直接进入多服务器入口转发管理菜单
sudo tsubasa relay-init   # 安装/升级入口中转环境 (yamabiko + gost)
sudo tsubasa link         # 查看落地节点 tsubasa:// 链接
sudo tsubasa users        # 查看落地在线用户与流量统计
sudo tsubasa status       # 同时查看落地端与全部转发规则状态
sudo tsubasa reload       # 热重载落地用户列表
sudo tsubasa update       # 升级落地 tsubasa 核心到最新版
sudo tsubasa self-update  # 更新本管理脚本
```
