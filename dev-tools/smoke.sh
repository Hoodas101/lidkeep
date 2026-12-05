#!/bin/bash
# lidkeep 端到端冒烟测试
#
# 目的：把「改了代码还能不能用」从人工验证变成一条命令。
# 覆盖：版本/诊断输出、参数校验、配置往返、电量保护、关屏与恢复、孤儿进程、
#       防睡眠启停、合盖熄屏与恢复（模拟）、提权助手资产一致性、守护掉电自停、
#       守护唯一性、「息屏后保持唤醒」是否真的持有断言、它的电量下限释放、
#       进程归属判定（不得被命令行里的路径字样骗到）、过热保护的分级放手与自动恢复。
#
# 慢用例的门控（两者需要相反的运行条件，各跑一次才全覆盖）：
#   SMOKE_FULL=1 + App 未常驻  → 跑【11】合盖守护掉电自停
#   SMOKE_FULL=1 + App 常驻    → 跑【13】常亮的电量下限释放、【14】息屏保持唤醒的电量下限释放、
#                                【16】过热保护（serious 不放手 / critical 放手 / 降温后恢复）
# 无论哪次运行，脚本都会在结尾把 config.json 还原成跑之前那份。
#
# 用法:
#   ./dev-tools/smoke.sh [CLI 路径]        # 默认 build/lidkeep
#   SMOKE_FULL=1 ./dev-tools/smoke.sh      # 强制跑真实关屏测试
#
# 设计取舍：
#   * 检测到菜单栏 App 正在常驻时，跳过真实关屏测试——那会打断用户当前会话，
#     而且测的是已安装的旧二进制，不是刚构建出来的这份。
#   * 检测不到可用亮度接口（如 CI 的虚拟显示）时同样跳过，而不是记失败。

set -uo pipefail

# 断言基于中文案文，而 CLI 会跟随系统语言（CI 是英文系统）→ 这里锁定为中文。
# 需要测英文时: SMOKE_LANG=en ./dev-tools/smoke.sh
export LIDKEEP_LANG="${SMOKE_LANG:-zh}"

# 电量守卫会拦住「开启防睡眠」，而它同时取决于真实电池状态与 config 里的 batteryFloor：
# 本机（有电池）电量低于下限时，【6】【7】【12】会集体假失败，看起来像代码回归 ——
# 本机实测踩到过（batteryFloor=80 / 电量 75%）。CI 的 runner 没有电池，那里不会出现，
# 所以这条只会在开发者自己的机器上骗人，正是最该钉死的一类。把电池状态钉成
# 「接电源 95%」，让结果只取决于代码；需要验证低电量路径的用例（【4】）自己覆盖它。
export LK_SIMULATE_BATTERY="${LK_SIMULATE_BATTERY:-95,ac,charging}"

B="${1:-build/lidkeep}"
CFG="$HOME/Library/Application Support/LidKeep/config.json"
SUP_DIR="$(dirname "$CFG")"      # 配置与状态文件同目录（_sim-battery / nosleep.pid 等）
# 还原目标必须钉死成真实路径，不能用 ${CFG}：【3】会把 ${CFG} 指向隔离目录，
# 若它半途 abort，$CFG 指向的目录已被删掉，还原就会 cp 到一个不存在的地方。
REAL_CFG="$CFG"
REAL_RT="$SUP_DIR/runtime.json"
REAL_PID="$SUP_DIR/nosleep.pid"
pass=0; fail=0; skip=0
# 【15】用的诱饵进程（命令行里带路径字样、可执行文件却不是本程序）。声明在 cleanup 之前，
# 半途中断时也能被收走，不会留一个 60 秒的 sleep 挂在系统里。
DECOY_PIDS=""

# 等待条件成立，最多 $1 秒（0.1 秒粒度）；成立返回 0，超时返回 1。
#
# 用来替换「等某个可观测条件」的固定 sleep。固定等待两头都不对：条件通常 0.3 秒内
# 就成立，剩下的时间是白等；慢机器上又可能不够，于是测试变成偶发红。
# 轮询把「等多久」交给事实而不是常量。
#
# **不要**拿它替换「等物理时间流逝」的等待（例如「serious 级别 40 秒不放手」那种
# 反向断言）：那类断言的语义就是「观察足够长的时间且什么都没发生」，提前返回
# 等于把断言变成空转。
wait_secs() {
    _secs="$1"; shift
    _i=0
    _tries=$(( _secs * 10 ))
    while [ "$_i" -lt "$_tries" ]; do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.1
        _i=$(( _i + 1 ))
    done
    return 1
}

# 守护确实已经不在了（pid 文件被删，或文件里的 pid 已死）。
# 与 daemon_alive 互为反面；单独写一份是因为 daemon_alive 定义在【11】附近，
# 而【4】就要用到反面的判据。
nosleep_gone() {
    [ -f "$SUP_DIR/nosleep.pid" ] || return 0
    ! kill -0 "$(cat "$SUP_DIR/nosleep.pid" 2>/dev/null)" 2>/dev/null
}

# 这份 config.json 是用户真实在用的。测试会改方案、改电量下限，跑完必须原样放回去
# —— 否则「跑一次 make test，自己的设置就没了」，真实踩过，用户只会觉得莫名其妙。
#
# 但**光靠还原是不够的**：`nosleep off` 默认会把当前电源那套的合盖项归位成 sleep
# （那是给「用户亲手敲 off」准备的语义），而常驻 App 会在 15 秒内检测到这次「外部
# 改动配置」，据此停掉合盖守护并把 lidAwake 写成 false —— 这一串反应**可能晚于**
# 本脚本的还原，于是还原之后配置仍是不一致的。实测：一次验证跑完，planAC.lid 从
# nothing 变成 sleep、lidAwake 从 true 变成 false，用户设的合盖保护就这么没了。
# 所以下面每一处 nosleep off 都必须带 --no-touch-plan --no-persist：
# 测试要的只是「清场」，不是「改用户的方案」。这条约束在源码里早有断言
# （见 regress.sh 的「降级回滚的 nosleep off 带 --no-touch-plan」），脚本自己却漏了。
cp "$CFG" /tmp/bs_cfg_user_backup.json 2>/dev/null || true
# 状态文件也要备份：【7】的 `nosleep on --timeout 2` 到点自停会清掉 lidAwake，
# 那是正确行为（超时结束路径 touchPlan=false，只清标志），但测试不该留下它。
# 只还原 config.json 已经不够了 —— lidAwake 早就搬出那份文件。
cp "$REAL_RT" /tmp/bs_runtime_user_backup.json 2>/dev/null || true

# ---- 运行态快照 ----
#
# 上面两份备份还原的是**文件**，不是**运行态**。【7】里那句 `nosleep off` 真的会停掉
# 用户正在用的合盖守护 —— 它的清理是**全机**语义（按可执行文件认归属），不认 pid 文件
# 属于哪个数据目录，所以 `LIDKEEP_DATA_DIR` 隔离不了它。跑完 runtime.json 仍写着
# lidAwake=true，守护进程却已经没了：菜单说「合盖不睡：开」，合上盖子照样睡。
#
# 不记「跑前快照」。还原的判据是**用户配置的意图**（runtime.json 的 lidAwake），
# 理由见 cleanup 里的注释：快照在「测试期间守护被 App 停掉」时会是空的，
# 于是还原静默跳过 —— 用户配置写着合盖不睡，却一个守护都没有。

# 清场 + 兜底还原。
# 电量模拟钩子是**上一轮被中断的测试**最可能的残留：留着它，常驻 App 会以为电量只剩
# 10%，电量触底动作立刻触发并把用户的方案改掉。实测踩过：一次冒烟莫名报「方案被回写
# 覆盖」，根因就是外部对抗脚本留下的 _sim-battery，与本次改动毫无关系。
# 用 trap 而不是只写在末尾：半途 Ctrl-C / 断言 exit 时也必须还原用户配置。
cleanup() {
    if [ -n "${DECOY_PIDS:-}" ]; then
        for p in $DECOY_PIDS; do kill "$p" 2>/dev/null; done
    fi
    rm -f "$(dirname "$CFG")/_sim-battery" "$(dirname "$CFG")/_sim-thermal"
    # 隔离目录兜底：若【3】中途 abort，切回真实目录那段没跑到，这里把它收走。
    rm -rf "${LIDKEEP_DATA_DIR:-}"
    if [ -f /tmp/bs_cfg_user_backup.json ]; then
        # **原子替换**：`cp` 是先截断再写，常驻 App 的 15 秒巡检正好读到中间态，日志里
        # 就会留下「config.json 存在但无法解析」，P0 守卫随之关掉一整轮写入通道。
        # 实测：一次 make test 就踩到过。同目录 mv 是原子的，App 只会看到旧文件或新文件。
        tmp_cfg="$REAL_CFG.restore.$$"
        if cp /tmp/bs_cfg_user_backup.json "$tmp_cfg" 2>/dev/null; then
            mv -f "$tmp_cfg" "$REAL_CFG"
        fi
        rm -f "$tmp_cfg" 2>/dev/null || true
    fi
    # 状态同理。不还原就等于「跑一次 make test，用户的合盖模式被关掉」：
    # App 在跑时它会在 15 秒内按方案把守护装回来（日志里那行「标志被外部改为关」
    # 就是这一串反应），但 App 没在跑时没有人替它恢复。
    if [ -f /tmp/bs_runtime_user_backup.json ]; then
        tmp_rt="$REAL_RT.restore.$$"
        if cp /tmp/bs_runtime_user_backup.json "$tmp_rt" 2>/dev/null; then
            mv -f "$tmp_rt" "$REAL_RT"
        fi
        rm -f "$tmp_rt" 2>/dev/null || true
    fi

    # 运行态还原 —— 必须是**最后一步**：先把配置与 runtime 放回原样，守护才会按
    # 用户原本的方案启动。
    #
    # 判据是**用户配置的意图**（runtime.json 的 lidAwake），不是「跑前快照」。
    # 快照法有结构性盲区：测试期间 App 自己也按配置对齐，它可能把守护停掉再拉起；
    # 若它恰好停在两次测试之间，下一轮的快照就是「跑前没有」，于是这里什么都不做
    # —— 用户配置写着「合盖不睡」，却一个守护都没有，而且没有任何输出。
    # 实测（2026-12-05）：一次 make test 之后用户丢了 10 分钟合盖保护，因为 App 在
    # 测试期间拉起失败进了 10 分钟退避，而快照恰好是空的。
    #
    # lidAwake=false 时仍然**不**凭空拉起 —— 那等于替用户打开合盖不睡，比不还原更糟。
    # 层级也要一起判：进程级 caffeinate 挡不住合盖睡眠，照着降级状态「已还原」等于
    # 把「看起来开着、合上就睡」当成基准固化下来。
    want_lid="$(plutil -extract lidAwake raw "$REAL_RT" 2>/dev/null || echo false)"
    if [ "$want_lid" = "true" ]; then
        cur_pid="$(cat "$REAL_PID" 2>/dev/null || true)"
        cur_level="$(cut -d'|' -f1 "$SUP_DIR/nosleep.state" 2>/dev/null || true)"
        if [ -z "$cur_pid" ] || ! kill -0 "$cur_pid" 2>/dev/null || [ "$cur_level" != "system" ]; then
            echo
            echo "  ↻ 方案要求合盖不睡，正在按系统级拉回守护…"
            # **一律按系统级还原。** 不带 --system 起的是进程级 caffeinate，而进程级
            # 挡不住合盖睡眠：照着降级状态还原，等于把「看起来开着、合上就睡」固化下来，
            # 而且不报错 —— 比不还原更危险。
            # 助手不可用（未安装 / 授权失效）时，`nosleep on --system` 自己会退回进程级，
            # 下面按真实层级判一次，退化了就明确喊出来。
            #
            # 优先用**已安装**的 CLI：守护的 cmdline 会钉成启动它的那个路径，用 build/ 里的
            # 临时二进制拉起来，`make clean` 一删就留下一个指向已删除文件的进程，而且与
            # App 自己拉起的那个（它用安装路径）不一致。测试机没有装 CLI，才退回 ${B}。
            restore_cli="$B"
            command -v lidkeep >/dev/null 2>&1 && restore_cli="lidkeep"
            "$restore_cli" nosleep on --system >/dev/null 2>&1 || true
            new_pid=""
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                new_pid="$(cat "$REAL_PID" 2>/dev/null || true)"
                if [ -n "$new_pid" ] && kill -0 "$new_pid" 2>/dev/null; then break; fi
                sleep 0.5
            done
            new_level="$(cut -d'|' -f1 "$SUP_DIR/nosleep.state" 2>/dev/null || true)"
            if [ -n "$new_pid" ] && kill -0 "$new_pid" 2>/dev/null; then
                if [ "$new_level" = "system" ]; then
                    echo "  ✓ 合盖守护已恢复（pid=${new_pid}，系统级）"
                else
                    # 层级没到系统级必须喊出来：用户以为合盖不睡开着，实际挡不住合盖。
                    echo "  ⚠ 合盖守护已拉起，但只到 ${new_level:-未知} 级 —— 没到系统级" >&2
                    echo "    进程级挡不住合盖睡眠。排查：lidkeep doctor，或重装提权助手。" >&2
                    echo "    重试：先 lidkeep nosleep off，再 lidkeep nosleep on --system。" >&2
                fi
            else
                # 恢复失败必须喊出来，不能静默：用户此刻的合盖保护是关着的。
                echo "  ✗ 合盖守护未能自动恢复 —— 你的「合盖不睡」现在是关着的。" >&2
                echo "    手动恢复：lidkeep nosleep on" >&2
                echo "    或打开菜单栏 App（它会按方案自行拉起）。" >&2
            fi
        fi
    fi
}
trap cleanup EXIT
rm -f "$(dirname "$CFG")/_sim-battery" "$(dirname "$CFG")/_sim-thermal"

ok()   { echo "  ✅ $1"; pass=$((pass + 1)); }
bad()  { echo "  ❌ $1"; fail=$((fail + 1)); }
skip_() { echo "  ⏭  $1（$2）"; skip=$((skip + 1)); }

# ps 在某些托管环境里连 exec 都被拒（实测：`/bin/ps: Operation not permitted`，而 pgrep 正常）。
# 依赖它的断言若照跑，只会得到「进程数为 0」的假失败 —— 天天报红的守卫等于没有守卫。
# 因此先探测，探不到就如实跳过；CI 上 ps 可用，断言照常生效。
if ps -o pid= -p $$ >/dev/null 2>&1; then HAVE_PS=1; else HAVE_PS=0; fi

if [ ! -x "$B" ]; then
    echo "找不到可执行文件或不可执行: ${B}（先执行 make）" >&2
    exit 2
fi

echo "lidkeep 冒烟测试 —— $($B version 2>/dev/null | head -1)"
echo

# ---------- 1. 版本与诊断 ----------
echo "【1】版本与诊断"
[ -n "$($B version 2>/dev/null)" ] && ok "version 有输出" || bad "version 无输出"
$B doctor >/tmp/bs_doctor.out 2>&1
grep -q "关屏能力" /tmp/bs_doctor.out && ok "doctor 输出完整报告" || bad "doctor 输出异常"

# 依据 doctor 判断环境能力，后面的用例据此决定跑还是跳
no_display=0
grep -q "亮度接口不可用" /tmp/bs_doctor.out && no_display=1
has_service=0
grep -q "常驻服务运行中" /tmp/bs_doctor.out && has_service=1

# ---------- 2. 参数校验 ----------
echo
echo "【2】参数校验（非法输入必须被拒绝，而不是被静默接受）"
reject() {   # $1=描述  $2..=命令
    local d="$1"; shift
    "$@" >/dev/null 2>&1
    [ $? -ne 0 ] && ok "拒绝 $d" || bad "接受了非法输入：$d"
}
reject "越界亮度 5"            "$B" bright 5
reject "非数值亮度 abc"         "$B" bright abc
reject "越界电量 200"          "$B" config --battery 200
reject "越界键码 999"          "$B" config --key 999
reject "负数超时 -1"           "$B" config --timeout -1
reject "非法恢复策略 abc"       "$B" config --restore abc
reject "无修饰键热键"          "$B" config --mods "" --key 0

# 未知参数：以前整条被跳过、命令正常走完、退出码 0、配置一个字节没改。
# 最容易踩的是拼错选项名（--battary 少一个 e）—— 用户看到的是「我明明设了」。
reject "config 拼错的选项名"    "$B" config --battary 50
reject "config 属于 plan 的选项" "$B" config --keep-awake on
reject "plan 拼错的选项名"      "$B" plan --keepwake on
reject "daemon 拼错的选项名"    "$B" daemon --timeot 5
reject "nosleep on 拼错的选项名" "$B" nosleep on --syste

# 漏值：以前掉进「未知参数」分支（i+1 不存在 → 整条跳过），报错还会指错地方。
reject "config --battery 漏值"  "$B" config --battery
reject "config 值后面紧跟选项"  "$B" config --battery --hotkey
reject "plan --lid 漏值"        "$B" plan --lid

# ⚠️ 反向断言：这些**必须仍然可用**。加未知参数校验时最容易误伤的就是它们 ——
# `--battery` 在 config 后面跟数字、在 plan 后面什么都不跟（选「使用电池」那套方案）。
# 用一份全局的「取值选项」集合去判漏值，`plan --ac --battery` 就会被报成
# 「--battery 需要一个值」而拒绝 —— 而那是 help 里写着的合法用法。
# 这条断言就是为那个坑留的，改参数解析时别删。
#
# 只用**不写盘**的组合（不给 --keep-awake / --display-on / --lid）：这些断言要的是
# 「参数被接受」这一件事，而 plan 的写入会把 autoNosleep 等字段按当前电源来源重算，
# 污染后面用例读到的配置。写入行为由【3】的配置往返负责。
accept() {  # $1=描述  $2..=命令
    local d="$1"; shift
    "$@" >/dev/null 2>&1
    [ $? -eq 0 ] && ok "接受 $d" || bad "拒绝了合法用法：$d"
}
accept "config 无参数"              "$B" config
accept "plan 无参数"                "$B" plan
accept "plan --ac --battery"        "$B" plan --ac --battery
accept "plan --batt 短写"           "$B" plan --batt
accept "nosleep status"             "$B" nosleep status

# ---------- 3. 配置往返 ----------
echo
echo "【3】配置读写往返"
# 本段整段搬进隔离目录。它只验证 CLI 自己的配置读写与自愈，与 App 无关，但原来
# 无条件改用户那份 config.json（batteryFloor / batteryAction / planAC / planBattery…），
# 再在末尾写回去 —— 这套「改了再还原」在常驻 App 面前是失效的：App 每 15 秒把外部
# 改动吸收进内存，末尾的还原只改得动文件、改不动 App 的内存，App 下一次写盘就把中间态
# 固化。实测后果：用户的合盖命令（一条 301 字符的 launchctl 循环）被同类用例擦成
# `echo on`，且下一次跑脚本备份到的已是脏值 —— 污染跨次累积，用户毫无察觉。
# 搬进隔离目录后，用户那份从头到尾只被读了一次（下面 cp 那一下）。
_REAL_SUP_DIR="$SUP_DIR"
export LIDKEEP_DATA_DIR="$(mktemp -d)"
[ -n "$LIDKEEP_DATA_DIR" ] || { echo "无法创建临时目录，拒绝在用户配置上跑测试" >&2; exit 1; }
cp "$CFG" "$LIDKEEP_DATA_DIR/config.json" 2>/dev/null || true
CFG="$LIDKEEP_DATA_DIR/config.json"
SUP_DIR="$LIDKEEP_DATA_DIR"
$B config >/dev/null 2>&1
# 压缩掉空白再取字段：App 保存的是 pretty-printed JSON（"batteryFloor" : 20），
# CLI 保存的是紧凑格式，两种都要能解析
json_batt() { [ -f "$CFG" ] || return 0; tr -d ' \n\t' < "$CFG" 2>/dev/null | grep -o '"batteryFloor":[0-9]*' | grep -o '[0-9]*$'; }
orig=$(json_batt); orig=${orig:-20}
$B config --battery 35 >/dev/null 2>&1
now=$(json_batt)
[ "${now:-}" = "35" ] && ok "写入配置已落盘（电量下限 35）" || bad "配置未生效（读到 ${now:-空}）"
$B config --battery "$orig" >/dev/null 2>&1
back=$(json_batt)
[ "${back:-}" = "$orig" ] && ok "配置已复原（${orig}）" || bad "配置未能复原（读到 ${back:-空}）"

# 菜单栏 App 与 CLI 共写同一个 config.json：任一端漏了某个字段的 CodingKeys，
# 另一端写盘时就会把它静默抹掉。这个坑踩过两回（lidBlackout、自动更新字段），
# 所以每次新增配置字段都必须在这里加一条往返断言。
json_raw() { [ -f "$CFG" ] || return 0; tr -d ' \n\t' < "$CFG" 2>/dev/null | grep -o "\"$1\":[^,}]*" | head -1 | sed "s/\"$1\"://"; }
orig_act=$(json_raw batteryAction); orig_act=${orig_act:-0}
orig_hk=$(json_raw hotkeyEnabled);  orig_hk=${orig_hk:-true}
$B config --battery-action 1 --hotkey off >/dev/null 2>&1
[ "$(json_raw batteryAction)" = "1" ] && ok "电量触底动作已写入" || bad "电量触底动作未写入（读到 $(json_raw batteryAction)）"
[ "$(json_raw hotkeyEnabled)" = "false" ] && ok "全局热键开关已写入" || bad "全局热键开关未写入（读到 $(json_raw hotkeyEnabled)）"
# 换个字段再写一次盘：上面两个值必须还在
$B config --battery 45 >/dev/null 2>&1
[ "$(json_raw batteryAction)" = "1" ] && ok "CLI 再次写盘后 batteryAction 仍在" || bad "CLI 写盘抹掉了 batteryAction"
[ "$(json_raw hotkeyEnabled)" = "false" ] && ok "CLI 再次写盘后 hotkeyEnabled 仍在" || bad "CLI 写盘抹掉了 hotkeyEnabled"
$B config --battery "$orig" --battery-action "$orig_act" --hotkey "$orig_hk" >/dev/null 2>&1

# 电源方案是嵌套对象（planAC / planBattery），必须整体往返：
# 两套方案被抹掉任意一个，就等于退回单一的全局设置。
plan_field() { [ -f "$CFG" ] || return 0; tr -d ' \n\t' < "$CFG" 2>/dev/null | grep -o "\"$1\":{[^}]*}" | head -1 | sed "s/\"$1\"://"; }
lid_of()  { plan_field "$1" | grep -o '"lid":"[a-z]*"'        | sed 's/.*://;s/"//g'; }
# 注意用 grep -E：`\|` 交替**不在 POSIX BRE 里**，只有 GNU grep / BSD grep 这类完整实现
# 才支持。换一个精简实现（busybox / toybox，或 PATH 里排在前面的某个 shim）就会**静默**
# 匹配 0 行、rc=1 —— 于是 keepAwake 被当成 false，判据失真却不报任何错。本机实测踩到过。
# 原来这条注释把原因写成「BSD grep 不支持」，归因是错的：本机 /usr/bin/grep 是
# BSD grep 2.6.0，`\|` 工作正常；出问题的是 PATH 里排在它前面的替代实现。
# 结论不变（一律 `grep -E`），但别照着旧归因把 `-E` 去掉。
ka_of()   { plan_field "$1" | grep -oE '"keepAwake":(true|false)' | sed 's/.*://'; }
ac_lid=$(lid_of planAC)
ac_ka=$(ka_of planAC)
bat_lid=$(lid_of planBattery)
bat_ka=$(ka_of planBattery)
if [ -z "$ac_lid" ];  then ac_lid=sleep; fi
if [ -z "$ac_ka" ];   then ac_ka=false; fi
if [ -z "$bat_lid" ]; then bat_lid=sleep; fi
if [ -z "$bat_ka" ];  then bat_ka=false; fi
[ -n "$(plan_field planAC)" ] && ok "接通电源方案已落盘（$(plan_field planAC)）" || bad "planAC 缺失（CLI 或 App 未镜像该字段）"
[ -n "$(plan_field planBattery)" ] && ok "使用电池方案已落盘（$(plan_field planBattery)）" || bad "planBattery 缺失（CLI 或 App 未镜像该字段）"
$B plan --ac --lid nothing >/dev/null 2>&1
case "$(plan_field planAC)" in *'"lid":"nothing"'*) ok "接通电源方案可写入" ;; *) bad "接通电源方案未写入（读到 $(plan_field planAC)）" ;; esac
[ "$(lid_of planBattery)" = "$bat_lid" ] && ok "改接通电源方案不影响使用电池方案" || bad "使用电池方案被覆盖（读到 $(plan_field planBattery)）"
$B plan --battery --keep-awake off >/dev/null 2>&1
case "$(plan_field planBattery)" in *'"keepAwake":false'*) ok "使用电池方案可写入" ;; *) bad "使用电池方案未写入（读到 $(plan_field planBattery)）" ;; esac
# 换个字段再写一次盘：两套方案都必须还在
$B config --battery 45 >/dev/null 2>&1
case "$(plan_field planAC)" in *'"lid":"nothing"'*) ok "CLI 再次写盘后 planAC 仍在" ;; *) bad "CLI 写盘抹掉了 planAC" ;; esac
case "$(plan_field planBattery)" in *'"keepAwake":false'*) ok "CLI 再次写盘后 planBattery 仍在" ;; *) bad "CLI 写盘抹掉了 planBattery" ;; esac
# 配置自愈：盘上出现非法取值 / 类型错误时，读取一次就该把修好的值**落盘**。
# 只靠解码层兜底的话，内存里是好的、盘上一直是脏的：每次启动都重新兜一次，
# 用户从外部看到的是一个永远修不好的配置文件。
if command -v python3 >/dev/null 2>&1; then
    python3 - "$CFG" <<'PYEOF'
import json, sys
p = sys.argv[1]
c = json.load(open(p))
c.setdefault("planAC", {})["lid"] = "bogus"      # 非法枚举值
json.dump(c, open(p, "w"), indent=2)
PYEOF
    $B plan >/dev/null 2>&1
    [ "$(lid_of planAC)" = "sleep" ] && ok "非法 lid 取值已被落盘修复" || bad "非法 lid 取值未被修复（读到 $(lid_of planAC)）"

    # 单个方案字段类型错误不能带崩整份配置：早期实现里 decodeIfPresent 会直接抛出，
    # 整个 decode 失败 → loadConfig 退回全新 Config → 热键、语言、电量下限全部被重置
    python3 - "$CFG" <<'PYEOF'
import json, sys
p = sys.argv[1]
c = json.load(open(p))
c["planAC"] = "oops"
json.dump(c, open(p, "w"), indent=2)
PYEOF
    $B config --battery 46 >/dev/null 2>&1        # 写一次盘，触发 loadConfig + saveConfig
    [ "$(json_raw batteryAction)" = "$orig_act" ] \
      && ok "方案字段类型错误后其它设置仍在（未被重置）" || bad "方案字段类型错误抹掉了其它设置"
    $B config --battery "$orig" >/dev/null 2>&1
else
    skip_ "配置自愈" "未找到 python3"
fi

$B config --battery "$orig" >/dev/null 2>&1
$B plan --ac --lid "$ac_lid" --keep-awake "$ac_ka" >/dev/null 2>&1
$B plan --battery --lid "$bat_lid" --keep-awake "$bat_ka" >/dev/null 2>&1
# 写完要盯 4 秒再判：写盘与「读回」之间隔着一个读-改-写窗口（App 那条路中途还要
# spawn 守护进程），只查一次的断言会漏掉「一秒后才被翻回去」的情况 —— 实测就这样
# 漏掉过一次，用户看到的是「改完自己变回去」。
#
# 注意本段已在隔离目录里跑，所以这里盯的是「CLI 自己不会把刚写的方案翻回去」。
# 「App 会不会拿旧快照整份回写、把外部改动盖掉」由 regress.sh 的源码级断言覆盖
# （它要求 reloadConfigIfChanged 必须检出 lidTimeout 变化并重启守护）——
# 两边各管一层，不要因为这里看不见 App 就把那条源码断言删掉。
stuck=1
for _ in 1 2 3 4 5 6 7 8; do
    sleep 0.5
    if [ "$(lid_of planAC)" != "$ac_lid" ] || [ "$(lid_of planBattery)" != "$bat_lid" ]; then
        stuck=0; break
    fi
done
[ "$stuck" = "1" ] && ok "电源方案已复原且 4 秒内未被回写覆盖（AC=${ac_lid} / 电池=${bat_lid}）" \
                   || bad "电源方案被回写覆盖（AC=$(lid_of planAC) 电池=$(lid_of planBattery)，期望 AC=${ac_lid} 电池=${bat_lid}）"

# 本段到此结束：清掉隔离目录并把路径切回真实目录 —— 后面的用例要读真实的
# _sim-* 钩子与日志，其中【13】【14】【16】还要观察常驻 App 的反应。
rm -rf "$LIDKEEP_DATA_DIR"
unset LIDKEEP_DATA_DIR
CFG="$_REAL_SUP_DIR/config.json"
SUP_DIR="$_REAL_SUP_DIR"

# ---------- 4. 电量保护 ----------
echo
echo "【4】电量保护（模拟电池 10% 放电中）"
if [ "$has_service" -eq 1 ]; then
    skip_ "低电量拒绝关屏" "常驻服务由另一进程持有，环境变量无法注入"
elif [ "$no_display" -eq 1 ]; then
    skip_ "低电量拒绝关屏" "无可用亮度接口"
else
    LK_SIMULATE_BATTERY="10,batt,discharging" "$B" off >/dev/null 2>&1
    [ $? -ne 0 ] && ok "低电量时拒绝关屏并报错" || bad "低电量未拒绝关屏"
fi
# 防睡眠同样要拦：低于下限还去开防睡眠，就是把「包里放电到关机」这条路铺平。
# 必须先清掉已有守护——`nosleep on` 见守护在跑会直接 exit 0，那样测到的是「已在运行」
# 而不是「被下限拦住」，断言会随上一个用例的残留状态飘（实测飘过一次）。
#
# 而 App 常驻时**清不掉**：它的巡检发现「方案要求合盖不睡、守护却没跑」就会在
# 15 秒内把它拉回来，本用例这 1.5 秒的窗口里随时可能撞上，于是 `nosleep on`
# 见到那个刚被拉起的守护、直接 exit 0，断言红成「低电量未拒绝防睡眠」——
# 而电量守卫本身是好的（手工复现：rc=1「电量 10% 低于下限 80%」）。
# 一个会随宿主状态随机飘红的用例比没有用例更糟，所以这里与【5】【8】同样门控。
if [ "$has_service" -eq 1 ]; then
    skip_ "低电量拒绝防睡眠" "常驻 App 会巡检拉回合盖守护，nosleep on 见守护在跑会直接 exit 0"
else
    "$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
    # 等守护真的退出。原先是 sleep 1：快机器白等，慢机器上又不够。
    wait_secs 5 nosleep_gone
    LK_SIMULATE_BATTERY="10,batt,discharging" "$B" nosleep on >/dev/null 2>&1
    [ $? -ne 0 ] && ok "低电量时拒绝开启防睡眠" || bad "低电量未拒绝防睡眠"
fi

# ---------- 5. 关屏与恢复 ----------
echo
echo "【5】关屏与恢复（会短暂黑屏）"
if [ "$no_display" -eq 1 ]; then
    skip_ "关屏 / 恢复" "无可用亮度接口"
elif [ "$has_service" -eq 1 ]; then
    skip_ "关屏 / 恢复" "菜单栏 App 常驻中，避免打断当前会话"
elif [ "${SMOKE_FULL:-0}" != "1" ]; then
    skip_ "关屏 / 恢复" "默认跳过，设 SMOKE_FULL=1 启用"
else
    before=$("$B" bright 2>/dev/null | awk '{print $NF}')
    "$B" off >/dev/null 2>&1
    sleep 1.2
    mid=$("$B" bright 2>/dev/null | awk '{print $NF}')
    [ "$mid" = "0.0" ] && ok "关屏后亮度为 0" || bad "关屏后亮度=$mid"
    "$B" on >/dev/null 2>&1
    sleep 1.2
    after=$("$B" bright 2>/dev/null | awk '{print $NF}')
    same=$(awk -v a="$before" -v b="$after" 'BEGIN{d=a-b; if(d<0)d=-d; print (d<0.02)?"1":"0"}')
    [ "$same" = "1" ] && ok "恢复后亮度回到原值（${before} → ${after}）" \
                       || bad "恢复后亮度偏差过大（${before} → ${after}）"
fi

# ---------- 6. 断言归属：本程序自己的断言必须被认成自己的 ----------
echo
echo "【6】断言归属（受限环境也不许依赖 ps）"
# 这里原本是「✅ 无孤儿 caffeinate」，一条**永远不可能命中**的假绿灯：判据是
# 「caffeinate 的父进程还在不在」，而父进程一消失它立刻被 launchd 收养，ppid 恒指向
# 存活的 1；叠加 ps 被策略拒绝（读不到就静默当成「没有孤儿」），这条检查从来没查过东西。
# 换成一条真正会失败的判据：**「息屏后保持唤醒」打开后，doctor 必须能认出断言是本程序的**。
# 它同时守住两件事：开关不是空转（真的持有断言）、归属判定不能依赖外部命令
# （曾经走 `ps -o ppid=`，被拒后把自家断言全报成「其他持有者」，还会附一句
# 「配置要求防睡眠，但当前没有任何断言在生效中」的自相矛盾提示）。
# 判据来自 `lidkeep doctor`（进程内 sysctl/proc 实现），因此在本机也一样有效。
#
# ⚠️ 判据必须是**差分**，不能是「关掉之后一条都不剩」。
# 本机装了 LidKeep 的人几乎总让合盖守护常驻（那正是它的用途），而守护会自己拉一个
# caffeinate 阻止空闲睡眠 —— doctor 按亲缘关系判定，把它同样算作「本程序持有」
# （实测：`caffeinate asserting on behalf of Process ID <守护 pid>`）。
# 于是「关掉 keep-awake 后自有断言必须清零」在真实用户的机器上**必然报红**，而那是
# **正确**行为。之前那版就栽在这里：本机 planAC.lid=nothing → 守护常驻 → 每次必红，
# 而它守着的前提（测试期间没有别的自有断言）压根不成立。
#
# 改成差分后，守护那一条自始至终都在，落不进差集，天然被排除 —— 既不必去猜哪个 pid
# 属于谁，也不必依赖那个不成立的前提。顺带修好了旧版的一处**空转**：旧版只看「有没有
# 自有断言」，而守护的那条一直都在，于是开关即使真的空转也照样判绿。
if [ "$has_service" -eq 0 ]; then
    skip_ "断言归属" "该断言由菜单栏 App 持有，需 App 常驻"
else
    # 只取 pid、不取整行，后面要做集合差。
    self_assert_pids() {
        "$B" doctor 2>/dev/null | grep "本程序持有" \
            | sed -E 's/.*pid=([0-9]+).*/\1/' | sort -u
    }

    # 文件钩子固定「接电源且健康」，否则电量低于下限时断言会被正确地拒绝
    printf '80,ac,charging' > "$SUP_DIR/_sim-battery"

    # 取基线前先归零，并等 App 把「关」应用下去（应用方案是异步的）：连续两次采样一致
    # 即认为稳定。不先归零就取基线的话，残留的那条会进基线，随后的差分恒为空 → 假红。
    "$B" plan --ac --keep-awake off >/dev/null 2>&1
    prev="?"
    for _ in $(seq 1 8); do
        cur=$(self_assert_pids)
        [ "$cur" = "$prev" ] && break
        prev="$cur"
        sleep 2
    done
    printf '%s\n' "$prev" > /tmp/bs_assert_base.txt

    "$B" plan --ac --keep-awake on >/dev/null 2>&1
    newp=""; on_out=""
    for _ in $(seq 1 8); do
        on_out=$("$B" doctor 2>/dev/null | grep "本程序持有")
        printf '%s\n' "$on_out" | sed -E 's/.*pid=([0-9]+).*/\1/' | sort -u \
            > /tmp/bs_assert_on.txt
        # 只认真正的 pid 行。on.txt 在「doctor 一条自有断言都没报」时会是一个**空行**，
        # 而空行不匹配基线里的 pid，会被 `grep -v` 原样放出来 → newp 变成「非空」→
        # 断言 1 假绿（归属判定整体失效时它照样判绿，正是本用例要抓的那件事）。
        newp=$(grep -vxF -f /tmp/bs_assert_base.txt /tmp/bs_assert_on.txt \
            | grep -E '^[0-9]+$' | tr -d ' ' || true)
        [ -n "$newp" ] && break
        sleep 2
    done

    if [ -z "$newp" ]; then
        bad "开启后 doctor 认不出新增的自有断言（开关空转，或归属判定依赖了被拒的外部命令）"
    else
        # DisplaySleep 只在**新增**的那几条上查：守护自带的断言与本用例无关，把它算进来
        # 会让判据在「守护在跑 / 不在跑」两种环境下给出不同结论。
        disp=""
        for p in $newp; do
            printf '%s\n' "$on_out" | grep "pid=${p} " | grep -q "DisplaySleep" && disp=1
        done
        if [ -n "$disp" ]; then
            bad "自有断言里出现了 Display 类型：屏幕永远不会自动熄灭，与「息屏后保持唤醒」自相矛盾"
        else
            ok "开启后能认出新增的断言，且不含 Display 类型（系统不睡、屏幕仍可自动熄灭）"
        fi
    fi

    "$B" plan --ac --keep-awake off >/dev/null 2>&1
    printf '%s\n' "$newp" > /tmp/bs_assert_new.txt
    left=""
    for _ in $(seq 1 8); do
        self_assert_pids > /tmp/bs_assert_off.txt
        left=$(grep -xF -f /tmp/bs_assert_new.txt /tmp/bs_assert_off.txt | tr -d ' ' || true)
        [ -z "$left" ] && break
        sleep 2
    done
    if [ -z "$newp" ]; then
        skip_ "关闭后断言随之解除" "上一步没认出新增断言，无从判断是否解除"
    elif [ -z "$left" ]; then
        ok "关闭后新增的断言随之解除（pid 文件与断言一起消失）"
    else
        bad "关闭后断言仍在本程序名下 pid=${left}（pid 文件删了、断言没解除）"
    fi
    rm -f "$SUP_DIR/_sim-battery"
fi

# ---------- 7. 防睡眠启停 ----------
echo
echo "【7】防睡眠启停与超时自停"
"$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
# 记下**这次**启动的守护 pid，后面只盯它。两件事必须一起解决，缺一个都会偶发假红：
#   1) 不能问「此刻还有没有守护」——菜单栏 App 常驻时方案要求合盖不睡，巡检会在
#      15 秒内把守护重新拉起，那是**正确**行为，单点采样有约 1/6 的概率把它判成失败。
#      （本轮实测踩到，此前一直是偶发。）
#   2) 不能用固定 sleep 后单点采样——守护启动时要先收掉遗留实例（最多 3 秒），
#      系统负载高时这段会变长，2 秒的 --timeout 就可能落在采样点之后。
# 改成「盯本次 pid，轮询到它消失为止」，两个问题一起消失；通常 2.5 秒内就返回。
# `pid=` 在 6 张语言表里都原样保留（实测 en 也是 "Anti-sleep enabled pid="），
# 所以这里不依赖 LIDKEEP_LANG。
on_pid=$("$B" nosleep on --timeout 2 2>&1 | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
sleep 0.6
if [ -n "$on_pid" ] && "$B" nosleep status 2>/dev/null | grep -q "已开启"; then
    ok "防睡眠已开启"
else
    bad "防睡眠未能开启"
fi
stopped=0
if [ -n "$on_pid" ]; then
    for _ in $(seq 1 20); do
        kill -0 "$on_pid" 2>/dev/null || { stopped=1; break; }
        sleep 0.5
    done
fi
if [ "$stopped" -eq 1 ]; then
    ok "超时后自动停止（本次启动的守护已退出）"
else
    bad "超时后未自动停止" \
        "pid=${on_pid:-未取到} 仍在运行：超时未生效，或 nosleep on 没拿到本次的 pid"
fi

# ---------- 8. 合盖熄屏与恢复（模拟合盖，不依赖物理开合盖子） ----------
echo
echo "【8】合盖熄屏与恢复（LK_SIMULATE_LID_CLOSED 模拟）"
log_file="$HOME/Library/Application Support/LidKeep/LidKeep.log"
log_tail() {  # 打印自调用前累积行数之后的新日志
    local n0="$1"
    tail -n "+$((n0 + 1))" "$log_file" 2>/dev/null
}
# doctor 只能判断 DisplayServices 是否加载；CI 虚拟机加载了却读不到真实亮度。
# 这里直接探测：`bright` 必须返回可解析的数值才认为亮度接口真正可用。
bright_ok=0
probe=$("$B" bright 2>/dev/null | awk '{print $NF}')
case "$probe" in ''|*[!0-9.]*) bright_ok=0 ;; *) bright_ok=1 ;; esac
if [ "$bright_ok" -eq 0 ]; then
    skip_ "合盖熄屏" "无可用亮度接口（CI 虚拟显示）"
elif [ "$has_service" -eq 1 ]; then
    skip_ "合盖熄屏" "菜单栏 App 常驻中，避免熄灭用户屏幕"
else
    "$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
    n0=$(wc -l < "$log_file" 2>/dev/null || echo 0)
    # --timeout 8 兜底：即使断言失败守护也会自停，不留黑屏
    LK_SIMULATE_LID_CLOSED=1 "$B" nosleep on --timeout 8 >/dev/null 2>&1
    sleep 3
    if log_tail "$n0" | grep -q "内屏已熄灭"; then
        ok "合盖后内屏自动熄灭"
    else
        bad "合盖后未见熄屏记录（日志: $(log_tail "$n0" | grep '^lid' | tail -1)）"
    fi
    mid=$("$B" bright 2>/dev/null | awk '{print $NF}')
    [ "$mid" = "0.0" ] && ok "合盖期间内屏亮度为 0" || bad "合盖期间亮度=${mid}"
    # 守护退出（此处为超时自停）必须**把亮度交接出去**，不留黑屏残局。
    #
    # 判据是「待恢复亮度」而不是「恢复内屏亮度」—— 这一条是本用例曾经的自相矛盾：
    # 它用 LK_SIMULATE_LID_CLOSED=1 让守护**始终认为盖子合着**（该钩子无条件覆盖真实
    # SMC，见 SMC.swift），而合盖下 stop() 是**故意不直接恢复**亮度的（恢复等于点亮
    # 一块合着的内屏，那正是本机制要防的事），只把目标亮度落盘交给下一个进程。
    # 旧判据 grep 的「恢复内屏亮度」只有「退出时已开盖」才会打印，在本用例的条件下
    # **永远不可达** —— 这条断言只要真跑到就必红，只因本机 App 常驻被 skip 才一直没暴露。
    #
    # 「交接真的被消费了吗」由紧随其后的 bright 读值验证：那条命令启动时会先跑
    # consumePendingBrightness()，此处环境已无模拟变量，于是读真实 SMC 得到「开盖」，
    # 把交接的亮度还回去 —— 打印出来的就是恢复后的值。
    sleep 7
    if log_tail "$n0" | grep -q "待恢复亮度"; then
        ok "守护停止时把亮度交接给后续进程（合盖下不直接点亮）"
    else
        bad "守护停止时未见亮度交接记录"
    fi
    after=$("$B" bright 2>/dev/null | awk '{print $NF}')
    # 注意：$after 后必须用 ${after} 界定——后跟全角括号会被 bash 3.2 当成变量名的一部分
    [ "$(awk -v a="$after" 'BEGIN{print (a>0.05)?"1":"0"}')" = "1" ] \
        && ok "停止后内屏亮度已恢复（${after}）" || bad "停止后内屏仍黑着（${after}）"
fi

# ---------- 8b. 合盖命令成对执行 + 测试钩子不外泄 ----------
echo
echo "【8b】合盖命令成对执行 + 测试钩子不外泄给用户命令"
if [ "$has_service" -eq 1 ]; then
    # 与【8】同样的取舍：App 常驻时它会按方案巡检并维护**它自己的**合盖守护，
    # 我们再起一个会互相抢占（takeOverStaleDaemons 会先杀掉旧的），
    # 既打断用户会话，测的也不是干净环境。
    skip_ "合盖命令" "菜单栏 App 常驻中，避免与它的巡检争抢守护"
elif [ ! -f "$CFG" ]; then
    skip_ "合盖命令" "无配置文件（先跑一次 lidkeep 生成）"
else
    MARK="$SUP_DIR/_smoke-lidcmd"
    rm -f "$MARK"
    "$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
    # 关掉熄屏：本用例只验「命令有没有成对执行」与「子进程环境干不干净」，
    # 不需要碰屏幕亮度 —— 于是它不像【8】那样依赖「有可用亮度接口」，
    # 在 CI 的虚拟显示上也能真正跑起来（【8】在那里是 skip 的）。
    #
    # 两条命令都把「自己看到的 LK_SIMULATE_LID_CLOSED」追加进同一个文件。
    # 这个变量是本用例的驱动钩子（内联给守护），若它泄漏进用户命令，值是 1；
    # 清理正确时是 unset。一个文件同时验证「成对」「先后」与「不外泄」三件事。
    python3 - "$CFG" "$MARK" <<'PYEOF'
import json, sys
p, mark = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d["lidBlackout"] = False          # 不熄屏，避免留下黑屏残局
d["lidTimeout"]  = 0              # 不要让它到点自放，off 由 --timeout 驱动
d["lidOnCommand"]  = 'echo "on:${LK_SIMULATE_LID_CLOSED:-unset}" >> "%s"' % mark
d["lidOffCommand"] = 'echo "off:${LK_SIMULATE_LID_CLOSED:-unset}" >> "%s"' % mark
json.dump(d, open(p, "w"), indent=2, sort_keys=True)
PYEOF
    n0=$(wc -l < "$log_file" 2>/dev/null || echo 0)
    # 前台跑：`nosleep on` 的语义是「spawn 守护 → 确认它活着 → 立即返回」，
    # 它**不等**守护跑完（--timeout 是守护自己的寿命）。少了下面那个等待，
    # 读到的只是「on 已执行、off 还没到」的半截标记，断言会误判成
    # 「off 命令没执行」—— 实测踩到，而真相只是读早了。
    LK_SIMULATE_LID_CLOSED=1 "$B" nosleep on --timeout 6 >/dev/null 2>&1
    # 等守护真的退出。判据用 nosleep.pid：stop() 是在**执行完 off 命令之后**
    # 才删它的，所以它一消失就说明 off 已经跑过了。
    for _ in $(seq 1 40); do
        [ -f "$SUP_DIR/nosleep.pid" ] || break
        sleep 0.5
    done
    got=$(tr '\n' ' ' < "$MARK" 2>/dev/null)
    rm -f "$MARK"
    # 还原成测试前那份：后面还有【9】起的若干用例，不该带着本用例的命令配置跑。
    [ -f /tmp/bs_cfg_user_backup.json ] && cp /tmp/bs_cfg_user_backup.json "$CFG" 2>/dev/null || true
    case "$got" in
        *"on:unset"*) ok "合盖时执行了 on 命令，且它看不到测试钩子" ;;
        *"on:1"*)     bad "测试钩子泄漏进了合盖命令" "on 命令读到 LK_SIMULATE_LID_CLOSED=1（子进程环境未清理）" ;;
        "")           bad "合盖时未执行 on 命令" "标记文件为空；日志尾部：$(log_tail "$n0" | grep '^lid' | tail -2)" ;;
        *)            bad "on 命令的输出不符预期" "标记内容：${got}" ;;
    esac
    case "$got" in
        *"off:unset"*) ok "守护退出时执行了配对的 off 命令（同样看不到钩子）" ;;
        *"off:1"*)     bad "测试钩子泄漏进了退出命令" "off 命令读到 LK_SIMULATE_LID_CLOSED=1" ;;
        "")            : ;;   # 空的情况上面已报过，不重复计一次失败
        *)             bad "退出时未执行配对的 off 命令" "标记内容：${got}（合盖命令缺一半，「合盖暂停」就永远不恢复）" ;;
    esac
    case "$got" in
        "on:unset off:unset "*) ok "on 在 off 之前（顺序正确）" ;;
        "")                     : ;;
        *)                      bad "on/off 顺序不对" "标记内容：${got}" ;;
    esac
fi

# ---------- 9. 提权助手资产一致性 ----------
echo
echo "【9】提权助手资产一致性（内嵌资产必须与仓库副本逐字相同）"
tmp_assets=$(mktemp -d)
"$B" nosleep write-assets "$tmp_assets" >/dev/null 2>&1
if diff -q "$tmp_assets/com.lidkeep.pmset" packaging/helper/com.lidkeep.pmset >/dev/null 2>&1; then
    ok "helper 脚本与仓库副本一致"
else
    bad "helper 脚本与仓库副本不一致（执行 make 后重新 write-assets 同步）"
fi
if diff -q "$tmp_assets/com.lidkeep.nosleep.reset.plist" \
            packaging/helper/com.lidkeep.nosleep.reset.plist >/dev/null 2>&1; then
    ok "开机复位 LaunchDaemon 与仓库副本一致"
else
    bad "LaunchDaemon 与仓库副本不一致"
fi
# 提权脚本必须能被 shell 解析：它会被 root 执行，语法错误意味着安装即损坏
if sh -n packaging/helper/com.lidkeep.pmset 2>/dev/null; then
    ok "helper 脚本语法正确"
else
    bad "helper 脚本存在语法错误"
fi
rm -rf "$tmp_assets"

# ---------- 10. 本地化 ----------
echo
echo "【10】本地化（界面语言跟随系统，可用 LIDKEEP_LANG 覆盖）"
# 汉字检测必须用 Perl 的 \p{Han}：grep 的字符区间 [一-鿿] 在 CI 的 C locale 下
# 会把 emoji 和 ⌃⌥⌘ 之类的符号也算成中文（实测误判 ✅ / ⚠️ / —）。
has_han() { perl -CSD -ne 'BEGIN { $f = 0 } $f++ if /\p{Han}/; END { exit($f ? 0 : 1) }'; }
lines_han() { perl -CSD -ne 'print "$.: $_" if /\p{Han}/'; }

en_out=$(LIDKEEP_LANG=en "$B" doctor 2>/dev/null)
if printf '%s\n' "$en_out" | has_han; then
    bad "英文模式下仍有中文残留"
    printf '%s\n' "$en_out" | lines_han | head -5 | sed 's/^/      残留: /'
else
    ok "英文模式输出无中文残留"
fi
zh_out=$(LIDKEEP_LANG=zh "$B" doctor 2>/dev/null)
if printf '%s\n' "$zh_out" | has_han; then
    ok "中文模式输出为中文"
else
    bad "中文模式未输出中文"
fi
if LIDKEEP_LANG=en "$B" --help 2>/dev/null | grep -q 'CLI usage'; then
    ok "帮助文本已本地化"
else
    bad "帮助文本未本地化"
fi
# 跟随系统语言：用 -AppleLanguages 参数域模拟系统语言。必须清掉 LIDKEEP_LANG
# 才会走到系统判定这一步（smoke.sh 顶部把它锁成了中文）。
# 回归点：系统语言既非中文也非英文（如日语）时应回落英文界面——曾经因为退回
# Locale.current（本机区域 zh）而误判成中文。
sys_ja=$(env -u LIDKEEP_LANG "$B" -AppleLanguages '(ja)' 2>/dev/null)
if printf '%s\n' "$sys_ja" | has_han; then
    bad "非中英系统语言未回落英文界面（误判为中文）"
    printf '%s\n' "$sys_ja" | lines_han | head -3 | sed 's/^/      残留: /'
else
    ok "非中英系统语言（ja）回落英文界面"
fi
sys_en=$(env -u LIDKEEP_LANG "$B" -AppleLanguages '(en)' 2>/dev/null)
if printf '%s\n' "$sys_en" | has_han; then
    bad "模拟英文系统时仍有中文"
else
    ok "跟随系统语言（en）生效"
fi
sys_zh=$(env -u LIDKEEP_LANG "$B" -AppleLanguages '(zh-Hans)' 2>/dev/null)
if printf '%s\n' "$sys_zh" | has_han; then
    ok "跟随系统语言（zh-Hans）生效"
else
    bad "模拟中文系统时未输出中文"
fi

# ---------- 11. 合盖守护的电量下限自停（端到端，较慢） ----------
echo
echo "【11】合盖守护电量下限自停（需 SMOKE_FULL=1，约 50 秒）"
# 合盖守护是独立进程，App 重启带不走它，它的电量下限只有它自己盯着（见 CLI nosleep 主循环）。
# 这条路径一旦失守，用户把合盖运行的机器塞进包里就会一路放电到关机——最贵的那种故障。
# 用**文件**钩子而非环境变量：守护由 App 拉起，拿不到 App 的环境变量。
daemon_alive() { [ -f "$SUP_DIR/nosleep.pid" ] && kill -0 "$(cat "$SUP_DIR/nosleep.pid" 2>/dev/null)" 2>/dev/null; }
if [ "${SMOKE_FULL:-0}" != "1" ]; then
    skip_ "守护掉电自停" "默认跳过，设 SMOKE_FULL=1 启用"
elif [ "$has_service" -eq 1 ]; then
    skip_ "守护掉电自停" "菜单栏 App 常驻中，巡检会和测试抢同一个守护"
else
    cp "$CFG" /tmp/bs_cfg_backup.json 2>/dev/null || true
    printf '80,batt,discharging' > "$SUP_DIR/_sim-battery"
    "$B" config --battery 20 >/dev/null 2>&1
    "$B" nosleep on --system >/dev/null 2>&1
    wait_secs 6 daemon_alive
    if daemon_alive; then
        ok "模拟 80% 时守护正常启动"
        printf '10,batt,discharging' > "$SUP_DIR/_sim-battery"
        stopped=0
        for _ in $(seq 1 25); do
            sleep 2
            if ! daemon_alive; then stopped=1; break; fi
        done
        [ "$stopped" = "1" ] && ok "电量掉到下限后守护自行停止" \
                             || bad "电量低于下限已 50 秒，守护仍在运行（包内放电风险）"
    else
        skip_ "守护掉电自停" "守护未能启动（本机可能未安装提权助手）"
    fi
    rm -f "$SUP_DIR/_sim-battery"
    # 配置必须还原：这份 config.json 是用户真实在用的
    [ -f /tmp/bs_cfg_backup.json ] && cp /tmp/bs_cfg_backup.json "$CFG" 2>/dev/null || true
fi

# ---------- 12. 守护唯一性（pid 文件只有一个，进程却可以有很多） ----------
echo
echo "【12】防睡眠守护唯一性"
# 曾经的实现允许并存：后启动的守护覆盖 nosleep.pid，先启动的从此无人认领，
# `nosleep off` 再也找不到它 —— 它一直持有 caffeinate，机器再也睡不着，
# 而界面上显示的是「防睡眠已关闭」。本机实测残留过 5 个，必须由机器守住。
daemon_pids() {
    pgrep -f "nosleep-daemon" 2>/dev/null | while read -r p; do
        # 有 ps 就再核一次可执行文件归属；没有就只能靠 pgrep 的角色匹配（CI 上走前者）
        [ "$HAVE_PS" = "1" ] || { echo "$p"; continue; }
        ps -o command= -p "$p" 2>/dev/null | grep -q "lidkeep" && echo "$p"
    done
}

# 至少有一个守护进程在（**不依赖 pid 文件** —— 【12】会故意把它删掉）。
# 用于替换「起一个守护然后 sleep N」里的固定等待。
daemons_present() { [ -n "$(daemon_pids)" ]; }
"$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
"$B" nosleep on --system >/dev/null 2>&1; wait_secs 6 daemons_present
# 精确复现历史故障的前置条件：守护活着，但 pid 文件丢了
# （后启动的守护覆盖它、或手滑删掉，都会造成这个状态）
rm -f "$SUP_DIR/nosleep.pid"
"$B" nosleep on --system >/dev/null 2>&1; wait_secs 6 daemons_present
n=$(daemon_pids | wc -l | tr -d ' ')
[ "$n" = "1" ] && ok "pid 文件丢失后再启动，仍只保留 1 个守护" \
               || bad "pid 文件丢失后出现了 $n 个守护（pid 文件之外的会永久泄漏防睡眠）"
# 再做一个孤儿（pid 文件又删掉），验证 off 能把它一起收走
rm -f "$SUP_DIR/nosleep.pid"
"$B" nosleep on --system >/dev/null 2>&1; wait_secs 6 daemons_present
"$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1; wait_secs 5 nosleep_gone
n=$(daemon_pids | wc -l | tr -d ' ')
[ "$n" = "0" ] && ok "nosleep off 把 pid 文件之外的守护也收干净" \
               || bad "off 之后仍残留 $n 个守护（系统会一直不睡）"

# ---------- 13. 电量守卫必须认得「保持屏幕常亮」的断言（端到端，较慢） ----------
echo
echo "【13】保持屏幕常亮的电量下限释放（需 SMOKE_FULL=1 且 App 常驻，约 60 秒）"
# 与【14】互补：【14】测「息屏后保持唤醒」（caffeinate -is），这条测「保持屏幕常亮」（caffeinate -d）。
# displayCaff 曾是守卫准入条件里唯一漏掉的一条 —— 它独立于黑屏长期持有，且是唯一
# 「屏幕整夜亮着」的形态；漏掉的后果是插着电池一路放电到自动关机，而保护全程不介入。
# 本程序同时可能持有三条参数各异的 caffeinate 断言（-d / -is / -dis），
# 据此把它们区分开，不靠猜测。
#
# ⚠️ 前提：常驻的 App 必须是**本次构建装上去的那份**。本用例验证的是新加的电量拦截，
# 若 /Applications 里仍是旧版，App 根本不会释放 displayCaff，这里会报失败 ——
# 那是**假失败**，不是代码回归。跑前先 `make install`，再让 App 重启（launchd 会自动拉起）。
# 【14】没有这个前提：它测的 keepCaff 拦截在更早的版本里就已存在。
display_caff_cmd() {
    # 走 caff-args（sysctl KERN_PROCARGS2，进程内读），不用 ps。
    # 本机 ps 是 setuid 程序，受限环境拒绝执行 → 这两组用例长期以
    # 「本环境 ps 不可用」被跳过，而它们守的是「电量放到自动关机而保护不介入」。
    # 守护唯一性、遗留清理那些守卫当初改用 sysctl 就是同一个理由（见 Ownership.swift）。
    # 需要 `make dev-tools` 先编出 build/dev-tools/caff-args。
    [ -x build/dev-tools/caff-args ] || return 0
    build/dev-tools/caff-args -d
}
if [ "${SMOKE_FULL:-0}" != "1" ]; then
    skip_ "常亮的电量释放" "默认跳过，设 SMOKE_FULL=1 启用"
elif [ "$has_service" -eq 0 ]; then
    skip_ "常亮的电量释放" "该断言由菜单栏 App 持有，需 App 常驻"
elif [ ! -x build/dev-tools/caff-args ]; then
    skip_ "常亮的电量释放" "缺 build/dev-tools/caff-args，先跑 make dev-tools"
else
    # 【13】【14】跑之前把热守卫**钉住**。这两组验的是电量守卫，可 thermalBlocksStart()
    # 也在同一批断言的准入条件里，且它的仿真钩子只在文件**不存在**时才回落到真实
    # ProcessInfo.thermalState —— 一台刚跑完密集测试的机器真实温度已经是 serious，
    # 于是热保护在同一个观察窗口里把断言全撤了，【14】报「断言仍在持有」而日志明写
    # 「设备过热 —— 过热保护触发」。判据本身没错，是环境在插手。
    #
    # 【16】自己会写这个文件，所以这里必须排在它前面、且由它自己收尾。
    printf 'nominal' > "$SUP_DIR/_sim-thermal"
    printf '80,ac,charging' > "$SUP_DIR/_sim-battery"
    "$B" config --battery 20 >/dev/null 2>&1
    "$B" config --battery-action 0 >/dev/null 2>&1      # 触底：只恢复屏幕（也必须放开常亮）
    # 两套方案都开：切到电池方案后断言仍该在，于是「断言消失」只可能来自电量守卫，
    # 不会与电源方案切换混为一谈（那是另一条路径，【14】已覆盖）。
    "$B" plan --display-on on >/dev/null 2>&1
    sleep 5
    if [ -z "$(display_caff_cmd)" ]; then
        skip_ "常亮的电量释放" "断言未装上（无可用亮度接口，或已被电量下限拦下）"
    else
        printf '10,batt,discharging' > "$SUP_DIR/_sim-battery"
        released=0
        for _ in $(seq 1 30); do
            sleep 2
            if [ -z "$(display_caff_cmd)" ]; then released=1; break; fi
        done
        if [ "$released" = "1" ]; then
            ok "电量触底后常亮断言被撤销（不会亮着屏幕放电到关机）"
        else
            bad "电量低于下限已 60 秒，常亮断言仍在持有（若常驻的是旧版 App，请先 make install 再跑）"
        fi
    fi
    # _sim-thermal **不清**：它要留给【14】（同样是电量守卫的用例），由【16】收尾。
    rm -f "$SUP_DIR/_sim-battery"
    "$B" plan --display-on off >/dev/null 2>&1
fi

# ---------- 14. 电量守卫必须认得「息屏后保持唤醒」的断言（端到端，较慢） ----------
echo
echo "【14】息屏保持唤醒的电量下限释放（需 SMOKE_FULL=1 且 App 常驻，约 40 秒）"
# 与【11】互补：【11】测的是「守护自己盯着」，这条测的是「App 的守卫记得还有它」。
# keepCaff 是**长期**持有的断言（不像黑屏那条只活几秒），守卫若漏掉它，
# 掀盖息屏后机器会一路放电到关机，而菜单栏上看起来一切正常。
#
# 这里为什么需要区分 caffeinate 的参数：doctor 只报断言持有者（caffeinate）的 pid，
# 不报它是谁拉起来的，而合盖守护**也**持有 caffeinate —— 不区分就会在 App 已经释放
# 之后仍看到守护那条，把正常状态判成失败。假警报比没有警报更糟。
keep_caff_pids() {
    # 同 display_caff_cmd：走 sysctl 而不是 ps，理由见那里的注释。
    # 这里要 -is（息屏后保持唤醒），与 -d / -dis 分开 —— 三条断言形如
    # `caffeinate -d -w <pid>` / `-is` / `-dis`，不精确匹配就会互相干扰。
    [ -x build/dev-tools/caff-args ] || return 0
    build/dev-tools/caff-args -is
}
if [ "${SMOKE_FULL:-0}" != "1" ]; then
    skip_ "息屏保持唤醒的电量释放" "默认跳过，设 SMOKE_FULL=1 启用"
elif [ "$has_service" -eq 0 ]; then
    skip_ "息屏保持唤醒的电量释放" "该断言由菜单栏 App 持有，需 App 常驻"
elif [ ! -x build/dev-tools/caff-args ]; then
    skip_ "息屏保持唤醒的电量释放" "缺 build/dev-tools/caff-args，先跑 make dev-tools"
else
    # 同【13】：把热守卫钉住。本组即使在【13】被跳过的情况下也会独立跑，
    # 所以不能依赖【13】留下的状态。
    printf 'nominal' > "$SUP_DIR/_sim-thermal"
    printf '80,ac,charging' > "$SUP_DIR/_sim-battery"
    "$B" config --battery 20 >/dev/null 2>&1
    "$B" config --battery-action 1 >/dev/null 2>&1      # 触底：恢复并撤销防睡眠
    # 两套方案都开，**不要**写 --ac。App 按**当前电源来源**对应的那套方案办事：
    # 只开 AC 的话，上一段用例若把机器留在电池状态（_sim-battery 写 batt 即触发），
    # 这里改 AC 方案对 App 没有任何作用，断言永远装不上 —— 而skip_ 会报
    # 「断言未装上（无可用亮度接口或助手缺失）」，那个理由与本用例毫无关系，
    # 排错方向会被带偏。同一时刻 App 可能还在等巡检周期，所以多等一轮。
    "$B" plan --keep-awake on >/dev/null 2>&1
    sleep 8
    if [ -z "$(keep_caff_pids)" ]; then
        # 如实说明观测到的事实，不猜原因：电量/温度可能把它拦下了（读 App 日志末几行）。
        skip_ "息屏保持唤醒的电量释放" "断言未装上（可能被电量下限或热保护拦下，见 App 日志）"
    else
        printf '10,batt,discharging' > "$SUP_DIR/_sim-battery"
        released=0
        for _ in $(seq 1 22); do
            sleep 2
            if [ -z "$(keep_caff_pids)" ]; then released=1; break; fi
        done
        [ "$released" = "1" ] && ok "电量触底后断言被撤销（不会在包里放电到关机）" \
                              || bad "电量低于下限已 44 秒，断言仍在持有"
    fi
    rm -f "$SUP_DIR/_sim-battery"
    # 与上面成对：两套方案都开了，收尾也必须两套都关，否则电池方案上的
    # keepAwake 会漏给后面的用例（【16】还会自己开，那是它自己的事）。
    "$B" plan --keep-awake off >/dev/null 2>&1
fi

# ---------- 15. 进程归属判定：只认可执行文件，不认命令行 ----------
echo
echo "【15】进程归属判定（不得被命令行里的路径字样骗到）"
# 归属判定曾经写成「ps -o command= 里有没有 lidkeep 子串」。命令行是调用方随便写的，
# 于是「正在跑 LidKeep 相关脚本的 shell」「在终端里 grep 这个路径的动作」「把路径当
# 参数传给别的命令的构建脚本」全都命中 —— 而这些恰好是用户操作 LidKeep 时最常存在的
# 进程。实测后果：App 启动接管 service.pid 时把自己的调试 shell SIGTERM 掉，表现为
# 「命令莫名其妙被掐断、没有任何输出」，几乎不可能联想到原因。
# 下面造一个「命令行里同时带着 lidkeep 与 nosleep-daemon 字样、可执行文件却是 bash」
# 的诱饵，验证它既不被告警、也不被清理。
bash -c 'sleep 60; true' /opt/homebrew/bin/lidkeep nosleep-daemon &
decoy=$!
DECOY_PIDS="$decoy"
sleep 0.6
if ! kill -0 "$decoy" 2>/dev/null; then
    skip_ "归属判定" "诱饵进程未成功启动"
elif ! pgrep -f "nosleep-daemon" 2>/dev/null | grep -qx "$decoy"; then
    # 陷阱必须真的上了膛：诱饵的命令行要确实带着 nosleep-daemon 字样，否则它诱不到
    # 任何按命令行判归属的写法，这条断言会空过。用 pgrep 核验（非 setuid，不受执行策略
    # 影响）；旧写法用 ps，于是本机能跑的时候它反而被跳过。
    skip_ "归属判定" "读不到诱饵的命令行（本环境限制了 argv 读取），诱饵无效"
else
    # ① 它不能被算进「我们的守护进程」——否则 doctor 会误报多守护、nosleep off 会去杀它
    hit=$("$B" doctor 2>/dev/null | grep -c "多个防睡眠守护并存" || true)
    [ "$hit" = "0" ] && ok "命令行带路径字样的无关进程不被认作自家守护" \
                     || bad "诱饵被认作自家守护：doctor 误报「多个防睡眠守护并存」"
    # ② nosleep off 的清理动作必须放过它（这条是真正的误杀回归位）
    "$B" nosleep off --no-touch-plan --no-persist >/dev/null 2>&1
    sleep 0.5
    kill -0 "$decoy" 2>/dev/null && ok "nosleep off 的清理不误杀无关进程" \
                                || bad "无关进程被 nosleep off 误杀了（归属判定退回了按命令行子串）"
    # ③ 静态兜底：这类判据不允许再出现。Bar 与 CLI 共用 Ownership.swift 那一份实现，
    #    只要没有第二个判据冒出来，两边就不会再走样。
    if grep -qE 'contains\("lidkeep"\)|contains\("LidKeep"\)' Sources/Bar/main.swift Sources/CLI/main.swift 2>/dev/null; then
        bad "源码里又出现了按命令行子串判归属的写法（应改用 Sources/Shared/Ownership.swift）"
    else
        ok "归属判定统一走 Ownership.swift，源码中已无命令行子串判据"
    fi
fi
kill "$decoy" 2>/dev/null
wait "$decoy" 2>/dev/null      # 不加 wait 的话 bash 会在下次提示符时打一行 "Terminated: 15"
DECOY_PIDS=""

# ---------- 16. 过热保护：critical 放手、降温后自动恢复 ----------
echo
echo "【16】过热保护（需 SMOKE_FULL=1 且 App 常驻，约 2 分钟）"
# 与【13】【14】互补：那两条测「电量触底放手」，这条测「过热放手**并且降温后自己回来**」。
# 实质差别正在这里：电量触底要改方案（持久），过热只停断言（瞬时）。
# 若热保护照搬了电量那条「清方案」的路径，用户一次编译过热就会被永久抹掉合盖运行设置 ——
# 所以「serious 不放手」与「降温后恢复」才是本用例真正的价值，而不是「会放手」。
#
# 判据读 App 自己的日志，**不依赖 ps**：要断言「哪条 caffeinate 是 App 持有的」必须用 ps，
# 而本机 ps 被拒（受限环境不允许执行 setuid 程序），于是【13】【14】在这里只能跳过。
# 日志通道不需要任何权限，所以这条用例在本机**真跑**，而不是又一个永远为绿的跳过项。
# blog() 写的都是中文原文（不随界面语言变），因此 grep 中文是稳的。
# 热状态没法真的构造出来，故用 _sim-thermal 仿真钩子；没有这个口子，断言只能永远为绿。
# ⚠️ 前提与【13】相同：常驻的 App 必须是本次构建装上去的那份（先 make install）。
APP_LOG="$SUP_DIR/LidKeep.log"
if [ "${SMOKE_FULL:-0}" != "1" ]; then
    skip_ "过热保护" "默认跳过，设 SMOKE_FULL=1 启用"
elif [ "$has_service" -eq 0 ]; then
    skip_ "过热保护" "热守卫由菜单栏 App 持有，需 App 常驻"
elif [ ! -f "$APP_LOG" ]; then
    skip_ "过热保护" "读不到 App 日志（${APP_LOG}）"
else
    printf '80,ac,charging' > "$SUP_DIR/_sim-battery"   # 让电量守卫彻底不插手
    printf 'nominal'        > "$SUP_DIR/_sim-thermal"
    base=$(wc -l < "$APP_LOG" 2>/dev/null | tr -d ' ')
    "$B" plan --display-on on >/dev/null 2>&1
    # 再开「息屏后保持唤醒」：它持有的是 caffeinate -is，与「保持屏幕常亮」不是同一条断言。
    # 必须两条都装上，热保护漏放其中任何一条都能被测出来 —— 只装一条的话，
    # 漏放的那条根本不在场，断言永远为绿。
    "$B" plan --keep-awake on >/dev/null 2>&1
    sleep 5
    plan_before=$("$B" plan 2>/dev/null)
    # 只看本次用例之后新增的行（日志按 256KB 轮转，两分钟内不可能转）
    #
    # 定义必须排在下面那次调用**之前**。原先它写在调用下面一行，bash 运行时才解析
    # 函数体，于是 698 行那次调用报 "newlog: command not found"、had_keepawake 恒为 0，
    # ②b 那条断言（-is 断言是否一并放开）被静默跳过 —— 而它守的恰好是历史上真出过的 bug。
    # 脚本不设 -e，这种错误只会打在 stderr 里混过去，看起来全绿。
    newlog() { tail -n +$((base + 1)) "$APP_LOG" 2>/dev/null; }
    had_keepawake=0
    newlog | grep -q "息屏后保持唤醒已生效" && had_keepawake=1
    if ! newlog | grep -q "保持屏幕常亮已开启"; then
        skip_ "过热保护" "常亮断言未装上（无可用亮度接口），热守卫无对象可管"
    else
        # ① serious 只提醒、不放手 —— 这一条守的是「分级」语义本身
        printf 'serious' > "$SUP_DIR/_sim-thermal"
        sleep 40
        if ! newlog | grep -q "设备温度偏高"; then
            bad "serious 已 40 秒，热守卫无反应（常驻的可能是旧版 App，请先 make install）"
        elif newlog | grep -q "过热保护触发"; then
            bad "serious 就放手了（应只在 critical 才放手）"
        else
            ok "serious 只提醒，不打断正在跑的任务（未放手）"
        fi
        # ② critical 放手
        printf 'critical' > "$SUP_DIR/_sim-thermal"
        released=0
        for _ in $(seq 1 30); do
            sleep 2
            newlog | grep -q "过热保护触发" && { released=1; break; }
        done
        [ "$released" = "1" ] && ok "critical 时放手（机器得以降频散热）" \
                              || bad "critical 已 60 秒，热守卫仍未放手"
        # ②b 「息屏后保持唤醒」的 -is 断言必须一并放开。
        # 单独立一条，是因为 releaseForThermal 曾经漏掉它：收尾那句 syncKeepAwake()
        # 停不掉已经持有的断言（startKeepAwakeAssertion 开头 `guard keepCaff == nil`
        # 直接早退），结果日志里「过热保护触发」赫然在列、通知也弹了，
        # 机器却仍被 caffeinate -is 挡着不能睡 —— 热保护等于什么都没做。
        # 不 ps 也能判：stopKeepAwakeAssertion() 会写这一条日志。
        if [ "$had_keepawake" = "1" ]; then
            if newlog | grep -q "息屏后保持唤醒已解除"; then
                ok "「息屏后保持唤醒」的 -is 断言一并放开（不再挡着系统睡眠）"
            else
                bad "critical 已放手，但 -is 断言仍在（机器照样不能睡）"
            fi
        fi
        # ③ 降温后自己回来 —— 热保护「只放不收」是这条用例专门要拦的回归
        printf 'nominal' > "$SUP_DIR/_sim-thermal"
        restored=0
        for _ in $(seq 1 30); do
            sleep 2
            newlog | grep -q "设备温度已回落" && { restored=1; break; }
        done
        [ "$restored" = "1" ] && ok "降温后自动恢复，无需用户干预" \
                              || bad "降温已 60 秒仍未恢复（热保护只放不收）"
        # ④ 全程不许改动方案：热是瞬时状态，留持久痕迹就等于「编译热一次，合盖设置被永久关掉」
        [ "$("$B" plan 2>/dev/null)" = "$plan_before" ] && ok "过热全程未改动任何方案设置" \
                                                       || bad "热保护改写了方案（应只停断言、不动配置）"
    fi
    rm -f "$SUP_DIR/_sim-battery" "$SUP_DIR/_sim-thermal"
    "$B" plan --display-on off >/dev/null 2>&1
fi

# ---------- 17. 脚本写法 ----------
echo
echo "【17】脚本写法（变量名后不得紧跟非 ASCII）"
# 改这个脚本（或 regress.sh）之前先看这三条，都是在本机真踩过的：
#
# ① 变量名后不得紧跟非 ASCII 字符。macOS 自带的 /bin/bash 是 3.2，它会把紧贴变量名的
#    多字节字符的字节吃进变量名 —— 变量后面紧跟一个全角括号，那个括号就会被算进变量名，于是
# `set -u` 下直接报 unbound variable。而在 bash 4+ / zsh 里完全正常：交互式敲
# 一遍看不出问题，只有真跑脚本才炸。这类「假绿灯」只能靠静态扫描拦下来。
# 正解：写成 ${VAR} 形式，把变量边界写死。
#
# ② 函数定义必须排在第一次调用**之前**。bash 在运行时才解析函数体，所以定义写在
#    调用下面一行不是语法错 —— 只在跑到那里时打一句 "xxx: command not found"。
#    本脚本没有 set -e，那句错误混在输出里就被忽略了，依赖它的断言恒为假而被跳过，
#    报告照样全绿。newlog() 曾因此让「-is 断言是否一并放开」那条断言从没过，而它守的
#    正是 releaseForThermal 真实出过的 bug。regress.sh 里有行号断言盯着这件事。
#
# ③ 脚本正在运行时不要编辑它（也不要改它的输入）。bash 按字节偏移增量读取脚本，
#    不是先读全文件；中途改文件会让后续部分整体错位，把注释行当命令执行、并报出
#    一串莫名其妙的 syntax error。那次的结果已经不可信，要改就等跑完再改，改完重跑。
#    （与「编译期间别改 Swift 源文件」是同一个道理：swiftc 报 input file was modified
#    during the build，bash 则静默错位。）
if command -v python3 >/dev/null 2>&1; then
    GLUE=$(python3 - <<'PYEOF'
import pathlib
import re

pat = re.compile(r'\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7F])')
out = []
for sub in ("dev-tools", "packaging"):
    for p in sorted(pathlib.Path(sub).glob("*.sh")):
        for i, ln in enumerate(p.read_text(encoding="utf-8").split("\n"), 1):
            for m in pat.finditer(ln):
                out.append(f"{p}:{i}: {m.group(0)}")
print("\n".join(out))
PYEOF
)
    if [ -z "$GLUE" ]; then
        ok "所有脚本的变量引用都写了 \${VAR} 形式"
    else
        bad "有变量名紧跟非 ASCII 字符（bash 3.2 下会报 unbound variable）："
        echo "$GLUE" | sed 's/^/      /'
    fi
else
    skip_ "脚本写法" "未找到 python3"
fi

# ---------- 汇总 ----------
echo
echo "———— 结果：通过 ${pass}，失败 ${fail}，跳过 ${skip} ————"
# 还原动作已挂在 cleanup（EXIT trap）上，退出时自动执行
[ -f /tmp/bs_cfg_user_backup.json ] && echo "（config.json 将还原为测试前那份）"
[ "$fail" -eq 0 ] || exit 1
exit 0
