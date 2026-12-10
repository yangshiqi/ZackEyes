# ARCHITECTURE.md

## 项目定位

ZackEyes 是 macOS 原生应用，将 MacBook 刘海（Dynamic Island）区域变为 AI 编码代理的实时控制面板。**自 v0.3.0 起同时支持 Claude Code 和 OpenAI Codex CLI**，两边会话并存于同一刘海面板。

## 组件架构

```
Claude Code  ──┐                                     ┌──> SocketServer
               ├── ~/.zackeyes/bin/bridge ───────────┤    (single socket /tmp/zackeyes.sock)
Codex CLI    ──┘     --event X --agent {claude|codex}     │
                     SAME BINARY, agent flag              ▼
                                                    SessionStore
                                                    (sessions tagged with agent)
                                                          │
                                                          ▼
                                                    NotchPanel UI
                                                    (AgentBadge per card)
```

三个组件，通过 Unix Domain Socket 连接：

| 组件 | 位置 | 职责 | 禁止 |
|------|------|------|------|
| **Bridge CLI** | `Bridge/` → 嵌入 `ZackEyes.app/Contents/Helpers/bridge` | 被 Claude Code 和 Codex CLI hook 调用，解析 `--event` + `--agent`，转发事件到主 App，返回权限决策；socket 不可达时把白名单生命周期事件落盘 ~/.zackeyes/pending/ 供启动补播（#89） | 不含 UI 逻辑，不直接读写用户配置文件 |
| **Main App** | `ZackEyes/` | Socket 监听、会话状态管理、NotchPanel UI、Hook 自动安装（Claude + Codex 各一套）、Codex jsonl 实时 tailer | 不直接与 agent 进程交互（全部通过 Bridge / jsonl tail） |
| **Launcher Script** | `~/.zackeyes/bin/bridge`（shell 脚本） | 定位 .app 路径，exec 到真实 Bridge 二进制。查找顺序：`~/.zackeyes/.app-path` → 常见安装路径 → Spotlight bundle id；找不到时静默 `exit 0` | 不含业务逻辑，只做路径查找和 exec；失败不写 stdout/stderr |

**依赖方向**: Agent → Bridge → Main App（单向）。Main App 不主动连接 Bridge，但会**单向反向读** Codex 的 session jsonl（通过 SessionScanner 启动扫描 + CodexJsonlTailer kqueue 实时监听）。

## 双 agent 兼容点速查

| 主题 | Claude | Codex |
|------|--------|-------|
| Hook 配置文件 | `~/.claude/settings.json`（`HookInstaller`） | `~/.codex/hooks.json`（`CodexHookInstaller`） |
| 启用 hooks 的额外 flag | 无（CC 默认） | `[features].hooks` 在 codex `default_enabled: true`，所以**我们也不碰 `config.toml`** |
| 支持的事件 | 15 个：基础 8 个 + compact/subagent lifecycle + PostToolUseFailure / StopFailure / PostModelSwitch；另有 `StatusLine` | 12 个：基础 6 个 + SessionEnd / Interrupt / compact / subagent lifecycle；无 StatusLine |
| 5h/7d 配额数据源 | StatusLine hook 的 `rate_limits.{five_hour,seven_day}` | rollout jsonl 的 `event_msg.token_count.rate_limits.{primary,secondary}`（UsageTracker 周期扫描） |
| Permission 响应 JSON 形状 | `{hookSpecificOutput:{decision:{behavior,message}}}` | 同上（codex 文档形状完全一致，**Bridge 输出不需翻译**） |
| AskUserQuestion | 支持（PreToolUse 阻塞） | 原生 user-input 请求属于 App Server；现有 hook 观察路径未接入（见 #250） |
| 进程探测（liveness sweep） | `TerminalLocator.runningClaudeCwds()` 走 `ps`/`lsof` | 暂无 `runningCodexCwds()`，改用 `lastActiveAt` 时间剪枝（15 min 阈值） |
| 无 hook 兜底发现 | 启动扫描 + 60s 周期重扫（SessionScanner，#83） | CodexJsonlTailer kqueue 实时 + 30s rediscovery |
| Detected session 启动扫描窗口 | 8h | 30 min（codex 一次 invocation = 一个 rollout，关掉就死） |
| 已运行 agent 的实时回退 | hook 自动接入 | hook 缓存的限制 → `CodexJsonlTailer` 监 `event_msg.task_started` / `event_msg.task_complete` 兜底 |

## 核心数据流

### Codex 套餐耗尽后的额外额度

`UsageTracker` 从所选最新 rollout 的最新账号级 `rate_limits` 读取 `credits.has_credits / unlimited / balance`，以 Decimal 保存原始额度数值，不折算美元或推断赠送/购买来源。仅账号级窗口耗尽、余额可用且没有明确服务端限流时切换为额外额度模式；模型级限制不被余额覆盖。余额与套餐重置时间来自同一条账号级观测；后续模型级读数不抹掉该账号状态，也不从其他 rollout 借用余额。实际限流状态仍服从最后一条读数。余额新鲜度采用 token_count 自身时间戳（15 分钟），不使用文件 mtime 续期；最新读数缺失时清除，余额不写入用量缓存。物理/模拟刘海及菜单栏在现有 Codex 位置切换余额与使用状态，不新增行或卡片，恢复套餐/余额耗尽/数据过期后回到原有额度展示。

### 本地用量账本（#263）

`UsageLedgerParser` 从 Claude/Codex transcript 提取计数、项目/模型/工具名称及时间区间，不保留 prompt、回复、工具参数、完整路径或原始 session/message id；标识在进入持久化 DTO 前做 SHA256。Claude 完整 usage 按消息身份及源时间去重，旧副本/部分 usage 不覆盖新统计；Codex 按分页引用隔离累计计数。父页与续页各自保留共享观测供差分，日报按观测身份去重可计费增量。重置计数开启新累计段。

`CodexUsageHistory` 在既有扫描中解析分页 `session_meta.history_base`：用合法 UUID 的文件索引定位父页，在 `end_byte_offset` 固定边界前读取计数，空中间页沿引用向上查找；只读普通非链接文件，深度/循环检查及 8 MiB 读取预算防止无界遍历。索引每轮归档导入只建一次。实时刷新同一时刻只允许一个扫描任务，先发布有界尾读得到的额度状态，再完成每日汇总；每日 JSONL 按 UTF-8 字节分行，元信息只检查开头 1 MiB，避免大日志的逐字符扫描与重复冷启动解析。实时 Today 将解析出的历史计数作为初始基线，归档保存散列身份和非计费基线标记，绝不把继承累计值当作新消耗；父页缺失时只计可确认增量并提示不完整，依赖恢复后重试未变化的子页。累计计数单独允许到 1T，单次可计费增量仍限定 1B；异常大跳变先隔离，后续读数确认绝对基线后才能恢复差分，回落不伪造计数重置。

`UsageArchiveImporter` 分块读取 transcript；inode/device/mtime/size 指纹、前缀/提交边界哈希及持久化 parser state 支持断点续读，未变化文件重启后读取 0 字节正文。每批最多读取 256 KiB，单行上限 1 MiB，未完成尾行留在原偏移，超长行有界丢弃；初始身份元数据发现最多 32 行/约 2 MiB。pending tool 只保存哈希键且最多 256 个，超限保留近期调用并警告估算不完整。自动模式只保存目标日期观测、已有非空历史归档的修正和此前最后一个 Codex 累计基线；手动补历史会重绕曾跳过旧日期的来源。源日志从不修改。Codex 检查点带计数解析版本；升级回绕曾拒绝计数或包含分页引用的已追踪来源。其他旧来源直接升级检查点。导入续页前按继承顺序回读尚未确认来源的已追踪父页，即使父页检查点已升级，独立观测也能在旧版无归属计数退役前得到确认。归档会忽略已退役旧 ID 的重传。已归档历史通过观测失效重算补回；未解析父页的已追踪旧来源也能在后续维护中重试（最多每天一次全历史依赖重试），但不会自动导入未追踪的更早历史。基线标记、待确认跳变仅含数值/时间及散列身份，不保存原始引用或路径。

`UsageArchiveDatabase` actor 使用系统 SQLite3，私有 `~/.zackeyes/usage/archive-v1.sqlite`（目录 0700、主文件与 sidecar 0600），WAL/FULL、8 MiB 页面缓存。计数观测与来源 cursor/parser state 在同一事务提交；日期/session/区间索引支持按日查询，包括跨日工作/等待区间及同 timestamp 的全部 Codex 前驱。修订同时使旧/新日期及后继累计观测的日期失效，适用于所有时区归档。未知 schema、链接或公开权限文件拒绝写入。旧 `history-v1.jsonl` 保留不动，只有 Settings 显式导入时才分块迁移；旧 Collector/Store 保留作兼容测试，生产 service 不实例化其全历史缓存。

`UsageArchiveEngine` 单任务、后台优先级并在批次间让出/节流。应用运行时本地 03:00 后结算前一天，启动时补算；首个已提交 chunk 及后续至少间隔 30s 发布部分日统计，完整任务成功后才推进完成标记。初始自动范围是最近三个完整日，此后补齐漏掉日期并修正最近三日及已失效旧归档。60s 调度只检查完成元数据，不因打开 Settings、切换周期或已完成日的再次启动而扫描日志。时区/Calendar 隔离归档，切换时从磁盘计数重建匹配日期，不混合旧时区桶。手动导入旧账本/更早 transcript 可暂停、重启后续传；取消只保留已提交批次，可选导入失败不阻塞正常日结。

`UsageLedgerSummary` 保留区间合并、问题等待扣除、缺边界时的短活动间隙估算（最多 5 min，超过 30 min 不推断）及并发 agent-hours；按完整本地日处理午夜/DST。导入保留所有可用磁盘计数，但新建日汇总限定于可见的最近 90 日，避免异常早期时间戳触发无界补档。每日归档保留完整排行和缓存分子/分母，7/30/90 日合并后才截取前十及计算加权命中率。`UsageLedgerService`/Settings 通常只读取小归档；Usage 页的 `Include cached reads` 开关默认开启，选择通过 UserDefaults 持久化，统一控制总量、agent 分项、每日图表和项目/模型排行，命中率与活动时长不变。日归档保留每日/项目/模型的缓存读取分项；旧归档首次按含缓存口径查询时，从 SQLite 已持久化观测一次性补齐并保存，不重扫 transcript。统计截至昨天，今天明确未结算，现有 live Today/quota 不变。刷新发布使用独立序号和生命周期 generation 隔离过期回调。数据不经 Bridge、quota cache、journal、通知或模型网络。SSH 用量由远端 transcript 中的计数记录提供，demo 会话不参与统计。

### Demo 会话展示（#262）

`DemoSessionController` 拥有独立的内存 `SessionStore`，每 6 秒轮换四个 Claude/Codex 示例项目，展示 working / needs-you / idle、工具、任务、模型/effort、context 和示例费用。样本来源为 `.demo`，不经 Bridge 或 AppDelegate 事件路由，不进入真实会话、通知、日志或用量缓存。

`NotchViewModel.sessionStore` 仍是 AppDelegate 接收 socket、扫描器和 tailer 数据的真实 store；`presentationStore` 在 Demo 开启时选择样本 store。两种刘海、列表分组、状态文字和面板展示判定读取 presentationStore；菜单栏监听 view model 转发的变化，避免订阅停留在旧数据源。全局额度继续使用账户数据，横幅与每张卡片、compact pill 明确显示 DEMO。

共享菜单的 `Demo mode` 和新进程的 `--demo` 可启动演示；横幅 `Exit demo` 或菜单可退出。状态不持久化。真实 pending / waiting / error 阻止启动，并在运行中自动退出演示，展开真实待处理内容。退出取消循环任务、丢弃样本并重新应用当前可见性设置；旧回调通过取消状态和 generation 校验不能恢复已退出的样本。

操作按实际 store 成员及 `.demo` 来源分流；示例授权/问答只修改样本请求。示例卡片的终端动作在进入进程查找、AppleScript、OSC 标题写入之前返回。真实 ingestion 和配额后台更新一直继续，退出后显示最新真实状态。真实待处理内容存在时，Demo 菜单项同时清除 action/target，以免 AppKit 的自动验证重新启用入口。

### 权限审批流（双向，同步）

```
Claude Code 触发 PermissionRequest hook
  → shell 执行 ~/.zackeyes/bin/bridge --event PermissionRequest
    → bridge 从 stdin 读取 JSON（tool_name, tool_input 等）
    → bridge 连接 /tmp/zackeyes.sock
    → bridge 发送事件 JSON + \n
    → SocketServer 接收，更新 SessionStore 状态为 "waiting"
    → NotchPanel 自动展开，显示审批 UI
    → 用户点击 Allow / Deny
    → SocketServer 通过同一 socket 连接发送响应 JSON
    → bridge 读取响应，输出到 stdout
    → bridge exit(0)
  → Claude Code 解析 stdout JSON，执行或跳过工具调用
```

### 状态更新流（单向，fire-and-forget）

```
Claude Code 触发 SessionStart/PreToolUse/PostToolUse/Stop hook
  → bridge 从 stdin 读取 JSON
  → bridge 连接 socket，发送事件，立即断开
  → bridge exit(0)
  → SocketServer 更新 SessionStore
  → NotchPanel 响应式更新 UI
```

### AskUserQuestion 作答流（双向，同步，#260 opt-in）

```
Claude Code 触发 PreToolUse hook (tool_name="AskUserQuestion")
  → bridge --event PreToolUse 阻塞 600s 等响应（其他 PreToolUse 仍 fire-and-forget）
    → SocketServer 持 fd（沿用 PermissionRequest 的 fd-hold 模式）
    → AppDelegate 查 answerQuestionsFromNotch 开关（默认 OFF）
      → OFF: 立刻 responder(.deferToTerminal) → CC 渲染终端 UI；
             弹窗保持 notice-only + "answer in terminal" CTA（#260 前的行为）
      → ON 且题目/选项完整且无歧义: SessionStore 标 pending（live bridge，answerableFromNotch=true）
             + 启动 120s 超时计时
      → 不支持的题目（预览/未知内容字段、缺选项、重复题目/标签、多选标签含逗号）: 立刻回到终端
    → NotchExpandedView 渲染 AskUQAnswerBlock：每题选项（单选 radio / 多选 checkbox）
      + Submit + "Answer in terminal" 逃生口
    → 用户 Submit → submitAskUQAnswer 调 responder(.preToolUse(askUQAnswers))
      → bridge stdout = JSON → CC 消费 updatedInput.answers，跳过终端 UI
    → 用户点 "Answer in terminal" / 120s 超时无应答 → responder(.deferToTerminal)
      → bridge 看到 EOF，静默 exit 0 → CC 渲染终端 UI
    → app 崩 / socket 断开 → poll 检测 EOF，静默 exit 0 → CC 渲染终端 UI
      （无断开信号时以 600s 为上限）
```

`BridgeEvent.requiresBlockingResponse` 把"哪些 hook 走阻塞"集中起来：当前 `PermissionRequest` + `PreToolUse(AskUserQuestion)`。AskUQ 的 `answers` 形状由 spike 验证（2026-04-25）：单选 `{"<question>": "<label>"}`，多选 `{"<question>": "<label1>, <label2>"}` 单字符串逗号分隔。

⚠️ **PreToolUse 路径独占 AskUQ**。伴随的 `PermissionRequest(AskUserQuestion)` 保持 fire-and-forget，AppDelegate 丢弃该观察事件，不发送 allow，以免提前结束原生问答。

提交必须覆盖每道题并验证全部选项，不能丢弃无效选项后提交部分回答。失败提交先释放 Bridge，再跳转终端。回合结束/失败、新 prompt、会话重建/结束和问答完成的清理路径都会释放问答 responder 并取消倒计时；无关权限请求保留原有独立队列行为。SwiftUI 选择状态按请求 ID 隔离，题目和说明完整显示于滚动面板。

问答完成先精确匹配 `tool_use_id`，再考虑 notice 兜底；缺 ID 时不清理仍阻塞的刘海问题，避免前一题完成误释放下一题。题目仅接受 `question/header/options/multiSelect`、选项仅接受 `label/description`，包括官方 `options[].preview` 在内的额外内容字段一律转终端，避免隐去决策上下文后让用户提交。

### 失败流

```
bridge 连接 /tmp/zackeyes.sock 失败（App 未运行）
  → bridge exit(0) 且不写 stdout
  → 白名单生命周期事件（SessionStart/End、Stop、UserPromptSubmit、Notification、compact/subagent）先落盘 ~/.zackeyes/pending/（200 个上限 / 24h 过期，写盘失败同样静默）
  → Claude Code 视为无 hook 偏好，回退到终端审批 / 正常继续
```

### Rate-limit 数据流

```
Claude Code 周期性触发 statusLine command（每隔几秒）
  → bridge --event StatusLine
    → bridge 读 stdin（含 .rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}）
    → bridge fire-and-forget 转发到 socket
    → bridge stdout 返回空（不污染 statusline）
  → SocketServer 路由到 AppDelegate.handleEvent
    → UsageTracker.updateFromHook(rateLimits:) 解析并保存
    → SwiftUI 视图响应式更新（进度条 + 剩余百分比 + reset 倒计时）
```

⚠️ 与其他 statusLine 工具冲突时，HookInstaller 会**保留对方的安装**，不强占。没有第三方 statusLine 时，可选的 `~/.zackeyes/bin/statusline-user` 可作为用户自定义显示脚本；ZackEyes mux 会把同一份 stdin 同时喂给后台 bridge 和该脚本，并只透出用户脚本的 stdout。

### Codex 额外重置公告（#287）

`CodexResetTracker` 独立于 `UsageTracker`：仅当本地 Codex 会话为 working/waiting 且设置允许时，最多每 5 分钟通过 `URLSession` 请求公开的 [CodexReset v1 JSON](https://codexreset.ai/developers/)；请求不携带会话、账户或认证信息。`CodexResetFeed` 只接受 schema v1、近期数据和链接到原始公开帖子的信息，分别处理 `scheduled` 与 `events`。有精确 `scheduled_for` 才展示本地时刻与倒计时；只有日期时不推断钟点。公告、公开报告的完成、重置卡与账户本身的 5h/7d `resets_at` 严格分离，不能据此宣称个人额度到账。

`UsageTracker` 在既有本地 rollout 扫描中额外提供账号级 `token_count.rate_limits` 原始读数及事件时间，供 `CodexResetTracker` 判断本机是否已提前恢复；不使用缓存读数、模型专属 scope 或跨会话合并后的显示值。最新读数须在 15 分钟内；两轴分别保留同一 rollout 最初观察到的计划时间至到期，后续 `resets_at` 修订不覆盖原定时间，用量仍按最新读数比较，某一 5h/7d 轴的剩余额度恢复至至少 95% 且增加至少 10 个百分点，原定 `resets_at` 尚余 60 秒以上、新 `resets_at` 不早于旧值，且新读数未报告限额，才作为提前恢复信号。单次尾读中已观察到的恢复也会保留到最新读数，避免两次轮询之间发生恢复后被后续用量覆盖。首次读取截断的 1 MiB 尾部只建立基线，仅采信建立基线后发生的恢复，不会因重复轮询而采信旧片段；尾部原定时间与既有内存基线冲突时也忽略历史推断，改用内存计划比较最新读数。只持久化最近一次恢复的时间；自动重置公告发布时间不晚于该时刻时收起并抑制重复通知，后发公告及 banked reset 不受影响。缺少可靠的恢复前后读数时沿用公告源的既有逻辑；不把剩余 100% 本身当成已发生重置。

公告卡片的标题将时间/状态与类型同行展示（`Extra Codex reset - …`），右侧保留原帖链接；正文显示数据源原文 `summary`，固定最多两行并省略溢出，悬停展开完整原文（长文可滚动）；悬停使用 activeAlways 跟踪与不可成为 key/main 的非激活子面板，不抢终端焦点；真刘海和模拟岛的悬停/外部点击判断包含原文子面板，避免移入全文区时自动收起。卡片预览和高度测量限于开头 4 KiB，全文按 UTF-8 边界分块懒加载排版，保留全部原文，发布时间继续按客户端本地时区显示。原文缺失时明确标注，不用推测的时间或适用范围替代；计划公告仅复用相同原帖 URL 的原文。

最新公告由 `NotchViewModel` 发布，在共享的 `NotchExpandedView` 中显示，因此真刘海、模拟岛和菜单栏 fallback 使用同一卡片；Demo 不显示。系统通知另有独立开关（默认开），按原始 URL + 阶段去重并持久化最近 100 条；点击打开原帖。公告源不可用时保留短期新鲜的公告，过期后清除；关闭公告开关立刻清除且停止联网。

### Simulated Notch 状态机

```
                    hover intent (250ms dwell)
        compact ─────────────────────────────────► full
          ▲                                          │
          │                              mouse leave (350ms grace)
          │                                          │
          │           tap (alternative)              │
          └──────────────────────────────────────────┘
```

> ⚠️ **两个刘海面各有独立状态机，"面板打开了"必须两边都接**（#77 踩过）。
> `NotchWindowController`（真刘海）驱动 `viewModel.panelState`（`.compact`/`.expanded`），
> `SimulatedNotchController`（模拟岛）驱动自己的 `mode`（`.compact`/`.full`），**互不写对方**。
> 因此订阅 `viewModel.$panelState` 来做"用户正在看，刷新一下"只在**有刘海的 MacBook 上生效**，
> 在其它机型上永远不触发——而且不报错、不崩，只是那个特性静默半死。
> 两边统一暴露 `onDidExpand: (() -> Void)?`，AppDelegate 给它实际创建的那一个赋值；
> 新增任何"展开时刷新"的逻辑都必须走这个钩子，不要再挂 `panelState`。

`hoverWide` 是中间过渡态（保留代码以便未来按需使用）。当前主路径是 `compact ⇄ full`。
为避免上下排列的多屏幕跨屏误触，compact hover 使用共享的
`HoverIntentTracker`：鼠标在热区内稳定停留 250ms 才展开，8pt 以上的
持续移动会重置停留计时，离开热区则取消。真刘海和模拟刘海共用同一策略。

**可见性三态**（`#48`，存储于 `ConfigStore.notchVisibility`，缺省或解析失败时回退 `.always`）：

| 值 | 行为 |
|----|------|
| `.always`（默认） | Compact pill 始终在屏 |
| `.whenActive` | 仅当 ≥1 个会话存在时显示；最后一个会话结束时 AppDelegate 在 empty↔non-empty 边界（boundary-guard 防抖）调用 `applyVisibility(.whenActive)` 自动隐藏 |
| `.hidden` | 面板不可见，仅 hotkey / 菜单 / 事件唤起 |

`.whenActive`（及 `.hidden`）**不压制** `forceUiExpand`：PermissionRequest 和错误始终强制显示面板，避免用户失去对正在运行命令的审批入口。
Full 模式下：
- 高度按 session 数量 + 内容（prompt / reply / tool / tasks / errors / permission）启发式估算
- 内容变化时 debounced 120ms 重新计算高度并平滑动画
- 上限为 `screen.visibleFrame.height - 40`，超过则内部 ScrollView 滚动

### Pricing 数据流

```
PricingStore.start()
  → loadInitial(): max(version) of {bundled pricing.json, ~/.zackeyes/pricing-cache.json}
  → 24h Timer + 即刻一次: URLSession GET raw pricing.json
        → version 严格更新才 atomic 写缓存 + swap table；否则静默保持
消费方（后续 #84）: pricingStore.price(for: rawModelID) → ModelPrice?
```

## 模块职责

| 模块 | 文件 | 职责 |
|------|------|------|
**共享层**
| 模块 | 文件 | 职责 |
|------|------|------|
| `EventProtocol` | `Sources/Shared/EventProtocol.swift` | `BridgeEvent`（含 `rate_limits` / `lastAssistantMessage` / `bridgePpid` / `userPrompt` 透传）、`PermissionResponse`（`allow` / `deny` / `answer`）、`AnyCodable` |

**Bridge**
| 模块 | 文件 | 职责 |
|------|------|------|
| `SocketClient` | `Sources/BridgeLib/SocketClient.swift` | Unix Socket 客户端，`sendFireAndForget` / `sendAndWaitForResponse` |
| `PendingEventQueue` | `Sources/BridgeLib/PendingEventQueue.swift` | #89 写侧：socket 发送失败时白名单生命周期事件落盘 `<ms>-<pid>-<uuid>.json`；200 个上限裁剪最旧；一切失败静默（invariant #2） |
| `Bridge main` | `Sources/Bridge/main.swift` | CLI 入口。读 stdin、注入 `_bridge_event` + `_bridge_ppid`、按事件类型阻塞或非阻塞 |

**Socket / Session 核心**
| 模块 | 文件 | 职责 |
|------|------|------|
| `SocketServer` | `Sources/AppLib/Socket/SocketServer.swift` | 监听 `/tmp/zackeyes.sock`，`PermissionRequest` 连接保持到用户决策 / POLLHUP / 超时 |
| `SessionStore` (#40 subagent) | `Sources/AppLib/Session/SessionStore.swift` | **Claude subagent 生命周期**：`SubagentStart`/`SubagentStop` 实测**两边都带 `agent_id` + `agent_type`**（真实 payload 抓取确认，Stop 另带 `agent_transcript_path` / `last_assistant_message`），故配对是精确的而非位置猜测。`SessionInfo.activeSubagents: [ActiveSubagent]`，上限 `maxTrackedSubagents = 64`。**两个 case 都刻意不碰 `state` / `lastAssistantMessage` / tool 字段**——subagent 结束 ≠ 父会话结束；在这里 idle 掉卡片会让每次 Task 派发都显示成"会话已完成"，把 subagent 的 `last_assistant_message` 抄到父会话则会把子 agent 的话安在主 agent 头上（issue 的首要验收项）。**缺 `agent_id` 时整条忽略**：配不上 stop 的条目永远删不掉，宁可不计数也不要卡死的计数器。**泄漏兜底**：`UserPromptSubmit` 只清理过期条目，保留仍在运行的后台子代理；`SessionStart` 重建 `SessionInfo` 时清空。**Codex 同样按父 session_id + agent_id 配对**（#247）；显式带父线程的 spawned rollouts 不产生重复顶层卡片，独立 guardian/review 仍用 `subagentLabel`。**#79 描述富化**：`SubagentStart` 不带描述，但父会话自己那次工具调用是 `Agent`（注意不是 `Task`），`input` 含 `{description, prompt, subagent_type, model}`，而 `PreToolUse` 本来就把 `tool_input` 送到我们手上——所以描述是**零新增 I/O** 的。`PreToolUse(Agent)` 入队 `pendingSubagentCalls`，`SubagentStart` 按 `subagent_type` FIFO 认领。**为什么不按 id 关联**：`PreToolUse` 触发时 subagent 还不存在（没有 `agent_id`），当前描述队列尚未按新增的可选 `tool_use_id` 关联；按类型 FIFO 对单次派发是精确的（也正是描述真正会被渲染的场合），并行同类型 fan-out 最坏是把两个兄弟的描述对调，而那时徽章显示的是计数、描述只出现在 tooltip 里。队列在 `UserPromptSubmit` 清空——派发失败（被拒/报错）的描述若留着，会被后面无关的 subagent 认领并描述错工作。**刻意不做父子树**（issue 原要求）：实测 1052 个 subagent 里只有 32 个（~3%）是 depth 2、只有 19 个带 `parentAgentId`，而带父边的 `subagents/*.meta.json` 在 `SubagentStart` 触发时**尚未写出**（实测两次均为 False）——为 3% 的场景在热路径上加轮询重试，另外 97% 渲染出来和现在的平列表一模一样。 |
| `SessionStore` | `Sources/AppLib/Session/SessionStore.swift` | 按 `session_id` 索引的多 session 状态机，含 `aggregateState` / `primarySession` / 错误检测。`SessionInfo.agent: AgentKind` 标记每个 session 的 agent。`recordCodexTaskComplete(...)` 处理来自 jsonl tailer 的 turn 完成事件。**#76 端口归属**：`SessionInfo.listeningPorts` 由 `applyListeningPorts(_:)` 写入，扫描根 pid 由纯函数 `portScanRoots(_:)` 决定——**只认 hook 的 `_bridge_ppid`**（`claudePidFromHook == true`），与 liveness 同一道闸（CLAUDE.md 铁律 #7 / #217）：`activateDetectedSessions` 猜的那个同 cwd 兄弟进程可以用来跳终端，但不能用来认领端口，否则会把别人的 dev server 印在这张卡上。`applyListeningPorts` 会把**结果里缺席的 session 一并清空**（这一 tick 没测到就不能继续声称它开着端口），因此调用方在快照失败时必须整个跳过、不能传 `[:]`。 |
| `SessionScanner` | `Sources/AppLib/Session/SessionScanner.swift` | 扫描 `~/.claude/projects/*.jsonl` + `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` 导入既有会话。两个 agent **使用独立 recency 窗口**（claude 默认 8h，codex 默认 30 min）。Codex 路径按 UTC 日期裁剪只走候选日期子目录；#83 起每 60s 随 sweep 重扫 Claude transcript（claude-only、活性过滤、ps 失败跳过本轮、未变化跳过），hook 缺失时启动后新会话 ≤60s 可见 |
| `LivenessFilter` | `Sources/AppLib/Session/LivenessFilter.swift` | 纯函数：根据 `cwd` → 运行中 `claude` 进程 map 决定哪些 detected session 还活着。Codex session 直接 pass-through 不参与（暂无 `runningCodexCwds()`）。 |
| `CodexJsonlTailer` | `Sources/AppLib/Session/CodexJsonlTailer.swift` | kqueue 实时监控 `~/.codex/sessions/*/rollout-*.jsonl`，看到 `event_msg.task_started` 即标记 working，看到用户可见的 `event_msg.task_complete` 即触发通知（内部审批 / 空结果不响），看到 `event_msg.token_count.info` 即更新 popup 的 per-session context bar，看到 `event_msg.error`（usage-limit hit / API 错误，带 `message` + `codex_error_info`）即 `recordCodexError` 弹错误横幅 + 通知 + 强制展开。**Codex hooks 不投递 error 事件，jsonl 是唯一来源**，所以 error 路径对 `.live`（已挂 hook）session 也照样上报（不像 task_complete 对 `.live` 跳过）。**用于覆盖那些启动早于 hooks 安装的 codex TUI**——它们永远不会 fire hook，但会持续写 jsonl。 |
| `PendingEventReplayer` | `Sources/AppLib/Session/PendingEventReplayer.swift` | #89 读侧：启动时按时间序补播 pending 事件进 handleEvent（isReplayed 抑制过期通知），24h 过期丢弃，文件一律消费删除 |
| `TaskExtractor` | `Sources/AppLib/Session/TaskExtractor.swift` | 解析 Claude transcript 重建任务列表，按用户 prompt 边界重置（只显示当前 turn）。Codex transcript schema 不同，目前不重建 task 列表。 |

**配置**
| 模块 | 文件 | 职责 |
|------|------|------|
| `HotKeyConfig` | `Sources/AppLib/Config/HotKeyConfig.swift` | 快捷键配置模型 + `HotKeyModifiers` OptionSet（Carbon/NSEvent flag 互转、Codable 字符串数组、显示符号） |
| `ConfigStore` | `Sources/AppLib/Config/ConfigStore.swift` | 读写 `~/.zackeyes/config.json`，原子写入，解析失败回退默认值 |
| `TimeProgressMode` | `Sources/AppLib/Config/TimeProgressMode.swift` | 配额窗口时间进度展示模式：Off / Icon / Overlap，默认 Off |
| `ProgressMode` | `Sources/AppLib/Config/ProgressMode.swift` | 配额展示偏好：Used / Left，Left 可选左到右或右到左；同文件定义 Overlap 内部不透明度默认40%、10%档位归一化，以及边框不透明度；读取兼容预发布版旧配置值 |

**设置窗口**
| 模块 | 文件 | 职责 |
|------|------|------|
| `SettingsWindowController` | `Sources/AppLib/Settings/SettingsWindowController.swift` | 单例、非模态的标准 macOS 设置窗口；首次 `show()` 才创建 SettingsViewModel / 读取配置；重复打开聚焦既有窗口，不阻塞权限 socket；获得焦点时用 floating level 可靠置前，失焦后降到 normal 避免遮挡其它应用 |
| `SettingsViewModel` | `Sources/AppLib/Settings/SettingsViewModel.swift` | 统一加载/保存 `ConfigStore` 偏好并发送既有运行时通知；聚合 Hook Health |
| `SettingsRootView` | `Sources/AppLib/Settings/SettingsRootView.swift` | General / Appearance / Notifications / Integrations / Usage / About 六分区设置 UI；沿用 About 卡片的深色表面、activity 强调色和半透明描边；General 支持 Preferred quota source、Progress mode、Left 填充方向、Window elapsed、Overlap 透明度和 Today's consumption；首选 Agent 无配额数据时自动回退另一方 |

**Hook 安装**
| 模块 | 文件 | 职责 |
|------|------|------|
| `HookInstaller` | `Sources/AppLib/Hooks/HookInstaller.swift` | Claude 路径——静默安装/卸载 `~/.claude/settings.json` 的 `hooks` + `statusLine`，备份保护，附加合并，支持可选 `~/.zackeyes/bin/statusline-user` 显示扩展，所有变更含 `zackeyes` 标识 + `--agent claude` flag；重装为 no-op 时跳过备份与写入（幂等，防 backup 刷屏）；卸载亦先备份 + no-op 跳过（#46） |
| `CodexHookInstaller` | `Sources/AppLib/Hooks/CodexHookInstaller.swift` | Codex 路径——静默安装/卸载 `~/.codex/hooks.json` 的 12 个事件（#246 / #247 / #233）；SessionEnd/Interrupt 超时 3s，命令含 `--agent codex`。同样的备份 / 解析失败不动 / 用户内容保留契约。**不读不写 `~/.codex/config.toml`**（codex 默认开 hooks）；重装为 no-op 时跳过备份与写入（幂等，防 backup 刷屏）；卸载亦先备份 + no-op 跳过（#46） |
| `IntegrationUninstaller` | `Sources/AppLib/Hooks/IntegrationUninstaller.swift` | #46 完整卸载：只读 `preview()` 复用 installer 检测内核（与 `execute()` 不漂移）+ 尽力 `execute()`（双 `uninstallHooks()` + 清除 bridge/mux/.app-path/.statusline-original/pending）。保留第三方条目、config.json、pricing-cache.json、statusline-user；不碰 codex config.toml。 |
| `HookHealth` | `Sources/AppLib/Hooks/HookHealth.swift` | 只读健康检查（#38）：claude/codex hook 条目完整性、bridge launcher 可执行、launcher 解析是否指向当前 bundle、socket 存在性、statusLine 归属分类（direct/mux/userRenderer/thirdParty/absent/unreadable）。复用 installer 的事件表与条目识别，绝不写任何文件。 |
| `HookRepair` | `Sources/AppLib/Hooks/HookRepair.swift` | 共享修复入口 = deployLauncherScript + 双 installer 重装；AppDelegate 启动与 Hook Status 窗口 Repair 按钮共用。 |

**Notch UI（真刘海机型）**

架构直接参照两个事实标准的开源 Mac Dynamic Island 实现 —— 改这块代码前**必看**它们的对应文件：

- [boring.notch](https://github.com/TheBoredTeam/boring.notch)（`boringNotchApp.swift` / `components/Notch/BoringNotchWindow.swift` / `sizing/matters.swift` / `models/BoringViewModel.swift`）
- [DynamicIsland_Mac](https://github.com/NKR00711/DynamicIsland_Mac)（`DynamicIslandApp.swift` / `components/Notch/DynamicIslandWindow.swift` / `models/DynamicIslandViewModel.swift`）

两家的关键约定（我们已采纳，偏离必有理由）：

- **NSPanel styleMask**: `[.borderless, .nonactivatingPanel]`（实测：`.utilityWindow`/`.hudWindow` 会引入 title-bar inset，把内容往下挤，且无收益 —— `#64`）
- **level**: `CGShieldingWindowLevel()`，且**必须在 `isFloatingPanel = true` 之后设置**。`isFloatingPanel = true` 会把 level 打回 `.floating`（raw 3，**低于**菜单栏），导致面板渲染在刘海**下方**一条菜单栏的位置（`#64` 真机症状）。`.mainMenu + 3` 在没有 SkyLight NotchSpace 注入时无法盖住菜单栏；`SimulatedNotchPanel` 与真刘海 `NotchPanel` 现在统一用 `CGShieldingWindowLevel()`。
- **constrainFrameRect override**: 两个 panel 都覆写 `constrainFrameRect` 返回原 frame —— 否则 AppKit 会把顶边贴菜单栏上方的窗口往下推。
- **窗口尺寸固定**: 一次性设为 expanded 尺寸，此后不 resize；SwiftUI 内部按 `panelState` 切换 compact pill / 完整面板
- **定位公式**: `y = screen.frame.maxY - window.height`（窗口顶边贴屏幕顶）
- **Notch 探测**: `screen.safeAreaInsets.top > 0` + `notchWidth = frame.width - auxiliaryTopLeftArea.width - auxiliaryTopRightArea.width + 4`
- **屏幕选择**（`#64`）: 真刘海路径的判定与锚定用 `NSScreen.hasAnyNotch` / `NSScreen.withNotch`（"任一连接屏有刘海"），**不是** `NSScreen.main?.hasNotch`——`NSScreen.main` 跟随键盘焦点，外接显示器有 key window 时会指向无刘海的外接屏，导致真刘海机误走 simulated 路径或把面板锚到外接屏。`NotchWindowController.notchScreen()` 仅返回刘海屏（无则 nil），合盖/clamshell 下不再把 0 高度隐形面板贴到外接屏。
- **NotchShape**（`#64`）: 平顶 + 顶部外角向屏幕边缘外扩 + 圆底的灵动岛轮廓（照搬 DynamicNotchKit / boring.notch），真刘海与模拟刘海共用（模拟侧用 `init(cornerRadius:)` 退化成纯圆底，保持原样）。紧凑态用中间留 `notchSize.width` 空档、两侧放 5h/7d chips 的方式贴住物理刘海。

| 模块 | 文件 | 职责 |
|------|------|------|
| `NotchPanel` | `Sources/AppLib/Notch/NotchPanel.swift` | NSPanel 子类，刘海区域覆盖层 |
| `NotchWindowController` | `Sources/AppLib/Notch/NotchWindowController.swift` | 位置锚定、状态切换、鼠标追踪（固定窗口，不帧动画） |
| `NotchViewModel` | `Sources/AppLib/Notch/NotchViewModel.swift` | 桥接 `SessionStore` → SwiftUI；转发嵌套 `objectWillChange` |
| `NotchCompactView` | `Sources/AppLib/Notch/NotchCompactView.swift` | 折叠 / 紧凑状态视图；固定宽状态位按错误（红）→待用户（黄）→工作/空闲排序，多项注意事件显示数量；配额百分比保持无后缀的紧凑形式 |
| `NotchExpandedView` | `Sources/AppLib/Notch/NotchExpandedView.swift` | 完整 popover：按 Needs You / Running / Recent 分组（有其它分组时 Recent 默认折叠，仅剩 Recent 时自动展开）；会话卡片以项目名为主身份、Buddy 为辅助，同名可见项目追加短 session id；保留 tasks、permission、错误和 AskUserQuestion 内容 |
| `AgentBadge` | `Sources/AppLib/Notch/AgentBadge.swift` | 14×14 SwiftUI 角标：`[CLAUDE]` 紫色 / `[CODEX]` 绿色。也提供 `accentColor(for:)` 给其它视图染色（split usage bar / 通知标题映射）。 |
| `GitStatusReader` | `Sources/AppLib/Process/GitStatusReader.swift` | #77 每会话分支 + 未提交计数。**一次子进程拿两样**：`git -C <cwd> status --porcelain=v2 --branch` 同时给出 `branch.head` / `branch.ab` / 脏文件行。**刻意不走 transcript 白捡分支**（Claude 每行 `gitBranch`、Codex `session_meta.payload.git.branch`）：codex 只在第 1 行记一次，中途切分支后卡片会一直说谎；而 dirty 本来就要起 git，分支顺路带出来还省掉一套 agent 分支的代码，且对没有实时 transcript 的 `.detected` 会话同样有效。`parse(_:)` 为纯函数（detached → 回退短 oid；`(initial)` 未生分支保留名字；`!` ignored 行不计数；`?` untracked **计入**——新写的文件也是会丢的活）。**成本**：实测 20ms(291 文件)~80ms(2833 文件)，约为整个端口扫描的 10-30 倍,故必须按 cwd 去重（多会话常在同一 repo）且只走 60s sweep + 展开时刷新。`read` 先 stat 目录再决定要不要起进程——实测活跃机器上 18 个 cwd 有 15 个是已删除的 `.claude/worktrees/*`，每个白白 fork 一次 git 只为被告知「不是 repo」。 |
| compact 生命周期 UI (#37) | `Sources/AppLib/Notch/NotchExpandedView.swift` (`compactMarker`) | 压缩期间卡片显示 `Compacting context…` + trigger（manual/auto），完成后 60s 内显示 `Context compacted ×N`。**存在的理由**：压缩期间 agent 不产出、没有工具在跑，看起来和"卡死"一模一样——这是 issue 的核心验收项。`SessionInfo.compactCount` / `lastCompactedAt` **跨回合累积**（描述的是会话，不是回合），与 `compactTrigger`（#181，每个回合边界都清）刻意不同。两条完成路径共用 `recordCompactFinished()`：真 `PostCompact` 事件，和 #186 给交互式 CC 的 StatusLine 骤降推断（`clearCompactMarker`）——否则计数会随用户处于哪种模式而不同。 |
| `SubagentBadge` | `Sources/AppLib/Notch/SubagentBadge.swift` | #40/#79 Claude subagent 在飞标记。单个优先显示**描述**（`Locate the theme color sourc…`，28 字符截断），无描述时回退类型（`Explore`），再回退 `1 agent`；多个显示计数（各自描述不同、都塞不下），明细进 tooltip。`label(for:)` 纯函数。 |
| `GitBadge` | `Sources/AppLib/Notch/GitBadge.swift` | #77 `⑂ feat/x ●3`。放在卡片**次要信息行**（buddy 名那一行）而非标题行——标题行已有项目名/端口/agent/risk/耗时，分支名长到足以把它们挤出去。`dirtyLabel(for:)` 纯函数，>99 收敛成 `●99+`。 |
| `PortBadge` | `Sources/AppLib/Notch/PortBadge.swift` | #76 端口角标 `:3000`。多端口收敛成 `:3000 +2`（卡片一行已有项目名/agent/risk/耗时，不能被挤掉），取**最小**端口打头——它是用户认得的那个，不是框架顺带开的临时端口。`label(for:)` 为纯函数，无端口时返回 nil（不占位）。 |
| `BuddyAvatar` | `Sources/AppLib/Notch/BuddyAvatar.swift` | 动画化 buddy（headbang / 睡觉 / 惊慌）；自动尊重 macOS Reduce Motion，关闭无限动画但保留静态状态表达 |
| `Buddy` | `Sources/AppLib/Notch/Buddy.swift` | 摇滚传奇命名池（66 个）+ 性格标语池 |
| `PixelAvatar` | `Sources/AppLib/Notch/PixelAvatar.swift` | 9 种 8×8 像素图案 + 8 色摇滚配色 |
| `HotkeyRecorderView` | `Sources/AppLib/Notch/HotkeyRecorderView.swift` | SwiftUI 快捷键录入 overlay，NSEvent local monitor 捕获按键，验证 modifier |

**Simulated Notch（无刘海机型）**
| 模块 | 文件 | 职责 |
|------|------|------|
| `SimulatedNotchPanel` | `Sources/AppLib/SimulatedNotch/SimulatedNotchPanel.swift` | 顶部居中 NSPanel，`.screenSaver` 层级 |
| `SimulatedNotchView` | `Sources/AppLib/SimulatedNotch/SimulatedNotchView.swift` | Compact / hoverWide 内容（无文字后缀的 5h/7d 配额 + NotchShape）。读 `NotchModeStore.compactAgent` 决定显示哪个 agent 的配额 |
| `SimulatedNotchFullView` | `Sources/AppLib/SimulatedNotch/SimulatedNotchFullView.swift` | Full 模式：5h/7d 进度条 header + 滚动 session 列表。当两 agent 都有数据时，header 自动左右切割（左 Claude / 右 Codex），用固定宽 gear 列保证 5h 与 7d 两行轨道对齐 |
| `SimulatedNotchController` | `Sources/AppLib/SimulatedNotch/SimulatedNotchController.swift` | 三态形变控制器，hover intent 进入 full，外部点击退出，内容自适应高度。启动时从 `ConfigStore.loadCompactAgent()` 注水 `modeStore.compactAgent` 避免首帧闪烁；`#48` 起 `applyVisibility` 支持 `.whenActive` 自动显隐 |
| `SimulatedNotchRoot` | `Sources/AppLib/SimulatedNotch/SimulatedNotchRoot.swift` | SwiftUI 根视图，compact/full 保持稳定 identity 以保留 Recent/recap/滚动状态；隐藏 Full 时取消 1s Timer 订阅并停止 Buddy 无限动画；透明尺寸骨架保持转场锚点稳定。`NotchModeStore` 含 `@Published compactAgent: AgentKind` |

**菜单栏 fallback**
| 模块 | 文件 | 职责 |
|------|------|------|
| `MenuBarFallback` | `Sources/AppLib/MenuBar/MenuBarFallback.swift` | sparkles 状态栏图标 + NSPopover；外部点击监听器自动关闭 |
| `HookStatusWindow` | `Sources/AppLib/MenuBar/HookStatusWindow.swift` | Hook Status 卡片（KeyablePanel + SwiftUI，仿 AboutWindow）：6 行健康状态 + Repair Hooks 按钮；状态栏右键菜单与齿轮菜单共用同一实现。 |
| `UninstallWindow` | `Sources/AppLib/MenuBar/UninstallWindow.swift` | #46 卸载确认卡片：预览将移除项 → Remove Integrations → 完成态可选 Quit / 继续运行（重新启动会自动重装集成）。两个菜单入口（状态栏右键菜单与齿轮菜单）共用。 |
| `Redactor` | `Sources/AppLib/Diagnostics/Redactor.swift` | #47 纯文本脱敏：home→`~`、用户名→`<user>`，注入式无 I/O，完全可测试。过度脱敏（短用户名）是安全方向——绝不为了美观而放宽，以防真实用户名泄漏。 |
| `DiagnosticsReport` | `Sources/AppLib/Diagnostics/DiagnosticsReport.swift` | #47 隐私安全诊断报告（固定 schema）：版本/OS/arch + HookHealth 布尔值 + 用量新鲜度，复用 `HookHealth`。唯一自由文本字段（statusLine 第三方命令）经 `Redactor` 脱敏；绝不含 prompt/assistant/工具参数/完整配置内容。`generate` 纯函数（依赖注入），`current()` 为薄 `@MainActor` 聚合层。 |
| `DiagnosticsWindow` | `Sources/AppLib/MenuBar/DiagnosticsWindow.swift` | #47 导出审阅窗口（`KeyablePanel` 仿 `HookStatusWindow`）：滚动展示脱敏报告 + Copy/Save…/Close，用户分享前可先审阅内容。两菜单"Export Diagnostics…"共用同一实例。 |

> **统一应用菜单**：物理刘海、模拟刘海的齿轮与状态栏图标右键都调用同一个 `StatusBarMenu.build()`。默认提供 Settings / About / Quit 三项，有可用更新时在顶部追加 Update；Settings 仍由 `AppDelegate` 持有的单例 `SettingsWindowController` 打开。菜单只保留应用级命令，不复制偏好设置。

**全局功能**
| 模块 | 文件 | 职责 |
|------|------|------|
| `AppColors` | `Sources/AppLib/Design/AppColors.swift` | 全局功能语义色唯一来源，同时提供 SwiftUI `Color` 与 AppKit `NSColor`：Activity、Information、Time Overlay、Attention、Critical、Success、Idle、No Data 和 Claude/Codex Identity；Buddy/F1 装饰色不纳入状态语义 |
| `HotKeyManager` | `Sources/AppLib/HotKey/HotKeyManager.swift` | Carbon `RegisterEventHotKey` 注册全局快捷键（可配置，默认 `Cmd+Shift+Z`），支持运行时 `reregister` 热更新 |
| `NotificationManager` | `Sources/AppLib/Notifications/NotificationManager.swift` | 时间敏感通知（session 完成 / API 错误 / 版本更新），点击跳转终端或打开 GitHub |
| `SessionNotificationPolicy` | `Sources/AppLib/Notifications/SessionNotificationPolicy.swift` | 完成通知判断排除 Claude 子代理 Stop、重放和 API 错误；错误通知优先使用独立 errorDetail，避免显示旧对话 |
| `UpdateChecker` | `Sources/AppLib/Update/UpdateChecker.swift` | 轮询公开发布仓库（6h）获取最新 DMG，语义版本比较，`@Published dmgURL` 驱动齿轮红点 + 系统通知；`checkNow()` 手动检查入口（`#48`） |
| `UpdateDownloader` | `Sources/AppLib/Update/UpdateDownloader.swift` | URLSession 下载 DMG 到 `$TMPDIR`，通过 NSWorkspace 打开使 Finder 挂载；状态栏菜单 + 齿轮菜单 + 通知点击均通过此下载器 |
| `TerminalLocator` | `Sources/AppLib/Terminal/TerminalLocator.swift` | 进程树**向上**遍历 + iTerm2/Terminal AppleScript + Ghostty/Warp/Kitty Accessibility |
| `JumpDiagnostics` | `Sources/AppLib/Terminal/JumpDiagnostics.swift` | #42 跳转失败归因。`activateTerminal` 的返回值以前被丢弃，点了没反应与「点击没注册」无法区分。`classify(hadPid:hadCwd:accessibilityTrusted:)` 是纯函数，按**可操作性**排序三种结局：`noTarget`（既无 pid 又无 cwd，无事可做）→ `accessibilityDenied`（用户去授权即可修）→ `noMatchingWindow`（终端已关，只能告知）。**刻意不做重试队列**：跳转是同步的用户手势，失败原因都不是「等一会儿会好」，重试只会推迟反馈。徽标走 `recentlyFailedJump` 短时窗，与 #37 压缩标记同一套 transient 机制。 |
| `ProcessTreeInspector` | `Sources/AppLib/Process/ProcessTreeInspector.swift` | #81 进程树**向下**枚举 + 每进程 LISTEN 端口。纯内核 syscall、**零子进程**：进程表走 `sysctl KERN_PROC_ALL`（一次 syscall 拿全表 ~1.4ms），端口走 `proc_pidinfo(PROC_PIDLISTFDS)` + `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`，按 `SOCKINFO_TCP` + `tcpsi_state == TSI_S_LISTEN` 过滤、`insi_lport` 按网络字节序还原。**刻意不用 issue 原定的 `ps` + `lsof -i`**：实测两者 ~116ms / ~180ms 且各起一次 fork+exec，而本实现算完全部会话 ~3ms，因此可直接搭 60s liveness sweep，不需要懒触发 + 缓存层（红线「禁止进轮询」随之失效）。**进程表不用 `proc_listpids` + `PROC_PIDTBSDINFO`**：后者按进程需同 uid 或 root，实测隐藏 974 个进程里的 349 个（36%），含 setuid root 的 `/usr/bin/login`——它位于每个终端会话的祖先链上，会把进程树切成孤岛。`Snapshot.descendants(of:limit:)` 是纯函数（BFS + visited 防 pid 复用成环 + 数量上限），可用合成表测试。**已知盲区**：`proc_pidfdinfo` 拒绝描述硬化/SIP 进程的 fd（实测系统级 21 个监听端口里看不到 2 个，均为 `ControlCenter`）——不影响本用途，因为只走 agent 自己的子树，系统守护进程永远不是 `claude`/`codex` 的后代。**刻意不做**：spawn shell 退出后 dev server 会被 launchd 收养、脱离任何会话子树，这类「孤儿端口」无法用任何基于 pid 的方法归属，故不猜。 |
| `UsageTracker` | `Sources/AppLib/Usage/UsageTracker.swift` | 双 agent 配额。Claude 数据来自 statusLine hook 的 `rate_limits.{five_hour,seven_day}`；Codex 数据来自周期扫描 `~/.codex/sessions/` rollout 的 `event_msg.token_count.rate_limits.{primary,secondary}`。**采集活跃度与额度有效期解耦**：15 min rollout mtime 窗口只用于发现新读数；Codex 空闲、没有新 rollout 时保留最后可信读数，并按 5h/7d 各自 `resets_at` 独立失效。`codexLastUpdated` 记录实际供应读数的 rollout mtime，重复扫描不会伪装成刚更新，UI 达到 15 min 后通过 freshness 警告及逐读数 `~` 前缀标记陈旧（#264）；`QuotaReadingText` 用 30s TimelineView 在无事件时更新前缀和 last-updated tooltip，双 agent 分别取各自时间戳，缺数据维持占位。**跨并发 rollout 合并**：`firstActiveCodexReadings` 把 15 min 内所有活跃 rollout 的 scope 按 `limit_name` 合并，同名 scope 取 per-axis 非过期最大值——防止某个高频写 0% 的 per-model session（如 gpt-5.5 的 `GPT-5.3-Codex-Spark`）盖住另一个安静 session 写的真实账号用量。**账号级安全网**：5h/7d 百分比只在存在账号级 scope（空 `limit_name`，或缓存种子）时才可信；若当前只有 per-model scope（gpt-5.5 的账号 scope 在 rollout 里恒为 null），百分比留 nil（显示「—」/隐藏），**绝不把 per-model 0% 渲染成「100% 剩余」**。账号真实 5h/7d 仅存在于 codex 收到的响应头（`x-codex-*-used-percent`，落在 `~/.codex/logs_2.sqlite` DEBUG 日志或 app-server `account/rateLimits/read`），codex 不写进 rollout——刻意不接这两个重源（log DB 抓取 / 进程 spawn）以保持 widget 轻量，缺账号数据时诚实显示未知。`codexLimitReached`（out-of-credits `balance:"0"` / `rate_limit_reached_type` / 窗口 100%）独立于百分比，单独驱动「limit reached」徽标。Snapshot 含 claude + codex 平行字段，UI 按需呈现单条或左右切。 |
| `UsageProgressTrack` | `Sources/AppLib/Usage/UsageProgressTrack.swift` | 共享 5h/7d 配额轨道：Used / Left 与 Left 方向统一驱动额度和时间填充；Icon/Overlap 每30s更新；Overlap 使用可设的浅灰时间层（默认不透明度40%）及同色1px边框（比填充层低15个百分点），时间长于用量时在下层，否则在上层（含相等），不用于 session context bar |
| `PricingStore` / `PricingTable` | `Sources/AppLib/Usage/PricingStore.swift`、`PricingTable.swift` | 模型→单价查询（`price(for:)`）。`PricingTable` 纯解析+查找（exact→去日期后缀→alias→nil，仅接受原始 model id）；`PricingStore` 按 `version` 在 bundled 快照 / 磁盘缓存 / 24h 远端拉取间择新，失败静默。无 UI。 |
| `TodayConsumptionRow` | `Sources/AppLib/Usage/TodayConsumptionRow.swift` | #84 消费轴（与 5h/7d 配额轴分开）：full-view header 的 "Today" 行——今日 token + $ + 近 7 日 token sparkline + 每 agent 副行。纯静态格式化助手（humanize / cost / sparkline，`nonisolated`）+ 只读视图。数据来自 `UsageTracker.Snapshot.dailyUsage`（7 个本地日桶；Claude 侧 `computeSnapshot` 递归全 projects 树扫 transcript——含 `<session>/subagents/` 与 Workflow 工具的 `<session>/wf_*/` agent 文件，#116——并按 `(mtime,size)` per-file 缓存解析；Codex 侧缓存式 `scanCodexDailyTokens`；cost 在主 actor 用 `PricingStore` 折算）。嵌入 `UsageBarsView`（真刘海）与 `SimulatedNotchFullView.usageHeader`（模拟），`hasConsumption` 为空时隐藏；由齿轮菜单「Show today's consumption」开关控制（默认开，flag 在 `UsageTracker.showTodayConsumption`，持久化 `ConfigStore`，两个面板响应式）。**收起的 compact pill 始终只显示 5h/7d 配额，不显示消费**（产品决策）。 |

**Journal（#214 每日工作日志，v0.11.0 规划 · P1 = 本地管道）**

目前仍属开发中：保留本地管道和测试，应用启动及正式菜单不接入 `JournalManualTrigger`，完整功能就绪前不公开生成入口。
| 模块 | 文件 | 职责 |
|------|------|------|
| `JournalTypes` | `Sources/AppLib/Journal/JournalTypes.swift` | 数据形状。**贯穿规则：LLM 只产出叙述，不产出事实** —— 项目名/时长/token/成本/出处全部 Swift 填，模型只写 `SliceNote{did,outcome,lessons}`。`DayNote` **没有模型写的 headline**（Q0 定案后它是唯一必然跨厂商的字段，改由事实合成，顺带消掉「headline 被拒 → 整天不推」失败路径）；每条 `ProjectNarrative` 带 `agent` 出处戳，「内容只回写它的厂商」在产物里可自验。 |
| `JournalSanitizer` | `Sources/AppLib/Journal/JournalSanitizer.swift` | **唯一安全边界**（D2 无人工审阅门），纯函数、可穷举测试。字符**白名单**（CJK/假名/拉丁/数字/小标点集），判定跑在 **NFKC 规范化副本**上、返回原文（全角区段藏着整套全角 ASCII，`／Users／alice` 曾穿透全部结构规则）；结构规则：点号标识符（一侧需两个字母，`e.g.` 活）、IPv4/IPv6（token 扫描——NFKC 会把中文全角冒号折成 `:`，数冒号的正则会杀掉所有双分句中文）、驼峰+缩写前缀标识符（`APIClient` 形状；尾部需两个小写，`APIs` 活）、百分号编码、分组电话形状（裸数字串**不**拒——token 计数日志全是大数字）、连字符十六进制串（UUID；每段必须 hex，`2026-07-30-release-candidate` 活）、密钥前缀、高熵串（**仅 ASCII token**——中文无词界 + `三`.isNumber==true，曾把长中文句全判成密钥）。**丢弃不修补**：截断留半个密钥，替换成 `<user>` 读起来像事故。已知不管：人名（与两个大写词无法区分，客户身份走别名/排除表）。 |
| `JournalRenderer` | `Sources/AppLib/Journal/JournalRenderer.swift` | `DayNote` → Markdown，纯函数。**Q3 结构转义**在此而非 Sanitizer（同一个 `-` 在句中是连字符、在行首是列表标记，混一层要么误杀要么漏注入）；**故意转义 Sanitizer 已拦的字符** —— 两层不依赖对方当前设定，将来放宽一个字符不会静默变成结构注入。对抗测试断言**文档形状**（除渲染器自己写的外无标题/列表/链接），不断言具体转义序列。 |
| `JournalCollector` | `Sources/AppLib/Journal/JournalCollector.swift` + `JournalCollectorIO.swift` | transcript → 本地日 `[SessionSlice]`。项目名取**文件内 `cwd`** 而非目录名（目录编码有损，`lab-ZackEyes` vs `lab/ZackEyes` 无法区分）；归日按**条目自身时间戳**（跨零点会话 mtime 会把两天全算给第二天）；codex 按 UTC 分目录 → 每本地日扫**固定三个** UTC 目录（按偏移算会在夏令时切换时静默丢一小时）；`.claude/worktrees/*` 检出**收敛到宿主仓**（实机一天曾读成 15 个「项目」）；以 `<` 开头的 user turn 是机器注入不算工作。token 在同一次读里顺手折（曾计划复用 #116 缓存，但那缓存按天×模型聚合且在 MainActor——日终批处理每文件只读一次，缓存只赚耦合）。 |
| `JournalDistiller` | `Sources/AppLib/Journal/JournalDistiller.swift` | **唯一 spawn 处**，runner 注入可测。工作单元 **(厂商×项目)**，把 Q0（不跨厂商——组的引擎就是组的 agent，无选择代码可错）和 Q1（不串项目——reduce 只见本项目 notes）变成结构而非纪律。map 按标量预算合批（实测一天 45 slice 多为 1-turn 微会话，逐 slice spawn 不可行）；超时 300s（spec 的 90s 被实测 >2min 推翻）；单批不 reduce；reduce 两败回退首批（半份叙述好过无解释的洞）；解析器**严格**（恰好一个 JSON 对象、恰好三键——codex 有 `--output-schema`，claude 只有这道）。 |
| `JournalAssembler` | `Sources/AppLib/Journal/JournalAssembler.swift` | Distiller 输出 + Swift 事实 → 净化后的 `DayNote`+`DayFacts`，纯函数。**先净化后计预算**（被拒条目零重量，不能把合法项目挤出当天）；全天预算按 token 序整项目丢弃 + Swift 按日志语言合成省略行（事实不过 Sanitizer）；项目键自动进专名白名单（驼峰规则不能吃掉仓库自己的名字）。 |
| `ProcessAgentRunner` | `Sources/AppLib/Journal/ProcessAgentRunner.swift` | 真实 spawn，带全套隔离（实测验证）：codex `--ephemeral --disable hooks -s read-only --output-schema`，claude `--no-session-persistence --disallowedTools "*"`，两者皆注入 `ZACKEYES_JOURNAL=1`。**安全审查后加固**：prompt 全走 **stdin**（argv 走私——同一 help 里就有 `--dangerously-bypass-approvals-and-sandbox`；stdin 写在后台线程防大 prompt 管道死锁）；claude **全禁工具**（提炼是纯文本变换；spawn 会继承用户 settings 的无人值守白名单，注入 transcript + 预放行 Bash = 真执行）。二进制经 `/usr/bin/env` 找——app 语境 PATH 极简，P3 调度器需显式发现，**此处故意不解**。 |

**App 入口**
| 模块 | 文件 | 职责 |
|------|------|------|
| `AppDelegate` | `Sources/ZackEyes/AppDelegate.swift` | 启动 / 路由 / 通知 / 禁用 macOS auto-termination |
| `main.swift` | `Sources/ZackEyes/main.swift` | NSApplication 启动 |

## Release distribution

Source code lives in **`yangshiqi/ZackEyes` (private)**; release artifacts (DMG) are published to **`yangshiqi/ZackEyes-release` (public)** so the in-app update checker can poll and download without requiring a GitHub token.

`make release VERSION=x.y.z` runs both: it tags and creates an empty release on the source repo (internal record), then `gh release create --repo yangshiqi/ZackEyes-release --target main` uploads the DMG to the public repo.

`UpdateChecker` polls `/repos/yangshiqi/ZackEyes-release/releases/latest` every 6 hours, parses `assets[]` for the first `.dmg`, and publishes its `browser_download_url` via `@Published dmgURL`. `UpdateDownloader` runs `URLSession.download` to `$TMPDIR/ZackEyes-x.y.z.dmg`, then `NSWorkspace.open` so Finder mounts the disk image and shows the drag-to-Applications layout. Both menu surfaces (status-bar right-click and simulated-notch gear menu) and the system notification tap route through the downloader.

## 安全模型

### Bridge 防御性设计

| 场景 | 行为 | Exit Code |
|------|------|-----------|
| 正常响应（权限决策） | stdout 输出 JSON | 0 |
| `ZACKEYES_JOURNAL=1` 在环境中（#214 日志提炼 spawn 的 claude 触发本 bridge） | **读 stdin 之前**即静默退出——事件根本不进管道，杜绝幻影会话卡片 | **0** |
| Socket 不存在 / App 未运行 | 静默退出（无 stdout）；白名单生命周期事件先落盘 pending 队列 | **0** |
| Socket 连接超时 | 静默退出（无 stdout） | **0** |
| stdin 为空 / JSON 解析失败 | 静默退出 | **0** |
| args 错误 | 静默退出 | **0** |
| Bridge 崩溃 | 静默退出 | 非 0（不可控） |
| 阻塞 Claude Code | **永远不会发生** | 永不使用 2 |

**铁律**: Bridge 的任何路径只要走到退出都返回 0（除了进程崩溃这种不可控情况）。Claude Code 的新版本会把任何非 0 退出码显示成 "hook error"，会污染用户终端；我们宁可丢事件也不弄脏显示。
- PermissionRequest socket 不通时 exit 0 且不写 stdout → Claude Code 视为"无 hook 偏好" → 回退到原生终端授权弹窗，行为正确。
- 其他 fire-and-forget hook socket 不通时就当这次事件没发生；App 重启后先补播 pending 队列，再靠 `SessionScanner` 做 catch-up sweep。

### Hook 注入安全

1. 写入前备份: `settings.json.backup.{timestamp}`（安装与卸载的每次写入均先备份）
2. 只追加 `hooks` key，不碰 `permissions` / `enabledPlugins` / `defaultMode` / `theme` 等
3. JSON 解析失败 → 不修改原文件
4. 我们的条目通过 command 路径中的 `zackeyes` 字符串可识别
5. 卸载时精确移除我们的条目，不影响其他 hooks

### 诊断导出安全

- **用户主动触发**：仅在"Export Diagnostics…"菜单项点击时生成，无自动触发、无定时器、不联网。
- **固定 schema**：只含版本/OS/arch + HookHealth 布尔摘要 + 用量时间戳，无会话内容。
- **脱敏**：home 路径压缩为 `~`，用户名替换为 `<user>`（`Redactor`）；唯一自由文本字段（statusLine 第三方命令路径）同样经过脱敏。
- **不含敏感内容**：绝不输出 prompt / assistant 回复 / 工具参数 / 完整配置文件内容。
- **不外发**：报告仅写到剪贴板或用户选定的本地文件，App 自身不上传。

### NotchPanel 安全

- `nonActivatingPanel` — 永不抢焦点
- `ignoresMouseEvents = true`（collapsed/compact）— 不挡菜单栏
- `canBecomeMain = false` — 不进入窗口循环
- `isMovable = false` — 不随 Space 切换漂移
- `.ignoresCycle` — 不出现在 Cmd+Tab 中

## 性能约束

| 指标 | 目标 |
|------|------|
| 内存 | < 30MB |
| CPU 空闲 | ~0%（事件驱动，socket accept 阻塞） |
| Bridge 单次 | < 10ms（连接 + 发送 + 断开） |
| UI 更新 | 仅状态变化时重绘 |

## 项目结构

> **技术债**: MVP 使用 SPM + Makefile 替代了设计文档中原定的 Xcode project。正式版前应迁回 Xcode project（详见 `.claude/memory/`）。

```
ccisland/
├── Package.swift               # SPM manifest (7 production targets + 4 test targets on macOS; remote-only on Linux)
├── Makefile                    # .app bundle 组装 + ad-hoc 签名
├── Resources/Info.plist        # LSUIElement, NSSupportsAutomaticTermination=false
├── Sources/
│   ├── RemoteCore/             # Portable metadata protocol + observer
│   ├── RemoteStream/           # Headless zackeyes-stream executable
│   ├── Shared/                 # BridgeEvent, PermissionResponse, AnyCodable
│   ├── BridgeLib/              # SocketClient
│   ├── Bridge/                 # Bridge CLI 入口
│   ├── AppLib/
│   │   ├── Socket/             # SocketServer
│   │   ├── Session/            # SessionStore, SessionScanner, TaskExtractor
│   │   ├── Config/             # HotKeyConfig, ConfigStore (~/.zackeyes/config.json)
│   │   ├── Hooks/              # HookInstaller
│   │   ├── Notch/              # NotchPanel, Buddy, PixelAvatar, HotkeyRecorderView
│   │   ├── SimulatedNotch/     # 无刘海机型的灵动岛
│   │   ├── MenuBar/            # MenuBarFallback
│   │   ├── Settings/           # 统一非模态设置窗口
│   │   ├── HotKey/             # HotKeyManager（可配置快捷键）
│   │   ├── Notifications/      # NotificationManager
│   │   ├── Remote/            # SSH hosts, owned transport, manager and read-only UI
│   │   ├── Process/            # ProcessTreeInspector (向下进程树 + LISTEN 端口), GitStatusReader
│   │   ├── Journal/            # #214 每日日志: Collector→Distiller→Sanitizer→Renderer, ProcessAgentRunner
│   │   ├── Terminal/           # TerminalLocator (tab 跳转), JumpDiagnostics (失败归因)
│   │   ├── Update/             # UpdateChecker (GitHub 版本检测)
│   │   └── Usage/              # UsageTracker (5h/7d 限额)
│   └── ZackEyes/               # main.swift + AppDelegate
└── Tests/
    ├── RemoteCoreTests/
    ├── SharedTests/
    ├── BridgeLibTests/
    └── AppLibTests/
```

**依赖**: 零外部依赖。纯 Foundation + AppKit + SwiftUI。

## Known Risks

详见 [设计文档](docs/superpowers/specs/2026-04-05-zackeyes-mvp-design.md#known-risks):
- PermissionRequest hook 事件未在官方文档列出（已通过外部实践验证可行）
- PermissionRequest 响应格式基于逆向推断
- 已准备 PreToolUse `permissionDecision` 作为 fallback 方案


### GPT-6 / Codex 协议兼容（#243）

- Bridge 接受 Codex 字符串 model 和 Claude 对象 model；保留可选 turn_id / tool_use_id，异常可选 model 不丢弃权限事件。
- SessionEnd 删除会话并释放待决授权；Interrupt 清理当前回合，拒绝待决授权但不发送完成通知。Codex 按 turn_id 拒绝旧回合事件，按 tool_use_id 独立追踪并发工具；同回合 steering 提交保留正在运行的工具。
- 压缩使用 PreCompact/PostCompact hooks 与 rollout context_compacted 双源；跨源 10s 去重，新 begin 不被误吞。Tailer 从 EOF 附着，历史完成不会补发通知。
- GPT-6.1 Sol / Astra 使用精确标准价格；Codex 累计 usage 先求增量再按当时模型收费，服务档位来自 thread_settings_applied / session_configured，以及 turn_context 中显式提供的 service_tier（缺字段保留前值，显式 null 清除）。显式 cache_write_input_tokens 才记缓存写入。单请求 last_token_usage 与增量相符时，>272k 输入应用长请求倍率；不把多请求累计间隙当一次长请求。每日聚合保留加权计费量，token 数本身不乘倍率。
- Codex 费用均标为估算：旧 CLI 缺少档位/单请求元数据、启动前历史模型不完整、订阅计费不同于 API 标价时，不能当账单。Hook 已有会话的模型字符串可即时显示；rollout 提供后续模型/档位变化。
- App Server 支持 steering / interrupt / 原生问答，但另起 server 不等于接管已有 CLI 的活跃回合。本次维持观察架构；连接所有权结论见 docs/superpowers/specs/2026-10-08-codex-app-server-boundary.md。

- #253：模型旁展示观测到的 reasoning effort（例如 `gpt-6.1-sol · medium`）；数据来自 turn_context.effort 和设置快照 reasoning_effort，不读取 config.toml 或推断默认值。缺字段保留、显式 null/空值清除，模型改变后不会继承未知的新模型 effort。启动附着折叠最多各 1.1MB 首尾元数据，恢复最近可见的模型/effort/档位；历史完成不会投递。真刘海与模拟刘海共用 NotchExpandedView。


### Claude model metadata and request pricing (#254)

Claude StatusLine full snapshots supply live `effort.level`; main-thread hooks patch it when present. Child `agent_id` metadata and child tools/stops cannot overwrite or finish the parent. `PostModelSwitch.to_model` invalidates the old effort until observed again. SessionScanner restores the most recent non-synthetic assistant model; detected imports remain idle and do not replace live sessions. Shared NotchExpandedView displays effort even if model/context metadata has not arrived.

Claude daily billing retains raw disjoint tokens and response-weighted `ClaudeBillingUnits`, preserving `usage.speed` and 1h cache writes across message dedup, cache reuse and merging. PricingTable optionally reads `cache_creation_1h`; old tables retain their legacy write estimate. Supported Opus fast responses use a 2x multiplier; other models/unknown speed retain standard estimates. Daily UI is already labeled `est.`; Claude session cost stays the CLI StatusLine total. `PostToolUseFailure` ends the matching concurrent tool and marks its failure without ending the parent turn; `StopFailure` ends a failed turn, displays structured API error detail separately from reply text, and preserves still-live background approvals until their session ends.


### SSH remote observation (#261, v0.10.0)

`RemoteCore` is Foundation-only and is the only dependency of the `zackeyes-stream` executable. On Linux the package includes only RemoteCore, RemoteStream and their tests. The executable is installed remotely as `~/.local/bin/zackeyes` and runs `--stream` for the lifetime of SSH; it reads bounded metadata regions from recent Claude/Codex transcripts and emits a complete protocol-v1 JSONL snapshot every 5s. No daemon, application listening port, agent credentials, prompts/replies or tool inputs cross this boundary. Optional bounded approval/sandbox/permission-mode and reasoning-effort fields supply the same risk badges and model labels as local cards; older helpers omit these fields without inventing defaults. Discontinuous transcript head/tail regions retain identity/model metadata but reset inferred state and mutable policy/effort; cache identity includes device/inode, mtime and size.

`RemoteHostStore` validates up to eight stable UUID hosts and atomically saves the app-owned `~/.zackeyes/remote-hosts.json`; malformed/unsupported configurations are preserved. `RemoteSSHTransport` owns one system SSH process, bounded stdout framing (1MiB / 256 sessions), a capped stderr drain, 30s heartbeat deadline and TERM→KILL cancellation. Pipe reads use POSIX `read` so small frames are delivered immediately on macOS. App termination is deferred until manager shutdown has reaped all owned children, including the SIGKILL fallback. Connections use argument arrays, key-only authentication, strict known_hosts, no trust updates or multiplex ownership; there is no local shell or arbitrary remote command setting.

`RemoteHostManager` waits for each predecessor's process teardown before starting a replacement, rejects cancelled generations and reconnects after 2/4/8/16/32/60s (reset on a valid snapshot). Errors/EOF clear that host's live cards and retain a host status chip. The adapter replaces one host atomically using IDs namespaced by host UUID and agent, with explicit `.remote` provenance. Remote sessions never own responders, local PIDs or transcript paths; liveness, local port/Git scans, notification terminal jumps and card activation reject nonlocal sources. Remote session cards do not feed local quota or journal collectors. The SSH stream carries independent token observations to the usage ledger.

The optional protocol-v1 `last_completed_at` field carries the latest confirmed turn completion per session. The helper derives it from Claude's terminal assistant reply or Codex's user-visible `task_complete`. The Mac uses the first snapshot on each SSH connection as a baseline and tracks the latest timestamp for each observed session event. A late-written record can alert if it occurred after that baseline. Repeated snapshots, reconnect history, cancellations and missing sessions stay silent. Completion uses the local notification sound preference and identifies the agent, project and remote host. Older helpers continue to report sessions without completion alerts.

Remote cards display an optional recorded conversation title under the project name. The helper reads Claude's custom or generated title records from the bounded transcript regions and Codex's named threads from the bounded session index. Titles are matched by session ID and sent as bounded single-line metadata. Prompt and reply bodies are excluded.

The helper also sends an optional timestamp for the newest outstanding question and a timestamp plus category for the latest observed turn failure. Claude `AskUserQuestion` and Codex `request_user_input` calls are matched to their results. An oversized Codex first metadata row can be read up to 1 MiB to recognize spawned children and keep their events silent. The scanner uses Claude API-error records and Codex error/failure events and ignores explicitly retrying Codex errors. A later successful reply or explicit Codex cancellation supersedes an error from the same turn within the scanned records. Earlier turns' failures remain eligible. The Mac applies the same per-connection baseline as for completion. Waiting alerts honor the existing waiting notification preference. Notification text directs the user to the remote terminal. The transcript observer has no pending-approval signal, and does not infer approval requests from tool names or permission mode.

Settings adds Remote Hosts CRUD, enable/status/error and setup guidance. Both panel paths and the menu-bar fallback use shared host chips and the same session-card content as local sessions (buddy/avatar, header, agent/risk badges, model/effort and tool rows), with remote host/observation and attention labels. Remote cards have no terminal-jump gesture, do not read the local Bridge prompt cache, and never imply a local tool completion from an observed tool name. When Active includes connecting/error hosts even with zero sessions; connected-empty hosts do not keep it visible. Remote session attention can exit demo, but Hidden suppresses remote-driven expansion and connection errors alone neither expand nor interrupt demo. Local permission behavior is unchanged. Observation labels and activity age distinguish transcript evidence from remote process liveness.

The optional account quota fields add per-host Claude and Codex 5h/7d windows, with used percentage, reset time and actual observation time. Claude supplies quota via the official statusLine JSON. The remote helper exposes explicit setup that backs up Claude settings before adding an absent status line, and a recorder that stores only quota metadata in a user-local file. Existing custom status lines can pass their input to the recorder. Codex uses its remote CLI's authenticated account rate-limit RPC on a bounded background worker. It maps windows by duration, and excludes named/per-model windows. Quota state clears with the host connection, and expired windows render as missing. The expanded quota header lets the user choose a host or local data, with automatic selection of a single reporting host when local data is incomplete. The local quota cache, consumption, ledger and journal exclude remote quota readings.

The helper scans completed JSONL records for both agents on a separate worker. It keeps a verified cursor at the last complete line for append-only files and rescans rewritten, replaced or shortened files. It sends bounded, repeatable batches from the recent 90-day horizon with an installation UUID. Recent observations can arrive before history finishes scanning and alternate with history while both queues have work. Codex batches carry the required predecessor counts. The archive retains out-of-window Codex counters for differencing within the reporting window. A paginated Codex transcript has an opaque counter segment derived from its history reference. The transport pairs predecessors within each segment, and the archive differences each segment independently. Each history reference has its own non-billable seed at or before the first child counter, including references that resolve to the same timestamp. Shared observations anchor both segments, and the archive counts their usage once. Replayed legacy IDs for replaced rows are ignored when they lack segment or root provenance. The sender advances a batch only once its frame has been written and splits batches that exceed the stream's size limit. The token observation fields are limited to opaque identifiers, timestamps, sanitized project/model labels and counts. The local archive deduplicates reconnects and aliases and aggregates usage by the Mac's calendar. Remote observations and affected daily archives commit together. An archive write failure rolls back the batch so replay can retry. Today's remote usage is refreshed independently of the archive's pause state. Today includes both local and archived remote tokens regardless of the quota selector. Remote costs are estimates at local model prices. Older helpers continue to supply cards and quota when the usage fields are absent.

Remote administrators can set `codexExecutable`, `codexPath` and `claudeConfigDirectory` in `~/.zackeyes/remote.json`. The helper's Codex app-server and its launcher share a dedicated process group. Each Claude profile keeps its quota cache in a separate directory under its configuration directory. The Remote Hosts settings show an invalid or unwritable usage identity while the SSH connection continues to report sessions and quotas. The codec filters quota windows that expire within the same encoded second.

### Remote helper release packaging

The native four-platform workflow and release gate are documented in `docs/releases/remote-helper-distribution.md`. Linux helper builds use the pinned musl Static Linux SDK and reject dynamic dependencies; macOS helpers target 14+ and link only system libraries. Native smoke checks precede packaging. Packages carry release-source, original compilation-source, helper-input fingerprint, version and architecture metadata; the aggregate SHA256 gate must pass before `make release` uploads any public artifacts. Before dispatching native builds, release tooling can repackage the latest verified published four-platform set when helper sources and build/toolchain recipes are unchanged, preserving binary bytes and original compilation provenance. Missing fingerprints, changed inputs or invalid assets fall back to native builds; `REMOTE_HELPERS_FORCE_REBUILD=1` always rebuilds. The current installer is packaged independently, and reused output is staged and verified atomically. The installer verifies and smoke-tests before an atomic user-local replacement; it does not change SSH, agent settings or hooks.
