<div align="center">
  <img width="180" height="180" src="./Scripts/zc/art/icon-preview.png" alt="zContainer 图标">
  <h1><b>zContainer</b></h1>
  <p><i>真桌面 + 容器 + 内置 SideStore，在一个应用里运行 iOS 应用，无需真正安装。</i></p>
</div>

zContainer（简称 ZC）由 [Jonny](https://github.com/Jonny-Zhou) 维护。它像一台桌面：图标、文件夹、壁纸都在桌面上排布，应用在容器里运行，全部客体共享宿主的一个 App ID，免费开发者账号也能装更多应用。二合一版内置 SideStore，配对、签名、续签都在 ZC 里完成，不用电脑。

> [!NOTE]
> zContainer 的问题请反馈到 [本仓 issues](https://github.com/Jonny-Zhou/zContainer/issues)，不要报给 LiveContainer 或 SideStore 上游。

## 下载

当前版本 **2.0.0.7**，两个版本二选一：

| 版本 | 说明 | 下载 |
| --- | --- | --- |
| zContainer 独立版 | 桌面 + 容器，需用 AltStore Classic 等工具签名安装和续签 | [zContainer.ipa](https://github.com/Jonny-Zhou/zContainer/releases/download/latest/zContainer.ipa) |
| zContainer+SideStore 二合一 | 内置 SideStore，可自签名、后台续签，推荐 | [zContainer+SideStore.ipa](https://github.com/Jonny-Zhou/zContainer/releases/download/latest/zContainer%2BSideStore.ipa) |

只保留最新版，见 [Releases](https://github.com/Jonny-Zhou/zContainer/releases)。更新时覆盖安装即可，不要卸载，客体应用和数据都会保留。

系统要求：iOS / iPadOS 17 或更高版本。

## 软件源

把对应源添加到 AltStore Classic 或 SideStore，即可收到 ZC 更新：

- 独立版源：`https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc.json`
- 二合一源：`https://raw.githubusercontent.com/Jonny-Zhou/zContainer/release/zc-ss.json`

## 功能

- **真桌面**：应用图标、1×1 文件夹、桌面壁纸（图片 / LivePhoto / 视频 / tendies 互动壁纸），像主屏幕一样整理应用。
- **内置 SideStore（二合一）**：无线配对、统一签名、后台续签、App ID 管理都在 ZC 内完成；分享面板可直接把 IPA 交给 SideStore 签名安装。
- **内置软件源**：桌面自带软件源应用，添加 AltSource 源后浏览、下载、更新应用。
- **多任务**：悬浮按钮一键回桌面、长按关闭全部，多窗口切换不丢状态。
- **模块系统**：Tweaks dylib 模块导入后自动签名；模块列表可开关模块、进模块设置、检查模块更新。例如 SideStore 汉化模块见 [LCTweaks](https://github.com/Jonny-Zhou/LCTweaks)。
- **多容器**：同一应用可建多个容器，钥匙串访问组互不相同，账号互不干扰。
- **无需越狱**：普通签名安装即可运行，客体应用免 JIT 运行（签名证书随包导入）。

## 安装

1. 下载上表对应版本的 IPA。
2. 用 AltStore Classic、SideStore 或你自己的签名方式安装（免费账号即可）。
3. 二合一版首次打开 SideStore 时，按提示完成无线配对并登录 Apple ID，之后可自签名和续签。
4. 在 ZC 桌面打开软件源，添加你常用的源，下载应用即可在桌面运行。
5. 更新 ZC 时覆盖安装新版，不要卸载。

常见问题：

- **App ID 占用**：ZC 宿主共占用 4 个 App ID（主应用 + 扩展），客体应用不额外占用；内置 SideStore 不增加占用。免费账号每周 10 个 App ID 的额度要注意分配。
- **续签失败**：先确认配对状态和 Anisette 服务器可用（ZC 会显示每台服务器延迟），再重新登录或重置配对。
- **排查日志**：ZC 与 SideStore 的日志在 `Documents/Logs/ZCSS.log`，反馈问题时附上它。

## 构建

在 Linux 上，无需 Xcode：

```sh
git submodule update --init --recursive
Scripts/zc/build.sh
```

构建产物为 `build/zc/zContainer.ipa`，细节见 [Scripts/zc/README.md](Scripts/zc/README.md)。也可以用 Xcode 工程构建，把 `xcconfigs/Global.xcconfig` 里的 `DEVELOPMENT_TEAM` 设为你的团队 ID。

## 致谢与许可证

zContainer 基于 [LiveContainer](https://github.com/LiveContainer/LiveContainer)（作者 [Duy Tran (khanhduytran0)](https://github.com/khanhduytran0)、[Huge_Black (hugeBlack)](https://github.com/hugeBlack) 及其贡献者），桌面形态来自 Zeus 的 zContainer（[getzeusapp/LiveContainer](https://github.com/getzeusapp/LiveContainer)）；二合一版内置的 [SideStore](https://github.com/SideStore/SideStore) 由 SideStore 团队制作。感谢以上作者与项目。

本项目采用 [GNU Affero 通用公共许可证 v3.0（AGPL-3.0）](LICENSE)，许可证文件与版权声明保持原样。完整源码位于 <https://github.com/Jonny-Zhou/zContainer>。本软件不提供任何担保。

内置开源组件（应用内「设置 > 关于」附有各许可证全文）：

- [OpenSSL](https://www.openssl.org)：Apache License 2.0
- [ElleKit](https://github.com/evelyneee/ellekit) 的 CydiaSubstrate（作者 Évelyne Bélanger）：BSD 许可证
- [zsign](https://github.com/zhlynn/zsign)（作者 zhlynn），采用 [Feather](https://github.com/khcrysalis/Feather) 版本
- [litehook](https://github.com/opa334/litehook)：MIT 许可证
