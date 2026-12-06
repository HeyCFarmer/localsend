# 一键编译脚本（build_all）

`support/scripts/build_all.sh`（+ Windows 的 `build_all.ps1` 包装）可以在
macOS / Linux / Windows 任一宿主上跑，一次把能出的包都出出来。

```bash
support/scripts/build_all.sh --check            # 只做工具链自检，不编译
support/scripts/build_all.sh                    # 编译当前宿主能做的全部
support/scripts/build_all.sh --targets=android,macos
support/scripts/build_all.sh --foss             # 裁掉内购（捐赠入口保留，改网页链接）
support/scripts/build_all.sh --hide-donation    # 额外把设置里的捐赠入口也藏掉
support/scripts/build_all.sh --split-apk        # Android 按 ABI 拆分（同时也出通用包）
support/scripts/build_all.sh --clean            # 先 flutter clean
support/scripts/build_all.sh --pub-source=<url> # 显式指定 pub 解析用的源
```

Windows（需要 Git for Windows 提供的 Git Bash）：

```powershell
powershell -ExecutionPolicy Bypass -File support\scripts\build_all.ps1
powershell -ExecutionPolicy Bypass -File support\scripts\build_all.ps1 -Check
```

产物统一收集到仓库根目录的 `dist/<平台>/`，并生成 `dist/SHA256SUMS.txt`
（`dist/` 已在 .gitignore 里，不进版本库）。

## 各宿主能出什么

| 宿主 | Android | macOS | Linux | Windows |
|---|---|---|---|---|
| macOS | ✔ | ✔ | ✔（走 Lima 虚拟机） | ✘ 需 Windows 宿主 |
| Linux | ✔ | ✘ 需 macOS 宿主 | ✔ | ✘ 需 Windows 宿主 |
| Windows | ✔ | ✘ 需 macOS 宿主 | ✔（走 WSL2） | ✔ |

这是 Flutter 本身的硬限制：`flutter build macos` / `flutter build linux` /
`flutter build windows` 分别只认自己的宿主系统，只有 `flutter build apk`
可以在任意宿主上编。所以「一台机器出四端」必须借助虚拟机
（macOS→Linux 用 Lima，Windows→Linux 用 WSL2），或者直接用仓库里的 CI
（`.github/workflows/build_*_*.yml`）。

## 需要的前置条件

| 目标 | 依赖 |
|---|---|
| 全部 | Flutter（`.fvmrc` 指定版本）、Rust（`rust-toolchain.toml` 指定版本） |
| Android | JDK 17、Android SDK（platform + build-tools + NDK，版本见脚本里的常量） |
| macOS | Xcode、CocoaPods |
| Linux | clang、cmake、ninja、pkg-config、libgtk-3-dev、libayatana-appindicator3-dev、lld、dpkg-dev |
| Windows | Visual Studio 2022（含 C++ 桌面开发工作负载） |

`--check` 会把这些逐项检查一遍并给出对应的安装命令。

## 脚本自动处理的坑

这些是直接照着现有工程编译时实际踩到的，脚本都做了处理：

- **`PUB_HOSTED_URL` 和 `pubspec.lock` 不一致会让 pub 重新解析整个依赖树**，
  锁定版本被升级（例如 `flutter_rust_bridge` 2.12.0 → 2.13.0），打出来的包
  一启动就抛 `Bad state: codegen version should be the same as runtime version`。
  脚本会把 pub 源切回 lock 里记录的那个，并**硬校验**版本，不一致直接中止，
  绝不产出坏包。
- **Flutter 的增量构建不会因为「依赖版本变了」而重新生成 AOT 快照**
  （`app.so` / `libapp.so`），会把上一次的产物打进包里。依赖图一变，
  脚本就清掉 Dart 侧产物强制重编（Rust / Gradle 的缓存保留，不影响速度）。
- **`Package.resolved` v3 只有 Xcode 16 认**，老 Xcode 会报
  `unknown 'PinsStorage' version '3'`。脚本自动降级到 v2 并在结束后还原。
- **工程里写死了上游作者的 `DEVELOPMENT_TEAM`**，没有对应证书时 macOS 编译
  会失败。脚本临时切成 ad-hoc 签名并在结束后还原，产物用
  `codesign --deep --force --sign -` 重新签名。
- **`connectivity_plus` 用了 macOS 26 才有的 `NWPath.isUltraConstrained`**，
  老 Xcode 编不过。脚本每次构建前都会重新绕开（pub 可能覆盖插件源码）。
- **`in_app_purchase_storekit` 需要 macOS 15+ SDK**，老 Xcode 编不过。
  用 `--foss` 裁掉内购依赖即可绕开（也就是 F-Droid 那一版）。
- **Linux 虚拟机里 `rust-toolchain.toml` 列着 Apple 的 target**，rustup 会去
  下载它们，连不上 `static.rust-lang.org` 就直接失败。脚本会把 target 收窄成
  Linux 的那个。
- **`--split-per-abi` 不会重建通用 APK**，直接 `cp *.apk` 会把上一次的旧包
  当成这次的产物收进去。脚本先删残留再构建，拆分包和通用包各出一次。

## 编译时的噪音（都不是错误）

| 输出 | 来源 | 说明 |
|---|---|---|
| `N packages have newer versions incompatible with dependency constraints.` + `Try 'flutter pub outdated'` | pub | 正常提示：pub.dev 上有更新的版本，但不满足 pubspec.yaml 的版本约束，所以保持锁定版本。看详情用 `flutter pub outdated` |
| `unarchiveTopLevelObjectWithData was deprecated in macOS 10.14` | `Defaults` pod | 第三方库用了废弃 API，能正常编译运行 |
| `no rule to process file ... PrivacyInfo.xcprivacy of type 'text.xml'` | `photo_manager` pod | `.xcprivacy` 隐私清单是 Xcode 16+ 的格式，Xcode 15 不认识，只是不打包这个文件，不影响功能 |
| `converting function value ... loses global actor 'MainActor'` | `app/macos/Runner/AppDelegate.swift` | `handleFlutterCall` 标了 `@MainActor`，而 `setMethodCallHandler` 要的是非隔离闭包 → Swift 6 并发警告。macOS 上方法通道本来就在主线程回调，实际无影响 |

判断构建是否成功只看最后一行：`✓ Built build/macos/Build/Products/Release/LocalSend.app`

## FOSS 变体（`--foss`）

`--foss` 会执行仓库自带的 `support/scripts/remove_proprietary_dependencies.sh`，
去掉 `in_app_purchase` 内购依赖：

- 捐赠入口保留，但按钮从「去应用商店打赏」变成 Github Sponsors / Ko-fi 网页链接
  （`--hide-donation` 可以把设置里的入口整个藏掉）
- 被打掉的 4 个「商品」全是打赏，代码里没有任何付费解锁逻辑，
  所以收发、发现、截屏、分享、快速保存等功能完全不受影响
- Android 的 `in_app_purchase_android` 会连带去掉 Google Play Billing 库

> 注意：那个脚本是按 GNU sed 写的，在 macOS 上不生效，脚本里另外补了一次
> BSD sed 的等价操作。

## 本机（macOS 14 / Intel）额外做的事

这台机器上网络到 crates.io / gradle / raw.githubusercontent.com 都比较慢，
另外 Xcode 15.0.1 的 SDK 偏老，所以还配了这些（都在用户级配置里，不进仓库）：

- `~/.zshrc`：`FLUTTER_STORAGE_BASE_URL`、`PUB_HOSTED_URL`、`GEM_HOME`、
  `RUSTUP_DIST_SERVER`
- `~/.cargo/config.toml`：crates.io 换成 rsproxy 稀疏索引
- `~/.gradle/init.gradle`：google() / mavenCentral() 前插国内镜像
- `git config --global url.<...>.insteadOf`：工程用到的 GitHub 仓库走代理
- `~/.gem`：CocoaPods 1.16.2（系统 Ruby 2.6 需要给 `pod` 加 `require 'logger'`，
  并把 CocoaPods 的 HTTP 超时从 10s 放宽到 60s）
- Android 本地自签名密钥库 `~/.localsend-keys/`，配置在
  `app/android/local.properties` 的 `meglobal.*`（该文件已在 .gitignore 里）
- Linux 构建在 Lima（`~/Develop/lima`）的 Ubuntu 22.04 虚拟机里完成
