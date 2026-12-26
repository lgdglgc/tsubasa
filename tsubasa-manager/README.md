# tsubasa 服务端交互式安装与管理脚本（仿 3x-ui 风格）

基于官方 [AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa) Release 二进制外挂封装的 Linux 一键安装与数字菜单管理工具。

- **二进制来源**：直接下载上游原作者 [AFK-in-RL/tsubasa](https://github.com/AFK-in-RL/tsubasa/releases) 的官方编译包与 `SHA256SUMS`，确保始终同步作者最新版本。
- **零冲突 Fork 结构**：本目录独立存放，**不修改任何上游原生文件**，确保当前 Fork 仓库（[lgdglgc/tsubasa](https://github.com/lgdglgc/tsubasa)）可随时无冲突同步上游新代码。

> **合规提醒**：`tsubasa` 采用 `PolyForm Noncommercial License 1.0.0` 非商业许可证，本脚本及部署的服务仅供个人自用、学习研究与非商业用途。

---

## 一键安装运行（Linux VPS）

在 Linux 服务器上直接执行：

```bash
curl -fsSL https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo bash /tmp/tsubasa-mgr.sh
```

> 若已是 `root` 用户也可直接省略 `sudo`；若服务器访问 GitHub 较慢，可加上加速前缀，例如：
> ```bash
> curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/lgdglgc/tsubasa/main/tsubasa-manager/tsubasa-mgr.sh -o /tmp/tsubasa-mgr.sh && sudo GH_PROXY="https://ghfast.top/" bash /tmp/tsubasa-mgr.sh
> ```

进入菜单后选择 **`1. 一键安装 / 重新配置 tsubasa`**，按向导提示回车即可完成部署、防火墙放行、systemd 自启以及生成 `tsubasa://` 导入链接。

---

## 快捷管理命令

安装完成后会自动注册全局快捷命令 `/usr/local/bin/tsubasa`，随时输入：

```bash
sudo tsubasa              # 打开交互式数字管理菜单
sudo tsubasa status       # 查看服务状态
sudo tsubasa log          # 实时查看日志
sudo tsubasa link         # 导出所有用户的 tsubasa:// 链接
sudo tsubasa users        # 查看实时在线用户、流量与活跃连接
sudo tsubasa reload       # 热重载用户列表 (/etc/tsubasa/peers.toml)
sudo tsubasa update       # 升级 tsubasa 核心程序到作者最新版本
sudo tsubasa self-update  # 更新管理脚本本身到最新版本
sudo tsubasa restart      # 重启服务
```

## 核心功能

- **向导式安装与升级**：自动识别 `amd64/arm64`、获取原作者 GitHub 最新 Release、SHA256 校验、默认开启高速 `streams = true`（TCP 流模式）+ `fec = true` + `gateway = true` + `multi = true`。
- **多用户无中断热重载**：基于 `peers.toml` 与本地控制接口 `unix:/run/tsubasa.sock`（`POST /v1/reload`），新增用户自动分配空闲 `10.9.0.x` / `fd09::x` 内网 IP（也支持纯流代理模式 `ips = "none"`），支持改密、禁用/启用、删除，**全程不断开其他在线设备**。
- **服务端参数交互配置**：支持单端口或端口段（如 `15300-15307`）、传输模式（`udp` / `auto` / `faketcp`）、流量伪装（`obfs` / `Chrome QUIC` + 真实回落站点）、限速 `max-rate`、客户端互通及 IPv6 双栈。
- **链接导出与实时监控**：一键调用原生 `-link` 生成 `yamabiko` 导入链接（装有 `qrencode` 时支持终端直接打印二维码），并通过 `/v1/users` 与 `/v1/flows` 展示各用户实时流量与活跃连接。

## 如何保持与原作者代码同步

因为本仓库未修改任何上游文件，你可以通过以下任意方式同步 `AFK-in-RL/tsubasa` 的最新提交：

1. **GitHub 页面一键同步（最稳妥，支持包含 workflow 的所有更新）**：打开 [https://github.com/lgdglgc/tsubasa](https://github.com/lgdglgc/tsubasa)，点击 **`Sync fork` → `Update branch`**。
2. **GitHub Actions 自动定时同步**：仓库内置 `.github/workflows/sync-upstream.yml`（需在 Fork 的 **Actions** 页面点击启用），每天自动拉取上游 `main` 分支并合并；也可在 Actions 页面手动点击 `Run workflow` 触发。
3. **本地 Git 手动同步**：
   ```bash
   git fetch upstream
   git merge upstream/main
   git push origin main
   ```

## 客户端接入建议

将菜单第 `9` 项生成的 `tsubasa://...` 链接粘贴至配套客户端 **[yamabiko](https://github.com/AFK-in-RL/yamabiko)** 即可直接使用高速流模式。连接后请确认客户端日志中出现 **`the exit takes streams`**。
