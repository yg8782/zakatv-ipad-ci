## 本轮（1.10.127 / 178）· 女优区封面回官方图 + 本地导入无反应 + 全量源自检

### 一、女优区封面（用户：「90% 全是女优海报，索菲娅区 154 部全都是」）

**实据**：清单里 `bundle:frame_*`（抽帧图，从云盘画面截一帧）542 条，
`bundle:ag_*`（官方竖版海报）506 条。抽帧图看着就像女优照，用户说的就是它们。

**根子**：这 542 条在 `b4602cb`（216）那版清单里**全部是官方 ag_ 竖版海报**，
后来某次提交把引用换成了 `frame_*`。图本身一直在包里（1039 个 ag_ 文件，
175 从 b4602cb 恢复过内容，1029 种不重复），只是清单不指它们了。

**修复**：按 `(区 id, 条目 id)` 对齐 216 版，542 条全部换回 `bundle:ag_*`。
- 换后：抽帧 0 条、官方竖版海报 1048 条（= 216 说的 1048 张官方竖版）
- vision 抽检 3 张：都是官方发行海报（片名 + 厂牌 + 日期，如
  `Melissa Strattonxxx / WESTCOASTPRODUCTIONS · 2026-05-05`、
  `Firefighters On A Pleasure Mission / DORCELCLUB · 2026-02-20`）
- 包内核对：5413 个 bundle 引用 **0 缺失**；ipa 里 covers_a 4989 张、
  frame 650 张抽样 200 张 **200 个不同 md5**（不是"同一张复制很多份"）

### 二、本地导入「选完文件点打开无反应」

**改法**：丢开 SwiftUI `.fileImporter`，改 `Sources/FileImport.swift` ——
直接拿 keyWindow 的 rootViewController present `UIDocumentPickerViewController`。
- fileImporter 挂在卡片网格 body 上，`store.visibleChannels` 一变 body 就重算，
  pending 的呈现请求跟着丢；iPad 多窗口下 rootViewController 也不一定还是原来那个
- delegate 必须 retain（`objc_setAssociatedObject`），否则回调还没来就被回收
- 全程写日志：`打开文件选择器` / `选中 N 个文件` / `选了 xxx（mp4）` / `选择器取消了`
- contentTypes 补 mkv/ts 等 + `.data` 兜底（原来只有 movie/video，mkv 在选择器里是灰的）
- 取消也回调空数组，按钮不会锁死

### 三、全量源自检（用户：「所有区所有台严格自检并修复」）

9022 条源逐条真连真取首片（70 秒跑完）：
- ok 205（清单+首片都拿到）
- 403 4892（**全是 MissAV 的 c.surrit.com**，Cloudflare 按指纹拦数据中心 IP，
  App 里走页面身份取票才通 → 不判死）
- dead 75
- skip 3850（115 点播 / 磁力 / rtp 组播，本机测不了）

**只删 3 条确认空壳**（404 / 分片 200 但 <1KB）。中途一度删了 28 条，
发现辽宁那批是"我这台机器连不上"不是"源死了"（用户 177 日志里
`120.76.248.139` 探到过数据），**整批回滚重做**，改成只认明确空壳。

全死 16 台里 11 台是运营商组播（辽宁都市/公共/生活/教育青少、CCTV-女性时尚/风云足球…），
境外测不出，**源全保留**（用户家宽带能通）。

## 本轮（1.10.124 / 175）· 女优区封面：1039 个文件里只有 15 张图（不是抓错站，是被覆盖）

用户报「成人A片区女优区 90% 的资源封面全变成女优海报，索菲娅区 154 部全都是」「封面文件全都叠在一起」。

**实据**（不是猜）：`Resources/covers_a` 里 1039 个 `ag_*.jpg`，md5 只有 **15 种**；
按 md5 分组落到清单上：Lexi Luna 205 部共用一张、Melissa 140、Sophia 130、Angel Youngs 127、
Penny Barber 126、Ella Reese 86、Isa Bella 59、Azul 44、Amber 43 …… 总计 1037 个坏文件。
文件名各不相同（所以看着"每部都有自己的封面"），内容却是同一张。

**根子**：216（`4402dab`）那次「竖版海报裁掉底部发行方标题带 620x1060→620x840」是批处理，
裁完写回时把 1038 张写成了 14 张。逐提交数 blob 唯一性即可证实：
`1b7ab32`/`b4602cb` = 1029 种、`4402dab` = 14 种、`05c31a6`(219) = 15 种、HEAD = 15 种。

**修复**：整批 `ag_*.jpg` 从 `b4602cb` 恢复（`git checkout b4602cb -- <1038 个文件>`）。
恢复后 1039 文件 / **1030 种内容**；各区间唯一图 Lexi 205/208、Sophia 127/135、
Melissa 147/151、Penny 136/138；清单引用 1038 个 ag_，盘上零缺失。
vision 抽检 6 张：5 张带厂牌/片名/演员/日期（如 ELEGANTANGEL · Victory Lap Threesome、Blacked-Amber Moore · Eye to Eye），
1 张是站点竖版 key art（TED · 2023-02-10）—— 都是官方海报，不是演员写真。

**没有走抽帧**：用户明确「这封面去对应官网抓 / 不用115抽帧」，恢复的正是官网竖版海报原图。
（中途试过的 115 抽帧只落在本地 sources.json，已用线上 v225 覆盖回滚，没有进包。）

**待验**：CI 构建后下载 ipa，统计 `Payload/ZakaTV.app/covers_a/ag_*.jpg` 的唯一 md5 ——
必须 ≈1030 才算过（上次就是构建期脚本把图写坏的，所以这一步必须核包内，不能只看仓库）。

---

## 本轮（1.10.114 / 165）· MissAV：把「页面身份」变成主路，不再靠每片赌一次

用户 08:19 那句「改了几百个版了 missav 播放不了的问题一直都在，真不知道你修的是什么」是对的：
163/164 修的是清单解析（媒体清单被当 master），清单那一步确实通了，可**播放还是不来**。
这轮不再改判定，改的是「谁去拿分片」这件事本身。

### 根子（不是 CDN 拦人，是我们自己慢死在半路）

1. **取票那个 WKWebView 从来没挂进窗口。** 没挂窗口的 WKWebView 里
   `document.hidden` 恒为 `true`（`visibilityState` 也是 hidden）——
   Cloudflare 的挑战脚本读这个值，认为「没人在看」，就停在 `Just a moment…` 不往下跑。
   真机上表现就是「一直在人机验证 / 取票超时」。现在 2×2 像素、alpha 0.02 挂进 keyWindow，
   页面是真在渲染的，挑战自己跑完，`cf_clearance` 留在持久 cookie 罐里。
2. **分片一跳每片都白等 2.5 秒原生超时，再走页面。** CF 按主机+TLS 指纹判，
   一台被挡就是台台被挡。现在：某台主机原生取片失败一次 → 这台上标记，
   后面全部直接走页面身份，不再每片白等。
3. **页面代取上限 3.5MB。** 1080p 一片 4~6 秒实测 2~4MB —— 一半的片直接超上限、
   返回空、中继 502。提到 12MB。
4. **没有预取。** 播放器要一片才取一片，链路再快也赶不上播放。
   现在起播先抢 6 片，之后每送出一片再抢后面 5 片，命中即回（本机缓存 72MB 封顶）。
5. **页面凭据没给原生。** `cf_clearance` 是 HttpOnly，只存在票里给中继拼头用；
   现在同时写进 `HTTPCookieStorage.shared`，原生那条路也带着它。

### 自证

取到票就顺手跑一遍「清单 → 第一个分片」，日志一行说清哪层通：

```
MissAV 链路自检 ✔ 清单 71896 字节 · 首片 2841611 字节 · 812ms（页面身份取片已通）
```

装 165 后如果还播不了，这行会直接指出是清单断了还是首片断了，不用再靠猜。

### 改的文件

`Sources/MavTicket.swift`（挂窗口 / 分片缓存 / 预取 / 整链自检 / 凭据同步）、
`Sources/Relay.swift`（页面优先生效位 / 命中即回 / 起播与播放中预取）、
`Sources/Store.swift`（直连起播同时后台备页面身份；失败原因写到状态栏）、
`Sources/App.swift`（启动横幅）、`project.yml`（1.10.114 / 165）。

# ZakaTV iPad 端 · 维护进度档

## 1.10.101(152) — 点播片「存到本机」：下载按钮 + 本机播放

**用户需求（原话）**：「成人A片区资源能不能加下载按钮，遇到喜欢的片可以下到本地」
→「是直接 App 的」→「iPad 端」。

### 一、做法（为什么不用系统那套 HLS 离线包）

`AVAssetDownloadURLSession` 存出来的是 `.movpkg`，绑资源、位置不可控、也不好搬；而且 115 的
清单和分片全要内置登录态（Cookie + 115 的 UA），交给系统那套没法逐条带。

这版走**自己按分片拉、首尾相接拼一个文件**：

1. `C115.playURLs(pickcode:)` 拿 master（跟在线播放同一条链，登录态在包里）
2. `C115.bestVariant(text, want4K: false)` 挑 1080P 那一档（跟在线播一样，一部省一半空间）
3. 取子清单，按序把分片下下来接到同一个文件（**3 路并发、顺序写**：一块 3 片，内存只多十几兆）
4. 存成 `Documents/Offline/<id>/video.m2ts`，记进 `index.json`

**为什么叫 `.m2ts` 不叫 `.ts`**：`Net.isRaw()` 按 `.ts` 后缀判「裸流」，会把播放切到
软解 + 强制 mpegts 那套直播参数（那是给家宽裸流准备的）。本地文件不需要那一套，
`.m2ts` 同样是 MPEG-TS，libavformat 一样认，还绕开了误判。

### 二、实测（不是估的）

拿清单里第一条云盘片（`bf7tv1tfilxzn8wn2`，BlackedRaw 26 12 27）在本机把这条链真跑了一遍：

| 环节 | 结果 |
|---|---|
| `files/video` 换址 | 200，`file_status=1`，master 596 字节 |
| master 档位 | 1080P(3000000) + 4K(7500000) 两档，挑 1080P |
| 子清单 | 200，31053 字节，**162 片**，每片 10.01 秒 → 约 27 分钟 |
| 分片 | 每片 3.7~4.0 MB，带 Cookie+UA 直取 200 |
| 拼接 | 4 片拼成一条：`ffprobe` 报 h264 1920×1080 + aac，39.96 秒 |
| 完整解码 | `ffmpeg -i` 跑一遍：**957 帧、零错误**（23.976fps ≈ 40 秒，一片没丢） |

一部 27 分钟的 1080P ≈ **620MB**（4K 那档要 1.5GB 以上）。

### 三、改了什么

| 文件 | 改动 |
|---|---|
| `Sources/Offline.swift` | **新增**。下载队列 / 清单解析 / 分片并发下载 / 拼接 / 账本（`index.json`）/ 删除 |
| `Sources/Store.swift` | `play()` 里加「已下载就走本机」分支 + `runLocal()`（读沙盒文件、不走中继、不算线路） |
| `Sources/App.swift` | `PosterCard` 右上角那颗按钮（未下 / 下载中带百分比 / 已存绿勾 / 失败橙叹号）；播放控制条加「存到本机」；设置页加「离线下载」+ 已存列表（可删） |
| `Resources/Info.plist` | `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`：文件 App → 我的 iPad → ZakaTV → Offline 能看到、能拷出来 |
| `project.yml` | 1.10.101 / 152 |

### 四、核验与边界

- 括号/结构扫描：`Sources/*.swift` 全 OK（本机无 iOS SDK，**真编译要过 CI**）
- 下载链路：本机真跑（见上表）
- **没做的**：后台下载（切出 App 会被系统挂起，iOS 限制，得前台等）、断点续传
  （取消/失败就把半成品删掉，不留一个播不了的残文件）、4K 档下载（现在固定 1080P）
- **没做真机验证**：没有设备

## 1.10.94(145) · 一打开就是满屏台：启动把上次的分区自动选中了

**用户真机截图 + 一句话**：「一打开怎么这样❓台湾频道我也没点啊这些台怎么出来了」。
截图里左栏「台湾频道」高亮、频道列摊开中天/中视/东森一堆台，播放区还停在「选一个台开始」。

### 根因（一个字都不用猜）

- `LiveStore.init` 第一句就是 `groupId = Prefs.lastGroup`；
- 而 `Prefs.lastGroup` 的默认值是 **`"taiwan"`**（`Models.swift`，`d.string(forKey:) ?? "taiwan"`）。

于是**装完第一次打开、或者从没点过任何分区**（磁盘上没有 last.group 这个键）时，
它读回默认值 `taiwan` → 当前分组 = 台湾频道 → 左栏高亮那一行、频道列把整个区的台摊开。
用户一下都没点，屏幕上却已经是「他在台湾频道里」。这跟缓不缓存、清单新旧都无关，就是默认值。

### 这轮改的

1. `Prefs.lastGroup` 默认 `"taiwan"` → **`""`**（没真点进去过就没有记录）。
2. `LiveStore.init`：`groupId = Self.homeGroupId`（空串）—— **启动一律落首页**，
   上次在哪个区不再自动进。
3. `LiveStore` 新增 `homeGroupId` / `atHome` / `goHome()`。
4. 左栏最上面加一行 **🏠 首页**（当前在首页时高亮），手点能回到干净的一屏。
5. `ChannelList`：`store.atHome` 时**不渲染搜索框/排序条/台列表**，换成 `HomeLanding`
   ——「从左栏挑一个分区」+ 清单版本行 + 两颗可选按钮（继续上次 · X / 我的收藏 · N）。
   只有真在别的区停过才有「继续上次」那颗，且**要手点**才会进去。

### 验证到哪一步

- 括号/结构扫描：23 个 Swift 文件全 OK（本机无 iOS SDK，真编译走云端 CI）。
- 云端 Build：见下。
- 真机没跑：装上去第一眼应该就是「首页高亮、频道列一片引导、右上播放区写着选一个台开始」。

## 1.10.87(138) · 全区自检按真链路分类（云盘 / 磁力 / 直连三条路分开走）

**用户这轮贴的是 136 的全区自检报告**，报告里最扎眼的是「BLACKED RAW 69 台全部：地址不合法」，
以及 MissAV 2424 台全部「面板槽位冲突」。两条都是**自检自己量错了**，不是源坏了。

### 根因（已实测确认）

1. **清单里有 26 个区、3300 多台是 `c115:<pickcode>` 云盘条目**（LTX 891 / 欧美中文4K 218 /
   VIXEN 116 / MILFY 146 …）。自检 `URL(string: "c115:...")` 解不出 host → 判「地址不合法」，
   而且全落进 `-` 这一个桶，被「同主机前三条不通」短路成一整片一模一样的红行。
   **等于所有点播区一台没测。**
   本地实测这批量是好的：pickcode `bf7tv1tfilxzn8wn2` → 换址 200（1080P+4K、file_status=1）
   → master 200（596 字节）→ 子清单 200（31053 字节）→ 末片 200（530160 字节 ts）。
   `cpats01.115.com` 那条链会抖（同一条子清单第一次 16 秒超时、隔一会 200），所以要重试。
2. **MissAV 那 2424 台全是 403**，被统一叫成「面板槽位冲突」——那句解释是「等一两秒就好」，
   其实退避两次仍 403 是 CDN 把出口拒了，等没用。归类改了。
3. 磁力条目（`vmg:`）本来就不走 HTTP，以前也被塞进 URL 解析里算「不通」。

### 这轮改的（全部在 SelfCheck.swift）

- `Verdict` 新增 `cloudOK / cloudDead / magnet / skipped`，`isOK` 含 cloudOK，`isUntested` 单独一类。
- `run()` 先分三类：有 `c115:` 的归云盘、只有 `vmg:` 的归磁力、其余走原直连分桶。
- `probeCloud()`：**跟真播放同一条链**——换址（带登录态）→ master → 子清单 → 末片，
  四段分开报（`① 清单 403 · 登录态过期` / `② 子清单 403 · UA 签名` / `③ 分片 …`）。
- 云盘**按区抽 2 部**、每批 4 个区（最多 8 个请求在飞）。逐台跑 3400 次会把 115 打成限流，
  测出来的 403 又是自检自己造成的 —— 这坑 102 那版预热已经踩过一次。
- `probe()`：403 退避两次仍被拒 → 改判 `HTTP 403 被拒（要换出口）`，不再冒充槽位冲突。
- 报告：区头分「通 / 不通 / 未测」；`▸ 115 抽查` 单列一行（通也列，能看见验到哪一段）；
  同主机短路那批合成一行（MissAV 2424 台不再刷 2400 行）→ 报告能整段复制。

### 还没解决的（下一步）

- **MissAV 那 2424 台确实全播不了**，而且不是代码问题：源站/CDN 按出口拦，
  机房、家宽、美国以外全 403（多轮实测）。当前只有「真浏览器内核 + 用户本机出口」这条路 ——
  夜匣就是这么播的。下一步候选：MissAV 区加**内嵌 WKWebView 网页播放模式**
  （让页面自己的播放器在 WebKit 里播，请求由它发起、走用户自己的 IP 和指纹）。
  风险：进度条/字幕/选集都得重做一套，动的是播放页不是后端。
- YouTube 那 35 台里的 11 台（403 槽位 / ENDLIST）走隧道重签，真机才准。

## 1.10.64(115) · 成人A片区与 MissAV 区改「封面墙」+ 两个排序 + MissAV 全内置

**用户要的三件事**：① 成人A片区和 MissAV 区做成夜匣那种分区形式（封面墙）② MissAV 的封面全写本地、不用等加载 ③ 字幕也内置（后经实测拿不到，见下）。

### 这轮做的

1. **封面墙（`PosterWall` / `PosterCard` / `PosterCover`）**
   - `LiveStore.isPosterZone`：成人A片区（section）或八成以上条目带封面的区 → `LazyVGrid` 自适应 4~6 列；直播区保持原来的行式列表。
   - 封面比例按区区分：成人A片区官方海报是竖版（0.75），MissAV 是横版（1.62）—— `postersArePortrait`。
   - 角标（4K / 中文字幕 / 無碼）、右上收藏星、片名两行 + 一行小字（日期·画质·时长）。
   - 封面读包：`PosterCover.bundleDirs = covers_a / covers_cn / covers_mav`，同步读磁盘，不走网络。

2. **两个排序（`ChannelSort` + `SortBar`）**
   - 清单下发两个键：`added`（收录序号，0 = 最新）/ `released`（发行日期 yyyy-MM-dd）。
   - 排序全在本地 `visibleChannels` 里做，点一下立刻换序，不联网；进区默认「最近更新」。

3. **MissAV 無碼流出新区（`missav_unc`，挂在成人A片区下）**
   - 抓了分类 `dm817/uncensored-leak` 前 200 页共 **2399 部**：每部拿到发行日期与 1080P/720P 真地址。
   - **流地址格式是这轮最大的坑**：页面 eval 里解出来的是 `<uuid>/video/1080p/playlist.m3u8`，
     实测**播不了**（video 元素 error 4）；真能用的是 `<uuid>/1080p/video.m3u8`（1920×1080 加载成功）。
     批量抓取其后再按 window.source1280 的格式重写成 `1080p|720p/video.m3u8`。
   - 中继：`AppConfig.isMissavCDN`（surrit.com + missav 各域）；`decorate` 对这类主机带
     `Referer: https://missav.ws/` + 浏览器 UA（少一样 403，实测三组对照）；
     master 由中继挑最高档、自己代取子清单（`serveMissavPlaylist`），媒体清单走 `finishCloudPlaylist`
     **整表保留**（不能走直播滑动窗口，否则从片尾起播、拖进度没片）；
     分片走 `/sgc/` → `servePlainSegment`，403 自动 `forceHost` 借用户节点换出口。
   - `preheat` 对 missav 区**不整区探活**（几百部同一个 CDN，整区探活会自己把自己打成限流）。

4. **播放器包内字幕通路（`Player.subName` + `attachBundledSubtitle`）**
   - `ChannelDTO.sub` → `engine.setSubtitle` → loadfile 之后 `sub-add <包内路径> select`，
     一条网络请求都不发。**本版没有字幕文件可用**，见下。

### 实测结论（写在前面，免得下一轮重复踩）

- MissAV 页面上的 `<track src=.../chinese-subtitle.vtt>` 是**模板占位**：
  2399 部逐个探 `d.surrit.com/<slug>/chinese-subtitle.vtt`，**全部 404**，没有可内置的字幕文件。
- `c.surrit.com`（片源 CDN）对机房出口一律 403，起播验证只能真机做；带 Referer 的浏览器请求 200、video 元素 1920×1080 加载成功，说明链路本身没问题。
- 本机给浏览器配的出口能过站，curl 不能 —— 抓数据走浏览器（CDP），抓封面/字幕走 curl。
- 用户机场节点域名（`*.network-cdn-gw-yd.net`）在公网 DNS 只回 CNAME、没有 A 记录，沙箱里借不到这些节点。

### 清单

- 线上 **v181**：28 区 · 5335 条 · MissAV 2399 部（封面 2399 全内置）。
- 封面入库 `Resources/covers_mav`（2399 张 / 79MB，压到 400 宽 q74）。

### 下一版（116）候选

- 在线字幕面板：Javzimu `/api/search?name=番号` + `/api/download`（实测要过一次人机验证 → 内置浏览器过验证再调）；
  本地字幕外挂（选 .srt/.ass/.vtt、sub-delay 微调、按片记忆）。
- 夜匣那套全屏按钮（铺满 / 拉伸 / 还原 / 非等比）。

## 1.10.23(74) · 把「我们自己把面板打爆」这条根从净层拔掉

**用户点的三件事**（上一轮结论，本轮照这个开工）：① 给 2k 面板与台湾那台加并发闸（1~2 条）
② 探活与预热串行化 ③ 403 判「本地并发冲突」→ 退避重试，而不是换源。

### 先摆实测（这轮所有判断的底座）

2k 面板（`2k.tstvs.com` → 真实 origin `185.245.0.223`）账号 `max_connections=1`：

| 场景 | 结果 |
|---|---|
| 单条 15 秒 | 200 / 20,031,836 B（≈10.7 Mbps） |
| 并发 2 条 | 一条 200，另一条 **403 / 0.4 秒** |
| 并发 4 条 | 2 条 200，2 条 403 |

台湾成人那台 `15.204.105.50` 同型：一秒 3 次就 403，停手 6 分钟仍 403。

结论：日志里「探 N 条 → 0 条有数据」「N 条慢待试」「切台 509」「整区全黑」，
**一大半是我们自己在同一台机器上同时挂了 4 条 TCP**（播放 1 + 探活 1 + 清单 1 + 分片预取 1），
不是源烂了。这种情况下换源是反向操作：换源 = 再开一条新连接，配额更紧，越换越黑。

### 改了什么

1. **一本全局连接账 `Net.HostConn`**（新增）——裸流播放 / 清单 / 分片 / 探活**共用同一份计数**。
   以前四个模块各数各的，等于没数。上限按实测：默认 2 条，
   `2k.tstvs.com` / `185.245.0.223` / `185.245.0.3` / `15.204.105.50` 直接按 **1 条**。
   任何一台回过 403/509，自动降级成 1 条（`shrink`）。
2. **播放优先**：
   - `Net.judge`（探活）：这台机器上有真实播放连接（或刚被挤满、或 403 冷却期）→ **一次都不打**，直接按「不确定」放行。
   - 清单刷新：配额被播放占着 → 不再新开连接，用手里那份 200 的清单顶住（上限 90 秒），等播放让出再刷。
3. **403 分两种，别再混着处理**：
   - 源站真拒（权限 / 按出口 IP 封）→ 原样退避。
   - **我们自己撞满配额**（判据：账上同时不止一条在飞）→ 退避 1.2 秒 + 把该 host 上限降到 1 + 重试同一条。
   - 裸流播放命 403/509 且是自撞 → 不换源，同一地址退避后重开；
   - 分片命 403 且是自撞 → 不再 302 把播放器推回直连（那等于再开一条连接）。
4. 裸流 `serveRaw` 整条生命周期占一个名额（续接不重复占），换台 `shutdown` 后立刻释放。

### 为什么不是「加超时/加重试」了事

TUN 层限的是**并发 TCP 数**，不是速率也不是超时。重试只能更快把配额打满；
只有让路（探活/清单给播放让）才不会撞。

### 验证

- 云端 Build（arm64 Release，iOS16 / iPad 专用）见本轮 CI；
- 包内核对版本 1.10.23 / 74；
- 真机待用户装上跑：日志里应出现
  `面板并发已被播放占满，清单先用手上这份` / `403 是自己撞出来的…退避后已接通`，
  并且台湾成人那批**不再每 20 秒一条「断流」**。

### 留着没动

- 台湾成人 7 台的跨上游第二源：上一轮扫尽（历史池 2394 文件 / iptv-org 全量 / 公开集合 / 面板号反搜）
  确认当前不存在，只有 Alba XXX 找到真同台第二路（已在清单 v121）。
- 内核直连的 .ts 不经中继，不占这本账 —— 那批要单独给内核限连接数，下一轮再看。


## 当前状态（2026-12-23 17:30 北京）

- 线上清单：**v88**（149 台 / 299 源），`https://zakatv-src.web.zaka.live/sources.json`
- 工程：`work/zakatv-ci`，基线 **1.9.1(42)**（用户手上那版），本轮出 **1.9.2(43)**
- ⚠️ 血泪教训：**本地工作区可能落后于 origin/main**。动代码前先 `git fetch && git log --oneline origin/main -1`，
  确认基线是用户手上那版。这轮我一开始在旧的 v79 基线上改了三处，push 时才发现分叉 1544 行，白改一遍。

## 这轮（诊断自 1.9.1(42) 真机日志）

### 日志铁证：成人区「清单拿到了、分片出不来、5 秒超时」

```
17:02:07  Redlight HD 起播 31.43.191.125:8080/.../158578.m3u8
17:02:09  列表已补全绝对地址 · 2936 字节 · 192.142.5.115   ← 清单拿到了
17:02:12  Redlight HD：第 5 条没出画面（超时）              ← 分片没下来
```

同一台机器上：**清单通、分片不通** → 不是网络不通，是源站掐了。

### 根因（实测确认）

源站 **不只限并发，还限频率**：

| 源站 | 安静时 | 连着打十几条之后 |
|---|---|---|
| 88.212.7.11 | 清单 200 / 0.35s，分片 200 / 1.6~4.8MB / 2s | 502（全站），停 60~75 秒自己恢复 |
| 31.43.191.125:8080 | 302 → 192.142.5.115，清单 2816B / 0.75s，分片 4.8MB / 2s | 分片 403 |

（本机实测时把 88.212.7.11 打到 502 之后，**3 分钟都没恢复**——封的是出口 IP，不是单条流。）

而进区预热对本区 26 台按顺序连打，同主机上 7 个台 × 3 条源 = **二十来次连发**，
正好把两台机器一起打瘫。之后用户点哪台都是 502 / 超时。

### 改了什么（1.9.2/43）

1. `Net.HostGate`：加了**同主机请求间隔 0.5 秒**（原来只有「同时只放一个」，串行连发照样打死源站）
2. `Store.play()`：**点开瞬间 `heatTask?.cancel()`**，预热立刻收手，把源站配额整条让给用户点的这台
3. `Store.heatOne()`：**跳过与正在播放的主机相同的台**，别在播放时去抢同一台面板的连接
4. `Relay.serve()`：**空清单立刻回 502**。辽宁北方广电中转偶发返回 8 字节 `#EXTM3U` 头（实测 8 条里 7 条好、1 条空），
   以前交给内核，内核报 `Empty playlist` 之后要干等一整个首帧预算才换源 → 用户看到「辽宁点开黑等 5 秒」

### 清单 v88

- 欧美区 **7 台顺序修正**：Playboy / HUSTLER TV / Redlight HD / Penthouse Gold / Vivid Red / Evil Angel / Alba XXX
  —— 原来第一位排着 `2k.tstvs.com`（国内实测全 502），真能通的直连源反而在后面
- `2k.tstvs.com` 那批（18 条）**撤掉谎报的 `verified: true / ms: 1900`**，标签改「Cloudflare 那条(国内实测 502)·最后兜底」
- 还剩 **11 台只有那条 CF 源**：Penthouse、Passion XXX、21 Sextury、Pierre Woodman、Vivid TV Europe、
  Pink Club TV、Blacked Raw、Balkan Erotic、Erotic 1 / 2 / 8

## 已验证的事实

| 项 | 结论 |
|---|---|
| 辽宁官方源 `120.76.248.139` | **是活的**：8 条里 7 条返回 879~883 字节正常清单（首片在 `httplive.slave.bfgd.com.cn:14311`）。日志里那个 8 字节是瞬时空清单 |
| 辽宁分片域名 `httplive.slave.bfgd.com.cn` | 本平台出口**解析不到**，测不了；用户联通侧未知 |
| 台湾成人台 6 台（15.204.105.50） | 全部出画面 ✔，日志确认 |
| 央视 `120.238.84.45:9901` CCTV-12 | 出画面 ✔，但起播那段刷了满屏 `non-existing PPS 0` + `videotoolbox_vld hwaccel initialisation returned error` + `Missing reference picture` → 从切片中间起播缺参数集，硬件解码初始化失败退回软解 |
| Brazzers `193.239.187.102` | 站是 master 清单，子清单分片路径 `2026/12/23/09/12/xx.ts` **只保留最近几十秒**，一落后就 404（不是我们拼错） |

## 没解决的

- **欧美 11 台**只有 Cloudflare 那条（国内 502），无直连替代
- **欧美另 7 台**虽有直连源，但源站限频极严，播放时刷清单频率高一点就会被掐
- 辽宁 8 台仍是组播代理（丢包，8~15fps），做不到满帧
- 台湾 28 个空台（4gtv 403 / LiTV 锁海外 IP）
- 央视 `120.238.84.45:9901` 那批起播的 PPS/hwaccel 报错（画面能出，但开头会抖）

---

## 2026-12-23 20:2x · 1.9.6(47) · 欧美区整片黑的代码级根因 + 音画失步真因

### A. 欧美区「都播不出来」的完整链条（三层，逐层揭开）

用户 1.9.4(45) 日志里 Playboy 那一段就是模板：
```
19:38:08  Playboy：探 2 条 → 0 条有数据 / 1 条慢待试 / 1 条不通直接跳
19:38:08  Playboy：1 条候选线路
19:38:08  起播 http://31.43.191.125:8080/live/restream/restream/158684.m3u8
19:38:12  第 1 条没出画面（超时）→ 所有候选都不通
```

1. **第一层（根子）**：`Info.plist` 里 `NSAllowsArbitraryLoads` 被
   `NSAllowsArbitraryLoadsForMedia` / `...InWebContent` 两个子键顶掉（iOS 10+ 规则），
   明文 http 的**域名**源全被 ATS 拦。裸 IP 源不受 ATS 管 —— 所以只有域名源成片失败，
   看着像源站坏了。1.9.5(46) 已修（包内 plist 已核验：子键不存在、加了 NSExceptionDomains）。
2. **第二层（今晚新发现，比第一层更致命）**：`HeadProbe.didCompleteWithError` 把
   `.appTransportSecurityRequiresSecureConnection` 和 `.secureConnectionFailed`
   都归进 `finish(.dead)`。这两个都不是「源站死了」，是自己这边没谈成。
   于是 2k.tstvs.com 在**探活阶段**就被踢出候选 → 每台只剩 31.43/88.212 那两台限频源
   → 整片全黑。**已改判 `.unknown`（不判死、排后、起播真拉）**。
3. **第三层**：31.43.191.125 的 158684（Playboy）/ 158558（Evil Angel）实测回 **403**，
   面板频道表里两台都在 —— 是它自己这两路上游挂了，不是编号拼错。
   88.212.7.11 限频极严：十几条连打整站 502，冷却 60~75 秒自恢复（封客户端 IP）。

### B. 音画失步的真因（不是解码器，是跳片）
```
19:51:26 http: Operation timed out
19:51:26 hls: Failed to open segment 5 / Segment 5 ... failed too many times, skipping
19:51:27 mpegts: Packet corrupt (dts = 8231351302)
19:51:27 ad: Invalid audio PTS: 24.992000 -> 29.960000
19:51:27 Audio/Video desynchronisation detected!
```
锁死在一整片 4.968 秒上：24.992 → 29.960 正好差 4.968。
**实测**：央视 `120.238.84.45:9901` 一片 = **5,485,088 字节 / 14.96 秒**才拉完
（片长只有 5 秒，需 8.6 Mbps，本机出口只有 ~2.9 Mbps）。
旧配置 `network-timeout=10` 必然超时；ffmpeg hls 的 `seg_max_retry` 默认 **0**，
对这一片直接放弃 → 丢整片 → 音轨硬接 → 永久错位 + 缺参考帧花屏。

### C. 1.9.6(47) 的改动
1. `Relay`：分片改走 `/sg/<id>/<源站序号>`（以前一律 302 直连）
   - 命中内存缓存直接回（12 片 / 80MB）
   - 未命中用与清单同一套兜底链（协议记忆 → 换协议 → 换备用端口 2082）
   - **403/509 不重试**，立刻退 302（否则会把敏感源打成整站 502）
   - 取不到才 302 退回直连 —— 最坏等于旧行为
   - 序号→地址映射独立于滚动窗口保存（留 60 个），刚被挤出窗口的片也能救
   - 源清单含 `EXT-X-BYTERANGE` 时不代理（字节区间语义会被整片取回破坏）
2. `Player`：`seg_max_retry=3` / `network-timeout=10→20` / `stream-buffer-size 2→8MiB`
3. `Player`：音画错位时整台重开重对齐 —— 判据是「硬时间戳跳变 + 随后 60 秒内持续失步」，
   连跳 3 次触发，最多 2 次。（单靠 `Invalid audio PTS` 计数永远触发不了：日志里只出现 1 次）
4. `HeadProbe`：ATS/TLS 失败从 `.dead` 改判 `.unknown`
5. CI：`build-ipa` / `build-ipa14` 去掉 push 触发（ARM/14 池抢不到机，只拖慢 intel）

### D. 端到端验证（不是只看状态码）
用与 Swift 完全相同的改写规则起本地复刻代理，ffmpeg 真解码：
```
250 帧 / 9.96 秒（25fps 满帧）/ 1920x1080 HEVC + AAC
分片偶发失败时 ffmpeg 自己重试补齐
```
结论：ffmpeg 完全接受 `/sg/<seq>` 这种无扩展名分片 URL，代理返回 `video/mp2t` 能正常解码。

### E. 仍未解决
- 31.43.191.125 / 88.212.7.11 的限频是源站行为，App 只能降低请求频率
- 欧美 11 台仍只有 2k 一条源，配额打满（509）时无源可跳
- 辽宁 8 台仍是组播代理（丢包），做不到满帧

### F. 下轮注意
- 装 47 后先看 Playboy 日志：应出现「起播 http://2k.tstvs.com:2082/...」且
  **不再**有「N 条不通直接跳」把 2k 剔掉
- 若仍有 `Segment ... skipping` → 说明这片是真拉不下来，看有没有「分片取不到，退回直连」
- push 一次只跑 intel 一条通道，别再造 3 个并发构建

## 1.10.4(55) — 「装了新版还是老清单」的真根因（v97 那版没治到点上）

### 现场
用户装 1.10.3(54) 后，App 设置页显示：
`当前清单版本 v93 / 分组 6 个 146 台`、`包里自带版本 v0`、来自「线上」。
包里明明有 v97、8 区、166 台，他却只有 6 区，两个新区（台湾新闻 / 台湾新闻 · YouTube）永远不出现。

### 根因（一个字段毁掉整份清单）
`Resources/sources.json` 里第 2 个分区「台湾新闻」**少了 `id` 字段**。
Swift 端 `struct GroupDTO: Codable { var id: String }` 是非可空类型，
合成的 Decodable 用 `container.decode(String.self, forKey: .id)`，缺键直接抛
`keyNotFound` → `SourceRepo.decode` 返回 nil → 整份清单报废。

于是：
1. `builtin()` 落到 `guard ... else` 分支，返回 `version: 0` → 设置页「包里自带版本 v0」
2. `remoteCached(builtinVersion: 0)` 的版本门槛 `p.version >= 0` 永远成立 → 本机旧缓存 v93 被采用
3. 线上那份 v98/v97 也是同一个缺 id 的 JSON → `fetchRemote` 同样解码失败（`解析失败`），
   永远不写新缓存 → 用户无论装几次新版、点几次「检查并更新清单」都是 v93

### 改动
1. **清单 v98**：补齐「台湾新闻」的 `id`；台 id 全局去重（新分区复用了台湾频道的 11 个 id，
   加上成人区两台「香蕉」同 id，SwiftUI 列表 id 重复会串行/错行）；去掉遗留的 `v:93` 干扰字段
2. **Models.swift 全部改宽容解码**：`PlaylistDTO` / `GroupDTO` / `ChannelDTO` 全部自定义
   `init(from:)` + `decodeIfPresent`，缺字段只丢那一个，缺 id 用名字兜底，绝不整份报废；
   `version` 兼容数字和字符串
3. **设置页新增一行「包里清单：v98 · 8 区 / 166 台」**，解码失败直接写明原因
   （以前只显示 v0，看不出是没找到文件还是解码失败）
4. **CI `scripts/check_playlist.py` 重写**：按 App 的解码规则逐字段校验——分区缺 id/重名、
   台缺 id/重名、源缺 url 一律不出包，并打印「Swift 解码等价校验通过」
5. **CI 取线上清单改为先校验再采用**：线上不合格就退回仓库内那份（build-ipa / build-intel 都改了），
   不会再出现「线上是坏清单 → 打进包 → 用户装了还是旧分区」
6. 线上 `zakatv-src.web.zaka.live/sources.json` 已同步成 v98（8 区 166 台，id 齐全，CF 未缓存）

### 下轮验收
装 1.10.4(55) 后看设置页三行：`当前清单版本 v98`、`分组 8 个 166 台`、`包里清单 v98 · 8 区 / 166 台`。
只要「包里自带版本」还是 0，就是我又漏了什么东西，别再往上叠版本。

---

## 2026-12-24 · 1.10.7(58) · YouTube 区「直链 6 小时过期」根治（常驻重签服务）

### 问题
「台湾新闻 · YouTube」12 台的直链是 YouTube 现签的，约 6 小时作废。以前清单里写死，
一过期整区黑；用户又不可能每 6 小时等我重新部署一次。

### 真相（这轮实测确认的五条）
1. **频道比视频 id 稳**：清单里存的 video id 是「某一场直播」，结束就变。必须用
   `https://www.youtube.com/channel/<CID>/live` 取「此刻正在播的那场」。
   12 个台的 channel id 已固化到 relay 的 relay.json。
2. **解析必须带 JS 运行时**：yt-dlp 2026.12 对 YouTube 走 n-challenge，无 node 直接
   `No video formats found`。容器里自带 node 的办法：下 node-v22.11.0-linux-x64.tar.xz
   用 python tarfile+lzma 解开（容器没有 curl/xz）。
3. **必须加 `--remote-components ejs:github`**：只放 yt_dlp_ejs 包目录不够，
   yt-dlp 要「distribution 记录」+ 远程组件，否则报
   `[jsc] Remote component challenge solver script (node) was skipped`。
4. **tv 客户端 + cookies 就够**，不需要 PO token（pot 提示可忽略）。
5. **App 本来就有「网关」这条动态入口**（Gw.swift），且网关解析出来的地址排在候选第一位。
   所以不用新做一套分发：把一个 PocketBase 记录当作「动态直链容器」，App 每次取到的都是
   15 分钟内重签的那条。

### 架构（三层，都在平台内）
```
YouTube 频道 (/live)
   ↑ 每 15 分钟，12 台串行
[relay 容器]  zakatv-ytrelay-x7k2（python + yt-dlp + node + 用户 cookies）
   ↓ 写 PocketBase
[记录站]      zakatv-yt-probe-x7k2（全栈站，listRule 公开读，updateRule 限 owner）
   ↑ App 用网关取：/api/collections/yt_chan/records?filter=key="yt_tvbs"&fields=base
[App]         gw 值写成 `yt|<key>%22&fields=base`，走新的 AppConfig.gwYt
```

### App 端改动（58）
1. `AppConfig`：新增 `gwYt`，读 `app-config.json` 的 `gw_yt`，可随站点刷新（不用重装改入口）
2. `Gw`：`yt|` 前缀 → 用 gwYt 作 base；`split()` 先剥前缀
3. `SelfCheck`：带 gw 的台先解析网关，拿新鲜地址当首条再测（否则永远判「连接超时」）

### 清单 v101
- `taiwan_yt` 12 台：`gw = "yt|<key>%22&fields=base"`，**sources 清空**
  （旧直链 6 小时必死，留着只会让探活白等 6 秒 × 12）
- 其余 7 个区一行未动

### 站点配置
`zakatv-src/app-config.json` 增加：
```
"gw_yt": "https://zakatv-yt-probe-x7k2.web.zaka.live/api/collections/yt_chan/records?filter=key=%22"
```
`gw_base`（台湾台/成人线的老网关）保持原样 —— 两条线是两个服务，混用会互相搞死。

### 验收数据（本轮实测）
- relay 一轮：`cycle done: 12 / 12`，每台 `source/yt_live_broadcast`、`exp in 359 min`
- 清单抽查：12/12 全 200，含 `#EXT-X-MEDIA-SEQUENCE`（真直播流），4~11KB
- 网关 URL（App 同款 UA）：200 / 1420B，`items[0].base` 即新鲜直链
- 直链直取：200 / 9001B / 0.055s

### 已知边界（下轮要先看这里）
- **cookies 会过期**：用户账号导出的 cookies 失效后 relay 全线 MISS（`No video formats`），
  表现是 12 台一起黑。届时让用户重新导一次 `youtube.com_cookies.txt` 换上即可。
- relay 容器的 node 装在 `/app/vendor`，重建容器后需重新下载（约 30 秒，代码已自动处理）。
- 每台 15 分钟一轮是因为频道可能断流/换场；直链寿命 6 小时，间隔再拉长也行，但断流恢复会变慢。
- 平台若把 relay 判崩溃暂停，YouTube 区会在 6 小时后逐渐全黑 —— 症状是「先是某几台，后全黑」。

## 2026-12-24 17:4x · 1.10.11 (62)：按真机日志修三处（不是调参，是根因）

用户装的 1.10.10 (61) 贴了整段 YouTube 区 + 成人区日志（17:37~17:41）。逐行拆出三条真问题：

### ① 解析接口自己被当成播放源（最要命）
日志实证：
```
17:40:00.346  寰宇财经：2 条候选线路
17:40:00.346  起播 https://…/api/collections/yt_chan/records?filter=key=%22yt_ghtv2%22&fields=base&s=3
17:40:00.767  寰宇财经：出画面 ✔（第 1/2 条）
17:40:10.810  断了一下，原地重连（第 1 次）
17:40:12.292  内核 cplayer: Failed to recognize file format.
```
中视新闻同样：起播这条 → 等满 5 秒超时 → 才跳真直链。

链条：中继 `if !looksPlaylist { replyRedirect(finalURL) }` 把 JSON 接口 302 回原地址 →
内核跟 302 直连拉回一坨 JSON → 界面上闪过一帧 → `Store` 判「出画面」→
`Fast.remember()` 把**解析接口地址**写进「已验证线路」（UserDefaults，TTL 20 分钟）→
之后每次点开这台都先起播这条必断的地址，先把重播机会烧掉。

改法（三层，缺一层都会回来）：
- `GwResolver.isGatewayEndpoint(url)`：`/api/collections/yt_chan` 或 `fields=base+filter=key` 或 gwYt 前缀。
  只挡 YouTube 解析库；台湾线 `live.php?id=` 那条长线 302 兜底是设计如此，不挡。
- `Fast.verified()` 看见就地清掉（老版本写进去的脏记录升级后自动消失）；`remember()` 不记。
- `Store.candidates` 的 `push()` 过滤；`Relay.needsRelay` 认出来就不进中继。
- `Relay` 非清单响应：如果最终地址是解析接口 → 502 + `markFailId`（起播立刻跳下一条），
  绝不 302 让内核去拉 JSON。

### ② YouTube 台整轮探活 = 纯白等 1.6~2.7 秒
12 台每台都是「探 3 条 → 0 条有数据 / 3 条慢待试」：
家宽到 `googlevideo` 直连必超时（只能走节点），解析接口那条又只回 JSON——
探活 100% 无结论，白等完再起播。`Store.run` 对 `GwResolver.isYouTube(ch.gw)` 的台整轮跳过探活。
真机量到的浪费：TVBS 1.63s、东森 2.11s、台视 2.74s、中视 1.61s。

### ③ 薄清单源（华视那类）「清单持续过期 + 音画错位整台重开」
```
17:39:18.548  内核 ad: Invalid audio PTS: 3.00 -> 5.00
17:39:20.507  内核 ffmpeg/demuxer: hls: skipping 1 segments ahead, expired from playlists
17:39:22.420  音画时间轴已错位，整台重开重新对齐（第 1 次）
17:39:33.574  清单持续过期（源给不出连续窗口）
```
华视那条清单只有 278 字节（1~2 片，`playlist_type/LIVE`，源站删得快）。
中继原来 `windowCap = min(8, max(3, srcKept))` —— 源回 2 片就只给 2~3 片，
每轮刷新等于整个窗口换掉，内核手上那份一秒前就作废 → 跳片 → 音画崩 → 整台重开（20 秒内 4 次）。

改：`srcKept <= 3` 时窗口留 6 片。这些源的分片本来就在 `segBody` 缓存 30 秒，老片从本机供，
内核要的那片永远在窗口里。厚源照旧 `min(8, max(3, srcKept))`，不动。

### 顺带实测（没改）
Brazzers 首源 `193.239.187.102` 用户那边报 `PES packet size mismatch` / `Packet corrupt`：
我这边同一地址 10 秒 250 帧零错误；2k 的 629192/629226/629184 各 240~250 帧零错误；88.212 我这边连不上。
→ 是他家到 193.239 的偶发丢包，不是死源，不动排序。

### 验收
CI：`build-ipa.yml` + `build-intel.yml` 双池跑 head `436be1e`。

## 2026-12-25 10:26– · 1.10.24(75)：连接账补最后一格 + 硬解崩了降软解（不整台重开）

用户：「开工」（＝补上轮说好剩下的 1.10.24 两处）

### 上一轮的骨架是半成品（重要，别再以为已经做完了）
工作树里已经有 `Net.HostConn.holdLive` 和 Player 的 `directHoldKey` / `hwFallback` /
`hwFailHits` / `hwDowngraded` 字段，但**没有任何调用点**——账本盖好了没人记账，
字段声明了没人写。这轮补的就是接线。

### 改动一：内核直连也计进连接账
- `PlaylistRelay.routesThroughRelay(_:)` 新增（`port != 0 && needsRelay`），`wrap` 改用它，
  让播放器能判「这条地址是我自己转，还是内核自己去连上游」。
- `Player.noteDirectPlayback(_:)`：不走中继的地址 → `HostConn.holdLive(Net.hostKey(url))`；
  走中继的不记（上游连接在中继手里，那边 acquire/release）；同 host 换台不重复记；
  `load` 里下发 `loadfile` 前调用；`stop()` 里 `releaseDirectHold()`。
- 接线后实测生效路径（代码核对）：`Net.swift:92` 探活见到 `liveCount >= 1` 直接判 unknown 不打；
  `Relay.swift:678` 清单请求见 `saturated` 就不新开连接。＝「播放优先」对内核直连那批台也生效了。

### 改动二：硬解撞崩 → 软解重载，不整台重开
真机证据链（1.10.21/22 日志）：
```
vt decoder cb: output image buffer is null: -12909, reconfig 1
hardware accelerator failed to decode picture
vd: Error while decoding frame (hardware decoding)!
cplayer: Invalid video timestamp: 50.917933 -> 50.052089
→ 音画时间轴已错位，整台重开重新对齐
```
- `readEvents` 日志分类新增两类硬解失败识别：
  重症（一次即降）`hardware accelerator failed` / `Failed setup for format videotoolbox` /
  `hwaccel initialisation returned error` / `Error while decoding frame (hardware decoding)` /
  `Cannot use hardware decoding`；
  轻症（两次才降）`output image buffer is null` / `vt decoder cb`。
- `noteHardwareFail(_:)`：出画后才算（起播期 PPS/SPS 噪音不误判）→ 记源站进 `hwFallback` →
  `setProp("hwdec","no")` + `loadfile replace` 同一条地址。不换源、不重新探活、不动候选顺序；
  重置 `loadAt/lastProgress/avJumpHits/softReconnects` 免得被上一轮计时器判死。
  每台每代只降一次（`hwDowngraded`）。
- `load()` 里 `softOnly = raw || softOnlySource(url)`（按 host 查 `hwFallback`），
  同源站下一个台直接软解起播，不再崩一次。
- `noteAvJump` 的「整台重开」前加一道：`!hwDowngraded && hwActive && 12 秒内报过硬解失败`
  → 先走 `noteHardwareFail(true)` 并 return。降过一次还错位才认「源本身时间轴乱」。
- 顺手把 `TsStitcher.gaveUpReason` 的「回退段超过 8MB」改成按 `dropLimit` 实际值打印（上轮遗留 #4）。

### 交付
- 1.10.24(75) / arm64 / iPad 专用 / iOS16 / 16,128,803 B
- sha256 `962156c378ef84d440625e8417a701bf004efc9cf69b61d472c714868da6c6fd`
- md5 `aefcb8c39a16ed4922f72864edee0595`
- Release tag `v1.10.24-75`；内嵌清单 **v121**（8 组 / 197 台）
- 新代码进包证据（与 output/ZakaTV-iPad-1.10.23_74.ipa 逐字节对照）：
  `内核直连上游，连接账 +1（探活/清单会让路）` 旧 0 / 新 1；
  `硬解被这台源的坏 GOP 撞崩了，改软解重载（不整台重开）` 旧 0 / 新 1
- 注意：CI 里 `grep -a` 查中文串会被二进制里的 NUL 骗成 0，必须用 python `bytes.count()` 核。

### 踩过的坑
- `build-ipa.yml` dispatch 与 push 触发的 `build-intel.yml` 会并发，一个 run 显示 `cancelled`、
  另一个 `success` 并出 Release —— 别看到 cancelled 就以为构建失败，看 Release/artifacts。
- 二进制被 strip，`nm` 查不到符号；验证新代码只能靠「字符串常量 + 新旧包对照」。

### 下轮
1. 等真机日志：看 `连接账 +1` 后「探 N 条 → 0 条有数据」是否明显减少；
   看硬解降级那条是否替代了「整台重开」。
2. 源的天花板没动（台湾成人 10 台单点 / 欧美 10 台单 2k、真 origin 只 185.245.0.223 一台）。
   要动只有「同上游不同 origin 的 reseller」或「订第二家」，都要花钱，等用户拍板。
3. 未做：PTS/PCR 平移（零带宽续接）——当前仍是丢回退段追平，约 2.4GB/小时额外流量。

## 1.10.29(80) —— 连接账泄漏 + 首帧顺延 + 体检入口提位（2026-12-25 下午）

用户反馈：设置里没有节点自检。截图「包里清单 v122」证明他跑的是 **77**，
节点体检是 **79** 才加的。80 把它挪到设置页第二组（紧跟「清单」），
标题写「节点体检 / 节点自检（按区测全部节点）」。

77 日志揪出的三条真问题（79 未覆盖）：

1. **连接账泄漏（最要命）**：`HostConn.holdLive` 那格只在 `Player.stop()` 归还，
   而 `Store.run` 的收尾路径「所有候选都不通，停在这里等用户操作」不调 stop。
   日志铁证：Dusk 两条已全判不通、没有台在播，却还打「面板并发已被播放占满 · c」。
   后果是之后每台的清单刷新都被「播放优先」跳过 → 永远拿旧清单 → 切什么台都起不来。
   修法：收尾调 engine.stop()；直连那格单独记（`direct`）并加 30 秒租约
   （播放中 poll 每 4 秒 touchLive），任何路径漏还都会自愈。
2. **首帧预算对 HEVC 太紧**：Dusk 两条实测都是活的（清单 200、首片 2.4MB、
   HEVC 1920×1080 可解），4.5 秒按 H.264 定的不够。
   修法：到点但中继近 3 秒仍在送分片字节 → 顺延一次，最多 +60%（4.5→7.2 秒）；
   一片没送出去的照旧 4.5 秒跳。`Relay.noteSegFlow` / `recentSegmentFlow`。
3. **自己压掉刷新却拿「上游停更」判死**：播放优先/退避时 `rolling.lastAdvanceAt` 不动，
   被 monitor 当成上游 8 秒没出新片 → 判断流 → 重连 → 配额更紧。
   修法：`Relay.refreshSuppressed(12)`，压过就不算 upstreamGone。

核验（与 79 包逐字节对照）：
- `节点体检 / 节点自检` 新 1 / 旧 0
- `首帧到点了但分片仍在往里送` 新 1 / 旧 0
- 包：16,184,284 B / md5 025a300b83187a7109a5c46c7640a32c / arm64 / 1.10.29(80) / 内嵌 v126

未做（下轮候选）：88.212.7.x 这类「多 IP 同集群共享面板配额」没按集群归组记账，
本次验证过 3 条并发仍 200，收益不明，先不动。

- 包：1.10.31(82) / arm64 / iPad / iOS16 / 16,209,900 B / md5 910ffdd714db95dff2086d45563e32fa
- 内嵌清单 v126（8 组 / 200 台）
- 进包证据（与 80 包逐字节对照）：「订阅节点（把你机场的全部节点加进来）」80:0→82:1；
  「只收 Shadowsocks + chacha20-ietf-poly1305」0→1；「非 ss/chacha20」0→1；
  「订阅节点：新增 」0→1；「一路跟到真分片」0→2；「清空导入的节点」0→1
- 注意：`plugin=`、`已导入` 这类 ≤15 字节串会被 Swift 内联，二进制里搜不到明文，别当没编进去

## 1.10.31(82) —— 订阅节点导入（用户问「怎么只内置了 9 个节点」）

根因：`SsPool.nodes` 是写死的 9 个（台湾1~5 / 香港1·3 / 日本1 / 美国1），
App 从来没有订阅导入功能 —— 用户机场里其它节点在 App 里不存在，体检自然只测得到 9 个。
设置页原文案「把你的订阅里**每一个节点**」与实际不符，已改。

改法：
- 新文件 `Sources/SubImport.swift`：粘订阅链接（或 ss:// 列表）→ 拉取 / base64 解码 →
  逐行解析 SIP002 与旧格式 ss://（自带密码）→ 落 UserDefaults（带内存缓存 + 锁）→ 上限 300 个。
  只收 `chacha20-ietf-poly1305`（隧道层只实现这套 AEAD）；带 `plugin=` 的、aes-gcm、
  vmess/vless/trojan/ssr/hysteria/tuic 一律跳过并计数 —— 不塞连不上的假节点。
- `SsNode` 加 `password`（内置共用机房账号，订阅节点用自己的）；`SsPool.nodes`
  = `builtin + SubImport.nodes`；Tunnel/Relay 所有 `SsWriter/SsReader(password:)` 改按节点取。
- 设置页加「订阅节点」分组（导入 / 已导入数量 / 清空），放在「节点体检」上面。
- 体检报告与入口文案同步改成「App 里这 N 个隧道节点」+ 导入后自动 N = 9 + 导入数。

未做：aes-256-gcm / vmess / trojan 隧道实现；体检并发（现在逐节点串行，30 个节点 5~10 分钟）。

## 1.10.32(83) + 1.10.33(84) —— 体检扩全区/直连对照 + 整份订阅内置（2026-12-25 下午）

### 83：体检从「两个区」扩到「清单里每个有明文源的区」
- `NodeBench.regions` 遍历全部 group，每区最多 2 台（节点 >14 个时 1 台），主机去重；
  只挑 `http://` 源（隧道不做 TLS），所以 `taiwan_yt` 组自动跳过。
- 每区先 `Tunnel.benchDirect` 打一遍**直连**做对照，再每个节点打一遍（3 路并发，60 节点时 6 路）。
- `benchOnce` 参数化 `SsNode?`：nil = 直连（原始字节），非 nil = SS 隧道（走 salt/子密钥）。
  `benchVia`/`benchDirect` 共用 `benchWalk`（跟 302 → m3u8 → 真分片，≥20KB 且 200/206）。
- 结论按区落地：直连更好 → `releaseHost` + 清 `node.best.<区>`；节点更好 → `forceHost` + 记 best；
  结论文本存 `node.advice.<区>`。报告开头给「区 / 直连 / 最优节点 / 建议」总览，
  明细每区只列前 4 名（60 节点全列会刷屏）。

### 84：用户订阅整份内置
用户发的订阅：`http://179.255.103.247:3386/gw/...` → base64 → 65 行 / 61 个唯一 host:port。
- 60 个是 `chacha20-ietf-poly1305`（密码与内置一致）→ 全量写进 `SsPool.builtin`；
  台湾5 / 香港11 / 日本4 / 韩国2 / 新加坡5 / 美国15 / 其它18。
- 1 个是 `aes-128-gcm`（日本-Basic-BGP-02 jp02:48812）→ **不内置**：隧道层只实现 chacha20，
  进来也是连不上（aes 要泛化 SsAEAD，未做）。
- 节点顺序从「写死 label 名单」改成 `tier()` 按地区分层：
  preferTaiwan [台,港,日,新韩,美,其它] / preferWest [美,日,港,台,…] / YT [台,美,港,日,…] / 默认 [港,台,日,美,…]。
- `sweepLatency` 60 个节点改为 4 路并发、每个测 1 次（原来串行 ×2 要几分钟还抢带宽）。
- `SubImport` 去重集合加入 `SsPool.builtin`：导入同一份订阅会显示「已内置，不用再导」，不翻倍。

### 核验
- 1.10.33(84) / arm64 / 16,221,185 B / md5 4fa8eef4ada82c56f5b913e96a2730b6 / 内嵌清单 v126（200 台）
- 60 个节点 label 逐个在二进制里核对，**缺 0 个**
- 新报告串：「两样都拿不到数据」「直连（节点没更快」「个节点没列出」「个这区 0 数据」各 1 处

### 下轮
- 等用户跑一次全区体检，把报告贴回来；按实测把每区默认走法固化（现在是体检自己落地，重装会重测）
- aes-128-gcm 支持（要改 SsAEAD 为可切换 cipher + SsWriter/SsReader 带 method）

## 1.10.34(85) —— 首帧顺延原来是空转（打点时机错）+ 隧道换节点提速（2026-12-25 傍晚）

用户贴的是 **1.10.29(80)** 的真机日志（14:06 那段）。逐行对完，80 里那条「首帧顺延」
在真机上**一次都没触发过**，是个死代码 —— 这轮就修它。

### ① 最要紧：顺延判据打点时机错，HEVC 台全被判死

80 的判据是 `PlaylistRelay.recentSegmentFlow(url, seconds: 3)`：最近 3 秒有没有
「真往内核送过分片字节」。可这个时刻原来只在 `serveSegment` 里、**`streamSegment` 整片返回之后**
才打点（`if !pumped.isEmpty { noteSegFlow(id) }`），而 `streamSegment` 要等这一片下完
（`pump.done.wait(timeout: deadline)`，最长 16 秒）才返回。

→ 首帧预算 4.5 秒到点时，第一片正卡在传输中间，`segFlowAt` 一次都没写过 →
判据恒为 false → 顺延永不触发 → 4.5 秒直接判「没出画面（超时）」。

真机铁证（80 日志 14:06:44 DORCEL TV）：
```
14:06:44.083  起播 http://88.212.7.11/live/test_dorcel_hd_hevc/playlist.m3u8
14:06:44.994  列表已补全绝对地址 · 631 字节 · 88.212.7.11     ← 清单 0.9 秒到手
                （0.9~4.9 秒之间一片安静：分片在拉，但没有一句「分片仍在往里送」）
14:06:48.923  DORCEL TV：第 1 条没出画面（超时），自动跳下一条   ← 3 条候选全这么死
```
本机实测同一个地址：清单 200，首片 **1,622,252 B / 1.57 秒**（1MB/s），
且这源的分片时长是 **4~6 秒**（不是常见的 2 秒）。用户家链路上这一片要 5~8 秒，
4.5 秒预算按 H.264 的 2.2~3.4 秒定的，差得不是一点。

修法：`SegPump.urlSession(_:didReceive data:)` 把字节**真写进内核 fd 之后**
（`sendAllBytes` 返回 true）就调 `noteSegmentFlowFor(segID)`，与 `noteRawBytes` 共用 0.3 秒限频。
顺延同时从「一次 +60%」放宽到「两次 +80%」（4.5 → 8.1 → 11.7 秒），
并且顺延过一轮后字节一停就立刻收预算（`budget = waited`），不再干等到下一档。

### ② 隧道节点「握手成功但一个字节不给」要白占 30 秒

`bridge` 读方向的超时原来是 `setReadTimeout(conn, 30)`。坏节点最常见的样子就是
TCP 通、SS 握手成功、目标零字节 —— 这种要占满 30 秒才换，用户那点首帧预算早烧完了
（80 日志 14:06:40「隧道 · 美国1 · 2k.tstvs.com」→ 14:06:41「美国1 没数据」算快的，
慢的时候就是一片黑）。
→ 首字节只等 **3 秒**，拿到数据立刻放宽回 30 秒；零字节的节点拉黑从 120 秒改 600 秒，
并且不再顺手把延迟表整个作废重扫（60 个节点重扫一遍本身就是一次带宽和配额冲击）。

### 核验
- 云端 Build（arm64 Release）：run **51743590867** · success
- 包 **ZakaTV-iPad-1.10.34_85.ipa** · 16,221,392 B · md5 07ebca7efee7dd14477813e59c4979e4
- 版本 1.10.34 / 85（Info.plist 已核）
- 进包差分（vs 84 包二进制）：
  - 「3 秒没给一个字节」84=0 → 85=1
  - `segID` 84=0 → 85=4
  - `noteSegmentFlowFor` 被内联（0/0，正常）
- 内嵌清单 v126（8 组 / 200 台）

### 这轮顺手查清的（Vixen 系，用户问「用我订阅里的所有节点去找」）
本机实现了 Shadowsocks 客户端（`vmg-probe/ssprobe.py`，chacha20-ietf-poly1305），
用用户订阅的 60 个节点当出口实测：

- **2k 面板**：629150 VIXEN TV / 629207 VIXEN HD / 629192 TUSHY TV / 629180 BLACKED 1 TV
  等 8 个通道 **60 个出口全打了一遍 —— 407 与出口无关**（这账号没订这些频道）。
  629288（现役 Blacked Raw）是 302→origin，其余全是 302。连打之后账号槽位被打满，
  后续请求一律 407，印证「max_connections=1 不能并发探」。
- **primep2**：拿美国 / 俄罗斯两个出口拉全表（4222 个频道，1.31MB），VMG 只有 3 条
  （104962 24/7 Blacked、101951 BLACKED 2、101948 BLACKED），**没有 VIXEN / TUSHY / DEEPER**。
- **tvclub / amazzin 那批「Blacked HD」(6178)**：美国/英国/俄罗斯/德国出口都能拿到清单
  和真分片（206KB/1.4s、1.2MB/3s），但**抽帧一看就是俄文付费墙**
  （«Вам необходимо оплатить просмотр!»）—— 付费墙是内容层注入的，换出口改不了。
- 结论：VIXEN / TUSHY / DEEPER 本体仍是 OTT 独占，公开池 + 60 出口 + 180 台历史主机全无真源。

### 补 · 2k 面板 VMG 通道的最终定性（串行重测，修正前面并发打出来的假 407）

⚠️ 教训：一开始我用 10 路并发 × 8 通道 × 60 节点打 2k，账号 `max_connections=1`
→ 槽位被打满，返回一大片 407，看着像「60 个出口全 407 = 账号没订」。
**那是假象**。退避后串行重测（间隔 1.6 秒）结果完全不一样：

| 通道 | 串行实测 | 抽帧水印 | 判定 |
|---|---|---|---|
| 629288 BLACKED RAW | 302→200 739B 有分片 | BLACKEDRAW.COM | ✅ 真（现役） |
| 629166 BLACKED RAW TV | 302→200 756B，分片 2.2MB | 左下 BLACKED.COM / 右上 PORNBOX | ✅ **真 BLACKED 内容**（新发现） |
| 629192 TUSHY TV | 302→200，分片 2.28MB | 左下 BRAZZERS.com | ❌ 贴牌 |
| 629180 BLACKED 1 TV | 302→200，分片 2.2MB | 右上 BRAZZERS TV Europe | ❌ 贴牌 |
| 629150 VIXEN TV | 407（三次串行都 407） | — | 这账号没这频道 |
| 629207 VIXEN HD | 之前抽帧 HOT GOLD | — | ❌ 贴牌 |
| 629247 / 629337 N1 BLACKED | 之前抽帧 erotic 5 / erotic 3 | — | ❌ 贴牌 |

629166 是真 BLACKED 内容，但它在 2k 这台（max_connections=1）上，
跟现役 629288（Blacked Raw）抢同一格配额 —— 没落清单，等用户定。

**Vixen / Tushy / Deeper 本体：60 出口 + 180 台历史主机 + primep2 全表（4222 频道）
+ 88.212 集群目录枚举（/live/tushy|deeper|blacked 全 503，只有 /live/vixen 200）
—— 全部零真源。**

---

## 1.10.37 (88) · 体检测法重写（87 报告全线数字偏低的根因）

### 用户给的 87 报告（2026-12-25 16:27）暴露的三类错

| 报告里写的 | 实测 | 差在哪 |
|---|---|---|
| 大立电视台「被面板拒（清单通但分片 403）」 | 清单 200 / 828B / 1.02s；**末片 189939.ts → 200 / 4,679,132B / 1.61s / 2.9 MB/s**；首片 189910.ts → 404 | 好源被判死（403 不是 404，是撞限流） |
| TVBS（50.7.38.210）「1/1 14 KB/s」 | 清单 200 / 282B；末片 033515 → 200 / 2,821,504B / 3.08s / **915 KB/s** | 慢 65 倍 |
| 央视 CCTV-5+「直连 1/1 13 KB/s」（86 报告同一台 1.9 MB/s） | 同一台两版差 146 倍 | 同一轮里自己把带宽分掉了 |

### 根因：**6 路并发打同一台源**

87 的 `start()`：`DispatchSemaphore(value: nodes.count > 20 ? 6 : 3)`，60 个节点同时打同一台。
两个硬伤：

1. **吞吐是假的**：用户宽带固定，6 条流各拉 400KB，每条测到的只是总带宽的 1/6。
   → 全线数字掉到 13~30KB/s → 「太慢不钉死」满屏 → 好节点被当慢节点。
2. **把好源打成 403**：面板按连接数/频率限流（2k 那类 `max_connections=1`），
   自己并行打过去槽位秒满 → 403 → 判「被面板拒」→ 强制走隧道。
   实测 15.204.105.50 串行 200/10MB、并发 6 路当时也全 200（运气），但 2k 必 403。

### 88 改了什么

- **不同主机并行 4 路，同一台源上的直连 + 全部节点逐条串行**（`NodeBenchModel.runHead/runRest`）
- **两阶段**：16KB/1.8s 快筛「能不能拿到数据」→ 对前 8 个做 400KB/4s 精测量真吞吐
  （16KB 还在 TCP 慢启动里，量不出速度）
- **直连也用 400KB 同口径**（`benchDirectFull`）：一边 16KB、一边 400KB 比速度本身不成立
- **结论列与「最优节点」列同一个对象**：87 只统一了变量来源，没统一选择口径
  （排序里「差 40KB/s 内比首字节」那一档仍会让两列分叉；本轮报告 TVBS新闻
   最优列写「香港-Pro家宽-06 234KB/s」、结论写「美国-IEPL-Pro专线-02」就是它）
- **403/407 改成主流判定**：87 只要有一个节点回 403 就整台判「被面板拒」
  （60 个出口里一个被列黑，整台就被强制走隧道）→ 现在要 ≥2 条路看到才判
- **「被面板拒」不再一律 forceTunnel**：没有任何节点拿到过数据时，强制走隧道也救不了，
  如实记「这轮没有节点救得回来」（`forceTunnel=false`）
- UI 说明改成「约 5~10 分钟」，并写明体检期间别同时播台

### 回归口径（装 88 后再跑一次，按这个对）

- 大立电视台应显示 `1/1 XX KB/s`（不是「被面板拒」）
- 央视/辽宁那批直连应在 MB/s 量级（不是十几 KB/s）
- 「最优节点」列的名字必须和结论里点的名字一致（不一致就是又分叉了）

## 1.10.38(89)：体检三条误判收口（88 报告的复盘）

88 的测法对了（串行），但 88 那份报告里还有三处判定自相矛盾，全都在 `NodeBench.decide`：

1. **判死只看最好那个节点，不看直连**：`if let b = best, b.r.ok > 0` 只检查节点。
   直连明明 `ok=1`（拿到 66KB/s）但没过 80KB/s 门槛时，一路落到「一个字节都没给，源本身可能死了」
   → CCTV-8K 那格出现「直连 1/1 66 KB/s」配「源本身可能死了」。现在加 `direct.ok > 0` 分支：
   拿到过分片一律不判死，只记「直连偏慢，保持原设置不落地」。
2. **判死只看一条源**：`Target` 只存 `bestSourceURL` 一条。辽宁都市主选 120.76.248.139 回 502，
   同台 `fb4wd00001:1111/rtp` 在用户播放日志里 1 秒出画面 → 被判「源可能死了」。
   现在 `Target.alts` 带上同台最多 5 条源，要下「死」之前逐条快筛复核，任一条活着就改判「主选源不通但另有源可用」。
3. **抖动数字会冲掉好配置**：以前只要 `direct.ok > 0` 就 `releaseHost`，只要 `best.ok > 0` 就 `forceHost`，
   而体检时用户常常正开着台播——带宽被分走（TVBS 直连测出 55KB/s，实测是 915KB/s）、
   单连接面板槽位被占（松视 15.204.105.50 报 403×2）。
   现在 `Verdict.land`：**只有「拿到数据且够看」才写配置**，偏慢/太慢/403/404/无数据一律不落地、
   不写 `node.bench.host.<host>` 时间戳、不写 `node.bench.at.<区>`（否则站点下发会被永久屏蔽）。

报告同步：总览多一列「未落地 N 台」，判据下面多一行落地规则，403 措辞改成
「按来源 IP 拒，或本机正在播/预热占着连接」——不再断言「源本身死了」。

### 回归口径（装 89 后按这个对）

- 辽宁都市 / 辽宁公共：不该再出现「源本身可能死了」，应显示「主选源不通，但同台另有一条源可用」
- CCTV-8K：不该出现「一个字节都没给」配「直连 1/1」
- 总览里「未落地」> 0 时，说明那几台的现有走法没动——这是预期行为，不是失败

### 补：一次性迁移（不然 89 装上也是白装）

88 那份报告不只是「显示难看」，它**已经把结论写进本机配置了**：
`node.bench.at.<区>` / `node.bench.host.<host>` 这两个时间戳一写，`AppConfig.applyStoredZoneRoutes()`
就认定「本机测过，别覆盖」，站点下发的走法从此被屏蔽。

89 首次启动做一次迁移：清掉 `node.bench.*` / `node.host.best.*` / `node.host.advice.*` / `node.best.*`
和 `zaka.tunnel.hosts`（强制主机表），然后站点 `zone_routes` 重新落地。标记 `zaka.migrated.bench.v89`，只跑一次。

## 1.10.40(91)：90 报告的复盘 —— 复测把好结论废掉了

90 那份报告只有 2 台进配置、10 台写「复测 X/Y，不够稳」，问题不在源，在三处：

1. **复测打错了台**（`NodeBench.start` ③）。`entries.first(where: { host == h })`
   取的是「同一台主机在**第一个**区的代表台」：107.150.60.122 在辽宁是 `lnys.m3u8`、
   在央视是另一条，结论若来自央视那条，复测却拿辽宁那条去打 → 0/3 → 不落地。
   现在 `hostPick` 保存 `(verdict, box)`，胜出的那条连它的代表台一起带走，复测打同一条台。
2. **吞吐被失败补测拖低**（`RunResult`）。`kBps = bytes / seconds`，而 `merge` 把
   失败补测的 4 秒也加进 `seconds`：直连第一次 400KB/1 秒 + 补测超时 4 秒 = 400KB/5s = 80KB/s
   → 卡在门槛上被判「不够看」，于是出现「直连 1/2 88KB/s」这种系统性低值。
   现在单独 `okBytes` / `okSeconds`，只算拿到数据那几次。
3. **复测把「自己打限频」当「源不稳」**。体检串行打 60 个节点，同一台主机几十次，
   复测落在限频窗口里必回 403/407。现在 `again.denied/noSub > 0` 且首次够看 →
   判「复测遇上游限频（自伤），按首次结果落地」；只有 404 / 空清单 / 超时才真判不稳。
   复测前加 1.2 秒冷却。

展示侧：合并结论会注明「按 <区>·<台> 那次」，因为结论里内嵌的数字来自胜出那台，
不写明就会出现「直连 88 / 节点 282，结论写直连」的横读矛盾（90 报告辽宁卫视、CCTV-1）。
KB/s 取整统一走 `kb()`（Int 截断 vs %.0f 四舍五入曾出现同一格 50/51）。

### 回归口径（装 91 后按这个对）

- 「复测 0/3」这类应大幅减少；剩下的应带具体原因（分片404 / 无数据 / 复测遇 403 按首次落地）
- 辽宁卫视 / CCTV-1 这种跨区同主机的行，结论后应写清「按 央视·CCTV-3 那次」
- 直连数字应明显回升（400KB/1 秒就该是 400KB/s，不再被补测的 4 秒摊薄）

## 2026-12-25 23:2x · 4K新片/女优区全配封面（清单 v136/v137）+ 女优区全站重做 + 1.10.41(92)

**封面**
- 来源：磁力站 xxxclub.to 同一条目的封面（catalog.json / names_ih.json 的 poster），按 infohash 一一对应。
- 落自建图床：`https://magnet-vault.web.zaka.live/covers/xc/<infohash>.jpg?v=<清单版本>`（CF 会缓存旧 404 兜底，必须带版本参数）。
- 补齐：4K 系列缺 187 张、女优区缺 294 张，全部下到 `magnet-vault/covers/xc/` 并 rsync 到部署机。
- 校验：4K 系列 1793/1793、女优区 428/428 全部 200 + image/jpeg。

**清单 v136**：8 个 4K 系列区 1649 部 + 8 个女优区 144 部每条加 `cover` 字段（v135 拉到 1793 台时只有 4K 系列带，v136 统一带 ?v=）。
**清单 v137**：8 个女优区按全站数据重做 —— 8 人共 428 部（Melissa 4→87 / Sophia 2→125 / Angel 14→51 / Jessi 10→9 / Lexi 3→40 / Savvy 26 / Amber 31 / Penny 59）。
- 规则：names_ih.json（474 条全站按名）→ filter_solo.is_duo 只留独演 → 只 4K/1080P → 同片取最高 → 按发布日期倒序 → 每部带 cover。
- 生成脚本 `vmgvod/gen_v137.py [版本号]`（读最新 sources.v*.json 做基线）。

**增量同步**
- `vmgvod/sync_actors.py [页数=30] [--deploy]`：抓 xxxclub 4K/1080P 分类最新页 → 命中 8 位女优且没见过的条目 → 取 magnet/infohash/poster → 合并 names_ih.json → 补封面 → 生成下一版清单（--deploy 直接上线）。

**App 1.10.41(92)**（提交 ae10aa1e / 7a137fb）
- ChannelDTO 加 `cover`（缺字段不崩）；ChannelRow 有封面时左侧 60×80 缩略图 + 片名两行 + note 一行。
- 磁力边下边播引擎接线：Magnet.swift + Relay /bt/<infohash>；build-ipa / build-intel 两条流水线都加「装 Go → 编磁力引擎库（gomobile bind TorrentKit.xcframework）」。

## 1.10.43 (94) 2026-12-25 夜 · 磁力片「一个字节都读不出来」的真因

真机日志（1.10.42(93)，07:37）：
```
07:37:22.255  起播 http://127.0.0.1:62841/bt/2fabfd12...
07:37:27.055  第 1 条没出画面（超时）
07:37:28.569  磁力读流出错 2fabfd12 off=0：torrent data downloading disabled
```

判定：**不是网络、不是节点、不是源**。
- `torrent data downloading disabled` 是 anacrolix 在「往磁盘写一个 piece 失败」后
  `disallowDataDownloadLocked()` 打上的标记，该任务从此禁止下载，Reader 每次等数据都直接返回这句。
- 触发条件对得上：92/93 的 `Stream.Close()` 只 `Drop()` 任务，**数据文件全留在缓存里**。
  4K 一部 7GB，看两三部就把 iPad 塞满；默认存储走 mmap，`ftruncate` 成功、真写页才 ENOSPC。

改了四处（vmgkit/torrentkit.go + Sources）：
1. `cfg.DefaultStorage = storage.NewFileOpts(... DisableMmap: true)` — 普通 read/write，写失败是明确错误，不再连带废掉任务。
2. 引擎启动 `pruneCache()` 清残留（我们从不续传，留着只占空间）。
3. `Stream.Close()` 切走即删该片数据（含 `.part`），4K 不再堆着。
4. `Stream.Read()` 遇 `downloading disabled` → `AllowDataDownload()` + 重新原优先级 + 原地重读一次（自愈）。
5. 元数据到了先看剩余空间：`free < 片长 + 1GB` 直接明说「空间不够」，不再表现为「永远转圈」。
6. Sources/Store.swift：`/bt/` 候选起播预算 40s/25s（以前沿用直播 4.5s，磁力首片根本来不及）。

另：自检入口从设置里搬到播放区右上角（`stethoscope` 按钮 → SelfCheckSheet），
版本行加 `b94` 标记，日志第一行就能确认装的是不是这一版。

核验纪律（本轮教训）：上一版交付的 ipa **包内没有「磁力开始/磁力进度」这些新串**，
说明交付的产物不是当次提交编出来的。以后交付前必须 `python3` 按字节核 3~5 个**本提交独有**的字符串，
核不到就不许发。

## 2026-12-26 08:3x — 95：真机自检数据的结论 + 直连找人加强 + 可选走节点

### 一、用户真机自检（1.10.43/94）到底说明了什么
```
引擎：就绪 · .../Library/Caches/torrents
文件：blackedraw.26.12.22... · 6245001249 字节
peer：peers=1 seeds=1 half=40 pending=141
读首 512KB：524288 字节 · 31.9 秒
读尾 512KB：524288 字节 · 0.0 秒
```
- 「首尾都能读出来」只证明**字节通路成立**（94 的存储修复有效），不证明能播。
- 读 512KB 要 31.9 秒：读这段必须先下完一整个 piece（6GB 片通常 4MB），
  等价 ≈130 KB/s；4K 实时需 ~2500 KB/s，差约 20 倍 → 必缓冲。
- 另一条片日志：`peers=0 seeds=0 half=40 pending=6`，20 秒零字节，播放器 20 秒超时后才报错。
- 结论：不是种子问题，是**该网络对 BT 的对外连接基本不通**（half=40 一直顶上限＝大量地址连不上）。

### 二、代码改动（vmgkit/torrentkit.go）
1. `DisableUTP=false`（原为 true）：只讲 uTP 的 peer 以前全丢。
2. `extraTrackers` 22 条，`t.AddTrackers()` 每条独立 tier（BEP12 同 tier 是备份，分 tier 才并发）。
3. `EstablishedConnsPerTorrent 80→150`、`HalfOpenConnsPerTorrent 40→80`（日志里 half 顶满）。
4. `MaxUnverifiedBytes 64MB→256MB`。
5. 速率采样 `sampleSpeed/ speedText`，`Stat()` 末尾加 `spd=`，新增 `SpeedKBps()/Got()`。
6. **可选走节点**：`NewClientProxied(dir, socks)` → `DialForPeerConns=false` +
   `AddDialer(dialer.NewSocks5(...))` + `TrackerDialContext` 也走 SOCKS；同时
   `DisableUTP/NoDHT/AcceptPeerConnections=false`（UDP 走不了 SOCKS，且入站会露真实 IP）。
   `Reset()` 支持切换模式后重建 client。
7. 本地两条端到端测试均通过：
   - `TestLocalMagnetStream`（直连）：真种子真做种端，首尾 256KB 逐字节一致。
   - `TestProxiedMagnetStream`（走节点）：本机起最小 SOCKS5，`socks 连接数=2`，字节一致。

### 三、Swift 改动
- 自检改判读：按 `实测 KB/s vs 需要 KB/s` 出结论（以前「首尾都能读出来＝可以边下边播」是错判）。
- 起播前 `warmup(8s)`：有字节立刻播；`peers=0 且零字节` → 8 秒内直接给可操作提示，不再等内核 20 秒。
- 播放中每 3 秒把 `磁力 X KB/s · 连接 N 人/做种 M · 需要 ≈Y KB/s` 写进状态栏（←》之前只有一句「正在连片源」）。
- 读流看门狗日志带速率与 peer。
- 设置 → 4K 新片：新增「磁力下载走节点」开关，**默认关**，旁边写明代价（一部 4K 7GB＝7GB 节点流量）。

### 四、仍未知（只有真机能答）
- 打开 uTP + 22 tracker + 150 并发后，直连能拿到几个 peer、多少 KB/s。
- 若直连仍 peers=0，只能靠用户自己决定是否打开「走节点」。

## 1.10.48 (99) 2026-12-26 · 磁力第三轮：预热「白做」的真因 + 滚到哪预热哪

### 真机日志（1.10.47/98，11:55~11:57）说明了什么

```
11:56:09.164  进磁力区 · 预热前 5 部首段
11:56:09.196  磁力开始 09c63f29 / ed8b574b / 7335b761        ← 3 路并发
11:56:17.945  点开 Wifey 26 06 27 Savvy Suxx                  ← 用户点的是 ed8b574b
11:56:29.215  磁力任务没起来 ed8b574b：metadata timeout: peers=1 seeds=1 half=44
11:56:29.224  Wifey …：磁力片这轮没连上片源
11:56:47.924  磁力预热就绪 09c63f29（38.7 秒）
11:57:02.581  磁力预热就绪 b00c61ca（53 秒）
11:57:06.526  磁力预热就绪 b845191a
11:57:08.033  磁力开始 7335b761（20 秒超时后又被起一遍）
```

结论三条（都不是网络问题）：

1. **预热做得再好，一超时就白扔。** ed8b574b 报的 `peers=1 seeds=1 half=44` 是「人已经连上了」，
   只是 20 秒没等到元数据。旧引擎在这条分支 `t.Drop()`：连着的 peer、已下的半分片全丢。
   用户 12 秒后点开同一部片，等的是全新任务，从头 announce —— 这就是「预热过了还是不秒开」。
2. **用户点开排在预热后面。** `prepare` 里 `while starting.contains(key) { wait }`，
   用户点的那部正好在被预热 → 白等预热那一轮，然后**直接继承预热的失败结论**。
   日志 11:56:17 点开 → 11:56:29 报「这轮没连上」，中间用户什么都做不了。
3. **预热打过全部写日志、失败的片还会被反复起。** 3 路 × 1.5 秒进度把日志淹了；
   7335b761 20 秒超时后 11:57:06 又起一遍（白占一路并发）。

### 改了什么

**引擎（vmgkit/torrentkit.go）**
1. `Add` 先按 infohash 查 `client.Torrent`，**同一部片复用任务**；元数据超时**不再 Drop**（只返回错误）。
   预热没到位，用户点开直接从已有连接继续等，不从头 announce。
2. 复用路径补挂这条 magnet 自带的 tracker 与 `x.pe` 直连地址。
3. 新增 `DropOrphans(keepCSV string)`：清掉「没拿到元数据、又没人引用」的空白任务
   （超时不 Drop 的代价），Swift 在 trim / stopAll 时调用。
4. 本地测试 `reuse_test.go`：超时后任务仍在 client 里 + 第二次 Add 复用并读出首段字节（逐字节比对）。
   `TestLocalMagnetStream` 同轮通过。

**客户端（Sources/Magnet.swift / Store.swift / App.swift）**
1. `prepare(ih, wait:user:)`：`user=true` 时**不等预热、不受预热失败冷却约束**；
   `user=false`（预热）失败写 90 秒冷却，别拿它反复占并发。
2. 新增 `prepareUserAsync`：用户点开/自检走这条（60 秒预算）。
3. 预热并发 3 → 2、元数据预算 20 → 35 秒、首段 3MB/25s → **1MB/12s**（够内核打开即可）。
4. 预热阶段不打 1.5 秒进度（每 6 秒、且只记日志不给用户看），失败文案改 `addThrottled`（一次失败一行）。
5. `pruneOrphans()`：keep = streams + starting（避免把正在预热的任务当落单清掉）。
6. **滚到哪预热哪**：列表每行 `onAppear` → `Store.sawRow(ch)` → `prefetch([ih])`。
   以前只预热进区前 5 部，滚到第 20 部点开还得等元数据；现在停在哪一屏，那一屏就是热的。
7. 版本 1.10.48(99) / `b99`。

### 核验

- 引擎：`go build` + `go vet` 干净；真种子做种端测试两条通过（超时未丢任务 / 复用后首段逐字节一致）。
- 包：`verify99.py` 按字节核 1.10.48(99)、b99、预热 1MB 文案、清理日志串、`mag.fail.`、
  旧「首段 3MB」文案已消失、`DropOrphans` 符号在二进制里、引擎静态链入。
- 未验：真机起播秒数（本机出口封 BT，量不了，不编）。

## 2026-12-27 16:5x · 1.10.62(113) b113 · 115 全链路只走中继带登录态

### 一、真机 15:58 那份日志（112）三条线路各自的死因
```
15:58:08.836  115 空 master（596 字节 / #EXTM3U ⏎#EXT-X-STREAM-INF… ⏎https://cpat）· 重取一次
15:58:09.042  115 还是空 master · 302 交回内核自己拉（带内置登录态）
15:58:12.847  内核 ffmpeg: https: HTTP error 403 Forbidden   ← cdnfhnfile.115.com 原档
15:58:16.181  磁力预热没到位 · 首片 0KB · 64KB/s（需要 ≈500KB/s）
```
- ① 转码清单：中继判「空」→ 302 给内核 → 内核没 Cookie → 403。
- ② 原档 mp4：同样 302 → 403。**本机实测：带 Cookie / 只带 115 UA / 都不带，一律 403**，
  这条线路任何情况下都播不了。
- ③ 磁力：与 115 无关，做种端太慢（64KB/s，首片 2MB 没齐、moov 在尾部）。

### 二、本机实测（同片 d0zjb311rhsizxij7，用 vmgvod/115cookie.txt）
- master `115.com/api/video/m3u8/<pc>.m3u8` → 200 / **596 字节 / CRLF** / 双档（BD 3840x2160、UD 1920x1080）
- 1080P 子清单 → 200 / **49580 字节 / 259 个 #EXTINF + #EXT-X-ENDLIST**（完整点播表，不是直播）
- 子清单里的片地址是**相对路径**（`/8c51ed…/xxx`）；拼绝对地址时带不带父 query 都行：
  两种拼法首片 + 中段片都是 **206 / 64KB / video/mp2t / 首字节 0x47**
- 结论：115 侧没问题，是 App 侧策略把好线路送去 403。

### 三、改动（Sources/Relay.swift, Sources/C115.swift）
1. `C115.bestVariant(_:want4K:)`：从 master 里挑目标档（4K 取最高、否则取最低），返回子清单地址。
2. `Relay.needsRelay`：**115 主机一律 true**（含原档 mp4），不再让内核直连。
3. `Relay.serve`：115 的非 m3u8 请求（整片/分片）走 `serveCloudFile`——带 Cookie + Range 透传、
   `URLSessionDataDelegate` 边收边发；非 2xx 时明确回 502 让起播立刻跳（不再 302、不再干等）。
4. `Relay.serveCloudPlaylist`（新增）：master → 中继自己挑档 → 中继代取子清单 →
   有分片就下发；没分片就 **Range 抽 64KB 首片实检**，拿到字节就重取一次，真不行才判不通。
   空壳再取一次（depth 限 1）。**全程不再出现 `302 交内核`。**
5. `Relay.finishCloudPlaylist`（新增）：115 子清单是**点播全片表**，不能走 `rewrite` 的直播滑动窗口
   （会把 259 片裁成最后 8 片、ENDLIST 被删 → 从片尾起播、拖进度没片）。
   改成整表原样保留，片地址换成 `http://127.0.0.1:port/sgc/<清单id>/<片号>`，映射存 `segURL[id]`。
6. `Relay.serve` 新增 `/sgc/<id>/<n>` 路由 → `serveCloudFile` 逐片代取。
7. 分片兜底：115 的分片取不到时**不 302 退回直连**（那等于 403），只回 502 让内核重试。
8. 版本 1.10.62(113) / b113，启动串把「空清单自动重取并交回内核」换成
   「115 子清单与分片全由中继代取·空清单先实检·整片由中继转发」。

### 四、构建与核验
- push `dab476c` → Actions `build-intel` success（run 52079822764，编译 0 error）。
- `verify113.py` → **VERIFY_OK**：版本 1.10.62(113)、新启动串在包、4 条新逻辑串在二进制、
  旧串（`1.10.61 (112)` / `115 空清单自动重取并交回内核`）已消失、清单 v180（27 区 2936 台、
  c115 首位 2734）、封面引用 2652 全在包内（covers_a 2674 / covers_cn 202）、磁力引擎仍静态链入。
- 核验坑（记着）：Swift 把 **≤15 字节**的串内联进指令流，`/sgc/`、`cloud seg gone` 在二进制里搜不到，
  别据此判「代码没进包」；核验要用超过小字符串上限的串。

### 五、仍开口
1. 真机起播秒数：只能用户点一部看（本机出口对 115 CDN 不稳）。
2. 115 原档 4K 直连：115 侧恒 403，改不了；4K 只能走转码清单的 3840x2160 档。
3. 磁力批：做种端速率问题，本版未动。

---

## 2026-12-28 · 1.10.70(121) b121

### 一、120 真机日志（05:39）里的问题 → 本版改动

| # | 120 日志现象 | 121 改法 |
|---|---|---|
| ① | 05:40:05 / 05:40:19 / 05:40:33 点直播台（ad_88/ad_87/ad_90）都在「在线字幕自动加载没成（没搜到）」 | `ChannelDTO.isVod`（有 released/added、`mav_` id、`c115:`/`vmg:` 源才算点播）；直播台 `setAutoCode(nil)`，不再打字幕站（那站按 IP 记罚） |
| ② | 05:41:45.870 MissAV 直连出画面 ✔ → 05:41:46.978 后台预检判「走节点」→ 05:41:54 断流 | `Tunnel.lockEgress/lockedEgress`：出画面后把这台主机出口锁死（10 分钟 / 换台解锁），`fetchMissav` 只照锁走；预检改 `Tunnel.egressHint`（内存提示，不 forceHost/releaseHost），锁着时预检直接跳过 |
| ③ | 「预检通过 · 80575 字节」两秒后「直连和节点都没取到（直连 HTTP 200 / 节点 HTTP 200）」 | 新增 `missavBrief()`：日志统一写 `HTTP 状态 · 字节数 · 含/无 #EXTM3U`（bothfail / prewarm / lockfail 三处） |
| ④ | 05:41:54.058 「中继 ∞ 秒前还在收上游数据 · 上游清单 ∞ 秒没出新片」8 秒就判断流 | monitor：`viaRelay && !isRelayHeavy` 才用中继统计；云盘点播、内核直连的流只按内核 bufferedTo / buffering 判（20 秒不动 / 缓冲 25 秒） |
| ⑤ | 台湾成人 7 台每台 `h264: non-existing SPS` + **全没声音** | `AppConfig.kernelDirectHosts = ["15.204.105.50"]`：从 `rawRelayHosts` 移除（rawKey 换 v121 防旧值回灌）、`Tunnel.forceHost/isForcedHost` 对它不生效 → 这些 `.ts` 直接交内核直连（自己从 PAT/PMT 起读，音轨全） |
| ⑥ | 05:41:08 「流给完了，原地续播（第 1 次）· …/85.ts」—— 已经换到奧視3台，底下还在续旧台 | Player 加 `loadedChannelID/staleStream`：setChannelID 检测换台、stop() 标 stale；`ended()` 见 stale 只记一行「旧台流已结束（已换台，不再续播）」不 reload |
| ⑦ | 05:39:31 东森新闻第 1 条 4.5 秒没出画面被跳；丢掉重签 1.2 秒就出画 | `GwResolver.dropStale(gw, maxAge: 300)` 点开前丢 5 分钟前的预签缓存；YouTube 直播首帧预算 4.5 → 9 秒（死链仍 1 秒跳） |
| ⑧ | 用户：直播台区要「台标 + 中文名」、要一眼看清 | `ChannelLogo`（彩色方块，台名简称：辽宁都市台→辽宁 / 东森新闻→东森 / TVBS→TVBS）+ 台名 18pt semibold、行高 46 |
| ⑨ | 用户：115 各区要「新片更新」按钮 / 115 更新要自动的 | 新增 `AutoUpdate.swift`：区→115 文件夹 cid 表；`webapi.115.com/files?...` 扫前两页（100/页），新 pickcode 变 `c115n_<pc>` 条目并入 overlay（UserDefaults）。每 24h 自动一轮（`autoNewPicksIfDue`）+ 封面墙 SortBar 上「新片更新」按钮（扫当前区） |

### 二、用户另外两条（本版没做，如实记）
- **MissAV 每日自动更新**：missav.ws 列表页被 Cloudflare 挡（本机实测 403 `Just a moment`），App 侧爬不了。
  App 每次启动会拉线上清单（这步已自动）；新片列表仍要这边抓完发新清单。
- **新片封面自动内置本地**：115 没有可用的缩略图接口（`/files/thumb` 回「服务器开小差了」）；
  115 新片目前 cover=nil，封面墙显示占位图。

### 三、构建与核验
- 提交 `4b05283` 推 main → build-intel 自动开编（run 52178401733）
- 核验脚本 `verify121.py`：版本 1.10.70(121)、21 条新标记在二进制、旧串「1.10.69 (120)」消失、
  清单 v181（28 区）、封面三个目录、字幕 ≥18、磁力引擎静态链入

### 四、用户新提（→ 122 待办）
1. **磁力站每天自动更新 8 大系列 + 女优专区新片**：有新片自动离线下载到 115 对应文件夹；
   封面自动收（内置本地）；同片多档画质取最高档（4K 优先）。
   → 计划：GitHub Actions 每日定时任务（cron）跑 daily_update.py：抓磁力站新片 → p115 推离线 →
   下封面 → 更新 sources 并推到 `update/sources.json`；App 端 remoteURLs 加 jsDelivr/json 源。
2. **女优专区新增 Isa Bella**（新建区 + 115 对应文件夹 + 封面）。
3. MissAV 每日自动更新（App 侧爬不了，CF 挡；只能这边定时抓 → 同上 daily 任务一起做）。
4. 新片封面自动内置本地（同 1）。
5. 女优专区新增 **Ambar Lapiedra**、**Nicole Vaunt**（各建区 + 115 文件夹 + 封面）。
6. 女优专区新增 **Bonni Gee**（同 5）。
7. **分区视觉（122）**：8 大系列区 → 显示官网英文 logo 图标；女优区 → 显示「女优海报 + 名字」组合；
   海报可从 Vixen Group 官网的女优介绍页取。

## 2026-12-28 09:5x · 1.10.72(123) b123 已核验并交付（121+122+123 三代合一）

### 一、构建
- 提交 `e0529b8` → build-intel run 52201818696 **success**（01:23 → 01:47，编译 0 error）
- 产物：`dl-123/ZakaTV.ipa` 394278487 字节 → 交付 `output/ZakaTV-iPad-1.10.72_123.ipa`
- MD5 `ec6a8beb810272e1f0a91ccff877d43d`

### 二、核验（verify123.py · VERIFY_OK）
- 版本 1.10.72 (123)；旧串 `1.10.71 (122)` 已从二进制消失
- 4 条新标记在二进制：六区接新片更新 / 女优区横版 poster / 193 张封面全内置 / landscape
- 包内清单 v183 · 34 区 · 5622 台
- covers_a 2954 张 / covers_cn 202 张 / covers_mav 2399 张 / subs_mav 18 条
- 六区实点：Isa 64 / Ambar 23 / Nicole 16 / Bonni 25 / Azul 65 / Ella 94 = **287 部，4K 153**（41/17/9/15/15/56）
- 无封面 5 部（全在 Ella，2020 前后老片，站上无海报、115 无可取帧转码流）→ 占位图

### 三、这一版覆盖的内容
- 121：120 日志六处（直播台不搜字幕 / 出口锁 / 预检日志统一 / 断流判据 / 台湾成人内核直连修没声音 / 换台不续旧）+ 东森旧直链 + YouTube 首帧 9s + 台标方块 + 新片更新按钮 & 24h 自动扫
- 122：5 位新女优区 193 部 + 封面内置 + 卡框按清单 poster 下发 + 清单 v182
- 123：第 6 位 Ella Reese 94 部（4K 56）+ 新区接上新片更新 + 清单 v183

### 四、仍开口
1. **磁力站/MissAV 每日自动抓新片流水线没搭**：现在「抓新片→推 115 离线→收封面→出新清单」仍是手工。要做成每天自动（GitHub Actions cron + daily_update.py），还没写。
2. 真机观感（台标字号、横版海报裁切、直连是否真出画面）只能用户看。
3. Ella 5 部封面缺图源。

## 2026-12-28 12:29-13:30 · 1.10.75(126) · 8 大系列区官网英文 logo + 主站清单同步

### 一、这版做的两件（用户「开工」= 123 交付时我提的 126 计划）
1. **8 大系列区显示品牌官网英文 logo（内置本地）**
   - 官网（blacked/tushy/deeper/vixen/slayed/milfy/wifey/blackedraw/tushyraw）首页
     都内嵌同一份 SVG sprite，9 个品牌字标是 `<symbol id="xxx-logo">`。
   - 本地到不了这些域名（DNS 拿到占位页、curl 被 Cloudflare 403），
     改在 **GitHub runner 上抓**（`daily/probe_logos.py` + `.github/workflows/probe-logos.yml`），
     9 站全部 200，HTML 走 artifact 拉回。
   - `daily/extract_logos.py` 从 sprite 抽出 symbol，viewBox 从引用处
     （`<svg viewBox=".."><use href="#xxx-logo">`）取，落独立 SVG，无外部引用；
     chromium 无头渲染成透明底 PNG（H=192 → trim → 统一 H=144）。
   - VIXEN 用的是官网十周年版（VIXEN + 10 YEAR ANNIVERSARY），用户明确说「10周年版图标可以用」，
     先裁过一版（纯 VIXEN 字标）又换回原版。
   - 进包：`Resources/logos_series/`（9 张 / 244KB）→ project.yml folder reference →
     包内路径 `ZakaTV.app/logos_series/`。
   - 清单：9 个系列区下发 `logo: "bundle:logo_xxx.png"`（`daily/apply_logos.py`），
     App 读包里那张，不走网络。daily.py 原地改 groups、不重建数组，字段会一直留着。
   - UI 两处：左栏 groupRow（logo 顶掉 emoji，15pt，选中 17pt，宽度上限 170）+
     封面墙 SortBar 最左（16pt + 分隔线）。
2. **主站清单 v185 → v187**（`zakatv-src-live/deploy_v187` → deploy-site.sh = DEPLOY_OK），
   回读 https://zakatv-src.web.zaka.live/sources.json = v187 · 34 区 · 5643 条 · 9 个 logo 字段。
   注：v185→v186 条目其实没变（今天 daily 没抓到新片），只是版本号/时间不同。

### 二、顺手改的
- 磁力区（vmg_ 前缀）计数从「N 台」改「N 部」，直播台仍是「台」。

### 三、构建与核验
- 提交 `ac61761`（前两次：9be329d 主体、b9a919f3 放宽宽度）
- build-intel run 52228247316 **success**（编磁力库 ~9min + xcodegen ~9min + 编 arm64）
- 中途失败一次：`SeriesLogo.load` 里 `(raw.dropFirst(..) as String) as NSString`
  → `String.SubSequence → String` coercion 报错（App.swift:723），
  改成 `let fn = String(raw.dropFirst(..))` 后过。
- 产物：dl-126/ZakaTV.ipa 396,730,728 B → output/ZakaTV-iPad-1.10.75_126.ipa
  MD5 `3fbaad27912ed2c8aa8cb5fd7d29eef9`
- `verify126.py` → **VERIFY_OK**：版本 1.10.75(126)、旧串消失、3 条新标记在二进制、
  包内清单 v187·34 区·5643 条、**9 个系列区 logo 逐个核到包内真文件**、
  系列区 0 条远程 logo、bundle 封面缺 0 / 远程 0、
  covers_a 2966 / covers_cn 202 / covers_mav 2408 / subs 18。
- 包内实测路径：`Payload/ZakaTV.app/logos_series/logo_*.png`（9 张都在）。

### 四、仍开口
1. Ella Reese 5 部老片（2020 前后）站上无官方海报、115 无可取帧转码流，仍占位图。
2. 今天 daily 那轮没抓到新片（条目与 v185 一致），只涨版本号。
3. 真机观感（logo 大小、宽字标缩放）只能用户看。

## 2026-12-28 18:4x · 1.10.80(131) b131 · MissAV 整区点开不动（130 真机日志）

### 一、日志里到底发生了什么（130 · 18:37-18:40）
1. 18:38:15 进 MissAV 区 → 预检只拿了**区里第一部**片的清单地址。
2. 18:38:17 那一条回 `404 · 27150 字节 · 无 #EXTM3U`（头里 `cf-cache-status: EXPIRED`）→ 判「片源被挡」。
3. 18:38:17-18:38:25 换节点试 4 个，全 404 —— 换的是
   **香港-Pro专线-01…04（机房出口）**，家宽（住宅出口）一个都没试。
4. 4 个全挂 → `setBestNode(nil)` 把钉住的线清掉。
5. 用户点 C 3004 → 1080P 14 秒超时 → 720P → 中继上游超时 → `loading failed`。

### 二、实测（GitHub runner 出口，probe/mav7.py · probe/mav7_out.json）
同一批地址从干净出口取：

| 条目 | 结果 |
|---|---|
| mav_c-3004（用户点的那部） | **200 · 73379 字节 · 真 #EXTM3U** |
| mav_skmj-821/822/824、mtes-154、c-3005 | 200 · 真清单 |
| mav_rki-778、mudr-416（区里最前两部） | **404 · 27150 字节 · `<title>Not Found</title>`** |

回页面重新解 uuid：`rki-778` 页面上的 uuid 跟清单里**完全一致**（`c544a778-…`），
那一条从干净出口也是 404 → **不是 uuid 轮换，是源站撤了这几条片**。
结论：URL 是好的；问题在「拿一条死片当整台 CDN 的健康判据」+「换线只换到专线」。

### 三、本版改动
1. **进区预检抽 3 部不同片**（`prewarmMissav([String])`，Store 侧取前 8 条去重取 3）：
   任意一条拿到真清单就算这台通；全失败才算不通，扫线用第一条「还活着」的地址。
2. **换线只挑家宽**（`scanMissavNodes`）：家宽优先、最多试 8 个，日志写「家宽 N 个先用」。
   （原来用 `SsPool.order`，家宽偏好只写在 `openTunnel` 打分里，扫线这条路根本没带上。）
3. **单条源被撤单独记账**（`mavGoneSrc`，30 分钟）：`404 + <title>Not Found</title>`/27150 字节
   → 记「这条源已撤」，`fetchMissav` 直接 410 返回，不扫节点、不清钉住的线、不算整台不通。
4. 启动横幅加三条标记（换线只挑家宽 / 一条片被撤不连累整区 / 预检抽 3 部）。

### 四、验证
- `verify131.py`：版本 1.10.80 (131) · b131 · 新标记在二进制 · 旧串 `1.10.79 (130)` 消失 · 清单/封面/台标不退化。
- 真机未验：家宽节点能不能过 CDN，只能用户点一部看；点开日志里会写
  `MissAV 换节点通了 · 台湾-Pro家宽-01 …` 或 `换过 N 个节点都不通`。

### 五、131 追加实测（2026-12-28 19:0x，vmg-probe 的 SOCKS + curl 走真出口）
同一批地址换出口取（`Attention Required! | Cloudflare` = 被 CF 拦）：

| 出口 | c.surrit.com 结果 |
|---|---|
| 台湾-Pro家宽-01/03、香港-Pro家宽-08/10、日本-Pro家宽-01 | **403 · 4545 字节 · "you have been blocked"** |
| 美国-Basic-01、美国-IEPL-Pro-01、新加坡-IEPL-01 | **403** 同上 |
| 香港-Pro专线-01 | 超时 |
| GitHub Actions runner（不被当成代理的 IP） | **200 · 真 #EXTM3U** |

结论修正：**换节点对这台 CDN 是死的**——7 个节点（含家宽）全 403，
所以 131 的最终版不再靠「换线」，而是：
1. 出口被证过 403 就记 30 分钟（`mavEgressBlocked`），之后直连/节点哪条被证过就不再撞；
2. 扫线最多 3 个（原来 4/8 个，白花首帧预算）；
3. **取数硬顶 9 秒 → 12 秒**（`fetch` 里 semaphore 的硬顶，原来 9 秒，
   按地址定的 8 秒/10 秒根本跑不完，日志里一律记成「超时」——130 那两条 14 秒就是这么来的）；
4. 分片直连 2 秒 → 8 秒（一片 1~6MB）。

### 六、夜匣的解法（用户点名要照它做）
夜匣（`qihuang-repo/Sources/Net/MissAVSource.swift` + `MissAVProbe`）在**同一台 iPad、同一条联通网、不挂代理**下能播 MissAV，路子是：
1. 片单里的清单地址直接试；不行就先拿普通请求抓**片源页 HTML**，里面常常写着现成地址；
2. 还不行就开**真 WKWebView** 把片源页跑起来，页面自己的播放器去要清单，再用 JS 从
   `performance.getEntriesByType('resource')` / `<video>.currentSrc` 里把它正在用的那条 m3u8 抄下来；
3. 顺手把 surrit 域的 cookie 收着，播放时一并带上；页面撞人机校验就退避，别拿多个域名连着撞。

131 照这套做进 ZakaTV：
- 新文件 `Sources/MavResolve.swift`：`quickCapture`（页面 HTML，把 JSON 里转义的 `\/` 还原后
  取 `c.surrit.com/<uuid>` 拼 1080P/720P）+ `MavProbe`（真内核 + JS 抓 m3u8 + 收 cookie）+ 20 分钟记忆；
- `Store.mavNeedsResolve`：点开前 1 秒级确认清单活不活，不活就直接重新解析（不再白等两条候选的超时）；
- `Store.resolveMavAndReplay`：解析到新地址就换上去重开（每条只解析一次）；
- `PlaylistRelay.setMavCookie`：清单/分片带 surrit cookie。
- **清单本机化（用户要的「m3u8 内置到本地」的可行版）**：媒体清单抓到就存
  `Caches/mav_pl/<host><path>.m3u8`（第一行写它自己的地址），12 小时内再点开直接用本机这份，
  只把分片交给中继去 CDN 取；分片全废/清单坏掉就把这份缓存删掉重抓。

## 2026-12-28 21:1x · 1.10.81(132) · 女优官网海报+官网名 / 台标写法归一 / LTX 封面 / DMM 自动补封面

### 一、这版四件（用户点名）
1. **女优专区改官网竖版海报 + 官网名**（用户：「官网女优海报+名字，全都内置本地，
   尺寸按官网的来，一眼就知道是哪个女优的专区」）
   - 源：Vixen Group 模特墙竖版原图（官网 620×1060），14 位取齐（7 位在 vixen 模特墙，
     其余在 8 大系列各站演员墙）；`probe/actors/` 有原页与产出记录。
   - 入库：`Resources/actors_a/<slug>.jpg`，存 300×513（620×1060 等比缩图，不裁）。
   - 清单：14 个 `vmg_a_*` 区 `name` = 官网名、`image` = `bundle:<slug>.jpg`。
   - UI：`ActorPoster`（左栏行）/`ActorPosterHeader`（进区头图）都读包内，头图 52 宽 × 等比高。
2. **台标名写法归一**（用户：「直播台的台标也没改啊还是原来那样」）
   - 真根因：清单 `tv_tw_cti.png` vs 包里 `tv-tw-cti.png`、清单 `tv_uni_cctv1.png` vs 包里 `cctv1.png`。
     130 实测 154 个台标 107 个读不出来 → 全回落色块。
   - `SeriesLogo.load` 加第三级：`indexedLoad` 建「只留字母数字、去掉开头 tv」索引，
     再补「互为前缀」匹配。清单 154 / 包内 153，归一后 0 个对不上。
3. **LTX 新片封面**（用户：「LTX区新加入的片子封面还是黑的」）
   - `wanz-219` 补官方封面（横版卡合成，不裁人物）；LTX 891 部零缺封面。
   - 真缺图时卡片明写「暂无封面」，不再是一块黑（免得被当成加载失败/片坏了）。
4. **每日按番号去 DMM 补封面**（用户问「DMM 日片封能不能全内置本地」的可行版）
   - `daily/fetch_dmm_covers.py` 接进每日更新：点播区新片按番号取封面，竖版转横版卡。
   - 实测正确路径命中约七成；取不到不写坏清单。

### 二、上一版为什么没出包（不是环境）
- 真报错：`Sources/App.swift:847:46: error: cannot find 'dir' in scope`
  —— 132 新加的 `indexedLoad` 兜底里，`dir` 在循环外被用了。
- 修法：把那三个目录再包一层 `for dir in [...]`。提交 `7e20a2b`。
- 注：之前那次「编译失败」的 run 日志其实被 macOS 池排队取消，拿不到日志；
  改从有真实编译的那条 run（52296632315）job 日志里取出报错。
- 中途 `git rebase origin/main` 撞了大冲突（本地与远程同内容不同 sha），
  已 abort 并核对 `git diff origin/main HEAD` = 只差 App.swift 那 3 行，再推。

### 三、构建与核验
- run **52302371410** success（13:13Z 起，约 15 分钟；`ac61761` 之后的 `7e20a2b`）。
- 产物：`dl-132/ZakaTV.ipa` 398,183,681 B →
  `output/ZakaTV-iPad-1.10.81_132.ipa`，MD5 `25d6e9f91f9030c0b8b503b4842555f1`。
- `verify132.py` → **PASS**（脚本已修：目录条目不计入张数；「暂无封面」按「暂无」核，
  因为 Swift 字面量在二进制里被拆开存）。
  - 版本 1.10.81(132)、旧串 `1.10.80 (131)` 消失、三条新标记在；
  - 清单 v196 · 34 区 · 5570 台；14 张海报逐张读 JPEG 头 = 300×513；
  - 台标 154 / 153 归一 0 缺；covers_a 2968 / covers_mav 2408 / series logo 9 / subs 18；
  - LTX 891 部无封面 0。
- **`sim132.py`（模拟真机）→ SIM_OK**：复刻 App 三级查找，把清单里每条资源走一遍：
  女优 14 + 系列 logo 9 + 台标 154 = **177 条全部一级精确命中**（0 条需要兜底、0 条读不到）；
  点播封面 5368 张全部包内精确命中。
- 可安装性：Bundle ID `com.zakatv.ipad`、最低 iOS 16.0、iPad only、arm64 thin、
  28 个框架（Libmpv/Libavformat/Libavcodec 在）、包根 sources.json 3.17MB。

### 四、仍开口
1. 真机观感（海报大小、台标清晰度）只能用户看。
2. `ActorPoster.ratio` 用 256/150=1.7067，实际图 300×513=1.71，
   差 0.2%（fill+clip 会裁掉不到 1px），要不要精确到 513/300 听用户的。
3. DMM 那七成命中只覆盖有番号的日片，欧美片仍靠原封面源。

---

## 2026-12-29 · 1.10.82(133) 出包交付（界面四项 + MissAV 播放链三条修复）

### 一、这版改的（用户上一条点名的四条 + 132 日志里的三条）
1. **女优专区改官网海报墙**：左栏从「一行一张小海报 + 旁边小字」改成 `LazyVGrid` 两列，
   名字烧在海报底部深色渐变带上，字号统一。14 张全部重做（`Resources/actors_a/*.jpg`）。
   - 第一次合成把渐变方向画反了（最底下最透明），`3f4ed5f` 从原图重做，
     采样核过：底部亮度 18~26、中部 100~168（底部确实是深色带）。
2. **左栏 172 → 220**（`.frame(width: 220)`）。172 里塞不下 10.6:1 的宽字标
   （BLACKED RAW 被压到 8pt 高），也塞不下一格海报上的名字。
   左栏是浮层，加宽不吃播放区。
3. **分区图标放大**：系列字标 15/17 → 25/28；🔞 14 → 21；分区名 13 → 14。
4. **取消 DEEPER 单独放大**：132 给 `logo_deeper` 加了 1.32 倍高，结果它跟旁边九个不在一个调上
   （用户原话「peeper 图标还是和其他的不一致」，按 DEEPER 理解；已请用户确认是不是它）。
5. **直播台台标 46 → 58 + 深色衬底 + 圆角**；无色块回落 46 → 66（同尺寸，一行不高一矮）。
   - 中途走过弯路：先把台标图裁透明留白缩到 88%，发现原图本来就占满画布，已还原（`ca0f601` 里含还原）。
6. **播放链三条（132 日志点出来的）**：
   - 重新解析拿到的地址**先实检再起播**（200/206 且含 #EXTM3U 才算），多候选逐条验；
   - 撤片按 **uuid** 整体跳过（同一部 1080P 404，720P 不再去换 3 个节点白花 14 秒）；
   - 线上清单**先探版本再拉** + 同步去重 + 台表/可见列表按版本缓存（修主线程 1.6 秒卡顿）。
   另：磁力预热去重、冷种清出池、切点播不清池（`d1dd5e3`）。

### 二、构建
- 本地 HEAD = `3f4ed5f`，工作区干净。
- intel 池 run **52422342768** success（01:06Z 起，约 40 分钟；7 步装 xcodegen + 缓存 SwiftPM 各花 ~10 分钟）。
- 标准池 run 52422347233 是我上一轮为避免两条抢机器主动取消的（conclusion=failure 但 job=cancelled），不是编译失败。
- 产物：397,452,829 B artifact → `dl-133/ZakaTV.ipa` 398,207,017 B
  → `output/ZakaTV-iPad-1.10.82_133.ipa`，MD5 `2b26b30c6c43a977de3815c56a10a0b7`。

### 三、核验
- `verify133.py` → **PASS**：版本 1.10.82/133；清单 v196·34 区·5570 台；
  14 张海报 300×513 且底部都有名字条；台标 154/153 归一 0 缺；
  covers_a 2968 / covers_mav 2408 / 系列 logo 9 / subs 18；LTX 891 部 0 缺封面。
  - 本轮新增第 8 段：**界面四项源码级核**（左栏 220 / 海报墙 `count: 2` / 台标 58 / 色块 66 / 字标 28-25，
    负向核 `width: 172`、`return 1.32` 已消失）。UI 数值编进二进制核不到字符串，所以核源码。
- `sim133.py` → **SIM_OK**：女优 14 + 系列 logo 9 + 台标 154 = 177 条全部一级精确命中，
  点播封面 5368 张全在包里。
- 可安装性：`com.zakatv.ipad`、minOS 16.0、UIDeviceFamily [2]、arm64 thin、28 个框架（mpv/ffmpeg 在）。

### 四、仍开口
1. 「peeper」按 DEEPER 理解改的，若指别的系列要等用户点名。
2. 真机观感（海报格大小、名字字号、台标衬底）只能用户看。
3. `ActorPoster.ratio` 仍是 256/150，实际图 300×513，差 0.2%，未改（等用户要不要精确）。
4. 下载 artifact 的坑：aria2c 带着 Authorization 头去打 blob 签名链会被拒（errorCode=24），
   要先 curl 取 redirect_url 再用 aria2c 无头多线程下（10 连接约 2MB/s）。


## 2026-12-29 · 1.10.84(135)（含 134 的全部改动）

### 这版要解决的三件事（用户这一轮点出来的）
1. **全区自检跑完直接闪退** —— 根因：`SelfCheck.render` 把 5570 台逐台写进报告
   （每行还带 detail，整份近 1MB），回到界面被 `Text(sc.report)` 整段渲染，
   SwiftUI 排版时内存顶爆。正好是「走到最后」那一下。
   改法：① 报告瘦身——逐台只列**不通的**，通的按主机汇总，detail 截 72 字，
   整份再加 240000 字硬上限；② 完整报告落到 Documents/自检报告-MMdd-HHmm.txt；
   ③ 界面只渲染前 8000 字预览，「复制自检报告」仍给完整版。
2. **直播台图标「还是老样子」** —— 133 只把 46 加到 58，视觉上确实看不出来。
   135：台标 72（色块同步 80、圆角 14、描边 0.16）。
   台标图本身核过：153 张全是 96×96、内容占满画布（不透明 96%），不是留白问题。
3. **LTX 新片 60 部没封面** —— 那 891 部是包内清单里的（封面内置），
   新片是 `AutoUpdate` 每天扫 115 文件夹**临时并进来**的，清单里没有这些条目。
   135：`AutoUpdate.dmmCover` 按番号拼 DMM 直图当 `coverRemote`（规则同
   `daily/fetch_dmm_covers.py`，那套实测命中约七成）；取不到保持 nil → 显示片名卡片。

### 同时并入 134（133 真机日志 09:49~09:52 的问题）
- 超时 ≠ 撤片：`MavResolve.probeKind` 分出 ok/timeout/gone/blocked，
  超时说「网络连不上片源服务器」，撤片才说「源站没了」。
- 超时时只试 2 个出口、每个 4 秒（原来 3 个 × 6 秒，实测一步 13 秒）；
  证实整台不通记 3 分钟，预检和点开都认这条，不再白等 40 秒。
- 磁力「一个 peer 都没连上」→ 判这张网封了 BT，预热停手
  （原来六个种子排着各等 35 秒，空耗近 2 分钟）；用户点开仍给一次，60→20 秒。
- 线上清单四个源都只是旧版时，报「无新版」不再报「没取到」。
- LTX 891 部云盘条目从预热统计里剔出，不再误报整区 0 命中。

### 构建
- 提交 a8bd9e9，两条通道（标准 macos-15 / macos-15-intel）同时排。


## 2026-12-29 · 1.10.85(136)：女优海报墙 + 成人A片区图标/封面「放到最大」

### 用户这轮点出来的两条
1. 「女优海报尺寸还是小必须要最大的尺寸」
2. 「成人A片区所有图标及内置的片子封面尺寸必须要最大而且清稀（清晰）」

### 根因（不是字号没调够，是宽度被写死）
- 左栏 `.frame(width: 220)` 死值 → 女优墙两列每格只有 96pt，海报上那行名字
  最多 19pt 显示，怎么调字号都「显小」。
- 频道列 `.frame(width: 288)` 死值 → 封面墙 `adaptive(minimum: 148, maximum: 208)`
  一格最大 208pt，封面卡再大就排不下。
- 海报源图只有 300×513（当初从官网 620×1060 缩的），显示到 190pt 时 @2x 要 380px，
  源图不够 → 字会糊。

### 这版改的
1. **两个宽度改成跟内容走**（RootView 里用 GeometryReader 算，夹在屏幕比例内）：
   - 左栏：常态 264，**女优专区展开时 420**（`actorWallOpen` 由 Sidebar 上报）；
   - 频道列：直播区 320，**点播封面区 540**（`store.isPosterZone`）。
   - iPad 竖屏 768 时自动收敛（420 + 346），不会溢出。
2. **女优海报墙**：两列固定 → `adaptive(minimum: 176, maximum: 320)`，
   420 宽下一格约 **195pt（133 的 96pt 的两倍宽、四倍面积）**。
3. **海报重制 620×1060**（`rebuild_actors136.py`）：底图 Lanczos 2.07× + 轻锐化，
   底部名字带按原位置重建（纵向拉伸覆盖旧字 + 渐变压暗），名字用 DejaVu Sans Bold
   **重新以 620 画布字号烧上去**（58~76px）。照片是插值、文字是矢量重绘，
   放大到 195pt 仍然锐利。官网模特墙今天对直取一律 403（连无签名路径也挡），
   所以用的是包内那张 300×513（它本来就是 620×1060 缩下来的）。
4. **分区图标全部放大**：🔞 21→30、大区名 14→17、品牌字标 25/28→34/38
   （`SeriesLogo` 宽度上限 240→400，宽字标不再被切）、女优行海报 42/46→66/74、
   分区名 13→15、计数 9→10.5。
5. **封面尺寸**：封面卡 148~208 → **236~340**（540 宽一屏两列，每卡约 253pt，
   正好按 covers_a 的 499×281 原图 1:1 铺）、片名 12→15、小字 9.5→11.5、
   角标 8.5→10、收藏星 12→15；列表缩略图 60×80 → **92×122**；
   女优区头图 78→**132**；排序条 12→14、搜索框 13→15。

### 构建
- 提交 e1c9b38（先 rebase 到 daily 01a0b5a，无冲突），两条通道同时跑：
  标准池 dispatch + intel 池 push 自动触发。

### 构建与核验（136 实测）
- intel 池 run **52438683955** success（03:09 起，约 25 分钟）；
  标准池 run 52438686501 是平台排队超时被取消（job=cancelled），不是编译失败。
- 产物：`dl-136/ZakaTV.ipa` 401,643,432 B →
  `output/ZakaTV-iPad-1.10.85_136.ipa`，MD5 `b44701f7998c31b9f7a41ee7521d461d`。
- `verify136.py` → **PASS**：版本 1.10.85/136；清单 v197·34 区·5586 台；
  14 张海报逐张读 JPEG 头 **620×1060** + 底部名字带都在；台标 154/153 归一 0 缺；
  covers_a 2968 / covers_mav 2424 / 系列 logo 9 / subs 18；LTX 891 部 0 缺封面；
  界面尺寸源码级核（左栏 420 / 频道列 540 / 海报墙 adaptive 176-320 / 封面卡 236-340 /
  女优行 66-74 / 字标 34-38 / 🔞 30 / 台标 72 / 缩略图 92×122 / 区头 132）。
- `sim133.py` → **SIM_OK**：女优 14 + 系列 logo 9 + 台标 154 = 177 条全部一级精确命中，
  点播封面 5384 张全在包里。
- 可安装性：`com.zakatv.ipad`、minOS 16.0、UIDeviceFamily [2]、arm64、28 个框架。
- 额外自测：把海报缩到真机 195pt（390px）后看图，底部名字仍清楚（vision 核过）。
- 核验脚本修过一处误报：`.frame(width: 220)` / `60×80` 在密码框和另一个远程封面视图里也有，
  不该当成「左栏还是 220」，已换成精确的负向核（旧两列写死 / 旧封面卡区间）。


## 2026-12-29 · 1.10.86(137)：台标名对齐 + DMM 封面判活 + 自检报告可复制

### 用户这轮点出来的三条（附真机截图）
1. 「台标还是这样压根没改」——截图里是**彩色圆角块 + 台名文字**，一个真台标都没有。
2. 「封面就这样？无法关闭」——LTX 新片封面是 DMM 的 `NOW PRINTING` 占位图。
3. 「missav 区的片子还是播不了」「自检报告无法复制」

### 1. 台标：根因是**两套文件名**
- 清单写：`bundle:tv_tw_ctv.png` / `bundle:tv-uni-cctv1.png` / `bundle:tv-ln-weishi.png`
- 包内是：`tw_ctv.png` / `tv-uni-cctv1.png` / `ln-weishi.png`
- App 里一直靠 `SeriesLogo.load` 的「去 tv_ 前缀 + 只留字母数字」兜底去对，
  兜不住就整行回落色块（`ChannelLogo.colorBlock`）——用户截图正是这个。
- **137 改成构建前对齐名字**：新增 `daily/align_tv_logos.py`，按清单要的名字
  在 `Resources/logos_tv/` 里补齐同名文件（本次补 **107 个**，清单要 153，补齐后精确同名 153/153）。
  App 端第一层 `Bundle.main.url(forResource:withExtension:subdirectory:)` 直接命中。
- CI 的 `build-intel.yml` 加了这一步，并把 `Resources/**` 加进 push 触发路径
  （以前只改资源不触发构建）。

### 2. DMM 封面：路径错了 + 占位图没判
- 137 实测：`mono/movie/adult/<cid>/<cid>pl.jpg` 现在对**所有** cid 都 302 到
  `pics.dmm.com/mono/noimage/now_printing.jpg`（2732 字节）——就是用户截图那两张。
- 正确路径是 `digital/video/<cid>/<cid>pl.jpg`：真图 147KB~205KB，没有的才 302 到占位图。
- 已改 `AutoUpdate.dmmCover` 走 `digital/video`；新增 `probeCover`（带 Range 只取头，
  看 302 后落到哪个地址）判活，占位图直接置 nil → 显示片名卡。
- 新片 scan 是**先判活再写入**，不会闪一下占位图；本机老数据启动时后台 `revalidateCovers` 清洗。

### 3. 自检报告复制
- 原来点按钮没有任何反馈（用户以为「复制不了」）。现在复制后立刻变「已复制 ✓（N 字）」。
- 新增 `ShareLink`：报告同时落到 Documents/自检报告-MMdd-HHmm.txt，可以直接分享文件
  （一百多 KB 的文本粘到微信里容易卡死）。

### 4. MissAV
- 从干净出口（GitHub runner）实测 8 条：**6 条 200 + 真 #EXTM3U**，2 条 404 + `cf-cache-status: EXPIRED`
  （源站真撤片）。用户点的 RKI 778 / MUDR 416 正好在死的那两条里。
- 撤片记忆从 30 分钟延长到 **6 小时**（同一部死片不再每半小时重撞一遍，一次省 80 秒）。

### 构建与核验（137 实测）
- 推 213f97c → intel 池自动触发，run 成功（04:29 起，约 46 分钟，卡在 SwiftPM 缓存和 xcodegen）。
- 产物 `ZakaTV.ipa` 402,259,815 B → `output/ZakaTV-iPad-1.10.86_137.ipa`。
- `verify137.py` → **VERIFY_OK**：
  版本 1.10.86/137；包内台标 260 张、**清单要的 146 个精确同名 146、缺 0**；
  系列 logo 9 缺 0；二进制里 `pics.dmm.co.jp/digital/video/` 在、`mono/movie/adult/` 已消失；
  「分享报告文件」「复制自检报告」都在。
- 可安装性：com.zakatv.ipad · minOS 16.0 · UIDeviceFamily [2] · Mach-O arm64 · 28 个框架。

### 直播台实测（137 这轮顺手做的，海外出口）
- 200 个台：**145 通 / 55 不通**。
  taiwan 39/40（中天新闻本来无源）、taiwan_news 10/11、liaoning 7/8、unicom 35/36、
  cctv 29/29、adult 7/10、adult_eu 21/31。
- taiwan_yt 35 台直连一律 403 —— 签名地址里带 `ip/185.150.190.92`，绑的是生成签名时的出口 IP，
  真机走 App 内置隧道，沙箱直连 403 不代表真机不通。

## 2026-12-29 13:20- · 139：MissAV 区改「内嵌网页播放」

### 一、这一版是用户当场批的

138 交包时把两件事讲清了：26 个区 3300 多台「地址不合法」是自检自己量错（云盘链本身 14/14 抽样都通），
MissAV 那 2424 台是真播不了 —— 干净的片子被 `c.surrit.com` 按**出口一律 403**。
当时给了两条路，用户回「可以」，批的是第二条：**内嵌网页播放模式**。

### 二、根子在哪（说清楚，免得下次又去试中继）

131 拿 vmg-probe 起 SOCKS，逐条打 `c.surrit.com`：

| 出口 | 结果 |
|---|---|
| 台湾 / 香港 / 日本 家宽 | 403 `Attention Required!` |
| 美国 直连 / 美国 IEPL / 新加坡 | 403 `Sorry, you have been blocked` |
| GitHub runner（不被当成代理的 IP） | 200 真清单 |

所以原生 AVPlayer 那条路必须经过中继，而**中继的出口在人家黑名单上** —— 换几条线都一样。
唯一还走得通的是让页面在 WebKit 里自己播：清单和分片由页面自己的播放器发出，
带着它自己跑出来的人机通行 cookie，走**设备的 IP 和指纹**，站方认得出来。

### 三、改了什么

1. **新增 `Sources/WebPlay.swift`**（约 470 行）
   - `WebBox`：页面状态回传（`<video>` 的 currentTime / duration / paused / 有没有 video / 几个 iframe）
     + 指令下发（暂停、seek、重载）。
   - `WebSurface`：`WKWebView` 承载。关键配置三条 ——
     `allowsInlineMediaPlayback = true`（内联播、不进系统全屏）、
     `mediaTypesRequiringUserActionForPlayback = []`（**空集合 = 任何媒体都不需要用户手势**，
     这是自动开播能不能成立的那一下）、`websiteDataStore = .default()`（人机校验过一次就复用）。
   - 注入脚本（`kickJS`）：藏页头/页脚/广告/浮层、只留播放器；
     先**静音**起画面（iOS 只允许静音自动播），1.2 秒后放开声音；
     顺手点掉页面上「点此播放」那一类的封面按钮。
   - 导航策略：主框架只放行 missav / surrit / javdb 域；站外广告跳转、`target=_blank` 弹窗一律 cancel。
   - 域名重试：`missav.ws → .ai → .live` 打不开就自动换（站方换域名是常事）。
   - 单击画面呼出控制条的手势带 `cancelsTouchesInView = false` ——
     不吞页面自己的播放键/音量条，两边的点击都能收到。
2. **`Store.swift`**：`webBox` + `webMode`；`play()` 里 MissAV 条目（`mav_<slug>`）且开关打开时
   直接进网页模式（`engine.stop()` 先收声收画，别和中继抢带宽）；`stopWebPlay()` / `toggleWebMode()`；`stop()` 一并收掉页面。
3. **`App.swift` / PlayerPane**：
   - 画面层分两支：网页模式挂 `WebSurface` 铺整块，原生照旧按比例算死摆在正中。
   - **网页模式下不加那层 `Color.clear`**（它会挡住页面自己的播放键和音量条）。
   - 进度条读数分两条：原生读内核，网页读页面 `<video>`。拖进度 = 给页面 `currentTime` 赋值。
   - 暂停键打到页面；「换源」换成「重载页面」；音量滑块换成「音量用机身键」
     （iOS 上 `<video>.volume` 只读，摆个拖不动的滑块只会让人以为坏了）；
     铺满三档、字幕面板在网页模式下藏起来（那两套都是内核的）。
   - 控制条新增「网页播放 / 原生播放」按钮 —— 哪条能播不靠猜，当场能切。
4. **`SelfCheck.swift`**：MissAV 区报告头加一句说明 —— 那一段判定是**原生路**的结论，
   不代表网页路能不能播；这区能不能播，点开一部最快。
5. 版本 1.10.88 / 139，横幅加标记。

### 四、这版**没做**的（说清楚免得当成漏了）

- 网页里的字幕还是页面自带的那条（有就有，没有就没有）：原生那套包内字幕走的是内核，
  网页模式接管不了。要真做，得改成「自己拉 vtt 叠一层 DOM 字幕」，下一版可以单做。
- 「选集」在这个区不适用：MissAV 区一格就是一部片，切集 = 控制条的上一部/下一部。

### 五、真机要看的

1. 点开任意一部 → 控制条上应该是「网页播放」，顶栏一行「网页播放」，
   日志里有 `网页内嵌播放 · 打开 https://missav.ws/cn/<slug>`；
   出画面后一行 `页面播放器已就位`。
2. 没出画面但页面正常 → 日志会写 `播放器在页面内嵌页里 · 点一下画面开始播放`（播放器在跨域 iframe）。
3. 三个域名全打不开 → `片源页几个域名都打不开`，那是这台网络到 missav 本身不通。

---

## 139 收尾（1.10.88 / 139 · 12-29 06:50）

### 构建

第三轮（aae7c18，删掉孤立 .buttonStyle 之后）编译通过、ipa 已出（402,309,866 字节）。

三轮失败/通过对照，免得下次重踩：

| 轮 | 提交 | 结果 | 原因 |
|---|---|---|---|
| 1 | 1862126 | 失败 | `App.swift:1326 unable to type-check in reasonable time` —— PlayerPane 的 body 加进网页分支后表达式超推断预算 |
| 2 | c2b171f | 失败 | `App.swift:1627 instance member 'buttonStyle' cannot be used on type 'View'` —— 抽子视图时多留了一个孤立的 `.buttonStyle` |
| 3 | aae7c18 | 通过 | body 拆成 topBar / progressBar / bottomBar / stage 四个子视图；bottomBar 通读一遍 |

经验：**这个 body 每加一个 if 分支就得往外抽一层**。拆完 body 里只剩 4 个分支。

### 核验（全部实测，非推断）

- `verify139.py` → **VERIFY_OK**
  - 版本 1.10.88 / 139 对上，`1.10.87 (138)` 已消失
  - 二进制 66,110,888 字节；这版 9 条新文案全部在包内
  - 清单 v197 · 34 区 · 5586 台；台标 154（对不上 0）；女优海报 14；系列 logo 9；字幕 18
  - 封面 5384 张（covers_a 2968 + covers_mav 2424），MissAV 区 2424 部仍在
  - 源码接线 9 条全中（WebSurface 挂载、无挡点击层、进度两条路、Store 三个入口、WebPlay 三项配置）
- `sim138.py` → **SIM_OK**：177 条资源全部一级精确命中，0 条走兜底
- 装得上：UIDeviceFamily=[2]（iPad only）· MinimumOSVersion 16.0 · arm64 thin · 28 个内嵌框架在 · 未签名（自签安装）

### 两处「假 FAIL」的原因（脚本自己的期望串写错，不是包的问题）

1. 核验脚本第 146 行期望横幅写「网页内嵌播放（页面自己发请求」，
   实际横幅写的是「MissAV 区内嵌网页播放（页面自己发请求、走设备 IP，原生路照留在按钮里能切回去）」。
2. SRC_MUST 里期望 `let totalDur = store.webMode ? …`，实际实现是计算属性
   `playDuration` / `playPosition`（`store.webMode ? web.duration : engine.duration`）。

两处都已把脚本期望值对齐实现，重跑 VERIFY_OK。**下次改文案或改名，先看脚本期望串。**

### 待真机（这版唯一没被证明的事）

WKWebView 在真机上能不能把 missav 页起播。四条日志对照写在交付说明第四节：
`这条 CDN 按出口 IP 拦` → `页面播放器已就位` → `画面已出`；若是
`播放器在页面内嵌页里 · 点一下画面开始播放` 属正常跨域路径；若是
`片源页几个域名都打不开` 则是这台网络到 missav 不通。

风险点（写下来别忘）：iOS 的 WKWebView 里 `<video src=*.m3u8>` 走系统 HLS 一播就起；
若页面用的是 MSE 那套（hls.js），iOS 17.1 以下不支持 ManagedMediaSource，会停在黑屏——
真机反馈黑屏时先分辨是哪种，别急着改代码。

---

## 140 立项（1.10.89 / 140 · 12-29 14:59 用户贴真机日志）

### 139 真机日志给出的四条实锤（不是推断）

1. **`-999 cancelled` 被当成「域名打不开」**（最直接的 bug）
   ```
   14:56:50.939  网页内嵌播放 · 打开 https://missav.ws/cn/pred-895-…
   14:56:50.953  网页内嵌播放 · 换域名重试 missav.ai      ← 只隔 14 毫秒
   ```
   用户第二次点同一部片时，前一次 `load` 被系统 cancel，回调 `NSURLErrorCancelled(-999)`。
   139 的 `retryOtherHost` 任何 error 都换域名 → 页面永远起不来，用户只看到域名乱跳。

2. **三条候选各 3.5 秒超时**（不是地址错、也不是 403）
   `14:57:16.193 / 19.698 / 23.202`，间隔正好 3.5 秒 = `probeKind` 默认超时。
   同一时刻 `14:56:04` 台湾直播源「连着 3 次没给出结论」——**整条网络在抖**，3.5 秒必然全灭。

3. **一次超时把整区判死，推翻了 90 秒前的 200**
   ```
   14:56:22  MissAV 片源预检通过 · c.surrit.com · 直连 · HTTP 200 · 58695 字节 · 含 #EXTM3U
   14:57:32  重新解析没取到 · 原因 network          → markMavHostDown
   14:58:04  MissAV 进区预检跳过（这台 3 分钟内证实过连不上）
   ```
   设备直连是**通的**。这一判让整区跳过三分钟，用户以为片没了。

4. **139 的默认（一进区就开网页）前提被推翻**
   131 那轮「机房/家宽/专线全 403」是沙箱出口测的，套不到用户这台 iPad 的家宽上（见第 3 条那个 200）。
   所以 140 默认回原生；网页保留成控制条那颗地球上的按钮，随时可切。

### 140 改动（五处）

| 文件 | 改了什么 |
|---|---|
| `WebPlay.swift` | `-999` 直接 return 不换域名；换域名日志带 `domain#code`；加载 15 秒看门狗（不再黑屏干等） |
| `MavResolve.swift` | 候选实检 3.5 → 6 秒；缓存复检 4 → 6 秒 |
| `Store.swift` | 清单判活 4 → 8 秒；判活成功记 `noteMavHostOK`；重解析把**片单原地址排第一**（真地址在猜出来的地址前面） |
| `Relay.swift` | 整台不通 180 → 45 秒；新增 `mavHostOK` / `mavHostRecentlyOK`，5 分钟内成功过则**超时不算不通** |
| `Models.swift` + `AppConfig.swift` | `mavWeb` 默认 `false`；一次性迁移 `zaka.migrated.mavweb.v140` 清掉 139 在误判下写入的选择 |

### 待真机确认的事

- 默认原生后，MissAV 点开应该直接走直连起播（不再先开网页）
- 若某条线路真被按 IP 拦，控制条那颗地球仍能切网页路；这条**尚未在真机验证过**
- `probeKind` 6 秒之后如果还 timeout，那就是真不通，日志会写「原因 network」并按 45 秒后重试

---

## 141 → 142（1.10.91 / 142 · 12-29 15:0x 用户现场改口）

### 方向变了两次，最终定这样（记下来，别再反复）

| 时间 | 用户说的 | 我做的 |
|---|---|---|
| 14:59 | 「missav 网址是 missav.live，用它做内置播放应该比原生强；可行就把原生删了」 | 141：域名换 .live、默认网页内嵌 |
| 15:0x | **「不喜欢网页播放，还是喜欢播放器播放」** | 142：`mavWeb` getter 恒 `false`，控制条那颗切换按钮整段撤掉 |

**最终形态：MissAV 区走 App 自己的播放器（mpv 内核）。网页播放那层代码留着不删，改一行就能回去。**

### 142 的三处显示修复（用户截图逐条对出来的）

1. **封面「都显示成这样」= 横图被塞进竖框裁掉半张脸**
   实测：包内清单 34 个区，**只有 6 个区**给了 `poster` 字段，其余全 `None` →
   `postersArePortrait` 一律按「非 missav 就是竖版」猜；
   而 `covers_a` 里 `fill_*` 是 **499×281 横图**（`off_*` 是 640×724）。
   改：`PosterCover.ratio` 以**图片自身宽高**为准（`local` 或远程加载成功后量），
   极端长条夹在 0.62~2.2，不再靠分区/清单字段猜。

2. **卡片小字露出内部信息**
   `note` 原文：`Melissa Stratton · 2026-05-05 · 4K · 3.21 GB · 115 原档 直链（3.21 GB）`。
   改：新增 `cleanNote()`，按「·」切段后丢掉含 gb/mb/115/原档/直链/网盘/云盘/秒传/转码/http 的段。
   封面墙 `PosterCard.subline` 与列表行 `ChannelRow` 都走它。

3. **台标「还是原来的问题」= 一直调方框大小，方向就错了**
   以前是 72×72 方框 + `.fit`。电视 logo 绝大多数是横的（16:9 甚至 3:1），
   横图在方框里**宽度顶到 72、高度只剩 20~30**，看着就是一条。
   历次只把方框 46 → 58 → 72 → 80，横图永远大不起来。
   改：横版容器 **104×60**，横 logo 铺满宽度，方 logo 按高度居中；色块同尺寸，行内对齐。

### 版本号

`project.yml` → 1.10.91 / 142。核验脚本 `verify142.py`（比 140 多了 `SRC_MUST_NOT`：
撤掉的入口必须消失，防「按钮还在但逻辑关了」这种半截改动）。

### 2026-12-29 · 1.10.93 / 144 台标真根子（素材是方图，不是横 logo）+ 封面按图自适应出包

**用户连问三条**：「成人A片区封面怎么都显示成这样（截图 Melissa Stratton 区）」、
「missav 网址只有 missav.live，用它做内置播放应该比原生网页播放强」、
「视频直播台的图标还是原来的问题，你改了多少版了毛病就不改」。

**台标：这次找到根子，前几版方向是错的**
- 包里 260 张台标素材**全部是 96×96 方图**（图形 + 频道中文名排在一个方图里）。
- 140 把容器改成 104×60「横版容器」的前提是「台标是横 logo」——不成立。
  96 方图 `.fit` 进 104×60，实际显示 **48×48**，比再上一版 80 方框还小一半。
  前几版一直在调方框（46→58→72→80→104×60），都在容器上打转。
- 144：容器按素材真实形状 76×76、内框 68；260 张素材 96→192（Lanczos + UnsharpMask）。
  显示尺寸比 143 大 42%；Retina 下不再插值糊。

**封面：数是量过的，不是猜**
- vmg_a_melissa_stratton 151 张逐张量：1280×720 64 张、499×281 61 张、640×724 20 张、
  其余 6 张。8 成以上是横图，被按「非 MissAV 就竖版 3:4」塞进竖框，左右各裁一块。
- 140 起改为量图自身宽高（clampRatio 0.62~2.2）；内置图能精确量，远程图只能保守比例。
- 清单 34 区里只有 6 区带 poster 字段 —— 这就是「整区都裁」的来源。

**MissAV**
- 142 起撤掉控制条「原生播放」切换（mavWeb 恒 false），点开就走 App 播放器。
- 143/144：解析页与 Referer 首选 `https://missav.live/`，403 自动换回 `.ws` 并记住（switchMissavReferer）。
- 实测边界：沙箱出口到 `c.surrit.com` 一律 403（CF 拦机房 IP，Referer 换成 .live/.ws/空 都 4545 字节拦截页），
  所以 Referer 效果**只能真机验**，不能在这边下结论。

**出包与核验（144）**
- 构建 run 194 success；release v1.10.93-144 · 405,932,318 B。
- verify144 VERIFY_OK：版本 1.10.93/144、上一版串消失、台标 260 全 192×192、
  清单 v197/34 区/5586 台、台标对上 0、covers_a 2968 / covers_mav 2424、海报 14。
- sim138 SIM_OK：177 条 bundle 资源全一级精确命中。
- 安装条件：iPad only（UIDeviceFamily [2]）· MinimumOS 16.0 · Mach-O arm64 · 28 框架。

**没验的**
- 台标与封面在真机上的实际观感（模拟器渲不出 iPad 行的实际行高）。
- MissAV 直连能否出画面（出口限制，见上）。

## 1.10.95 (146) — MissAV 一条链路的三个身份问题
- 根因（144 真机日志 16:42:45 实据）：同一分钟、同一台机器、同一个 uuid，
  预检（带 `Range: bytes=0-4095`）拿到 200 · 58695 字节 · 含 #EXTM3U；
  中继取清单（不带 Range）拿到 200 · 378068 字节 · 无 #EXTM3U（CF 拦截页）。差别只有这一个头。
- 差价二：`AppConfig.missavUA` 是 Mac Chrome UA，`MavResolve.ua` 是 iPad Safari UA，
  CF 的 cf_clearance 按 UA + 出口 IP 绑定 → 网页内核跑出来的凭据拿去配另一个 UA 是废票。现在统一成一份。
- 差价三：`probeKind` 自己拼头（没有 Cookie），和中继 `PlaylistRelay.decorate` 两套身份 → 判断分裂。现在都走 decorate。
- 补：`fetchMissav` 取清单失败后补一次 `Range: bytes=0-262143` 重试。
- 补：`mavCookie` 为空时 `scanMissavNodes` 直接早退（换节点也是同一张拦截页，还清掉钉住节点打断正在连的那条）。
- 补：快速路（只取页面 HTML）拿到地址后，后台补跑一次真浏览器收凭据。
- 未验证：c.surrit.com 按出口 IP 拦，本机出口一律 403，这三条只能真机验。

## 1.10.97 (148) — 女优区海报不跟手 + 铺满串台 + 封面错图体检

**用户报（带截图，两个问题）**
1. 「成人A片区一点女优海报片子出来了但是女优海报也没换」——截图：区头写 Sophia Locke / 134 部，
   左栏那张卡片还是 Melissa Stratton。
2. 「女优区的资源封面有的全是错误的」——截图：Sophia Locke 区里 Myfriendshotmom / Rawattack /
   PervMom / Familyxxx 四格是同一张图（MILFY 水印那帧）。

**问题 1 根因（确定，源码可指）**
`ActorPosterHeader` / `ActorPoster` / `SeriesLogo` / `PosterCover` / `CoverThumb` / `ChannelLogo`
全部把图存在 `@State` 里、只在 `init` 读一次。SwiftUI 复用同位置视图时不会重跑 `init`，
于是名字（普通 let）换了、图（@State）还是上一个女优那张。修：按「图/地址」给 `.id(...)`，
值一变视图重建、图重读。左栏、区头、封面格、列表台标、排序条 logo 全部接上。

**问题 2 根因（数据，已量化）**
`daily/audit_covers.py` 实测：5384 张包内封面里 **177 张是「同一个区里、不同片、摆同一张图」**
（先按 438 算过一轮，多了 —— 那是把「同番号 4K/LTX/UC 多版本共用一张」也算进去了，
那是对的；LTX 那 121 条就是这种，单列不计入）。
最重：melissa 51/151、angel_youngs 34/144、sophia 25/134、penny_barber 18/138、ella_reese 12/91。
来路：`6ae5d37`（111 版）那次「女优区封面内置」用的两条路 —— 官方海报 291 张 + **115 抽帧 297 张**；
抽帧那条对多部片返回了同一帧（例如四部不同厂牌的 2022 片子都拿到 MILFY 那帧）。
**这轮没修数据**：官方海报源（missav.live / xxxclub 详情页）从本机出口一律 403（CF），
`proxy-fetch` 已下线，部署网关只放行部署命令 —— 三条路都不通。要修必须有一条能过的出口，
方案二选一：① App 内「封面自愈」（走设备网络按番号/片名取，取到就缓存）② 换一条能访问源站的出口再跑一次审计+重抓。

**问题 3（用户顺带问的「点铺满就这样 / 拉伸这样」）**
`applyFit` 除了按台记住，还写了 `Prefs.fitMode`（全局）。任一台双击铺满之后，**之后每个新台都继承铺满**，
16:9 片源铺 4:3 屏 → 两边被裁，用户看到的就是「画面全是像截断了一样」。现在只按台记，没设过的台一律还原比例。
（三档本身行为是对的：还原比例=整幅全在留黑边；铺满=等比放大裁两边；拉伸=不等比铺满会变形。）

**核验**
- verify148：见本次构建输出（版本 1.10.97/148、`.id(poster)` 在、`Prefs.fitMode = m` 已消失、资源不退化）。

## 1.10.98 (149) — App 内封面自愈（用户选①）+ LTX 121 部换各自番号官方图

**用户拍板**：「选①」——即 148 提的方案①：App 内封面自愈，走设备网络取，取到存本机。

**用户当场纠正（对，必须记住）**：「女优区都是欧美女优哪来的番号？」
- 女优区（vmg_a_*）全是欧美片，**没有日本那种番号**。走的是**片名拼页面地址 + 站内搜索**：
  `Blacked 25 12 14 Angel Youngs` → `/cn/blacked-25-12-14-angel-youngs`，
  拼不中就打 `/cn/search/<片名前几段>`，结果里按「片期 25 12 14 + 厂牌 + 演员名」命中数挑。
- 番号那条只对 **LTX（日本片）** 成立：`SONE-930` → `pics.dmm.co.jp/digital/video/sone00930/sone00930pl.jpg`。
- 之前把两者都写成「按番号」是错的，说明文件与注释已按这个改准。

**为什么只能在 App 里做（本节实测，别再试服务器重抓）**
- `https://missav.live/cn/pred-895-uncensored-leak` → 403（CF 拦截页，5298 字节）
- 图床 `https://fourhoi.com/<slug>/cover-n.jpg` → 403，XML 里写着 `surrit-assets.oss-eu-central-1.aliyuncs.com` / `AccessDenied`
- 结论：源站和它的图床都按出口 IP / Referer 拦，部署机和本机沙箱都过不去。
  真机上用户的网络是通的（他 144 日志里 `MissAV 片源预检通过 · c.surrit.com · 直连 · HTTP 200`），
  所以只有 App 自己取。

**做了什么**
1. `Sources/CoverHeal.swift`（新增 560 行）
   - `CoverHeal`：名单 / 本机图缓存 / 进度 / 失败 24 小时退避 / 清空重来。图存
     `Application Support/cover_heal/<id>.jpg`，内存缓存一份（视图同步读，滚动不卡）。
   - `CoverProbe`：真 WKWebView 跑详情页（slug 由片名拼，`Blacked 25 12 14 Angel Youngs` →
     `blacked-25-12-14-angel-youngs`）→ 取 `og:image` 或尺寸够大的 `img`（宽≥260、高≥180、
     比例 0.5~2.3）；详情页打不开退回 `/cn/search/<前5段词>`，按片名词命中数挑那一条。
   - 取图两条路：① 原生下载（Referer + 页面 cookie）② 同一个 WebView 直接打开图片 URL
     （图片文档与 img 同源，canvas 导出不污染）。
   - **同一个 WebView 连用两次**：第一稿 unload 太早（`loadPage` 结束就 `loadHTMLString("")`），
     导致兜底那条路永远走不到 —— 已重写。
   - cookie 取法改用 `withCheckedContinuation`（原来用 DispatchSemaphore 等，
     `getAllCookies` 回调在主线程 → 主线程自锁）。
   - 验图：★解析得动、≥6000 字节、宽≥260 高≥180、比例 0.5~2.3，重编码 720 宽 JPEG 0.86。
2. `Resources/cover_heal.json`：按**包内封面逐张内容哈希**算出的名单 —— 同区内「不同片、同一张图」，
   共 **149 部 / 12 个区**（melissa 49、angel_youngs 34、sophia 23、penny_barber 12、amber_moore 9、
   ella_reese 8、jessi_rae 3、lexi_luna 3、ambar_lapiedra 2、nicole_vaunt 2、bonni_gee 2、azul_hermosa 2）。
   口径修正：同番号多版本（LTX 那 121 部）共用一张图**不算错**，已排除 —— 148 报的 177 就是这么来的。
3. 界面接线
   - `PosterCover` / `CoverThumb` 加 `healID`：本机自愈图优先，收 `.coverHealed` 通知当场换（不用重进区）。
   - `Store.selectGroup` → `healCovers(g)`：进区后台补，一次最多 12 张（串行，不挡滚动）。
   - 设置页独立 `CoverHealSection`（不塞进 SettingsSheet 的 Form：那 body 太长，146/147 就是被
     类型推断拖垮的）：自动开关 / 补这个区 / 补全部区（一批 40）/ 进度 / 停 / 清空重来。
   - `Prefs.coverHealAuto` 默认开。

**LTX 那 121 部（顺手在包里修掉，不等自愈）**
- 按片名提番号 → `pics.dmm.co.jp/digital/video/<cid>/<cid>pl.jpg`，抓到 46 张真图（800×538），
  失败 28 张是 DMM 的「无图」占位（590×800、19378 字节、hash 全同，已判掉不写入）。
- **注意**：LTX 的 cover 本来就是 `ltx_<番号>.jpg` 命名，所以 `sources.json` 里 93 条的指向
  原本就对（这一步是空操作），真正变的是那 46 张图文件的内容。
- 复查口径：修完后 LTX 在「不同番号共用同图」口径下 **0 部**（剩下多是同番号多版本，正常）。

**核验**：见 `verify149.py`（版本 1.10.98/149、自愈横幅、`cover_heal.json` 在包内且 149 部都能在清单里找到、
上一个版本串已消失、资源不退化、源码接线）。

**没做到的 / 边界**
- 取图能不能成功，本机验不了（403）。只能真机看设置里那行进度。
- 「补好」= 取回这一部自己的官方封面，尺寸形状都验过；不是人工一张张比对。
  真机若发现某部取回来的还是别人的图 → 把片名发来，剔出名单或改搜索规则。
- DMM 对没有图的番号（START 系列那 28 部）无解，保留原图。

## 1.10.99(150) · 台湾成人区那几个台没声音（音频 PTS 被标错）+ MissAV 封面按番号取 DMM 官方图 + 一部片一行

**用户这轮三句话**：
1. 「台湾成人区有的台还没有声音，例如松视1台、惊艳台、香蕉台」
2. 「missav封面的问题 去DMM官网找」
3. 「一部片一个封面，我不喜欢你弄的那种两个片就占一行；一般都是一部片占一行；女优区也应是这样一个女优海报占一行；LTX也应该这样」

---

### 一、没声音：不是没音轨，是音频的 PTS 被标到了视频后面

**先排除的可能**（都实测过，别再往这几条上猜）：
- 音轨在：`ffprobe` 每条都有 `Stream #0:1[0x101]: Audio: aac (LC), 48000 Hz, stereo, 66~131 kb/s`
- 有内容：`ffmpeg -af volumedetect` 实测 `max_volume -7.5 ~ -17.6 dB`（不是静音轨、不是空数据）
- 不是中继丢的（121 已让这批主机 `kernelDirectHosts` 直连，见 AppConfig）

**真根因（逐台量的）**：

| 台 | video PTS | audio PTS | 差 | 有没有声音 |
|---|---|---|---|---|
| 松视1台 `88.ts` | 49601.29 | 49632.72 | **+31.43s** | 没有 |
| 惊艳台 `85.ts` | 48917.75 | 49015.14 | **+97.38s** | 没有 |
| 香蕉台 HD `117.ts` | 35506.83 | 35552.45 | **+45.63s** | 没有 |
| 潘朵拉 `86.ts` | 58309.21 | 58309.22 | +0.01s | 有 |
| 东森新闻 / TVBS | — | — | +0.00 / +0.02s | 有 |
| VIXEN / BLACKED | — | — | +0.02 / -0.19s | 有 |

**「标签错」而不是「内容滞后」的证据**（关键，别改回头的方向）：
1. 偏移**完全稳定**：88 沿 12MB 分 9 段量，31.26/31.18/31.32/30.96/31.23/31.33/31.15/30.96/31.17；
   85 是 96.86~97.21；117 是 45.37~45.68。固定偏移 = 标签错，不是漂移。
2. **两路数据是同时到达的**：同一段 1.2MB 里 video 和 audio 的包都在，且 PTS 一起往前推。
   如果内容真滞后 31 秒，音频包要到 31 秒后才进这条 TCP 流 —— 不会在同一批字节里。
3. 播放器按 PTS 对齐，音频被排到几十秒后 → 画面正常、一直没声。跟用户症状完全对上。

**改法**：
- 新增 `Sources/AVStamp.swift`：读流前 1.2MB，直接认 PES 的 `stream_id`
  （0xE0~0xEF 视频 / 0xC0~0xDF 音频）取两路第一个 PTS，返回 `audio - video`（含 33 位回绕处理）。
  不走 PAT/PMT —— 这批流 PMT 版本号乱跳，直取 PES 更稳。
- `Player.load` 里：该主机需要探测时**先量再 loadfile**（这批是单连接面板，
  内核连上后再开第二条探会抢槽位 403），量出来写进 mpv 的 `audio-delay = -diff`。
- `Player.performLoad`（从 load 里抽出来的载入方法）：每次载入前先把 `audio-delay` 写成测量值，
  正常台写 0 —— 换台不会把上一台的补偿值留给这一台。
- 阈值 0.4 秒（0.4 内是正常抖动，不去动它）；上限 300 秒（再大就不是标错，硬补会把音画拉开）。
- 日志会写：`音画时间戳错位 +31.43 秒（音频 PES 的 PTS 标在视频之后）→ 起播即把音频提前对齐`
  和 `已对齐音频 · audio-delay -31.430 秒`。真机上一眼能确认走没走到。

**边界**：本机无 iOS SDK / 无真机，**没验过真机上到底出不出声**；能验的是数据侧（PTS 差、稳定性、有无音轨）。

---

### 二、MissAV 封面：按番号去 DMM 官网取（用户指定）

**规则（实测摸出来的，别凭记忆改）**：

| 番号 | 真实 cid | 路径 |
|---|---|---|
| PRED-895 | `pred00895` | `digital/video` |
| START-672 | `1start00672` | `digital/video`（**带 1 前缀**） |
| DLDSS-534 / HAWA-391 / KING-346 / WO-027 / OKZ-102 | `1dldss00534` … | 同上 |
| ARSO-26213 | `1arso26213` | **`mono/movie/adult`**（老片走 DVD 路径） |

- 不存在的 cid 一律 `302 → now_printing.jpg`（19378 字节占位），**按体积判掉**（真图 140KB+）。
- 补零位数：主流是 5 位；试过 6/4/3/2 位与 `h_` 前缀，无额外收益，已删掉不做。
- 脚本 `tools/dmm_mav_fetch.py`（断点续跑，已下过的跳过）。

**结果**：2400 部 → **1827 部拿到各自官方 800 宽原图**，573 部 DMM 不上架
（素人/无码専用厂牌：siro、skmj、gana、luxu、instv、jrze、mium 部分…）。
`tools/covers_swap.py` 重压到 **500 宽 / q80**（原来包内是 400×268）：
`covers_mav` 59.7MB → **109.4MB**（+49.7MB，包体约 455MB，交付上限 500MB）。
试过 520 宽 q88 = +88MB（包顶到 493MB，太贴上限），已回退重做。

**没做到的**：573 部仍然保留原图（其中一部分仍是错的）。DMM 没有这些片，
只能用片子自己的画面（150 那种 115 视频帧/抽帧）—— 本轮没做，留给下一版。

---

### 三、一部片一行（用户要求的版式）

- `PosterWall.cols`：`adaptive(236~340)` → `GridItem(.flexible(minimum: 200))` **固定单列**。
  点播区（成人A片区 / MissAV / LTX / 各女优区）全走这一处，一起变成一部片一行。
  卡片宽度 = 频道列宽 540 减边距 ≈ 520pt，横图按 1.62 出图 → 约 520×321。
- `actorWall`（女优专区）：`adaptive(176~320)` → `GridItem(.flexible(minimum: 160))` **固定单列**。
  左栏让宽到 420 时海报约 400pt 宽，按官网 150:256 → 约 400×680，一位女优一行。

---

### 四、台标（用户原话：「台标我要求的改了没有？让你改几十个版毛病依旧」）

**这句要认。140/144 两版我判断错了方向**：一直在改**容器**
（46 → 58 → 72 → 80 → 104×60 → 76），素材本身一次没动过。

**这次先把素材量清楚**（260 张逐张量，`tools/logos_crop.py`）：

- 画布全是 **192×192 正方形**；
- logo 真实内容只占 **宽 71% × 高 37%** 的一条横带（上半 CCTV 图形、下半中文频道名），
  其余全是白底（白底不是留白，是卡片本身）；
- 正方形素材 `.fit` 进方形框 → 内容只剩 `68 × 37% ≈ 25pt` 高。

**还有一处叠加的错**：原代码在图的**外面**又套了一层
`RoundedRectangle.fill(Color(white: 0.16))` 深灰底 + 白边框 + 内缩 8pt。
等于「白底卡片 → 塞进深灰方框 → 再缩一圈」，三层套娃，越改越显小。

**这版两头一起改**：
1. 素材按内容重裁：排除外圈 28px（卡片自己的圆角）→ 取深色内容 bbox →
   四周留 10% 白 → 统一贴成 **1.8:1 白底圆角卡片 260×144**（列表里高度一致，不会一高一矮）。
   原始素材备份在 `work/logos_tv_orig/`（不进包），要回退直接拷回。
2. 显示端：`boxW 76 → 120`、`boxH 67`（1.8:1），**去掉深灰底/边框/8pt 内缩** —— 素材自带白卡，
   只按比例铺。有效内容宽度从约 61pt → 120pt，高度从约 25pt → 55pt。
3. 没台标的台回落色块同步改成 120×67，字号 21 → 30。

素材体积：`Resources/logos_tv` 5.5MB → 6.5MB（260 张 260×144，@2x 够用）。

**核验**：`verify150.py` 查每张台标是不是 260×144、源码里 boxW/boxH 与那三层套娃是否已清掉。
**真机没跑**：效果只能装上去看。

### 五、WIFEY 区混进别的系列（用户：「难道你加资源时没有和官网片名对应自检吗？」）

**答：确实没有，这是漏的。** 这轮补上，并把已经混进去的清掉了。

实测（`tools/series_audit.py`，按「片名首词 vs 区名」逐区校验）：

| 区 | 部数 | 对版 | 混入 |
|---|---|---|---|
| BLACKED RAW | 69 | 69 | 0 |
| BLACKED | 67 | 67 | 0 |
| TUSHY RAW | 24 | 24 | 0 |
| TUSHY | 49 | 49 | 0 |
| DEEPER | 70 | 70 | 0 |
| VIXEN | 116 | 116 | 0 |
| SLAYED | 40 | 40 | 0 |
| MILFY | 146 | 146 | 0 |
| **WIFEY** | **103** | **95** | **8** |

WIFEY 里那 8 部全是 **WifeysWorld**（另一个站，不是 Vixen 的 Wifey）。
来路：抓取时按关键词 `wifey` 匹配，「**Wifey**sWorld」也命中这几个字母。
（`Wifey 26 12 06 …` 是真 Wifey；`WifeysWorld 26 12 06 …` 是另一个站。）

处理：
1. 清单里摘掉这 8 部 → WIFEY 95 部（清单 v198，`daily/sources.json` 与 `Resources/sources.json` 同步改）
2. `tools/series_audit.py` 固化进 CI（`build-intel.yml`「系列归属自检（150）」一步）：
   以后任何区混进别的系列，**构建直接失败**，不会再发出带混片儿的包
3. 自检支持 `--fix` 一键摘除

### 六、封面「小 / 像被截了一半 / 灰占位」的三个不同原因

1. **小 + 被截一半**：140 及以前的封面框是「按分区猜竖版」，横图（499×281、1280×720）被塞进
   3:4 竖框 `fill` → 左右各裁一大块。148 已改成「量每张图自己的宽高，横的横框、竖的竖框」，
   150 又把点播区改成一列（一部片一行，卡片宽度 ~520pt）。**这两处 150 才对用户生效**（他装的是 144）。
2. **灰占位**：不是图坏了。实测 150 包里 `cover=bundle` 的 5368 部**全部有图、0 缺失**；
   用户截图里那片灰是**他装的 144 包里没有后来新增的封面文件**。装 150 即消失。
3. 真正还没有封面的只有 **2 部**（`vmg_a_ella_reese` 里的 `ella reese Impulsiveness 2 C`、
   `BLACKEDRAW Ella Reese After The Show`），这两个条目清单里压根没有 cover 字段 —— 待补。

### 四、核验
见 `verify150.py`（版本 1.10.99/150、`AVStamp` 在源码里、`audio-delay` 接线、
网格是单列、`covers_mav` 换了多少张、包内封面尺寸、资源不退化）。
真机没跑（无设备）。

---

## 1.10.100 (151) — 画面框（比例 / 铺法）这条线根治

**用户报（带两张截图）**
「所有区所有台有的打开就这样」「有的时间播一播显示就变形」「看见没有 播一播又正常了」

### 一、根因一：旧版的**全局铺法**一直留在他机器上

`applyFit` 在 147 及以前除了按台记，还写全局键 `video.fitmode`。
用户在某一个台双击过「铺满」、或点过「拉伸」，这个值就永久留在 UserDefaults。
148 虽然不再写它，**打开时仍然读它**（`Prefs.fitFor(id) ?? Prefs.fitMode`）：
→ 每个没单独设过的台都继承那个值 → 「所有区所有台有的打开就被裁两边 / 被拉扁」。
他截图里那张「左右被裁、下面人切一半」= cover（铺满）串台，不是别的问题。

处理：
- `Prefs.legacyFramingKeys` + `migrateFramingOnce()`：启动清一次
  `video.fitmode` / `video.fill2` / `video.fill.byChannel` / `video.fitmode.byChannel`
- 新键 `video.fitmode2.byChannel`；换台只认按台记的，没设过一律「还原比例」
- 顶栏在非「还原比例」时挂档位牌子（黄底小胶囊），一眼知道现在是哪一档

### 二、根因二：换台那一瞬间按 16:9 占位

`videoAspect` 在内核还没报新流尺寸时直接给 16:9。4:3 的老台于是「先宽画幅 + 上下大黑边，
播一两秒再跳正」—— 用户说的「打开就这样、播一播又正常了」。
处理：
- 新键 `video.aspect.byChannel`：认下尺寸时把这个台的比例记下来
- `videoAspect` 取值顺序：本代实测 → 这个台上次量到的 → `engine.lastGoodAspect` → 16:9
- `lastGoodAspect` **不随 load 归零**：重连/换源那一刻不再跳回 16:9

### 三、根因三：比例 1.5% 死区 + 新流覆盖 keepaspect

- 老逻辑「比例变化 <1.5% 就当没变」：切档中途报的中间尺寸（1920×1080 → 1440×1080 这类）
  差值常落在 1.5% 内，于是**永久留住错的那个**。现在改成「连续两拍（~0.5s）一致才认」，
  首帧（videoWidth==0）仍然当拍就认，不多等。
- 每出画一代重推一次铺法（`pushFit`）：新流初始化有可能把 `keepaspect` 覆盖成 `no`，
  覆盖了就是被拉扁 —— 这是「播一播变形」的另一路。

### 四、核验
见 `verify151.py`（版本 1.10.100/151、三条新横幅、源码接线、旧的全局读取已清干净、
资源不退化）。真机没跑（无设备），只能保证包内代码与资源到位。

### 五、还没做的
- 「默认铺法」总开关（想让全台统一铺满的用户，现在只能一台一台双击）
- 崩溃现场记录（147 说过要做，一直没落地）

---

## 1.10.102 (153) — MissAV 改走系统浏览器（B 方案），磁力误判修正

**用户拍板（1230）**：给了他 A/B 两条路，他选 **B —— MissAV 只做目录，点播放跳系统浏览器**。

### 一、为什么放弃「App 内播」（20 多版都没通）

1230 真机日志 08:45:45 那行是判决书：

```
MissAV 片源直连和节点都没取到
（直连 HTTP 200 · 1482944 字节 · 无 #EXTM3U · ray ... · cloudflare · HIT /
  节点 HTTP 200 · 1482944 字节 · 无 #EXTM3U · ray ... · cloudflare · HIT）
```

- **不是 403**：CF 认为这台设备能进，但回的对象不是清单，是挑战页/拦截页。
- **1.4MB**：真清单几百字节，这个体量是页面。
- **HIT，换节点一模一样**：CF 缓存键是 URL，全球边缘命中同一个对象。

所以在「换出口 / 补 Referer / 加预检 / 换域名 / 换 UA」这条路上继续打补丁，
第几版都是同一张页面 —— 前 20 版全耗在这。这不是参数没调对，是这条路本身不通。

### 二、现在的做法

`LiveStore.play()` 第一件事就分流：`MavResolve.slug(ch.id) != nil` 且没下载到本机
→ `openExternally()` → `UIApplication.shared.open("https://missav.live/cn/<slug>")`，
**不进播放层、不解析、不探活、不再碰中继**。

配套：
- 跳之前把正在播的收掉（`engine.stop` + 任务取消），不在后台空耗流量
- 卡片左上角标「↗ 浏览器播」，点之前就知道要出去
- 顶部一条 7 秒提示（`externalTip`），说清「已在系统浏览器打开」，回来不懵
- 顶部横幅可手动点叉关掉

### 三、代价（明说）

这个区不再有：原生控制条、三档铺法、外挂字幕、本机下载。
换来的是「点了真能看」。另外 MissAV 不再给下载按钮（`Offline.canDownload` 里排除）——
它的分片在 CF 后按出口拦，中继取不到，按钮摆着只会转圈到超时。

### 四、磁力误判（顺手修的，跟 MissAV 无关）

1230 日志：5 个种子有 4 个都拿到了元数据（ted 3.4s / brattymilf 6.0s /
onlyfans 2.5s / premiumbukkake 9.4s），只有第 5 个（3f529e89）一个 peer 都没连上，
却被判成「这张网把 BT 掐了」→ 整区预热停 5 分钟。

改法：
- `btPeerFailStreak`：**连续 3 个**种子 peers=0 才认，中途成功一个就清零
- 冷却 300 秒 → 90 秒
- 日志写清「连续 N 个种子一个 peer 都没连上」

### 五、核验

`verify153.py`：版本 1.10.102/153、`openExternally` 接线、play 前置分流、
MissAV 排除下载、磁力连击判据、卡片角标、顶部横幅。真机没跑（无设备）。

---

## 1.10.103 (154) — 删掉 MissAV 区 / 同番号去重 / 封面比例按实测 / YouTube 卡住重签 + 全区全台自检

**用户三条（1230）**
1. 「missav区删掉吧」
2. 「youtube区又 90% 全是播一播就卡或播不出来」
3. 「你把所有区所有台都自检 + 模拟真机，把问题都修掉」
   外加一句更狠也更对的：「成人A片区我提过的封面显示错误和重复你是点也没改」「真不知道你自检都检的是什么」
   —— 这句戳中了：上一版的自检只验了「代码接线」和「能不能播」，**封面压根没进自检范围**。

### 一、MissAV 区整个去掉

`LiveStore.strippingMissAV()`：清单入口处裁掉 `missav*` 分组、`mav_*` 条目。
裁在入口不裁在 UI：收藏页、聚合大区、搜索、每日新片、上下切台都从 `playlist` 往下走，
入口一刀全干净；写在界面上就得每条路径记得过滤，早晚漏一处又冒出来。
启动日志会写「MissAV 区已移除 · 去掉 2424 部」。

### 二、YouTube「播一播就卡」—— 根因和修法

沙箱实测（不是猜）：
- 解析库给的直链是 `hls_playlist`，**只有 itag/96 一个 1080p 档**，没有多码率主清单；
- 真播 40 秒，吞吐从 4.4x 掉到 1.35x，贴着实时线走 —— 抖一下就没余量；
- 想降档：把 URL 里 `itag/96` 换 95/94/93/134，全部 **403**（签名绑 itag）；
- 想换主清单：`hls_playlist` → `hls_variant`，**400**（参数集不同，服务端得重新解析）。

所以客户端能做的只有一件事，而这件事以前根本没做：
**卡住/断流时，丢掉旧地址重签一条，把画面重新推到直播边缘。**
以前 `choppy` 分支直接 `return`（日志写「留在当前这条继续播」）—— 用户就是对着定住的画面干等。
现在 `resignYouTube()`：drop → resolvePlayable → 重新 load → 等首帧 → 再 monitor；
顿挫、断流两条路都接上了，每次点开这台最多重签 3 次。
（降档要根治只能在解析服务端用 yt-dlp 取 master，那是另一摊活，本轮不动。）

### 三、成人A片区封面：重复 + 显示错误（这轮是拿数据查的，不是拍脑袋）

**重复**：LTX 区 891 部里 **60 个番号各占 2~3 条**（4K / restored / LTX 编码 / 无码版各一条），
封面是同一张官方图 —— 用户看到的就是「好几张一模一样的封面挨着」。
`LiveStore.deduped()`：按番号归并，每部只留一条（4K > 无码 > restored > 60fps），
被合并的条数写进 note（「另有 N 个版本」）。实测 891 → 830，只对 `ltx*` 区做
（别的区名字里没有稳定番号，`Vixen 26-12-03` 这种日期会被误当番号，把整区合成一条）。

**显示错误**：`postersArePortrait` 的兜底是「非 missav 一律竖版」，而清单 34 个区里
**只有 6 个写了 poster 字段**。实测 LTX 区 400 张封面里 396 张是横图 →
全塞进 3:4 竖框，`.fill` 左右各切一大块。
现在 `posterIsPortrait()`：读包里那批图**真实宽高**（CGImageSource 只读头，取 24 张定调），
横就是横、竖就是竖，不再靠猜。
另外核过：包内 5562 张 cover **一个不缺**（`covers_a 2968 / covers_mav 2424 / covers_cn 202`），
抽 6 张 LTX 封面用看图工具逐张核对，**图上番号与片名全部一致**，没有张冠李戴、没有被裁。

### 四、全区全台自检（selfcheck_all.py，287 台真发请求）

| 区 | 测 | 通 | 慢 | 死 |
|---|---|---|---|---|
| taiwan | 40 | 35 | 4 | 1 |
| taiwan_news | 11 | 11 | 0 | 0 |
| taiwan_yt | 35 | 33 | 0 | 2 |
| liaoning | 8 | 1 | 0 | 7 |
| unicom | 36 | 23 | 0 | 13 |
| cctv | 29 | 17 | 0 | 12 |
| adult | 10 | 7 | 0 | 3 |
| adult_eu | 31 | 8 | 1 | 22 |
| missav（已删） | 6 | 0 | 0 | 6 |

死因归类：HTTP 4xx/5xx 29 台 · 首片超时 25 台 · 回的不是清单（octet-stream/mp4/html）12 台 · 太慢 5 台。
**前提**：沙箱出口跟 iPad 不在一条网上（台湾/成人那批源要看地区），这组数只能当「台本身活不活」的参考，
不等于用户家里那台机器上的结果。磁力 / 115 两批沙箱没有做种人和登录态，SKIP。

### 五、核验
`verify154.py` 28 项全过。真机没跑（无设备）。

### 六、1230 第二轮用户反馈（更正与追加）

1. **「这个区不是说了加新片 951 部吗？怎么老算 891」** —— 用户是对的，我搞反了。
   实查 115 该文件夹（cid 3566307057353099133）：**976 个视频**，包内清单 891，差 85 部。
   `AutoUpdate.maxNewPerZone` 原为 **30** —— 每区每次只让进 30 部，所以永远到不了 951
   （用户看到 951 = 891 + 点两次更新累的 60）。现在放到 **200**，一次扫完 85 部 → 976 部全在。
   **同时撤回**按番号合并的做法（`deduped` 保留但不调用）—— 用户要的是「一部都不能少」。

2. **「8 大系列和女优区封面也全是重复、错误、尺寸大小不一」**「是不是只看日片不看欧美片」
   —— 查了全部 25 个区（不只 LTX），内容哈希去重结果：
   melissa_stratton 51 部共用 7 张图 · angel_youngs 34/5 · sophia_locke 25/5 ·
   penny_barber 18/4 · ella_reese 12/5 · amber_moore 11/3 · lexi_luna 7/3 …共 177 部。
   这些都是 `fill_*.jpg` 兜底图（拿一部片的图当整组封面）。
   · 自愈名单 `cover_heal.json` 原来是 149 条，**补到 177**（补充上没有的那 28 部）
   · 尺寸：同一个区里混着 5~9 种（1280x720 / 640x724 / 499x281 / 480x270 / 450x254），
     新增 `tools/normalize_covers.py` 在**构建期**统一成每区一个规格（等比缩放不拉伸，
     比例差太多的用模糊背景补边），已写进两个构建 workflow

3. **真机自检报告（用户发来）关键发现**
   · YouTube 35 台：通 30 / 不通 5（4 台清单通但分片拉不到、1 台播完）→ 印证了「起播能过、播着会卡」
   · 115 云盘：抽测里有几部 **③ 分片 403**（LTX / WIFEY / Ambar / Nicole），
     同区第一部是通的 → 不是整条链断，是**个别片的分片地址签名/转码状态**问题。
     中继现在是「403 就记日志」，**不会换档重取**（4K ↔ 1080P）—— 这是下一轮首要项。
   · 欧美成人台 17/31 不通（2k.tstvs.com 403 ×16、primep2 404）· 台湾成人 3/10 超时

---

## 1.10.104 (155) — MissAV 根治：借页面身份取清单，播放在原生内核

**用户（1230 第二轮）**：「missav我就想播放器播 你想想能不能根治」+「①死源都删掉只留点开就播的」

### 一、先把二十版没通的原因钉死（同一个进程、同一台机器、同一张网，三套身份并排打）

| 谁发的请求 | 结果 |
|---|---|
| `curl` / `URLSession` 取 `c.surrit.com/<uuid>/1080p/video.m3u8` | **403 / 4545 字节** hotlink 页（沙箱）<br>真机上是 **200 / 1482944 字节 / 无 #EXTM3U / cf-cache-status: HIT**（挑战页） |
| **片源页里的 `fetch(同一条地址)`（不带 credentials）** | **200 / 60645 字节 / 真清单**：`#EXTM3U` + `#EXT-X-TOKEN` + 1866 条 `#EXTINF` + 分片 `video0.jpeg…` 相对路径 |

差别只有一处：**请求是页面发的** —— 带浏览器的 TLS/HTTP2 指纹，和它跑完人机校验之后那套 cookie。
前二十版一直在「换出口 / 换 Referer / 换 UA / 加预检 / 换域名 / 换节点」上打补丁，
所有补丁都还是在「让原生请求去撞」这条路上 —— 方向本身错，第几版都是同一张挑战页。

实测还顺手排掉两个一直没验过的细节：
- 分片请求页面带的是 `Referer: https://missav.live/cn/<slug>`（**整条片源页地址**，不是域名根）；
  我们之前一律发根地址，跟真浏览器对不上。
- `fetch` 带 `credentials:'include'` 必失败（CORS），不带就 200 —— 这也解释了 143 那版页内取清单为什么没成。
- `cf_clearance` 是 **HttpOnly**：`document.cookie` 读不到，只有
  `WKWebsiteDataStore.httpCookieStore.getAllCookies` 拿得到。131/143 只从 `document.cookie` 捞、还只留
  `surrit` 域 —— 等于把唯一那张通行证留在门外。

### 二、做法：票务桥（MavTicket）

1. 真 WKWebView 打开片源页（人机校验由 WebKit 自己跑完）；
2. 页面里 `fetch` 取清单原文（`atDocumentStart` 还挂了一层 XHR/fetch hook：页面播放器自己取清单时顺手截下来，两种情况都接得住）；
3. 导出**全部域**的 cookie（含 HttpOnly 的 `cf_clearance`、`__cf_bm`）；
4. 清单原文 + 真地址 + 凭据 → 存成一张「票」；
5. 中继 `serve()` 命中 missav 清单时**直接用票据原文**，不再去撞 CDN；`decorate` 带票据 cookie + 片源页 Referer；
6. **播放仍然是原生内核 mpv** —— 控制条、三档铺法、外挂字幕、本机下载全部保留；
7. 分片兜底：原生取某片失败时，让取票时留下的那个页面代取这一片（fetch → base64 → 原生），
   一片 200~400KB，桥上一次 100 毫秒上下，4 秒一片跟得上。

改动：
- `Sources/MavTicket.swift`（新增 ~430 行）：`MavTicketStore`（线程安全票据库 / 按 uuid 反查 / 按域取 cookie）+ `MavTicket`（@MainActor 取票、分片代取）+ `MavTicketEngine`（WKWebView 宿主、hook、导出 cookie）
- `Sources/Relay.swift`：`decorate` 的 Referer 改成片源页整条地址、Cookie 改走票据库；
  `serve()` 清单优先用票据；`serveSegment` 加分片代取兜底
- `Sources/Store.swift`：`play()` 里 MissAV 不再进网页播放（`stopWebPlay` 之后照常走 `run`）；
  `run()` 开头先取票（有票就不再多问清单死活）；`resolveMavAndReplay` 改成先强制重取票
- `Sources/Offline.swift`：MissAV 恢复下载按钮（分片能取了，按钮不再骗人）

### 三、死源清理（用户：「死源都删掉只留点开就播的」）

口径：**整台所有源都在死名单里才删台；有活备源的只摘死源，不连坐。**

删掉 17 台（5578 → 5561）：
- 台湾：CGNTV中文台（cloudfront TLS 不过）、原视（akamai TLS 不过）、龙华卡通（两条源都被掐）
- 台湾成人：奧視2台 / 奧視3台 / Sex girl（125.227.210.55 三台全超时）
- 欧美成人（2k.tstvs.com 全站 403）**整台只有它的** 11 台：21 Sextury / Pierre Woodman / Pink Club TV / Evil Angel / Blacked Raw / Balkan Erotic / Alba XXX / Erotic 1 / Erotic 2 / Erotic 8；另 primep2.tv 的 BLACKED 24/7（404 下架）

摘死源保留台 11 台（Playboy / DORCEL TV / HUSTLER TV / Private / Redlight HD / Penthouse Gold /
Brazzers / Passion XXX / Vivid Red / Babes TV / Dusk）—— 这些还有 kstv.us / 206.212.242.21 /
88.212.7.11 / 31.43.191.125 等活备源，删台就白亏。

**没删的**：YouTube 那 5 台（4 台「清单通、分片 403」+ 1 台「这场已播完」）。
它们的源是**实时签名地址**，403 是签名过期、不是台死；删台等于永久少 5 个台，还要等每日更新才回来。
卡的问题已在 154 改了「断流就重签（最多 3 次）」，这次不拿删台当解法。
115 那 4 台（抽查样本 ③ 分片 403）同理：是分片签名/转码状态，不是整区死；
中继 403 换档重取还没做，留作下一项。

清单同步改 `Resources/sources.json` 与 `daily/sources.json`，版本 v198 → **v199**。

### 四、核验

- 三套身份的对比是**实测**（本机 chromium 真跑页面 + curl 并排），不是推断。
- 页内 `fetch` 拿到的清单原文：`len=60645`、`#EXT-X-TOKEN=…`、`segCount=1866`、分片相对路径。
- 编译/真机：见本轮构建结果；**没有真机**（这台机器没有 iPad，也没有 iOS SDK，出包只能走云端 mac）。

### 五、还没做到的 / 边界

1. 票只在内存里（App 重启就没了），每部片冷启动第一次点开要 3~5 秒取一次票；同一 session 内再点秒开。
2. 分片代取是兜底，真走起来会慢（每片多 100~300 毫秒），4 秒一片跟得上但没有余量；
   要是真机日志里大量出现「页面代取成功」，说明原生这条路整段被 CDN 按指纹挡了，
   届时要考虑直接开一个「本地 HLS 代理」全走页面。
3. 抢票失败时**不起播**（给实话），不再让用户对着黑屏等 30 秒。

## 2026-12-30 14:10-… · 157 封面抽帧自愈（1003 部没有番号的片）

**接 156/158 往下**：156 交包后还剩 1003 部挂 `fill_*` 占位（314 部已走远程图床 zakatv-cv）。

### 一、三条路只剩一条
- DMM/官网海报：这批片在 115 里名字是「厂牌 年 月 日 演员」，**没有番号**，对不上号。
- 115 `thumb_url`：`static.115.com` 全球 NXDOMAIN，webapi 还在回这个死域名（155 的 1323 张 0 成功就是这个）。
- 构建期抽帧：云端机出口被 115 当机房拦，清单都取不到。
- **剩的一条**：在用户自己设备上、用 App 内置 115 登录态、从这一部自己的 HLS 抽一帧。

### 二、这一版做了什么
- `Sources/CoverFrame.swift`（新）：三条取法串行 ——
  ① `AVURLAsset` + `AVURLAssetHTTPHeaderFieldsKey`（Cookie/UA/Referer）直连抽；
  ② 被挡借 `PlaylistRelay.wrap` 那条真机已经在播的本地中继；
  ③ 自己下 master→子清单→分片（fMP4 先下 `#EXT-X-MAP`）拼成本机 `.ts` 再抽，绕开 AVFoundation 自己的 UA。
  时刻：片长 15% / 45% / 75%，再兜 20/45/8 秒；抽到先过「不是黑场/纯白/大片同色」（32×18 灰度，均值 18~246、标准差 ≥10）；
  输出 720 宽（统一尺寸）。直连/中继容差 4s、本地 2s（封面不必精确到帧）。
- `CoverHeal.run115` 改走抽帧，收片名（日志能写清是哪部）、失败写原因；进区一轮 8 张。
- `CoverHeal.runWhenFree`：115 那轮在跑时，「按片名找图」那批排到它后面（原来被 `guard !running` 整批吃掉）。
- 设置页封面自愈段加第三颗按钮「从 115 云盘抽帧补没有番号的那批（一次 200 张，慢，可停）」。
- 版本 1.10.106 / 157；`verify157.py` 32 项断言 VERIFY_OK。
- `tools/covers_frame.py`（上一轮未提交）：`fill_*` 当「没封面」、多部共用一张的优先抽。

### 三、构建
- 推 main：`eb409b6`，run 52693202434（intel pool）in_progress。
- 注：推之前远端有流水线提交 `2ebe19a`（158 远程图床 + 清单 v202），已 rebase 到它上面再推。
- 前一版 158（`2ebe19a`）的构建被并发组取消，没出包 —— 157 里已经包含那些改动（图床那条不影响包）。

### 四、还没验的
- 抽帧这条路**只能在真机上验**（本机没有 115 登录态、没有 iOS 解码器）。装在 iPad 上进女优区看「封面自愈(115) · 补好 / 没取到」两种日志。
- 若三条取法全失败（115 连清单都拒），下一步是把「中继代取分片」那条已经在用的链路直接拿来抽帧（中继已经能取 115 的 /sg/ 分片），或退回「让用户在播的时候顺手存一帧当封面」。

---

## 159（1.10.108 / build 159）· MissAV 取清单必须带分块头

### 一、158 真机日志里被忽略的那两行

20:00:16 与 20:00:59，**同一部片、同一条地址、同一台设备、同一张网**，两个相反的结果：

| 时刻 | 谁发的请求 | 结果 |
|---|---|---|
| 20:00:16.365 | 预检（带 `Range: bytes=0-4095`） | 判「直连可用」= 真拿到 `#EXTM3U` |
| 20:00:59.366 | 中继取清单（**不带 Range**） | `200 · 1962532 字节 · 无 #EXTM3U`（CF 拦截页） |

于是出现最荒诞的一幕：预检说这条能播 → 起播 → 中继自己取不到清单 → 19 秒超时 → 跳下一条 → 再超时 → 判「片源没取到」。

**差别只有 `Range` 这一个头。** 146 那版已经把这条实测写进注释里了（`144 真机日志 16:42:45`：预检 200/58695，中继 200/378068 无 #EXTM3U），但当时只把兜底补在**节点分支**上；直连是现在的主路（用户要的就是不挂代理也能播），从来没补过。

### 二、为什么前几版「实验室验通了、真机还是不行」

上一版验的是**页面身份**那条链（页内 fetch 取清单 → 分片 → 解码，全通）；
真机上这次走的是**原生直连**那条路（预检通过就不取票），而这条路取清单时没带分块头。
验的和走的不是同一条路 —— 这是二十多版反复的同一个错位。

### 三、改了什么

- `mavRangeHeader = "bytes=0-1048575"`（原 256KB，给 `#EXT-X-ENDLIST` 留余量）
- `fetchMissav` 三个分支：
  - 直连：取不到真清单 → 补一次分块重取（新增，这是主路）
  - 锁定出口：同上（原来只取一次，播到第一次重读就断）
  - 节点：沿用，改常量

### 四、没改的 / 边界

- 分片请求仍然不带 Range（分片 1~6MB，Range 对它会截断）。分片失败本来就有页面代取兜底。
- 取票（WKWebView）仍是兜底，不主用 —— 取一次 40~50 秒（20:00:54 → 20:01:43 实测），能不取就不取。
- 真机验证只有用户能做：装上点一部 MissAV 的片，看有没有「MissAV 直连补分块请求头取到了真清单」这一行。

---

## 162（1.10.111 / build 162）· 161 真机日志：MissAV 分片那一跳整片下载，18 秒起步 vs 内核 20 秒

### 一、日志读出来的事实（22:30~22:35）

| 时刻 | 事件 |
|---|---|
| 22:30:18 | 预检通过（58,696 字节 · 含 #EXTM3U） |
| 22:30:22 | `probeKind` 判「直连可用」→ 照直连起播 |
| 22:30:27 | 中继取同一条地址：`200 · 127,088 字节 · 无 #EXTM3U`（拦截页） |
| 22:30:44 | 第 1 条「没出画面（超时）」→ 跳下一条 |
| 22:31:52 / 22:32:58 / 22:34:06 / 22:35:12 | 四次取票，每次 47~50 秒，清单**每次都是 71,896 字节** |

**关键反证**：票是好的（71,896 字节真清单、3 个域凭据），起播后仍然 19 秒没画面。
而且这 19 秒里**分片那一跳一条日志都没有** —— 不是没跑，是它整片下完才打日志。

### 二、根因（代码级）

`/sgc/<id>/<seq>` 对 MissAV 走的是 `servePlainSegment`：
`fetchMissav(direct: 8s, viaTunnel: 10s)` → 整片下完才 `reply`，最坏 **18 秒**起步；
「页面代取」那条兜底排在**这 18 秒之后**，而内核 `network-timeout=20` 早就把这条件掐了。
所以 155/159 加的「页面代取」从上线到现在**一次都没生效过**（日志里确实一行都没有）。

另两处：
- 起播判定用的 `MavResolve.probeKind`（4KB Range，另一个身份）与中继取清单（`decorate`）不是同一套 →
  判过也白判，每次都先浪费一轮 19 秒。
- 重取票无上限、无退避：5 分钟取 4 次同一份清单；每轮还带 直连+节点+两次分块重取+4 节点扫描，
  拦截页字节从 127KB 涨到 1.87MB（越撞越重）。

### 三、这一版改了什么

1. **`serveMissavSegment`（新）** `/sgc` 的 MissAV 分片改三层：
   ① 边收边发（`streamSegment`，响应头 2.5 秒内到就立刻灌字节）；
   ② 2.5 秒没头 → 立刻让取票页面代取这一片（`mavSegmentViaPage`）；
   ③ 页面也没有 → 才退回原整片取法。每层都留日志（`分片原生 2.5 秒无字节 / 页面代取成功 / 退回整片取法`）。
2. **起播判定统一**：`probeKind` 判 ok 之后必须再经 `mavPlaylistUsable`（中继同一身份实取一次）才认。
3. **取票熔断**：同一部 3 分钟内只强取一次；再失败直接给实话，不再开浏览器空转 50 秒。
4. **节点扫描冷却 120 秒**（每台 CDN），不再一轮扫 4 个节点、5 轮撞几十次。

### 四、编译与包

- 推 main：`9fa5c02` → run 52772035096（intel pool）**success**（编译 arm64 Release 无报错）。
- 产物：`ZakaTV-iPad-1.10.111_162.ipa`（460,225,604 字节 zip / 440MB ipa，`unzip -t` 通过）。
- 包内核对：`CFBundleShortVersionString=1.10.111`、`CFBundleVersion=162`；
  二进制里能搜到 `分片原生 2.5 秒无字节`、`3 分钟内已取过票`、`退回整片取法`。

### 五、真机要看的四行（决定下一步）

1. `MissAV 分片到位 · xxx.ts · N 字节` → 分片这条路通了，画面应该出得来。
2. `MissAV 分片原生 2.5 秒无字节 → 页面代取成功 · N 字节` → 原生被挡、页面这条路在扛（能播就算成）。
3. `MissAV 分片原生和页面都没拿到 → 退回整片取法` → 页面也取不到分片，下一步只能整部走页内播放。
4. `3 分钟内已取过票` → 循环已止住，用户不会再一次次等 47 秒。

---

## 163（1.10.112 / build 163）· 162 真机日志：四行验证日志一条没出现 —— 卡在清单交付，不在分片

### 一、日志读出来的事实（23:29:24 ~ 23:33:54，b133）

162 记档里列了「真机要看的四行」（分片到位 / 页面代取 / 退回整片 / 3 分钟冷却）。
这份日志里**四行一条都没有** —— 23:31:07 起播到 23:31:26 判超时，中间 19 秒零日志。
说明 `serveMissavSegment` 一次都没被调用：**内核根本没请求中继的 /sgc 分片**。
所以 162 改的是下一跳，瓶颈还在「清单 → 内核」这一跳。

### 二、两轮失败各自的原因（代码级）

**第 1 轮（23:29:36，直连那条）**
| 时刻 | 事件 |
|---|---|
| 23:29:36.036 | 预检 `58696 字节 · 含 #EXTM3U`（真清单） |
| 23:29:36.245 | `mavPlaylistUsable` 过 → 判「直连可用 → 直接用」 |
| 23:29:38.618 | 中继取同一条地址 `127088 字节 · 无 #EXTM3U`（拦截页） |
| 23:29:55.648 | 第 1 条没画面（超时） |

同一地址 2.6 秒内被要了两次，第二次就是 CF 要人机校验的那一次。
**手里刚拿到一份真清单，却丢掉再要一遍** —— 这一遍必被挡。

**第 2 轮（23:31:07，票据那条）**
取票成功 `清单 71928 字节 · 凭据 3 个域`，但那份 `text` 是 **master（档位表）**：
`grabJS` 的 `good()` 认 `#EXTINF`，而 hook 那条路（`window.__zakaText`）**不认**
——它截的是页面播放器加载的第一条 m3u8，也就是 master。
中继拿到 master 后必须回 CDN 再取 1080p 子清单，而那一跳只放行页面身份：
`fetchMissav` 直连 8 秒 + 节点 10 秒 = 18 秒，加上开销正好 19 秒 → 内核判死。
判据：日志里没有「MissAV 点播清单就绪」这行（那是 `finishCloudPlaylist` 打的，
只有真拿到媒体清单才会出现），也没有「子清单取回」—— 因为失败分支是静默 `continue`。

### 三、这一版改了什么

1. **取票时把子清单一起取回**（`MavTicket.harvest`）：票里那份含 `#EXT-X-STREAM-INF`
   就用同一个页面 `grabJS` 再取一次档位表里前 4 条，取到第一条含 `#EXTINF` 的存进票
   （`mediaURL` / `mediaText`）。日志：`MissAV 取票 · 子清单一起取回 N 字节`。
2. **master 分支先用票据子清单**（`serveMissavPlaylist`）：命中就直接铺分片，
   绝不回 CDN 再要一次。日志：`MissAV 用票据子清单 · N 字节`。
3. **起播判定实取的清单直接留用**（`mavPreload`）：`mavPlaylistUsable` 成功后把原文按上游地址存下，
   起播那一跳直接用它（180 秒内有效），不再打第二次 CDN。
   日志：`MissAV 用起播判定实取的那份清单 · N 字节`。
4. **子清单失败不再静默**：`MissAV 子清单没取到（HTTP 200 · N 字节 · 无 #EXTM3U …）· 档位`。
5. 票据/预载路径都 `skipCache: true`，避免本机旧清单把刚取到的那份顶掉。

### 四、编译与包

- 推 main：`d9bef67` → run 52782831974 **success**
- 产物：`ZakaTV-iPad-1.10.112_163.ipa`（461,229,859 字节）
- 包内：`1.10.112 / 163 / minOS 16.0 / com.zakatv.ipad`
- 二进制核到：`票据子清单`、`用起播判定实取的那份清单`、`子清单没取到`、`子清单一起取回`

### 五、真机该看到的顺序

1. `MissAV 取票成功 · 清单 71928 字节 · 子清单 N 字节 · 凭据 3 个域` → 票里现在带子清单了。
2. `MissAV 用票据子清单 · N 字节（页面身份取的，不回 CDN 再要一次）` → 没回 CDN，19 秒那跳没了。
3. `MissAV 点播清单就绪 · N 字节 · 分片 n/m` → 媒体清单真的铺出去了（162 从来没有这一行）。
4. `MissAV 分片到位` / `分片原生 2.5 秒无字节 → 页面代取成功` → 分片那跳这才开始跑。

如果第 3 行出现、第 4 行还是没有：那才轮到 162 的分片三层，看它是"头都没发出去"还是"发了没字节"。
如果第 1 行没有「子清单」：页面里 master 的档位地址不是绝对地址，`subPlaylists` 补全失败，要抓 URL 再对。

## 2026-12-31 07:40 · 163 真机日志根因：MissAV 媒体清单被当 master（出包 1.10.113/164）

**用户给的 163 日志（07:35:02–07:36:39）关键段**
```
07:35:12.902  MissAV 片源预检通过 · c.surrit.com · 直连 · 200 · 58728 字节 · 含 #EXTM3U
07:35:14.557  UBUG-022：MissAV 直连可用 → 直接用 · <uuid>/1080p/video.m3u8
07:35:14.897  MissAV 用起播判定实取的那份清单 · 71928 字节 · 1
07:35:16.335  子清单没取到（HTTP 200 · 127088 字节 · 无 #EXTM3U）· video0.jpeg
07:35:33.900  第 1 条没出画面（超时），自动跳下一条 → 720p → 同样死 → 清单失效 → 开浏览器取票
07:35:36…57  子清单没取到 · video9.jpeg / video19.jpeg / video11.jpeg / video27.jpeg / video35.jpeg
              （83848 / 1018772 / 2000132 / 461352 / 2366356 字节，全是「无 #EXTM3U」）
```

**根因（一行话）**：`…/1080p/video.m3u8` 回的是**媒体清单**，分片是伪装成 `.jpeg` 的 TS；
`variantList` 把「每一行不带 # 的地址」都当档位 → 700 多条分片全被当成子清单 → 一条条回 CDN 取回
分片原文（127KB~2.3MB，当然没有 #EXTM3U）→ 连试 6 条全判死 → 502 → 内核 19 秒超时 → 换线 → 整部片播不出来。

日志指纹：`子清单没取到 … · videoN.jpeg` —— label 取的是 `lastPathComponent`，
只有「URI 前面**没有** `#EXT-X-STREAM-INF`」时才会走这个分支。看到这行就说明档位解析抓到了分片。

**164 改的三处**
1. `variantList` 只认 `#EXT-X-STREAM-INF` **正后面那一行**，没有档位标记的裸地址一律当分片（返回空）。
2. `serveMissavPlaylist` 加了 ⓪.5：**拿到就含 `#EXTINF` 的，直接走媒体清单**（存本机 + `finishCloudPlaylist`），
   绝不再往下找子清单。顺序对了，整条路就短一跳。
3. 启动横幅记上这条（日志里一眼能看出装的是哪版）。

**没动的**
- 进区后 25 个专区连着跑「新片更新」（1.4s 一个、约 40 秒）仍和起播抢网络 —— 不是这次失败的原因，
  下一版可以改成「播放稳住后再扫」。
- MissAV 取票那条兜底链路（开浏览器）本身没改：这次是它能被绕过（直连就通了）。

**待真机验**：MissAV 点开能否直接出画面、日志里应出现
`MissAV 点播清单就绪 · N 字节 · 分片 x/y（整表保留，可拖进度）`，而**不再**出现 `子清单没取到 · videoN.jpeg`。

## 2026-12-31 10:5x · 166：铺满右边一条黑 / 铺满不生效 —— 内核出画那一侧不再自己留黑

**用户截图（铺满）实测**：画面上下贴边（0~1%），宽度只占屏幕约 62%，右侧约 38% 是纯黑，
左边对称位置被列表抽屉压住。也就是「画面是等比抬高了，但内核在自己那块画布里又缩回原比例」。

**根因（两层，都在「谁负责留黑」这件事上）**
1. `pushFit()` 里 cover 也写 `keepaspect=yes`：外层把画面层按视频比例放大到溢出播放区，
   内核又在这块（已经放大的）画布里等比居中 → 只要内核算的比例和外层差一点，它就自己收出黑边。
   外层再怎么裁，裁掉的是"溢出"，收出来的黑边留在画面里，用户看到的就是右边一条纯黑。
2. `load()` 里写死 `keepaspect=yes`：换台/自动换源时把正在用的铺满档覆盖回等比，
   用户看到的就是「点过铺满，换一台又回到原样」。

**166 改的**
1. `pushFit()`：只有 `fit` 用 `keepaspect=yes`；`cover` / `stretch` 一律让内核**填满外框**。
   cover 的外框本来就是按视频比例等比放大过的 → 比例准的时候零变形，比例偏一丝也不会露黑。
2. `load()`：改成按当前 `fitMode` 设，不再写死。
3. 比例来源换成内核的 `video-params/aspect`（`reportedAspect`，把 SAR/旋转/变形像素都算进去），
   排在 dwidth/dheight 之前。1440×1080 这种带像素比的片以前被当成 4:3，铺满只盖住中间。
4. `displaySize()` 的 cover 加硬兜底：两个方向都 `max(box, …)`，比例再怎么偏也不许露播放区底色。
5. `stage()`：画面层外面套一层固定尺寸 + `clipped()`，溢出的部分由这一层裁，不指望任何一层布局。

**自检该看到的**
- `显示比例 1.778（含像素比）` —— 新的一行，比例来自内核权威值。
- `画面自检 播放区 1024×768 视频 … 显示 … 黑边 上下0 左右0 铺满（裁切溢出）` —— 铺满时左右必须是 0。

**顺带确认（165 那批判卡改动这次一起进包）**：8 秒冻住换源、10 秒缓冲换源、
顿挫 12 秒窗内 2 次就换（最多 3 轮）、全源不同 → 8/16/30/60/120 秒五轮自动重连。
这批改动在 165 出包时还只在工作区里，没进那次的包。

## 2026-12-31 18:5x · 172：3D 三档复活 + 云盘误杀 + 4K 单片/自动下载/删除按钮 + 全清单自检（出包 1.10.121/172）

### 一、172 接的 171 真机日志（三处硬伤）
| 日志现象 | 根因 | 172 改法 |
|---|---|---|
| `画面自检 … 画面 还没量到 · 画布比 0.000`，铺满/拉伸点了没反应 | `osd-dimensions/w|h|x0|y0|x1|y1` 在 mpv 里是**整数像素**（MPV_FORMAT_INT64），171 用 `getDouble` 读一律格式错 → 六个值全 0 → `picFrac` 永远零 → `ZKStageView` 第一行就 return | 新增 `getNum()`：先按 DOUBLE 读、失败再按 INT64 读；`displayAspect` 三路兜底（`video-params/aspect` → 解码尺寸 → 原始尺寸），量不到矩形时用几何推算 |
| `17:23:18.927 画面自检 … 铺满 · 画布比 0.000` 循环 | 同上 | 同上；自检页改成显示「外层真正生效的矩形 + 是量的还是算的」 |
| `播放位置 8 秒没动 → 判定断流`（缓冲 313 秒、帧率 30 却在正常播） | 只看 `time-pos`；`estimated-frame-number` 在 mpv 里是按 pos×帧率估的，pos 停它一起停 → 172 改成读 `decoder-frame-drop-count`/`vo-drop-frame-count` 之外的真帧号，并把暂停从「return」改成「continue + 推平时钟」（171 的 `return .alive` 会把 monitor 整个循环退出） | `LiveStore.monitor` |
| 点播门槛 | 8 秒 | 18 秒 |
| kstv/松视面板型 HLS 起播 4 秒判死（清单 6.1 秒才回） | 面板要跟 302 + 并发槽位给 403 | `panelLiveHLS()` 单独放宽首帧预算；中继 403 退避 0.8 秒重取 |
| YouTube 死节点被钉一整场（`美国-Basic-01 这片没给字节（已钉住，重试同一出口）`） | 重签只换地址不换出口 | `Tunnel.dropEgressPin()`：重签第 1 次就松钉，同一节点连续 3 次没字节就换下一个 |
| `流给完了，原地续播` 把 m3u8 读到底当成断流 | HLS 清单 EOF ≠ 流结束 | 没出过画面时遇到 `.m3u8` EOF 直接返回，不打断内核 |
| 硬解被坏 GOP 撞崩 | — | 已由 `503 改软解重载` 覆盖（不整台重开） |

### 二、本轮用户新提的三件（2026-12-31 18:0x）
1. **那部片要 4K 原档**：清单源加 `"k4": true` → `Prefs.pick4Ks` 名单 → 中继 `C115.want4K(for:)` 按 pickcode 单给 3840×2160（**不动全局 `cloud4K`**，其它 115 片仍 1080）。
   - 实测：`webapi.115.com/files/video` 回 `height=2160 width=3840`、`definition_list 7500000:"4K"/3000000:"1080P"`；4K 子清单 39663 字节 / 206 片；首片 `HTTP 200 6,219,980 字节 743KB/s`，ffprobe `h264 3840×2160 + aac` ✔
2. **自动下到下载专区**：清单源加 `"autodl": true` → `ChannelDTO.wantsAutoDownload` → `LiveStore.autoDownloadFlagged()`（起 12 秒后、一进程一次、失败冷却 6 小时）→ `Offline.start`；`Offline.fetch` 按 `k4` 走 4K 档。下载中的片也出现在「下载专区」（`downloadedChannels` 并入 `states.isWorking`，缓存 key 带 `downloadingIDs`）。
3. **下载区删除按钮**：下载专区卡片右上角红色垃圾桶（点一下弹确认）+ 设置里「已存列表」逐行垃圾桶 + 顶部「全部删除」；两个确认合并成一个 alert（同一视图挂两个 alert 只有最后一个生效，老坑）。

### 三、全清单自检（用户要求「所有区所有台严格自检并修复」）
- 结构自检：34 区 / 5678 台 / 9067 源；重复 id 12 个；无封面 1 条
- 直播源实测 449 条（68 秒，16 并发）：117 条不通 → 按「源站级故障」判死 **93 条**（404 / 5xx / 清单占位首片 404）
  - **不判死**：403（googlevideo 快照过期、面板限流，App 侧会现签/退避）、组播 0 字节（用户家宽可能可用）→ 避免误杀
- 修复：删 93 条死源；补 3 条实测可用镜像（CCTV-16 `gmxw.7766.org` / CCTV-4K `vip1.xinketongxun.fun` / CCTV-8 `124.165.251.82`，均 `206` + 首片 200KB）
- 清掉 8 个确认无源的台（兵器科技×2 / 央视台球 / 文化精品×2 / 卫生健康 / 8K / 大立电视台）：原源站 404/502，公开源只剩运营商组播转发（公网全 502）
- 清单 **v221 → v222**，`scripts/check_playlist.py` 通过；已推到 `https://zakatv-src.web.zaka1.live/sources.json`（线上确认 v222）
- 115 点播源验活：3057 条 c115 源在跑（6 并发 + 限速），**结果见下一轮 STATUS 补充**

### 四、磁力 BT（171 遗留「一个 peer 都没连上」）
- 保持默认直连（用户此前明确「磁力走自己家宽、不吃节点流量」）
- 新增兜底：**连续 3 个种子 peers=0 且当前无在播磁力** → `Prefs magnet.viaNode` 打开 → 重建引擎走 `TorrentkitNewClientProxied(dir, 127.0.0.1:<隧道SOCKS>)`（Go 侧 `initClient` 已实现 socks 分支：关 uTP/DHT、关入站、只经 SOCKS 拨 peer TCP）
- 注意：重建引擎在 `cond.lock()` **外面**做（锁里调 resetEngine 会自锁死）；切完不停预热（`switched` 标志）

### 五、真机该看到的新日志
- `这部片指定 4K 档 · bdu379b2 · 中继按 3840×2160 给`
- `115 点播清单就绪 · N 字节 · 分片 206/206 · (4K 3840×2160)`
- `自动下载开始 · Sophia Locke - Stunning Mylf Is Horny …`
- `离线下载按 4K 档存 · …` / `离线下载完成 · … · 1.9 GB`（下完在「下载专区」，卡片带垃圾桶）
- `画面自检 播放区 … 画面 W×H 位于 x,y（量的 / 按比例算的）· 铺满 · 画布比 1.778`
- `磁力直连一个 peer 都连不上 · 切隧道出口重建引擎` → `磁力引擎已切到节点 · 走节点 127.0.0.1:xxxx`

### 六、115 点播源全量验活（3057 条 · 14 分钟 · 6 并发限速）
- 逐条打 `webapi.115.com/files/video?pickcode=`：`state=true` 且有 `video_url` 才算能播
- 结果：**坏 44 条（1.4%）**——ltx_nomosaic 39 / cn_4k 4 / ella_reese 1
  - 40 条 `state=true, file_status=0, video_url 空`：115 侧不给在线播（文件在盘里但没转码档）
  - 3 条 `state=false`、1 条无响应
- 修复：44 条全为单源台 → 删台 44（清单 **v223**，5626 台），`check_playlist.py` 通过，线上已推 v223
- 其余 3013 条 115 源全部有效（8 大系列 + 女优区全绿）

### 七、最终清单口径
| 版本 | 台数 | 说明 |
|---|---|---|
| v219 | 5677 | 上一版线上 |
| v221 | 5678 | 删 93 条直播死源、补 3 条镜像 |
| v222 | 5670 | 清 8 个无源台 |
| v223 | 5626 | 清 44 个 115 单源坏台 |
- 线上 `https://zakatv-src.web.zaka1.live/sources.json` = v223（App 启动自动热更新，不用重装）

### 八、172 出包与自检（2026-12-31 10:31）
- CI run 52945789339 **success**（含 gomobile 重新 bind TorrentKit，`NewClientProxied` 编译通过 → Swift 侧 `TorrentkitNewClientProxied` 存在）
- 产物 `ZakaTV-iPad-1.10.121_172.ipa`：607,662,269 字节；`unzip -t` 无错；md5 `bc5ffaca73ca57ffd4bf51d34559b6a7`
- 包内：`1.10.121 / 172 / minOS 16.0 / com.zakatv.ipad`，`sources.json` = v222（5670 台）
- 线上清单已是 **v223（5626 台）** → 装 172 后 App 启动自动热更新到 v223（版本更高就覆盖），不用重装
- 二进制里逐个核到本轮字符串：`这部片指定 4K 档` / `自动下载开始` / `离线下载按 4K 档存` / `下载专区的手动删除` / `切隧道出口重建引擎` / `磁力引擎已切到节点` / `解钉，换下一个节点` / `画面 %.0f×%.0f 位于` / `3840×2160` / `清单读到底（HLS 由内核自己重读，不打断）` / `全部删除`
- 没做的验证：真机跑一遍（沙箱没有 iOS 设备/模拟器），4K 连播时长与磁力切隧道只能靠真机日志定案

---

## 2026-12-31 21:0x · 177：YouTube 区「播一播就定住」的真根（出口钉死在死节点上）

**用户给的 173 日志（20:41 那一段，东森新闻）**
```
20:41:01  会话出口钉住 · 美国-Basic-03 · manifest.googlevideo.com
20:41:14  东森新闻：出画面 ✔（网关新地址）
20:41:18  隧道 · 美国-Basic-03 这片没给字节（YouTube 出口已钉住，重试同一出口，第 1 次）
20:41:20  列表已补全绝对地址 · 542 字节          ← 清单取到了 → 计数被清零
20:41:30  隧道 · 美国-Basic-03 这片没给字节（… 第 1 次）  ← 又回到第 1 次
20:41:32  列表已补全绝对地址 · 634 字节
```

**根因（两处叠加，缺一条都不会死）**
1. `openTunnel` 只要「TCP 通 + SS 握手成功」就 `stickyLabel = node` 钉住，
   **不验目标有没有真给字节**。这台节点清单给得出来、分片一个字节不给。
2. `bridge` 成功分支里 `gvStalls.removeValue(forKey:)` —— **几百字节的清单也算成功**，
   把「连丢 N 片解钉」的连败清零。于是解钉门（≥3）永远走不到，节点被钉满一整场。

**这版改的**
- `bridge` 成功分支：googlevideo 只有送出 **≥128KB（一整片）** 才清 `gvStalls`，清单不再清零。
- `bridge` 失败分支：连丢 **2 片**分片零字节 → `dropEgressPin()`（解钉 + 该节点压队尾 120 秒，
  原来 60 秒，解钉后下一片又按延迟挑回同一个死节点）。
- `dropEgressPin` 顺手写 `gvResignAt`：解钉同时通知播放器「这一场该重签」。
  只换出口不重签、或只重签不换出口，都是原地打转。
- `Store.monitor` 新增快路：`stuck > 3.5s` 且当前是 googlevideo 且刚解过钉 →
  立刻返回 `.dropped` 走「丢旧地址重签」，**不再等满 12 秒**。
- `Player.ended()`：`endedSeq` 的时间清零只对「出过画面」的流生效
  （纯 0 字节源不再按 ≥2.5 秒清账，三次就判死换下一条）。

**版本**：1.10.126 / 177

## 1.10.130 / 181（2026-12-31 17:10）

用户 179 日志（00:00 那份）三个问题，逐条定位：

### ① 115 云盘片点开报「清单里真没有源」← 回归，最严重
日志证据：
```
23:38:47  115 4K 那部「源一直回空数据（反复重连）」→ 断流 → markBad
00:00:50  启动 · 源记忆：能播 0 台 / 不通 2 条
00:01:04  115 云盘片源待播 · bdu379b2 · 1 条候选
00:01:04  Sophia Locke - Stunning Mylf Is Horny：清单里真没有源（这台本来就没配），不空转
```
根因两层：
- `Fast.markBad` 把 115 地址写进 25 分钟黑名单（它只是转码没完 / 抖了一下）；
- 黑名单把候选过滤光之后，`candidates` 的兜底 `push(raw)` 传进去的是 `c115:<pickcode>`
  这种**非媒体字符串**，被 `http` 前缀那道 guard 丢掉 → 返回空 → 报成「这台没配源」。
修：`Fast.isBad` / `markBad` 对 115 云盘地址一律豁免；兜底改成先 `push(cloudList)`；
提示语改成「云盘这会儿没给地址 · 再点一次」。

### ② 本地导入点「打开」还是没反应
日志证据：`打开文件选择器` →（中间无任何 didPick）→ `选择器取消了`。
两个原因叠加：
- 那 30 秒里主线程正被 34 个区的新片扫描占满（同份日志 `主线程卡住 52.8 秒`），
  选择器回调排不上队；180 已修（只有真扫到新片才刷 autoNew）。
- `asCopy: false`（原地打开）对网盘类 File Provider 不可靠：拿不到原地句柄时
  系统直接当取消 —— 日志里那行「选择器取消了」就是它。
修：改 `asCopy: true`（复制模式）；副本搬进 `Documents/Videos`（tmp 会被系统清）；
同时实现已弃用的单数回调；加看门狗日志；Info.plist 注册 CFBundleDocumentTypes +
`onOpenURL` —— 「文件」App 长按影片 → 共享 → ZakaTV 也能导入（第二条路）。

### ③ 封面「一点也没改」
179 包里清单是 v227，启动拉到 v228；v229（388 张官方图）是今天 00:36 才上线的。
本轮再把 A 片区剩下那批处理掉：`off_/frame_/fill_/tx_` 共 1069 条实测全是
**499×281 / 640×360 的视频截帧**（用识图工具逐张看过：正片中间一帧，无片名无厂牌）。
VMG 系（Vixen/Blacked/Tushy/Deeper/Milfy/Wifey/Slayed）和 OnlyFans 官方本来就不发竖版海报，
vixen.com / milfy.com 整站被 CF 挡，构建机取不到。
现在用 `tools/covers_card.py` 全部升级成成品卡：620×930 竖版、原图完整不裁、
同图模糊压暗铺底、顶部厂牌条、底部片名两行 + 日期、4K 条目挂标。
清单 v230：A 区裸截图 0 张。

### 未解决 / 待下一版
- 那部 4K（bdu379b2）中继取到 4K 子清单后又报 `unrecognized file format`：
  需要下一版在 `finishCloudPlaylist` 回给内核前把 status + 字节数打点，才能定位是哪一环。

---

## 2027-01-01 08:0x · 182 · 封面墙「中等两列」+ 台湾成人台实测重做

### 用户报（附 iPad 实拍截图）
1. 「尺寸封面错误，根本也没改，弄了十几版全是残次品」
   —— 截图里：区顶女优头图 132pt 小竖图，下面紧跟一张 540pt 宽的巨型横图。
2. 「台湾成人台区 95% 的台全播不出来 + 播一播就卡住」。

### 封面：根因是两个叠在一起
- **格子宽度**：176 把墙设成「一行一部、单格最大 620」。频道列本身只有 540pt，
  一张封面就是半屏，跟 132pt 头图差三倍 —— 这是「尺寸错」的主因。
- **比例**：一格只按「这个区多数封面是横还是竖」定一个比例（0.738 或 1.62），
  少数派被 `.fill` 裁掉一大块。女优区真实数据：`ag_*` 620×1060（0.585）、
  少量 620×840（0.738）、`off_*` 499×281（1.776）三种混在一个区里。

改法（182）：
- 档位改成 **一行 / 两列 / 三列** 循环，**默认两列**：单格 226~272pt（约 240，中等）；
  一行档上限 620 → **460**；三列 150~190。
- 卡片画法换成 `framed()`：**同一张图先铺满+模糊压暗当底，再把完整的一张等比居中**。
  图和格子比例一致时两者完全重合（和以前一模一样）；不一致时完整显示、不裁脸不留黑边。
- 预览图：`output/封面墙-两列中等-182预览.png`（按 254×344pt 实际格子尺寸渲染，
  四种形状的封面混排，验证一致性与不裁切）。

### 台湾成人台：不是播放器的问题，是源站只剩 4 个台
实测（2027-01-01 07:58，直连面板）：
- `player_api.php` 查明该账号**总共 13 个台**（全部 cat 2）。
- 逐个拉流验证：
  - **能出流 4 台**：85 惊艳 / 86 潘朵拉完美 / 87 香蕉 / 117 香蕉台 HD
    （裸 TS 实测 1.4~2.0 MB/s 连续，分段拉 6 秒不中断）
  - **源站 403 共 9 台**：松视1/2/3（88/89/90）、bluehustler(91)、hustler(92)、
    private(93)、vividred(94)、vividtouch(95)、vividtv(96)
  - 对照：不存在的 id 返回 **406**，这 9 个返回 **403** —— 台还在、但不给这个账号播（上游停播/不在套餐）。
- 另测出关键点：**该面板的 m3u8 端点会随机 403**（同一时刻 85.m3u8 → 403，85.ts → 200）。
  真机日志里「403 → 断流 → 重签 → 又 403」的循环就是它。
- 改法：摘掉 9 个死台（不摆空台），4 个活台**全部改裸 MPEG-TS 直连**（首选 `.ts`，
  备源同面板裸 id），标签 `裸流 (MPEG-TS)` / `备源 · 同面板裸流`（备源不进起播探活队）。
- 清单 v230 → **v232**（内置）。线上 zakatv-src 仍 v230，但内置 232 更新，装包即生效。

### 版本
- `project.yml` 1.10.130/181 → **1.10.131/182**。
- 编译：GitHub Actions `build-ipa.yml` / `build-intel.yml`，sha `bc1dc44`。

### 没做的 / 待验
- 真机未验（本机无 iPad）：封面墙两列的实际观感、成人台 4 个台长时间播放是否还顿挫，
  要用户装完看。
- 松视 1/2/3 等 9 个台的替代源：公开 IPTV 列表里搜过（kimwang1978 / ssili126 / YueChan），
  没有这三个台的可用源；搜索接口被挡。要补台得再单独找源。

---

## 2027-01-01 09:4x · 184 · 全站严格自检（判据重做）+ 115 播不了的链路修

### 用户报
1. 「成人A片区女优和 8 大系列通过 115 播的都播不了」
2. 「台湾成人台 95% 的台全播不出来 + 播一播就卡住」
3. 「所有区所有台严格自检 + 修复」

### 自检判据重做（这是上一版误判的根子）
183 的 `audit_all.py` 只判 `ffmpeg -frames:v 3` 退 0 就算「能播」——**宣传图/静态占位图也能过**。
新脚本 `audit2.py`：一次调用真播 9 秒、`fps=1/3` 取 **3 帧**，
- 3 帧两种以上 = 画面在动 → `ok`
- 3 帧完全相同 = 静态图/占位 → `static`
- 取不到帧 → 按 HTTP 码分 `dead / noframe / auth / unreach`
并且**按 host 排队**（面板普遍限并发；上一版 10 线程打同一面板，
同一台源一会儿 9.5MB/10s、一会儿 2KB/10s，数据全废）。

结果（315 条直播源，716 秒）：**ok 260 / dead 35 / static 4 / noframe 8 / unreach 11 / auth 1 / oneframe 1**。

### 台湾成人台：那 5 台根本不是频道
「独立源站 #2」`47.242.63.189:2203/1234.php?id=xx&s=9` 实测是 **302 → 广告聚合页**，
最终流抽帧出来是「APP 下载二维码 / 电视直播扫码」宣传图（Vision 逐张确认）。
183 把它当「补到 9 台全实播」，实际 9 台里 5 台是广告位 —— 用户说的「95% 播不出来」就是它。
处理：5 台全摘 + 惊艳/香蕉 的 2 条同源备源一起摘；台湾成人台留 **4 台**（85/86/87/117，裸 TS 实测 0.96~1.23MB/s）。

### 115 播不了：链路本身是通的，卡在中继取片那一段
本机 2027-01-01 01:2x 逐段实测（同一套内置登录态）：
`webapi/files/video` 200（video_url 正常）→ master 200/596 字节 →
子清单 200/31053 字节（162 片）→ 首片 200/**3770340 字节 · H.264 1920×1080**。
所以不是登录态过期、也不是源站挂了，问题在 App 侧取片的方式：

1. **115 分片走的是 `serveCloudFile`**（每片新开一条 URLSession、下完才回内核、无缓存无预取）。
   mpv 对同一片会重复请求（analyze / 重连 / 回退），每重复一次再下 3.7MB；
   而内核要下一片时才去取，取片那几秒没有字节进来 → 缓冲一空就 reconnect。
   **改成走 `serveSegment`**：内存缓存 + 命中后立刻预取后两片 + 403 退避（直播分片一直靠它跑得稳）。
2. **115 分片签名会过期/换边缘，老地址一律 403**。以前只回 502 让内核拿同一条老地址重试 3 次，
   然后判死跳下一部 —— 就是「播到一半自己跳了」。新增 `refreshCloudSegMap` / `retryCloudSeg`：
   403 时中继重走 master→子清单拿一批新签名，再取一次。
3. **单片 4K 名单停用**（`C115.want4K` 只认设置里的总开关）。
   183 日志里播不出来的 115 片全是「这部片指定 4K 档」那几条：4K 分片单张 8~10MB，
   内核串行取片，iPad 上取一片好几秒 → 缓冲空 → reconnect。默认一律 1080（单张 2~4MB）。
4. 新增「起播预热首两片」：清单交给内核后立刻替它抢第 1、2 片；命中缓存时第一片几乎零等待。
5. 新增一行诊断：`115 清单交给内核 · N 字节 · M 片 · 头 #EXTM3U / #EXT-X-VERSION…`
   —— 下次内核再说「unrecognized file format」，这一行就能定案它到底收到了什么。

### 清单 v235
- 摘 48 条源（dead 35 + static 4 + 假源站 7 + 空台 2 条），删 11 个台
  （其中 3 个 taiwan_yt 台本来就是空源：三立新闻网 / 中天娱乐 / Vidol TV）
- 总台数 5629 → **5618**
- 台湾成人台 9 → **4**（全是实测能出画面的）

### 版本
`project.yml` 1.10.132/183 → **1.10.133/184**

### 没做的 / 待验
- 真机未验（本机无 iPad）：115 起播/连播、台湾成人台 4 台连播 10 分钟、本地导入点开
- 台湾成人台要找真源补台：公开 IPTV 列表里没有这几个台，得再单独找
- 4K：要 4K 得在设置里手动打开「走 4K 档」，默认 1080

### 同一版还改了封面（用户「尺寸封面错误，弄了几十版全是残次品」）
- **A 区 3102 张封面全部统一到 620×1060**（跟两列格子同比例）：
  - 936 张横版 `dmm_*`（800×538，是 DVD 商品图/盒装展开图）→ 取右侧 55% 主体重新构成竖版封面卡，
    原图完整不裁、同图模糊底补边；
  - 733 张 720×814 / 620×840（上一版的「成品卡」）→ 同一套规则重排；
  - 14 张零散尺寸 → 同上。
  - 原图备份：`covers_a_wide_backup.tar.gz` / `covers_a_mid_backup.tar.gz`（沙箱内，未进仓库）
- 为什么以前「一直觉得尺寸不对」：同一个区里 4 种比例（0.585 / 0.885 / 1.49 / 0.74），
  格子是固定的竖格，横图进去必然变成「中间一条横图 + 上下糊成一片」。
  现在 A 区每张都是同一尺寸，格子怎么摆都齐。
- 构建期 `tools/normalize_covers.py` 对 `vmg_a*` 区是 **return None（跳过）**，
  不会把刚统一的 620×1060 又改回去；`vmg_b*`/`ltx*`/`cn_4k` 仍按各自区的规格统一（区内一致）。

### 分区把关门槛（不是放松，是跟着真台数走）
- `scripts/check_playlist.py`：`adult 7 → 4`（那 5 台是广告流已摘）、`cctv 25 → 24`
  （CCTV-4K 超高清唯一源 404 已摘）。清单 v235 本地跑过：34 区 5618 台，字段齐全，放行。

### 版本
`project.yml` → **1.10.133 / 184**；构建 sha `e413e4d`。
