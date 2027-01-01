# TCL 灵控电视适配与局域网在线更新

面向 TCL 85T7G（灵控桌面 Lingkong UI）等 Android TV 的一键打包与局域网 OTA 说明。

## 一句「打包」的约定

在本仓库上下文中让 Agent 执行「打包」时，直接运行：

```bash
python3 client/tool/build_tcl_lan.py [--notes "本次更新说明"]
```

完成后电视端更新方式：
- 已安装过同证书且带局域网更新地址的包：进入 `设置 → 关于 → 软件更新` 检查更新 → 下载 → 安装（App 启动时也会后台静默检查更新状态，不会自动下载或打断播放）。
- 首次安装或从官方证书包切换：需先用局域网下载链接在电视浏览器 / U 盘 / 推送工具手动安装一次。若电视上有不同证书签名的旧 StreamBox，需先卸载（会清除本机设置与历史）。

## 本机依赖（不提交到仓库）

- Flutter SDK 3.47.5：默认 `~/development/flutter`（可用 `--flutter-root` 覆盖）
- JDK 21：默认 `~/development/jdk21/Contents/Home`（可用 `--java-home` 覆盖）
- Android SDK：默认 `/tmp/guga-android-sdk`（含 Android 36、build-tools；可用 `--sdk` 或 `ANDROID_HOME` 覆盖）
- 固定签名证书：`~/.streambox-tcl/signing.env` 指向的 `keystore.jks`（权限 600，**不要换证书**，客户端会校验新包与已装包证书指纹一致）

## 脚本行为

1. 版本号自增：持久化在 `~/.streambox-tcl/version-code.json`，`versionCode` 每次递增，`versionName` 默认 `<pubspec 基础版本>-tcl.<序号>`，经 `client/android/local.properties` 的 `tclVersionCode` / `tclVersionName` 传给 Gradle（见 `client/android/app/build.gradle.kts`），不改写 `pubspec.yaml`。
2. 局域网镜像：通过 `--dart-define=STREAMBOX_UPDATE_URL=http://<Mac局域网IP>:<port>/update.json` 编译进包。`AppUpdates.validateUrl` 仅在配置了 `http://` 镜像时放行**同一主机**的 HTTP 请求，默认公网镜像仍强制 HTTPS。桌面端更新与 `releasePageOf` 仍只用官方 HTTPS 流程。
3. 灵控卡片：`MainActivity` 声明 `beidouui_icon` 指向 `assets/streambox_tcl_card.png`（306×196 满版直角卡片，官方 Logo 与矢量字标，名称画在像素内），标准 `android:banner` 与 `LEANBACK_LAUNCHER` 保留。
4. 产物与服务：APK 与 `update.json` 写入仓库根目录 `dist/`（已 gitignore），`client/tool/serve_tcl_lan.py` 在 `18082` 端口常驻提供下载（支持 Range 和 `no-store`），构建末尾会自动从局域网 IP 拉取 `update.json` 并请求 APK Range 分块做自检。
