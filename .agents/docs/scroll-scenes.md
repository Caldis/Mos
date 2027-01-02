# 临时滚动场景

本页供处理滚轮兼容性 Issue 的开发者和 agent 使用. [场景目录](../../Mos/ScrollCore/Scenes/ScrollSceneCatalog.swift) 管理有明确范围和起止信号的原生滚动. 整个应用共用的设置走 [分应用策略](app-policy.md), 需要合成其他事件形式的目标走 [滚动适配器](scroll-adapters.md)

## 分诊与复现

1. 按 [Issue 生命周期](../skills/issue-lifecycle/SKILL.md) 检索应用名, 版本, 症状与关联评论. 分开记录启动冲突, 滚轮方向, 页面位移与第三方工具的处理结果
2. 在仓库根目录执行 `scripts/qa/scroll-scenes/run.sh replay ishot-manual`. 用脱敏轨迹重现已有路径, 为新问题增加失败断言. 现场自动化需要先按根目录 AGENTS.md 取得对应授权和离机时段
3. 对比 Mos 退出, 普通平滑, 标准层原生滚轮与 Session 层原生滚轮. 测试页使用连续编号的长列表. 同时记录首格方向, 底页位移, 选区内外, 取消后的首格与旧动量. 正常签名的 Mos 实例同时只运行一个
4. 现场授权包含读取 iShot 窗口时, 执行 `scripts/qa/scroll-scenes/run.sh capture ishot-manual --live`. 该入口只读 8 秒辅助功能属性, 输出 JSON 到标准输出. 在临时目录保存轨迹后, 执行 `scripts/qa/scroll-scenes/run.sh replay <path>` 检查识别时间线. Mos 内部事件诊断另按 [Mos CLI](../skills/mos-cli/SKILL.md) 取得授权
5. 结束时取消测试选区, 恢复应用, 前台窗口和光标. 分开报告对照结果, 版本限制和缺失样本

轨迹格式见 [v1 样本](../../scripts/qa/scroll-scenes/fixtures/ishot-manual.json). 时间单位为 ms, `generation` 表示匿名会话代次, `button` 是相对窗口的矩形, `progress` 表示垂直进度信号. 采集只提供观察值. 在复现样本中补充 `inside`, `ownerInput`, `global` 和 `expect` 以检查动作. 原始 PID, 窗口标题, 截图和偏好数据留在测试范围之外

## 已知信号与处理位置

| 场景 | 确认信号 | 动作与现场判据 |
| --- | --- | --- |
| Cmd+Tab | Dock 的 `AXProcessSwitcherList` | 全局优先. Annotated Session 使用原始滚轮和全局方向, 白名单开启时保留原方向. 选中项变化, 底页位移为零 |
| iShot 手动长截图 | `Annotation` 窗口中的宽高字段, 垂直拼接进度和居中按钮. 首格后沿用同一会话的选区 | Session 按选区下方单一窗口的应用规则处理方向. 底页和长图同时增长. 多个窗口交叠时保留原始输入. 采集进程自身的滚轮沿用原管线 |
| Dock 文件夹网格 | 焦点为 `AXGrid`, 上级依次为滚动区域, 组和文件夹项目 | 只在滚动区域内按 Dock 的方向设置处理原生步进. 检查网格项目的纵坐标, 退出后恢复原管线 |

iShot 3.0.0 可在点击长截图时提示常规版 Mos 冲突. 该提示早于第一格滚轮, 记录为启动冲突. 可进入长截图的版本再检查滚动和拼接. 区域按钮中心推算的坐标有约 1 点取整误差

## 接入与验证

- 在 `ScrollSceneCatalog` 增加标识, 系统门槛, 候选 bundle, 通知, 优先级和识别函数. 区分按场景所属应用处理的 `ownerNative` 与按下层窗口处理的 `underlyingNative`. 普通窗口, 同类模式, 缺失证据与退出都要有反例
- `ScrollSceneCoordinator` 按进程共享区域观察器, 工作队列并发上限为 2, 排队上限为 32. 每次 AX 探测预算为 100 ms. 同一进程请求间隔至少 50 ms. 失败后按 150 ms 和 500 ms 重试, 连续两次失败撤销区域. 仅活跃区域每秒复核, 2.5 秒到期
- Cmd+Tab 使用独立的 Dock 观察线程. 区域结果在主线程合并, 最高优先级的同级冲突回落到标准路径. 每层 tap 至多一次原子读取. 事件路径只消费已发布的动作和范围. Session 和适配器共用一个 tap, Annotated Session 按时间戳去重
- `scripts/qa/scroll-scenes/run.sh bench` 使用优化构建测量预先汇总后的决策读取, 对照旧的单锁读法. 列值为每批 256 次读取的均摊时间分位数. [滚动门禁](scroll-pipeline-gate.md) 另测插值, 帧时序和资源. 目标接收延迟需在本地测试页单独配对测量
- 执行 Debug 构建, `scripts/qa/check-scroll-pipeline.sh --auto` 和适用的热键与设备验证. 规则移除时同步删除对应目录项和专用探测逻辑, 保留跨场景回归用例
