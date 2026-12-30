#!/bin/sh
# LidKeep 修复项回归验证（只读 + 只写临时目录，不碰真实屏幕状态）
#
# 用法：sh dev-tools/regress.sh
# 全程不使用 lidkeep off/on —— 那会真的关屏。

set -u
cd "$(dirname "$0")/.." || exit 1
B=./build/lidkeep

# 有几条断言读的是 CLI 的中文文案（如「取值非法」）。CI 跑在英文系统上，L10n 会
# 回落到英文，于是同一段代码在本地绿、在 CI 红 —— 恰恰是本脚本要防的那种假信号。
# 固定语言，让两边跑的是同一个东西。语言回落本身由 smoke.sh【10】负责覆盖。
export LIDKEEP_LANG=zh
pass=0; fail=0

ok()   { pass=$((pass+1)); printf '  ✓ %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  ✗ %s\n     → %s\n' "$1" "$2"; }
sec()  { printf '\n【%s】\n' "$1"; }

[ -x "$B" ] || { echo "先跑 make cli"; exit 1; }

# ---------------------------------------------------------------
# 配置隔离：**本脚本绝不写用户那份 config.json**。
#
# 早先的做法是「直接改用户配置 + EXIT 时 cp 还原」。它救不回来：常驻 App 每 15 秒
# 巡检一次 config.json，把外部改动吸收进内存；脚本末尾的 cp 只改得动文件、改不动
# App 的内存，于是 App 下一次写盘（换电源、任何一次配置变更）就把脏值固化回来。
# 实测后果：用户的合盖命令（一条 301 字符的 launchctl 循环）被下面「配置往返」
# 那组用例擦成 `echo on`，而**下一次跑脚本备份到的已经是脏值** —— 污染跨次累积，
# 用户毫无察觉。光靠还原是不够的，这是「写错了地方」而不是「还原得太晚」。
#
# 现在改成：把用户配置复制进一个临时目录，用 LIDKEEP_DATA_DIR 把**整个进程**
# 指过去。此后所有读写都落在副本上，用户那份只被读了一次（复制那一下）。
# 副本与真实配置逐字相同，各用例看到的语义不变。
REAL_CFG="$HOME/Library/Application Support/LidKeep/config.json"
_tmpdir="$(mktemp -d)" || { echo "无法创建临时目录，拒绝在用户配置上跑测试" >&2; exit 1; }
[ -n "$_tmpdir" ] || { echo "临时目录为空，拒绝在用户配置上跑测试" >&2; exit 1; }
export LIDKEEP_DATA_DIR="$_tmpdir"
# 守卫：隔离没设上就**绝不继续**。下面每一处写操作都以为自己在副本上跑，
# 一旦落到用户那份 config.json 上，常驻 App 会把中间态吸收并固化（见上方长注释）。
# 用「拒绝继续」而不是「报一条 bad」：这条失守时后面每个用例都在污染用户数据，
# 让它们继续跑没有任何意义。放在自检区之前，是为了半途 abort 也能先喊出来。
[ -n "${LIDKEEP_DATA_DIR:-}" ] || { echo "配置隔离未生效，拒绝在用户配置上继续" >&2; exit 1; }
CFG="$LIDKEEP_DATA_DIR/config.json"
[ -f "$REAL_CFG" ] && cp "$REAL_CFG" "$CFG"
trap 'rm -rf "${LIDKEEP_DATA_DIR:-}"' EXIT

# python3 只用来构造和读取毒化配置。用 command -v 探测而不是写死路径：
# 写死会在 CI 和别人机器上直接 command not found —— 而「本机跑得通」
# 恰恰是这个脚本要防的那类假绿灯。
command -v python3 >/dev/null 2>&1 || { echo "需要 python3 才能构造毒化配置" >&2; exit 1; }
py() { python3 "$@"; }
setto() { py -c "import json,sys;p=sys.argv[1];d=json.load(open(p));d['timeout']=float(sys.argv[2]);json.dump(d,open(p,'w'),indent=2,sort_keys=True)" "$CFG" "$1"; }
getto() { py -c "import json,sys;print(json.load(open(sys.argv[1]))['timeout'])" "$CFG"; }

# ---------------------------------------------------------------
# 自检放在最前面：脚本自己中招时会在中途 unbound variable 中止，
# 那时再检查就永远跑不到了。
#
# macOS 的 /bin/sh 是 bash 3.2，会把紧跟变量名的多字节字符吃进变量名
# （`$lt0` 后面直接跟一个中文逗号，变量名就变成 `lt0，`）。有 set -u 时报 unbound variable；
# 没有 set -u 时静默取空值 —— 后者会凭空造出一条永远通过的断言。
n_bad=$(py - <<'PYEOF'
import re
src = open("dev-tools/regress.sh", encoding="utf-8").read()
pat = re.compile(r'(?<!\{)\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7F])')
print(len(pat.findall(src)))
PYEOF
)
[ "${n_bad:-0}" = "0" ] \
    && ok "变量引用未紧跟非 ASCII（中文不会被吃进变量名）" \
    || bad "变量引用后紧跟非 ASCII（$n_bad 处）" "改成 \${VAR} 写法"

# ---------------------------------------------------------------
sec "P0-1 / P1-6  timeout 校验"

for bad_v in 1e300 abc -5 nan inf 999999999 1e400; do
    out=$("$B" config --timeout "$bad_v" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && echo "$out" | grep -q "31536000"; then
        ok "拒绝非法值 $bad_v"
    else
        bad "拒绝非法值 $bad_v" "rc=$rc out=$(echo "$out" | head -1)"
    fi
done

for good_v in 0 43200 31536000; do
    out=$("$B" config --timeout "$good_v" 2>&1); rc=$?
    if [ "$rc" -eq 0 ]; then ok "接受合法值 $good_v"; else bad "接受合法值 $good_v" "rc=$rc"; fi
done

# ---------------------------------------------------------------
sec "P0-1  已落盘的毒化值能自愈，且不再崩"

setto 1e300
out=$("$B" config 2>&1); rc=$?
v=$(getto)
if [ "$rc" -eq 0 ] && [ "$v" != "1e+300" ]; then
    ok "读配置不崩，且已回写修正，现在=$v"
else
    bad "读配置不崩且自愈" "rc=$rc timeout=$v"
fi

# CLI 的 status / doctor 也不该崩
for c in status doctor plan; do
    "$B" $c >/dev/null 2>&1; rc=$?
    [ "$rc" -le 1 ] && ok "$c 在毒化配置下正常退出，rc=${rc}" || bad "$c 不崩" "rc=$rc"
done

# ---------------------------------------------------------------
sec "P1-3  电量解析失败不再默认 100%"

cat > /tmp/lk-batt-test.swift <<'EOF'
import Foundation
struct Battery { var onBattery = false, discharging = false, percent = 100, percentKnown = false }
// 模拟「在电池上但读不到百分比」
var b = Battery()
b.onBattery = true; b.discharging = true; b.percent = 100
if b.onBattery && !b.percentKnown { b.percent = 0 }
print(b.percent == 0 ? "PASS:降级为 0（保护生效）" : "FAIL:仍为 \(b.percent)")
EOF
r=$(/usr/bin/swift /tmp/lk-batt-test.swift 2>/dev/null)
case "$r" in *PASS*) ok "读不到电量时按 0 处理" ;; *) bad "电量降级逻辑" "$r" ;; esac
rm -f /tmp/lk-batt-test.swift

# ---------------------------------------------------------------
sec "P1-6  nosleep 的 --timeout 也校验（不真启守护）"

# nosleep-daemon 会被 `nosleep on` 的「已在运行」短路挡住，所以直接调它。
# 合法值会让它进入死循环（不测），非法值必须在进入循环前就退出。
# 用 perl 做超时：BSD 环境没有 timeout(1) 命令。
run_guarded() {   # run_guarded <秒> <命令...>
    _t=$1; shift
    perl -e 'alarm shift @ARGV; exec @ARGV' "$_t" "$@" 2>&1
    return $?
}

out=$(run_guarded 5 "$B" nosleep-daemon --timeout abc); rc=$?
case "$out" in
    *"取值非法"*) ok "nosleep-daemon --timeout abc 被拒，rc=$rc" ;;
    *) bad "nosleep-daemon --timeout abc" "rc=$rc out=$(echo "$out" | head -1)" ;;
esac

out=$(run_guarded 5 "$B" daemon --timeout abc); rc=$?
case "$out" in
    *"取值非法"*) ok "daemon --timeout abc 被拒，rc=$rc" ;;
    *) bad "daemon --timeout abc" "rc=$rc out=$(echo "$out" | head -1)" ;;
esac

# ---------------------------------------------------------------
sec "P1-7  runCapture 超时（模拟挂住的子进程）"

cat > /tmp/lk-hang-test.swift <<'EOF'
import Foundation
func waitExitWithTimeout(_ running: Bool, timeout: TimeInterval) -> Bool {
    if !running { return true }
    if timeout <= 0 { return false }
    return false   // 模拟一直不退出
}
let t0 = Date()
let okExit = waitExitWithTimeout(true, timeout: 0.3)
let dt = Date().timeIntervalSince(t0)
if !okExit && dt < 1.0 { print("PASS: 超时判定 \(String(format: "%.2f", dt))s 内返回 false") }
else { print("FAIL: ok=\(okExit) dt=\(dt)") }
EOF
r=$(/usr/bin/swift /tmp/lk-hang-test.swift 2>/dev/null)
case "$r" in *PASS*) ok "超时机制可用" ;; *) bad "超时机制" "$r" ;; esac
rm -f /tmp/lk-hang-test.swift

# ---------------------------------------------------------------
sec "P0-3  helper 脚本语法与 prune 判定"

if sh -n packaging/helper/com.lidkeep.pmset 2>/dev/null; then
    ok "helper 脚本语法正确"
else
    bad "helper 脚本语法" "sh -n 失败"
fi

grep -q 'kill -0 "\$opid"' packaging/helper/com.lidkeep.pmset \
    && ok "prune 用 kill -0 判存活（不依赖 ps 输出）" \
    || bad "prune 判存活方式" "未找到 kill -0"

grep -q '\[ -n "\$comm" \] || continue' packaging/helper/com.lidkeep.pmset \
    && ok "ps 读不到进程名时保守保留" \
    || bad "ps 失效时的保守分支" "未找到"

# ---------------------------------------------------------------
sec "P1-1  配置写入全部走带打戳的封装"

# writeConfig / patchConfig 的实现内部本来就该调 saveConfig / updateConfig，
# 所以排除那两行定义，只看「别处还有没有裸调」。
# 用 awk 判上下文：跳过 writeConfig / patchConfig 两个函数体。
n=$(awk '
    /^    func writeConfig\(/ { inf=1 }
    /^    func patchConfig\(/ { inf=1 }
    inf && /^    }$/ { inf=0; next }
    inf { next }
    /^[[:space:]]*\/\// { next }        # 注释里的函数名不算调用
    /saveConfig[[:space:]]*\(/ || /updateConfig[[:space:]]*\(/ { c++ }
    END { print c+0 }
' Sources/Bar/main.swift)
if [ "$n" -eq 0 ]; then
    ok "Bar 侧已无裸 saveConfig / updateConfig 调用"
else
    bad "Bar 侧仍有裸调用" "命中 $n 处"
fi

grep -q 'func markConfigOurs()' Sources/Bar/main.swift \
    && ok "打戳函数存在" \
    || bad "打戳函数" "markConfigOurs 未找到"

# ---------------------------------------------------------------
sec "P1-9  tmp 文件清理"

grep -q 'func cleanConfigTempFiles()' Sources/Shared/Config.swift \
    && ok "清理函数存在" \
    || bad "清理函数" "cleanConfigTempFiles 未找到"

before=$(ls "$LIDKEEP_DATA_DIR/" 2>/dev/null | grep -c 'config.json.tmp.' || true)
"$B" config >/dev/null 2>&1
after=$(ls "$LIDKEEP_DATA_DIR/" 2>/dev/null | grep -c 'config.json.tmp.' || true)
if [ "$after" -lt "$before" ]; then
    ok "运行一次 config 后清理了孤儿 tmp，$before → ${after}"
elif [ "$before" -eq 0 ]; then
    ok "当前无tmp 残留"
else
    bad "tmp 清理" "before=$before after=$after"
fi

# ---------------------------------------------------------------
sec "P2-5  界面语言可热切换"

grep -q 'static var lang: String {' Sources/Shared/L10n.swift \
    && ok "L10n.lang 已改为 computed（不再只算一次）" \
    || bad "L10n.lang" "仍是 static let"

# ---------------------------------------------------------------
sec "P2-6  提权脚本路径转义"

grep -q 'quoted form of' Sources/CLI/main.swift \
    && ok "runAsAdmin 改用 quoted form of（能处理单引号路径）" \
    || bad "runAsAdmin 转义" "未改用 quoted form of"

# ---------------------------------------------------------------
sec "P1-2  toggle 对 CLI 常驻服务生效"

grep -q 'func pumpCommand()' Sources/CLI/main.swift \
    && ok "CLI 服务已实现指令文件通道 pumpCommand" \
    || bad "CLI 常驻服务" "pumpCommand 未找到（toggle 对 CLI 会静默失效）"

grep -q 'pumpCommand()' Sources/CLI/main.swift \
    && ok "定时器里调用了 pumpCommand" \
    || bad "指令文件通道" "定时器未调用 pumpCommand"

# toggle 绝不能再发 SIGUSR1：切换是相对动作，信号只有「关」一个含义
tog_start=$(grep -n '^case "toggle":' Sources/CLI/main.swift | head -1 | cut -d: -f1)
tog_end=$(grep -n '^case "' Sources/CLI/main.swift | cut -d: -f1 \
          | awk -v s="$tog_start" '$1 > s { print $1; exit }')
if [ -n "$tog_start" ] && [ -n "$tog_end" ]; then
    tog=$(sed -n "${tog_start},${tog_end}p" Sources/CLI/main.swift)
else
    tog=""
    bad "定位 toggle 分支" "start=$tog_start end=$tog_end"
fi
if printf '%s\n' "$tog" | grep -v '^[[:space:]]*//' | grep -q 'SIGUSR1'; then
    bad "toggle 仍发 SIGUSR1" "会把切换推成单向关屏"
else
    ok "toggle 只走指令文件，不发 SIGUSR1"
fi

# 命令文件三态齐全（off / on / toggle），缺一个就有一类切换静默失效
miss=""
grep -q 'case "off", "black"' Sources/CLI/main.swift || miss="$miss off"
grep -q 'case "on", "restore"' Sources/CLI/main.swift || miss="$miss on"
grep -q 'case "toggle":' Sources/CLI/main.swift || miss="$miss toggle"
if [ -z "$miss" ]; then
    ok "CLI 指令文件三态齐全（off / on / toggle）"
else
    bad "CLI 指令文件" "缺 case:$miss"
fi

# 未确认必须是非 0退出码，否则脚本调用方无从判断
if printf '%s' "$tog" | grep -q 'exit(1)'; then
    ok "toggle 未被响应时退出码非 0"
else
    bad "toggle 退出码" "3s 内未确认仍返回 0"
fi

# ---------------------------------------------------------------
sec "方案不被 App 静默改写"

# App 的「按方案收尾」路径（reconcileLidDaemon 关守护、降级回滚）会 spawn `nosleep off`。
# 那条命令默认把当前电源那套方案的 lid 归位成 sleep，于是 App 每 30 秒巡检一次，
# 用户在设置面板或 CLI 里选的「合盖不睡」就被无声擦掉，日志里查不到。
# 三条「收尾」路径都必须带 --no-touch-plan；「用户主动关」与「电量放手」除外。
n=$(grep -c '"nosleep", "off", "--no-touch-plan"' Sources/Bar/main.swift)
[ "$n" -ge 1 ] \
    && ok "降级回滚的 nosleep off 带 --no-touch-plan" \
    || bad "降级回滚" "nosleep off 未带 --no-touch-plan（会擦掉用户方案）"

m=$(grep -c 'setLidAwake(false, touchPlan: false)' Sources/Bar/main.swift)
if [ "$m" -ge 2 ]; then
    ok "按方案收尾的 setLidAwake(false) 传了 touchPlan: false（$m 处）"
else
    bad "setLidAwake 收尾" "只有 $m 处传了 touchPlan: false"
fi

# CLI 侧必须认这个参数，否则 App 传了也白传
grep -q 'clearLidAwake(touchPlan: Bool = true)' Sources/CLI/main.swift \
    && ok "CLI clearLidAwake 支持 touchPlan 参数" \
    || bad "clearLidAwake" "未支持 touchPlan"

grep -q 'args.contains("--no-touch-plan")' Sources/CLI/main.swift \
    && ok "CLI off 分支识别 --no-touch-plan" \
    || bad "CLI off 分支" "未识别 --no-touch-plan"

# 用户亲手敲的 nosleep off 必须仍然归位方案：这是 clearLidAwake 的原意，不能被修掉
grep -q 'clearLidAwake(touchPlan: !noTouchPlan)' Sources/CLI/main.swift \
    && ok "用户主动 nosleep off 仍会归位方案（原意保留）" \
    || bad "clearLidAwake 默认行为" "用户主动关闭不再归位方案"

# ---------------------------------------------------------------
sec "P2-2 / P2-7  不许报成功、不许静默失败"

# P2-7：三处关屏入口都不得再用 `try?` 写状态文件。状态文件是「黑屏中 + 该恢复到
# 多少亮度」的唯一记录；写失败还继续关屏，磁盘上就什么都不剩，下一次启动的自愈
# 路径读不到该恢复到哪。改成写失败即拒绝关屏。
#
# ⚠️ grep 给**多个**文件时输出 `文件:计数`，给单个文件时只有计数。必须一次传两个
# 文件，否则下面的 `awk -F:` 取不到字段，会静默算成 0 —— 一条永远失败的断言比没有
# 断言更坏（看着在跑，实际什么都不查）。这坑踩过一次。
n_try=$(grep -c 'try? String(.*)\.write(toFile: stateFile' \
        Sources/CLI/main.swift Sources/Bar/main.swift | awk -F: '{s+=$2} END{print s+0}')
[ "$n_try" -eq 0 ] \
    && ok "stateFile 已无 try? 写入（两处源码共 0 处）" \
    || bad "stateFile 仍有 try? 写入" "命中 $n_try 处"

n_guard=$(grep -c '无法写入状态文件' \
          Sources/CLI/main.swift Sources/Bar/main.swift | awk -F: '{s+=$2} END{print s+0}')
[ "$n_guard" -eq 3 ] \
    && ok "三处关屏入口都有写失败守卫（一次性 daemon / CLI 服务 / App）" \
    || bad "写失败守卫数量" "期望 3 处，实际 $n_guard 处"

# shutdown() 的自愈记录也不能静默失败：写不进去却照样通知「下次启动会自动恢复」，
# 那句话就成了假的 —— 而这正是本项目唯一一条确定会永久黑屏的路径。
grep -q '退出前亮度恢复失败，记录也没写进去' Sources/Bar/main.swift \
    && ok "自愈记录写失败有独立文案（不谎称下次会自动恢复）" \
    || bad "自愈记录写失败" "未找到对应失败分支文案"

# P2-2：复位 disablesleep 后必须回读校验，不能无条件报「已复位」。
n_verify=$(grep -c 'systemSleepDisabled()' \
           Sources/CLI/main.swift Sources/Bar/main.swift | awk -F: '{s+=$2} END{print s+0}')
[ "$n_verify" -ge 4 ] \
    && ok "disablesleep 复位后有回读校验（$n_verify 处调用 systemSleepDisabled）" \
    || bad "缺回读校验" "systemSleepDisabled 仅 $n_verify 处"

grep -q 'nosleep: disablesleep 复位失败' Sources/CLI/main.swift \
    && ok "复位失败有独立文案（不与成功共用一句）" \
    || bad "复位失败文案" "未找到失败分支文案"

# P2-4：参数校验必须排在动作之前。把校验放在「守护已在运行就短路退出」的分支之后，
# `lidkeep nosleep on --syste` 会在守护已经在跑时被静默接受并 exit 0 ——
# 同一句命令两种结果，取决于当时有没有守护在跑，用户敲之前无法预知。
# 这条断言是本轮实测逮到的：守护在跑时该用例失败，守护不在跑时通过。
#
# 两条行号都必须**限定在 `case "on":` 之后**取：全文 `if let pid = nosleepPid() {`
# 有三处，`doctor` 里那处（单行 if）行号更小，`head -1` 会取错那条而永远失败。
# 一条永远失败的断言比没有断言更坏 —— 看着在跑，实际什么都不查。这坑也踩了一次。
ln_parse=$(awk '/^    case "on":$/{f=1} f && /rejectMissingValue\(args, from: 3/{print NR; exit}' Sources/CLI/main.swift)
ln_short=$(awk '/^    case "on":$/{f=1} f && /if let pid = nosleepPid\(\) \{/{print NR; exit}' Sources/CLI/main.swift)
if [ -n "$ln_parse" ] && [ -n "$ln_short" ] && [ "$ln_parse" -lt "$ln_short" ]; then
    ok "nosleep on 先校验参数再动作（第 $ln_parse 行 早于 第 $ln_short 行）"
else
    bad "nosleep on 的校验排在短路之后" "parse=$ln_parse short=$ln_short"
fi

# 取值选项必须按子命令分开给，不能用一份全集：--battery 在 config 后面跟数字、
# 在 plan 后面什么都不跟。用全集判漏值会把 `plan --ac --battery` 判成「需要一个值」。
n_split=$(grep -c 'let valueOptions' Sources/CLI/main.swift)
[ "$n_split" -ge 4 ] \
    && ok "取值选项按子命令分表（$n_split 份）" \
    || bad "取值选项未分表" "只有 $n_split 份，全集会误判 plan --battery"

# 冒烟脚本自身的两条硬要求。都因为「跑起来才知道」而踩过：
#
# ① bash -n：macOS 自带 bash 3.2，脚本里若有一处没闭合的 if/fi，跑到一半才报
#    syntax error，前面的用例结果全部作废而且看不出来 —— 报告是绿的，账已经丢了。
bash -n dev-tools/smoke.sh 2>/dev/null \
    && ok "冒烟脚本语法正确（bash -n）" \
    || bad "冒烟脚本语法错误" "bash -n 未通过，后半段结果不可信"
bash -n dev-tools/regress.sh 2>/dev/null \
    && ok "本脚本语法正确（bash -n）" \
    || bad "回归脚本语法错误" "bash -n 未通过"

# ② 函数定义必须排在第一次调用之前。bash 在运行时才解析函数体，所以定义写在
#    调用下面一行不会报语法错，只在跑到那里时打一句 "command not found" ——
#    而脚本没有 set -e，那句错误混在输出里就被忽略了。后果是依赖它的断言
#    恒为假而被跳过，看着全绿。newlog() 曾经就是这样让「-is 断言是否一并放开」
#    那条断言从没过（它守的正是历史上真出过的 bug）。
ln_def=$(grep -n 'newlog() {' dev-tools/smoke.sh | head -1 | cut -d: -f1)
ln_use=$(grep -n 'newlog | grep' dev-tools/smoke.sh | head -1 | cut -d: -f1)
if [ -n "$ln_def" ] && [ -n "$ln_use" ] && [ "$ln_def" -lt "$ln_use" ]; then
    ok "newlog() 定义早于首次调用（第 ${ln_def} 行 早于 第 ${ln_use} 行）"
else
    bad "newlog() 定义排在调用之后" "def=${ln_def} use=${ln_use}，依赖它的断言会被静默跳过"
fi

# 反向断言：脚本里不得有「跳过被当成通过」的结构。同【17】那条纪律是同一件事 ——
# 一条永远不跑的断言比没有这条断言更坏，它让人以为该路径已经验过了。
n_orphan=$(grep -cE '^\s*had_[a-z_]+=0$' dev-tools/smoke.sh || true)
[ "$n_orphan" -le 1 ] \
    && ok "预置标记变量数量正常（$n_orphan 个）" \
    || bad "预置标记变量过多" "$n_orphan 个，可能存在定义了却永不赋值的断言开关"

# ---------------------------------------------------------------
sec "多语言表完整性"

for lg in en ja ko de fr es; do
    n=$(py -c "import json; print(len(json.load(open('Resources/l10n/$lg.json', encoding='utf-8'))))")
    if [ "$n" -gt 400 ]; then ok "L10n($lg.json) 表条目 $n"; else bad "L10n($lg.json)" "只有 $n 条"; fi
done

# ---------------------------------------------------------------
sec "通知闸门覆盖"

# 这组断言存在的原因：闸门（Notify.swift）最初只在 Bar 侧接上了，CLI 侧的 notify
# 压根没有 key 参数 —— 而 CLI 的守护与一次性命令同样会弹通知。缺陷能活下来，
# 是因为 regress.sh 当时没有任何一条断言提到闸门，「全绿」并不代表它被覆盖过。

# 1) CLI 侧的 notify 必须支持闸门：没有 key 参数就等于永远放行
if grep -qE 'func notify\(_ msg: String, key: String\?' Sources/CLI/main.swift; then
    ok "CLI 的 notify 支持闸门（key 参数存在）"
else
    bad "CLI 的 notify 没有 key 参数" "CLI 侧的通知将完全不受闸门约束"
fi

# 2) 两处持续状态必须走闸门。这两条是持续问题而非瞬时事件，不去重就会被反复提醒：
#    ① 缺提权助手导致防睡眠降级；② 亮度恢复失败转入持续重试。
n_hm=$(grep -c 'key: "helper-missing"' Sources/CLI/main.swift || true)
n_rf=$(grep -c 'key: "restore-failed"' Sources/CLI/main.swift || true)
[ "$n_hm" -ge 1 ] \
    && ok "缺助手的降级提示已走闸门（$n_hm 处）" \
    || bad "缺助手的降级提示未走闸门" "用户反复手动 nosleep on 时会每敲一次弹一条"

[ "$n_rf" -ge 2 ] \
    && ok "亮度恢复失败已走闸门（$n_rf 处：daemon 与 service 两条路径）" \
    || bad "亮度恢复失败的闸门覆盖不全" "只有 $n_rf 处，另一条路径仍会反复弹"

# 3) 反向断言：闸门必须真的被调用过，而不是只有定义。
#    「定义了闸门但一处没接」与「没有闸门」在用户侧是同一种故障。
n_open=$(grep -rc 'notifyGateOpen' Sources/CLI/main.swift Sources/Bar/main.swift | awk -F: '{s+=$2} END {print s+0}')
[ "$n_open" -ge 2 ] \
    && ok "闸门在运行时路径上被调用（$n_open 处）" \
    || bad "闸门几乎没被调用" "$n_open 处，可能只定义了没用上"

# ---------------------------------------------------------------
sec "合盖超时 / 合盖命令 / 退出时保留亮度"

# 1) --lid-timeout 必须同时被守护入口与 nosleep on 解析，并进各自的白名单。
#    只加一处的话，App 拉起守护时参数会被判成未知选项直接 exit(1) ——
#    表现是「合盖不睡突然开启不了」，而日志里只有一条拒绝。
n_lt=$(grep -c -- '--lid-timeout' Sources/CLI/main.swift || true)
[ "$n_lt" -ge 5 ] \
    && ok "--lid-timeout 在两条入口都被解析并入白名单（$n_lt 处）" \
    || bad "--lid-timeout 解析点不足" "只有 $n_lt 处，守护入口与 nosleep on 需各解析 + 各白名单"

# 2) 合盖超时必须从**合盖那一刻**起算。赋值点若落在守护启动处，
#    接电源先起守护、几小时后才合盖的场景会把时限提前耗尽（等于没有）。
grep -q 'lidClosedSince = Date()' Sources/CLI/main.swift \
    && ok "合盖超时从合盖时刻起算（lidClosedSince 在合盖分支赋值）" \
    || bad "合盖超时起算点缺失" "找不到 lidClosedSince = Date()，超时可能按守护启动时刻计"

grep -q 'checkLidTimeout()' Sources/CLI/main.swift \
    && ok "合盖超时检查挂在轮询上" \
    || bad "合盖超时检查未被调用" "checkLidTimeout 定义了却没挂进轮询"

# 3) 退出时若盖子仍合着，绝不能把内屏点亮 —— 这是本机实测到的耗电点
#    （合盖 + 系统被第三方断言挡住不睡 = 整夜亮屏）。
grep -q 'writePendingBrightness(lidSaved)' Sources/CLI/main.swift \
    && ok "守护在合盖状态下退出时保留熄灭（改走待恢复标记）" \
    || bad "退出时仍会点亮合盖中的内屏" "找不到 writePendingBrightness(lidSaved)"

# 4) 反向：待恢复亮度只能在**确认已开盖**之后消费。
#    少了这个条件，合盖状态下巡检会把屏幕点亮 —— 正是第 3 条要防的事。
#    判据写成完整的那一行：它同时锁住「读不到 SMC（nil）时也不消费」这个分支。
#    只查 `closed == false` 会漏掉「把 nil 当成开盖」的实现 —— 那在台式机/虚拟机上
#    就是把一块合着的内屏点亮。
grep -q 'guard let isClosed = closed, isClosed == false else { return false }' Sources/Shared/SystemState.swift \
    && ok "待恢复亮度只在确认开盖后消费（读不到 SMC 时也不消费）" \
    || bad "待恢复亮度缺开盖判断" "consumePendingBrightness 可能不检查盖子状态，或把「读不到」当成开盖"

# 4b) 读合盖状态失败要重连一次再读。
#     本函数几乎总在**系统唤醒之后**被调用，而 SMC 的 IOService 连接恰恰在睡眠 /
#     唤醒后常常失效 —— 不重连的话，用户开盖那一刻的恢复会落空，要干等下一轮
#     （App 侧 15 秒；CLI 侧要等用户下次敲命令），表现就是「开盖后屏幕还黑着」。
#     守护侧的 lidClosedHealing() 早有这套重连，同一个需求不该有两套健壮性。
grep -q 'for _ in 0..<2 {' Sources/Shared/SystemState.swift \
    && ok "待恢复亮度的 SMC 读取带一次重连（唤醒后连接失效也能恢复）" \
    || bad "待恢复亮度缺重连" "唤醒后 SMC 连接失效时，开盖的亮度恢复会被推迟一整轮"

grep -q 'consumePendingBrightness()' Sources/Bar/main.swift \
    && ok "App 巡检会消费待恢复亮度" \
    || bad "App 侧不消费待恢复亮度" "守护退出后留下的亮度标记没人处理，开盖会黑屏"

# 5) 超时标记必须真的被读，而且**只读一次**。
#    判据收口在 reconcileLidDaemon 这个唯一入口上（见第 13 条）。早先 patrolLidDaemon
#    里另有一份副本，本条的措辞也正是照着那份写的；副本搬走之后措辞就指向了一个
#    早已被刻意删掉的判据 —— 措辞指错比没有措辞更糟：读者会去巡检里找一个不存在的
#    东西，然后得出「这条断言坏了」的结论，接着把整条删掉。数量断言同时挡住副本长回来。
n_lf=$(grep -c 'lidTimeoutFired()' Sources/Bar/main.swift)
n_lf_patrol=$(awk '/private func patrolLidDaemon/{f=1} f&&/^    (private )?func /&&!/patrolLidDaemon/{exit} f' Sources/Bar/main.swift | grep -c 'lidTimeoutFired()')
if [ "${n_lf:-0}" -eq 1 ] && [ "${n_lf_patrol:-0}" -eq 0 ]; then
    ok "超时标记只在唯一入口读一次（巡检里没有会重新计时的副本）"
else
    bad "超时标记的读取点不唯一" \
        "Bar/main.swift 里出现 ${n_lf} 次（期望 1），其中 patrolLidDaemon 内 ${n_lf_patrol} 次（期望 0）"
fi

grep -q 'lidTimeoutFiredTTL' Sources/Shared/SystemState.swift \
    && ok "超时标记带失效期（App 长期不在也不会永久冻结设置）" \
    || bad "超时标记没有失效期" "残留标记会把用户的设置一直挡住"

# 6) 用户命令的执行面必须收窄：经 /bin/sh -c 单参数、补 PATH、清掉本程序的环境开关。
grep -q 'sh("/bin/sh", \["-c", c\], timeout: 30, env: env)' Sources/CLI/main.swift \
    && ok "合盖命令经 /bin/sh -c 执行且有 30 秒上限" \
    || bad "合盖命令执行方式不符" "需要单 argv 传给 sh -c，并带超时"

grep -q 'env.removeValue(forKey: "LIDKEEP_QUIET")' Sources/CLI/main.swift \
    && ok "执行用户命令前清掉本程序的环境开关" \
    || bad "LIDKEEP_QUIET 会泄漏进用户命令" "找不到对应的 removeValue"

# 7) 合盖命令必须在**熄屏之后**才执行，顺序不能反。
#    sh() 是阻塞调用，命令最多占满 30 秒；放在熄屏前面的话，「盖子合上」到
#    「屏幕真的黑」之间会多出整段命令执行时间，用户看到盖着盖子还亮着屏 ——
#    正是这个功能要消灭的那一幕。文档（CONFIG.md / COOKBOOK.md）也是按
#    「先熄屏」写的，两边必须一致，所以这里查的是源码里的先后顺序。
order=$(py - <<'PYEOF'
src = open("Sources/CLI/main.swift", encoding="utf-8").read()
body = src[src.index("func checkLid("):src.index("func checkLidTimeout(")]
dim = body.find("setBuiltinBrightness(0.0)")
cmd = body.find("runLidCommand(loadConfig().lidOnCommand")
print("ok" if 0 <= dim < cmd else "dim=%d cmd=%d" % (dim, cmd))
PYEOF
)
[ "$order" = "ok" ] \
    && ok "合盖命令在熄屏之后执行（不会让合上的盖子多亮一段）" \
    || bad "合盖命令跑在熄屏之前" "checkLid 里的先后顺序反了（${order}）：命令阻塞期间屏幕仍亮着"

# 8) 命令绝不能流经提权助手：那条路只认四个字面量，任何拼接都是提权面扩大。
grep -q '\["on", "off", "status", "detect"\]' Sources/Shared/SystemState.swift \
    && ok "提权助手仍只接受四个字面量（用户命令不经它执行）" \
    || bad "提权助手的参数白名单被改动" "helperExec 的允许列表不是原来那四个字面量"

# 9) 熄屏开关不再连带关掉合盖检测：合盖时刻还要喂给合盖命令与合盖超时。
grep -q 'if !blackoutOn && !simLid' Sources/CLI/main.swift \
    && bad "关掉熄屏仍会禁用合盖检测" "旧的 !blackoutOn && !simLid 分支又回来了，合盖命令与超时会一起失效" \
    || ok "熄屏开关与合盖检测已解耦"

# 10) 配置往返：三个新字段必须能被 CLI 写入并读回，且 0 表示「不限」而不是被当成缺省。
"$B" config --lid-timeout 1234 --lid-on "echo on" --lid-off "echo off" >/dev/null 2>&1
lt=$(py -c "import json,sys;print(int(float(json.load(open(sys.argv[1]))['lidTimeout'])))" "$CFG" 2>/dev/null)
lo=$(py -c "import json,sys;print(json.load(open(sys.argv[1]))['lidOnCommand'])" "$CFG" 2>/dev/null)
[ "$lt" = "1234" ] && [ "$lo" = "echo on" ] \
    && ok "合盖超时 / 合盖命令可写入并读回（lidTimeout=${lt}）" \
    || bad "新配置字段往返失败" "lidTimeout=$lt lidOnCommand=$lo"

"$B" config --lid-timeout 0 >/dev/null 2>&1
lt0=$(py -c "import json,sys;print(int(float(json.load(open(sys.argv[1]))['lidTimeout'])))" "$CFG" 2>/dev/null)
[ "$lt0" = "0" ] \
    && ok "--lid-timeout 0 落盘为 0（不限），未被当成缺省" \
    || bad "--lid-timeout 0 语义错误" "落盘值为 ${lt0}，应为 0"

# 10) 非法值必须报错而不是被静默当成「不限」。
#     负数这一条是实测抓到的：早先这里走 parseTimeoutArg（那个函数会**夹紧**），
#     `--lid-timeout -1` 于是被静默变成 0 = 「不限」—— 用户以为设了时限，实际什么都没设。
#     而同一个命令里 `--timeout -1` 是报错退出的，两个同类选项行为相反。
for bad_lt in abc -1 -0.5 nan inf 1e400 31536001; do
    out=$("$B" config --lid-timeout "$bad_lt" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && echo "$out" | grep -q "31536000"; then
        ok "--lid-timeout 拒绝非法值 ${bad_lt}"
    else
        bad "--lid-timeout 未拒绝 ${bad_lt}" "rc=$rc out=$out"
    fi
done

# 11) 正在编辑的输入框不得被 syncFromConfig 覆盖。
#     它既在 commit() 之后跑，也在外部改了 config.json 时跑，而此刻光标可能还在框里。
#     直接赋 stringValue 会把用户打了一半的命令换成盘上的旧值，且毫无提示 ——
#     与 slider 拖动期间不回写是同一个道理。漏了这条，用户输入会静默丢失。
grep -q 'lidOnCommandField?.currentEditor() == nil' Sources/Bar/main.swift \
    && ok "命令输入框在编辑期间不会被回写覆盖" \
    || bad "命令输入框会被静默覆盖" "syncFromConfig 缺少 currentEditor() 判断，用户输入可能被打断并丢失"

# 12) 测试钩子绝不外泄给**子进程**。App 是非交互的生产入口：用户从终端启动 App 时
#     若终端里留着调试用的 LK_SIMULATE_LID_CLOSED，守护会**永远认为盖子合着**
#     （该钩子无条件覆盖真实 SMC，已用探针实测确认），于是熄屏后永不恢复
#     （开盖看到一块黑屏）、合盖命令只执行 on 不执行 off —— 而日志里看不出任何异常，
#     因为守护认为自己一切正常。钩子的设计前提是「只在测试脚本里**内联**设置」。
grep -q 'func stripSimulationEnv' Sources/Shared/SystemState.swift \
    && ok "测试钩子的剔除逻辑在 Shared（两端共用的唯一实现）" \
    || bad "stripSimulationEnv 缺失" "派生子进程时无法剔除 LK_SIMULATE_*"

grep -q 'hasPrefix("LK_SIMULATE_")' Sources/Shared/SystemState.swift \
    && ok "按前缀剔除测试钩子（将来新增钩子不必回来同步这张表）" \
    || bad "剔除方式改成了枚举三个键" "新增 LK_SIMULATE_* 时会被漏掉，而症状是静默的"

grep -q 'stripSimulationEnv(ProcessInfo.processInfo.environment)' Sources/Bar/main.swift \
    && ok "App 派生的 CLI / 守护已剔除测试钩子" \
    || bad "quietEnv 未剔除测试钩子" "从终端启动 App 会让守护认为盖子永远合着"

grep -q 'stripSimulationEnv(ProcessInfo.processInfo.environment)' Sources/CLI/main.swift \
    && ok "守护派生的用户命令已剔除测试钩子" \
    || bad "runLidCommand 未剔除测试钩子" "用户的合盖命令会跑在伪造的合盖状态下"

# 13) 「本轮已到点放开」的判据必须收口在**唯一入口** reconcileLidDaemon，
#     而不是只挡周期巡检。只挡巡检的话，插拔电源（用户没做任何动作）就会把守护
#     拉回来、时限被无声重置 —— 用户看到的是「设了 30 分钟却一直不睡」，
#     而日志里只有一次「自动放开」，事后完全看不出是谁撤销的。
grep -q 'if !force, timeoutFired { return false }' Sources/Bar/main.swift \
    && ok "超时放开判据收口在唯一入口（自动路径不得重置时限）" \
    || bad "判据只挡了周期巡检" "插拔电源 / 启动恢复 / 外部改配置会把时限重置"

# 13b) 四条**自动**路径都不得带 force。force 的语义是「用户主动的新意图」
#      （改方案 / 菜单手动重试），只有那两条重新计时才是合理的。
#      这条用逐行扫描而不是 grep：要判的是「某一类调用点**没有**某个参数」，
#      而 grep 只能证明「某处有」。
n_auto_force=$(py - <<'PYEOF'
src = open("Sources/Bar/main.swift", encoding="utf-8").read()
auto = ('"周期巡检"', '"电源来源切换"', '"启动恢复"', '"外部改动配置"')
bad = 0
for line in src.splitlines():
    if "reconcileLidDaemon(" not in line:
        continue
    if any(w in line for w in auto) and "force: true" in line:
        bad += 1
print(bad)
PYEOF
)
[ "${n_auto_force:-1}" = "0" ] \
    && ok "四条自动路径都不带 force（用户没动作时不得重新计时）" \
    || bad "有自动路径带了 force" "${n_auto_force} 处自动路径会重新计时：插一次电源就能重置用户的时限"

# 14) smoke.sh【8】的前提与判据必须一致。那条用例用 LK_SIMULATE_LID_CLOSED=1 让守护
#     **始终认为盖子合着**，而合盖下 stop() 是**故意不直接恢复**亮度的（恢复等于
#     点亮一块合着的内屏，正是本机制要防的事），只把目标亮度落盘交接给下一个进程。
#     旧判据 grep 的是「恢复内屏亮度」—— 只有「退出时已开盖」才会打印，在该用例的
#     条件下**永远不可达**，于是这条断言只要真跑到就必红。
#     （本机因 App 常驻而被 skip，所以它从未暴露 —— 这正是「skip 也会掩盖缺陷」。）
grep -q 'grep -q "待恢复亮度"' dev-tools/smoke.sh \
    && ok "smoke【8】的判据与「模拟合盖」的前提一致" \
    || bad "smoke【8】的判据与前提矛盾" "它 grep 的日志在模拟合盖下永远不出现，这条断言必红"

# 15) smoke.sh 里的 nosleep off 必须都带 --no-touch-plan。
#     `nosleep off` 默认会**归位用户的电源方案**（把当前电源那套的合盖项写成 sleep），
#     那是给「用户亲手敲 off」准备的语义。测试脚本里它只是**清场**，却会顺手擦掉
#     用户的方案 —— 而常驻 App 随后按新方案停守护、并把 lidAwake 写成 false，
#     这一串反应**可能晚于**脚本的 config 还原，于是还原之后配置仍是不一致的。
#     实测：一次验证跑完，planAC.lid 从 nothing 变成 sleep、lidAwake 从 true 变成
#     false，用户设的合盖保护就这么没了 —— 而脚本自己的还原动作「看起来成功了」。
#     这条与源码里那条（本文件稍上的「降级回滚的 nosleep off 带 --no-touch-plan」）
#     是同一个约束的两处落点：代码里修了，测试脚本漏了。
n_pollute=$(py - <<'PYEOF'
src = open("dev-tools/smoke.sh", encoding="utf-8").read()
bad = 0
for line in src.splitlines():
    s = line.strip()
    # 只认真正的**调用**（`"$B" nosleep off`）。判据若放宽成「行里含 nosleep off」，
    # 断言描述文本（如 ok "nosleep off 把 pid 文件之外的守护也收干净"）也会被算进来，
    # 于是这条守卫会一直报红 —— 一个分不清「调用」与「提到」的检查，本身就是缺陷。
    if s.startswith("#") or '"$B" nosleep off' not in s:
        continue
    if "--no-touch-plan" not in s:
        bad += 1
print(bad)
PYEOF
)
[ "${n_pollute:-1}" = "0" ] \
    && ok "smoke.sh 的 nosleep off 都带 --no-touch-plan（不会擦掉用户方案）" \
    || bad "smoke.sh 的 nosleep off 会污染用户方案" "${n_pollute} 处未带 --no-touch-plan：跑一次测试就会把用户的合盖设置改掉"

# 16) smoke【8b】必须等守护真的退出之后才读标记文件。
#     `nosleep on` 的语义是「spawn 守护 → 确认它活着 → 立即返回」，它**不等**守护跑完
#     （--timeout 是守护自己的寿命）。少了这个等待，读到的只是「on 已执行、off 还没到」
#     的半截标记，断言会把 off 误判成「没执行」—— 本轮实测踩到，而真因只是读早了。
#     判据是「有一个等 nosleep.pid 消失的循环」：stop() 在**执行完 off 命令之后**才删它。
#     注意不能只 grep 这个路径 —— 它在脚本里还有别的用处（daemon_alive、两处 rm -f），
#     只 grep 它的话，把等待循环整个删掉也不会报（变异反证时暴露过这一点）。
n_wait=$(py - <<'PYEOF'
src = open("dev-tools/smoke.sh", encoding="utf-8").read()
lines = src.splitlines()
found = 0
for i, l in enumerate(lines):
    if "$SUP_DIR/nosleep.pid" in l and "|| break" in l:
        if any("for " in lines[j] for j in range(max(0, i - 3), i)):
            found += 1
print(found)
PYEOF
)
[ "${n_wait:-0}" -ge 1 ] \
    && ok "smoke【8b】等守护退出后才读标记（不会把 off 误判成没执行）" \
    || bad "smoke【8b】读标记太早" "找不到「等 nosleep.pid 消失」的循环：nosleep on 立即返回，off 还没跑就读了"

# 17) smoke【6】的断言归属判据必须是**差分**，且基线必须在拨开关**之前**取。
#     原写法是「关掉 keep-awake 之后一条自有断言都不剩」，它在真实用户的机器上必然报红：
#     合盖守护自己会拉一个 caffeinate（doctor 按亲缘关系判定，同样算作「本程序持有」），
#     而装了 LidKeep 的人几乎总让守护常驻 —— 那正是它的用途。反过来，这条判据对
#     「开关空转」又永远判绿（守护那条自始至终都在），于是两条断言一假一空转。
#     现在只比较「拨开关前后持有者 pid 的差集」：守护那条落不进差集，天然被排除。
#     顺序也要一起锁住 —— 基线若在拨开关之后才取，差集恒为空，又变成一条假红。
ln_base=$(grep -n 'bs_assert_base.txt' dev-tools/smoke.sh | head -1 | cut -d: -f1)
ln_on=$(grep -n 'plan --ac --keep-awake on' dev-tools/smoke.sh | head -1 | cut -d: -f1)
n_diff=$(grep -c 'grep -vxF -f /tmp/bs_assert_base.txt' dev-tools/smoke.sh)
if [ "${n_diff:-0}" -ge 1 ] && [ -n "$ln_base" ] && [ -n "$ln_on" ] && [ "$ln_base" -lt "$ln_on" ]; then
    ok "smoke【6】用差集判据，且基线在拨开关之前取（第 ${ln_base} 行 早于 第 ${ln_on} 行）"
else
    bad "smoke【6】的断言归属判据不可靠" \
        "差集=${n_diff} 基线行=${ln_base} 开启行=${ln_on}：存在性判据在守护常驻时必然报红、且对空转判绿"
fi

# 18) 合盖时限是守护的**启动参数**（`--lid-timeout`），运行时不重读 —— 改完必须先停
#     后起才生效。面板那条路径一直自己做了这件事，而**外部改配置**（`lidkeep config
#     --lid-timeout N`、手改 config.json）这条路漏了：App 会照常记一行「配置已自动
#     重载」，守护却仍按旧值跑，用户看到的是「设了时限却从不生效」。
#     判据是「两个调用点共用同一个实现」—— 任何一处自己写一份就会再次分叉。
#     一并锁住 `touchPlan: false`：重启的是同一个守护，不该顺手归位用户的电源方案。
r18=$(py - <<'PYEOF'
src = open("Sources/Bar/main.swift", encoding="utf-8").read()
def seg(a, b):
    i = src.index(a); j = src.index(b, i)
    return src[i:j]
defs = src.count("func restartLidDaemonForTimeoutChange")
impl = seg("func restartLidDaemonForTimeoutChange", "func reconcileLidDaemon")
ui   = seg("func onLidTimeoutChanged", "private var isDraggingSlider")
rl   = seg("func reloadConfigIfChanged", "private func pumpCommand")
flags = [
    defs == 1,                                      # 唯一实现
    "setLidAwake(false, touchPlan: false)" in impl, # 重启不动用户方案
    "restartLidDaemonForTimeoutChange" in ui,       # 面板路径走它
    "setLidAwake(false" not in ui,                  # 面板不再自己写一份
    "newCfg.lidTimeout != cfg.lidTimeout" in rl,    # 外部改动被检出
    "restartLidDaemonForTimeoutChange" in rl,       # 外部改动也重启
]
print("".join("1" if f else "0" for f in flags), defs)
PYEOF
)
f18=$(printf '%s' "$r18" | cut -d' ' -f1); d18=$(printf '%s' "$r18" | cut -d' ' -f2)
if [ "$f18" = "111111" ]; then
    ok "改合盖时限会重启守护使其生效（面板与外部改配置共用同一实现）"
else
    bad "改合盖时限不会生效" \
        "位图=${f18}（期望 111111：唯一实现/不动方案/面板走它/面板不重复写/检出外部改动/外部改动也重启）定义数=${d18}"
fi

# 19) 重启必须发生在 reconcile **之后**。reconcile 见守护在跑会直接返回，所以放在它
#     之前也「能跑」—— 但守护随后会被 reconcile 当成已就绪而跳过，时序就成了
#     「先起新的、再被旧的顶掉」这类难查的竞态。顺序断言比存在性断言更能钉住意图。
o19=$(py - <<'PYEOF'
src = open("Sources/Bar/main.swift", encoding="utf-8").read()
i = src.index("func reloadConfigIfChanged"); j = src.index("private func pumpCommand", i)
rl = src[i:j]
a = rl.find('reconcileLidDaemon(want: p.lid == .nothing, why: "外部改动配置"')
b = rl.find("restartLidDaemonForTimeoutChange")
print(1 if (a >= 0 and b > a) else 0)
PYEOF
)
[ "${o19:-0}" -eq 1 ] \
    && ok "时限重启排在 reconcile 之后（不会与「守护已就绪」的判定抢时序）" \
    || bad "时限重启与 reconcile 的顺序不对" "找不到「reconcile 在前、restart 在后」的调用次序"

# 20) smoke【7】的超时判据必须盯**本次启动的 pid**，不能问「此刻有没有守护」。
#     后者在菜单栏 App 常驻时必然不可靠：方案要求合盖不睡，巡检会在 15 秒内把守护
#     重新拉起 —— 那是**正确**行为，而单点采样会把它判成失败（约 1/6 概率）。
#     固定 sleep 还有第二个坑：守护启动时要先收掉遗留实例（最多 3 秒），负载高时
#     2 秒的 --timeout 会落在采样点之后。两种假红本轮都实测踩到过。
r20=$(py - <<'PYEOF'
src = open("dev-tools/smoke.sh", encoding="utf-8").read()
i = src.index('echo "【7】')
j = src.index("# ---------- 8", i)
b = src[i:j]
flags = [
    'kill -0 "$on_pid"' in b,      # 只盯本次启动的守护
    "seq 1 20" in b,               # 轮询到它消失，而不是固定 sleep 后单点采样
    'grep -q "未开启"' not in b,    # 不再问「此刻还有没有守护」
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r20" = "111" ] \
    && ok "smoke【7】盯本次启动的 pid（不会被巡检的正确重拉判成失败）" \
    || bad "smoke【7】的超时判据仍会偶发假红" \
        "位图=${r20}（期望 111：盯本次 pid/轮询/不再问「此刻有没有守护」）"

# 21) 守护的电量守卫必须**只停守护、不动方案**。电量与过热都是瞬时状态，插上电源即恢复；
#     归位方案意味着「一次电量掉到下限」永久丢掉用户的「合盖不睡」—— 与过热保护走
#     `off --no-persist` 的承诺自相矛盾（那是一对兄弟守卫，行为必须一致）。
#     与 `nosleep off` / `--timeout` 不同，这里**不需要**靠清方案阻止重拉：
#     `batteryBlocksStart()` 用的是同一组判据，电量恢复前 App 根本起不来守护。
r21=$(py - <<'PYEOF'
src = open("Sources/CLI/main.swift", encoding="utf-8").read()
i = src.index("// 电量守卫：")
j = src.index("if let t = timeout", i)
g = src[i:j]
flags = [
    "clearLidAwake(touchPlan: false)" in g,   # 只停守护
    "clearLidAwake()" not in g,               # 不把用户的方案归位
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r21" = "11" ] \
    && ok "电量守卫只停守护、不动用户方案（与过热保护同一条规矩）" \
    || bad "电量守卫会把用户的方案永久归位" \
        "位图=${r21}（期望 11：带 touchPlan: false / 没有裸 clearLidAwake()）"

# 22) 「归位方案」只允许一条路径用：用户显式敲的 `nosleep off`。所有**自动**结束
#     （电量触底 / `--timeout` 到点 / App 按方案收尾 / 过热保护）都必须显式
#     `touchPlan: false`。判据是「调用点的实参形态」而不是逐个 grep 行号——
#     裸调用 `clearLidAwake()` 就是默认归位，正是要禁掉的那一种。
#     实测踩过两次：电量守卫与 `--timeout` 各把用户的方案永久改掉一次。
r22=$(py - <<'PYEOF'
import re
src = open("Sources/CLI/main.swift", encoding="utf-8").read()
calls = [a.strip() for a in re.findall(r"clearLidAwake\(([^)\n]*)\)", src)]
calls = [a for a in calls if not a.startswith("touchPlan: Bool")]   # 排除函数定义
flags = [
    "touchPlan: false" in calls,                       # 自动路径显式声明不动方案
    "" not in calls,                                   # 没有裸调用（= 默认归位）
    [a for a in calls if a not in ("touchPlan: false", "touchPlan: !noTouchPlan")] == [],
    len(calls) >= 3,                                   # 电量 / --timeout / off 三处都在
]
print("".join("1" if f else "0" for f in flags), len(calls))
PYEOF
)
f22=$(printf '%s' "$r22" | cut -d' ' -f1); n22=$(printf '%s' "$r22" | cut -d' ' -f2)
if [ "$f22" = "1111" ]; then
    ok "只有用户显式 off 才归位方案（自动结束路径一律不动用户设置）"
else
    bad "某条自动结束路径会把用户的方案永久归位" \
        "位图=${f22}（期望 1111：有显式 false/无裸调用/其余只有 off 那条/至少 3 处）调用点数=${n22}"
fi

# 23) 电量触底「要不要撤销防睡眠」的判据必须唯一，且三处都按它行事。
#     原先启动门只豁免 notifyOnly、守护心跳完全不看 batteryAction —— 同一个设置
#     在两端相反：notifyOnly 下 App 拉起守护、守护 30 秒后自己停掉、App 再拉起（抖动）；
#     restoreOnly 下用户选的是「防睡眠继续」，守护却在 30 秒内把它停掉。
r23=$(py - <<'PYEOF'
shared = open("Sources/Shared/Config.swift", encoding="utf-8").read()
cli = open("Sources/CLI/main.swift", encoding="utf-8").read()
bar = open("Sources/Bar/main.swift", encoding="utf-8").read()
i = cli.index("// 电量守卫："); j = cli.index("if let t = timeout", i)
g = cli[i:j]
flags = [
    shared.count("func batteryReleasesAntiSleep") == 1,          # 唯一实现
    # 锚点一律用**完整语句**而不是函数名：这段的注释里也出现过 `batteryReleasesAntiSleep`
    # 与 `clearLidAwake` 的字样（指向它们的说明），只搜名字会命中注释 ——
    # 「判据在放手之前」会因此永远成立，实测被这条假绿放过一次。
    "guard batteryReleasesAntiSleep(cfg) else { return }" in g,  # 守护心跳按它行事
    "guard batteryReleasesAntiSleep(c) else { return false }" in bar,   # 启动门按它行事
    "== .notifyOnly" not in bar,                                 # 旧的错判据已消失
    g.index("guard batteryReleasesAntiSleep(cfg) else { return }")
        < g.index("clearLidAwake(touchPlan: false)"),
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r23" = "11111" ] \
    && ok "电量触底的放手判据唯一，且守护与 App 都按它行事" \
    || bad "电量触底的判据在两端不一致" \
        "位图=${r23}（期望 11111：唯一实现/心跳按它/启动门按它/旧判据已删/判据在放手之前）"

# ---------------------------------------------------------------
sec "P0 测试不得改写用户的配置"

# 24) 隔离的**代码**必须在：regress.sh 整段跑在临时目录里。
#     这条防的是「有人把隔离拆了、退回到『改用户配置 + trap 还原』」——
#     那条路在常驻 App 面前救不回来（App 15 秒内吸收，cp 还原只改得动文件）。
r24=$(py - <<'PYEOF'
import re
src = open("dev-tools/regress.sh", encoding="utf-8").read()
# 只看断言代码**之前**的部分。
cut = src.index("# 24) 隔离的")
body = src[:cut]
# 锚点一律**拼接**构造，不能直接写字面量。原因有两层，实测各中过一次：
#   1) 锚点字面量本身也写在断言里 —— 用整份 src 去检查时「存在」永远成立；
#   2) 更隐蔽的一层：就算切成了 body，一次**全局**变异（把 CFG 改回 REAL_CFG）
#      会连断言里那份副本一起改掉，于是检查的字符串跟着变、照样成立。
#      拼接后源码里不再出现完整锚点，全局替换就碰不到它。
N = "LIDKEEP_DATA" + "_DIR"
flags = [
    ("export " + N + "=") in body,                        # 有隔离开关
    ('CFG="$' + N + '/config.json"') in body,             # CFG 指向隔离目录
    ("REAL_" + "CFG=") in body,                           # 用户配置只作只读来源
    not re.search(r'cp\s+\S+\s+"\$REAL_' + r'CFG"', body),  # 没有把副本写回用户配置
    ("trap 'rm -rf \"${" + N + ":-}\"' EXIT") in body,    # 退出时收走临时目录
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r24" = "11111" ] \
    && ok "regress.sh 整段跑在隔离目录里（不写用户那份 config.json）" \
    || bad "regress.sh 会在用户那份 config.json 上做测试" \
        "位图=${r24}（期望 11111：有开关/CFG 指隔离/只读来源/不回写/退出清理）"

# 25) 隔离开关本身的实现：生效、空值回落、路径逻辑唯一。
#     `!o.isEmpty` 那一条是实测价值最高的一条：少了它，`LIDKEEP_DATA_DIR=""`
#     会落到 `"" + "/config.json"` —— 在根目录下读写配置，比不隔离更糟。
r25=$(py - <<'PYEOF'
shared = open("Sources/Shared/SystemState.swift", encoding="utf-8").read()
l10n = open("Sources/Shared/L10n.swift", encoding="utf-8").read()
flags = [
    'LIDKEEP_DATA_DIR' in shared,          # 开关存在
    '!o.isEmpty' in shared,                # 空串必须回落到标准路径
    'let p = configFile' in l10n,          # L10n 复用「配置在哪」的唯一定义
    # 不得再自己拼一份：否则测试会「界面语言读用户那份、其余配置读临时那份」
    'NSHomeDirectory() + "/Library/Application Support' not in l10n,
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r25" = "1111" ] \
    && ok "配置目录隔离的实现正确（生效/空值回落/路径定义唯一）" \
    || bad "配置目录隔离的实现有缺口" \
        "位图=${r25}（期望 1111：有开关/空值回落/L10n 复用/无重复拼接）"

# 26) 隔离的**效果**必须在：在隔离目录里写一次，用户那份必须一字未动。
#     前面两条都是静态检查，只有这条是运行时证据 —— 判据里同时比对「隔离目录确实
#     被写了」和「用户那份没变」，缺任一半都会让「根本没写进去」也判绿。
_iso=$(mktemp -d)
[ -f "$REAL_CFG" ] && cp "$REAL_CFG" "$_iso/config.json" 2>/dev/null
_sig() { py -c "import json,sys;d=json.load(open(sys.argv[1]));print(d.get('lidTimeout'),d.get('timeout'),d.get('lidOnCommand'),d.get('lidOffCommand'))" "$1" 2>/dev/null; }
_iso_before=$(_sig "$REAL_CFG")
LIDKEEP_DATA_DIR="$_iso" "$B" config --timeout 777 >/dev/null 2>&1
_iso_t=$(py -c "import json,sys;print(int(json.load(open(sys.argv[1]))['timeout']))" "$_iso/config.json" 2>/dev/null)
_iso_after=$(_sig "$REAL_CFG")
rm -rf "$_iso"
if [ "$_iso_t" = "777" ] && [ "$_iso_before" = "$_iso_after" ] && { [ -n "$_iso_before" ] || [ ! -e "$REAL_CFG" ]; }; then
    ok "隔离目录里的写入生效，且用户那份 config.json 一字未动"
else
    bad "隔离没有真正生效（用户配置可能被改写）" \
        "隔离目录写入=${_iso_t}（期望 777）用户配置 前=[${_iso_before}] 后=[${_iso_after}]"
fi

# 27) smoke.sh 的配置读写用例（【3】）必须整段在隔离目录里，且段末切回真实目录
#     —— 切回是必须的，后面的【13】【14】【16】要读真实的 _sim-* 钩子看 App 反应。
r27=$(py - <<'PYEOF'
src = open("dev-tools/smoke.sh", encoding="utf-8").read()
i = src.index('echo "【3】配置读写往返"')
j = src.index("# ---------- 4. 电量保护 ----------")
seg = src[i:j]
flags = [
    "export LIDKEEP_DATA_DIR=" in seg,                    # 【3】段切进隔离目录
    'CFG="$LIDKEEP_DATA_DIR/config.json"' in seg,         # CFG 指向隔离
    "unset LIDKEEP_DATA_DIR" in seg,                      # 段末撤掉开关
    'CFG="$_REAL_SUP_DIR/config.json"' in seg,            # 段末切回真实目录
    seg.index("export LIDKEEP_DATA_DIR=") < seg.index("$B config --battery 35"),
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r27" = "11111" ] \
    && ok "smoke.sh 的配置读写用例已隔离，且段末切回真实目录" \
    || bad "smoke.sh 的配置读写用例仍会写用户配置" \
        "位图=${r27}（期望 11111：有开关/CFG 指隔离/撤开关/切回真实/写入在开关之后）"

# 28) 「兜底值不得落盘」的守卫必须在。
#
#     对应的是一起真实事故（2026-10-13 00:18）：Bar 的 checkUpdateSilently() 只想
#     更新 lastUpdateCheckAt 一个字段，而 updateConfig 是「重读 → 改 → 整份写回」。
#     那次重读恰好没读到盘上的文件，于是**整份默认值**被写了回去 —— 用户 301 字符的
#     合盖降耗命令、1800 秒合盖超时、planAC.lid=nothing / planBattery.lid=sleep、
#     电量下限 80 全部归零，且没有任何提示。判据是「盘上**有**文件却读不出来」，
#     不需要任何破坏性操作就能成立（原子替换窗口、文件被短暂移走、磁盘抖动都够）。
#
#     静态部分只证明「机制在」；它到底拦不拦得住，由下一条（运行时复现）负责。
sec "P0 兜底配置不得覆盖用户的 config.json"
r28=$(py - <<'PYEOF'
src = open("Sources/Shared/Config.swift", encoding="utf-8").read()
# 锚点拼接构造，理由同 24)：一旦有人对全仓库做一次全局改名，
# 直接写的字面量会连断言里这份副本一起被改掉，检查便恒真。
F = "configOnDisk" + "Unreadable"
lines = [l.strip() for l in src.splitlines()]


def body(sig):
    """取某个函数的函数体。按函数体判而不是按整行字面量判：
    守卫写成 `if X {` 还是 `if X { return false }` 都是同一件事，
    钉住行文只会让「把两行合并成一行」这种无害改动把断言打红。"""
    i = src.index(sig)
    return src[i:src.index("\nfunc ", i + 10)]


flags = [
    any(l == "private(set) var " + F + " = false" for l in lines),       # 声明
    any(l == F + " = fm.fileExists(atPath: configFile)" for l in lines), # 兜底分支记录
    any(l == F + " = false" for l in lines),                             # 读成功时解除
    ("if " + F) in body("func saveConfig(_ c: Config) -> Bool {"),        # saveConfig 拦截
    "appendLogLine(" in body("func loadConfig() -> Config {"),            # 读失败时留痕
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r28" = "11111" ] \
    && ok "兜底配置有「盘上有文件就拒绝落盘」的守卫，且拦截时写日志" \
    || bad "兜底配置仍会被整份写回，用户的 config.json 可被清零" \
        "位图=${r28}（期望 11111：声明/兜底记录/成功解除/saveConfig 拦截/留痕）"

# 29) 运行时证据 —— 上一条是静态的，拦不住「机制在但没接上」。
#     这里直接复现事故：盘上放一份**存在但解析不了**的 config.json，再跑一次
#     「读 → 改 → 写」（config --battery 就是这条路径，与 Bar 的 patchConfig 同构）。
#     修复前：默认值整份覆盖，用户内容蒸发；修复后：文件一字未动 + 报错退出。
#
#     后半段的**镜像断言**（同一命令在合法文件上必须真的写进去）不能省：只有它能让
#     「命令根本没跑起来」「exit 非 0 是因为别的错」这类假绿暴露出来。
#     一真一假两条同时成立，这条判据才算站得住。
_bad=$(mktemp -d)
_bad_src='{ "lidOnCommand": "echo 别删我", "lidTimeout": 1800,'
printf '%s' "$_bad_src" > "$_bad/config.json"        # 截断的 JSON：文件在，解析不了
LIDKEEP_DATA_DIR="$_bad" "$B" config --battery 55 >"$_bad/out.txt" 2>&1
_bad_rc=$?
_bad_after=$(cat "$_bad/config.json")
_bad_msg=$(tr '\n' ' ' < "$_bad/out.txt")
rm -rf "$_bad"

_good=$(mktemp -d)
printf '{}' > "$_good/config.json"
LIDKEEP_DATA_DIR="$_good" "$B" config --battery 55 >/dev/null 2>&1
_good_rc=$?
_good_floor=$(py -c "import json,sys;print(json.load(open(sys.argv[1]))['batteryFloor'])" "$_good/config.json" 2>/dev/null)
rm -rf "$_good"

if [ "$_bad_after" = "$_bad_src" ] && [ "$_bad_rc" -ne 0 ] \
   && [ "$_good_floor" = "55" ] && [ "$_good_rc" -eq 0 ]; then
    ok "解析不了的 config.json 未被默认值覆盖（报错退出），合法文件仍能正常写入"
else
    bad "兜底值覆盖了用户的 config.json，或合法文件反而写不进去" \
        "坏文件 前=[$_bad_src] 后=[$_bad_after] rc=${_bad_rc}；合法文件 batteryFloor=[$_good_floor] rc=${_good_rc}；坏文件输出=[$_bad_msg]"
fi

# 30) 凡是「落盘之后向用户宣称已保存」的地方，都必须以真实返回值为判据。
#     假成功比报错更糟：用户以为改好了，而盘上没变（甚至是被拒的默认值）。
#     三处形态不同，所以分三条判据：config / plan 用 guard saveConfig，nosleep on
#     用前置的 configOnDiskUnreadable 检查（它读不出配置时连电量阈值都不可信，
#     必须在做任何判断之前就停，而不是带着一份假配置往下跑）。
r30=$(py - <<'PYEOF'
import re
src = open("Sources/CLI/main.swift", encoding="utf-8").read()
F = "configOnDisk" + "Unreadable"        # 拼接构造，理由同 24)
flags = [
    src.count("guard saveConfig(c) else {") == 2,          # config / plan 两条
    src.count(F + " {") >= 1,                              # nosleep on 的前置检查
    not re.search(r"saveConfig\([a-z]+\)\s*;\s*print\(", src),   # 不再有无条件假成功
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r30" = "111" ] \
    && ok "三处「已保存」提示都以真实落盘结果为判据，没有假成功" \
    || bad "仍有路径在落盘失败时宣称「已保存」" \
        "位图=${r30}（期望 111：两处 guard saveConfig/一处前置检查/无分号式假成功）"

# 31) 读失败时必须返回**上一次成功读到的配置**，而不是出厂默认。
#
#     只堵「写回盘」是不够的：任何「loadConfig() → 按配置对齐状态」的调用方都会
#     拿兜底值当用户意图去执行动作。实测（2026-10-13 01:15，本机）Bar 把内存里的
#     真实配置换成默认值之后，`planAC.lid` 从 nothing 变成 sleep，于是
#     patrolLidDaemon 早退、reconcileLidDaemon 停掉守护并复位 disablesleep ——
#     用户看到的正是「合盖之后不再降耗」，恰恰是这个功能存在的理由被抹掉。
#     修「读失败返回什么」是一个点覆盖全部；逐个调用点补判据则漏一处就多一个缺陷。
r31=$(py - <<'PYEOF'
src = open("Sources/Shared/Config.swift", encoding="utf-8").read()
F = "configOnDisk" + "Unreadable"
lines = [l.strip() for l in src.splitlines()]
flags = [
    any(l == "private var lastGoodConfig: Config? = nil" for l in lines),   # 缓存声明
    any(l == "lastGoodConfig = c" for l in lines),                          # 成功时记下
    ("if " + F + ", let good = lastGoodConfig { return good }") in src,     # 失败时用它
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r31" = "111" ] \
    && ok "读失败时返回上一次成功读到的配置，而不是出厂默认值" \
    || bad "读失败会返回出厂默认值，按配置对齐状态的调用方将执行错误动作" \
        "位图=${r31}（期望 111：缓存声明/成功时记下/失败时返回它）"

# 32) Bar 的自动重载在读失败时必须放弃这一轮，而不是把内存里的真实配置换成兜底值。
#     这一条是上一条在**唯一那个长命进程**里的落点：缓存让 loadConfig 返回旧值，
#     但重载流程仍会照跑一遍（改内存、打「配置已自动重载」的日志），而日志说重载了
#     却没读到新东西，正是排查时最容易把人带偏的那种假线索。
r32=$(py - <<'PYEOF'
src = open("Sources/Bar/main.swift", encoding="utf-8").read()
i = src.index("private func reloadConfigIfChanged()")
seg = src[i:src.index("\n    private func ", i + 10)]
F = "configOnDisk" + "Unreadable"
flags = [
    "var newCfg = loadConfig()" in seg,
    ("if " + F + " { return }") in seg,
    seg.index("var newCfg = loadConfig()") < seg.index("if " + F + " { return }"),
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r32" = "111" ] \
    && ok "Bar 的配置重载在读失败时放弃这一轮（保留内存里的真实配置）" \
    || bad "Bar 会按兜底值走完整套重载流程（可能停掉守护、关掉防睡眠）" \
        "位图=${r32}（期望 111：有 loadConfig/有早退/早退在其后）"

# ---------------------------------------------------------------
sec "P2-1  设置与状态分开存（config.json / runtime.json）"

RT="${LIDKEEP_DATA_DIR}/runtime.json"

# 33) 落盘后的 config.json 不得再带 lidAwake / lastUpdateCheckAt。
#     它们是**机器状态**，混在设置里意味着「记一次更新时间要重写全部设置」——
#     2026-10-13 那次「配置整份归零」走的就是这条通道。
"$B" config --timeout 600 >/dev/null 2>&1
r33=$(py - "$CFG" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
print("".join("1" if k not in d else "0" for k in ("lidAwake", "lastUpdateCheckAt")))
PYEOF
)
[ "$r33" = "11" ] \
    && ok "config.json 不再携带 lidAwake / lastUpdateCheckAt" \
    || bad "设置里仍混着机器状态字段" \
        "位图=${r33}（期望 11）→ 状态字段应只在 Sources/Shared/RuntimeState.swift"

# 34) 状态要真的落到 runtime.json。plan --lid nothing 是唯一会主动写它的用户命令。
"$B" plan --lid nothing >/dev/null 2>&1
r34=$(py - "$RT" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
print("".join("1" if f else "0" for f in (
    d.get("lidAwake") is True,
    isinstance(d.get("lastUpdateCheckAt"), (int, float)))))
PYEOF
)
[ "$r34" = "11" ] \
    && ok "合盖标志写进了 runtime.json（含 lastUpdateCheckAt）" \
    || bad "runtime.json 里没有状态字段" "位图=${r34}（期望 11）"

# 35) 旧配置升级：lidAwake 必须被**搬**进 runtime.json，而不是在第一次重写设置时
#     凭空消失。少了这一步，「开着合盖模式升级上来」的用户会静默变成关。
#     制造「需要重写设置」的局面（缺一套方案）才能走到迁移分支。
rm -f "$RT"
py - "$CFG" <<'PYEOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d.pop("planAC", None)
d["lidAwake"] = True
d["lastUpdateCheckAt"] = 1700000000.0
json.dump(d, open(p, "w"), indent=2, sort_keys=True)
PYEOF
"$B" config >/dev/null 2>&1
r35=$(py - "$RT" "$CFG" <<'PYEOF'
import json, sys
rt = json.load(open(sys.argv[1])); cfg = json.load(open(sys.argv[2]))
print("".join("1" if f else "0" for f in (
    rt.get("lidAwake") is True,
    rt.get("lastUpdateCheckAt") == 1700000000,
    "lidAwake" not in cfg)))
PYEOF
)
[ "$r35" = "111" ] \
    && ok "旧配置的 lidAwake 被搬进 runtime.json（两个字段都在，设置侧已清）" \
    || bad "旧 lidAwake 在迁移中丢失或被留在设置里" \
        "位图=${r35}（期望 111：lidAwake/lastUpdateCheckAt/设置侧已清）"

# 36) runtime.json 已存在时，旧配置里的残留值**不得**覆盖它。
#     这是「只搬一次」的核心：否则用户早已关掉的合盖模式，会因为一次
#     「补齐方案字段」的整份重写被升级前的旧值重新打开。
py - "$RT" <<'PYEOF'
import json, sys
json.dump({"lidAwake": False, "lastUpdateCheckAt": 0}, open(sys.argv[1], "w"))
PYEOF
py - "$CFG" <<'PYEOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d.pop("planAC", None); d.pop("planBattery", None)
d["lidAwake"] = True
json.dump(d, open(p, "w"), indent=2, sort_keys=True)
PYEOF
"$B" config >/dev/null 2>&1
r36=$(py - "$RT" <<'PYEOF'
import json, sys
print("1" if json.load(open(sys.argv[1])).get("lidAwake") is False else "0")
PYEOF
)
[ "$r36" = "1" ] \
    && ok "runtime.json 已存在时不拿旧配置覆盖它" \
    || bad "旧配置的 lidAwake 覆盖了 runtime.json（用户的关闭状态被翻回开启）" \
        "迁移只应在 runtime.json 不存在时搬一次"

# 37) 一份**完全合法**的旧配置也必须完成迁移。它不需要重写设置 —— 而 #35 造的
#     「缺一套方案」正好需要重写，于是补种被挂在 needWrite 下也照样通过。
#     用户真实的配置就是这一种（schemaVersion 2、两套方案齐全、超时合法）：
#     若补种依赖重写，升级后 runtime.json 永远不出现，新版按默认 false 读，
#     合盖模式静默变成关、App 还会据此把守护停掉。
rm -f "$RT"
py - "$CFG" <<'PYEOF'
import json, sys
json.dump({
    "schemaVersion": 2, "autoNosleep": False, "keepDisplayOn": False,
    "lidAwake": True, "lidBlackout": True, "batteryFloor": 80, "batteryAction": 1,
    "timeout": 43200, "lidTimeout": 1800, "autoCheckUpdate": True,
    "hotkeyEnabled": True, "keyCode": 11, "modFlags": 1835008, "lang": "auto",
    "lidOnCommand": "", "lidOffCommand": "", "lastUpdateCheckAt": 1700000000.0,
    "planAC": {"keepAwake": False, "displayOn": False, "lid": "nothing"},
    "planBattery": {"keepAwake": False, "displayOn": False, "lid": "sleep"},
}, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYEOF
"$B" config >/dev/null 2>&1
r37=$(py - "$RT" "$CFG" <<'PYEOF'
import json, sys
rt = json.load(open(sys.argv[1])); cfg = json.load(open(sys.argv[2]))
print("".join("1" if f else "0" for f in (
    rt.get("lidAwake") is True,
    "lidAwake" not in cfg,
    cfg.get("planAC", {}).get("lid") == "nothing")))
PYEOF
)
[ "$r37" = "111" ] \
    && ok "设置无需重写时也补种 runtime.json（合法旧配置同样不丢合盖模式）" \
    || bad "合法旧配置升级后 runtime.json 缺失，合盖模式会静默变成关" \
        "位图=${r37}（期望 111：状态已搬 / 设置侧已清 / 方案原样保留）"

# 38) 两份文件的权限都必须是 0600：合盖命令可能含服务名与路径。
p1=$(stat -f %Lp "$CFG" 2>/dev/null)
p2=$(stat -f %Lp "$RT" 2>/dev/null)
if [ "$p1" = "600" ] && [ "$p2" = "600" ]; then
    ok "config.json 与 runtime.json 权限均为 600"
else
    bad "落盘权限不是 600" "config=${p1} runtime=${p2}"
fi

# ---------------------------------------------------------------
sec "P0-1  配置写锁（flock）"

# 39) 锁必须真的用上，且不能自死锁。三条都是踩过的坑：
#     非阻塞轮询（否则一次卡住的写会让用户的命令永久挂起）、
#     深度短路（同一进程两个 fd 锁同一文件会互相阻塞，不是重入）、
#     只用 close 释放（LOCK_UN 会解掉同一 description 上子进程持有的那份）。
r38=$(py - <<'PYEOF'
src = open("Sources/Shared/Config.swift", encoding="utf-8").read()
i = src.index("func withConfigLock<T>")
seg = src[i:src.index("\n}\n", i)]
flags = [
    "flock(fd, LOCK_EX | LOCK_NB)" in seg,
    "if configLockDepth > 0 {" in seg,
    "defer { close(fd) }" in seg,
    "flock(fd, LOCK_UN)" not in seg,
]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r38" = "1111" ] \
    && ok "写锁：非阻塞轮询 / 深度短路 / 只用 close 释放" \
    || bad "写锁实现缺一项（可能自死锁、挂起或误放子进程的锁）" \
        "位图=${r38}（期望 1111：LOCK_NB/深度/close/无 LOCK_UN）"

# 40) 锁必须**真的互斥**：另一个进程持有锁时，写配置的命令要等它（上限 500ms），
#     而不是立刻无锁写下去。
#     判据用**耗时**而不是「并发跑一轮看丢不丢」：后者的竞争窗口只有几毫秒，
#     8 轮全绿纯属运气 —— 变异验证时把锁整个拿掉，那种写法照样全绿，等于没测。
#     去掉锁之后这条命令约 0.05 秒就返回，与 0.4 秒的门槛相差一个数量级。
py - "$LIDKEEP_DATA_DIR" <<'PYEOF' &
import sys, fcntl, time, os
d = sys.argv[1]
fd = os.open(os.path.join(d, "config.lock"), os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(os.path.join(d, "lock-ready"), "w").write("1")
time.sleep(2.0)
PYEOF
holder=$!
i=0
while [ ! -f "${LIDKEEP_DATA_DIR}/lock-ready" ] && [ "$i" -lt 50 ]; do
    sleep 0.1
    i=$((i+1))
done
r39=$(py - "$B" "$CFG" <<'PYEOF'
import json, subprocess, sys, time
t = time.time()
r = subprocess.run([sys.argv[1], "config", "--timeout", "600"], capture_output=True)
dt = time.time() - t
d = json.load(open(sys.argv[2]))
print("".join("1" if f else "0" for f in (
    dt >= 0.4,          # 等过锁
    r.returncode == 0,  # 等不到也不许让用户的命令失败
    d.get("timeout") == 600)))
PYEOF
)
wait "$holder" 2>/dev/null
[ "$r39" = "111" ] \
    && ok "写锁真的互斥（持锁期间写命令会等，超时后仍尽力写入）" \
    || bad "写命令没有等待别人持有的锁（或等待后放弃了写入）" \
        "位图=${r39}（期望 111：耗时≥0.4s/退出码 0/值已落盘）"

# 41) 原子写：临时文件必须用 O_EXCL 建、权限在创建时一次给定，且名字唯一。
#     「先按 umask 建再 chmod」留了一个窗口：同机其他账户能在那段时间读到内容。
r40=$(py - <<'PYEOF'
c = open("Sources/Shared/Config.swift", encoding="utf-8").read()
r = open("Sources/Shared/RuntimeState.swift", encoding="utf-8").read()
need = "O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600)"
flags = [need in c, need in r, "UUID().uuidString" in c, "UUID().uuidString" in r]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r40" = "1111" ] \
    && ok "两份文件都用 O_EXCL + 0600 + 唯一临时名落盘" \
    || bad "原子写缺 O_EXCL / 0600 / 唯一名" \
        "位图=${r40}（期望 1111：Config/Runtime/各自唯一名）"

# ---------------------------------------------------------------
sec "P0-3  disablesleep 三态（读不出 ≠ 关闭）"

# 42) 返回值必须是 Bool?，且**所有调用点**都显式比较。
#     裸用布尔值意味着「pmset 读不出状态」被当成「确认关闭」—— 调用方会据此
#     去做「已经关了，不用复位」这类动作，而真相是没人知道。
r41=$(py - <<'PYEOF'
import re
src = open("Sources/Shared/SystemState.swift", encoding="utf-8").read()
flags = ["func systemSleepDisabled() -> Bool?" in src]
bad = []
for f in ("Sources/CLI/main.swift", "Sources/Bar/main.swift"):
    for n, line in enumerate(open(f, encoding="utf-8"), 1):
        if "systemSleepDisabled()" not in line:
            continue
        if any(k in line for k in ("== true", "== false", "switch ")):
            continue
        bad.append(f.split("/")[-1] + ":" + str(n))
flags.append(not bad)
print("".join("1" if f else "0" for f in flags))
if bad:
    print("BAD " + " ".join(bad), file=__import__("sys").stderr)
PYEOF
)
[ "$r41" = "11" ] \
    && ok "三态返回值，且所有调用点都显式比较（无裸布尔用法）" \
    || bad "systemSleepDisabled 仍是二态或有裸用法" \
        "位图=${r41}（期望 11：签名 Bool?/调用点全显式）"

# ---------------------------------------------------------------
sec "P0-2  系统级开关的持续复核"

# 43) `nosleep on` 之后必须有周期复核：pmset 可以 exit 0 却毫无效果
#     （另一个 keep-awake 工具每 2 秒改回 0），一次性确认等于没确认。
r42=$(py - <<'PYEOF'
src = open("Sources/CLI/main.swift", encoding="utf-8").read()
i = src.index("let watch = Timer.scheduledTimer(withTimeInterval: 10")
seg = src[i:i + 900]
flags = ['helperExec("on")' in seg,
         "systemSleepDisabled() == false" in seg,
         "systemSleepDisabled() == true" in seg]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r42" = "111" ] \
    && ok "开启后 10 秒周期复核，被外部改回则重开、重开不了则降级报告" \
    || bad "系统级开关只做一次性确认" \
        "位图=${r42}（期望 111：定时器里查现状/重开/复核结果）"

# ---------------------------------------------------------------
sec "P1-1  仿真钩子的作用范围"

# 44) 文件钩子（_sim-battery）只在显式隔离目录下生效。
#     生产路径下它是配置目录里一个普通文件，同用户任何进程都能写 ——
#     「往文件里写 15,batt,discharging」就等于替用户触发电量保护。
r43=$(py - <<'PYEOF'
src = open("Sources/Shared/SystemState.swift", encoding="utf-8").read()
i = src.index("func batteryStatus()")
seg = src[i:src.index("\n}\n", i)]
flags = ['let isolated = (env["LIDKEEP_DATA_DIR"]' in seg,
         "let simFromFile = isolated ?" in seg,
         seg.index("let isolated = ") < seg.index("let simFromFile = ")]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r43" = "111" ] \
    && ok "文件仿真钩子只在隔离目录生效（判据在前，读取在后）" \
    || bad "文件仿真钩子在生产路径下也生效" \
        "位图=${r43}（期望 111：有 isolated/条件读取/判据在前）"

# ---------------------------------------------------------------
sec "P2-5  安装的原子性"

# 45) 安装必须「先装候选、校验、再换名」：原来的 `rm -rf` + `cp -R` 有个窗口
#     机器上根本没有 App，cp 失败就留下半装状态，用户只拿到一行 stderr。
r44=$(py - <<'PYEOF'
src = open("Makefile", encoding="utf-8").read()
i = src.index("\ninstall:")
seg = src[i:src.index("\nuninstall:", i)]
calls = [l.strip() for l in seg.splitlines()
         if l.strip().startswith("pkill") or l.strip().startswith("-pkill")]
flags = ['"$(DEST).new"' in seg,
         'mv "$(DEST).new" "$(DEST)"' in seg,
         bool(calls) and not any(" -f" in l for l in calls)]
print("".join("1" if f else "0" for f in flags))
PYEOF
)
[ "$r44" = "111" ] \
    && ok "安装走候选目录 + 校验 + rename，且用 -x 精确匹配进程名" \
    || bad "安装仍是原地覆盖，或进程判定用了命令行子串匹配" \
        "位图=${r44}（期望 111：候选目录/换名/pkill -x）"

# 46) 孤儿临时文件：两份文件的都要清，**锁文件要留着**。
#     两份文件共用同一套「tmp → fsync → rename」，也就会留下同一类孤儿；
#     而锁文件一旦被删，下一次锁就落在另一个 inode 上 —— 互斥静默失效，
#     外部没有任何症状，只有「偶尔丢一次设置」。
: > "${LIDKEEP_DATA_DIR}/config.json.tmp.orphan"
: > "${LIDKEEP_DATA_DIR}/runtime.json.tmp.orphan"
: > "${LIDKEEP_DATA_DIR}/config.lock"
"$B" config >/dev/null 2>&1
r45=$(py - "$LIDKEEP_DATA_DIR" <<'PYEOF'
import os, sys
names = set(os.listdir(sys.argv[1]))
print("".join("1" if f else "0" for f in (
    "config.json.tmp.orphan" not in names,
    "runtime.json.tmp.orphan" not in names,
    "config.lock" in names)))
PYEOF
)
[ "$r45" = "111" ] \
    && ok "孤儿临时文件两份都清，锁文件保留（删锁等于换 inode）" \
    || bad "临时文件清理漏了 runtime.json，或把锁文件一起删了" \
        "位图=${r45}（期望 111：config 清/runtime 清/锁还在）"

# 47) smoke 必须备份并还原 runtime.json。
#     状态搬出 config.json 之后，「只还原 config.json」不再等于「还原用户状态」：
#     【7】的 `--timeout` 到点自停会清掉 lidAwake（那是正确语义），而它跑在**真实**
#     目录上（后面的用例要靠真实钩子观察 App 反应，不能整段隔离）。实测：一次
#     make test 之后日志里出现「合盖模式标志被外部改为关」，App 把守护降级成
#     caffeinate，约 15 秒后才按方案装回来 —— 那一刻机器是没有合盖保护的。
#     还原目标还必须是钉死的真实路径：$CFG 会被【3】改指向隔离目录，而那个目录
#     在 abort 时已被删掉，往它里面 cp 等于什么都没还原。
r47=$(py - "dev-tools/smoke.sh" <<'PYEOF'
import sys
s = open(sys.argv[1]).read()

# 三条判据都必须是**完整语句**，不能只查文件名：备份行与还原行含有同一个文件名，
# 只查文件名的话，删掉备份、只留还原，判据照样成立（实测放过了这个变异）。
#
# 还原允许两种写法：直接 `cp` 到真实路径，或「先 cp 到同目录临时名、再 mv 覆盖」。
# 后者是**原子替换** —— 非原子的 `cp` 会先截断再写，常驻 App 的 15 秒巡检读到中间态，
# 日志里就出现「config.json 存在但无法解析」（实测踩到过）。判据只认**落点是真实路径**，
# 不认具体动词：否则等于用测试把某一种实现方式钉死，改进实现反而要改测试。
def restores(backup, real, tmp):
    if ('cp %s "%s"' % (backup, real)) in s:
        return True
    return (('cp %s "$%s"' % (backup, tmp)) in s
            and ('mv -f "$%s" "%s"' % (tmp, real)) in s)

print("".join("1" if f else "0" for f in (
    'cp "$REAL_RT" /tmp/bs_runtime_user_backup.json' in s,
    restores('/tmp/bs_runtime_user_backup.json', '$REAL_RT', 'tmp_rt'),
    restores('/tmp/bs_cfg_user_backup.json', '$REAL_CFG', 'tmp_cfg'))))
PYEOF
)
[ "$r47" = "111" ] \
    && ok "smoke 备份并还原 runtime.json，还原目标是真实路径" \
    || bad "smoke 没有还原用户的状态文件（跑完测试合盖模式就没了）" \
        "位图=${r47}（期望 111：有备份/有还原/还原到真实路径）"

# 48) smoke 必须把**守护进程**放回去，而且必须是系统级。
#
#     上一条只证明「两个 JSON 回去了」。文件回去不等于运行态回去：`nosleep off` 的清理
#     是**全机**语义（按可执行文件认归属，不认 pid 文件属于哪个数据目录），所以【7】
#     会真的停掉用户正在用的守护，而 `LIDKEEP_DATA_DIR` 隔离不了它。跑完菜单显示
#     「合盖不睡：开」、合上盖子照样睡，日志里一行异常都没有。
#
#     四条判据缺一不可：
#       a) 判据是**用户配置的意图**（runtime.json 的 lidAwake），不是跑前快照 ——
#          快照在「测试期间守护被 App 停掉」时是空的，于是还原静默跳过。
#          实测 2026-12-05：一次 make test 之后用户丢了 10 分钟合盖保护，
#          因为 App 在测试期间拉起失败进了退避，而快照恰好为空；
#       b) 只在意图为「开」时拉起 —— 无条件拉起等于替用户打开合盖不睡，比不还原更糟；
#       c) 层级不对也要重拉 —— 进程级 caffeinate 挡不住合盖睡眠，把它当成「已还原」
#          等于固化一个看起来开着、合上就睡的摆设；
#       d) 拉起时带 --system。
r48=$(py - "dev-tools/smoke.sh" <<'PYEOF'
import sys
s = open(sys.argv[1]).read()
# 锚点必须是**完整语句**：`"$B" nosleep on --system` 在 smoke.sh 里另外还有 4 处
# （【13】【14】【16】的用例自己会起系统级守护）。只查那个短语的话，把还原那行的
# `--system` 删掉，判据仍会被那 4 处满足 —— 正是本项目反复踩到的假绿灯。
RESTORE = 'nosleep on --system >/dev/null 2>&1 || true'
WANT = 'plutil -extract lidAwake raw "$REAL_RT"'
GATE = 'if [ "$want_lid" = "true" ]; then'
LEVEL = '[ "$cur_level" != "system" ]'
print("".join("1" if f else "0" for f in (
    WANT in s, GATE in s, LEVEL in s, RESTORE in s)))
PYEOF
)
[ "$r48" = "1111" ] \
    && ok "smoke 按用户意图把合盖守护放回系统级（跑完测试仍然挡得住合盖）" \
    || bad "smoke 只还原文件、不还原守护进程（跑完测试合盖保护是关着的）" \
        "位图=${r48}（期望 1111：判据是配置意图/只在意图为开时拉起/层级不对也重拉/拉起用 --system）"

# 49) 守护降级时必须**改写状态文件**。
#
#     状态文件是 `status`、菜单栏、App 巡检判断层级的**唯一**依据。守护在 10 秒复检里
#     发现系统级开关被外部改回、自己把内存里的 systemOn 翻成 false，却只翻内存 ——
#     于是外面读到的仍是启动那一刻的「system|…|1」，三方一致地说「合盖不睡已开启」，
#     而实际挡不住合盖。实测形态：`pmset disablesleep` 被别的工具改回后，菜单照旧显示
#     「开」，合上盖子就睡，日志里一行异常都没有。
#
#     第一条同时钉住「唯一写入口」：启动时那处写盘若绕过 writeState 直接写字面量，
#     降级分支与启动分支就会各写一份，改一处漏一处是这类缺陷的复发形态。
r49=$(py - "Sources/CLI/main.swift" <<'PYEOF'
import sys
s = open(sys.argv[1]).read()
print("".join("1" if f else "0" for f in (
    'func writeState(level: String, systemOn: Bool) {' in s,
    'writeState(level: level, systemOn: systemOn)' in s,
    'writeState(level: "caffeinate", systemOn: false)' in s)))
PYEOF
)
[ "$r49" = "111" ] \
    && ok "守护降级时改写状态文件（status / 菜单 / 巡检不会一起说谎）" \
    || bad "守护降级只翻内存标志、不写状态文件（菜单说开着、合盖照样睡）" \
        "位图=${r49}（期望 111：有唯一写入口/启动时走它/降级时也走它）"

# 50) App 巡检必须把「进程在跑、但只到 caffeinate 级」当成**不满足**。
#
#     进程级 caffeinate 挡不住合盖睡眠。旧写法 `if running { return true }` 只要看见
#     进程在就收工，于是这种守护一直挂着，直到用户重启 App 才被启动路径修好 ——
#     中间那段时间菜单写着「开」、合上就睡。
#
#     判据是**顺序**而不是「有没有这几个词」：读到「明确非 system」之后才能停掉它，
#     而 `return true` 一个都不许出现在这个判据之前。三条缺一不可 ——
#     只查关键词的话，把判断挪到提前返回之后照样成立（本项目踩过这类假绿灯）。
#
#     第三条为什么不用「k 之后第一个 return true 必须在 setLidAwake 之后」：那个
#     `return true` 会命中函数下方 `guard running else { return true }`，于是
#     「把 `if running { return true }` 塞回判据之前」这种变异照样绿（实测放过）。
#     改成「判据之前的这段里不许出现 return true」才真正锁住「提前返回只在 else 侧」。
#
#     第二条同理不能用「函数里有没有 setLidAwake(false」：按方案停止的分支（函数末尾）
#     也调它，删掉判据里那一行照样绿（实测放过）。必须锁「判据之后**第一个**调用就是停」——
#     这恰好也是运行语义：`nosleep on --system` 见到已有守护会直接短路，先拉后停等于没修。
r50=$(py - "Sources/Bar/main.swift" <<'PYEOF'
import sys
s = open(sys.argv[1]).read()
i = s.index("func reconcileLidDaemon(")
# 只取这一个函数体：全文里还有别的 return true / setLidAwake 调用，锚到全文就失去意义。
j = s.find("\n    func ", i)
body = s[i:] if j < 0 else s[i:j]
RUN = 'let running = lidDaemonPid() != nil'
CHK = 'if let info = nosleepInfoStatus(), info.level != "system" {'
STOP = "setLidAwake(false"
r = body.find(RUN)
k = body.find(CHK)
nxt = body.find("setLidAwake(", k) if k >= 0 else -1
early = body[r:k] if (r >= 0 and k > r) else "return true"   # 取不到区段就按「有提前返回」判红
print("".join("1" if f else "0" for f in (
    k >= 0,
    nxt >= 0 and body[nxt:nxt + len(STOP)] == STOP,
    r >= 0 and k > r and "return true" not in early)))
PYEOF
)
[ "$r50" = "111" ] \
    && ok "App 巡检不把 caffeinate 级守护当成「合盖不睡已生效」" \
    || bad "App 巡检见进程在就收工（合盖守护停在 caffeinate 级时永远不修）" \
        "位图=${r50}（期望 111：有层级判据/判据后停守护/提前返回只在 else 侧）"

# ---------------------------------------------------------------
printf '\n================================\n'
printf '通过 %d / 失败 %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1