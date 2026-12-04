# Windows Android APK 打包手册

供操作人员或 AI 工具在 Windows PowerShell 中执行。默认任务是从当前工作区生成可覆盖安装的 Android release APK。分析、测试和安装可按任务需要单独执行。

## 1. 检查工作目录和工具链

```powershell
Set-Location 'D:\workspace\dswork\bike_computer'  # 其他机器填实际仓库路径
git status --short
Get-Command flutter | Select-Object Source
flutter --version
flutter doctor -v
Test-Path -LiteralPath 'D:\tmp\dist\gradle-9.3.1-all.zip'
```

- 当前机器使用 `D:\flutter`（Flutter 3.47.9、Dart 3.13.7）、`D:\jdk\jdk-17.0.20.1+1`、`D:\android-sdk` 和 `D:\migrated-sdk\gradle`（`GRADLE_USER_HOME`）。以 `flutter doctor -v` 显示的 Android SDK 和 Java 路径为准，确认 Android 工具链正常。仅打 Android 包时可忽略 Windows 桌面工具链和未连接手机的提示。
- Android 工具链需 SDK Platform 36、Build-Tools 36.0.0 和 NDK 28.2.13676358。版本号与构建号从 `pubspec.yaml` 读取。
- `android/gradle/wrapper/gradle-wrapper.properties` 指向本地 Gradle 9.3.1 ZIP。若新机器或新环境没有该文件，从可信来源取得同版本 ZIP，放到配置指定位置。其他盘符可在本机调整 Wrapper 的文件 URI，避免提交机器专用路径。若 Wrapper 缓存已解压，ZIP 缺失也可能正常启动，迁移时仍应准备该归档。
- `android/gradlew.bat` 和 `android/gradle/wrapper/gradle-wrapper.jar` 属于 Git 忽略文件。新检出时可由 Flutter 的 Android 构建步骤补齐。有这两个文件时，可在 `android` 目录单独运行 `.\gradlew.bat --version`，确认显示 Gradle 9.3.1 和 JDK 17。

## 2. 确认本地配置

```powershell
Test-Path -LiteralPath '.\local_config.json'
Test-Path -LiteralPath '.\android\key.properties'
```

- 使用已有的 `local_config.json`。其中 `LVBU_MOTOR_IMEI` 应为对应电机的 15 位 IMEI。地图功能按实际环境配置 `RIDE_MAP_TILE_KEY`、`RIDE_MAP_SECRET_KEY`，或自定义图源 `RIDE_MAP_TILE_URL`。缺文件时向维护者取得所需配置。仅在明确需要无配置的测试包时，才省略 `--dart-define-from-file`，并在交付时注明。
- 需要覆盖已安装版本时，使用原包对应的签名配置和密钥库。确认 `android/key.properties` 中的 `storeFile` 指向现有密钥库。构建脚本在该配置文件缺失时会回退到 debug 签名，所以可覆盖安装的交付包应在此处提前确认。
- 本地配置、密钥库和原始构建日志留在本机。只分享脱敏后的错误摘要。详细日志可能含编译参数，APK 也会包含通过 Dart define 编译进去的值。

## 3. 获取依赖并打包

在仓库根目录逐步执行。任何命令返回非零退出码时，先处理该步骤的错误。每次只运行一个构建，同一工作区内等待上一次构建退出后再重试。

```powershell
flutter pub get
if ($LASTEXITCODE -ne 0) { throw 'flutter pub get failed' }
```

若还要求验证代码，在打包前单独运行 `flutter analyze` 和 `flutter test`，分别记录结果。

```powershell
if (-not (Test-Path -LiteralPath '.\local_config.json' -PathType Leaf)) {
    throw 'Missing local_config.json'
}
if (-not (Test-Path -LiteralPath '.\android\key.properties' -PathType Leaf)) {
    throw 'Missing android/key.properties for a signed delivery build'
}
New-Item -ItemType Directory -Force -Path '.\output' | Out-Null
$buildStarted = Get-Date
$buildLog = ".\output\android-release-$($buildStarted.ToString('yyyyMMdd-HHmmss')).log"
flutter build apk --release --no-pub --dart-define-from-file=local_config.json 2>&1 |
    Tee-Object -FilePath $buildLog
$buildExitCode = $LASTEXITCODE
if ($buildExitCode -ne 0) { throw "APK build failed ($buildExitCode). See $buildLog" }

$apk = Get-Item -LiteralPath '.\build\app\outputs\flutter-apk\app-release.apk' -ErrorAction Stop
if ($apk.Length -eq 0 -or $apk.LastWriteTime -lt $buildStarted) {
    throw "APK is empty or predates this build. See $buildLog"
}
$apk | Select-Object FullName, Length, LastWriteTime
Get-FileHash -Algorithm SHA256 -LiteralPath $apk.FullName
```

保留 `--no-pub`，这样日志能区分依赖解析和打包失败。`$buildStarted`、退出码和 APK 时间戳要对应同一次执行。若只有 APK 时间检查失败，先核对本次日志是否报告成功，以及 Gradle 是否复用了产物，再决定是否清理和重建。

## 4. 卡住时怎么处理

若 AI 工具的终端调用有较短超时，用可继续轮询的终端会话执行。一次轮询到时可以返回会话 ID，再查同一次任务。超时后先确认原进程是否仍在运行，避免叠加新构建。

1. `Running Gradle task 'assembleRelease'...` 期间可能长时间没有新输出。在另一个 PowerShell 窗口查看本次日志的时间和末尾，观察任务管理器中相关 Java、Dart 或原生编译进程的 CPU、磁盘和网络活动。首次下载依赖或编译原生插件通常更慢。

   ```powershell
   Get-ChildItem '.\output\android-release-*.log' |
       Sort-Object LastWriteTime -Descending |
       Select-Object -First 1 -Property FullName, LastWriteTime, Length
   # 确认日志属于这次任务后，再查看末尾
   Get-Content -LiteralPath '<本次日志的完整路径>' -Tail 50
   ```

2. 日志连续约 10 分钟无更新且相关进程无明显活动时，检查 Gradle daemon 日志。路径通常为 `$env:GRADLE_USER_HOME\daemon\9.3.1\daemon-*.out.log`，未设置该变量时默认位于用户目录的 `.gradle` 下。优先找第一个明确的错误。

   | 现象 | 处理 |
   | --- | --- |
   | Flutter 等待 startup lock | 检查是否有其他 Flutter 命令占用同一 SDK。先等待对应任务退出。 |
   | Gradle ZIP 找不到或解压失败 | 核对 Wrapper 配置、ZIP 路径和文件完整性，再执行 Wrapper 版本检查。 |
   | 仓库下载超时、TLS 或代理报错 | 根据日志中的实际主机检查连接及代理。Gradle ZIP 在本地时，其他依赖仍可能需要联网。 |
   | SDK、NDK、许可证或 Java 路径报错 | 对照 `flutter doctor -v` 修复对应组件，再重试。许可证问题用 `flutter doctor --android-licenses` 处理。 |
   | Gradle 锁等待 | 根据日志定位持锁进程，等待同一 Gradle 缓存上的其他任务结束。 |
   | 签名失败 | 核对已有密钥库、别名和对应凭据。保留原签名以便覆盖安装。 |
   | Kotlin 插件兼容性提示或图标 tree-shaking 信息 | 这些提示可出现在正常构建中。继续观察退出码和后续错误。 |

3. 仍无进展时，在原终端用 Ctrl+C 取消本次构建，并确认相关任务已退出。若怀疑 daemon 卡住，且没有其他项目正在使用同一 Gradle 用户目录，从 `android` 运行 `.\gradlew.bat --stop`。回到仓库根目录重新执行第 3 节打包命令一次，可在 `--release` 后加 `--verbose` 并使用新的日志。保留原本的 Dart define 参数，因为直接执行 `assembleRelease` 可能漏掉本地配置。
4. 仅在日志指向生成文件或项目缓存异常时，执行 `flutter clean` 后从 `flutter pub get` 重新开始。保留全局依赖缓存和签名文件。重试仍失败时，记录阻塞阶段、退出码或取消状态、首条关键错误及本地日志路径。

## 5. 验收与可选安装

本次构建退出码为 0、APK 存在且通过签名验证后，报告路径、版本、大小和 SHA-256。可用 Android SDK 工具核对包名 `com.wepower.bike_computer` 和实际签名证书。

```powershell
$buildTools = Join-Path $env:ANDROID_HOME 'build-tools\36.0.0'
& (Join-Path $buildTools 'apksigner.bat') verify --print-certs $apk.FullName
if ($LASTEXITCODE -ne 0) { throw 'APK signature verification failed' }
& (Join-Path $buildTools 'aapt.exe') dump badging $apk.FullName | Select-Object -First 1
```

需要覆盖安装时，先运行 `adb devices -l` 确认目标设备为 `device` 状态，再执行 `adb -s <设备序列号> install -r <APK路径>`，以输出 `Success` 为准。若提示签名不匹配，找回原签名重新打包，保留设备上的应用数据。

交给另一个 AI 的指令可以直接使用这一句。

> 请按 `docs/android-build.md` 在当前工作区打 Android release APK，使用现有本地配置和签名。按同一会话跟进至结束，卡住时按手册收集证据再决定是否重试。最后报告退出码、产物路径、版本、SHA-256 和签名验证结果。若失败，给出脱敏后的首条关键错误及本地日志路径。
