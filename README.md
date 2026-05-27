# ApkShellBridge

ApkShellBridge 是一个用于 Android APK 加壳实验的 Gradle 工程和重打包脚本。它把目标 APK 加密后放进壳 APK 的 assets 中，运行时由壳 Application 解密、加载目标 APK 的 dex、资源和 native library。

> 仅用于你自己拥有或已获得授权的 APK 的兼容性研究、加固实验和学习。不要用于绕过授权、篡改第三方应用或分发未授权 APK。

## 项目结构

```text
.
├── app/                  # 壳 APK 的 Android 工程
├── apks/                 # 放待测试 APK 的目录，不提交 APK 文件
├── gradle/               # Gradle wrapper
├── repack.sh             # APK 加壳和重打包脚本
└── README.md
```

## 使用方法

先准备 Android SDK、Android build-tools、JDK 和 adb。脚本会从 `ANDROID_HOME/build-tools` 中自动选择最新的 build-tools；如果本机没有设置 `JAVA_HOME`，会尝试使用脚本内的默认 JDK 路径。

把要测试的原 APK 放到项目根目录的 `apks/` 文件夹，例如：

```bash
cp /path/to/source.apk apks/
```

执行重打包：

```bash
./repack.sh apks/source.apk
```

生成后的壳 APK 会和传入的原 APK 放在同一个目录：

```text
apks/<package-name>-shell-release.apk
```

安装到手机：

```bash
adb install -r apks/<package-name>-shell-release.apk
```

每次打包后会生成 Manifest 兼容性报告：

```text
app/build/manifest-compat-report.txt
```

如果报告显示 `clean`，表示脚本当前关注的 Manifest 关键字段没有发现差异。如果出现 warnings，需要优先检查这些字段是否会影响目标 App 的启动、Service、Provider、权限或资源加载。

首次运行时，如果项目根目录没有 `shell.keystore`，脚本会自动生成一个本地测试签名。这个 keystore 已经被 `.gitignore` 忽略，不应该上传到 GitHub。

## 实现原理

整体流程分为构建期和运行期。

构建期由 `repack.sh` 完成：

1. 使用 `aapt2 dump badging/xmltree/resources` 读取原 APK 的包名、版本号、Application 类、权限、组件声明和资源 ID。
2. 将原 APK 做简单 XOR 加密，写入壳工程的 `app/src/main/assets/libcore_jni.so`。
3. 修改壳工程的 `applicationId`、版本号和 `ShellApp` 中的目标 Application 类名。
4. 根据原 APK 的 Manifest 重新生成壳 APK 的 `AndroidManifest.xml`。
5. 为 Manifest 中引用到的资源生成临时 stub 资源，让壳工程可以通过 AAPT 编译。
6. 编译完成后，直接 patch 壳 APK 的二进制 Manifest，把 Manifest 资源 ID 改回原 APK 的资源 ID。
7. zipalign、签名，并输出到原 APK 所在目录。

运行期由 `ShellApp` 完成：

1. 从 assets 中读取加密 payload，解密为 `files/payload.apk`。
2. 解压目标 APK 中匹配当前 ABI 的 native library。
3. 使用 `DexClassLoader` 加载目标 APK 的 dex。
4. 替换当前进程 `LoadedApk` 的 ClassLoader。
5. 将目标 APK 路径注入资源加载链路，让目标 App 能访问自己的资源。
6. 反射创建目标 Application，替换 `mInitialApplication` 和 `mApplication`，再调用目标 Application 的 `onCreate()`。

## 已解决的问题

这个项目目前重点处理了 Manifest 重建导致的兼容性问题：

- 保留原 APK 的权限、feature、activity、service、receiver、provider 和 `activity-alias`。
- 保留 `android:process`，支持多进程 App。
- 保留 `foregroundServiceType` 和 `<property>`，避免 Android 14 上前台服务启动失败。
- 保留 `meta-data android:resource`，减少 SDK、Provider、Widget 等初始化异常。
- 保留 theme、label、icon、banner 等 Manifest 资源引用，并在最终 APK 中 patch 回原 APK 资源 ID。
- 支持 `@android:style/...` 这类 framework 资源。
- 生成 Manifest 兼容性报告，方便测试其他 APK 时快速发现字段差异。
- 输出 APK 和输入 APK 放在同一目录，便于批量测试。

之前在 v2rayNG 上遇到的两个典型问题已经覆盖：

- AppCompat theme 资源 ID 丢失导致启动崩溃。
- VPN Service 缺少 `foregroundServiceType="specialUse"` 导致 `MissingForegroundServiceTypeException`。

## 仍可能存在的问题

这个项目还不是通用 APK 加固方案，下面这些场景仍可能失败：

- 只支持单个 APK；split APK、动态特性模块、Play Feature Delivery 还没有处理。
- 目标 App 如果校验自身签名、安装来源、APK 路径或完整性，可能会拒绝运行。
- 重新签名后，不能直接覆盖安装原签名应用，除非卸载原应用或使用同一签名。
- 部分 App 对 ContentProvider 初始化时机、ClassLoader、Resources 或 hidden API 行为很敏感，仍可能在特定 ROM 或 Android 版本上失败。
- native library 加载路径已经做了处理，但复杂 ABI、动态加载 so、运行时解压资源等场景仍需要单独调试。
- Manifest 解析基于 `aapt2 dump` 输出和当前脚本内的字段映射，不等价于完整二进制 XML 反编译器。
- Manifest 兼容性报告只检查脚本关注的关键字段，不代表所有 Manifest 行为完全一致。
- payload 只是 XOR 加密，不具备真正的抗逆向能力。
