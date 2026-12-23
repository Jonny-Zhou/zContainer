<div align="center">
   <img width="217" height="217" src="./screenshots/livecontainer_icon.png" alt="Logo">
</div>
   

<div align="center">
  <h1><b>LiveContainer</b></h1>
  <p><i>无需真正安装即可运行 iOS 应用的启动器！</i></p>
</div>
<h6 align="center">

Crowdin 翻译项目：[![Crowdin](https://badges.crowdin.net/livecontainer/localized.svg)](https://crowdin.com/project/livecontainer) &nbsp;| &nbsp; 文档：[livecontainer.github.io](https://livecontainer.github.io/docs/intro)

> **Jonny 维护说明**：本仓为 [Jonny-Zhou](https://github.com/Jonny-Zhou) 维护的 zContainer fork。中文说明由 Jonny-Zhou 整理翻译；项目原作者与上游归属见文末 Credits，许可证文件与版权声明保持原样。`main` 分支为 LiveContainer 上游线，zContainer 项目主线在 `zcontainer` 分支。

# LiveContainer

- LiveContainer 是一个应用启动器（不是模拟器，也不是虚拟机），可以让你在它内部运行 iOS 应用。
- 只需一个应用、一个 App ID 即可安装无限个应用（免费开发者账号的 3 个应用 / 10 个 App ID 限制不适用）。同一应用还可以装多个版本、配多个数据容器。
- （iOS 26 以下）有 JIT 时完全绕过代码签名，安装前无需签名；没有 JIT 时，应用会用与 LiveContainer 相同的证书签名。

> [!CAUTION]
> **关于第三方构建的重要提醒**
>
> 近期出现了一些闭源的第三方 LiveContainer 构建。请注意：你的所有应用都装在 LiveContainer 内部，这意味着这些第三方构建**能完整访问你的数据，包括钥匙串条目、登录凭据等敏感信息**。
> 
> 另外，上游项目不为这些第三方构建的问题提供任何支持。


# 安装
**LiveContainer 分为独立版和内置 SideStore 的二合一版。[安装指南请看这里](https://livecontainer.github.io/docs/installation)**

遇到问题请先[查阅 FAQ](https://livecontainer.github.io/docs/faq)。

### 独立版
<table>
<tr>
<td>
稳定版（Jonny 封存构建 3.8.15.33）
</td>
<td>
<a href="https://stikstore.app/altdirect/?url=https://github.com/Jonny-Zhou/Archive/releases/download/archive-lc-3.8.15.33/apps_nightly.json&exclude=livecontainer" target="_blank">
   <img src="https://raw.githubusercontent.com/StikStore/altdirect/refs/heads/main/assets/png/AltSource_Blue.png" alt="添加软件源" width="200"/>
</a>
</td>
<td>
<a href="https://github.com/Jonny-Zhou/Archive/releases/download/archive-lc-3.8.15.33/LiveContainer.ipa" target="_blank">
   <img src="https://raw.githubusercontent.com/StikStore/altdirect/refs/heads/main/assets/png/Download_Blue.png" alt="下载 .ipa" width="200"/>
</a>
</td>
</tr>
</table>

### LiveContainer+SideStore 二合一
|稳定版（Jonny 封存构建 3.8.15.33）|
|:-:|
|<a href="https://github.com/Jonny-Zhou/Archive/releases/download/archive-lc-3.8.15.33/LiveContainer%2BSideStore.ipa" target="_blank"><img src="https://raw.githubusercontent.com/StikStore/altdirect/refs/heads/main/assets/png/Download_Blue.png" alt="下载 .ipa" width="200" /></a>|


## 系统要求

- iOS/iPadOS 15+
   + 多任务需要 iOS/iPadOS 16.0+
- AltStore 2.0+ / SideStore 0.6.0+


# 功能与指南

### 安装应用
- 打开 LiveContainer，点右上角加号，选择 IPA 文件安装。
- 选好下次启动要打开的应用。
- 长按应用可以管理它。

### [把应用添加到主屏幕](https://livecontainer.github.io/docs/guides/add-to-home-screen)

### [多个 LiveContainer 并行](https://livecontainer.github.io/docs/guides/multiple-livecontainers)
同时使用多个 LiveContainer 可以并行运行多个不同应用，LiveContainer 之间的数据传输也*几乎*无缝。

### [多任务](https://livecontainer.github.io/docs/guides/multitask)
现在可以同时在应用内虚拟窗口中启动多个应用。这些窗口可以缩放、调整大小，甚至用原生画中画（PiP）显示。在 iPad 上，应用可以原生窗口模式运行，每个应用一个系统窗口。你也可以在设置里让应用默认以多任务模式启动。

使用多任务：按住应用横幅，点 **「多任务」**。也可以在设置里把多任务设为默认启动模式。

>[!Note]
>1. 使用多任务时，通过 SideStore/AltStore 安装请勾选 **「保留应用扩展」**。  
>2. 如果想给多任务应用启用 JIT，需要支持按 PID 附加的 JIT 启用器（如 StikDebug）。

### [JIT 支持](https://livecontainer.github.io/docs/guides/jit-support)
### [安装外部插件](https://livecontainer.github.io/docs/guides/tweaks)
### [多容器 / 外部容器](https://livecontainer.github.io/docs/guides/containers-and-external-data)
### [隐藏应用](https://livecontainer.github.io/docs/guides/lock-app)

### 修复文件选择器与本地通知
有些应用在 LiveContainer 里文件选择器会出问题，或者申请不到通知权限。遇到时，在该应用的专属设置里打开「修复文件选择器」和「修复本地通知」即可。

### 「在应用中打开」支持
- 通过 iOS 原生分享菜单把链接或文件分享给应用：在分享菜单里选 LiveContainer，它会问你想用哪个应用打开这个链接/文件。
- 也可以点「应用」标签页右上角的链接图标，输入 URL，LiveContainer 会检测合适的应用并询问是否启动。

## 兼容性
遗憾的是，并非所有应用都能在 LiveContainer 里运行，我们维护了一份[兼容性清单](https://github.com/Jonny-Zhou/zContainer/labels/compatibility)记录已知有问题的应用。不在清单上的应用大概率能跑；如果跑不了，欢迎[提 issue](https://github.com/Jonny-Zhou/zContainer/issues/new/choose)。

## 构建
打开 Xcode，把 `xcconfigs/Global.xcconfig` 里的 `DEVELOPMENT_TEAM[config=Debug]` 改成你的团队 ID，然后编译。

## 项目结构
### 主可执行文件
- LiveContainer 的核心。
- 包含搭建客体环境、加载客体应用的逻辑。
- 未选择应用时，加载 LiveContainerSwiftUI。

### LiveContainerSwiftUI
- LiveContainerUI 的 SwiftUI 重写版（@hugeBlack）。
- 多语言文件 `Localizable.xcstrings` 在这里。想帮忙翻译 LiveContainer，请访问[我们的 Crowdin 项目](https://crowdin.com/project/livecontainer)。

### MultitaskSupport
- 多任务功能的实现。
- 基于 [FrontBoardAppLauncher](https://github.com/khanhduytran0/FrontBoardAppLauncher)。

### SideStore
- 配合 SideStore 应用刷新的支持代码。

### TweakLoader
- 一个简单的插件注入器，加载 CydiaSubstrate 并载入插件。
- 会注入到你在 LiveContainer 里安装的每个应用。

### ZSign
- LiveContainer 内置的应用签名器。
- 最初由 [zhlynn](https://github.com/zhlynn/zsign) 制作。
- LiveContainer 使用 khcrysalis 修改的 [Feather](https://github.com/khcrysalis/Feather) 版 ZSign。
- 为满足 LiveContainer 的需求做过改动。

## 工作原理

### 修补客体可执行文件
- 修补 `__PAGEZERO` 段：
  + 把 `vmaddr` 改为 `0xFFFFC000`（`0x100000000 - 0x4000`）
  + 把 `vmsize` 改为 `0x4000`
- 把 `MH_EXECUTE` 改为 `MH_DYLIB`。
- 注入一条加载命令，加载 `TweakLoader.dylib`。

### 修补 `@executable_path`
- Hook `dyld4::APIs::_NSGetExecutablePath`
- 调用 `_NSGetExecutablePath`
- 替换 `config.process.mainExecutablePath`
  - 用 `dyld4::APIs` 实例（作为第一个参数传入）算出 `config.process.mainExecutablePath` 的地址
  - 用 `builtin_vm_protect` 或 TPRO 解锁让它可写
  - 把地址换成我们能控制的地址
- 把原来的 `dyld4::APIs::_NSGetExecutablePath` 放回去

> 旧方法
>- 用无效缓冲区指针调用 `_NSGetExecutablePath` -> SIGSEGV
>- 用一些[魔法操作](https://github.com/khanhduytran0/LiveContainer/blob/5ef1e6a/main.m#L74-L115)覆写 executable_path 的内容。

### 修补 `NSBundle.mainBundle`
- 该属性被覆写为客体应用的 bundle。

### 绕过库验证
- JIT 不是绕过代码签名的必需条件。无 JIT 模式下所有可执行文件都已签名，不涉及此项。
- 衍生自 [Restoring Dyld Memory Loading](https://blog.xpnsec.com/restoring-dyld-memory-loading)。

### dlopen 可执行文件
- 用客体应用的可执行文件调用 `dlopen`
- TweakLoader 加载所选文件夹里的全部插件
- 找到入口点
- 跳转到入口点
- 客体应用的入口点调用 `UIApplicationMain`，像普通 iOS 应用一样启动。

### 多账号支持与钥匙串半隔离
创建了 [128 个钥匙串访问组](./entitlements.xml)，LiveContainer 会把它们随机分配给同一应用的每个容器。因此你可以创建 128 个钥匙串访问组互不相同的容器。

## 限制
- 客体应用的 entitlements 不会应用到宿主应用。侧载应用只需要基础 entitlements，所以这不算大问题。
- 应用权限是全局生效的。
- 客体应用容器没有沙盒隔离，一个客体应用可以访问其他客体应用的数据。
- 不支持应用扩展：LiveContainer 处于沙盒中，SpringBoard 不知道 LiveContainer 里装了什么应用，而且扩展还会占用 App ID，所以无法注册。
- 多任务可以通过多个 LiveContainer 加多任务功能实现。iPadOS 的物理键盘输入问题我们已修复（https://github.com/LiveContainer/LiveContainer/issues/524），但 iPhone 镜像使用不同的检查方式，仍然会出问题（https://github.com/LiveContainer/LiveContainer/issues/793）。
- 远程推送通知无法工作。
- 查询自定义 URL scheme 可能不工作（?）

## TODO
- 用 ChOma 替代自研 MachO 解析器

## 许可证
[GNU Affero 通用公共许可证 v3.0](https://github.com/Jonny-Zhou/zContainer/blob/main/LICENSE)

## Credits（致谢）
- [xpn 的博客：Restoring Dyld Memory Loading](https://blog.xpnsec.com/restoring-dyld-memory-loading)
- [LinusHenze 的 CFastFind](https://github.com/pinauten/PatchfinderUtils/blob/master/Sources/CFastFind/CFastFind.c)：[MIT 许可证](https://github.com/pinauten/PatchfinderUtils/blob/master/LICENSE)
- [litehook](https://github.com/opa334/litehook)：[MIT 许可证](https://github.com/opa334/litehook/blob/main/LICENSE)
- @haxi0 与 @m1337v：图标
- @Vishram1123：最初的快捷方式实现
- @hugeBlack：SwiftUI 贡献
- @Staubgeborener：AltStore/SideStore 软件源自动更新
- @fkunn1326：应用隐藏改进
- @slds1：动态颜色功能
- @Vishram1123：iOS 26+ JIT 脚本支持
- @StephenDev0：AltStore 软件源支持
