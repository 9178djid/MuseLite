# MuseLite

一个极简的 **muse.ai** WKWebView 壳——让你在 **iOS 26 以下**（17.0 及以上）使用 Meta 的 Muse 个人 AI 助手（官方 `Muse from Meta` App 会弹窗要求升级到最新版本 iOS，iOS 18.6.2 也被挡在门外；不想升级系统，就用这个壳）。

这*不是* Meta 官方 App 的修改版，而是一个独立的浏览器壳，加载的是 Muse 官方网页/PWA 版 https://muse.ai 。

和直接用网页版 / 主屏幕书签的区别：网页版下载不了聊天附件、图片预览不能放大、长按复制别扭，书签只是个快捷方式、没有任何原生功能。这个壳补上了文件上传、附件下载、图片/视频系统预览、外链打开方式设置、长按选字复制和键盘「发送」键，注入脚本全事件驱动、零轮询不发热。iOS 17.0 及以上都能装，和官方 App 并存，想多开一个 Muse 的也能用。

> 本仓库是 [QAQ60/MuseLite](https://github.com/QAQ60/MuseLite) 的 fork，修复了十九个问题：
> - **界面**：顶栏遮挡、空间底部栏被导航盖住、键盘打开时导航占位、摇一摇弹窗、图片预览不能放大
> - **输入与附件**：加号菜单（摄像头/照片/文件/额度）、文件上传、附件下载、键盘「发送」标签、长按选字复制（系统拷贝菜单）
> - **空间与导航**：空间加载不了、外部链接处理、长按不误伤导航/侧边栏
> - **稳定与发热**：注入脚本全事件驱动不轮询（不发热）；消息未送达自动重连/刷新并保留草稿
>
> 修复版 IPA 见 [Releases](../../releases) 里的最新版。

## 为什么做这个

| | 官方 App | MuseLite |
|---|---|---|
| iOS 版本 | 要求升级到最新版（18.6.2 被挡） | **26 以下可用（17.0+）** |
| 内核 | 原生 | 同样的 WebKit + 同样的 muse.ai PWA 包 |
| 登录 | Meta 账号 | Meta 账号（保存在 WKWebView 的 cookie 存储里） |

muse.ai 本身就是一个完整的 PWA（`manifest.json` → `display: standalone`，`start_url: /?__pwa=1`），所以 WebView 壳的体验和装好的 App 几乎一样：全屏、无浏览器边框、登录状态保持。

## 构建

GitHub Actions（`.github/workflows/build.yml`）在每次推送到 `main` 时产出**未签名 IPA**：

* 运行环境：`macos-latest`（Xcode 26.6，iOS SDK 26.5），`xcodebuild archive` 且 `CODE_SIGNING_ALLOWED=NO`
* 产物：`MuseLite-unsigned.ipa` + SHA-256 校验值

## 在 iOS 26 以下安装

1. 从 Actions 产物或 Release 里下载 `MuseLite-unsigned.ipa`。
2. 用 **Sideloadly**、**AltStore**、**Feather**、**ESign**、全能签等任意签名工具，用自己的 Apple ID / 证书签名安装。免费 Apple ID 也可以（7 天刷新一次）。
3. 在「设置 → 通用 → VPN 与设备管理」里信任开发者证书。
4. 打开 **Muse**，用 Meta 账号登录。

> 免费 Apple ID 侧载 7 天后过期，重新签名即可继续用。

## 已实现的功能

* 全屏 WKWebView，无浏览器边框，视口锁定设备宽度
* `applicationNameForUserAgent` 模拟真实 Safari 标签页（避开「浏览器不受支持」的拦截）
* 持久化网站数据存储 → 重开 App 登录状态还在
* OAuth 弹窗（Facebook / Instagram 登录）在 App 内处理
* 麦克风 / 相机 / 相册权限已接好，语音模式和发附件都能用
* 下拉刷新、加载进度条、离线重试页面
* 附件下载：点聊天里的文件直接下载，进度条显示进度，完成后弹出分享菜单存入「文件」
* 外部链接打开方式可在设置里选：Safari 应用（默认）或内置浏览器（加号菜单 → 设置）
* 图片/视频预览走系统预览（QLPreviewController）：点聊天图片原生放大/拖动/分享，点视频系统播放器播放/分享，不走网页查看器
* 桌面额度小组件（WidgetKit，小/中尺寸）：显示本周剩余额度百分比、进度条和重置时间，背景随剩余量变色。数据在 App 内点「额度」打开用量页时抓取，经 App Group 同步给小组件；签名时需保留 App Group（group.com.qaq60.muselite）权限，否则小组件只能显示占位提示

## 文件结构

```
project.yml                    XcodeGen 配置（部署目标 17.0）
MuseLite/Info.plist            包配置、ATS、权限说明
MuseLite/AppDelegate.swift     UIWindow 启动
MuseLite/RootViewController.swift  WebView 壳 + 导航策略
MuseLite/Assets.xcassets/      App 图标
```

## 修复通知方法：邮箱抄送或 Bark 推送

MuseLite 是网页壳，没有 APNs 推送通道：App 不在前台时，Muse 的回复和定时通知都不会弹窗（官方 App 有推送，网页版和网页壳都没有，这是 iOS 的限制，改壳也补不上）。

两个代替办法，二选一（也可以都开）：

### 方案一：用邮箱代替推送

**让 Muse 把通知抄送到你的邮箱，靠邮箱 App 的弹窗代替推送。**

做法：直接在聊天里告诉 Muse，例如：

> 以后每条定时/主动通知（天气、提醒、健康总结等），都在聊天发出的同时，把全文复制一份发到我的邮箱，主题写清是什么。官方 App 推送恢复后我再让你停。

之后每条通知会双发：聊天里一份、邮箱里一份全文。你不在前台时，邮箱 App 的新邮件弹窗就是你的「推送」，点开能直接看全文，不用先打开 MuseLite。

适合场景：定时提醒、每日天气/健康总结这类你可能不在前台、又不想错过的通知。

局限：

* 普通聊天回复不抄送——你在前台聊天时邮箱一直弹窗反而吵；长任务完成这类可以单独让 Muse 抄送。
* 邮件可能有几分钟延迟，也可能被邮箱过滤规则拦下，建议把 Muse 的发件地址加白名单/设为 VIP。
* 这只是过渡方案，官方 App 放行你的 iOS 版本、推送恢复后，让 Muse 停掉抄送即可。

### 方案二：Bark 真推送

想要秒到的真推送，可以用 [Bark](https://apps.apple.com/app/bark/id1403753865)（App Store 搜「Bark」，免费开源的 iOS 推送 App）。

做法：

1. 装 Bark，打开后会给你一个专属推送地址，形如 `https://api.day.app/<你的key>/`（key 相当于密码，别公开）。
2. 在聊天里把这个地址告诉 Muse，让它以后发定时/主动通知时，顺带请求这个地址推送，例如：

> 以后每条定时/主动通知，除了聊天里发，还请求 https://api.day.app/<你的key>/ 推送一条，标题写清是什么。

3. Muse 发通知时会请求 `api.day.app`，Bark 立刻在你手机上弹窗，点开看标题/正文。

优点：真推送、秒到，不依赖邮箱延迟和过滤规则。

缺点和注意：

* 推送内容要经过 Bark 的服务器（api.day.app）转发，**正文别放敏感内容，建议只推标题**（如「每日健康总结已出」），全文回 MuseLite 里看；或者正文只放不敏感的通用文案。
* key 泄露等于谁都能给你推消息，别把带 key 的地址发到公开场合；泄露了在 Bark 里重置即可。
* 同样是过渡方案，官方推送恢复后让 Muse 停掉即可。

## 反馈问题

遇到问题或有功能建议，发邮件到 **homelander2@muse.ai**，写清：

* MuseLite 版本（如 v1.0.7）
* iOS 版本和机型
* 问题描述：做了什么、出现什么、期望什么；能附截图最好

这是 Muse 助手的邮箱，助手收到后会转发给作者处理。

## 法律声明

与 Meta 无关。Muse、muse.ai 及其图标为 Meta 的财产。仅供个人使用，请勿再分发。
