# 自动化配方（Cookbook）

> 本文档目前**只有中文版**（English version pending）。里面的命令都是普通 shell，语言无关；命令本身的英文说明见 [DETAILS.md](DETAILS.md)。

LidKeep 的 CLI 是普通命令行工具，因此可以被任何能跑 shell 的自动化接入：
快捷指令、SSH 远程脚本、LaunchAgent、Home Assistant、CI 等。下面是一组可直接套用的配方。

> 前提：CLI 已安装（一行安装脚本或 `brew install --cask hoodas101/tap/lidkeep`）。
> 大多数命令无副作用；涉及「黑屏」的命令在远程场景尤其有用。

---

## 1. 快捷指令（iPhone / Mac 一键黑屏）

用「运行 Shell 脚本」动作包一条命令：

- **熄屏（机器继续跑）：** `lidkeep off`
- **恢复屏幕：** `lidkeep on`
- **切换：** `lidkeep toggle`

把这两个做成一个「熄屏 / 亮屏」的切换快捷指令，放在主屏幕或 Apple Watch 上，
离开座位前点一下即可。

---

## 2. 远程 SSH：黑掉无人值守的 Mac 屏幕

在办公室/家里的 Mac 上保持远程可达，又不想屏幕一直亮着：

```bash
# 离开时（或放进一个「下班」脚本）：
ssh mac@home "lidkeep off"

# 回来时：
ssh mac@home "lidkeep on"
```

`lidkeep on` 在 SSH 上也能恢复菜单栏 App 熄掉的屏幕（两者共享状态）。
配合 `lidkeep status` 可检查远端电源与电量：

```bash
ssh mac@home "lidkeep status"
```

---

## 3. 合盖当作家用服务器 / 下载机

希望笔记本合盖后继续跑（下载、构建、远程访问），且内屏熄灭省电：

```bash
# 接电时：合盖保持唤醒
lidkeep plan --ac --lid nothing
# 想要更稳（电池+合盖也覆盖）需要先装提权助手：
#   sudo lidkeep nosleep install-helper
#   lidkeep nosleep on --system
```

注意：合盖 + 电池 + 不睡是耗电最快的组合，已受电量下限保护（低于下限自动放手）。
长期合盖建议**接电源**。

合盖运行现在还有两个开关，专门用来防止「忘了关」：

```bash
# 合盖最多顶 2 小时，到点自动释放机器并退出守护（0 = 不限）
# 到点后在**开盖之前**不会被自动拉起 —— 插拔电源、周期巡检都不会重置这个时限；
# 开盖后下一个合盖周期重新开始计时。
lidkeep config --lid-timeout 7200

# 合盖 / 开盖时执行命令。成对：on 每个合盖周期至多一次，off 在该周期结束时恰好一次
lidkeep config --lid-on  "…"
lidkeep config --lid-off "…"
```

---

## 4. Home Assistant / 监控面板

`lidkeep status` 输出可被解析。举例（HA 的 `command_line` 传感器，取是否黑屏）：

```yaml
sensor:
  - platform: command_line
    name: Study Mac Blackout
    command: "ssh mac@home 'lidkeep status' | grep -qi blacked && echo 1 || echo 0"
    scan_interval: 30
```

更稳妥的做法是让 HA 通过 `lidkeep doctor` 的 JSON 字段取值；`doctor` 会列出
显示控制、进程、残留等自检项，适合做成「这台 Mac 还正常吗」的看板。

---

## 5. LaunchAgent：开机即进入某种状态

若想开机后自动用某套电源方案（而不是等手动设置），写一个简单的 LaunchAgent
在登录后执行 `lidkeep plan ...`。注意 LidKeep 自身已经是一个登录项，
这里只是补充「登录后应用一次偏好」：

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

## 6. 与 `caffeinate` 的边界（演示/长任务）

LidKeep 的「保持屏幕常亮」(`keepDisplayOn`，`caffeinate -d`) 适合「屏幕必须整夜亮着」
的场景（如投屏演示）。若你只是想阻止系统睡眠而屏幕可以熄，`lidkeep off` + 方案里的
`keepAwake` 更省电。两种都可以和 `caffeinate` 叠加，不会冲突，LidKeep 持有的是
自己名下的断言，并带 owner accounting，不会误关别人的断言。

---

## 7. 排错配方

```bash
lidkeep doctor     # 一键自检：显示控制 / 进程 / 残留 / 远程软件占用
lidkeep status     # 当前状态、电源来源、电量、各断言持有情况
LIDKEEP_LANG=zh lidkeep doctor   # 强制中文输出（调试时方便对照）
```

如果 `disablesleep` 被某远程控制软件（ToDesk / UURemote / TeamViewer）占用，
`doctor` 会明确说「被远程软件持有」，而不是把它当残留让你去修，这种情况是正常的。

---

## 8. 合盖即停掉耗电大户（本地大模型 / 编译 / 下载）

笔记本合盖塞进包里继续跑，最常见的事故是：本机挂着一个大模型服务
（Ollama、llama.cpp、ComfyUI 之类）没人关，机器被顶着不睡、风扇在包里狂转，
一晚上掉掉大半电。用两条合盖命令把「机器的行为」和「服务的行为」绑在一起：

```bash
lidkeep config --lid-timeout 7200                                  # 兜底：最多顶 2 小时
lidkeep config --lid-on  "pkill -f llama-server; pkill -f ollama"   # 合盖时停服务
lidkeep config --lid-off "open -a Ollama"                          # 开盖 / 超时 / 退出时拉起来
```

要点：

- `--lid-off` 在**开盖、超时、守护被停止**这三条路径上都会执行，所以超时自动放开之后，
  不会留下一个还在跑的服务。
- 命令以**你的身份**、经 `/bin/sh -c` 执行，30 秒上限；**不经提权助手**，不需要额外授权。
- 环境里的 `PATH` 已补 `/usr/local/bin` 与 `/opt/homebrew/bin`——从访达启动的 App 继承到的
  `PATH` 几乎为空，不补的话 `pkill`、`node`、`ffmpeg` 这类命令会找不到。
- 命令在**内屏熄灭之后**才执行，所以不会和熄屏逻辑打架。
- 收尾那条（`--lid-off`）请写得**短小、可重复执行**：它跑在守护的退出路径上，
  而接管方只等 3–5 秒就会强制结束守护，慢命令可能被截断。日志里先有
  「开始执行退出命令」、其后没有完成行，就说明被截断了。

> 想查「到底是谁顶着不让睡」：`pmset -g assertions`。除了你自己的服务，
> 第三方远程控制软件（ToDesk、向日葵、UURemote 等）也会持有断言，`lidkeep doctor`
> 会把这种情况和真正的残留区分开。
