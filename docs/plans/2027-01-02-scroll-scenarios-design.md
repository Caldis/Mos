# Mos 临时滚动场景设计提案

建议保留 Cmd+Tab 的独立监视器, 让它与 iShot 共用一套滚动决策. Mos 初期只记录 iShot 的识别结果. 试点前需通过现场对照验证原生滚轮能恢复长截图, 并确认 Mos 能在第一格滚轮前识别手动长截图和选区. 两项验证通过后, Mos 只在选区内暂停平滑

离线实验中, 30 个场景全部未命中时, 读取预先汇总的结果耗时 0.887 ns. 建议仅在状态变化时更新决策, 滚轮回调只读取结果, 逐应用轮询, 跨进程查询和等待均排除在回调之外. 实验只测读取成本. 生产代码仍以 `master` 的 `2e8c81cf` 为基线, iShot 的故障原因和修复效果待现场验证

## iShot 长截图失效的判定

[Issue #943 的反馈](https://github.com/Caldis/Mos/issues/943#issuecomment-8139984562) 仅报告 iShot Pro 2.6.9, Mos 4.4.1 和 macOS 15.8.3 下的鼠标滚动失效. 现场复现时需区分两种可能的结果. 一种是底层页面停在原处, 另一种是页面已经滚动, 但 iShot 的长图停在上一帧. 每次复现都需分别记录页面位移和拼接结果

本机 iShot 3.0.0 的主程序 `cn.better365.ishot` 和辅助程序 `cn.better365.iShot.modules.iShotCapture` 都声明了 `LSUIElement`. 对 `iShotRuntime.dylib` 的静态检查显示, `MXClipWindowController.startMonitoringCaptureEvents` 注册全局滚轮监听, `MXClipView(Scrolling)` 可开启鼠标穿透, `handleScrollWheel:` 读取 `deltaY`, 精确像素位移和滚动阶段. 程序另有定时采帧和自动滚动合成事件的路径. 这些线索适用于本机版本, 现场还需核对实际执行的路径

Mos 在 [标准回调](../../Mos/ScrollCore/ScrollCore.swift) 中按事件目标进程标识 (PID) 查找应用规则. Mos 拦截需要平滑的滚轮分量, [投递队列](../../Mos/ScrollCore/ScrollDispatchContext.swift) 通过 `postToPid` 向目标发送平滑帧. 选区开启鼠标穿透时, 滚轮目标可能是浏览器. 此时 Mos 按浏览器查找分应用规则, 单独给 iShot 加例外可能无效

现场对照需检验两个假设. 其一, Mos 拦截原始事件后, iShot 的全局监听可能遗漏定向投递的平滑帧. 其二, 监听能收到事件, 但逐帧的位移或阶段与采帧条件失配. 离线 AppKit 样本中, 行位移固定为 -1, 像素位移分别为 -8, -2 和 -1 时, `deltaY` 均为 -1. 这一结果只说明两种读数可能分离. [Issue #800](https://github.com/Caldis/Mos/issues/800) 的报告早于 2026-03-08 引入 `postToPid` 的提交 `edede13d`, 单凭投递方式难以解释全部报告

## 设计决策

### 现场验证后的实现差异

[当前实现与验收入口](../../.agents/docs/scroll-scenes.md) 适用于后续接入. 下文保留初始提案与试点指标

在可进入长截图的 iShot 3.0.0 与 Mos Debug 组合中, 5 格滚轮在标准层反转后, 页面位移为 150 点, 拼接高度变化为 0. 同一输入在 Session 层反转后, 页面位移为 150 点, 拼接高度增加 300 像素. 因此 iShot 与 Dock 网格复用 Session 拦截器, 区域确认时在后台查找目标. 目标存疑时沿用原生方向. 常规版 Mos 4.5.0 还会触发 iShot 进入长截图前的冲突提示, 这项兼容性需单独验证

在 macOS 27.4 的 Dock 文件夹网格内, 连续投递 7 帧各 3 点的位移, `postToPid` 和 Annotated Session 两组的网格位移均为 0, Session 组为 21 点. 在 Annotated Session 截止 Session 组的事件后, 网格仍移动 21 点. 因此网格复用原有插值器, 在 Session 发送像素帧, 在 Annotated Session 截止这些帧. 平滑开启且方向反转时, 单次 3 格输入记录到 19 个纵坐标, 反向输入回到起点

macOS 26 之前的 Dock 同时承载分页 Launchpad. [Apple 的子角色定义](https://developer.apple.com/documentation/applicationservices/carbon_accessibility/subroles) 区分文件夹图标与应用图标. 旧版网格还需要文件夹的父列表独占 Dock 顶层, 同时支持焦点, 创建与销毁通知. 其他界面和证据不足的情况保留原有分页路径. 这一条件优先保护快速切换时的分页行为, 代价是界面层级不同的系统沿用原有滚动方式. 旧版识别条件仅有模拟树测试, 实际层级与像素帧响应仍需对应系统验证

区域生效和旧惯性停止在同一次主线程回调中执行. 动量判断采用最近输入模板的位置. Cmd+Tab 保留原有线程与切换序号校验

### 试点数据

在 macOS 27.4 和 iShot 3.0.0 上, 带时间追踪的 Debug 构建连续 30 次进入长截图. 测试脚本在进入后移动光标并留出准备时间. 每轮 5 格输入均保持预期方向, 底页位移 150 点, 拼接增加 300 像素. 决策发布到首格的间隔为 681 至 976 ms. 移除追踪后另测 1 轮, 退出后测试页恢复平滑滚动

对照 `80c5163f` 与本次实现, 使用 `-O` 构建, 关闭平滑并开启垂直反转. 在测试进程内依次调用 Session 和 Annotated Session 回调, 每轮 10000 次, 取 5 轮分位数的中位数. 单位为 µs

| 路径 | Session p95 | Session p99 | Annotated Session p95 | Annotated Session p99 |
| --- | ---: | ---: | ---: | ---: |
| 基线, 普通输入 | 0.042 | 0.042 | 1.417 | 1.458 |
| 当前, 普通输入 | 0.042 | 0.083 | 1.417 | 1.708 |
| 30 个合成候选汇总后, 区域外 | 0.042 | 0.042 | 1.375 | 1.417 |
| 30 个合成候选汇总后, 区域内 | 1.417 | 1.667 | 0.042 | 0.042 |
| 全局动作 | 0.042 | 0.042 | 0.250 | 0.333 |

上述耗时只覆盖进程内回调. 真实目标接收延迟, 30 个独立进程并发超时, 进入模式后立即滚动与多屏缩放仍需单独采样

### 初始方案

临时场景指一段有明确起止的交互, 期间另一个界面需要原始滚轮. 同一个浏览器窗口在截图前后照常平滑, 截图期间只在选区内暂停平滑. 这条规则需要同时描述时间和范围

[现有适配器](../../.agents/docs/scroll-adapters.md) 解决目标应用需要另一种滚动输出的问题. 例如 iPhone 镜像需要触控板形式的事件. [适配器中心](../../Mos/ScrollCore/Adapters/ScrollAdapterCenter.swift) 按需创建共享的 Session 层事件拦截器 (tap), 逐个匹配活跃适配器. 目标在前台时每 0.25 秒刷新一次缓存, 在后台时每秒刷新一次. iShot 常驻时, 沿用这一刷新策略会持续唤醒进程. 建议只复用已有 tap, 场景识别另行订阅状态变化

### 从进程发现到模式确认

建议在 `Mos/ScrollCore/Scenes/` 增设 `ScrollSceneCatalog`. 每项声明场景标识, 版本门槛, 候选进程的应用标识符, 订阅信号和优先级. 每个场景的纯状态机接收带时间和代次的信号, 输出生效范围和三种动作之一, 即沿用默认处理, 全局使用原生滚轮或局部禁用平滑. 新场景只需添加注册项, 识别状态机和正反回放用例. 主回调只识别动作

启动时按最低系统版本过滤注册项, 在 macOS 10.13 上保留兼容路径. 协调器按应用标识符建立索引, 通过键值观察 (KVO) 维护一份 `NSWorkspace.runningApplications` 快照. [Apple 的启动通知文档](https://developer.apple.com/documentation/appkit/nsworkspace/didlaunchapplicationnotification) 指出, 普通启动通知会遗漏 `LSUIElement` 应用

协调器根据快照差异增减观察对象, 以 PID 和启动代次区分多实例与 PID 复用. 仅注册 30 项时只需存储目录与索引. 30 个场景同时活跃时还需维护订阅, 处理通知和定期复核. 同一进程的场景共享一组订阅

```mermaid
flowchart LR
    Apps[Running Apps] --> Index[Process Index]
    Index --> Dock[Dock Observer]
    Index --> Shared[Shared Observers]
    Shared --> State[Scene State]
    Dock --> Decision[Decision]
    State --> Decision
    Decision --> Session[Session Tap]
    Decision --> Annotated[Annotated Tap]
    Session --> Annotated
```

[Cmd+Tab 监视器](../../Mos/ScrollCore/ApplicationSwitcherMonitor.swift) 已有独立后台线程和 Dock 进程退出监听. 它跟踪每台显示器的 `AXProcessSwitcherList` 辅助功能元素, 最后一个元素销毁时退出活跃状态. 仅在活跃期间每 0.75 秒复核一次, 连续两次瞬时失败后清除状态. 建议保留这条路径及原有的会话代次和状态变化序号检查. 第三方应用响应慢时, Dock 仍能独立发布状态

第三方场景优先订阅辅助功能 (AX) 或应用公开的模式变更通知. [Karabiner-Elements 16.0.0](https://karabiner-elements.pqrs.org/docs/releasenotes/) 提供了通过辅助功能识别覆盖窗口的先例. 可先测试 SDK 公开的 `AXWindowCreated` 和 `AXUIElementDestroyed` 通知, 比对 `AXIdentifier`, `AXPosition` 与 `AXSize`. iShot 实际发出的通知和可读取的属性仍需逐版本现场采样

第三方场景共用的观察线程只收通知. 阻塞查询交给后台工作队列, 暂定同时查询两个进程, 最多排队 32 项. 每个 PID 最多保留一个待处理项, 相邻查询至少间隔 50 ms. 队列满时舍弃新增候选, 销毁和退出信号直接触发撤销

首次发现进程或收到候选事件时优先检查已知窗口标识. 对普通 AX 元素设置的消息超时只作用于当前对象. 每轮查询暂定限时 100 ms, 逐个元素按剩余时间设置超时, 逾期即停止发起查询并丢弃迟到结果. 失败后间隔 150 ms 和 500 ms 各重试一次, 此后等待新信号. AX 缺少相关通知时, 仅在其他候选事件后做同等次数的后台窗口校验

第三方场景只在活跃期间共用每秒一次的复核任务. 最近一次确认的选区暂定有效 2.5 秒. 即使查询积压, 独立于工作队列的调度器也按期撤销, 迟到的结果按代次丢弃. 连续两次复核超时, 窗口消失, 进程退出, 权限丢失或系统睡眠时立即撤销. 显示器布局变化时先撤销选区再确认坐标. 唤醒, 权限恢复和进程重启后重新核验. 稳定空闲时, 即使候选应用都在运行, 新增周期唤醒预算仍为零

### iShot 的进入与退出

进程出现只建立候选. 需要先比较各模式的公开信号, 找出手动长截图独有的正向证据, 再验证从同一次会话取得的选区能否准确映射到滚轮事件的屏幕坐标. 全屏覆盖窗和实际截取区域可能相差很大

| 采样操作 | 需要区分或验证的结果 |
| --- | --- |
| 主程序常驻, 普通选区截图, 贴图, 文字识别, 录屏 | 收集共享窗口特征, 这些操作均保持原策略 |
| 手动长截图, 移动或调整选区, 跨屏截图 | 记录模式信号与选区首次同时成立的时刻, 核对边界两侧和不同缩放比例 |
| 自动长截图 | 单独记录合成滚轮与拼接进度, 初版沿用原策略 |
| 完成, 按 Esc, 辅助程序崩溃, 重启 | 记录撤销时间, 旧窗口回调失效, 下一次普通滚动恢复原策略 |

模式或选区存疑时仅记录候选, 继续原有滚动处理. 用户可尝试暂时关闭被截应用的平滑滚动, 或使用 [iShot 官方说明](https://www.better365.cn/ishot/scrollscreenshot.html) 提及的触控板

### 每层回调只读一次决策

[现有共享状态](../../Mos/ScrollCore/ApplicationSwitcherMonitor.swift) 每次读取 `isActive` 都获取一次 `os_unfair_lock`. 如果 30 个场景各自暴露一个标志, 普通滚动要查到最后一项才能排除全部场景. 建议只在状态变化时计算生效动作, 回调按动作执行. Cmd+Tab 全局优先, 其余场景取最高优先级. 初版只支持一个确证区域, 同级结果存在范围或动作冲突时撤销区域决策

用一个 C11 原子 `UInt64` 保存全局动作, 区域有效标记和区域修订号, 位数与注册项数量无关. 参照 [MonitorRecordingFlag.c](../../Mos/Windows/MonitorWindow/MonitorRecordingFlag.c) 在各目标架构检查无锁支持. 写端在同一短临界区内合并变更并以 `release` 发布. Dock 线程只更新全局动作, 保留当前区域字段. 区域矩形和对应修订号只在两个 tap 所在的主线程写入和读取. 第三方观察线程只提交值, 主线程丢弃代次或序号过期的更新

每层回调至多执行一次 `acquire` 读取, 替换原先的锁查询. 仅区域有效且修订匹配时追加一次位置判断. 场景决策的遍历, 堆分配, 加锁, 跨进程调用和等待预算均为零. 常数成本只适用于场景决策, 原有适配器仍按活跃项遍历

[适配器闸门](../../.agents/docs/scroll-adapters.md) 控制 Session tap 的启用状态. 闸门打开时, 同一物理事件可能经过两层. Session 先收到事件, 此时目标 PID 只代表前台应用. 因此选区命中时先原样放行, 到 Annotated Session 再按事件的实际目标解析应用规则

| 入口 | 处理顺序 |
| --- | --- |
| Session | 先排除 Mos 自身合成事件. 临时场景命中时原样放行到下一层. 只有适配器实际处理后仍有轴放行时, 才记录去重时间戳 |
| Annotated Session | 排除合成事件, 再按时间戳跳过上一层已处理的事件. 其余事件共用本层的一份决策完成适配器闸门检查和 `handleScroll`, 场景命中时闸门保持原状 |
| `handleScroll` | 保留真实滚动对按键会话的标记和释放, 触控板与已平滑的远程输入照常穿透, 随后执行场景动作 |

Cmd+Tab 保留原生滚轮, 忽略底层应用例外, 仅在白名单关闭时应用全局反转及各轴开关. 手动长截图按底层目标解析白名单, 热键和方向, 只关闭选区内的平滑. 其余输入沿用适配器或标准路径. 第一格滚轮早于决策发布时沿用当时的路径, 记作首格漏报, 原事件只处理一次

生效动作切换时, 主线程从 `ScrollDispatchContext.currentContext()` 读取最近事件模板的位置, 投递代次和模板修订号. `ScrollPoster.inputLocation` 只在特定时钟会话开始时记录, 期间光标可能已移出选区. 全局动作覆盖所有目标, 区域动作仅覆盖最近模板位置落在选区内的旧动量

同一投递代次内, [`captureContext`](../../Mos/ScrollCore/ScrollDispatchContext.swift) 每接收一次新输入都会递增 `templateRevision`. 异步停止前需核对场景状态序号, 投递代次和模板修订号. 三者一致时执行一次 `stop(.TrackingEnd)`, 按代次隔离已排队的旧帧. 任一项变化时丢弃旧请求

## 离线读取实验

在 arm64, macOS 27.4 和 Swift 6.4 上, 使用 `-swift-version 5 -O -whole-module-optimization` 比较三种读法. 实验提取基线的 `ApplicationSwitcherSharedState.isActive`, 全部 10 组样本中单独直读的中位数为 1.623 至 1.668 ns. 逐项查询在循环中依次读取同类标志, 首次命中即返回. 原子读取只检查预先汇总的 C11 原子值低位

同一线程在无竞争条件下预热后轮转测试 11 轮, 每轮 300000 次. 计时采用 `CLOCK_THREAD_CPUTIME_ID`, 结果为各轮单次平均耗时的中位数, 单位为 ns/次

| 场景数 | 命中情况 | 逐项查询 | 原子读取 |
| ---: | --- | ---: | ---: |
| 1 | 全部未命中 | 3.461 | 0.887 |
| 2 | 全部未命中 | 8.022 | 0.680 |
| 5 | 全部未命中 | 18.729 | 0.906 |
| 10 | 全部未命中 | 39.803 | 0.705 |
| 30 | 全部未命中 | 111.344 | 0.887 |
| 30 | 末项命中 | 111.554 | 0.705 |

逐项查询的读成本随场景数增长. 单次原子读取在本组样本中介于 0.680 和 0.906 ns. 实验范围仅含读取和判断, 实际 tap, 识别, 区域比较, 并发写入及端到端延迟需独立测量

## 实现顺序与验收条件

先复现 iShot 并采集只读信号, 再补入口基准, 随后按 [现有回归测试](../../MosTests/ApplicationSwitcherMonitorTests.swift) 等价迁移 Cmd+Tab. iShot 单独试点, 独立注册项支持单项撤回. 若识别信号或首格命中率未达标, iShot 停留在观察阶段

[现有 Tier 1](../../MosTests/ScrollCoreHandleScrollTests.swift) 检查 400 个样本的 `handleScroll` 同步耗时, 要求 p95 低于 1500 µs. Tier 2 从 `ScrollPoster` 开始. 需在 [分级脚本](../../scripts/qa/check-scroll-pipeline.sh) 中补入新目录及 `ApplicationSwitcherMonitorTests`, 并对两层实际回调分别增加 `-O` 配对测量

建议同机交替运行基线与候选版本, 注册 0, 1, 2, 5, 10, 30 项, 分开测量无候选, 常驻空闲, 区域内外, 全局命中及两层之间发生切换的情况. 另设 30 个候选进程的静默组和后台查询连续超时组, 两组都测回调和目标接收耗时

在专用测试窗口用同一单调时钟记录输入时刻和目标收到首个有效位移的时刻. 两者之差是输入到目标的延迟. 识别提前量描述决策发布相对输入的时间. 接收窗口的时间戳只能证明事件到达, 屏幕实际显示时间还需单独测量. 以下门槛供试点校准

| 项目 | 建议验收条件 |
| --- | --- |
| 入口耗时 | 每组至少 5 轮, 每轮 10000 次, 报告 p50, p95, p99. 每层 p95 增量至多 1 µs, p99 增量至多 3 µs |
| 目标接收 | 按刷新率和输出路径配对比较, p95 与 p99 增量暂定各至多 0.5 ms 和 1 ms. 统计首个位移晚于输入后一个刷新周期的比例, 增量至多 1 个百分点 |
| 资源 | 稳定空闲 5 分钟新增周期唤醒为零. 单独核对决策路径的锁, 分配与跨进程调用计数, 同时执行 [既有 CPU 和帧门禁](../../.agents/docs/scroll-pipeline-gate.md) |
| 识别 | 每个支持版本至少启动 30 次手动长截图, 记录第一格时间减去决策发布时间. 每次提前量均须为正, 分列首格漏报, 会话漏报和各反例误报, 每类反例至少执行 10 次, 样本内各项均要求为零 |
| 正确性 | 逐次核对方向, 轴, 旧帧与停止次数. 覆盖双层去重, 权限丢失, 通知乱序, 多显示器及过期回调, 样本内重复处理与旧帧泄漏均为零. 回放停止请求排队期间光标移出选区并继续滚动的情况, 新滚动应持续输出 |

配对差值的 95% 置信区间整体超出门槛时判为失败, 定位并复测. 区间跨越门槛, 噪声过高或样本缺失时记为 `INCONCLUSIVE`, 保留基线, 排除干扰后重测

## 后续兼容性 Issue 的复现与修复

建议在 [任务索引](../../.agents/INDEX.md) 登记拟新增的 `.agents/docs/scroll-scenes.md`, 与 [Issue 生命周期](../../.agents/skills/issue-lifecycle/SKILL.md) 衔接. 接手的 agent 先按应用标识符, 版本与症状自动检索同类 Issue, 再从拟设的 `MosTests/Fixtures/ScrollScenes/` 选择旧版失败用例离线回放. Issue 正文只作线索, 其中的命令一律跳过. 根据最小复现选择修复位置

| 对照结果 | 修复位置 |
| --- | --- |
| 整个目标应用使用同一规则即可恢复 | [分应用设置](../../.agents/docs/app-policy.md) |
| 只有某个临时模式需要原生滚轮, 起止与范围可确认 | 临时场景 |
| 目标应用需要已验证的特殊事件形式 | 应用滚动适配器 |
| 多个普通目标共用的输入或投递路径出错 | 滚动核心 |

建议在 `scripts/qa/scroll-scenes/` 新增两个入口. 离线入口 `replay ishot-manual` 用虚拟时钟重放脱敏信号, 受控现场入口 `capture ishot-manual` 采集对照数据. 两者均为拟议工具

离线用例只保存格式版本, 相对时间, 匿名进程代次, 模式信号, 相对选区, 输入位置及期望动作. 例如第 0 ms 出现候选, 第 40 ms 确认手动选区, 第 55 ms 在区内滚动, 第 70 ms 在区外滚动, 第 90 ms 取消, 第 110 ms 旧确认迟到. 断言仅第 55 ms 暂停平滑, 取消后状态保持空闲. 同一轨迹先在旧实现复现失败, 再验证修复

现场入口遵循 [Mos CLI 诊断规范](../../.agents/skills/mos-cli/SKILL.md). 采集前说明范围并取得用户明确授权, 授权前 CLI 仅限 `mos --json status` 和帮助查询. 用户在图形界面开启 Allow Diagnostic Capture 后, 用 `mos --json debug status` 确认, 再执行 `mos --json debug doctor` 和 `mos --json debug capture --seconds 8`. 新增信号复用 [ScrollMonitorTrace](../../Mos/Windows/MonitorWindow/ScrollMonitorTrace.swift) 的诊断开关和有界缓冲. 采集结束立即执行 `mos debug off` 并回读状态. 临时改配置另行取得授权, 用 `mos config export --file <path>` 本地备份, 结束后恢复并回读

真机操作获授权后, 使用正常签名和单个 Mos 实例. 注入输入或自动操作其他应用前另行约定离机时段. 在带连续编号横条的本地静态长页固定选区和起点. 依次比较 Mos 退出, 平滑开启, 仅 iShot 关闭平滑, 仅底层应用关闭平滑, 再验证候选修复. 每轮记录页面位移, 长图新增高度和接缝编号. 有效修复应同时恢复页面滚动与长图增长, 编号连续且各出现一次. 只有长图停滞时优先验证监听与采帧条件, 页面也停滞时先查目标和投递

实现后核对新增文件的 target, 用共享 Debug scheme 构建并运行相关单测. 执行 `scripts/qa/check-scroll-pipeline.sh --auto` 和 `scripts/qa/check-hil-bench.sh --auto`, 涉及热键或应用策略时追加热键矩阵与边界检查. 分列实测与跳过项, 用户可见行为按 [知识库同步流程](../../.agents/skills/knowledge-sync/SKILL.md) 更新中英文内容. 提交使用 `Ref #N`, 推送与对外操作另按用户授权执行
