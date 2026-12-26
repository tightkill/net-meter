# NetMeter — macOS 上网流量监控

菜单栏常驻的流量监控小工具。当前完成 **M6**：实时速率 + 持久化 + 应用/目标/域名归因 + 时间线图表 + 阈值提醒。

完整设计见 [`docs/方案设计.md`](docs/方案设计.md)。

## 截图

主窗口（深色主题）：

**概览**

![概览](docs/screenshots/main_overview_dark.png)

**时间线**

![时间线](docs/screenshots/main_timeline_dark.png)

**应用排行**

![应用排行](docs/screenshots/main_apps_dark.png)

**网络目标**

![网络目标](docs/screenshots/main_hosts_dark.png)

**设置**

![设置](docs/screenshots/main_settings_dark.png)

菜单栏弹窗：

**深色**

![菜单栏弹窗（深色）](docs/screenshots/menubar_dark.png)

**浅色**

![菜单栏弹窗（浅色）](docs/screenshots/menubar_light.png)

浅色主题的主窗口截图见 `docs/screenshots/`（`main_*_light.png`）。

## 当前能力（M6）

- 菜单栏实时显示上下行速率（1 秒刷新）
- 点击弹出面板：大号速率、60 秒曲线、本次运行累计、今日与近 7 天，一个入口进主窗口
- **单窗口分区**：概览 / 时间线 / 应用排行 / 网络目标 / 设置，左侧边栏切换
- 分钟桶落盘到 SQLite，重启后历史不丢
- **应用排行**：每 2 秒采样一次 `nettop`，按进程归因到 bundle
- **网络目标**：按对端 IP 聚合，展示真实域名（TLS SNI / DNS 应答）、PTR、ASN 与组织
- **流量时间线**：堆叠面积图，今日 / 近 7 天 / 近 30 天，按总量、应用或目标拆分，拖动查看某一时刻，支持导出 CSV
- **阈值提醒**：速率超过阈值时菜单栏变橙并发系统通知（带滞回与冷却）
- **自定义分组**：用 `域名后缀 => 名称` 的规则把目标归到自己定义的组里
- **历史记录管理**：设置页查看数据库大小与记录范围，可按「保留最近 7 / 30 / 90 天」清理或清空全部，并立即压缩数据库文件
- 「未归属」行显式展示网卡总量减去应用合计的差额（短连接漏采、内核流量）
- 单进程菜单栏应用（`LSUIElement`，不占 Dock）

**QUIC 尚未支持**：QUIC Initial 包里的 SNI 被 AEAD 加密，要读它得实现 QUIC 包解析 + HKDF + AEAD，
成本与收益不匹配。走 QUIC 的流量只能归到 IP / ASN 层。

## 权限

抓域名需要读取 `/dev/bpf*`。当前用户必须在 `access_bpf` 组里（macOS 默认不给）：

```bash
sudo dseditgroup -o edit -a "$USER" -t user access_bpf
```

**不需要 root、不需要后台守护进程、不需要签名公证。** 退出登录重新进入后生效。
不在该组时应用照常运行，只是域名列退化为 PTR / ASN / IP，目标窗口页脚会提示无抓包权限。

## 设置

主窗口左侧的「设置」分区提供三组配置，前两组存在 `UserDefaults`（`com.mac-utils.netmeter`）：
- **阈值提醒**：阈值 1–100 MB/s、冷却 1–60 分钟。按下行/上行中较大的一侧判断，
  带 20% 滞回（回落到阈值 80% 才熄灭），菜单栏变橙是即时的，系统通知需要授权。
- **自定义分组**：每行 `域名后缀 => 分组名`，`#` 开头为注释。匹配最长后缀，
  例如同时写 `google.com => Google` 与 `video.google.com => Video`，
  `a.video.google.com` 会归到 Video。规则只影响「网络目标」窗口的按域名聚合。
- **历史记录**：展示数据库大小、记录数与数据范围，可按保留最近 7 / 30 / 90 天清理
  （保留今天及之前 N−1 天）或清空全部。清理会删除更早的分钟/小时桶及其孤立的维度行，
  随后执行 `VACUUM` 与 WAL 截断回收磁盘空间，操作前需要二次确认且不可恢复。

## 技术栈

| 层 | 选型 |
|---|---|
| 语言 | Swift 6（strict concurrency） |
| UI | SwiftUI + `MenuBarExtra` + `Window` + Swift Charts |
| 网卡采样 | `sysctl(NET_RT_IFLIST2)`，1 秒，无第三方依赖 |
| 进程采样 | `nettop -x -n -l 1` 子进程，2 秒，单次约 30 ms |
| 域名抓包 | `libpcap`（系统自带），BPF 过滤 DNS 应答与 TLS 握手首包 |
| 目标反查 | `getnameinfo`（PTR）+ `dig` 查 Team Cymru 的 TXT 记录（ASN） |
| 存储 | 系统 `libsqlite3`（`import SQLite3`），自写 200 行封装，无 ORM |
| 构建 | Swift Package Manager |

零第三方依赖：`swift build` 不需要联网解析包。

## 运行

```bash
swift build
bash Resources/package_app.sh
open .build/NetMeter.app
```

菜单栏会出现 `↓8.4MB/s ↑1.2MB/s`，点击查看详情。

### 测试

`XCTest` 只随 Xcode 提供。若 `xcode-select` 指向 Command Line Tools，需要指定开发者目录：

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

覆盖：速率差分（首次基线、平滑、32 位回绕、接口切换、睡眠中断）、分钟聚合、SQLite 写入/查询/汇总/保留期、
字节格式化，以及与 `netstat -ib` 的里程计交叉验证。

README 里的界面截图由离屏快照测试生成（临时库 + 示例数据，不读写线上数据库；约 80 秒，等 60 秒实时曲线填满）：

```bash
NETMETER_SNAPSHOT_DIR=docs/screenshots \
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
swift test --disable-sandbox --filter SnapshotTests
```

### 构建异常

若 `swift build` 报 `sandbox-exec: sandbox_apply: Operation not permitted`（常见于被外层沙箱包裹的终端、CI），改用：

```bash
swift build --build-system native --disable-sandbox
```

另：Command Line Tools 的 SDK 不带 SwiftUI 宏插件，代码里用 `@State` 会报
`external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`。
本项目因此把视图状态放在 `TrafficMonitor` 里而不是本地 `@State`。若要用 `@State`，改用 Xcode 工具链构建。

## 统计口径

- **只统计 `en*`**：排除 `lo0`、`awdl*`、`utun*`、`bridge*`、`anpi*`，避免 VPN 与回环重复计数。
- **逐接口差分**：每个接口是独立里程计，先各自求差再求和。
- **32 位回绕**：`NET_RT_IFLIST2` 的字节计数实测只有低 32 位（约 4.29 GB 回绕），
  差分遇负值按 `+2³²` 补偿；若补偿后超过「间隔 × 10 Gbps」则判定为接口重建，按 0 处理。
- **累计只来自增量**：界面上的「本次运行」是逐秒增量累加，不读取网卡绝对值。
- **应用归因排除回环**：`nettop` 能看到 `127.0.0.1` 的本地连接，但它不产生网卡流量，
  不过滤会让应用合计超过网卡总量（实测 4.26 MB vs 3.07 MB）。监听 socket 也一并排除。
- **首次见到的连接不计入**：应用启动时，长连接已累积的字节只作基线，避免启动瞬间冒尖峰。
- **代理 / 隧道模式的已知偏差**：走系统代理时，应用的流量先到 `127.0.0.1:7890`，
  这段被回环过滤掉，出口流量记在代理进程名下；TUN 模式下应用走 `utun`、代理走 `en0`，
  两边都会计一次。两种情况都会让「应用合计」与「网卡总量」对不齐，界面上以「未归属」兜底。
- **目标归因四级降级**：TLS SNI → DNS 应答 → PTR 反查 → 显示 IP；ASN / 组织由 Team Cymru 补齐。
  域名带来源标记，优先级低的来源不会覆盖优先级高的（例如后来的 DNS 应答不会冲掉 SNI）。
- **抓包只看首包**：SNI 在 ClientHello 里，DNS 只解析应答；畸形包一律丢弃，不重组 TCP 流。
- **PTR 覆盖率天然偏低**：大量服务器不提供反向记录（实测 53 个目标里只有 2 个有 PTR）。
  域名列以抓包结果为主，PTR 只作兜底。
- **DNS 是否可见取决于解析路径**：直连公共 DNS 的查询与应答会在 `en0` 上被抓到
  （实测 `example.com → 104.20.23.154` 以 DNS 来源落库）；若系统解析器被代理接管，
  这部分报文不出现在 `en0`，此时靠 SNI 兜底。两种路径都已验证，不是解析器缺陷。

## 存储

数据落在 `~/Library/Application Support/NetMeter/metrics.db`（SQLite，WAL 模式）。

| 表 | 内容 |
|---|---|
| `iface` | 网卡维度（`en0` / `en5` …） |
| `iface_bucket` | 网卡时间桶：`resolution` 60 分钟 / 3600 小时 |
| `app` | 应用维度：`key` 为 bundle id，退化时用可执行路径 |
| `app_bucket` | 应用时间桶，结构与 `iface_bucket` 同构 |
| `host` | 目标维度：地址 + 抓包域名 + PTR + ASN + 组织 |
| `host_bucket` | 目标时间桶，同构 |
| `meta` | 版本等元信息 |

- **写入**：逐秒增量先进内存分钟桶，每 5 秒把「已走完的分钟」批量落盘；同一分钟多次写入按累加处理。
- **汇总**：启动时与每小时把分钟桶汇总成小时桶（只汇总整小时都还在保留期内的时段，避免分钟被删后把小时改小）。
- **保留期**：分钟桶 3 天、小时桶 180 天；也可在设置页手动清理更早或全部记录。
- **界面数字不依赖冲刷节奏**：今日 = 库内合计 + 内存里未落盘的增量，所以面板上是实时的。

## 目录结构

```
netmeter/
├── Package.swift
├── Resources/
│   ├── package_app.sh
│   ├── generate_app_icon.swift        # 生成 AppIcon.iconset 与 AppIcon.icns
│   └── AppIcon.icns
├── docs/
│   ├── 方案设计.md
│   └── screenshots/                   # README 界面快照（深色 / 浅色）
├── Sources/
│   ├── CPcap/                         # libpcap 系统模块（module.modulemap + shim.h）
│   └── NetMeter/
│       ├── App/NetMeterApp.swift      # @main，MenuBarExtra + 主窗口
│       ├── Services/
│       │   ├── InterfaceSampler.swift # sysctl 采样
│       │   ├── RateAccumulator.swift  # 差分 + 平滑 + 回绕处理（纯逻辑，可单测）
│       │   ├── NettopParser.swift     # nettop 文本 → 进程/连接（纯逻辑，可单测）
│       │   ├── FlowDiff.swift         # 连接级累计 → 每轮增量（纯逻辑，可单测）
│       │   ├── FlowCollector.swift    # 2 秒一次拉起 nettop，后台解析
│       │   ├── EndpointParser.swift   # 对端地址解析 + 可注册域归并
│       │   ├── AppResolver.swift      # pid → bundle id / 名称
│       │   ├── HostResolver.swift     # PTR 反查（getnameinfo）
│       │   ├── ASNResolver.swift      # Team Cymru DNS 查 ASN / 组织
│       │   ├── PacketParsers.swift    # DNS 应答 / TLS SNI 解析（纯逻辑，可单测）
│       │   ├── DomainCollector.swift  # libpcap 抓包循环
│       │   ├── AlertGate.swift        # 阈值状态机（滞回 + 冷却，纯逻辑）
│       │   ├── GroupingRules.swift    # 自定义分组规则解析与匹配（纯逻辑）
│       │   └── MinuteAggregator.swift # 增量 → 分钟桶，网卡/应用/目标共用
│       ├── Storage/
│       │   ├── SQLiteDatabase.swift   # libsqlite3 最小封装
│       │   ├── Store.swift            # 建表 / 写入 / 查询 / 汇总 / 清理
│       │   └── Timeline.swift         # 时间线模型 + CSV 导出
│       ├── Settings/SettingsStore.swift # UserDefaults 配置 + 通知权限
│       ├── ViewModels/TrafficMonitor.swift
│       ├── Utilities/ByteFormat.swift
│       └── Views/
│           ├── MainWindowView.swift   # 单窗口 + 侧边栏导航
│           ├── OverviewPane.swift     # 概览
│           ├── TimelinePane.swift     # 堆叠面积图 + 悬停 + CSV
│           ├── AppsPane.swift         # 应用排行
│           ├── HostsPane.swift        # 网络目标
│           ├── SettingsPane.swift     # 设置
│           ├── MenuBarContent.swift   # 菜单栏标签与弹窗
│           ├── Theme.swift            # 配色、卡片、徽标等公共视觉组件
│           └── Sparkline.swift
└── Tests/NetMeterTests/               # 逻辑单测 + SnapshotTests（README 截图）

## 许可证

MIT
