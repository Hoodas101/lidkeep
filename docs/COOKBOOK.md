# LidKeep 自动化配方（Cookbook）

> 本文档提供常用自动化场景的现成命令配方（CLI 详述见 [DETAILS.md](DETAILS.md)）。前提：已安装 `lidkeep` CLI。

---

## 1. Apple 快捷指令（iPhone / Mac 一键控制）

在快捷指令中使用「运行 Shell 脚本」动作，放到主屏幕或 Apple Watch 上：
- **熄屏（机器继续跑）**：`lidkeep off`
- **恢复屏幕**：`lidkeep on`
- **一键切换**：`lidkeep toggle`

---

## 2. 远程 SSH 控屏与查状态

`lidkeep` 的 CLI 与菜单栏 App 共享状态，SSH 登录即可控制或恢复桌面端的屏幕状态：

```bash
ssh mac@home "lidkeep off"     # 离开时熄屏
ssh mac@home "lidkeep on"      # 回来时恢复
ssh mac@home "lidkeep status"  # 查看电源来源、电量与当前状态
```

---

## 3. 合盖当作家用服务器 / 下载机

```bash
# 插电时合盖保持唤醒
lidkeep plan --ac --lid nothing

# 若需电池下也合盖运行（先安装提权助手）：
sudo lidkeep nosleep install-helper
lidkeep nosleep on --system
```

建议配合 `lidkeep config --lid-timeout 7200` 设定合盖运行上限（如 2 小时），防止长期忘关导致过热或耗尽电池。

---

## 4. 合盖自动停掉本地大模型 / 耗电服务

防止笔记本合盖塞进包里时，后台的 Ollama / llama.cpp / ComfyUI 继续满载发热：

```bash
lidkeep config --lid-timeout 7200                                  # 最多运行 2 小时
lidkeep config --lid-on  "pkill -f llama-server; pkill -f ollama"   # 合盖熄屏后停服务
lidkeep config --lid-off "open -a Ollama"                          # 开盖 / 超时 / 退出时恢复
```

- 命令以当前用户身份执行（30 秒上限，已补齐 `/opt/homebrew/bin` 与 `/usr/local/bin` 至 `PATH`）。
- `--lid-off` 在退出路径上仅等待 3–5 秒，请编写简短且可重复执行的命令。

---

## 5. Home Assistant 状态监控

结合 `lidkeep status` 接入 Home Assistant 监控面板：

```yaml
sensor:
  - platform: command_line
    name: Study Mac Blackout
    command: "ssh mac@home 'lidkeep status' | grep -qi blacked && echo 1 || echo 0"
    scan_interval: 30
```

如需更细致的设备健康状态（显示控制、进程、残留检查），可解析 `lidkeep doctor` 输出。

---

## 6. LaunchAgent 开机自动应用电源方案

如需登录后自动切到指定电源方案，可添加用户级 LaunchAgent：

```xml
<!-- ~/Library/LaunchAgents/com.example.lidkeep-prefs.plist -->
<key>ProgramArguments</key>
<array>
  <string>/opt/homebrew/bin/lidkeep</string>
  <string>plan</string>
  <string>--ac</string>
  <string>--lid</string>
  <string>nothing</string>
</array>
<key>RunAtLoad</key><true/>
```

---

## 7. 快速排错

```bash
lidkeep doctor                  # 一键自检（显示控制 / 进程 / 远控占用）
LIDKEEP_LANG=zh lidkeep doctor  # 强制中文输出便于对照
pmset -g assertions             # 查看当前系统全部防睡眠断言持有者
```

> 若 ToDesk / 向日葵 / UURemote / TeamViewer 正在运行，`lidkeep doctor` 会提示「由远程软件持有」，属于正常共存状态。
