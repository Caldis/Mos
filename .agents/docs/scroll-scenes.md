# 滚动场景

本页供处理滚轮兼容性 Issue 的开发者和 agent 使用. [场景目录](../../Mos/ScrollCore/Scenes/ScrollSceneCatalog.swift) 统一注册全局切换器, 临时区域与应用窗口适配器. 整个应用共用的设置走 [分应用策略](app-policy.md), 特定形式的合成帧复用 [滚动适配器](scroll-adapters.md) 的输出接口

## 路由顺序与扩展范围

| 顺序 | 命中条件 | 接入位置 |
| --- | --- | --- |
| 1 | Cmd+Tab 应用切换器可见 | `ApplicationSwitcherMonitor` 独立观察 Dock, 发布全局原生滚轮动作 |
| 2 | 光标命中当前有效区域 | `ScrollSceneCatalog` 注册 iShot 手动长截图和 Dock 文件夹网格, `ScrollSceneCoordinator` 解析目标与输出端 |
| 3 | 应用适配器命中目标窗口 | `ScrollSceneCatalog` 注册 [iPhone 镜像适配器](../../Mos/ScrollCore/Adapters/IPhoneMirroring/IPhoneMirroringAdapter.swift), 核对最上层窗口与虚拟触控板就绪状态 |
| 4 | 常规窗口 | `ScrollCore` 在 Annotated Session 层处理滚轮 |

场景定义随应用编译. [开关](../../Mos/Options/ScrollSceneSettings.swift) 默认全开, 仅在滚动启用和配置变化时重建目录. `ScrollSceneCoordinator` 按运行中的应用和启用的规则更新观察器, 保留规则未变的进程会话. 关闭区域时撤销匹配和待执行的探测, 在途探测按会话身份丢弃过期结果. Cmd+Tab 仍使用独立线程, 其开关控制观察线程的生命周期

区域和应用适配器共用 `ScrollAdapterCenter` 的 Session tap. 仅应用适配器激活时运行刷新定时器. 关闭 iPhone 镜像适配器时先结束该窗口的在途手势, 投递队列排空后释放旧实例的虚拟触控板引用. 其他输出端独立持有的引用继续有效. 所有场景关闭时只保留常规路径, 旧系统的 Launchpad 分页判断仍生效

区域探测在滚轮回调外完成. 当前只发布一个最高优先级区域, 光标位于该区域外时继续匹配应用适配器和常规路径. 同时支持多个独立选区需要扩展发布结构和目标选择

## 场景开关

[Mos CLI](../skills/mos-cli/SKILL.md) 提供全局开关. 用 `mos --json get scenes.iShotManual` 记录原值, 用 `mos --live set scenes.iShotManual=false` 关闭指定处理. 检查选区内外的滚动, 再恢复原值并回读. 现有配置缺少某个键时该场景默认启用, 选择随偏好持久化并参与配置导入和导出

| 设置键 | 场景 | 关闭时释放的资源 |
| --- | --- | --- |
| `scenes.cmdTab` | 应用切换器 | Dock 切换器观察线程与全局状态 |
| `scenes.iShotManual` | iShot 手动长截图 | 选区探测和下层窗口路由 |
| `scenes.dockGrid` | Dock 文件夹网格 | 网格探测和像素输出 |
| `scenes.iPhoneMirroring` | iPhone 镜像 | 窗口适配器, 刷新定时器和虚拟触控板引用 |

`Options.shared.scenes` 按 `ScrollSceneID` 读写. 多项编辑在同一个 `performBatchUpdate` 事务内发布一次 `.scenes` 变更, 使用相同值时沿用当前目录. `OptionsSchema` 从场景标识生成存储绑定, `CLIOptionRegistry` 提供帮助文案. 新增场景时同步补充系统门槛, 路由优先级, 关闭与重启用例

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
| iPhone 镜像 | macOS 15 及以上, 镜像进程存活, 光标命中顶层窗口, 虚拟触控板就绪 | 复用带阶段的触控板输出. 分开验证窗口命中, 资源引用与手机端手势 |
| iShot 手动长截图 | `Annotation` 窗口中的宽高字段, 垂直拼接进度和居中按钮. 首格后沿用同一会话的选区 | Session 按选区下方单一窗口的应用规则处理方向. 底页和长图同时增长. 多个窗口交叠时保留原始输入. 采集进程自身的滚轮沿用原管线 |
| Dock 文件夹网格 | 焦点为 `AXGrid`, 上级依次为滚动区域, 组和子角色为 `AXFolderDockItem` 的 `AXDockItem` | 网格内按 Dock 的平滑和方向设置处理. 检查单次滚轮的连续位移, 移出和关闭后的底页位移为零, 下一格恢复原管线 |

macOS 26 之前还要求文件夹所属的 `AXList` 是 Dock 唯一的顶层元素, 且焦点变化, 元素创建和销毁三项通知均已订阅. 遇到其他顶层界面或缺失证据时沿用标准路径的 Launchpad 分页判断. 旧机验收覆盖文件夹网格, Launchpad 首页和内部分组, 网格滚动中直接切换 Launchpad, 返回网格后的首格. 分别记录网格位移与翻页次数

收到 Dock 焦点变更或旧系统界面切换通知时立即撤销网格区域, 后台重新确认焦点及范围. [DockGridOutput](../../Mos/ScrollCore/Scenes/DockGridOutput.swift) 在投递队列上累积各轴的小数点位移, 核对输入位置与当前光标后发送 Session 像素帧. Annotated Session 拦截带有该标记的帧, 包括网格关闭后到达的帧

iShot 3.0.0 可在点击长截图时提示常规版 Mos 冲突. 该提示早于第一格滚轮, 记录为启动冲突. 可进入长截图的版本再检查滚动和拼接. 区域按钮中心推算的坐标有约 1 点取整误差

## 接入与验证

- 在 `ScrollSceneID` 新增标识, 在 `ScrollSceneCatalog` 注册对应行为. 区域规则在 `ScrollSceneRegions.swift` 声明系统门槛, 候选 bundle, 通知, 优先级和识别函数. `ownerAdapter` 使用场景所属应用的输出端, `underlyingNative` 使用下层窗口的原生滚轮. 需要专用输出时, 注册区域规则时提供工厂, `ScrollSceneCatalog.route(for:)` 在区域变化时创建输出端. 普通窗口, 同类模式, 旧系统, 缺失证据与退出都要有反例
- `ScrollSceneCoordinator` 按进程共享区域观察器, 工作队列并发上限为 2, 排队上限为 32. 每次 AX 探测预算为 100 ms. 同一进程请求间隔至少 50 ms. 失败后按 150 ms 和 500 ms 重试, Dock 网格首次失败即撤销, iShot 连续两次失败撤销. 仅活跃区域每秒复核, 2.5 秒到期
- Cmd+Tab 使用独立的 Dock 观察线程. 区域结果在主线程合并, 最高优先级的同级冲突回落到标准路径. 每层 tap 至多一次原子读取. 事件路径只消费已发布的动作和范围. Session 和适配器共用一个 tap, Annotated Session 按时间戳去重
- `scripts/qa/scroll-scenes/run.sh bench` 使用优化构建测量预先汇总后的决策读取, 对照旧的单锁读法. 列值为每批 256 次读取的均摊时间分位数. [滚动门禁](scroll-pipeline-gate.md) 另测插值, 帧时序和资源. 目标接收延迟需在本地测试页单独配对测量
- 执行 Debug 构建, `scripts/qa/check-scroll-pipeline.sh --auto` 和适用的热键与设备验证. 规则移除时同步删除对应目录项和专用探测逻辑, 保留跨场景回归用例
