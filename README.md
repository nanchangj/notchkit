# NotchKit · 留海板

> 一个 macOS 刘海效率套件：行情 / 宏观日历与核心影响 / AI 新闻 / AI 学习 / 番茄钟 / 双智能体协作工位。
>
> 开源仓库里同时包含两个 App：**留海板（NotchStats）** 与 **刘海休眠（NotchSleep）**。目前同仓维护，后续会抽出公共的 `NotchKitCore`。

![留海板工位](docs/screenshots/workstation.png)

![宏观日历与核心影响](docs/screenshots/macro.png)

## 这是什么

**留海板** 是一个常驻 macOS 刘海的小面板：鼠标移到屏幕顶部中间，向下弹出；触控板二指左右轻滑切页。它不占 Dock，不做遥测，所有数据直接来自公开行情/新闻/宏观页面。

**刘海休眠** 是同一个仓库里的轻量工具：鼠标移到刘海 → 弹出「要休眠吗？」→ 点「休眠」→ Mac 立即睡眠。

## 功能

### 1. 系统
顶栏今日概览（学习 / 番茄 / 下一项宏观）+ 小新工作进度条 + BTC 小卡 + CPU / 内存 / 网速 / 电量 / 磁盘 + 月历 + 熄屏/休眠。

### 2. 行情
「留海板指数」+ BTC / ETH / BNB / SOL / XRP / DOGE + 国际现货黄金 XAU/USD；分时小曲线、24h 涨跌、区间高低；指数综合 6 币等权、上涨广度、BTC 短线、黄金反向。

### 3. AI 新闻 + 宏观
- AI 新闻聚合 11 个公开源：OpenAI / Claude / Google DeepMind / NVIDIA / Lex Fridman / All-In / Hard Fork / Latent Space / TechCrunch / The Verge；
- 五个 tab：全部 / 大厂 / 人物 / 硅谷 / 宏观；
- **宏观日历**：CPI、失业率、核心 PCE、GDP、10Y 美债、美元指数；未来 7 天事件 + 接下来事件倒计时；
- **核心影响**：按 CPI/失业率/PCE/GDP/10Y/DXY + 非农/FOMC 的偏空/偏多/中性自动汇总，给出“对 BTC/ETH/SOL/黄金”和“美元/美债”的方向、压制项、支撑项；
- **逐个指标解释**：每个指标下面一行“→ 影响”，说清高于/低于预期对 BTC/ETH/SOL/黄金意味着什么；
- **相对强弱**：BTC / ETH / SOL / 黄金行情条 + `ETH/BTC`、`SOL/BTC` 比值与 24h 相对涨跌；
- 非农、FOMC 到点自动弹窗；CPI、失业率也接入自动弹窗；
- 所有宏观/行情判断都只是数据解读，**不构成投资建议**。

### 4. AI 学习
AI 日报、20 篇内置文章、60 道小测、4 周路线、收藏、错题本、间隔复习（1/3/7/14 天）、每日 09:00 自动弹窗。

### 5. 专注
番茄钟（25+5 / 50+10）+ 下次非农 / FOMC / 自定义倒计时。

### 6. 常用指令
一键复制 Codex、`notch-progress`、`agent-handoff`、构建/安装命令。

### 7. 协作工位
两个矢量小人在工位显示 DSH / Codex 状态，右上角各带 logo，底部各自 TOK、顶部合计；「工位」看共享任务与交接气泡，「会话」同步 DSH 会话。依赖本地 DSH / Codex 环境；不装也不影响前面 6 页。

## 安装

### 环境
- macOS 13 或更新
- Xcode Command Line Tools：`xcode-select --install`
- Swift / `swiftc`（随 Xcode CLT 提供）
- 无第三方依赖、无需 API key

### 构建并安装

```bash
git clone https://github.com/<your-account>/notchkit.git ~/notchkit
cd ~/notchkit
./tools/install-app
```

`tools/install-app` 会：
1. 编译 `NotchStats/main.swift`；
2. 同步 `NotchStats/Resources`（logo、启动音效）；
3. ad-hoc 签名；
4. 原子替换 `~/Applications/留海板.app` 并打开。

刘海休眠：

```bash
./tools/install-notchsleep
```

> 仓库默认按 `~/notchkit` 路径配置；如果你克隆到别处，`tools/install-app` 会把实际路径写入 `~/.notchkit/project-root`，也可以在启动时设置 `NOTCHKIT_ROOT`。
>
> 没有 Apple Developer ID，因此是 ad-hoc 签名；换机器/首次运行若被 Gatekeeper 拦，右键 App → 打开，或到「系统设置 → 隐私与安全性」放行。图标、DeepSeek / OpenAI 商标仅用于标识对应工具，版权归各自公司。

## 使用

- 鼠标移到屏幕顶部中间 → 面板向下滑出；
- 触控板二指左右轻滑切页；也可以点标题旁的页码点；
- 面板里的内容可竖向滚动；滑到边界会停住；
- 菜单栏图标：反转滑动方向、测试自动弹窗、退出等。

更细的使用说明见 [docs/留海板使用说明书.md](docs/留海板使用说明书.md)；完整功能清单见 [docs/功能说明.md](docs/功能说明.md)。

## 数据来源与边界

| 数据 | 来源 | 说明 |
|---|---|---|
| 加密行情 | Binance 公共行情 | 无 API key |
| 黄金 | xaus.com 公开页面 | 5 分钟走势 |
| 非农 | FXStreet NFP 页面 | 数据引用 BLS；BLS 官网直连 403 |
| CPI / 失业率 / PCE / GDP / 10Y / DXY | Trading Economics 公开页面 | 每 5 分钟刷新 |
| FOMC | Federal Reserve 官网 | press RSS + 日历页 |
| AI 新闻 | 各官方 RSS / 公开源 | 11 个源 |
| 学习内容 | 内置 | 不联网也可用 |

这些页面是公开网页解析，可能因改版/限流失败；失败时显示 `—`，不编造数据。PCE / GDP 的“下次公布时间”目前页面未提供，所以只显示实际值；CPI / 失业率 / 非农 / FOMC 有到点提醒。

## 隐私

- 无遥测、无账号、无云端同步；
- 行情/新闻/宏观请求直接发往上述公开源；
- 所有学习记录、收藏、错题、设置都存在本机；
- 双智能体页面会读取本机 `~/.dsh`、`~/.codex`、`.coordination/`、`.notchstats/` 等本地文件；这些数据不上传；
- 仓库**不包含**任何 API key、个人会话、协作队列或本机备份；请勿把 `~/.codex`、`.env`、`HANDOFF.md` 等个人文件提交进仓库。

## 仓库结构

```
NotchStats/
  main.swift              # 留海板主程序（AppKit，单文件）
  Resources/              # logo、启动音效
  NotchStats.app/         # Info.plist（构建后生成/忽略二进制）
NotchSleep/
  main.swift              # 刘海休眠
  NotchSleep.app/
tools/
  install-app             # 构建 + 签名 + 安装留海板
  install-notchsleep      # 构建 + 安装刘海休眠
  agent-bridge            # DSH ↔ Codex 本地任务队列（可选）
  notch-progress          # 小新进度 / 完成叮（可选）
  agent-handoff           # HANDOFF 记录（可选）
  start-codex.command     # 双智能体启动脚本（可选）
docs/
  screenshots/            # README 截图
  留海板使用说明书.md
  功能说明.md
```

## 技术说明

- 纯 AppKit / Swift，单文件 `main.swift`，无第三方依赖；
- 面板是 `.statusBar` 层级的无边框 `NSPanel`，跟随鼠标/刘海显示；
- 触控板横向滑动由本地 + 全局 `NSEvent` 监听 + 0.25–0.35s 冷却实现；
- 宏观/新闻/学习定时器只在页面可见时运行；行情数据刷新可配置；
- `agent-bridge` 用 `fcntl` 文件锁 + 原子写入，任务队列只在本地。

## 已知限制 / Roadmap

- [ ] 签名/公证发布（DMG / Homebrew）；
- [ ] 抽取 `NotchKitCore`，把留海板与刘海休眠合成一个入口；
- [ ] 宏观事件反应库（实际值 vs 预期 → BTC/ETH/SOL/黄金 1h/24h 反应）；
- [ ] BTC 市占率 / 总市值 / 稳定币 + 风险偏好评分；
- [ ] “派给 Codex”自动协作（自动领取、完成回推、DSH 验收、任务模板、Token 预算）；
- [ ] 自动化测试 / CI；
- [ ] 更多界面语言（当前中文）。

## 参与

欢迎 Issue / PR。开源初期，优先修真实使用问题（数据源失效、布局、权限、安装失败），大功能先开 Issue 讨论。

- 提交前请确认没有把个人路径、API key、本地队列/备份带进提交；
- 代码风格保持单文件 AppKit 的简单直接；不要引入不必要的依赖；
- 说明你的 macOS 版本、芯片、复现步骤和截图。

## License

[MIT](LICENSE)。第三方数据源、DeepSeek / OpenAI 商标与音效素材不在 MIT 覆盖范围内，使用前请自行确认条款；如权利人要求，会移除对应素材。
