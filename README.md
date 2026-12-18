# 🚀 VPS 独立版 WARP Google / Gemini / Antigravity 智能解锁脚本

[![Platform](https://img.shields.io/badge/platform-Debian%20%7C%20Ubuntu%20%7C%20CentOS-orange.svg)]()
[![Cloudflare WARP](https://img.shields.io/badge/Cloudflare-WARP-f38020.svg)]()

基于 **Sing-box 用户态 WireGuard + Split DNS + 本地 `.srs` 规则集** 打造的独立版 Google / AI 解锁工具，彻底替代旧版 `dnsmasq + ipset + iptables` 方案，解决重启断网、DNS 锁死、双栈串台以及 `policies.google.com` 隐性送中问题。

仅对 **Google 全家桶、Play 商店、YouTube、Gemini、Antigravity（可选 ChatGPT / Claude）** 定向走 WARP 出口，其余流量 100% 走 VPS 原生直连。

---

## 🌟 核心优势（新版架构）

- **绝不破坏原生网络与 DNS**：不修改 `/etc/resolv.conf`，不强占 53 端口，不写 `iptables/ipset` 死规则；与 `3x-ui`、`x-ui`、`Xray`、`Sing-box`、`Hysteria2` 及其他面板**完全隔离共存**。
- **双模式自由切换**：
  1. **TUN 透明分流模式（默认）**：创建独立 `warp-tun` 网卡，本机现有代理面板无需任何路由改动即可自动解锁；
  2. **SOCKS5 / HTTP 本地代理模式**：仅监听 `127.0.0.1:40000` (SOCKS5) 与 `127.0.0.1:40001` (HTTP)，适合 OpenVZ 无 TUN 环境或面板指定出站对接。
- **高精度防送中检测（对齐 Gemini `1060` 判定）**：
  - 同时校验 `policies.google.com/terms`（`Vcenbf` 与 `Country version`）、YouTube `countryCode`、`gemini.google.com/app` 与 `antigravity.google`，彻底拦截“YouTube 报正常但 Google 政策引擎已送中”的假正常 IP。
- **双栈联合探测选路（兼容 `antigravity.google`）**：
  - 自动探测 IPv4 与 IPv6 出口纯净度：两者均干净时自动锁定 `prefer_ipv6`（兼顾纯净 IPv6 主出口与纯 IPv4 域名 `antigravity.google`）；若 IPv4 送中则自动寻优或回退严格单栈，彻底杜绝双栈混流导致 Gemini 间歇性报错。
- **自动拦截 QUIC (UDP 443)**：强制浏览器访问 Google / Gemini 时毫秒级回退到稳定 TCP HTTP/2，避免 WireGuard 环境下浏览器转圈卡死。
- **每小时无人值守巡检自愈**：内置 `warp-unlock-checker.timer`，检测到送中或隧道异常后二次防抖复测，自动切栈、轮换 Endpoint 或重注册新凭证。
- **自动清理旧版残留**：首次运行会自动清理早期旧脚本遗留的 `warp0`、`dnsmasq`、`ipset`、`iptables 51820` 及 `/etc/resolv.conf` 写保护锁。

---

## 📥 一键安装与使用

在 Linux VPS（Debian / Ubuntu / CentOS / AlmaLinux / Rocky）中以 `root` 运行：

```bash
bash <(curl -sL https://raw.githubusercontent.com/vps8899/warp-google-unlock/main/warp-google.sh)
```

安装后可在任意终端直接输入快捷命令重新打开管理面板：

```bash
warp-google
```

### 常用子命令
```bash
warp-google status    # 查看当前分流模式、出口 IP 与地区状态
warp-google check     # 立即检测 Google 识别地区与 Gemini 可用性
warp-google refresh   # 手动刷新 WARP 出口 IP
warp-google logs      # 查看运行日志与每小时巡检定时器状态
warp-google uninstall # 彻底卸载并恢复纯净网络
```

---

## 🔌 面板对接说明（仅模式 2 需要，模式 1 免配置）

如果您选择 **模式 2（本地代理模式）**，脚本会在本地开启：
- **SOCKS5**：`127.0.0.1:40000`
- **HTTP**：`127.0.0.1:40001`

在 `3x-ui` / `Xray` / `Sing-box` 面板中添加一个 `socks` 出站指向 `127.0.0.1:40000`，并将 Google / AI 域名路由到该出站即可（甚至直接作为默认出站也行——Sing-box 内部已做好分流，非 Google/AI 流量依然自动走 VPS 原生直连）。

---

## 📋 默认分流范围

- **Google 核心与 Play 商店**：`google.com`、`googleapis.com`、`gstatic.com`、`googleusercontent.com`、`gvt1~3.com`、`ggpht.com`、`xn--ngstr-lra8j.com`、`android.com`、`googleplay.com` 等（结合 `geosite-google.srs` 全量规则集）
- **YouTube**：`youtube.com`、`youtu.be`、`ytimg.com`、`googlevideo.com`
- **Google AI 矩阵**：`gemini.google.com`、`aistudio.google.com`、`ai.google.dev`、`generativelanguage.googleapis.com`、`notebooklm.google.com`、`deepmind.com`、`deepmind.google`、`antigravity.google`、`antigravity.dev`（结合 `geosite-google-gemini.srs`）
- **可选扩展**：安装时可交互选择是否一并接管 `OpenAI / ChatGPT` 与 `Claude`。
