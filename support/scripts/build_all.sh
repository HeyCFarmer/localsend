#!/usr/bin/env bash
#
# LocalSend —— 一键编译脚本（Android / macOS / Linux / Windows）
#
# 在 macOS / Linux / Windows（Git Bash）任一宿主上运行，脚本会自动：
#   1. 检查工具链并给出可执行的修复提示
#   2. 生成代码（build_runner + slang）
#   3. 编译宿主平台支持的桌面端 + 任何宿主都能做的 Android
#   4. 产物统一收集到 dist/<平台>/，并生成 SHA256SUMS.txt
#
# 关键约束（Flutter 本身的限制，不是本脚本的限制）：
#   * "flutter build macos"   只能在 macOS 上跑
#   * "flutter build linux"   只能在 Linux 上跑
#   * "flutter build windows" 只能在 Windows 上跑
#   * "flutter build apk"     任何宿主都可以
# 所以"一台机器出四端"在纯原生环境下做不到，必须借虚拟机/WSL。
# 本脚本会自动使用：
#   * macOS 上的 Linux  → Lima 虚拟机（limactl + 一个已装好工具链的实例）
#   * Windows 上的 Linux → WSL2
#   * 其它跨端组合      → 跳过并打印原因（Windows 端只能靠 Windows 宿主的 CI/机器）
#
# 用法：
#   support/scripts/build_all.sh                          # 编译当前宿主能做的全部
#   support/scripts/build_all.sh --targets=android,linux   # 只做指定目标
#   support/scripts/build_all.sh --foss                    # 裁掉内购/捐赠（老 Xcode 必需）
#   support/scripts/build_all.sh --split-apk               # Android 按 ABI 拆分
#   support/scripts/build_all.sh --no-sign                 # 跳过签名/ad-hoc 签名
#   support/scripts/build_all.sh --clean                   # 先 flutter clean
#   support/scripts/build_all.sh --help
#
set -uo pipefail

# ---------------------------------------------------------------- 基本设置 ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
APP_DIR="$REPO_ROOT/app"
DIST_DIR="$REPO_ROOT/dist"
# deb 的依赖配置（打包时会临时改写，打完还原）
DEB_CONFIG_YAML="$APP_DIR/linux/packaging/deb/make_config.yaml"

TARGETS="android,macos,linux,windows"
DO_FOSS=0
DO_SPLIT_APK=0
DO_NO_SIGN=0
DO_CLEAN=0
DO_SKIP_CODEGEN=0
DO_CHECK_ONLY=0
DO_HIDE_DONATION=0
PUB_SOURCE_OVERRIDE=""
DART_ARTIFACTS_STALE=0
LIMA_INSTANCE="localsend"
WSL_DISTRO="Ubuntu"

# 工具链版本（与仓库里的配置文件保持一致）
FLUTTER_VERSION="$(sed -n 's/.*"flutter"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$REPO_ROOT/.fvmrc" 2>/dev/null)"
[ -z "$FLUTTER_VERSION" ] && FLUTTER_VERSION="3.41.9"
RUST_VERSION="$(sed -n 's/^channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$REPO_ROOT/packages/localsend_isolates/rust-toolchain.toml" 2>/dev/null)"
[ -z "$RUST_VERSION" ] && RUST_VERSION="$(sed -n 's/^channel[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$REPO_ROOT/rust-toolchain.toml" 2>/dev/null)"
[ -z "$RUST_VERSION" ] && RUST_VERSION="1.97.1"
ANDROID_COMPILE_SDK=36
ANDROID_BUILD_TOOLS="36.0.0"
ANDROID_NDK="28.2.13676358"

# ------------------------------------------------------------------ 输出 ----
if [ -t 1 ] && [ "$(uname -s)" != "Darwin" -o -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_0=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_0=""
fi
info()  { printf '%s[信息]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()    { printf '%s[完成]%s %s\n' "$C_G" "$C_0" "$*"; }
warn()  { printf '%s[警告]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
err()   { printf '%s[错误]%s %s\n' "$C_R" "$C_0" "$*" >&2; }
skip()  { printf '%s[跳过]%s %s\n' "$C_Y" "$C_0" "$*"; }
die()   { err "$*"; exit 1; }

usage() {
  sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
}

# -------------------------------------------------------------- 参数解析 ----
for arg in "$@"; do
  case "$arg" in
    --targets=*)   TARGETS="${arg#*=}" ;;
    --foss)        DO_FOSS=1 ;;
    --split-apk)   DO_SPLIT_APK=1 ;;
    --no-sign)     DO_NO_SIGN=1 ;;
    --clean)       DO_CLEAN=1 ;;
    --skip-codegen) DO_SKIP_CODEGEN=1 ;;
    --check)       DO_CHECK_ONLY=1 ;;
    --hide-donation) DO_HIDE_DONATION=1 ;;
    --pub-source=*) PUB_SOURCE_OVERRIDE="${arg#*=}" ;;
    --lima=*)      LIMA_INSTANCE="${arg#*=}" ;;
    --wsl=*)       WSL_DISTRO="${arg#*=}" ;;
    -h|--help)     usage ;;
    *)             die "未知参数：${arg}（用 --help 看用法）" ;;
  esac
done

has_target() { case ",$TARGETS," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# ------------------------------------------------- 机器本地的工具链环境 ----
# 有些机器没有 root，工具链是解包到本地目录的（clang/cmake/系统头文件…），
# 这些路径没法由脚本猜出来。放一个 $HOME/.localsend-build-env.sh 就会被自动加载，
# 文件不存在就什么都不做 —— macOS / Windows 上不受影响。
if [ -f "$HOME/.localsend-build-env.sh" ]; then
  # shellcheck disable=SC1090,SC1091
  . "$HOME/.localsend-build-env.sh"
  info "已加载本机工具链环境：$HOME/.localsend-build-env.sh"
fi

# ------------------------------------------------- PATH 兜底（常见安装位置）----
for d in "$HOME/.cargo/bin" "$HOME/.gem/bin" "$HOME/.pub-cache/bin" \
         "$HOME/.local/bin" "/usr/local/bin" "/opt/homebrew/bin"; do
  case ":$PATH:" in
    *":$d:"*) ;;
    *) [ -d "$d" ] && PATH="$PATH:$d" ;;
  esac
done
export PATH

# gem 装在 ~/.gem 时，需要显式给出 GEM_HOME，否则 `pod` 找不到自己
if [ -d "$HOME/.gem/gems" ] && [ -z "${GEM_HOME:-}" ]; then
  export GEM_HOME="$HOME/.gem"
fi

# rustup 每次被调用（cargokit 会调 `rustup toolchain install`）都会去拉一次
# channel manifest，网络不通或被墙时这一步会直接失败，整个编译跟着挂。
# 工具链版本本来就由 rust-toolchain.toml 钉死了，更新检查没有意义。
export RUSTUP_NO_UPDATE_CHECK="${RUSTUP_NO_UPDATE_CHECK:-1}"

# macOS：xcode-select 可能只指向 CommandLineTools，这里自动找完整的 Xcode
if [ "$(uname -s)" = "Darwin" ]; then
  if ! xcodebuild -version >/dev/null 2>&1; then
    for xc in /Applications/Xcode*.app "$HOME/Applications/Xcode*.app"; do
      if [ -d "$xc/Contents/Developer" ]; then
        export DEVELOPER_DIR="$xc/Contents/Developer"
        break
      fi
    done
  fi
fi

# ------------------------------------------------------------ 宿主平台 ----
HOST_OS="$(uname -s)"
case "$HOST_OS" in
  Darwin)          HOST="macos" ;;
  Linux)           HOST="linux" ;;
  MINGW*|MSYS*|CYGWIN*) HOST="windows" ;;
  *)               die "不支持的宿主系统：$HOST_OS" ;;
esac
info "宿主系统：${HOST}（目标：${TARGETS}）"

# ------------------------------------------------------ 工具链检查函数 ----
need_cmd() {
  command -v "$1" >/dev/null 2>&1 && return 0
  return 1
}

find_flutter() {
  if need_cmd flutter; then
    command -v flutter
    return 0
  fi
  # 常见安装位置：PATH 里没有时也别急着报错，先在几个地方找一遍
  # （macOS 上 FVM / VS Code 默认装在 ~/development/flutter）
  local d
  for d in "$REPO_ROOT/support/submodules/flutter/bin/flutter" \
           "$HOME/opt/flutter/bin/flutter" \
           "$HOME/flutter/bin/flutter" \
           "$HOME/development/flutter/bin/flutter" \
           "$HOME/sdk/flutter/bin/flutter" \
           "/opt/flutter/bin/flutter" \
           "/usr/local/flutter/bin/flutter"; do
    if [ -x "$d" ]; then
      echo "$d"
      return 0
    fi
  done
  echo ""
}

# Dart SDK 用找到的 Flutter 自带的那份：版本一定对得上，而且不要求 PATH 里有 dart。
# Windows 上 Flutter SDK 里是 dart.bat，这里一并考虑。
find_dart() {
  local d
  if [ -n "$FLUTTER" ]; then
    for d in "$(dirname "$FLUTTER")/dart" "$(dirname "$FLUTTER")/dart.bat" "$(dirname "$FLUTTER")/dart.exe"; do
      if [ -x "$d" ]; then
        echo "$d"
        return 0
      fi
    done
  fi
  if need_cmd dart; then
    command -v dart
    return 0
  fi
  echo ""
}

FLUTTER="$(find_flutter)"
[ -z "$FLUTTER" ] && die "找不到 flutter。请安装 Flutter $FLUTTER_VERSION 并加入 PATH，或初始化子模块：git submodule update --init"
DART="$(find_dart)"
[ -z "$DART" ] && die "找不到 dart。它应当和 flutter 装在一起（$FLUTTER 旁边），请检查 Flutter SDK 是否完整"

ensure_rust() {
  if ! need_cmd cargo; then
    warn "未安装 Rust ${RUST_VERSION}。安装方式：https://rustup.rs"
    return 1
  fi
  local have
  have="$(cargo --version 2>/dev/null | awk '{print $2}')"
  if [ "$have" != "$RUST_VERSION" ]; then
    info "安装 Rust ${RUST_VERSION}（当前 ${have}）..."
    command -v rustup >/dev/null 2>&1 || { warn "需要 rustup 才能切换版本"; return 1; }
    rustup toolchain install "$RUST_VERSION" >/dev/null 2>&1 || return 1
    rustup default "$RUST_VERSION" >/dev/null 2>&1 || return 1
  fi
  return 0
}

ensure_rust_targets() {
  local t
  for t in "$@"; do
    if ! rustup target list --installed 2>/dev/null | grep -qx "$t"; then
      info "添加 Rust target：$t"
      rustup target add "$t" >/dev/null 2>&1 || warn "添加 target $t 失败"
    fi
  done
}

android_sdk_dir() {
  local d
  for d in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
           "$HOME/Library/Android/sdk" \
           "$HOME/Android/Sdk" \
           "${LOCALAPPDATA:-}/Android/Sdk"; do
    [ -n "$d" ] && [ -d "$d" ] && { echo "$d"; return 0; }
  done
  return 1
}

ensure_android_sdk() {
  local sdk
  if ! sdk="$(android_sdk_dir)"; then
    err "找不到 Android SDK。请安装 Android Studio 或命令行工具，并设置 ANDROID_HOME。"
    return 1
  fi
  export ANDROID_HOME="$sdk"
  export ANDROID_SDK_ROOT="$sdk"

  local sdkmanager="$sdk/cmdline-tools/latest/bin/sdkmanager"
  [ -x "$sdkmanager" ] || sdkmanager="$sdk/cmdline-tools/bin/sdkmanager"
  [ -x "$sdkmanager" ] || sdkmanager="$(command -v sdkmanager 2>/dev/null)"

  if [ -n "$sdkmanager" ] && [ -x "$sdkmanager" ]; then
    local missing=()
    [ -d "$sdk/platforms/android-$ANDROID_COMPILE_SDK" ] || missing+=("platforms;android-$ANDROID_COMPILE_SDK")
    [ -d "$sdk/build-tools/$ANDROID_BUILD_TOOLS" ] || missing+=("build-tools;$ANDROID_BUILD_TOOLS")
    [ -d "$sdk/ndk/$ANDROID_NDK" ] || missing+=("ndk;$ANDROID_NDK")
    if [ ${#missing[@]} -gt 0 ]; then
      info "安装缺失的 Android 组件：${missing[*]}"
      yes | "$sdkmanager" --sdk_root="$sdk" --licenses >/dev/null 2>&1
      "$sdkmanager" --sdk_root="$sdk" "${missing[@]}" >/dev/null 2>&1 || warn "部分 Android 组件安装失败"
    fi
  else
    warn "找不到 sdkmanager，无法自动安装 Android 组件。请手动确认 platform $ANDROID_COMPILE_SDK / build-tools $ANDROID_BUILD_TOOLS / ndk $ANDROID_NDK 已安装。"
  fi

  if [ -z "${JAVA_HOME:-}" ]; then
    if need_cmd /usr/libexec/java_home; then
      JAVA_HOME="$(/usr/libexec/java_home -v 17 2>/dev/null)"
      export JAVA_HOME
    fi
  fi
  [ -n "${JAVA_HOME:-}" ] && export JAVA_HOME
  return 0
}

# ------------------------------------------------------ Dart 产物清理 ----
# Flutter 的增量构建**不会**因为"依赖版本变了"而重新生成 AOT 快照（app.so / libapp.so），
# 于是会把上一次的 app.so 打进包里。表现出来就是：
#   Bad state: rust_lib_localsend_app's codegen version (2.12.0) should be
#   the same as runtime version (2.13.0)
# 只要依赖图变过（FOSS 裁剪 / 修正了 flutter_rust_bridge 版本），就清掉
# Dart 侧的产物强制重编；Rust 和 Gradle 的缓存保留，不影响整体速度。
clean_dart_artifacts() {
  [ "$DART_ARTIFACTS_STALE" = "1" ] || return 0
  DART_ARTIFACTS_STALE=0
  info "依赖有变化，清理 Dart/AOT 产物（避免复用旧的 app.so）..."
  rm -rf "$APP_DIR/.dart_tool/flutter_build" 2>/dev/null
  rm -rf "$APP_DIR/build/app/intermediates/flutter" 2>/dev/null
  rm -rf "$APP_DIR/build/flutter_assets" 2>/dev/null
  rm -f  "$APP_DIR"/build/*.cache.dill* 2>/dev/null
  rm -rf "$APP_DIR/build/macos/Build/Products/Release/LocalSend.app/Contents/Frameworks/App.framework" 2>/dev/null
  find "$APP_DIR/build" -maxdepth 8 -type f \( -name "libapp.so" -o -name "app.so" \) -delete 2>/dev/null
}

# ------------------------------------------------------- 代码生成 ----
# pub 会把"和 pubspec.lock 里 url 不一致的源"当成一个新源，从而**重新解析**整个依赖树，
# 于是锁定版本被升级到最新（例如 flutter_rust_bridge 2.12.0 -> 2.13.0）。
# 那样打出来的包一启动就会抛 "codegen version should be the same as runtime version"。
# 所以解析时必须用和 pubspec.lock 一致的源。
lock_pub_source() {
  grep -m1 'url: "https://' "$REPO_ROOT/pubspec.lock" 2>/dev/null \
    | sed -E 's/.*url: "([^"]+)".*/\1/'
}

apply_pub_source() {
  local want
  if [ -n "$PUB_SOURCE_OVERRIDE" ]; then
    want="$PUB_SOURCE_OVERRIDE"
  else
    want="$(lock_pub_source)"
    [ -n "$want" ] || want="${PUB_HOSTED_URL:-https://pub.dev}"
  fi
  [ -n "$want" ] || return 0
  if [ "${PUB_HOSTED_URL:-}" != "$want" ]; then
    info "pub 源切到 ${want}（与 pubspec.lock 保持一致，避免依赖被重新解析升级）"
  fi
  export PUB_HOSTED_URL="$want"
}

# flutter_rust_bridge 的 Dart 侧（运行时）版本必须和 Rust 侧（codegen）版本完全一致，
# 否则应用一启动就报错。这里做硬校验，不一致就直接中止，不产出坏包。
verify_frb_version() {
  local rust_ver dart_ver
  rust_ver="$(grep -E 'flutter_rust_bridge[[:space:]]*=' "$REPO_ROOT/packages/localsend_isolates/rust/Cargo.toml" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  dart_ver="$(grep -A8 '^  flutter_rust_bridge:' "$REPO_ROOT/pubspec.lock" 2>/dev/null | grep 'version:' | head -1 | tr -d ' "' | sed 's/version://')"
  [ -n "$rust_ver" ] || return 0
  if [ "$rust_ver" = "$dart_ver" ]; then
    ok "flutter_rust_bridge 版本一致（${dart_ver}）"
    return 0
  fi
  err "flutter_rust_bridge 版本不一致：Dart(运行时)=$dart_ver / Rust(codegen)=$rust_ver"
  err "这样的包一启动就会抛 Bad state: codegen version should be the same as runtime version"
  err "修复办法：让 PUB_HOSTED_URL 和 pubspec.lock 里的 url 保持一致后重新 flutter pub get，"
  err "          或者用 --pub-source=<url> 显式指定解析用的源。"
  return 1
}

# 把 pubspec.lock 里的 flutter_rust_bridge 条目恢复成"提交版本"里的那个。
# 依赖树因为 FOSS 裁剪被重新解析时，pub 会把锁定版本升级到最新，
# 而 Rust 侧的 flutter_rust_bridge 是用 = 精确锁死的（=2.12.0），两边必须一致。
restore_frb_lock_entry() {
  local want_ver
  want_ver="$(grep -E 'flutter_rust_bridge[[:space:]]*=' "$REPO_ROOT/packages/localsend_isolates/rust/Cargo.toml" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  [ -n "$want_ver" ] || return 0
  local cur_ver
  cur_ver="$(grep -A8 '^  flutter_rust_bridge:' "$REPO_ROOT/pubspec.lock" 2>/dev/null | grep 'version:' | head -1 | tr -d ' "' | sed 's/version://')"
  [ "$cur_ver" = "$want_ver" ] && return 0

  info "把 flutter_rust_bridge 从 ${cur_ver} 修正回 ${want_ver}（与 Rust 侧一致）"
  DART_ARTIFACTS_STALE=1
  local head_lock
  head_lock="$(mktemp)"
  git -C "$REPO_ROOT" show HEAD:pubspec.lock > "$head_lock" 2>/dev/null || { rm -f "$head_lock"; return 1; }
  python3 - "$REPO_ROOT/pubspec.lock" "$head_lock" << 'PYEOF'
import sys, re
cur_p, head_p = sys.argv[1], sys.argv[2]
def block(path):
    s = open(path).read()
    m = re.search(r"^  flutter_rust_bridge:
(?:    .*
|
(?=    ))*", s, re.M)
    return m.group(0) if m else None
new_b, old_b = block(head_p), block(cur_p)
if not new_b or not old_b:
    sys.exit(1)
s = open(cur_p).read().replace(old_b, new_b, 1)
open(cur_p, 'w').write(s)
PYEOF
  local rc=$?
  rm -f "$head_lock"
  [ "$rc" = "0" ] || return 1

  # 重新解析一次，把这个版本固定住
  ( cd "$APP_DIR" && "$FLUTTER" pub get ) >/dev/null 2>&1
  return 0
}

run_codegen() {
  apply_pub_source
  if [ "$DO_SKIP_CODEGEN" = "1" ]; then
    skip "按要求跳过代码生成"
    return 0
  fi
  info "拉取依赖（flutter pub get）..."
  ( cd "$APP_DIR" && "$FLUTTER" pub get ) || { err "flutter pub get 失败"; return 1; }
  verify_frb_version || return 1

  info "生成代码（build_runner）..."
  ( cd "$APP_DIR" && "$DART" run build_runner build ) || { err "build_runner 失败"; return 1; }
  info "生成翻译（slang）..."
  ( cd "$APP_DIR" && "$DART" run slang ) || warn "slang 失败（不影响编译）"
  return 0
}

# ------------------------------------------------ 老 Xcode 兼容补丁 ----
# connectivity_plus 用了 macOS 26 才有的 NWPath.isUltraConstrained，
# 用 macOS 14/15 SDK 编译会报 "value of type 'NWPath' has no member 'isUltraConstrained'"。
# 注意：pub 每次重新解压插件源码都可能覆盖手工补丁，所以每次构建前都要重新打一遍。
patch_connectivity_plus() {
  local f patched=0
  for f in "$HOME/.pub-cache"/hosted/*/connectivity_plus-*/macos/connectivity_plus/Sources/connectivity_plus/PathMonitorConnectivityProvider.swift; do
    [ -f "$f" ] || continue
    grep -q 'path\.isUltraConstrained' "$f" || continue
    # 把 path.isUltraConstrained 换成 false，条件恒假即可绕开这个 macOS 26 才有的 API
    perl -pi -e 's/path\.isUltraConstrained/false/' "$f" 2>/dev/null
    if ! grep -q 'path\.isUltraConstrained' "$f"; then
      patched=$((patched + 1))
    fi
  done
  if [ "$patched" -gt 0 ]; then
    info "已绕开 connectivity_plus 的 macOS 26 API（$patched 份拷贝，老 Xcode 兼容）"
  fi
}

# --------------------------------------------------------- FOSS 裁剪 ----
# 移除应用内购买（in_app_purchase）依赖，捐赠按钮改为网页链接。
# 对所有目标生效（Android / macOS / Linux / Windows 一起裁）。
# 该变换由仓库自带的 remove_proprietary_dependencies.sh 完成，但那个脚本是按
# GNU sed 写的，macOS 上要补一次 BSD sed。
apply_foss() {
  [ "$DO_FOSS" = "1" ] || return 0
  [ "$FOSS_APPLIED" = "1" ] && return 0
  info "应用 FOSS 裁剪（移除内购与捐赠）..."
  ( cd "$REPO_ROOT" && sh support/scripts/remove_proprietary_dependencies.sh ) >/dev/null 2>&1
  ( cd "$APP_DIR" \
    && sed -i.bak '/# \[FOSS_REMOVE\]/d' pubspec.yaml && rm -f pubspec.yaml.bak \
    && for f in lib/config/init.dart lib/pages/donation/donation_page.dart lib/pages/donation/donation_page_vm.dart; do
         sed -i.bak 's|// \[FOSS_REMOVE_START\]|/*|' "$f"; rm -f "$f.bak"
         sed -i.bak 's|// \[FOSS_REMOVE_END\]|*/|' "$f";     rm -f "$f.bak"
       done \
    && sed -i.bak 's/donationPageVmProvider/donationPageNoopVmProvider/g' lib/pages/donation/donation_page.dart \
    && rm -f lib/pages/donation/donation_page.dart.bak ) >/dev/null 2>&1
  ( cd "$APP_DIR" && "$FLUTTER" pub get ) >/dev/null 2>&1
  # 裁剪会让依赖树重新解析，锁定版本可能被升级，这里修回来并硬校验
  restore_frb_lock_entry
  verify_frb_version || return 1
  DART_ARTIFACTS_STALE=1
  FOSS_APPLIED=1
  ok "FOSS 裁剪完成（捐赠入口保留，但改为网页链接）"
}

# 彻底隐藏「设置 → 其他 → 捐赠」这个入口（自用/内部分发时用）
hide_donation_entry() {
  [ "$DO_HIDE_DONATION" = "1" ] || return 0
  local f="$APP_DIR/lib/pages/tabs/settings_tab.dart"
  [ -f "$f" ] || return 0
  command -v python3 >/dev/null 2>&1 || { err "隐藏捐赠入口需要 python3"; return 1; }
  info "隐藏设置里的捐赠入口..."
  local py
  py="$(mktemp)"
  cat > "$py" << 'PYEOF'
import re, sys
p = sys.argv[1]
s = open(p).read()
s = re.sub(r"^import 'package:localsend_app/pages/donation/donation_page.dart';$",
           "// import 'package:localsend_app/pages/donation/donation_page.dart';", s, flags=re.M)
block = """                _ButtonEntry(
                  label: t.settingsTab.other.support,
                  buttonLabel: t.settingsTab.other.donate,
                  onTap: () async {
                    await context.push(() => const DonationPage());
                  },
                ),
"""
if block in s:
    commented = "\n".join("/* " + l + " */" if l.strip() else l for l in block.rstrip("\n").split("\n"))
    s = s.replace(block, commented + "\n")
    open(p, 'w').write(s)
    print("hidden donation entry")
else:
    print("donation entry not found")
    sys.exit(1)
PYEOF
  python3 "$py" "$f" >/dev/null 2>&1
  local rc=$?
  rm -f "$py"
  if [ "$rc" != "0" ]; then
    err "隐藏捐赠入口失败"
    return 1
  fi
  ok "捐赠入口已隐藏"
}

# ------------------------------------------------------- Android 构建 ----
build_android() {
  ensure_android_sdk || return 1
  ensure_rust || return 1
  ensure_rust_targets aarch64-linux-android armv7-linux-androideabi x86_64-linux-android

  mkdir -p "$DIST_DIR/android"
  local out="$APP_DIR/build/app/outputs/flutter-apk"
  if [ "$DO_SPLIT_APK" = "1" ]; then
    # 先删掉可能残留的旧 APK，否则 --split-per-abi 不会重建通用包，
    # 结果会把上一次的旧包当成这次的产物收集进去。
    rm -f "$out/app-release.apk"
    info "编译 Android（按 ABI 拆分）..."
    ( cd "$APP_DIR" && "$FLUTTER" build apk --release --split-per-abi ) || return 1
    cp "$out"/app-*-release.apk "$DIST_DIR/android/" 2>/dev/null
    info "编译 Android（通用 APK）..."
    ( cd "$APP_DIR" && "$FLUTTER" build apk --release ) || return 1
    cp "$out/app-release.apk" "$DIST_DIR/android/" 2>/dev/null
  else
    info "编译 Android（通用 APK）..."
    ( cd "$APP_DIR" && "$FLUTTER" build apk --release ) || return 1
    cp "$out/app-release.apk" "$DIST_DIR/android/" 2>/dev/null
  fi
  ok "Android 产物已收集到 dist/android/"
}

# --------------------------------------------------------- macOS 构建 ----
# macOS 上有个坑：工程的 DEVELOPMENT_TEAM 写死了上游作者的 Team ID，
# 本机没有证书就会编译失败。这里在需要时临时改成 ad-hoc 签名，结束后还原。
MACOS_PBXPROJ="$APP_DIR/macos/Runner.xcodeproj/project.pbxproj"
macos_patch_signing() {
  [ -f "$MACOS_PBXPROJ" ] || return 0
  cp "$MACOS_PBXPROJ" "$MACOS_PBXPROJ.build_all.bak"
  sed -i.bak \
    -e 's/CODE_SIGN_IDENTITY = "Apple Development";/CODE_SIGN_IDENTITY = "-";/' \
    -e 's/"CODE_SIGN_IDENTITY\[sdk=macosx\*\]" = "Apple Development";/"CODE_SIGN_IDENTITY[sdk=macosx*]" = "-";/' \
    -e 's/CODE_SIGN_STYLE = Automatic;/CODE_SIGN_STYLE = Manual;/' \
    -e 's/DEVELOPMENT_TEAM = [A-Za-z0-9]*;/DEVELOPMENT_TEAM = "";/' \
    "$MACOS_PBXPROJ" && rm -f "$MACOS_PBXPROJ.bak"
}
macos_restore_signing() {
  [ -f "$MACOS_PBXPROJ.build_all.bak" ] || return 0
  mv "$MACOS_PBXPROJ.build_all.bak" "$MACOS_PBXPROJ"
}

# Xcode 15 读不了 SwiftPM 的 Package.resolved v3（"unknown 'PinsStorage' version '3'"），
# v3 是 Xcode 16 才引入的格式。这里降级成 v2（内容等价），构建完还原。
macos_patch_packageresolved() {
  local f
  for f in "$APP_DIR/macos/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
           "$APP_DIR/macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved"; do
    [ -f "$f" ] || continue
    if grep -q '"version"[[:space:]]*:[[:space:]]*3' "$f" 2>/dev/null; then
      cp "$f" "$f.build_all.bak"
      sed -i.bak -e '/"originHash"/d' -e 's/"version"[[:space:]]*:[[:space:]]*3/"version": 2/' "$f"
      rm -f "$f.bak"
      info "已把 Package.resolved 降级到 v2（Xcode 15 需要）：$(basename "$(dirname "$f")")"
    fi
  done
}
macos_restore_packageresolved() {
  local f
  for f in "$APP_DIR/macos/Runner.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
           "$APP_DIR/macos/Runner.xcworkspace/xcshareddata/swiftpm/Package.resolved"; do
    [ -f "$f.build_all.bak" ] || continue
    mv "$f.build_all.bak" "$f"
  done
}

build_macos() {
  need_cmd xcodebuild || { err "没有 Xcode，无法编译 macOS 版"; return 1; }
  ensure_rust || return 1
  ensure_rust_targets aarch64-apple-darwin x86_64-apple-darwin

  # 老 Xcode（macOS 14 SDK 及以下）编译不过 in_app_purchase_storekit，
  # 需要 --foss 裁掉内购依赖。
  local sdk_ver
  sdk_ver="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null)"
  if [ -n "$sdk_ver" ] && [ "${sdk_ver%%.*}" -lt 15 ] 2>/dev/null && [ "$DO_FOSS" = "0" ]; then
    warn "Xcode 的 macOS SDK 是 ${sdk_ver}，低于 15.0 —— in_app_purchase_storekit / connectivity_plus 会编译失败。"
    warn "请加 --foss 参数（裁掉内购与捐赠功能，即 F-Droid 那一版），或升级到 Xcode 16+。"
    return 1
  fi

  macos_patch_signing
  macos_patch_packageresolved
  info "编译 macOS release..."
  local rc=0
  ( cd "$APP_DIR" && "$FLUTTER" build macos --release ) || rc=1
  macos_restore_signing
  macos_restore_packageresolved

  if [ "$rc" != "0" ]; then
    err "macOS 编译失败"
    return 1
  fi

  local app="$APP_DIR/build/macos/Build/Products/Release/LocalSend.app"
  [ -d "$app" ] || { err "没有生成 $app"; return 1; }

  if [ "$DO_NO_SIGN" = "0" ]; then
    info "ad-hoc 重签名（因为工程里写死了上游的 Team ID，本机没有对应证书）..."
    codesign --deep --force --preserve-metadata=entitlements --sign - "$app" >/dev/null 2>&1 \
      || warn "ad-hoc 签名失败，产物可能无法直接打开"
  fi

  mkdir -p "$DIST_DIR/macos"
  local ver; ver="$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$APP_DIR/pubspec.yaml")"
  local stage; stage="$(mktemp -d)"
  cp -R "$app" "$stage/"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "LocalSend" -srcfolder "$stage" -ov -format UDZO \
    "$DIST_DIR/macos/LocalSend-$ver.dmg" >/dev/null 2>&1 || warn "DMG 创建失败"
  rm -rf "$stage"
  ok "macOS 产物已收集到 dist/macos/（LocalSend-$ver.dmg）"
  return 0
}

# --------------------------------------------------------- Linux 构建 ----
linux_build_deps_check() {
  local missing=()
  need_cmd cmake   || missing+=("cmake")
  need_cmd ninja   || missing+=("ninja-build")
  need_cmd clang   || missing+=("clang")
  need_cmd pkg-config || missing+=("pkg-config")
  need_cmd dpkg-deb || missing+=("dpkg-dev")
  if ! pkg-config --exists gtk+-3.0 2>/dev/null; then missing+=("libgtk-3-dev"); fi
  if [ ${#missing[@]} -gt 0 ]; then
    err "缺少 Linux 构建依赖：${missing[*]}"
    echo "     Debian/Ubuntu: sudo apt install cmake ninja-build clang pkg-config libgtk-3-dev libayatana-appindicator3-dev dpkg-dev lld"
    echo "     Fedora:        sudo dnf install cmake ninja-build clang pkgconf-pkg-config gtk3-devel libappindicator-gtk3-devel rpm-build lld"
    return 1
  fi
  # Dart AOT 需要 lld/llvm-ar，缺了会报 "Failed to find any of [ld.lld, ld]"
  if [ ! -e /usr/lib/llvm-14/bin/llvm-ar ] && ! need_cmd llvm-ar && ! need_cmd ar; then
    warn "建议安装 lld（提供 ld.lld / llvm-ar），否则 Dart AOT 会失败"
  fi
  return 0
}

# flutter_app_packager 生成的 deb 把 desktop 文件写成 <二进制名>.desktop，
# 而 Flutter 的 Linux 应用 id 是 org.localsend.localsend_app（见 linux/CMakeLists.txt）。
# KWin 是按 Wayland app id 找 desktop 文件的，叫 localsend_app.desktop 的话，
# 标题栏会显示通用图标。CI（build_linux_deb_x64.yml）为此打了个补丁，这里保持一致。
#
# 注意：pub global activate 出来的是 AOT 快照，改了 pub cache 里的源码必须
# 重新 activate 才生效，否则跑的还是旧代码。
patch_deb_desktop_entry() {
  local f
  f="$(find "$HOME/.pub-cache/hosted/pub.dev" -path '*/flutter_app_packager-*/lib/src/makers/deb/app_package_maker_deb.dart' 2>/dev/null | head -1)"
  if [ -z "$f" ]; then
    warn "找不到 flutter_app_packager，跳过 desktop 文件名补丁"
    return 0
  fi
  if grep -qF "'org.localsend.localsend_app.desktop'" "$f"; then
    : # 已经打过补丁
  else
    sed -i.bak "s|'\${makeConfig.appBinaryName}.desktop'|'org.localsend.localsend_app.desktop'|" "$f" \
      && rm -f "$f.bak" \
      || { warn "desktop 文件名补丁失败"; return 0; }
  fi
  grep -qF "'org.localsend.localsend_app.desktop'" "$f" || { warn "desktop 文件名补丁未生效"; return 0; }

  # 让 AOT 快照带上刚才的改动
  if [ -n "$DART" ]; then
    # deactivate 失败（本来就没装过）不算错，activate 必须执行
    ( "$DART" pub global deactivate flutter_distributor >/dev/null 2>&1 || true
      "$DART" pub global activate flutter_distributor >/dev/null 2>&1 ) \
      || warn "flutter_distributor 重新激活失败，deb 里的 desktop 文件名可能不对"
  fi
}

# deb 里写的 libc6 版本要求必须跟产物一致。
#
# 仓库的 app/linux/packaging/deb/make_config.yaml 里写死的是上游构建机
# （Ubuntu 22.04，glibc 2.35）的版本，在更老的发行版上构建时，这个要求
# 要么装不上（>= 2.34 但机器是 2.31），要么反过来声明太松、装上了却跑不起来。
# 这里按产物里真正引用到的最高 GLIBC_x.y 重算，打完包再把配置还原。
max_glibc_of_bundle() {
  local bundle="$1" f
  [ -d "$bundle" ] || return 1
  need_cmd objdump || return 1
  for f in "$bundle/localsend_app" "$bundle"/lib/*.so; do
    [ -e "$f" ] || continue
    objdump -T "$f" 2>/dev/null | grep -oE 'GLIBC_[0-9]+\.[0-9]+'
  done | sort -Vu | tail -1
}

deb_config_patch_glibc() {
  local bundle="$1" req
  [ -f "$DEB_CONFIG_YAML" ] || return 0
  req="$(max_glibc_of_bundle "$bundle" | sed 's/^GLIBC_//')"
  if [ -z "$req" ]; then
    warn "算不出产物的 glibc 要求（缺 objdump？），保留 make_config.yaml 里的原值"
    return 0
  fi
  info "deb 的 libc6 依赖按产物重算为 >= $req"
  cp "$DEB_CONFIG_YAML" "$DEB_CONFIG_YAML.orig" 2>/dev/null || return 0
  # 整段替换（含括号），写漏右括号会让 dpkg 报 "版本号含有 ' '"
  sed -i.bak "s|libc6 (>= [0-9.]*)|libc6 (>= $req)|" "$DEB_CONFIG_YAML" \
    && rm -f "$DEB_CONFIG_YAML.bak" \
    || warn "改写 make_config.yaml 失败"
  # 自检：改完必须还是一条完整的依赖
  if ! grep -qE "libc6 \(>= [0-9]+\.[0-9]+\)" "$DEB_CONFIG_YAML"; then
    warn "改写后的 libc6 依赖不完整：$(grep -n 'libc6' "$DEB_CONFIG_YAML" | head -1)"
  fi
}

deb_config_restore() {
  [ -n "${DEB_CONFIG_YAML:-}" ] || return 0
  if [ -f "$DEB_CONFIG_YAML.orig" ]; then
    mv -f "$DEB_CONFIG_YAML.orig" "$DEB_CONFIG_YAML"
  fi
}

pack_linux() {
  local bundle="$APP_DIR/build/linux/x64/release/bundle"
  [ -d "$bundle" ] || { err "没有 Linux bundle"; return 1; }
  mkdir -p "$DIST_DIR/linux"
  local ver; ver="$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$APP_DIR/pubspec.yaml")"

  info "打包 tar.gz..."
  ( cd "$bundle" && tar -czf "$DIST_DIR/linux/LocalSend-$ver-linux-x86-64.tar.gz" * ) || warn "tar.gz 失败"

  if [ -n "$DART" ]; then
    info "打包 deb（flutter_distributor）..."
    if command -v flutter_distributor >/dev/null 2>&1; then
      patch_deb_desktop_entry
      deb_config_patch_glibc "$bundle"
      local deb_log rc=0
      deb_log="$(mktemp)"
      ( cd "$APP_DIR" && flutter_distributor package --platform linux --targets deb ) >"$deb_log" 2>&1 || rc=1
      if [ "$rc" = "0" ]; then
        find "$APP_DIR/dist" -name "*.deb" -exec cp {} "$DIST_DIR/linux/" \; 2>/dev/null
      else
        warn "deb 打包失败，最后 20 行日志："
        tail -20 "$deb_log" >&2
      fi
      rm -f "$deb_log"
      deb_config_restore
    else
      warn "没装 flutter_distributor，跳过 deb。安装：dart pub global activate flutter_distributor"
    fi
  fi
  ok "Linux 产物已收集到 dist/linux/"
}

build_linux_native() {
  linux_build_deps_check || return 1
  ensure_rust || return 1
  ensure_rust_targets x86_64-unknown-linux-gnu
  info "编译 Linux release..."
  ( cd "$APP_DIR" && "$FLUTTER" build linux --release ) || return 1
  pack_linux
}

build_linux_via_lima() {
  local limactl=""
  for c in "$HOME/Develop/lima/bin/limactl" "$(command -v limactl 2>/dev/null)"; do
    [ -n "$c" ] && [ -x "$c" ] && { limactl="$c"; break; }
  done
  [ -n "$limactl" ] || { skip "本机没有 limactl，跳过 Linux（跨端编译）"; return 1; }
  "$limactl" list 2>/dev/null | grep -q "$LIMA_INSTANCE" || {
    skip "Lima 实例 '$LIMA_INSTANCE' 不存在，跳过 Linux（跨端编译）"
    echo "     创建方法：limactl start --name=$LIMA_INSTANCE --cpus=4 --memory=8 --disk=40 template://ubuntu-22.04"
    return 1
  }
  info "通过 Lima 实例 '$LIMA_INSTANCE' 编译 Linux..."
  # 宿主机 home 在 guest 里是只读挂载，所以先把源码复制到 guest 本地盘再构建
  local guest_script
  guest_script="$(mktemp)"
  cat > "$guest_script" << 'GUEST'
set -euo pipefail
SRC="$1"; DST="$HOME/localsend"; MODE="${2:-full}"; VER="${3:-}"
export FLUTTER_STORAGE_BASE_URL="${FLUTTER_STORAGE_BASE_URL:-https://storage.flutter-io.cn}"
export PATH="$HOME/sdk/flutter/bin:$HOME/.cargo/bin:$HOME/.pub-cache/bin:$PATH"
command -v flutter >/dev/null 2>&1 || { echo "guest 里没有 flutter SDK"; exit 1; }
rsync -a --delete \
  --exclude '/app/build/' --exclude '/app/.dart_tool/' --exclude '/build/' \
  --exclude '/target/' --exclude '/.dart_tool/' \
  "$SRC/" "$DST/"
# 先回到仓库 HEAD 的干净状态，再按需做 FOSS 裁剪（这样裁剪结果是确定的）
cd "$DST" && git checkout -- . 2>/dev/null || true
# rust-toolchain.toml 里列了 Apple 的 target，Linux 上根本用不到，
# 但 rustup 会去下载它们（static.rust-lang.org 在部分网络下连不上），
# 导致 cargo 直接失败。这里把 target 收窄成 Linux 的那个。
if [ -f "$DST/packages/localsend_isolates/rust-toolchain.toml" ]; then
  sed -i 's/^targets = \[.*\]/targets = ["x86_64-unknown-linux-gnu"]/' \
    "$DST/packages/localsend_isolates/rust-toolchain.toml" || true
fi
export RUSTUP_DIST_SERVER="${RUSTUP_DIST_SERVER:-https://rsproxy.cn}"
export RUSTUP_UPDATE_ROOT="${RUSTUP_UPDATE_ROOT:-https://rsproxy.cn/rustup}"
if [ "$MODE" = "foss" ]; then
  # guest 是 Linux，仓库自带的 remove_proprietary_dependencies.sh 用的是 GNU sed，可直接跑
  sh support/scripts/remove_proprietary_dependencies.sh >/dev/null 2>&1
fi
cd "$DST/app"
flutter pub get
flutter build linux --release

# deb（和 CI 一样用 flutter_distributor）
if command -v flutter_distributor >/dev/null 2>&1; then
  echo ">>> packaging deb"
  flutter_distributor package --platform linux --targets deb || echo "deb 打包失败"
fi

# AppImage（需要 appimage-builder，装在 guest 的 venv 里）
if [ -x "$HOME/venv/bin/appimage-builder" ]; then
  echo ">>> packaging AppImage"
  # appimage-builder 里写死的 github.com 下载地址在部分网络下连不上，
  # 统一换成 ghfast.top 代理（只改 guest 的 venv，不动仓库代码）
  for py in $(grep -rl 'https://github.com/' "$HOME/venv/lib/python3.10/site-packages/appimagebuilder/" --include="*.py" 2>/dev/null); do
    sed -i 's|"https://github.com/|"https://ghfast.top/https://github.com/|g' "$py"
  done
  cd "$DST"
  rm -rf AppDir && mkdir AppDir
  cp -r "$DST/app/build/linux/x64/release/bundle/"* AppDir/
  for s in 32 128 256; do
    mkdir -p "AppDir/usr/share/icons/hicolor/${s}x${s}/apps"
    cp "$DST/app/assets/img/logo-${s}.png" "AppDir/usr/share/icons/hicolor/${s}x${s}/apps/localsend.png"
  done
  install -Dm644 support/build/appimage/org.localsend.localsend_app.desktop \
    AppDir/usr/share/applications/org.localsend.localsend_app.desktop
  sed 's|http://archive.ubuntu.com/ubuntu/|https://mirrors.aliyun.com/ubuntu/|g; s|http://security.ubuntu.com/ubuntu/|https://mirrors.aliyun.com/ubuntu/|g' \
    support/build/appimage/AppImageBuilder_x86_64.yml > AppImageBuilder.yml
  APP_VERSION="$VER" "$HOME/venv/bin/appimage-builder" --recipe AppImageBuilder.yml || echo "AppImage 打包失败"
fi
GUEST
  local guest_mode="full"
  local guest_ver
  guest_ver="$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$APP_DIR/pubspec.yaml")"
  [ "$DO_FOSS" = "1" ] && guest_mode="foss"
  "$limactl" shell "$LIMA_INSTANCE" -- bash -s -- "$REPO_ROOT" "$guest_mode" "$guest_ver" < "$guest_script"
  local guest_rc=$?
  rm -f "$guest_script"
  if [ "$guest_rc" != "0" ]; then
    err "Lima 里的 Linux 编译失败"
    return 1
  fi

  # 把产物取回宿主机（注意：guest 里的 $HOME 和宿主机不一样，要问 guest 要）
  local guest_home
  guest_home="$("$limactl" shell "$LIMA_INSTANCE" -- bash -lc 'echo $HOME' 2>/dev/null | tr -d '\r\n')"
  [ -n "$guest_home" ] || guest_home="$HOME"
  local ver; ver="$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$APP_DIR/pubspec.yaml")"
  mkdir -p "$DIST_DIR/linux"
  rm -rf "$DIST_DIR/linux/bundle"
  "$limactl" copy "$LIMA_INSTANCE:$guest_home/localsend/app/build/linux/x64/release/bundle" "$DIST_DIR/linux/bundle" >/dev/null 2>&1 \
    || { warn "取回 bundle 失败（guest 路径：$guest_home/localsend/...）"; return 1; }
  ( cd "$DIST_DIR/linux/bundle" && tar -czf "$DIST_DIR/linux/LocalSend-$ver-linux-x86-64.tar.gz" * ) \
    || warn "tar.gz 失败"
  rm -rf "$DIST_DIR/linux/bundle"

  # deb / AppImage 在 guest 里打的，取回来
  "$limactl" copy "$LIMA_INSTANCE:$guest_home/localsend/app/dist" "$DIST_DIR/linux/appdist" >/dev/null 2>&1
  find "$DIST_DIR/linux/appdist" -name "*.deb" -exec cp {} "$DIST_DIR/linux/" \; 2>/dev/null
  rm -rf "$DIST_DIR/linux/appdist"
  "$limactl" copy "$LIMA_INSTANCE:$guest_home/localsend/LocalSend-$ver-linux-x86-64.AppImage" "$DIST_DIR/linux/" >/dev/null 2>&1 \
    || warn "AppImage 没取回来（guest 里可能没装 appimage-builder）"

  ok "Linux 产物已收集到 dist/linux/"
}

build_linux_via_wsl() {
  need_cmd wsl.exe || { skip "没有 WSL，跳过 Linux（跨端编译）"; return 1; }
  wsl.exe -l -q 2>/dev/null | grep -qi "$WSL_DISTRO" || {
    skip "WSL 发行版 '$WSL_DISTRO' 不存在，跳过 Linux（跨端编译）"
    return 1
  }
  info "通过 WSL2 ($WSL_DISTRO) 编译 Linux..."
  wsl.exe -d "$WSL_DISTRO" -- bash -lc "
    set -e
    cd '$REPO_ROOT/app'
    flutter pub get
    flutter build linux --release
  " || { err "WSL 里的 Linux 编译失败"; return 1; }
  ok "Linux 产物已收集到 dist/linux/"
}

# ------------------------------------------------------- Windows 构建 ----
build_windows() {
  # Flutter 硬性限制：只能在 Windows 宿主上编译 Windows 端
  if [ "$HOST" != "windows" ]; then
    skip "Windows 端无法在 $HOST 上编译 —— Flutter 明确要求 Windows 宿主"
    echo "     可选方案："
    echo "       1) 在 Windows 机器 / 云主机上跑本脚本"
    echo "       2) 用仓库里的 CI：.github/workflows/build_windows_*.yml"
    echo "       3) 用 Windows 虚拟机（VMware/Parallels/VirtualBox/UTM）再跑本脚本"
    return 0
  fi
  need_cmd cmake || { err "Windows 上需要 cmake（Visual Studio 自带或单独安装）"; return 1; }
  ensure_rust || return 1
  ensure_rust_targets x86_64-pc-windows-msvc
  info "编译 Windows release..."
  ( cd "$APP_DIR" && "$FLUTTER" build windows --release ) || return 1
  mkdir -p "$DIST_DIR/windows"
  local bundle="$APP_DIR/build/windows/x64/runner/Release"
  if [ -d "$bundle" ]; then
    ( cd "$bundle" && zip -qr "$DIST_DIR/windows/LocalSend-windows-x64.zip" . ) 2>/dev/null \
      || warn "zip 打包失败"
  fi
  ok "Windows 产物已收集到 dist/windows/"
}

# ------------------------------------------------------------- 收尾 ----
write_checksums() {
  [ -d "$DIST_DIR" ] || return 0
  info "生成校验和..."
  ( cd "$DIST_DIR" && find . -type f ! -name "SHA256SUMS.txt" ! -name "README.md" | sort \
      | while read -r f; do
          if command -v sha256sum >/dev/null 2>&1; then
            sha256sum "$f" | sed 's|\./||'
          else
            shasum -a 256 "$f" | sed 's|\./||'
          fi
        done > SHA256SUMS.txt )
}

# --------------------------------------------------------------- 主流程 ----
FOSS_APPLIED=0
cleanup() {
  macos_restore_signing
  macos_restore_packageresolved
  deb_config_restore
  if [ "$FOSS_APPLIED" = "1" ]; then
    info "还原 FOSS 裁剪..."
    ( cd "$REPO_ROOT" && git checkout -- \
        app/lib app/pubspec.yaml pubspec.lock \
        app/macos/Podfile.lock \
        app/macos/Flutter/GeneratedPluginRegistrant.swift \
        app/test/mocks.mocks.dart ) >/dev/null 2>&1
  fi
  if [ "$DO_HIDE_DONATION" = "1" ]; then
    ( cd "$REPO_ROOT" && git checkout -- app/lib/pages/tabs/settings_tab.dart ) >/dev/null 2>&1
  fi
}
trap cleanup EXIT

# ------------------------------------------------------ 工具链自检 ----
doctor() {
  echo
  info "===== 工具链自检 ====="

  printf '  Flutter          : '
  if [ -n "$FLUTTER" ]; then
    echo "$("$FLUTTER" --version 2>/dev/null | head -1 | sed 's/Flutter //')  [$FLUTTER]"
  else
    echo "缺失"
  fi

  printf '  Dart             : '
  [ -n "$DART" ] && "$DART" --version 2>&1 | head -1 || echo "缺失"

  printf '  Rust             : '
  if need_cmd cargo; then
    echo "$(cargo --version 2>/dev/null | awk '{print $2}')  (工程要求 $RUST_VERSION)"
  else
    echo "缺失（需要 rustup）"
  fi

  printf '  JDK              : '
  if [ -n "${JAVA_HOME:-}" ]; then echo "$JAVA_HOME"; else echo "未设置 JAVA_HOME"; fi

  printf '  Android SDK      : '
  if sdk="$(android_sdk_dir)"; then
    echo "$sdk"
    printf '    platform %-5s : ' "$ANDROID_COMPILE_SDK"
    [ -d "$sdk/platforms/android-$ANDROID_COMPILE_SDK" ] && echo "OK" || echo "缺（sdkmanager 可装）"
    printf '    build-tools   : '
    [ -d "$sdk/build-tools/$ANDROID_BUILD_TOOLS" ] && echo "OK" || echo "缺（sdkmanager 可装）"
    printf '    ndk            : '
    [ -d "$sdk/ndk/$ANDROID_NDK" ] && echo "OK" || echo "缺（sdkmanager 可装）"
  else
    echo "缺失"
  fi

  case "$HOST" in
    macos)
      printf '  Xcode            : '
      if need_cmd xcodebuild; then
        echo "$(xcodebuild -version 2>/dev/null | head -1)  SDK $(xcrun --sdk macosx --show-sdk-version 2>/dev/null)"
        printf '  CocoaPods        : '
        if need_cmd pod; then echo "$(pod --version 2>/dev/null)"; else echo "缺失（gem install cocoapods）"; fi
      else
        echo "缺失"
      fi
      ;;
    linux)
      printf '  Linux 依赖        : '
      linux_build_deps_check >/dev/null 2>&1 && echo "OK" || echo "缺（见上面提示）"
      ;;
    windows)
      printf '  Visual Studio    : '
      if [ -n "${PROGRAMFILES:-}" ] && ls "$PROGRAMFILES/Microsoft Visual Studio" >/dev/null 2>&1; then
        echo "已安装"
      else
        echo "缺失（需要 VS 2022 + C++ 桌面开发工作负载）"
      fi
      ;;
  esac

  printf '  Linux 跨端        : '
  case "$HOST" in
    macos)   [ -x "$HOME/Develop/lima/bin/limactl" ] && echo "Lima 可用" || echo "无（装 Lima 后可跨端编译）" ;;
    windows) need_cmd wsl.exe && echo "WSL 可用" || echo "无" ;;
    *)       echo "本机原生支持" ;;
  esac

  echo
  info "===== 各目标可行性 ====="
  local t
  for t in ${TARGETS//,/ }; do
    case "$t" in
      android) printf '  %-8s : ' android; echo "任意宿主 ✔" ;;
      macos)   printf '  %-8s : ' macos
               [ "$HOST" = macos ] && echo "本机 ✔（SDK 太老时需要 --foss）" || echo "需要 macOS 宿主 ✘" ;;
      linux)   printf '  %-8s : ' linux
               case "$HOST" in
                 linux)   echo "本机 ✔" ;;
                 macos)   echo "需 Lima 虚拟机（脚本会自动找）" ;;
                 windows) echo "需 WSL2（脚本会自动找）" ;;
               esac ;;
      windows) printf '  %-8s : ' windows
               [ "$HOST" = windows ] && echo "本机 ✔" || echo "需要 Windows 宿主 ✘" ;;
    esac
  done
  echo
}

if [ "$DO_CHECK_ONLY" = "1" ]; then
  doctor
  exit 0
fi

if [ "$DO_CLEAN" = "1" ]; then
  info "flutter clean..."
  ( cd "$APP_DIR" && "$FLUTTER" clean ) >/dev/null 2>&1
fi

info "Flutter：$("$FLUTTER" --version 2>/dev/null | head -1)"
run_codegen || die "代码生成失败"

# --foss 是全目标生效的裁剪，放在这里统一应用
apply_foss
hide_donation_entry
# 老 Xcode 兼容补丁（必须在 pub get 之后打，pub 可能覆盖插件源码）
patch_connectivity_plus
# 兜底：任何一次 pub get 之后都再确认一次 FRB 版本，绝不产出坏包
verify_frb_version || die "flutter_rust_bridge 版本不一致，已中止（避免产出启动即报错的包）"
# 依赖变过就清掉旧的 Dart/AOT 产物
clean_dart_artifacts

has_target android && build_android
has_target macos   && build_macos
if has_target linux; then
  case "$HOST" in
    linux)   build_linux_native ;;
    macos)   build_linux_via_lima ;;
    windows) build_linux_via_wsl ;;
  esac
fi
has_target windows && build_windows

write_checksums

echo
ok "全部完成。产物在：$DIST_DIR"
find "$DIST_DIR" -type f \( -name '*.apk' -o -name '*.dmg' -o -name '*.deb' -o -name '*.AppImage' -o -name '*.tar.gz' -o -name '*.zip' \) 2>/dev/null | sort | sed 's|^|  |'
