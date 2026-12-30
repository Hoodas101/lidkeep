# lidkeep —— 关屏但不睡眠
# 用法:
#   make            构建 CLI + 菜单栏 App（universal binary）
#   make pkg        产出可分发的 .pkg 安装器（App + CLI，带许可协议）
#   make install    安装 CLI 到 Homebrew 前缀（arm64 用 /opt/homebrew/bin，Intel 用 /usr/local/bin），App 到 /Applications
#   make uninstall  卸载以上两者（含 launchd 登录项）
#   make dev-tools  编译开发调试小工具到 build/dev-tools/
#   make l10n-audit 多语言拼接审计（改文案 / 加语言后手动跑，不在 make test 里）
#   make copy-preview 把拼接文案按七种语言打印出来，人工核对（同上，手动跑）
#   make clean
# 自检脚本：dev-tools/check-l10n.py（文案键覆盖与漏翻，由 make test 强制）、
#           dev-tools/audit-l10n-concat.py（片段拼接，手动）、
#           dev-tools/smoke.sh（端到端冒烟，由 make test 强制）

CC      = swiftc
TARGETS = arm64-apple-macosx13.0 x86_64-apple-macosx13.0

# 版本号：CI 传 VERSION=v1.3.2；本地默认取最近的 git tag，便于开发时辨认构建来源
VERSION ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo dev)
COMMIT  ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)

# 禁止 cp 生成 ._xxx AppleDouble 元数据文件：否则打安装包时会把垃圾文件
# 一起塞进 payload（COPYFILE_DISABLE 对所有配方生效）
export COPYFILE_DISABLE := 1
# 安装前缀：Apple Silicon (arm64) 走 /opt/homebrew/bin，Intel 走 /usr/local/bin，
# 与 Homebrew 默认前缀一致，避免同一机器出现两份二进制导致 `which` 混淆。
UNAME_M := $(shell uname -m)
ifeq ($(UNAME_M), arm64)
BINDIR  := /opt/homebrew/bin
else
BINDIR  := /usr/local/bin
endif
APPSRC  = build/LidKeep.app
DEST    = /Applications/LidKeep.app

.PHONY: all cli app pkg dmg install install-cli uninstall dev-tools test regress l10n-audit copy-preview clean icon

all: cli app

# 把版本写进二进制与 App 的 Info.plist（`lidkeep version` / 关于面板会显示）
.PHONY: version-file
version-file:
	@# Version.swift 是构建产物（已 gitignore），目录可能不存在于干净的 checkout 中
	@mkdir -p Sources/Shared
	@printf '// 由 Makefile 生成，请勿手改\nlet LK_VERSION = "%s"\nlet LK_COMMIT = "%s"\n' \
		"$(VERSION)" "$(COMMIT)" > Sources/Shared/Version.swift
	@# 注意：不要写 `sed -i ''`——部分环境下空后缀参数会被误解析，导致替换静默失败
	@# （错误被 2>/dev/null 吞掉，App 版本号会一直停在旧值）。-i.bak 单参数写法跨环境稳定。
	@sed -i.bak 's|<string>[0-9.]*</string><!--VERSION-->|<string>$(VERSION)</string><!--VERSION-->|' Sources/Info.plist && rm -f Sources/Info.plist.bak
	@echo "==> 版本: $(VERSION) ($(COMMIT))"

# 产出可直接分发的 .pkg 安装器（内含 App + CLI，带许可协议）
# 可指定版本: make pkg VERSION=v1.1.1
pkg: all
	@./packaging/make_pkg.sh $(VERSION)

# 产出拖拽安装镜像 .dmg（App + Applications 快捷方式 + CLI 一键安装脚本）
dmg: all
	@./packaging/make_dmg.sh $(VERSION)

# 重新生成应用图标（改完 Sources/mkicon.swift 后执行；之后需 make app 才会打进 App）
icon:
	@# 输出目录必须以 .iconset 结尾：iconutil 对裸目录名直接报 Invalid Iconset
	@rm -rf build/AppIcon.iconset
	@swift Sources/mkicon.swift build/AppIcon.iconset
	@iconutil -c icns build/AppIcon.iconset -o Sources/AppIcon.icns
	@echo "==> 图标已更新: Sources/AppIcon.icns（执行 make app 后生效）"

# 端到端冒烟测试：构建后跑真实关屏/恢复/防睡眠路径（会短暂黑屏约 4 秒）
# 前置跑一次文案键自检：漏翻的键在中文环境下看不出问题，只有英文用户会看到中文，
# 属于「作者测不出来」的一类 bug，必须机器兜住。
#
# 依赖 dev-tools：smoke.sh 的【13】【14】要用 build/dev-tools/caff-args 区分
# -d / -is / -dis 三条 caffeinate 断言。工具缺失时它们会以「缺工具」跳过 ——
# 干净检出后第一次跑 `make test` 就少两条覆盖，而报告不会显得异常。
#
# 三层，从快到慢、从静态到动态：键覆盖 → 源码结构断言 → 真实端到端。
# regress.sh 只读、不碰屏幕、几秒跑完，所以串在这里而不是留一个没人记得跑的
# 目标：那些断言是「这批修复会不会被后人改回去」的唯一守卫，写成孤儿
# 目标就等于没写。单跑用 `make regress`。
test: cli dev-tools proptest
	@python3 dev-tools/check-l10n.py .
	@./dev-tools/regress.sh
	@./dev-tools/smoke.sh

# 属性测试：在**输入全域**上检查核心不变式，与 regress/smoke 的「点断言」互补。
# 分工见 dev-tools/proptest/main.swift 开头。种子固定，失败可复现。
#
# 数据目录必须指向临时目录：框架本身只做纯逻辑断言，但 Shared 的顶层代码会
# 建目录、读配置，指错地方就会碰用户那份。
proptest:
	@mkdir -p build
	$(CC) -O -target arm64-apple-macosx13.0 $(SHARED) dev-tools/proptest/main.swift -o build/proptest
	@d=$$(mktemp -d) || exit 1; \
	[ -n "$$d" ] || exit 1; \
	LIDKEEP_DATA_DIR="$$d" ./build/proptest; rc=$$?; \
	rm -rf "$$d"; \
	exit $$rc

# 源码结构断言（regress.sh，条数由脚本自己打印，不在此处写死）。
# 改完源码想快速自查时单跑这个。
regress: cli dev-tools
	@./dev-tools/regress.sh

# 多语言**拼接**审计：`L("A") + 值 + L("B")` 拼起来会不会粘连、括号引号有没有错位。
# 刻意不进 make test：报告 200+ 行，且最后一段「引号边界」必须人工判断配对，
# 塞进 CI 只会把真正的失败淹掉。改文案 / 加语言之后手动跑，退出码非 0 即硬缺陷。
l10n-audit:
	@python3 dev-tools/audit-l10n-concat.py .

# 把拼出来的文案按七种语言渲染一遍，人工核对语序、空格、括号。
# check-l10n.py 只能证明每个**片段**都有译文，证明不了拼完读得通。
# 顶层代码要求文件必须叫 main.swift，所以它单独放一个目录。
copy-preview:
	@mkdir -p build
	@swiftc -O $(wildcard Sources/Shared/L10n*.swift) dev-tools/preview-copy/main.swift \
		-o build/preview-copy
	@for l in zh en ja ko de fr es; do LIDKEEP_LANG=$$l ./build/preview-copy; done

# 通用规则：单文件 Swift 程序按架构分别编译后 lipo 合并
# $(1)=源文件 $(2)=中间产物名 $(3)=输出路径
define compile-universal
	@mkdir -p build
	$(foreach t,$(TARGETS),$(CC) -O -target $(t) $(1) -o build/$(2)_$(t);)
	lipo -create $(foreach t,$(TARGETS),build/$(2)_$(t)) -output $(3)
endef

# 源码按 target 分目录：Swift 只有名为 main.swift 的文件允许顶层代码，
# 因此 CLI 与菜单栏 App 各有自己的 main.swift，共享代码放 Sources/Shared/。
#
# 共享文件列表只写这一处：两个 target 必须编译同一份，漏掉一个就会退化成
# 「另一端缺符号」或更糟的「两端各有一份实现互相漂移」。
#
# 文案表用 wildcard 收：加一门语言只需把 L10nXX.swift 丢进 Sources/Shared/，
# 不必再回来改这里 —— 少一处要同步的地方，就少一类「加了语言却漏加进构建」的错。
SHARED := Sources/Shared/Version.swift $(wildcard Sources/Shared/L10n*.swift) \
          Sources/Shared/Config.swift Sources/Shared/RuntimeState.swift \
          Sources/Shared/PowerPlan.swift \
          Sources/Shared/SystemState.swift Sources/Shared/Ownership.swift \
          Sources/Shared/Notify.swift Sources/Shared/SMC.swift
cli: version-file
	$(call compile-universal,Sources/CLI/main.swift $(SHARED),lidkeep,build/lidkeep)

app: build/LidKeep.app

build/LidKeep.app: Sources/Bar/main.swift Sources/Info.plist Sources/AppIcon.icns $(SHARED) version-file
	@mkdir -p build/LidKeep.app/Contents/MacOS build/LidKeep.app/Contents/Resources
	$(foreach t,$(TARGETS),$(CC) -O -target $(t) Sources/Bar/main.swift $(SHARED) -o build/lk_$(t);)
	lipo -create $(foreach t,$(TARGETS),build/lk_$(t)) -output build/LidKeep.app/Contents/MacOS/LidKeep
	cp Sources/Info.plist build/LidKeep.app/Contents/Info.plist
	cp Sources/AppIcon.icns build/LidKeep.app/Contents/Resources/AppIcon.icns
	@mkdir -p build/LidKeep.app/Contents/Resources/l10n
	cp -f Resources/l10n/*.json build/LidKeep.app/Contents/Resources/l10n/
	@# 签名前先清掉上次失败留下的 *.cstemp：--deep 会把残留当成待签子组件而再次失败，
	@# 于是每次构建都签不上名（错误被 2>/dev/null 吞掉，完全静默），App 停留在
	@# linker-signed 状态——签名标识退化成中间产物名 lk_<target>、Info.plist 未绑定。
	@rm -f build/LidKeep.app/Contents/MacOS/*.cstemp*
	-codesign --force --deep -s - build/LidKeep.app 2>/dev/null
	@echo "==> 构建完成: build/LidKeep.app"

install: cli app install-cli
	@# 进程判定用可执行名精确匹配（-x），不用 pkill -f "$(DEST)/..."：
	@# 后者是命令行子串匹配，会把「只是提到过这个路径」的进程一起杀掉 ——
	@# 这正是 Sources/Shared/Ownership.swift 开头记录过的事故形态
	@# （调试脚本的 shell 被自己刚拉起的 App 杀掉，表现为命令莫名被掐断）。
	@# 先停再换：直接覆盖正在运行的可执行文件会因签名缓存失效被内核 kill（exit 137）。
	-pkill -x LidKeep 2>/dev/null || true
	@sleep 1
	@# 原子替换：先装到同卷的候选目录并校验，再两次 rename 换名。
	@# 原来是「rm -rf 后 cp -R」—— 那个窗口里机器上没有 App，cp 失败就留下半装状态，
	@# 而用户拿到的只是 cp 的一行 stderr，不知道自己现在处于什么状态。
	@rm -rf "$(DEST).new"
	@cp -R "$(APPSRC)" "$(DEST).new"
	@test -x "$(DEST).new/Contents/MacOS/LidKeep" || { \
		echo "❌ 候选 App 缺少可执行文件，已放弃替换。" >&2; \
		echo "   已完成: CLI 已更新到 $(BINDIR)/lidkeep；App 未改动。" >&2; \
		rm -rf "$(DEST).new"; exit 1; }
	@test -f "$(DEST).new/Contents/Info.plist" || { \
		echo "❌ 候选 App 缺少 Info.plist，已放弃替换。" >&2; \
		echo "   已完成: CLI 已更新到 $(BINDIR)/lidkeep；App 未改动。" >&2; \
		rm -rf "$(DEST).new"; exit 1; }
	@rm -rf "$(DEST).old"
	@if [ -e "$(DEST)" ]; then \
		mv "$(DEST)" "$(DEST).old" || { \
			echo "❌ 无法移动现有 App（可能被占用），已放弃替换。" >&2; \
			echo "   已完成: CLI 已更新到 $(BINDIR)/lidkeep；App 未改动。" >&2; \
			rm -rf "$(DEST).new"; exit 1; }; \
	fi
	@mv "$(DEST).new" "$(DEST)" || { \
		echo "❌ 替换失败，正在还原原 App。" >&2; \
		mv "$(DEST).old" "$(DEST)" 2>/dev/null || true; exit 1; }
	@rm -rf "$(DEST).old"
	-xattr -dr com.apple.quarantine "$(DEST)" 2>/dev/null || true
	@echo "==> 已安装: $(DEST) 和 $(BINDIR)/lidkeep"
	@echo "==> 启动:   open -a LidKeep  （或在设置里勾选「登录时自动启动」）"

install-cli:
	@mkdir -p $(BINDIR)
	install -m 0755 build/lidkeep $(BINDIR)/lidkeep

uninstall:
	-launchctl bootout gui/$$(id -u)/com.lidkeep.bar 2>/dev/null || true
	-launchctl bootout gui/$$(id -u)/com.lidkeep.agent 2>/dev/null || true
	-rm -f ~/Library/LaunchAgents/com.lidkeep.bar.plist
	-rm -f ~/Library/LaunchAgents/com.lidkeep.agent.plist
	-pkill -x LidKeep 2>/dev/null || true
	@sleep 1
	-rm -rf "$(DEST)"
	-rm -rf "$(DEST).new" "$(DEST).old"
	-rm -f $(BINDIR)/lidkeep
	@echo "==> 已卸载（配置与日志保留在 ~/Library/Application Support/LidKeep/，可手动删除）"

dev-tools:
	@mkdir -p build/dev-tools
	@for f in dev-tools/*.swift; do \
		[ -f "$$f" ] || continue; \
		$(CC) -O -target arm64-apple-macosx13.0 $$f -o build/dev-tools/$$(basename $${f%.swift}); \
	done
	@# caff-args 必须带上 Ownership.swift —— 它复用那里的 procCommandLine /
	@# pidIsCaffeinate 来读断言参数。放进子目录是因为 Swift 顶层代码要求文件叫 main.swift。
	@$(CC) -O -target arm64-apple-macosx13.0 Sources/Shared/Ownership.swift \
		dev-tools/caff-args/main.swift -o build/dev-tools/caff-args
	@echo "==> 开发工具已编译到 build/dev-tools/"

clean:
	rm -rf build
