# 实时字幕（iPhone 16 Plus 本地双语字幕 App）

> 本工程已修复 `project.yml`（Info.plist 被覆盖）、scheme 缺失、IPA 打包方式等 3 处会导致失败的问题。
> 完整的分步操作说明见 **`打包与安装指南.md`**。

本工程包用于通过 **GitHub Actions 云端 macOS** 自动编译生成未签名的 `RealTimeSubtitle.ipa`，再在 **Windows 电脑** 上用 Sideloadly / AltServer 安装到 iPhone 16 Plus。

## 目录结构

- `Sources/RealTimeSubtitleApp.swift`：完整 SwiftUI 源码（本地语音识别 + iOS 18+ 离线翻译）
- `Resources/Info.plist`：应用名称「实时字幕」及语音识别、麦克风权限配置
- `project.yml`：XcodeGen 工程配置（iOS 18.0）
- `.github/workflows/build-ipa.yml`：云端自动编译并打包 `.ipa` 的脚本

## 操作步骤

### 第一步：上传到 GitHub 并云端打包
1. 在 GitHub 新建一个仓库（公开或私有均可）。
2. 将本压缩包解压后的**所有文件**（包含 `.github` 文件夹）推送到仓库：
   - 推荐使用 **GitHub Desktop** 或 `git push` 上传，避免浏览器网页上传时漏掉 `.github` 隐藏目录。
   - 如果用网页上传，请确认仓库里存在 `.github/workflows/build-ipa.yml`。
3. 打开仓库顶部的 **Actions** 标签页，进入 **Build RealTimeSubtitle IPA**，等待自动编译完成（或点击 **Run workflow** 手动触发）。
4. 编译成功后，在页面底部的 **Artifacts** 区域下载 `RealTimeSubtitle-IPA`，解压得到 `RealTimeSubtitle.ipa`。

### 第二步：在 Windows 上安装到 iPhone 16 Plus
1. 在 Windows 电脑上安装 **iTunes**（苹果官网非微软商店版）与 **Sideloadly**（或 **AltServer / SideStore**）。
2. 用数据线连接 iPhone 16 Plus 并在手机上点「信任此电脑」。
3. 打开 Sideloadly，拖入 `RealTimeSubtitle.ipa`，输入你的免费 Apple ID，点击 **Start** 签名并安装。
4. 安装完成后，在 iPhone 上依次操作：
   - **设置 → 通用 → VPN与设备管理**：信任你的 Apple ID 开发者证书。
   - **设置 → 隐私与安全性 → 开发者模式**：开启并按提示重启手机（若尚未开启）。
5. 打开桌面上的 **实时字幕**，首次翻译日语或英语时按系统弹窗下载离线语言包，之后即可完全离线使用。

> 提示：免费 Apple ID 自签有效期为 7 天，到期前重新用 Sideloadly 刷新一次即可（或使用 SideStore 在手机上 Wi-Fi 续签）。
