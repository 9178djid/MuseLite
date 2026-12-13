# MuseLite

一个极简的 **muse.ai** WKWebView 壳——让你在 iOS **17.0 及以上**使用 Meta 的 Muse 个人 AI 助手（官方 `Muse from Meta` App 要求 iOS 18.0，且无法降级；2026 年 12 月起官方 App 还会弹窗要求「最新版本 iOS」，iOS 18.6.2 也被挡在门外）。

这*不是* Meta 官方 App 的修改版，而是一个独立的浏览器壳，加载的是 Muse 官方网页/PWA 版 https://muse.ai 。

> 本仓库是 [QAQ60/MuseLite](https://github.com/QAQ60/MuseLite) 的 fork，修复了十三个问题：
> 1. 顶栏被状态栏遮挡，左上角菜单按钮点不到（加了安全区边距）
> 2. 输入框加号只能选文件、不能选相册照片（补上了照片选择器）
> 3. 聊天附件点下去没反应、下载不了文件（接上了 WKWebView 下载处理：点附件直接下载，完成后弹出分享菜单，可存入「文件」App）
> 4. 键盘右下角显示「换行」而非「发送」（给输入框注入 enterkeyhint="send"，只改键盘标签）；IPA 版本号同步为 1.0.6（build 6）
> 5. 消息文字不能部分选取、长按只能整条复制（注入 CSS 打开文本元素选取，按钮/输入框等交互元素保持不可选）
> 6. 加号菜单是系统底部弹窗（优化加号菜单 UI，改为悬浮圆角卡片：摄像头/照片/文件三行，圆形图标+文字，点外面关闭，适配深色模式；新增摄像头拍照发送，权限说明中文化）
>
> 7. 长按消息时网页自己的菜单（表情反应/回复/复制/共享页面）和系统选取手柄同时弹出、盖住手柄拖选不了（只拦截纯文本区域的 contextmenu，让系统选取+复制菜单生效；不拦截触摸事件，导航/侧边栏/按钮点按不受影响）
> 8. 键盘打开时底部导航栏夹在输入框和键盘之间占地方（键盘弹出时隐藏导航栏并收掉占位空间、输入框下移补位，键盘收起恢复原样）
> 9. 1.0.4 长按抑制误伤导航：底部导航和侧边栏点了没反应、回不去（已撤掉触摸事件拦截，只保留文本选取和 contextmenu 拦截；隐藏导航加了定时恢复检查，不会残留隐藏）
> 10. 摇一摇会弹出系统「Undo 键入」弹窗（原生层关闭 shake-to-edit 并吞掉摇晃事件）
> 11. 网页版看剩余额度要自己翻设置、入口藏得深（加号菜单加第四行「额度」，点开直达用量页；网页设置是弹窗没有独立网址、设置列表里也没有用量卡（实测），靠自动点开页面自己的菜单→设置→通用→用量行实现，找不到就停在当前层）
> 12. 系统复制菜单是英文（Copy/Look Up/Translate），App 没声明中文语言（Info.plist 声明 zh-Hans/en 两种本地化并补对应 .lproj，不写死语言，系统菜单跟随系统语言：系统中文显示中文）
> 13. 长按消息时网页菜单（表情反应/回复/复制/共享页面）仍与系统选取手柄同时弹出、盖住系统复制菜单（1.0.5 只拦 contextmenu 不够，网页菜单由长按计时触发；改为只在正向识别出的消息气泡内拦截 pointerdown/touchstart 传播、不 preventDefault，选取和滚动照常，点击事件不碰；底部导航/侧边栏/顶栏/输入框/按钮/链接先按结构排除，绝不误伤导航；另加兜底：网页菜单浮层若仍出现自动隐藏）
>
> 修复版 IPA 见 [Releases](../../releases) 里的 v1.0.6-fixed（v1.0.1-fixed 含前两个修复）。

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

* MuseLite 版本（如 v1.0.6-fixed）
* iOS 版本和机型
* 问题描述：做了什么、出现什么、期望什么；能附截图最好

这是 Muse 助手的邮箱，助手收到后会转发给作者处理。

## 法律声明

与 Meta 无关。Muse、muse.ai 及其图标为 Meta 的财产。仅供个人使用，请勿再分发。
