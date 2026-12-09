# macOS 桌面端「Infisical 自部署」编排壳 — 调研与方案

定位（已确认的用户意图）：**不做服务端**。做一个 macOS 编排壳 + 运行时宿主；Infisical 服务端代码/镜像一律 fetch 拉取与更新；密钥走 Keychain；输出/备份走 iCloud；并支持 SSH key 导出。

## 0. 本机事实（实测，决定哪些路线当场可跑）

| 项 | 值 | 影响 |
|---|---|---|
| 系统 / 架构 | macOS 27.2.1，arm64，`kern.hv_support=1` | R2（Apple 容器栈，要求 macOS 26+ / Apple silicon / 虚拟化可用）**当场满足** |
| Node | v24.22.2 | 低于上游 `engines.node: ">=26.0.0"` → **不能本机直跑官方 backend**（R3 必须自带 Node 26） |
| Swift / Xcode | Swift 6.4.2（Xcode 工具链在） | Swift 壳（SwiftUI 菜单栏 + WKWebView + `apple/containerization` SwiftPM）零额外安装 |
| Rust | 无 cargo | Tauri 路线要先装工具链 → 排除（且 Swift 已在） |
| 容器 | `docker` CLI 在 `/usr/local/bin/docker`；`orb` 在 `/opt/homebrew/bin/orb`；无 podman/colima/lima/`container` | R1 有现成抓手（OrbStack 提供 docker CLI + socket），但 daemon 需 `orb start`；R2 需先装 `container`（或直接用 SwiftPM 库） |
| PG / Valkey / age | 三者本机都未安装 | 印证"运行时与依赖必须由我们 fetch"，不能假设用户机器上有 |
| iCloud Drive | `~/Library/Mobile Documents/com~apple~CloudDocs` 存在 | 非沙盒壳可直接写 iCloud Drive（备份件落地路径可用） |

## 1. 自部署的硬约束（一手来源，已核对）

| 项 | 事实 | 来源 |
|---|---|---|
| 最小配置 | 至少要 `ENCRYPTION_KEY`、`AUTH_SECRET`、`DB_CONNECTION_URI`、`REDIS_URL` | infisical.com/docs/self-hosting/configuration/envars.md:9 |
| 数据库 | PostgreSQL 是**唯一**支持的 DB（测试于 PG16，建议 ≥14）。无 SQLite 路径 | requirements.md「PostgreSQL is the only database supported」 |
| Redis | **强制**。文档：「Infisical treats Redis as a required, persistent datastore… An instance refuses to start unless a Redis connection is configured」 | requirements.md；envars.md:437 |
| Redis 代码证据 | env schema 硬 refine：`REDIS_URL` / `REDIS_SENTINEL_HOSTS` / `REDIS_CLUSTER_HOSTS` 三者必须有一个，否则不启动；`buildRedisFromConfig` 只有 URL/Cluster/Sentinel 三条分支，**没有内存实现** | `backend/src/lib/config/env.ts:822-824`；`backend/src/lib/config/redis.ts` |
| 队列能否离开 Redis | 不能（至少当前 main）。队列工厂 `queueServiceFactory` 无条件 `buildRedisFromConfig(...)`；`USE_PG_QUEUE`/`SHOULD_INIT_PG_QUEUE` 在 schema 里存在但 `queue/queue-service.ts` 全文未引用 | `backend/src/queue/queue-service.ts:774-776`；`env.ts:720-721` |
| 运行时 | `engines.node: ">=26.0.0"`，stable tag `v0.167.23` 同样是 ≥26。本机是 Node 24.22 → 不能作为服务端运行时（容器内自带） | `backend/package.json`；GitHub releases |
| 端口 | 打包构建默认 8080（`IS_PACKAGED ? 8080 : 4000`；`IS_PACKAGED` 仍只认 `process.pkg`，属遗留判断） | `env.ts:36,274` |
| 进程形态 | 单入口 `dist/main.mjs`（tsdown 打包，ESM、unbundle、target node26）；`INFISICAL_RUN_MODES` 逗号分隔决定本进程承担哪些职责（api / worker / …），默认全部 → **单进程可全包** | `backend/tsdown.config.ts`；`env.ts:42-61,485` |
| 无头初始化 | 不需要前端即可建实例：`INSTANCE_SETUP_TOKEN`(6–32 字符) + `POST /api/v1/admin/bootstrap-instance`；健康检查 `GET /api/status` → `{"message":"Ok"}` | envars.md:55-62；`backend/e2e-test/api-run-modes.spec.ts:28-31` |
| 可选依赖 | SMTP、ClickHouse、独立审计库都是可选（bootstrap 只对 SMTP 连接做"打印失败"处理，不致命） | `backend/src/server/boot-strap-check.ts` |
| 无官方 macOS 服务端包 | native 包只有 Linux/AMD64，明确不支持 macOS；仓库 workflow 里没有可复用的单文件打包配方（构建产物就是 `dist/main.mjs` + node_modules） | self-hosting native/linux-package 文档；`.github/workflows/*` |
| 上游节奏 | `v0.167.19 → v0.167.23` 共 5 个 release，2 天内；knex 迁移 **685** 个 | GitHub releases API；`backend/src/db/migrations/` 计数 |

结论性判断：
- 「客户端即服务器」在技术上=在本机跑官方服务端，单进程即可（run modes 全开），PG + Redis 两个伴生进程/容器不可省。
- **API 面极大**：CE router 文件 324 个（v1 301 / v2 17 / v3 5 / v4 1）+ EE 118 个，共 465 个路由文件。自研兼容层不是"编排壳"能做掉的事 → 支持现在这个定位。（INFERENCE：端点数按每文件 3–8 个估算为数百到一千+，未逐个统计。）

## 2. 许可（决定"必须 fetch，不能内置源码"）

- 仓库主体 **MIT**；但 `backend/src/ee/**`（1389 个文件）是 Enterprise 许可，明文：*"it is forbidden to copy, merge, publish, distribute, sublicense, and/or sell the Software"*，生产使用需订阅。**我们的 .app 不得内嵌 ee/ 源码**。让运行时从官方渠道拉官方镜像，我们不重分发源码 → 这条线干净。
- Redis：7.2 及以前 BSD-3；7.4 起 RSALv2/SSPLv1；8.0 起三许可含 AGPLv3（redis.io/legal/licenses）。**要随应用分发选 Valkey**（BSD-3-Clause；brew 有 macOS arm64 bottle，`valkey 9.2.1`）。官方测试镜像用 `redis:7.4.12-alpine`（`backend/src/domains/lib/testing/integration/servers/redis.ts:8`）→ Valkey 属未官方验证的替代品，需在 spike 里验。
- PostgreSQL 17.12（PostgreSQL license，宽松）。brew 有 arm64 bottle；直连 `ghcr.io` 取 bottle 会 401（需 brew 的 token 流程），要拿二进制请用 brew 或自建。
- Apple 容器栈：`apple/container` 与 `apple/containerization` 均 **Apache-2.0**，可自带再分发。
- 第三方 Docker 替代品（二手来源，需要时再核官方条款）：Docker Desktop 达到一定规模的企业需付费；OrbStack 个人非商用免费、商用需按人授权。本机现状：`/opt/homebrew/bin/orb` 存在但 daemon 未运行（无 `~/.orbstack/run/docker.sock`），无 docker/colima/podman/container CLI。

## 3. 运行时路线（第一条决策轴）

| | R1 复用用户已装的 Docker 引擎 | R2 自带 Apple 容器栈（Containerization） | R3 无容器：直接子进程 |
|---|---|---|---|
| 怎么拿服务端 | `docker pull infisical/infisical:<pin>`（已确认多架构，含 linux/arm64） | 同一 OCI 镜像，由我们的 app 经 ImageStore 拉取 | GitHub release tarball 取 `backend`，+ Node 26 运行时 + PG 二进制 + valkey-server |
| 我们要分发什么 | 仅壳（引擎用户自装， OrbStack/Docker Desktop/colima） | 壳 + Apache-2.0 的运行时组件（需装 launch agent / XPC helper） | 壳 + Node 运行时 + PG/Valkey 二进制（体积最大，约 300–400MB 未裁剪） |
| 隔离 | 引擎 VM 内 | 每容器一个轻量 VM（比共享 VM 更隔离） | 无隔离，进程即用户身份 |
| 数据卷 | 引擎的 bind mount | vmnet/virtiofs 共享 host 目录（隐私模型：只挂必要目录） | 直接读写 `~/Library/Application Support`，iCloud 交互最简单 |
| 前提 | 用户装了引擎；OrbStack 商用要授权 | **macOS 26+**（本机 27.2.1 ✓）、Apple silicon ✓、`kern.hv_support=1` ✓；内存 ballooning 不完整（回收滞后，可能需重启容器） | 需要自己维护 PG/Valkey/Node 三套二进制的下载、校验、裁剪、签名与公证 |
| 维护成本 | 最低 | 中（跟随 Apple 版本；XPC 安装体验需处理） | 最高（签名/公证 + 三方二进制供给链 + 无官方镜像可 pin） |

关键取舍：R1 最快出可用产品但把"服务器身份"外包给用户自装的引擎；R2 最贴合"内建一个 docker 环境 core 且许可干净、由我们 fetch"的诉求；R3 最"原生单 App"但把上游 Node 应用的运行时供给链全背下来，且必须解决 ee/ 源码不进包的问题（官方镜像里有 ee/，tarball 也有 → 只有"让用户自己 fetch"才干净）。

R2 补充事实（apple/container README，一手）：Apple silicon 必需；*"designed to run on macOS 26 or later"*，不支持更老版本；架构是 `container` CLI + `container-apiserver` XPC 服务（主版本内 XPC API 保证前后兼容，其它非公开 XPC helper 不保证）→ 意味着走 R2 就要安装系统级/用户级组件并跟随其版本，不是纯 in-process 库；`apple/containerization` 才是可嵌入的 SwiftPM 库（Apache-2.0），可直接用它的低层 API（ImageStore / ContainerImageWorkflow / Kernel+Initrd+rootfs+virtiofs+vmnet）自己实现一个"内建 docker core"。

## 4. 数据分层与密钥边界（含本机实测）

| 层 | 放什么 | 放哪里 | 依据 |
|---|---|---|---|
| KEK | `ENCRYPTION_KEY`(32B base64)、`AUTH_SECRET`、PG 口令、bootstrap token、age 私钥 | macOS 钥匙串 generic password | 实测：raw 1000 KiB 可存、1100 KiB 失败；base64(512 KiB)=708 KB 可存、1.41 MB 失败 → 单项有效上限 ≈1 MiB（含元数据）。Apple 公开文档（`SecKeychainAddGenericPassword` / `kSecClassGenericPassword`）未公布该数字，以实测为准 |
| 状态 | PG 数据目录、Valkey（建议 `save ""` + `appendonly off`，纯易失） | `~/Library/Application Support/<App>/data`（本地，绝不进 iCloud） | 自部署文档：所有持久数据都在 DB；PG 数据目录被文件级同步会撕裂 |
| 导出 | `pg_dump -Fc` → age 加密 → 备份件；SSH 私钥明文件 | iCloud Drive（备份件）/ `~/.ssh`（SSH 件） | 本机存在 `~/Library/Mobile Documents/com~apple~CloudDocs`，非沙盒可直接写；同目录可见第三方容器目录 |

钥匙串用法要点：
- `kSecAttrAccessible` 只有配合 `kSecUseDataProtectionKeychain`（或 `kSecAttrSynchronizable`）在 macOS 上才生效 → 选 `AfterFirstUnlock` 才能兼顾"开机后 launchd 早期就能取到"与"锁屏后仍可用"；若要"锁屏即不可读"，用 `WhenUnlocked`，代价是自动重启的服务会在解锁前失败（需要壳做重试）。
- 非 App-Bound 项在别的二进制读取会触发钥匙串授权弹窗 → 我们自己的壳 + `security` 子进程注入 env 时需要签名与访问组一致性（INFERENCE，需 spike S4 实测）。
- 钥匙串不是存储层：上限实测 ≈1 MiB，且没有并发事务语义。

## 5. iCloud 的三种用法（以及一条禁止）

- **禁止**：把 PG 数据目录 / Valkey AOF 放 iCloud Drive（或任何网盘）。文件级同步 + dataless 逐出 + 冲突副本 → 页撕裂、双写、不可恢复。
- **D1 快照（推荐起步）**：`pg_dump -Fc` → age（X25519，私钥在钥匙串）→ iCloud Drive 固定目录，文件名带实例指纹 + 时间戳；恢复走壳里的向导（校验 → 停容器 → drop/重建 → `pg_restore`）。单机、可离线、可完全本地降级（iCloud 未登录就落本地目录）。
- **D2 多设备同步加密容器**：单写者 + 世代号 + 冲突保留双方 dump；实质是自己实现备份同步策略，不做活库同步。
- **D3 CloudKit 记录级**：需要开发者账号 + `com.apple.developer.icloud-services` entitlement + 自建记录模型（等于绕开 Infisical 的 DB）→ 与"编排壳"定位冲突，除非将来做"多端只读副本"。
- 恢复路径必须处理 dataless：写前先 `URLForUbiquityContainerIdentifier`（沙盒）或检测 iCloud 可用性；读备份时强制下载并校验 hash，不能假设"文件在=内容在本地"。

## 6. 上游已有能力可直接复用（别自研）

| 我们要的 | 上游现成能力 | 来源 |
|---|---|---|
| 第三方 app / 开发者怎么读密钥 | 官方 CLI（独立仓库 `Infisical/cli`，Go）全局 `--domain`，或 `INFISICAL_DOMAIN` 环境变量，或项目 `.infisical.json` 的 `domain` 字段（必须是 `http(s)://` 前缀），值会追加 `/api` | `cli/packages/cmd/root.go:98-142`（v0.43.115） |
| 机器身份认证 | Universal Auth（`INFISICAL_UNIVERSAL_ACCESS_CLIENT_ID/SECRET`）、Kubernetes / Azure / GCP / OIDC / TLS 证书等机器身份；`infisical init` 生成访问令牌 | self-hosting envars.md；CLI reference-agents |
| 首次初始化不用前端 | `INSTANCE_SETUP_TOKEN` + `POST /api/v1/admin/bootstrap-instance`；`GET /api/status` 健康检查 | envars.md:55-62；`e2e-test/api-run-modes.spec.ts:28-31` |
| 图形界面 | standalone 镜像自带官方 React 前端（同容器 8080 端口）→ 壳内嵌 WKWebView 就"开箱全功能" | Dockerfile.standalone-infisical |
| SSH 私钥存放 | CE 无 SSH CA 签发（证书类能力走 Gateway/PAM 产品线）；把私钥作为多行 secret 存是 CE 内的正确做法 | INFERENCE：基于 envars/文档中 SSH 证书能力归属 PAM-Gateway，未逐路由核对 |

结论：**壳的自研面只剩 4 件事** — ① 运行时编排（拉镜像/起停/健康/升级/回滚）② 密钥注入与备份（Keychain + dump/age + iCloud）③ macOS 集成（菜单栏、launchd 自启、`~/.ssh` 导出、通知）④ 精简 UI（或 WKWebView 包官方前端）。

## 7. 推荐拓扑

```mermaid
flowchart LR
  subgraph shell["macOS 壳(Swift/SwiftUI 菜单栏)"]
    UI["UI:状态 / 启停 / 版本 pin / 备份 / SSH 导出"]
    KEK["Keychain 读写(KEK·口令·age)"]
    ORCH["编排器:fetch → verify → run → watch"]
  end
  subgraph rt["运行时后端(R1 Docker CLI | R2 Containerization)"]
    C1["infisical:8080(仅 127.0.0.1)"]
    C2["postgres:16"]
    C3["valkey(易失, 无持久化)"]
  end
  KEK -->|"env 注入"| ORCH
  ORCH --> rt
  C1 --- C2
  C1 --- C3
  C2 -->|"pg_dump → age"| BAK["iCloud Drive:加密备份件"]
  C1 -->|"密钥/私钥"| SSH["~/.ssh 导出(0600)"]
  CLI["官方 Infisical CLI / 第三方 SDK"]-->|"INFISICAL_DOMAIN=http://127.0.0.1:8080"| C1
```

要点：只有壳与 Keychain/iCloud 打交道；容器内服务端零密钥落盘（env 注入）；对外只监听回环地址；消费方走官方 CLI/SDK 而不是我们包一层。

## 8. 风险清单（按严重度）

| # | 风险 | 缓解 |
|---|---|---|
| 1 | 上游 1–2 版本/天、685 个迁移 → 自动升 latest 极易炸库 | pin tag（如 `v0.167.23`）；升级前强制 dump；失败自动回滚镜像+数据目录；迁移耗时进 UI 显示 |
| 2 | Valkey 替代官方 `redis:7.4.12` 未经验证（BullMQ Lua/EVAL、redlock、pubsub） | spike S3 专测：邀请邮件/验证码队列、data key 驱逐、锁；不通就退回 `docker.io/library/redis:7.2`（BSD，许可最干净） |
| 3 | `backend/src/ee/**` 1389 文件 Enterprise 许可：禁止再分发 | 我们不打包服务端源码；只 fetch 官方镜像。若走 R3（tarball）则更要注意：产物含 ee/，必须由用户侧 fetch，我们不 ship |
| 4 | 明文 HTTP + 可能绑 `0.0.0.0` → 同网段可读；PG 数据目录静态明文 | spike S6 实测绑定；容器端口映射强制 `127.0.0.1:port:8080`；文档写清威胁模型（本地明文 + APFS/文件保险箱级保护，不宣称静态加密） |
| 5 | 钥匙串授权弹窗 / `kSecAttrAccessible` 语义导致开机取不到 KEK | S4 实测签名一致性、访问组、`AfterFirstUnlock`；启动重试 + UI 明示"解锁后可用" |
| 6 | R2 依赖 macOS 26+、Apple silicon，且需装 XPC helper 组件；VM 内存回收滞后 | 首启引导装组件并说明；内存上限配置；不可用时回落 R1 |
| 7 | OrbStack / Docker Desktop 商用条款（OrbStack 商用按人付费；Docker Desktop 有企业规模门槛，原文待核） | 不把任何一款写进必经安装路径；抽象 runtime 接口，支持 container / docker / podman / colima |
| 8 | iCloud 未登录 / 关闭 / dataless 文件 | 备份目标可降级本地目录；读取前强制下载 + hash 校验 |
| 9 | 官方是"组织/多人"模型，个人单机用大量 UI 与权限概念空转 | UI 层做能力裁剪（先只暴露 secrets 读写的核心视图，其余走官方 Web UI 深链） |
| 10 | 单用户却启用注册页/邀请等公网语义 | 自助注册**实测默认关闭**（初始化后 `/signup` 重定向回 `/login`，登录页无注册入口），但**没有 env、也没有公开 API** 可关/可查（§21）。壳的断言方式：首启后请求 `/signup` 确认被重定向；UI 里给 Admin Console 深链 |

## 9. Spike（1 天，每项有通过判据）→ 现状

结果详情在 §13（R2）、§16（依赖编译）、§18（R1）。

| # | 实验 | 判据 | 状态 |
|---|---|---|---|
| S1 | pin `infisical/infisical:v0.167.23` + PG16 + Valkey9 三容器 | `GET /api/status` → `{"message":"Ok"}`；冷启动秒数与 RSS 记录在案 | ✅ §18：18.6 s，~0.98 GiB |
| S2 | 无头 bootstrap（端点实为 `POST /api/v1/admin/bootstrap`，非 `bootstrap-instance`）→ 建 org/project/secret | 拿到管理员令牌；CLI `--domain` 能 `run`/`get` | ✅ §18：token 891 字符，建项目 + create/get + `run` 注入全部通过 |
| S3 | Valkey 替换验证 | 触发一条走 BullMQ 的动作 → worker 无 Lua/命令不支持报错；日志无 redlock 失败 | ✅ §22：150 s 内 17 261 条命令、2060 次 EVALSHA、**0 错误**；真业务 job（改 secret → `folder-tree-checkpoint` + 15 s Lua 分布式锁）3 ms 完成；valkey 重启后 12 s 自愈 |
| S4 | KEK 进钥匙串 → env 注入 | 无 `security` 明文落盘；重启不需重新 bootstrap | ✅ §19 全通过。**但有一条硬前提**：壳必须 Developer ID 签名——未签名/ad-hoc 二进制一旦重新编译，读自己创建的条目就弹 SecurityAgent 并阻塞；`security` CLI 方案不可行 |
| S5 | 备份/恢复闭环（dump→age→iCloud Drive→恢复） | 密钥一致、时间戳一致；dataless 能强制下载 | ✅ §20 通过：dump+age 0.43 s、删库恢复 14.5 s、密钥摘要与 `projects."createdAt"` 前后一致、恢复后明文正确。仅剩 **dataless 强制下载未验**（macOS 27 上 `brctl` 已失效，要用 `startDownloadingUbiquitousItem`） |
| S6 | 端口暴露检查 | `lsof` 显示 `127.0.0.1` | ✅ §18 |
| S7 | SSH 导出 | 私钥作为 secret 存 → 导出 `~/.ssh/<name>` 0600 → `ssh -T` 成功；passphrase 与 ed25519 两种 | ◐ 存/读回（含 `@file`）已通；导出落盘权限与真实 `ssh -T` 未测 |
| S8 | （R2）Containerization 冒烟 | 官方 `container` CLI 起同镜像 + virtiofs 卷 + 端口映射；或 SwiftPM 起最小容器到退出码 0 | ◐ 两道门已过（§13 裸 VZ 起 Linux 且出网、§16 依赖编译链接）；缺 vminitd + 内建 virtio 的 kernel 制品才能真起容器 |
| S9 | 升级演练 `v0.167.19 → v0.167.23` | 迁移成功；人为失败时回滚可复原 | ☐ 未做 |

## 11. 已定决策（用户拍板）

| 轴 | 决定 |
|---|---|
| 运行时 | **双后端**：优先探测复用已装引擎（docker CLI / OrbStack），检测不到 → 自带 Apple `Containerization`（Apache-2.0）。壳里定义 `RuntimeBackend` 协议，两个实现 |
| 伴生服务 | **我们 fetch**：`postgres:16` + `valkey:9`（关持久化），与服务端 tag 一起 pin |
| 界面 | **混合**：自研菜单栏壳负责「状态 / 启停 / 版本与升级 / 备份 / SSH 导出」，重活深链进官方 Web UI |
| iCloud | **同步容器**（不是只做快照）：单写者 + 世代号 + 冲突保留双方备份；活库仍不进 iCloud |
| SSH 导出 | 私钥 → `~/.ssh/<name>`(0600) **且** 写 macOS 钥匙串（`ssh-add --apple-use-keychain`）；**iCloud 上只放公钥**（私钥不出本机） |
| 下一步 | **先验 R2（Containerization 内嵌可行性）** — 当前最不确定的环节 |
| 版本策略 | pin tag `v0.167.23`；只提示不自动升级；升级前强制 `pg_dump`，失败回滚 |

## 13. R2 可行性冒烟结果（本机跑通，见 `spikes/README.md`）

在 macOS 27.2.1 / Xcode 27 SDK / Swift 6.4.2 上，用**一个普通 SwiftPM 可执行文件**（无 .app、无 launchd、无 root、无 XPC helper）直接调 Virtualization.framework：

| 验证点 | 结果 | 证据 |
|---|---|---|
| 无 entitlement 能否用 VZ | **不能**。`config.validate()` 抛 `VZErrorDomain code=2 …doesn't have the "com.apple.security.virtualization" entitlement` | spike 首次运行输出 |
| 带上该 entitlement（ad-hoc 签名） | **通过**：`codesign -f -s - --entitlements vz.entitlements` 后 validate 成功、`start()` 成功、`state=1` | spike 第二次运行 |
| guest 真启动 | Alpine `6.12.115-0-virt` 内核完整启动，`Freeing initrd memory: 8712K`，`rdinit=/bin/sh` 拿到 shell | `guest-console.log` |
| 宿主↔guest 双向通道 | 宿主写控制台 → guest 执行 → 输出回传，`echo VZBOOT_OK` 命中 2 次 | 同上 |
| guest 出网是否需要 root | **不需要**。`VZNATNetworkDeviceAttachment` + `modprobe virtio_net` 后 `ping -c 2 1.1.1.1` → `2 packets received, 0% packet loss` | spike 最后一次运行 |
| 内核制品格式要求 | 必须是 raw arm64 `Image`（0x38=`ARMd`）。Alpine 的 `vmlinuz-virt` 是 EFI zboot（PE + `zimg`），VZ 不接受；`dd skip=52152 \| gzip -dc` 提取可用 | `file`/`xxd` 输出，见 spikes/README |
| 驱动要求 | `virtio_console` 在 Alpine 内核里是内建（所以有控制台）；`virtio_net` 是模块，需 `modprobe` | spike 日志 |

对 R2 的意义：

1. **不需要 root、不需要 apple/container 那套 vmnet 特权 helper** 就能起 VM 并让 guest 出网。发布端口可以用 `VZVirtioSocketDevice`（vsock）在宿主侧做转发（这条待验，见下）。也就是说"内建一个 docker core"在许可（Apache-2.0）与权限（仅需一个自签/Developer ID entitlement）上都成立。
2. 我们必须自备三类制品，Containerization 不提供现成下载：① Linux `Image`（要求 virtio 全部内建，官方建议 kata 内核或自建，README 明确"pre-built kernel 必须有 VIRTIO 编译进内核而非模块"）② guest init：`vminitd`/`vmexec` 静态二进制（官方构建流程要在 Linux 容器里编译，见 README「Prepare to build package」）③ rootfs 解包与 OCI 拉取（`ContainerizationOCI` + `EXT4Unpacker`，需要 `runc`/`container-runtime-linux` 类 OCI runtime）。
3. **SDK 符号风险**：macOS 27 SDK 已改名/移除 `VZLinuxBootArguments`、`VZLinuxBootConfiguration`、`memorySizeAlignment`、`minimumCPUCount`（现 `VZLinuxBootLoader` + `config.bootLoader/entropyDevices/networkDevices/platform` + `minimumAllowedCPUCount`）。Containerization 0.59.0 的 Package.swift 声明 `.macOS("15.0")`，但它内部用的裸 VZ 符号与本机 SDK 存在代际差 → 集成时要么走它的高层 API（不碰裸 VZ），要么准备按 SDK 分支适配。这是 R2 的主要工程风险，比"能不能跑"更值得盯。

R2 剩余待验（按优先级）：

- vsock 端口转发：宿主 `connectToPort` ↔ guest 监听，替代 vmnet 的 published ports（决定 `127.0.0.1:8080` 能不能这样暴露）。
- `Containerization` 0.59.0 在本机 SDK 上 `swift build` 是否通过（依赖图含 grpc-swift-2 / swift-nio / swift-certificates，首次编译较重）。
- `vminitd` 取得路径：自建（需 Linux 容器构建环境）vs 从 apple/container 的 release pkg 里取（许可 OK，但版本对齐与公证责任在我们）。
- entitlement 分发要求：本地 ad-hoc 已够；Developer ID + 该 entitlement 的实际要求需要在有签名身份时确认（App Store 路线另有审批门槛，我们不做 App Store）。
- ext4 rootfs 解包大镜像（infisical standalone ~300MB 解包后 >1GB）的耗时与磁盘占用。

## 14. 其他待确认（不阻塞）

- CE 里 Universal Auth / machine identity 各方法的可用范围（哪些是 EE 独占）→ 决定第三方 app 的认证方式。
- `SITE_URL` 在纯 API（不暴露前端）部署下是否有硬依赖；公开注册关闭的确切开关名。
- 服务端是否支持 unix socket 或强制回环绑定（env schema 未见 socket 项，INFERENCE）。
- `kSecUseDataProtectionKeychain` + launchd（未解锁场景）实际行为。
- Docker Desktop 商用阈值官方条款原文。
- Redis DB 号/前缀是否独占（同机已有 Redis 时是否需要独占 DB）。
- CE 是否对单个 secret 值有大小上限（决定大文件如私钥/P12 能否直接存）。
- iCloud dataless 的强制下载只能在实现里做（`NSFileManager.startDownloadingUbiquitousItem` + `.ubiquitousItemDownloadingStatusKey`）：CLI 侧 `brctl` 在 macOS 27 已失效，spike 造不出 eviction 场景（§20）。
- Admin Console 的「Allow user signups」等实例设置**没有公开端点**（`/api/docs/json` 1746 条里没有），要程序化控制就得逆向内部路由 → 先按"深链 + 断言重定向"设计（§21）。
- 数据保护钥匙串（`kSecUseDataProtectionKeychain` + `keychain-access-groups`）在无 Developer ID 时无法验证（ad-hoc 带受限 entitlement 直接 rc=137）→ 拿到签名身份后复测，选它可彻底摆脱按-app ACL 弹窗（§19）。

## 15. 已验证的上游接口（可直接照此编码）

一手来源：`docs/self-hosting/guides/automated-bootstrapping.md`、`docs/api-reference/endpoints/admin/bootstrap-instance.md`、`brew info infisical`、本机 `infisical --help`。

| 用途 | 接口 | 备注 |
|---|---|---|
| 就绪探测 | `GET /api/status` | 官方 bootstrap job 的 init 容器也是轮询它 |
| **无头首启** | `POST /api/v1/admin/bootstrap`，body `{email, password, organization, setupToken?}` | **不需要浏览器、不需要 SRP、不需要 E2EE 公钥**。`setupToken` 仅在设了 `INSTANCE_SETUP_TOKEN` 时必填（6–32 字符） |
| 首启产物 | 响应里 `identity.credentials.token` | 是 **Token Auth 机器身份**（instance admin，最高权限）；后续所有 API 调用 `Authorization: Bearer <token>` |
| 建项目 | `POST /api/v1/projects`，body `{projectName, projectDescription, slug, template: "default", type: "secret-manager"}` | 用上面那个 bearer token |
| CLI 同款 | `infisical bootstrap --domain=http://127.0.0.1:PORT --setup-token=… \| jq .identity.credentials.token` | 官方 CLI 已把这条链子做好 |
| CLI 指向本地实例 | 全局 `--domain`（或 `INFISICAL_DOMAIN`），默认 `https://app.infisical.com/api` | 第三方 app / CLI 接我们的壳就靠这个 |
| CLI 分发 | Homebrew 核心 `infisical` 0.45.19（bottled，本机已装） | 我们的壳可以只提示 `brew install infisical`，不必自带 CLI |
| CLI 里可复用的东西 | `agent`（客户端守护进程，做认证+取密钥）、`secrets-manager`（secrets/folders/projects/environments/dynamic-secrets/run）、`init`、`proxy` | 第三方 app 集成优先复用 `agent`/`run`，别自己写协议 |

对设计的直接影响：

1. **首启流程可以完全无头**：壳生成 `INSTANCE_SETUP_TOKEN` → 起容器 → 轮询 `/api/status` → `POST /api/v1/admin/bootstrap` → 拿到 instance-admin token（存 Keychain）→ 之后壳自己的所有 UI 操作都走这个 token。不需要在 WKWebView 里跑 SRP 登录，也不需要保存用户主密码。
   - 代价：这个 token 是 root 级凭据，只放 Keychain（`kSecAttrAccessibleAfterFirstUnlock`），且默认不导出给用户。
2. 注册开关**不是** env（`envars.md` 里没有 `INFISICAL_DISABLE_SIGNUP`）→ 只能通过实例设置（admin API/UI）关，§7 拓扑里那一条要在实现时改成"首启后用 API 落设置"，具体端点待我在实现时从服务端 OpenAPI 里取。
3. `SITE_URL` 必填是前端资源/CORS 口径用的；纯 API 场景仍要设成壳实际暴露的 `http://127.0.0.1:PORT`（否则 CLI/UI 跳错地址）。

## 16. R2 第二道门：依赖能否在本机工具链编译（已通过）

`spikes/r2-lib`：SwiftPM 依赖 `apple/containerization` 0.59.0，一个 executable `import Containerization` 并构造 `Kernel(path:platform:)`。

- `swift build` → `Build complete! (48.85秒)`（Swift 6.4.2 / macOS 27 SDK / 26 个依赖含 grpc-swift-2、swift-nio、swift-certificates）。
- 运行输出：`r2lib: Containerization linked` + `Kernel(... commandLine: kernelArgs: ["console=hvc0", "tsc=reliable", "panic=0"])` → 库不仅编过而且能跑；它默认的 `console=hvc0` 与 §13 实测必需的控制台参数一致。
- 结论：§13 担心的"SDK 符号代际差"**不影响我们作为消费者**——符号改名只发生在裸 VZ API 层，Containerization 自己吸收了。我们应只用它的高层 API，不要自己写 VZ 配置（除非做 vsock 端口转发那层）。

## 17. 网络吞吐实测（影响首启体验与发布策略）

- Alpine CDN：~45 KB/s（9.6 MB 的 zimg 跑了几轮断点续传）。
- Docker Hub（OrbStack，本机）：`valkey/valkey:9-alpine` 约 72s 完成 → 约 0.5 MB/s。
- 含义：infisical 官方镜像（压缩 ~300 MB）在这个网络下落 10 分钟级；GitHub（SPM 依赖、release 制品）走 cache/快速通道，几十秒。→ §11 的 fetch 策略要支持**多源/镜像 + 断点续传 + 本地缓存目录**，首启 UI 必须有进度与"已有本地镜像"跳过路径。

## 18. R1 冒烟结果（OrbStack + 官方镜像，全部跑通）

复现：`spikes/r1/up.sh` → `spikes/r1/bootstrap.sh`（脚本已按本文 §15 的接口写死，可重复执行；`down.sh` 收尾）。

| 判据 | 结果 | 实测值 |
|---|---|---|
| S1 三容器最小组合可用 | **通过** | `GET /api/status` → `{"message":"Ok","redisConfigured":true,"inviteOnlySignup":true,...}`，685 个迁移在空库上跑完 |
| 冷启动到可用 | **18.6 s**（含 PG 等待 + 全部迁移 + `/api/status` 就绪），`docker run` 之后不含拉镜像 | up.sh 全程计时 |
| S2 无头初始化（不打开浏览器） | **通过** | `/api/v1/admin/bootstrap` → 891 字符 Token Auth JWT；同一 token `POST /api/v1/projects` 建成 `desktop-spike` |
| S3 第三方不改代码接本地实例 | **通过** | 官方 CLI 0.45.19（brew）只给 `INFISICAL_DOMAIN=http://127.0.0.1:18080` + `INFISICAL_TOKEN` 就完成 create/get；`secrets-manager run --env=dev -- /usr/bin/env` 真的把两个键注入子进程环境 |
| 大值（SSH 私钥形态） | **通过** | `secrets create SSH_PRIV=@./fake_id` 写入并可读回（`@file` 语法官方支持） |
| S6 只监听回环 | **通过** | `lsof -nP -iTCP:18080` → 只有 `OrbStack ... TCP 127.0.0.1:18080 (LISTEN)` |
| 内存实占（空闲） | **≈ 0.98 GiB** | `infshell-api` 767.6 MiB、`infshell-pg` 110.9 MiB、`infshell-valkey` 9.457 MiB、OrbStack VM 93 MiB |
| 磁盘 | 镜像未压缩合计 ~3.3 GB | `infisical/infisical:v0.167.23` **2.8 GB**、`postgres:16-alpine` 412 MB、`valkey/valkey:9-alpine` 84.7 MB |

新发现的硬事实：

1. ~~默认就是邀请制注册~~ **此条已更正**（见 §21）：`inviteOnlySignup` 在 bootstrap 前是 `true`、bootstrap 后变 `false`，不能当判据；实际行为是 `/signup` 被重定向回 `/login`（注册确实关着，但要换一种断言方式）。
2. **instance-admin token 不是万能的**：`GET /api/v1/organization` 用它返回 **403**（`POST /api/v1/projects` 正常）。→ 壳的 UI 需要的读接口要在实现时逐个用这个 token 验，别假设"最高权限=所有端点可用"；CLI 是靠 `INFISICAL_ORG` 绕过 org 解析的。
3. 官方镜像 2.8 GB + 常驻 ~1 GiB 内存是**产品级约束**（菜单栏 app 起一个 GB 级服务，用户会问）。可选缓解：`NODE_OPTIONS=--max-old-space-size` 与 cron/queue 并发下调（`/api/status` 那堆 cron 每 5–10s 一次，是固定开销），以及给"只用 CLI 取密钥"用户提供 stop-server 模式。
4. zod 的 email 校验拒绝 `admin@localhost`（要带点域名）→ 壳生成默认管理员邮箱时用 `admin@<name>.local` 之类。

Keychain 容量实测（临时 keychain，已删除并恢复搜索列表）：generic password 写入并可完整读回 **64 KB、256 KB**（长度逐字节一致），**1 MB 写入失败**。→ 存整把 SSH 私钥（≤10 KB）毫无压力；不要把数据库或大备份塞 Keychain（与 §4 的分层一致）。

## 19. S4 结果：KEK 进钥匙串 → env 注入（通过）

代码：`spikes/s4`（SwiftPM 可执行，只用 `Security` + `CryptoKit`，非沙盒）。子命令：`kek-fp / vault-init / vault-fp / inject -- CMD / token-put / token-get / age-init / age-pub / age-priv / envstream api|pg`。端到端脚本：`spikes/s4/flow.sh first` 与 `flow.sh restart`。

| 判据 | 结果 | 证据 |
|---|---|---|
| KEK 只在钥匙串、跨进程恒定 | ✅ | `kek` 指纹跨进程一致；`state/blob.bin` = 265 B 密文，`strings` 里搜不到任何键名（命中 0） |
| 明文不落盘 | ✅ | 磁盘上只有 `blob.bin`(密文) + `project_id` + 摘要文件；容器侧走 `--env-file /dev/stdin` |
| 明文不进 argv | ✅ | 对照实验：`-e M=$M` 在 `ps` 里立即命中（hit#1/#2/#3），裸 `-e M` **0 命中**（800 次快扫探针） |
| 无 `security` 子进程 | ✅ | `flow.sh` 全程 0 次 `security` 调用 |
| 无重复授权弹窗 | ✅（同一构建内） | `SecurityAgent` 进程数在多次 `kek-fp/vault-fp/inject` 前后都是 0 |
| 重启不需要重新 bootstrap | ✅ | `flow.sh restart`：secrets 导出摘要 `6a5b1ad2a5f6ab8c` == 首次；`projects=1`；token 仍从钥匙串取 |
| env 注入真的生效 | ✅ | 子进程里 `$ENCRYPTION_KEY` 等 4 项长度 44/64/32/16、指纹与 `vault-init` 完全一致 |

给容器喂密钥的两条可用通道（都实测）：

1. `docker run -e NAME`（**裸名**，值由 docker CLI 自己的进程环境继承）→ argv 干净；缺点是拼不出 `DB_CONNECTION_URI` 这种由密码派生的值。
2. `docker run --env-file /dev/stdin`，由我们的程序把组装好的 env 打到管道（`s4 envstream api|pg`）→ 派生值也全程不落盘、不进 argv。**产品选这条**。
3. 残留暴露面：`docker inspect .Config.Env` 里是明文（引擎自身存储，落在 OrbStack/VM 的磁盘上）→ 靠 FileVault（Apple silicon 默认开）兜底，文档里要写清楚。

### 钥匙串授权模型（本轮最贵的发现，直接决定实现方式）

| 场景 | 实测行为 |
|---|---|
| 未签名/ad-hoc 二进制**重新编译后**读自己创建的条目 | **SecurityAgent 弹窗并阻塞**（我这边一次挂了 20 分钟，弹窗要靠 `pkill -9 SecurityAgent` 才清掉；期间 `s4` 超时 rc=124） |
| 同一构建内反复读 | 完全静默，`pgrep SecurityAgent` = 0 |
| 给 ad-hoc 签名加 `application-identifier` / `keychain-access-groups` 想走数据保护钥匙串 | **进程被系统直接杀**：rc=137，统一日志 `Code has restricted entitlements, but the validation of its code signature failed` → 这两个是受限 entitlement，必须有真签名身份 |
| 拿 `security` CLI 当免弹窗后门 | 不可用：`-w` 必须显式带值（进 argv，man 自己写着 "Use of the -p or -w options is insecure"），"最后一个 `-w` 才提示" 只在 TTY 成立；而且 `security dump-keychain` / `delete-generic-password` **看不见**我们自建的条目（枚举命中 0，但 `strings login.keychain-db` 命中 35） |

实现要求（结论）：

1. 壳必须 **Developer ID 签名 + 稳定 bundle id**：这样升级换 cdhash 不弹框（ACL 绑 designated requirement）；开发期每次重新编译弹一次是本机实测现象，属预期。
2. 想彻底摆脱按-app ACL：用数据保护钥匙串 + `keychain-access-groups`（需要受限 entitlement → 同样需要真签名身份，本机无法验证，留到有签名身份时）。
3. **禁止** `security` 子进程方案（argv 泄漏 + 根本读不到条目 + 位置参数会被 `-w` 吞掉：我自己踩了一次，把 keychain 路径当成密码写进了条目）。
4. 附带好处：我们的条目对同机其它工具不可枚举。
5. 清理残留：钥匙串里还留着 4 条 `com.infshell.spike.s4.v2`（`kek` / `age-identity` / `ADMIN_PASSWORD` / `INFISICAL_TOKEN`）+ 更早 v1 的孤儿条目；`security` 删不掉（不在它的 ACL 里），要清就在「钥匙串访问」里搜 `com.infshell.spike` 手动删。

## 20. S5 结果：备份 → age → iCloud Drive → 删库 → 恢复（通过）

脚本：`spikes/s5/backup.sh`、`spikes/s5/restore.sh`。

| 判据 | 结果 | 实测 |
|---|---|---|
| dump → age → iCloud | ✅ | `pg_dump --format=plain \| age -r <公钥>` 用时 **0.43 s**；云端 sha256 与本地一致（`b49687b0…745af`） |
| 删数据目录后从备份恢复 | ✅ | 删 `data/pg` + 删容器 → 全新 initdb → `age --decrypt -i <fifo>` 直接灌进 `psql`，**14.5 s** |
| 密钥一致 | ✅ | 恢复后 CLI 导出摘要 `6a5b1ad2a5f6ab8c` == 备份前；且值 == 我们写入的 `s4-roundtrip-value`（18 字符）→ **不是空导出造成的假通过** |
| 时间戳一致 | ✅ | `projects."createdAt"` 前后都是 `2026-12-07T02:37:09.866Z` |
| age 私钥不落盘 | ✅ | `mkfifo` + 我们的二进制把私钥写进 fifo，`age -d -i fifo` 消费，用后删 |
| 服务端能拿原密钥解密 | ✅ | 恢复后服务端用同一把 Keychain 派生的 `ENCRYPTION_KEY` 起服务，`/api/status` = Ok，读回的明文正确 |
| dataless 强制下载 | ☐ **未验** | macOS 27 上 `brctl status/download` 已失效（`BRCloudDocsErrorDomain:30 "Client zone not found"`）；新写入的文件立刻是本地物化（无 `dataless` 标志），造不出 eviction。实现必须走 `URL.resourceValues(.ubiquitousItemDownloadingStatusKey)` + `FileManager.startDownloadingUbiquitousItem(at:)` |

工程坑（都已在脚本里修好，别再踩）：

- Infisical 表名是**复数**、列名是**驼峰**：`projects."createdAt"`、`project_environments`、`secret_versions`、`users`（不是 `project`/`created_at`）。
- `pg_dump` 没有 `--plain`（那是 `pg_dumpall` 的选项），要 `--format=plain --no-owner`。
- **必须用 plain 格式**：`-Fc`（custom）恢复要求可 seek 的文件，管道喂不进去，就会逼出明文临时文件。
- 项目 slug 至少 5 个小写字符（`s4` 被 422 拒：`Slug field must be at least 5 lowercase characters`）。
- `age-keygen` 的 stderr 是一行 **1971 字符**（实测只含公钥，没有 `AGE-SECRET-KEY`），但实现里仍要吞掉 stderr、只吃 stdout，别把 keygen 输出整体写日志。
- `/api/v1/auth/sign-up`、`/api/v1/user/signup`、`/api/v1/instance-settings`、`/api/v1/admin/instance-settings` 全部 404：服务端公开的 OpenAPI（`GET /api/docs/json`，**1746 条 path**，16.9 MB）里既没有注册端点也没有 instance-settings → 见 §21。

## 21. 注册开关的真实语义（更正 §18 的说法）

- `/api/status` 的 `inviteOnlySignup`：**bootstrap 之前是 `true`，bootstrap 之后变成 `false`**。它不能当"是否允许自助注册"的判据（我先前据此说"默认邀请制"是错的）。
- 真实行为（浏览器实测）：初始化后访问 `/signup` 会被**重定向回 `/login`**，登录页没有任何注册入口；官方 `production-hardening` 文档也写明"自部署实例初始化完成后自助注册默认关闭"（要开放需在 Admin Console → Authentication 把 **Allow user signups** 改成 Anyone）。
- 但注册端点不在公开 OpenAPI 里 → 我们的壳若要**显式**保证关闭，只能：(a) 首启后用浏览器请求 `/signup` 断言被重定向；(b) 深链进 Admin Console 让用户自查；(c) 从前端包里逆向内部端点（不稳定，不推荐）。
- 公开 OpenAPI 里可用的机器身份登录是 `/api/v1/auth/universal-auth/login` 与 token-auth 一组端点 → 第三方接入优先走这些（§15）。

## 22. S3 结果：Valkey 顶替 Redis（通过）

被测：`valkey/valkey:9-alpine`，**`valkey_version:9.2.1`**（`INFO server` 里同时报 `redis_version:7.2.4` 兼容号）。方法：`valkey-cli MONITOR` 全程抓命令 + 服务端结构化日志 + 应用侧动作触发真 job。

### 命令兼容性（硬数据）

| 窗口 | 命令数 | EVALSHA / EVAL | 错误 |
|---|---|---|---|
| 150 s（空闲 cron + 一批管理动作） | 17 261 | 2060 / 14（`SCRIPT` 0、`FCALL` 0） | **0** |
| 20 s（一次 secret 更新触发真 job） | 2 853 | 315（其中 299 次 Lua 触及 lock 相关键） | **0** |

BullMQ 用到的命令集实测都在跑：`EVALSHA`、`BZPOPMIN`、`RPOPLPUSH`、`ZPOPMIN`、`ZRANGEBYSCORE`、`ZRANGE`、`HMGET`、`DEL`、`HGET`、`EXISTS`、`SET`、`GET`。没有任何 `unknown command` / `no matching script` / Lua 编译失败。

### 真实业务 job（不是 cron）

改一次 secret → `folder-tree-checkpoint` 队列的 job 全程：

```
Folder tree checkpoint creation started [envId=88ac8bb6…] [attempt=1]
Attempting to acquire lock for envId=88ac8bb6… with timeout 15000ms
Successfully acquired lock for envId=88ac8bb6…
Processing tree checkpoint data for envId=88ac8bb6…
Commits since last checkpoint 2 is less than 200
Released lock for folder tree checkpoint [envId=88ac8bb6…]
```

**入队到释放锁 3 ms**（`1796654969397` → `1796654969399`），带 15 s 超时的分布式锁（Lua 获取/释放）在 Valkey 上正常。cron 类 job 同样正常：`cron[signer-pending-revocation-sync]: enqueued run → start (attempt 1/3) → complete [duration_ms=11]`（`attempt 1/3` 就是 BullMQ 的重试语义）。

### 队列清单与规模

- 空闲时 `bull:*` 键 141 个、`dbsize` 232；单实例（server 进程内跑 worker）就注册了 20+ 队列，抽样：`folder-tree-checkpoint`、`secret-webhook`、`secret-sync`、`secret-replication`、`audit-log-ingest`、`audit-log-clickhouse-batch`、`audit-report-generation`、`event-outbox-flush`、`usage-event`、`metering-event`、`user-notification`、`pam-*`、`pki-*`、`integration-deprecation-notice`。
- BullMQ 的 job 完成即删（`removeOnComplete`），所以 **不能用 `bull:*:completed` 数完成数**；`bull:<q>:metrics` 是 **hash**（我第一次拿 `ZCARD` 探它报 `WRONGTYPE` 是探针用错命令，不是 Valkey 不兼容——这点别再误判）。

### 易失缓存 + 重启自愈（这是我们的部署形态）

`docker restart` valkey（`--save "" --appendonly no`）→ `dbsize` 归 0、`bull:*` 全空；12 s 内服务端自己把队列/调度器重建（日志 `Cleaned up orphaned internal queue from Redis`、`Removed orphaned job scheduler from active queue`），随后同一写操作再次走完"锁 + checkpoint job"路径，`/api/status` 依然 Ok，secret 读写正常 → **缓存/队列不需要持久化，宿主重启不需要人工干预**。

注意事项（写进实现约束）：

1. valkey 必须 `--maxmemory-policy noeviction`（丢了队列 job 就是丢工作），内存给足而不是设小 `maxmemory`（我在 `r1/up.sh` 里写的 128 MB 上限偏小，实现里改成不限或 ≥512 MB）。
2. CE 的**组织审计不落 PG**：`audit_logs` 表 0 行、`/api/v1/organization/audit-logs` 返回空，队列名是 `audit-log-clickhouse-batch` → 想要审计得配 ClickHouse（EE 特性），别把这个当可用功能设计 UI。
3. 观察到的错误都不是 Valkey 造成的：`SMTP error connect ECONNREFUSED 127.0.0.1:587`（没配邮件服务，顺带证明邮件 job 确实被 worker 执行过）、以及一次 fastify `ERR_HTTP_HEADERS_SENT`（我打了不存在的 404 路由撞上上游 bug）。
4. 集成类端点（`/api/v1/integration-auth/integration-options` 35 种：Heroku/Vercel/Netlify/GitHub/AWS…）**没有 webhook 类型**；`/api/v1/app-connections/trigger-dev` 要 Infisical 云端 gateway。本机可用的通知路径没有；公开 OpenAPI（1746 path）里也没有 `webhook` 路径（`secret-webhook` 只是队列名）。

## 23. 决策变更：不跑 Infisical 服务端，改自研（keyland）

用户拍板：**不用 docker、不用 PG，改 SQLite；参考 Infisical 的设计自己做一个"SSH 密钥 + token"管理工具，名字可换**。产品名 `keyland`。

### 为什么 SQLite 直接否定"复用他们的代码"

| 硬约束 | 证据 |
|---|---|
| 只支持 PG，无 SQLite 路径 | `requirements.md`「PostgreSQL is the only database supported」；685 个 knex 迁移全是 PG 方言 |
| Redis 强依赖、无内存实现 | `backend/src/lib/config/env.ts:822-824` 硬 refine；`buildRedisFromConfig` 只有 URL/Cluster/Sentinel；`queue/queue-service.ts:774-776` 无条件建 Redis（`USE_PG_QUEUE` 只在 schema 里出现，代码未引用） |
| `ee/` 不能进我们的包 | `backend/src/ee/**`（1389 文件）禁 "copy, merge, publish, distribute, sublicense, sell" |

### 顺手否掉"从官方镜像抠出后端在 macOS 裸跑"（`infisical:v0.167.23`，本机 arm64 层实测）

```
/backend                  1.1 GB   其中 node_modules 929 MB、dist 79 MB、frontend-build 46 MB
/backend/dist/main.mjs    4 KB（入口 stub，真正代码在 dist/ 其余 79 MB 里）
ELF 原生插件需换 darwin-arm64 的：15 个
  bcrypt, argon2, re2, cpu-features, odbc, oracledb, pkcs11js, snowflake-sdk,
  msgpackr-extract(+linux-arm64), @node-rs/crc32-linux-arm64-gnu,
  @oxc-parser/binding-linux-arm64-gnu, @datadog/{libdatadog-extras,native-appsec,native-iast-taint-tracking,native-metrics}, @datadog/pprof
镜像还依赖 /usr/lib/aarch64-linux-gnu/libstdc++.so.6
```

`argon2`/`bcrypt`/`re2` 是必需项 → 抠出来在 mac 上跑要么带 Xcode CLT 现场 `npm rebuild`（工具链外溢给用户），要么我们自己预编译（那就不再是"上游产物"）。两条都不如自研干净。

### 换来什么（旧方案的红旗全部消失）

| 旧（跑官方服务端） | keyland |
|---|---|
| 首启下载 2.8 GB（实测 0.5 MB/s ⇒ 10 分钟级） | 一个 .app，几十 MB |
| 常驻 ≈0.98 GiB（api 767.6 + pg 110.9 + valkey 9.5 + VM 93 MiB） | 目标 ≤150 MiB |
| 冷启动 18.6 s（685 迁移占大头） | 毫秒级 |
| 依赖用户自装引擎（OrbStack 商用需授权）或自带 VM 栈 | 零外部运行时 |
| 组织审计不可用（CE 要 ClickHouse，§22） | 审计自己落 SQLite，可查 |
| BullMQ + Lua 锁 + 20+ 队列 | `jobs` 表 + 进程内定时器 |
| CE 无可用 webhook/通知（§22） | 本地提醒自己实现，反而简单 |

### 已砍掉的路线 / 待办

- R1（复用用户引擎）、R2（Apple Containerization 内建容器栈）**取消**：不再需要 kernel/vminitd 制品、vsock 端口转发、`--env-file` 密钥注入、`noeviction` 调参。§3/§13/§16/§22 保留作证据档案。
- S9（升级+回滚演练）取消（没有上游镜像要 pin 了）；备份/恢复改由 keyland 自己的备份格式承担（S5 的 age→iCloud 路径与实测数字继续复用：备份 0.43 s、删库恢复 14.5 s）。
- S7 **已补测通过**（并入 keyland M1，见 `docs/DESIGN.md` §14）：导出文件实测 0600、指纹与 `ssh-keygen -y` 全等、`ssh-add --apple-use-keychain` 可加载，并拿导出的私钥对真实 sshd（OrbStack 里 alpine+openssh，127.0.0.1:2222）认证成功；把私钥文件挪走只留 agent 也认证成功。SSH agent 协议（M3）另列。
- S10 的两条补充实测（M2 落地时才撞上，`spikes/s10` 没记）：① **bearer 必须是 JWT 形状**，否则 `infisical login status` 直接报 `token is malformed: token contains an invalid number of segments`，且它显示的 `Token expiration`/身份取自 bearer 自己的 claims；② `export` 的 `-o/--output-file` 是**输出文件路径**，`--format` 才是格式（写成 `-o json` 会安静地在当前目录落一个 `json.env`）。另外 `run` 会把名为 `USER` 的条目当保留名丢掉并打警告。
- S10（已完成，`spikes/s10/`，47 个抓包）：**官方 CLI 的只读面只有 1 个端点** —— `GET /api/v4/secrets?projectId&environment&secretPath&recursive&includeImports&includePersonalOverrides&expandSecretReferences`，最小响应 `{"secrets":[{"secretKey":K,"secretValue":V}]}`；`secrets export`（4 种格式）/`secrets get`/`run` 全只发这一个请求，且从不打 `/api/status`、从不发 `X-Infisical-*`。token-auth 就是 Bearer 直用（0 次认证交换）；`universal-auth/login` 最小响应 `{"accessToken":"<非空串>"}`。写路径另有 `POST/DELETE /api/v3/secrets/raw/<KEY>`（DELETE 的参数在 body）。不可兼容：`init`、`org list`、`service-token create`、`login --method=user`（走浏览器），以及 `agent`（地址硬编码 `app.infisical.com`，`--domain` 改不动）。
- **s4 spike 的状态核对出现漂移（未复核）**：S10 在跑任何写操作之前第一次 `./flow.sh restart` 就报 `S4 判定：不一致`（`state/digest_before=6a5b1ad2a5f6ab8c` vs `digest_after=dea94683872ee47c`，脚本第 83-84 行）。`digest_secrets` 是按 projectId 导出全部 secret 取摘要，所以最可能是那套容器的数据卷里 secret 集合与记录时不一致（同一实例上还有 `s3queue` 项目，以及后续探测的增删）。这只是归档 spike 的自愈核对，不影响 §19 当时的结论（同 KEK 可解、跨进程恒定、明文不落盘），也不影响 keyland；要么重跑 `./flow.sh first` 重建基线，要么就地归档，别再拿这个卷做基线。

### 仍然有效的调研成果（直接迁进 keyland）

1. Keychain 单项 ≈1 MiB 上限（§4）；**Developer ID 签名 + `keychain-access-groups` 是免弹窗硬前提**，未签名二进制重编译后会弹 SecurityAgent 并阻塞（§5/§12）——keyland 第一天就要签名，否则自找麻烦。
2. `ssh-key` 类值存 Keychain 与从 Keychain 读回（含 `@file` 大值）已实测通过（S7 部分）。
3. iCloud Drive 非沙盒可直接读写；macOS 27 上 `brctl` 失效（`BRCloudDocsErrorDomain:30`）→ 必须 `startDownloadingUbiquitousItem` + 轮询 `ubiquitousItemDownloadingStatusKey`（§19）。
4. 端口只绑 `127.0.0.1` 并用 `lsof` 验证的方法（S6）。
5. "无头初始化"思路迁移成：首启本地生成机器令牌存 Keychain，UI/CLI 全走 Bearer，不需要 SRP/主密码（§15）。
6. 上游接口面极大（CE 324 + EE 118 = 465 路由文件，公开 OpenAPI 1746 path）→ 反向证明"只做 SSH key + token"这个窄面是自研可行的前提。

## 23. OpenSSH agent 协议（上游事实 + 本机互操作实测）

来源：openssh-portable 的 `PROTOCOL.agent`（取 master 快照核对），互操作用本机 `/usr/bin/ssh`、`/usr/bin/ssh-add` = **OpenSSH_10.5p1 / LibreSSL 3.3.6**，macOS **27.2.1**；服务端用容器里的 alpine + openssh sshd。

协议要点（不是我们怎么实现，是上游怎么规定）：

- 每条消息 = `uint32 长度 + payload`，**长度不含自己**；请求与应答都一样。
- `SSH_IDENTITIES_ANSWER` 的条目数是 `uint32`（正文里写的是 `uint`，别照字面理解成平台宽度）；每条是 `string keyblob` + `string comment`。签名应答是 `string signatureblob`。
- `SSH2_AGENTC_SIGN_REQUEST` 携带 `data` + `uint32 flags`；`flags` 目前只有 `SSH_AGENT_FLAG_ROUTING_CONSTRAINT`(0x01) 与确认位，服务端不认的一律拒。
- `SSH2_AGENTC_ADD_IDENTITY_CONSTRAINED` 用逐字段（`byte type`）而不是整 blob；每个约束以 `byte 0xff`（`SSH_AGENT_CONSTRAIN_EXTENSION`）+ 名字结尾。
- 未知消息回 `SSH_AGENT_FAILURE`(0) 而**不要断连接**：真客户端会在同一条连接上继续问别的。扩展不认回 `SSH_AGENT_EXTENSION_FAILURE`(28)。
- `session-bind@openssh.com`（较新版本客户端在认证成功后会问一次）：格式是 `string session-bind@openssh.com / string hostkey / string session_id / string 服务器对 session_id 的签名 / bool is_forwarding`。agent 验完这个签名，是为了喂 `restrict-destination-v00@openssh.com` 的**目标约束**——不支持约束的 agent 没有可喂的东西，答 `EXTENSION_FAILURE` 是诚实做法；`ssh` 客户端对此失败是无感的（实测认证成功后照常成话）。

本机实测的客户端行为（自研 agent 会被这些咬到）：

| 观察 | 结论 |
|---|---|
| 应答不带 4 字节长度头 | `ssh-add -l` → `error fetching identities: invalid format`；客户端把裸 payload 当长度读，之后 agent 会读到垃圾并看到"帧超过 262144 B" |
| `ssh-add -D` | 客户端固定打 `All identities removed.`，与后端是否真删了所有身份无关 |
| `ssh-add -L` | 只依赖 `IDENTITIES_ANSWER` 的 blob + comment，能直接贴进 `authorized_keys` |
| 库里已有的 key 再 `ssh-add` 一次 | 客户端只是照发 `ADD_IDENTITY`，去重是后端的事；不去重就会在同一张列表里出现两条相同 blob |
| `session-bind@openssh.com` | 每次认证都会问；被拒不影响认证 |
| `ssh` 用 agent 走完认证 | `agent_sign` 之后 sshd 侧 `Accepted publickey`，`~/.ssh` 不需要任何私钥文件 |

被 agent 协议绕不开的一条硬限制：**带口令的 `openssh-key-v1` 私钥在没有口令时连公钥标量都推不出来**（`nacl-secretkey` 的后 32 B 是加密的，bcrypt+aes256-ctr），所以"列身份"这一步就必须先解锁——不是实现取巧，是格式使然。反过来说，**不带口令**的 openssh key 的公钥 blob 是明文存放的，故可在完全不碰口令的情况下列身份与签名（`RESEARCH.md` §S7/`DESIGN.md` §14 M1 那条"带口令也能离线算指纹"是同一件事的另一面：能算指纹是因为 blob 明文，签不了是因为标量加密）。
