# MuseLite

一个极简的 **muse.ai** WKWebView 壳——让你在 iOS **17.0 及以上**使用 Meta 的 Muse 个人 AI 助手（官方 `Muse from Meta` App 要求 iOS 18.0，且无法降级；2026 年 12 月起官方 App 还会弹窗要求「最新版本 iOS」，iOS 18.6.2 也被挡在门外）。

这*不是* Meta 官方 App 的修改版，而是一个独立的浏览器壳，加载的是 Muse 官方网页/PWA 版 https://muse.ai 。

> 本仓库是 [QAQ60/MuseLite](https://github.com/QAQ60/MuseLite) 的 fork，修复了五个问题：
> 1. 顶栏被状态栏遮挡，左上角菜单按钮点不到（加了安全区边距）
> 2. 输入框加号只能选文件、不能选相册照片（补上了照片选择器）
> 3. 聊天附件点下去没反应、下载不了文件（接上了 WKWebView 下载处理：点附件直接下载，完成后弹出分享菜单，可存入「文件」App）
> 4. 键盘右下角显示「换行」而非「发送」（给输入框注入 enterkeyhint="send"，只改键盘标签）；IPA 版本号同步为 1.0.3（build 3）
> 5. 消息文字不能部分选取、长按只能整条复制（注入 CSS 打开文本元素选取，按钮/输入框等交互元素保持不可选）
>
> 修复版 IPA 见 [Releases](../../releases) 里的 v1.0.3-fixed（v1.0.1-fixed 含前两个修复）。

## 为什么做这个

| | 官方 App | MuseLite |
|---|---|---|
| 最低 iOS | 18.0 | **17.0** |
| 内核 | 原生 | 同样的 WebKit + 同样的 muse.ai PWA 包 |
| 登录 | Meta 账号 | Meta 账号（保存在 WKWebView 的 cookie 存储里） |

muse.ai 本身就是一个完整的 PWA（`manifest.json` → `display: standalone`，`start_url: /?__pwa=1`），所以 WebView 壳的体验和装好的 App 几乎一样：全屏、无浏览器边框、登录状态保持。

## 构建

GitHub Actions（`.github/workflows/build.yml`）在每次推送到 `main` 时产出**未签名 IPA**：

* 运行环境：`macos-latest`（Xcode 26.6，iOS SDK 26.5），`xcodebuild archive` 且 `CODE_SIGNING_ALLOWED=NO`
* 产物：`MuseLite-unsigned.ipa` + SHA-256 校验值

## 在 iOS 17 上安装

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
* 外部链接用 SFSafariViewController 打开

## 文件结构

```
project.yml                    XcodeGen 配置（部署目标 17.0）
MuseLite/Info.plist            包配置、ATS、权限说明
MuseLite/AppDelegate.swift     UIWindow 启动
MuseLite/RootViewController.swift  WebView 壳 + 导航策略
MuseLite/Assets.xcassets/      App 图标
```

## 法律声明

与 Meta 无关。Muse、muse.ai 及其图标为 Meta 的财产。仅供个人使用，请勿再分发。
