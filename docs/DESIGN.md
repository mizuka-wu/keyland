# keyland — macOS 原生 SSH 密钥 / Token 保管器 设计

决策来源：`docs/RESEARCH.md` §23（为什么从"编排 Infisical 服务端"改成自研）、`spikes/s10/README.md`（官方 CLI 的真实请求面）。
本文是**决策完备**的实现说明：照着写就能开工，除非注明 INFERENCE，接口都是定的。

## 0. 已定决策（用户拍板）

| 项 | 取值 | 后果 |
|---|---|---|
| 名称 | **keyland** | 不复用 Infisical 名字/商标；wire 兼容 ≠ 自称 Infisical |
| 栈 | Swift 全栈 | SwiftUI 菜单栏 + NWListener + 自封装 libsqlite3 + CryptoKit + Security/CloudKit |
| Infisical 兼容 | 只读子集 | S10 实测：**只读只需 1 个端点**（§6），比预估更便宜 |
| 拓扑 | 只本机 | 127.0.0.1 + UDS，无 TLS、无账号体系、无配对 |
| 同步 | 单机 + 备份 | 加密快照 → iCloud Drive；恢复显式触发；不做实时多设备同步 |
| 静态加密 | 值列级 AEAD | KEK 在 Keychain，per-item DEK wrap；库结构可索引可搜索 |

## 1. 目标 / 非目标

目标（自用能天天用为验收线）：
1. SSH 私钥集中保管：加密入库、按需以 `0600` 落到 `~/.ssh/`、指纹一致、`ssh-add --apple-use-keychain` 可用；更进一步做 SSH agent 协议（`SSH_AUTH_SOCK` 指过来），私钥永不落盘。
2. Token/凭据：生成、按项目/环境分组、到期与轮换提醒、复制到剪贴板（带超时清除）、注入到子进程 env。
3. 官方 `infisical` CLI 用 `--domain http://127.0.0.1:<port>` 就能 `secrets export` / `run` 读到我们的库（wire-compatible）。
4. 备份可移植、可离线恢复；恢复必须能验证（不是"文件存在就算成功"）。
5. 本地审计真能查（谁在什么时候取了哪个 key）。

非目标（明确放弃，别在代码里留接口）：多用户/RBAC/组织、35 种云集成、PAM、PKI/动态密钥、folders、服务端多实例协调（队列/分布式锁）、Webhook、E2EE 客户端加密（我们的模型是"用户自己机器上的服务端加密"，直说不装）、跨平台（先 macOS）、Windows/Linux、`infisical init/login --method=user/agent`（§6 证明改不了地址，做不到）。

## 2. 形态与拓扑

```mermaid
flowchart LR
UI[菜单栏 UI<br/>SwiftUI] -->|UDS| AG[keyland agent<br/>常驻进程]
CLI[keyland CLI] -->|UDS 优先| AG
OFF[官方 infisical CLI<br/>--domain] -->|HTTP 127.0.0.1| AG
SSH[ssh / git / IDE<br/>SSH_AUTH_SOCK] -->|agent 协议 over UDS| AG
AG --> KC[Keychain<br/>KEK + API bearer]
AG --> DB[(SQLite WAL<br/>值列 AES-256-GCM)]
AG --> JB[jobs 表<br/>到期/轮换/备份]
AG --> FS导出[~/.ssh/*.id 0600<br/>ssh-add]
DB --> BK[AEAD 快照<br/>→ iCloud Drive]
```

- **两个可执行文件，一个进程模型**：
  - `keyland`（CLI，`/opt/homebrew/bin`）：`init/add/get/ls/export/run/backup/restore/serve`。除 `serve` 外都是短命令，连 UDS 干活。
  - `keyland.app`（菜单栏，`LSUIElement`）= `keyland serve` 的 GUI 宿主，唯一常驻；没装 .app 时用户也能 `keyland serve` 跑无头（launchd `LaunchAgent`）。
- 监听：UDS `~/Library/Application Support/keyland/agent.sock`（`chmod 0600`，accept 后用 `getpeereid` 校验 uid == 自己）；HTTP 只在 `serve` 时启，**绑 `127.0.0.1`，端口 0（随机）**，实际端口写 `~/Library/Application Support/keyland/port`（0600），供 CLI/UI/第三方拼 URL。
- 单实例：对 `agent.sock` 用 `flock`（`open` + `flock(LOCK_EX|LOCK_NB)`），拿不到就报错退出，防两个 serve 抢库。
- 没有队列：`jobs` 表 + 一个 `DispatchSourceTimer`（30 s tick）扫 `run_at <= now`。锁就是 `UPDATE ... SET status='running' WHERE id=? AND status='pending'` 的受影响行数——单进程内够用，不需要 advisory lock。

## 3. 数据模型（SQLite）

`PRAGMA journal_mode=WAL; synchronous=NORMAL; foreign_keys=ON; trusted_schema=OFF;` 迁移用 `user_version`。库路径 `~/Library/Application Support/keyland/vault.db`；`.db-wal/-shm` 一并算作敏感文件（0600 目录）。

```sql
meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)              -- install_id, retain_versions, last_backup_at
-- id 一律 TEXT(uuid 小写)：AAD 要绑 item_id，插入前就得知道 id；也省掉自增 id 的同步麻烦
project(id TEXT PRIMARY KEY, slug TEXT UNIQUE NOT NULL, name TEXT NOT NULL, created_at INTEGER NOT NULL)
item(
  id TEXT PRIMARY KEY, project_id TEXT NOT NULL REFERENCES project(id) ON DELETE CASCADE,
  kind TEXT NOT NULL CHECK(kind IN ('ssh_key','token','secret')),
  name TEXT NOT NULL,                       -- 明文（可搜索），不要把敏感名字放这儿
  public_hint TEXT,                         -- 明文指纹/前缀，UI 列表用；ssh 存 SHA256 指纹
  alg TEXT NOT NULL,                        -- 'AES-256-GCM'
  kdf_ver INTEGER NOT NULL,                 -- 目前 1
  wrapped_dek BLOB NOT NULL,                -- AES-GCM(KEK, DEK) 的 ciphertext||tag
  dek_nonce BLOB NOT NULL,                  -- 12 B
  cipher BLOB NOT NULL,                     -- AES-GCM(DEK, plaintext) 的 ciphertext||tag
  cipher_nonce BLOB NOT NULL,
  version INTEGER NOT NULL,                 -- 从 1 起
  expires_at INTEGER, rotation_due_at INTEGER,
  created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
  UNIQUE(project_id, kind, name)
)
item_history(id INTEGER PRIMARY KEY AUTOINCREMENT, item_id TEXT REFERENCES item(id) ON DELETE CASCADE,
             version INTEGER, alg TEXT, kdf_ver INTEGER, cipher BLOB, cipher_nonce BLOB,
             wrapped_dek BLOB, dek_nonce BLOB,
             created_at INTEGER NOT NULL, reason TEXT)       -- 值轮换的历史；保留数 meta.retain_versions
job(id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT, payload TEXT, run_at INTEGER, status TEXT,
    attempts INTEGER DEFAULT 0, last_error TEXT, created_at INTEGER)   -- pending|running|done|failed
audit(id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, actor TEXT, action TEXT, project TEXT, item TEXT,
      kind TEXT, ok INTEGER, detail TEXT)   -- detail 里只允许指纹/长度，禁止明文
```
索引：`item(project_id, kind)`、`item(public_hint)`、`item_history(item_id, version DESC)`、`job(status, run_at)`、`audit(ts DESC)`。
项目寻址 slug 与 id 都认（Infisical 兼容层传的是 `projectId`）。
值永不入库明文，`secretValueHidden` 之类的上游概念不存在（我们本来就不返回密文以外的东西）。

## 4. 加密设计

- **KEK**：32 B `SecRandomCopyBytes`，存 Keychain generic password（`kSecClassGenericPassword`，service `com.keyland.kek`，account `kek`，`kSecAttrAccessibleAfterFirstUnlock`），永不导出到进程外。
- **恢复口令托管**（`Sources/KeylandCore/Recovery.swift`）：service `com.keyland.recovery`，account `<条目名>@<数据目录规范路径>`（与 KEK/bearer 同一套分区规矩），值是那条形如 `KhXhT6-23VwUm-cB3Bpa-vsqMLh` 的口令本身——它的作用只是让同机 `restore` 不必再问人，不是第二份加密副本。`--icloud-sync` 靠 `kSecAttrSynchronizable=true`；**同步条目与本机条目在 SecItem 查询里是两拨**（同步条目落在 iCloud keychain 域），所以 list/find/delete 都要按 `[false, true]` 各问一次再合并，只查一遍会把开了同步的口令当成丢了。`KEYLAND_INSECURE_KEK_FILE` 模式下改存 `<数据目录>/recovery.json`（0600），与 KEK 用同一个 dev 开关，好让自动化不碰钥匙串。
- **per-item DEK**：32 B 随机（`SecRandomCopyBytes`）；`wrapped_dek = AES-GCM(KEK, DEK, aad = "kl-kek-v1|" + item_id)`；`cipher = AES-GCM(DEK, plaintext, aad = "kl-item-v1|" + item_id + "|" + version)`。nonce 由 CryptoKit 生成（12 B），从 `combined` 里取；库里存 `ciphertext||tag` + 独立 nonce 列。
  **AAD 必须同时进 seal 和 open**：第一版漏了 seal 侧的 `authenticating:`，结果所有解密都失败——这类"绑定"只有两边都做才算存在（`EnvelopeTests.testCipherSwapAcrossItemsFails` 带正向对照，防止又变成"因为别的原因失败"）。
  AAD 不绑 `project_slug`：slug 可改，改了会让既有密文解不开。
- 为什么要 AAD 绑 id+version：把密文在行间搬（同机 root 或库被复制后改写）会直接解密失败，而不是安静返回别人的密钥。
- **轮换**：改值 → 新 DEK + 新 `version`，旧行进 `item_history`（默认保留 8 版，`meta.retain_versions` 可改）；只轮换 KEK → re-wrap 所有 `wrapped_dek`（值不动，O(n) 轻）。
- **派生用途隔离**：备份密钥 `HKDF(KEK, salt="keyland-backup-v1", info="aead")`，与 KEK 不同值、不同用途，别复用。
- 威胁边界（写进 UI 文案，别吹）：库文件泄露 ⇒ 只有密文；KEK 只在本机用户可解（换机器需 `.klb` 备份 + 新机重建 KEK，见 §8）；本机 root/同用户进程能读 Keychain（Apple 的 ACL 只治应用程序，不治同 uid）——所以真正防的是"丢文件/备份外流"，不是"这台机器已经被完全攻陷"。
- 升级余地：`kdf_ver` 与 `alg` 留着，将来可换 SE 包装或加口令二次派生（用户口令 → KEK2 wrap KEK），不影响现有行语义。

## 5. 明文生命周期

- 解密只在 agent 进程内存；用完 `Data` 缓冲显式 `resetBytes(in:)`。局限要写清：Swift `Data`/`String` 的临时拷贝不可控，清零是尽力而非保证（INFERENCE：想做到强保证得全程 `UnsafeMutableRawPointer` + 自定义缓冲区，M2 之后再评估）。
- `keyland run -- NAME=... -- cmd args`：agent 解密 → 通过 fork/exec 的 `envp` 注入，父进程不落盘、不打印。
- `keyland export ssh --name github --dest ~/.ssh/id_github`：写文件 `O_CREAT|O_EXCL|0600`（已存在则拒绝，除非 `--force`），写完立刻 `chmod` 前用 `fchmod`（避免 umask 窗口）；可选 `--ssh-add` 走 `ssh-add --apple-use-keychain`。
- 剪贴板：`NSPasteboard` 写入 + `DispatchWorkItem` N 秒（默认 15 s）后清空，且只在内容仍是自己时清。
- 审计：所有 `get/export/run/ssh-agent 请求签` 落 `audit`，只记指纹与长度。

## 6. API 面

自有 API（Bearer token，首启生成存 Keychain service `com.keyland.api.token`；HTTP 与 UDS 共用同一套 handler，UDS 额外免 token——文件权限即凭据）：

```
GET  /v1/health                     -> {status:"ok",version,install_id}
GET  /v1/projects                   POST /v1/projects        PATCH/DELETE /v1/projects/:slug
GET  /v1/items?project=&kind=       POST /v1/items           GET/PATCH/DELETE /v1/items/:id
GET  /v1/items/:id/reveal           -> 明文（只有 UDS 允许；HTTP 上默认 403，见下）
GET  /v1/ssh/keys                   POST /v1/ssh/export      POST /v1/ssh/agent/identities
GET  /v1/audit?q=&since=            GET  /v1/backups         POST /v1/backups   POST /v1/backups/restore
POST /v1/items/:id/rotate
```
HTTP 侧默认**禁止 reveal 类操作**（返回指纹），明文出口只给 UDS（同 uid 进程）+ Infisical 兼容端点（那是用户显式开的功能，行为与上游一致）。

Infisical wire 兼容（S10 一手抓包，`spikes/s10/captured/`）：

| 端点 | 用它的命令 | 我们的最小实现 |
|---|---|---|
| `GET /api/v4/secrets?projectId&environment&secretPath&recursive&includeImports&includePersonalOverrides&expandSecretReferences` | `secrets export`（4 种格式）、`secrets get`、`run`（含 `--path/--recursive/--expand`） | 返回 `{"secrets":[{"secretKey":K,"secretValue":V}]}`，`imports` 可缺；多余元字段 CLI 不看 |
| `POST /api/v1/auth/universal-auth/login` `{clientId,clientSecret}` | `login` + token 交换路径 | `200 {"accessToken":"<opaque>"}`，token 即我们的 bearer |
| `GET /api/v1/identities/details` | `login status` | 返回我们那个 bearer 对应的身份摘要 |
| `GET /api/v1/projects/<id>` | `projects get`、`environments get`（环境直接取 `project.environments`，无独立端点） | `{id,name,slug,environments:[{id,name,slug}]}` |
| `POST /api/v3/secrets/raw/<KEY>` / `DELETE /api/v3/secrets/raw/<KEY>` | `secrets set`/`unset`（0.45.19 顶层已改名到 `secrets-manager secrets …`） | 写路径；`DELETE` 参数在 **body**，无 query |

兼容层注意（S10 实测）：
- token-auth 就是 `Authorization: Bearer`，**零次认证交换**；CLI **从不打 `/api/status`**，也从不发 `X-Infisical-*`；`--domain` 带不带 `/api` 都打 `/api/...`；`Accept-Encoding: gzip` 但接受未压缩响应。
- 错误体里的 `message` 会原样进用户终端 ⇒ 报错文案别写"不是 Infisical 服务器"这种废话，写"project not found: X"。
- 不兼容且不修：`init`、`org list`、`service-token create`、`login --method=user`（走浏览器 + `/api/v1/admin/config`、`POST /api/v1/auth/token`）；`agent` 硬编码 `https://app.infisical.com`，`--domain`/env/配置都改不动 ⇒ 官方 agent 不可能指到本机（所以我们自己做 agent，见 §7）。
- `projectId` 与 `slug` 两套寻址都存在：兼容层接受 `projectId` 值同时匹配我们的 `project.id` 与 `slug`，省掉用户配 id。

### 6.1 M2 落地后的实际面（`Sources/KeylandCore/Agent.swift` + `Listener.swift`）

监听：`127.0.0.1:<port>`（`--port`，缺省让内核挑）+ `agent.sock`（0600）。同一数据目录 `flock(agent.lock)` 只允许一个 agent；port 文件 0600。TCP 面**必须**带 bearer（`ConstTime` 比），UDS 面免 bearer（文件权限即凭据）。M3 起再加第三条 `ssh.sock`（0600，说的是 OpenSSH agent 协议，§7）——它跟 `agent.sock` 不共用端口，协议完全不同。

| 面 | 端点 | 说明 |
|---|---|---|
| TCP | `GET /v1/health`、`GET /api/status` | 唯一免认证的，不吐任何值（`keyland url` 用它探活） |
| TCP | `GET /api/v4/secrets` | 唯一必需的读端点；`imports` 恒 `[]`；`secretPath != "/"` → 404 `SecretPathNotFound`（我们没有目录概念） |
| TCP | `POST /api/v1/auth/universal-auth/login` | **在 bearer 校验之前**——它是"拿 token"的端点，卡在读 bearer 后面就没意义；自己验 `clientSecret == bearer` |
| TCP | `GET /api/v1/identities/details`、`GET /api/v1/projects[/<ref>]` | 后者喂 `projects get` 与 `environments get`（环境列表 = `dev` ∪ 库里出现过的） |
| UDS | `GET /v1/health`、`/v1/projects`、`/v1/items`、`POST /v1/reveal` | `reveal` 只在这条面上存在；TCP 上 `/v1/*` 一律 404（连"存在"都不承认） |
| UDS | `GET /v1/ssh/identities`、`POST /v1/ssh/unlock`、`POST /v1/ssh/lock` | ssh agent 的身份状态（谁能签、为什么不能签）与口令解锁入口；`keyland status`/`unlock`/`lock` 就是问它（问 `ssh.sock` 问不到，那儿只会说 agent 协议） |
| — | 写端点一个都没有 | `compat=subset` 就是只读；写走 `keyland` CLI |

实现细节（都是踩出来的）：
- **bearer 必须是 JWT 形状**：官方 CLI 的 `login status` 直接把它当 JWT 解析，三段都不是就报 `token is malformed: token contains an invalid number of segments`。所以我们铸 `header.payload.<32B 随机>`，claims 里给 `iat/exp/identity_id/organization_id`。**签名段是随机数**——整串本身就是凭据，claims 不许当可信输入；将来要自校验或短命令牌再换 HKDF(KEK) 的 HMAC（`Sources/KeylandCore/Bearer.swift`）。
- `{NAME}` 插值照上游语义做：`{X}` 取同项目同环境条目、`{{X}}` 是字面 `{X}`、找不到的原样留着、绕圈/超过 8 层也原样留着（官方是报错，我们选"不吞值也不炸"）。`expandSecretReferences=false` 就不展开。
- 同名条目跨环境是**合法**的 ⇒ 唯一键是 `(project, environment, kind, name)`；schema 还是 v1（没发布过就地改），环境名列 `environment TEXT NOT NULL DEFAULT 'dev'`，缺省名沿用 CLI 的 `dev` 省掉映射。
- 审计里 `reveal` 的 detail 带 `env=`：同名不同值的情况下只记名字等于没记。
- socket 用 POSIX 手写（两条 accept 线程 + 串行 work 队列 ⇒ Vault 不并发），不引 Network.framework：只需要 bind/accept/定长体/写回/关闭，且 `Content-Length` 之外不支持 chunked（抓包确认 CLI 用 `Connection: close`）。头超 32 KiB、体超 1 MiB 直接拒。

CLI：`keyland serve [--port N]`、`keyland url [--print-env]`、`keyland ssh-sock [--print-env]`、`keyland token [--rotate]`、`keyland unlock|lock NAME`、`keyland recovery [ls|show NAME|rm NAME]`、`keyland agent install|uninstall|status`。`--print-env` 模式**只打 `export` 行**（多一行裸 URL 就会被 zsh 当命令执行），失败路径一律走 stderr + 退出码 2，否则 `eval "$(...)"` 会被提示语打成语法错误。开机自启是**显式**的 `agent install`（往 `~/Library/LaunchAgents/com.keyland.agent.plist` 写，程序路径写死成 realpath 后的绝对路径，`KEYLAND_HOME` 与 dev KEK 开关原样带进 plist），不在 `init` 里偷偷塞。

接官方 CLI 的正确姿势（0.45.19 实测；`-o` 是**输出文件名**不是格式！）：

```sh
keyland serve &
eval "$(keyland url --print-env)"
infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=default --env=dev -- printenv GITHUB_TOKEN
```

### 6.2 菜单栏 UI 的读路径与 view-model 契约（M4）

进程形态沿用 §2 那句话：`keyland.app`（`LSUIElement`）**就是** `keyland serve` 的 GUI 宿主 —— 一个进程同时握着监听套接字、`SSHKeyring` 的内存态和 `NSStatusItem`。所以 UI **不绕 UDS 问自己**，直接读同进程的 `Vault` / `SSHKeyring`；CLI 侧照旧走 UDS。理由：agent 才有"内存里解锁了哪些签名材料"，UI 另起进程读库就看不到谁能签、为什么不能签，还得多发一套 bearer。

- **view-model 是纯函数**，不碰 AppKit：`MenuModel.build(vault:keyring:now:query:expiringWithin:)`。`keyland ui dump [--json] [--query Q] [--now TS]` 把它原样打出来 ⇒ 列表 / 搜索 / 到期这三件事在没 GUI 的 CI 里就能验收（§11 M4 的验收项），渲染层只是把这个结构摆成 `NSMenu`。
- **刷新时机 = 打开菜单那一刻重建**，不轮询、不上 FSEvents。写动作大多来自别的进程（CLI），而用户看到变化的时机就是点开菜单；为这个上 WAL 变更通知 + 去抖不值。
- **行内容**：`kind / name / publicHint / environment / 字节数 / 到期状态`。字节数用 `Item.valueByteCount`（密文长度减 16 B tag），**列表全程不解密**。
- **到期只看 `item.expiresAt`**（unix 秒，NULL = 永不过期）：`expired` < now，`dueSoon` ≤ now + 7 d。判定与格式化只有 `Expiry.state(_:now:)` 一处，UI 和定期 job 共用，别各写一份。`rotation_due_at` 库里恒 NULL（`Vault.addItem` 根本不收这字段，见 `Backup.swift:299`），所以 UI 不显示它 —— 要么补 CLI 开关要么删列，记在 §13。
- **复制** = `vault.reveal(item:actor:"menu")` ⇒ 进 `audit` 表，actor 新值 `menu`（与 `cli:uidN` / `ssh-agent` / `restore` 并列）。`NSPasteboard` 没有系统级"到点自动清"，所以自己起定时器，`changeCount` 还是我们的时候才 `clearContents()`（否则会把用户后来复制的东西清掉）；同时按社区约定附一条 `org.nspasteboard.ConcealedType`，免得别的剪贴板管理器把密码当普通内容归档。
- **通知**走 `UNUserNotificationCenter`，而它**硬要求 bundle identifier**（非 bundle 进程拿不到授权），所以裸二进制里这条就是不可用：`ui run` 在菜单里明写一行"通知不可用"，`serve` 与 `keyland jobs run` 把该发的打印出来（launchd 下落在 `agent.log`），不做静默 no-op。提醒由 `Jobs.swift` 的定期 job 触发 —— **没用 launchd `StartCalendarInterval`**（§12 原来的想法）：`serve` / `ui run` 本来就是唯一常驻进程，进程内 30 秒 tick 扫 `job` 表（§2）比多装一个 LaunchAgent 少一处状态，`keyland serve --tick N` 还能把 tick 调短好验收。到期分三档（还剩 7 天 / 还剩 1 天 / 已过期）各提醒一次，发过没发过记在 `meta` 表里，不刷屏；**键里带着 `expires_at`**，所以把到期时间往后改（续期）等于换个键，会重新提醒。提醒的内容只有名字与相对时间，永远没有值。插件钩子那套（用户提过的 install/uninstall 与续期 hook）在 M5，这块只把"到期"当一种健康检测喂给它。

## 7. 自研 SSH agent（M3，杀手特性）—— 已落地

两条 socket 各说各的话：`agent.sock` 说 JSON/HTTP-over-UDS，`ssh.sock` 说 OpenSSH agent 协议。"同一 socket 上按首 4 字节分发"是不可行的 —— agent 的长度字段和 HTTP 方法的首字节会撞，所以物理分开。`SSH_AUTH_SOCK` 用 `eval "$(keyland ssh-sock --print-env)"` 设。

| 消息 | 我们的答 |
|---|---|
| `REQUEST_IDENTITIES` (0x0b) | 库里 `kind=ssh_key` 里**现在能签的** ed25519 条目 + `ssh-add` 临时加的；comment 写成 `keyland:<project>/<env>/<name>`，用户在 `ssh-add -l` 里能看出身份来自哪条 |
| `SIGN_REQUEST` (0x0d) | `Curve25519.Signing` 签原始 blob；带 `SSH_AGENT_FLAG_CONFIRMATION` 拒（没有确认 UI）；库里有条目但签不了 ⇒ 回 `AGENT_FAILURE` 并记一条 `agent_denied` 审计 |
| `ADD_IDENTITY` (0x17) / `REMOVE_IDENTITY` (0x18) / `REMOVE_ALL_IDENTITY` (0x19) | 只动**内存里临时的**那批；库里的条目 agent 无权增删（问 `keyland` 本身，走 `agent.sock` 那面） |
| `EXTENSION` (0x1b) | `extensions-query@openssh.com` 答能力表（就三项）；其余一律 `EXTENSION_FAILURE` (28) |
| 其它 | `AGENT_FAILURE` (0)，连接留着（真客户端会接着问别的东西） |

安全边界，都是有意为之、别当 bug 修：

- **只签 ed25519**。库里照样能存 rsa/ecdsa（M1 的解析/导出不受影响），但 agent 不列它们 —— 不列就不会被 `ssh` 挑中，也就不会"看着支持、签出来的东西服务器不认"。RSA/ECDSA 签名仍是 §13 未决项。
- **带口令的 key 默认不列**：`openssh-key-v1` + bcrypt 是真加密，没口令连公钥标量都推不出来，想列也列不了。要用先 `keyland unlock NAME`（口令只进内存，`--ttl` 到点自动收回，`keyland lock` 立刻收回）。另一条路是 `add --passphrase-from-*`：存的时候就用口令解出明文再入库（口令本身不进库，见 `RESEARCH.md` S7）。
- `ssh-add` 临时加的条目**不落库**，agent 退出就没了；库里已有的 key 被 `ssh-add` 再塞一遍算成功但不重复登记（否则 `ssh-add -l` 出现两条一模一样的身份）。
- `ssh-add -D` 会打 `All identities removed.` —— 那是客户端的措辞，临时条目才真的没了，库里条目仍在（`keyland status` 看得见）。
- `session-bind@openssh.com` 答 `EXTENSION_FAILURE`：它验完 host 签名之后只用来喂 `restrict-destination-v00` 那套目标约束，而我们连 `SSH2_AGENTC_ADD_IDENTITY_CONSTRAINED` 都拒。假装收下等于给一个不打算兑现的保证。
- `confirmationRequired` 之类的约束直接拒，而不是"存下来但不执行"。
- 每次签名进 `audit`（`actor=ssh-agent`，`action=agent_sign`，detail 带指纹与被签数据长度）—— 谁在什么时候用哪把 key 连了哪台机器，全留痕。

协议事实（`PROTOCOL.agent` + 实测）：分帧是 `uint32 长度 + payload`，长度不含自己；**应答也必须分帧**（漏了长度头 `ssh-add` 立刻 `invalid format`，见 §14）；`SSH_IDENTITIES_ANSWER` 的 count 是 `uint32`（文档写 `uint` 别信），每条 `string blob` + `string comment`；签名应答是 `string` blob。帧长上限 256 KiB，超了就断开 —— agent 协议没有"拒收单帧"的说法。

## 8. 备份 / 恢复

- `keyland backup`：把整个库导出成自有格式 `.klb`（magic + header：install_id、schema_ver、created_at、item 计数；body：明文 JSON 的 item 列表（含私钥明文！备份必须有明文才能跨机）→ `AES-256-GCM(HKDF(KEK,"backup"))` + HMAC 头）。**必须同时给出恢复口令路径**：如果只靠本机 KEK，备份换机就废。方案：备份密钥实际是 `HKDF(KEK XOR 用户口令? )` 太花——**定为**：`keyland backup` 要求 `--passphrase`（或生成一次性口令并打印一次），用 `Argon2id?`（无三方库 ⇒ 用 `CryptoKit` 没有 Argon2 ⇒ `PBKDF2-HMAC-SHA512`，600k 轮，salt 随机 16 B 存 header）派生备份密钥；KEK 不参与。好处：备份自洽、可跨机、与本机解绑；代价：口令强度直接是安全边界（UI 要显眼）。
- 落地：`~/Library/Application Support/keyland/backups/` + 复制到 iCloud Drive（`~/Library/Mobile Documents/com~apple~CloudDocs/keyland/`）。macOS 27 上读回必须 `startDownloadingUbiquitousItem` + 轮询 `ubiquitousItemDownloadingStatusKey`（`RESEARCH.md` §19：`brctl` 已失效）。
- `keyland restore --from <file> [--passphrase] [--dry-run]`：解密 → 逐条校验（ssh 项跑 `ssh-keygen -y` 推公钥 == 存的 `public_hint`）→ 全部通过才写库（写前先自动做一次 pre-restore 快照）。实测参照：备份 0.43 s、删库恢复 14.5 s（`RESEARCH.md` S5）。
- 保留策略：默认最近 14 份本地、iCloud 最近 7 份；job 表里定期跑。

## 9. 导入

- `keyland import ssh-dir [--dest-glob '~/.ssh/id_*']`：扫私钥，`ssh-keygen -y`/`-lf` 取指纹，`--strip-passphrase` 可选（把 passphrase 存成同一 item 的子字段），**导入后是否删原文件由用户显式 `--delete-source`**。
- `keyland import infisical --domain URL --token-env VAR --project SLUG --env dev`：直接调官方 `infisical secrets export --format=json`（S10 证明只需 1 个只读端点 ⇒ 我们自己那 1 个端点也支持反向被它读），把 K/V 落成 `secret` 项。
- `keyland import 1password`（可选，`op` CLI 存在时才开）。

## 10. 签名与 Keychain 前提（实测过，别撞第二次）

- Keychain 单项 ≈1 MiB 上限（`RESEARCH.md` §4）——我们的值都在 KB 级，但要写校验（>900 KB 直接报错而不是被系统截断）。
- **未签名/重编译后的二进制访问 Keychain 会弹 SecurityAgent 并阻塞**（§5/§12）⇒ CI 与本地开发都用固定 identity 签名（`codesign --force --sign "Apple Development: ..." --options runtime` + entitlements：`com.apple.security.get-task-allow=false` 发布、沙盒先**不开**（iCloud Drive 路径访问与 UDS 需非沙盒更省事；沙盒化留作 M4 之后的安全升级，届时走 `com.apple.developer.icloud-services` = CloudDocuments）。
- 发布签名 = Developer ID + notarization；bundle id 前缀要换成用户真实 team（现在是 `com.keyland.*` 占位）。
- **M0 实测补充**：这台机器 `security find-identity -v -p codesigning` = **0 valid identities**，所以只能验"同一构建内创建 + 读取"这条路：`keyland init`（SecItemAdd 建 KEK）→ `add` → `get` 全部 rc=0、无阻塞、`Keychain com.keyland.kek/kek` 正常可用 ⇒ 未签名二进制的弹窗代价发生在**换构建之后**（§12 已记录），M0 未复现。拿到签名身份前要固定用同一个构建产物跑自动化。
- **M3 又撞了一次，症状值得记**：改了代码重新 `swift build` 之后再动真 Keychain，CDHash 变了、老条目的 ACL 不认新二进制 ⇒ 访问被 SecurityAgent **弹窗阻塞**。launchd 里的 agent 表现为 `state = running`、pid 在、但没有 socket、`agent.log` 一个字不写，`pgrep -x SecurityAgent` 能看到在等授权。处置：`security delete-generic-password -s com.keyland.kek -a 'kek@<规范路径>'` 再 `keyland init`。CI/自动化要么固定签名身份，要么用 `KEYLAND_INSECURE_KEK_FILE`。
- KEK 与 bearer 在钥匙串里**按数据目录分区**（账号 `kek@/private/tmp/kl-la` 这种，`KeychainScope`）：以前是固定账号，两个 `KEYLAND_HOME` 会共用同一把主密钥。
- 因此留了一个显式开发后门：`KEYLAND_INSECURE_KEK_FILE=<path>` 把 KEK 存 0600 文件，每次调用都打警告。它是给测试/无签名开发机用的，不是产品模式。

## 11. 里程碑与验收（每项都要跑绿才算完）

| | 内容 | 验收（可执行） |
|---|---|---|
| M0 ✅ | Core：Keychain KEK + wrap/unwrap + SQLite store + CLI `init/add/get/ls` | 重启进程后取回一致；AAD 改 1 bit ⇒ 解密必须失败；`vault.db` 里 `strings` 搜不到明文；`stat` 目录 0700/文件 0600 |
| M1 ✅ | `kind=ssh_key`：解析校验 + 导出 + `ssh-add --apple-use-keychain` | `ssh-keygen -y` 推得的公钥指纹 == `public_hint`；导出文件 mode 精确 `0600`；对真实 sshd（本机 or 容器）`ssh -T` 成功（补 `RESEARCH.md` 里欠的 S7） |
| M2 ✅ | Infisical 兼容只读子集 + 常驻 agent | `infisical secrets-manager run --domain=http://127.0.0.1:PORT --projectId=… -- printenv K` 打出我们库里的值；`secrets export --format=json/dotenv` 同（0.45.19 命令名带 `secrets-manager`，`--format` 才是格式） |
| M3 ✅ | OpenSSH agent（先 ed25519） | `SSH_AUTH_SOCK=…/ssh.sock ssh -T git@github.com` 成功且 `~/.ssh` 无私钥落盘；`audit` 里有每次签名 |
| M4 | 菜单栏 UI + 备份/恢复 + 定期 job | UI 列表/搜索/复制/到期；恢复后指纹全对；iCloud 文件在别的机器上能 `restore`（手动验一次即可） |
| M5 | token 特性 | 生成器（GitHub PAT/GH、AWS AKIA、Stripe sk_、JWT 长度校验）；`expires_at` 到期前 7/1 天发 `UNUserNotification`；轮换写 `item_history` |

INFERENCE 工作量：M0–M2 全职 2–3 周；M3 +1–2 周（agent 协议 + RSA/ECDSA 签名实现）；M4 +1–2 周；M5 +1 周。

## 12. 依赖与打包

零第三方 SwiftPM 依赖（安全工具的供应链考虑）：
- SQLite：`systemLibrary` target `CSQLite`（`link "sqlite3"`，SDK 自带 `sqlite3.h`），不引 GRDB。
- HTTP：`Network.framework` `NWListener` + 自己写 HTTP/1.1 解析（我们只收 `Content-Length` 的定长体，不支持 chunked 请求；响应 `Connection: close`，避免 keep-alive 状态机）。
- 加密：`CryptoKit`（`AES.GCM`、`HKDF`、`Curve25519.Signing`、`P256/P384/P521`、`ChaChaPoly`）。**Apple 的 CryptoKit 没有 PBKDF2/Argon2** ⇒ 备份口令派生走 `CommonCrypto` 的 `CCKeyDerivationPBKDF`（`kCCPBKDF2` + `kCCPRFHmacAlgSHA512`，`Backup.swift:115`），系统库零依赖，`Cipher.swift` 本来就在用它 —— 已定，不引 `swift-crypto`。另一条不相干的：OpenSSH 私钥口令要的是 `bcrypt_pbkdf`（Blowfish 版，CommonCrypto 也没有），自己实现在 `BcryptPBKDF.swift`，P/S 表从 OpenSSH `openbsd-compat/blowfish.c` 机器抽取。
- 打包：SwiftPM `release` 构建 → 脚本组装 `.app`（`Contents/MacOS/keyland` + `Info.plist`(`LSUIElement`) + `Resources/`）→ `codesign` → `notarytool`。Homebrew cask 后续（本地先 `brew install --HEAD` 不做）。最低系统：macOS 14（`AES.GCM`/`HKDF` 10.15+ 就够，但 NWListener/通知/CI 目标取新）。

## 13. 风险与未决

1. **备份口令是唯一边界**（§8 定的方案）——口令弱 ⇒ 备份外流即全丢。缓解：默认强制 20+ 字符随机口令并提示打印/存密码管理器；考虑 `--no-passphrase`（KEK 派生，仅限同机灾备）双模式。
2. Keychain ACL 弹窗在开发期会卡自动化：所有 CI/本地脚本统一用同一 identity 签名；一旦换 identity 会重新弹窗（实测 §12）。
3. RSA/ECDSA SSH 签名要手写字节布局（`ssh-rsa` blob + `SecKeyCreateSignature` 的 DER↔raw 转换）——最容易出错的一块，单列测试用 `ssh-keygen` 交叉验证。**M3 只交付了 ed25519**：agent 干脆不把 rsa/ecdsa 条目列给 ssh（不列就不会被挑中），存储与导出照常；补上签名前别把它们提前放出去。
4. 明文内存清零只是尽力（§5），若要做到强保证需要自定义敏感缓冲；M2 后评估。
5. HTTP 端口随机 ⇒ 第三方脚本要拼 URL：CLI 提供 `keyland url` 输出 `http://127.0.0.1:PORT/api`，并在 UI 里常驻可复制。
6. 不实现 `infisical agent` 兼容（地址硬编码上游，物理上不可能）；用户若依赖官方 agent，迁到我们的 `SSH_AUTH_SOCK`/`keyland run`。
7. `RESEARCH.md` 是上游调研档案，产品文档只写本文件；两者不要互相抄实现细节。
8. `rotation_due_at` 是个空列：schema 有、备份带、恢复落不回（`Vault.addItem` 不收这个字段）。M4 二选一 —— 补 CLI `--rotate-in` 并在 UI 里当第二种到期显示，或者干脆删列。UI 现在不显示它，`ui dump` 也不带（省得看着像有）。
9. `ui dump` 默认**不问** ssh 状态：`SSHKeyring.status()` 会顺手把过了 TTL 的 unlock 收掉（和 agent 的周期清理同一个函数），只读命令不该有这个副作用，所以挂在 `--ssh` 上。真菜单栏（常驻进程里的 `keyring`）没这个问题。

## 14. 实现进度

**M0 已完成**（2026-12-08）。代码：`Package.swift` + `Sources/CSQLite/`（系统 sqlite3 modulemap）+ `Sources/KeylandCore/{Util,Keychain,Crypto,SQLiteDB,Paths,Store}.swift` + `Sources/keyland/main.swift`（CLI：`init/status/project add|ls/add/ls/get/rm/audit/version/help`）。测试：`Tests/KeylandCoreTests/{EnvelopeTests,StoreTests}.swift`，23 例全绿。

M0 验收对照（都是跑过的，不是设计意图）：

| §11 的验收项 | 结果 |
|---|---|
| 重启进程后取回一致 | ✅ 测试里换 `Vault` 实例重开同一个库文件；CLI 多次进程调用同样通过 |
| AAD 改 1 bit ⇒ 解密失败 | ✅ `testSingleBitFlipFails`（值的与 DEK 的密文各翻 1 bit）+ `testTamperedRowInDBFails`（直接 `UPDATE` 库里的 `cipher` 列，并且留下 `ok=0` 审计）+ `testCrossRowCipherSwapFails`（整行六元组搬到另一条 item） |
| `vault.db` 搜不到明文 | ✅ `testPlaintextNeverHitsDiskFiles` 同时扫 `vault.db`/`-wal`/`-shm`；CLI 实测 `grep -c` 三个文件都是 0 |
| 目录 0700 / 文件 0600 | ✅ `testDirIsPrivate` + CLI 实测 `stat`：目录 700、`vault.db` 600、KEK 文件 600、`--out` 导出 600（进程启动即 `umask 0077`） |

真 Keychain 路径也跑过：`KEYLAND_HOME=/tmp/kl-kc keyland init|add|get`（不设 `KEYLAND_INSECURE_KEK_FILE`）rc=0，KEK 落在 `com.keyland.kek/kek`，跑完已删除。

写 M0 时踩到并修掉的两个真 bug（别回退）：
1. `AES.GCM.seal` 忘了带 `authenticating:`，而 `open` 带了 ⇒ 任何解密都失败；所有"期望抛错"的用例当时是假绿，靠加了正向对照（同一份密文用正确参数必须能解开）才暴露。
2. `Data` 切片共享底层 buffer：`box.ciphertext` 直接 `append`/`subdata(in: 0..<n)` 会错（一次直接 SIGTRAP 在 `Data.subdata(in:)`）⇒ 现在统一先转 `[UInt8]` 再切，`ciphertext||tag` 与 nonce 的组合走 `SealedBox(combined:)`。

**M1 已完成**（2026-12-08）：`Sources/KeylandCore/SSH.swift`（openssh-key-v1 离线解析）+ CLI `add --kind ssh_key` 校验/自动指纹、`export ssh`、`verify ssh`。测试 32 例全绿（新增 `SSHTests` 9 例）。

M1 验收（真跑过）：

| §11 的验收项 | 结果 |
|---|---|
| `ssh-keygen -y` 推出的公钥指纹 == `public_hint` | ✅ 单元里让 OpenSSH 自己算并比对；CLI `verify ssh` 三方对账（库里记的 / 库里字节推的 / OpenSSH 算的）全等 |
| 导出文件 mode 精确 0600 | ✅ `open(..., 0600)` + `fchmod`，`stat` 实测 600；已存在时 `O_EXCL` 拒绝覆盖（rc=2），`--force` 才覆盖 |
| `ssh-add --apple-use-keychain` 可用 | ✅ 独立 `ssh-agent` 里 `ssh-add -l` 列出同一指纹 |
| 对真实 sshd `ssh -T` 成功 | ✅ OrbStack 起 `alpine:3.20 + openssh`（127.0.0.1:2222，`PermitRootLogin prohibit-password`，`PasswordAuthentication no`），拿 **keyland 导出的私钥** `ssh root@127.0.0.1` → `SSHD_AUTH_OK uid=0`；再把私钥文件挪走、只留 agent → `AGENT_ONLY_OK` |
| 库里无私钥明文 | ✅ `grep -c` 对 `vault.db`/`-wal`/`-shm` 全部 0 命中 |

解析层的取舍（重要，别当成 bug）：`openssh-key-v1` 的公钥 blob 是明文存放的，所以**带口令的 key 也能离线算指纹**（实测 `bcrypt/aes256-ctr` 那把照样出指纹），不需要临时明文落盘。老式 PEM（`BEGIN RSA PRIVATE KEY`）没有这个性质 ⇒ 只登记类型不登记指纹，CLI 打警告，要靠 `verify ssh --pub` 补。截断的 openssh key 在 `add` 时就被拒（私钥段声明长度与剩余字节必须吻合）。

未做（有意）：解 ssh 口令（M3 的 agent 才需要）、把 passphrase 单独存字段、`ssh-agent` 协议。

**M2 已完成**（2026-12-08）：`Bearer`（JWT 形状凭据）、`JSON`/`HTTP`（手写序列化与解析）、`Agent`（路由）、`Listener`（POSIX loopback + UDS）、`LaunchAgent`（开机自启），CLI 加 `serve`/`url`/`token`/`agent install|uninstall|status`，条目加 `environment` 维度。测试 49 例全绿（新增 `APITests` 9 + `HTTPTests` 8）。

M2 验收（真跑过，官方 CLI 0.45.19 直连 `127.0.0.1:18080`）：

| 项 | 结果 |
|---|---|
| `secrets-manager run … -- printenv GITHUB_TOKEN` | ✅ 打出库里的 `ghp_real_12345` |
| `secrets-manager secrets export --format=json/dotenv` | ✅ stdout 与写文件都对；`DB_URL='postgres://root@h:5432/db'` 说明 `{USER}` 插值通了，`LITERAL='literal {USER} here'` 说明 `{{USER}}` 转义通了 |
| 环境隔离 | ✅ `--env=prod` 只给 `prod-only` 那条，dev 的同名条目不串 |
| `login status` | ✅ `✓ Authenticated as machine identity`、`Token expiration: 3649d 23h`（claims 里的 `exp` 真被读到） |
| `login --method=universal-auth` | ✅ `--plain` 原样打回我们的 bearer |
| `projects get` / `environments get` | ✅ 表格出 slug/id，环境出 `dev`+`prod` |
| 认证边界 | ✅ 无 token → 401 `{statusCode,error,message}`（CLI 打印我们的 message）；TCP 上 `/v1/items`、`/v1/reveal`、`POST /api/v3/secrets/raw/*` 全 404；UDS 免 bearer 能 reveal |
| 单实例 | ✅ 同数据目录第二个 `serve` 被 `flock` 拒 |
| launchd 全周期 | ✅ `agent install` → `launchctl print` `state = running`、随机端口 `/v1/health` 有响应、UDS 能解自己库里的值、`plutil -lint` OK；`uninstall` → 进程被收走、socket 与 port 文件都清掉 |
| 明文与留痕 | ✅ 走完 HTTP 读之后 `vault.db`/`-wal`/`-shm` 里 `grep -c` 仍为 0；审计每笔 `reveal` 带 `env=` |

修掉的六个真 bug（都会咬人，别退回）：
1. `DispatchSource` 信号源没被住 → 出作用域就释放，处置退回 `SIG_IGN`，**`kill -TERM` 与 launchd bootout 都弄不死 agent**（实测 bootout 之后它还在正常服务）。现在 source 由 `AgentService` 持有，`handleSignals()` 统一装。
2. 信号处理队列用 `.main` 时事件排不到（主线程堵在 `run()` 里）；换私有队列后又出现收尾竞争：信号线程刚 `unlink` socket，主线程 `run()` 返回直接 exit，port 文件留下 ⇒ `stop()` 现在带锁且幂等，CLI 在 `run()` 之后再 `stop()` 一次，等它真清完。
3. `universal-auth/login` 原本挂在 bearer 校验之后 ⇒ 手里没 token 时永远走不到，等于废掉。现在它是 bearer 检查之前唯一放行的 POST，自己验 `clientSecret`。
4. `{X}` 插值的 `depth`/`stack` 是每次递归的局部变量 ⇒ `A={B}`、`B={A}` 会一路递归到爆栈。现在跨递归共享，绕圈与超过 8 层都留占位。
5. `{{X}}` 少打左花括号（输出 `X}` 而不是 `{X}`）——写测试断言时才暴露。
6. 请求头只在"没读到 `\r\n\r\n`"时才查大小上限 ⇒ 一个完整但超大的头照样收（32 KiB 上限形同虚设）。现在找到头尾也量一次。

CLI 侧事实纠正（0.45.19）：读命令在 `secrets-manager secrets` 组下；`export` 的 `-o/--output-file` 是**写文件的路径**，`--format` 才是格式；`run` 会自己丢掉名为 `USER` 的条目（`reserved secret name`），不是我们的 bug。

未做（有意）：兼容写端点（`compat=subset` 只有读）、UDS 面上的写操作（GUI 要的时候再加）、bearer 自校验（整串即凭据）。

**M3 已完成**（2026-12-09）：`SSHAgent.swift`（agent 协议编解码 + 消息机）、`SSHKeyring.swift`（身份从哪来：库 + unlock 锁存 + `ssh-add` 临时的）、`SSH.swift` 补 openssh bcrypt-PBE 解密与"从 32 B seed 补全密钥对"、`Listener.swift` 加 `serveSSH`（`ssh.sock`），CLI 加 `ssh-sock`/`unlock`/`lock`，`status` 出 ssh 表（谁能签、为什么不能签）。测试 **96 例全绿**（M2 结束时 49）：新增 `SSHAgentTests`、`SSHAgentSocketTests`、`SSHKeyringTests`、`SSHDecryptTests`、`LaunchAgentTests`、`PathUtilTests`、`KeychainScopeTests`。

M3 验收（真跑过。OrbStack 里 `alpine + openssh` 的 sshd 听 `127.0.0.1:2222`，`PermitRootLogin prohibit-password`、`PasswordAuthentication no`，容器里只放公钥）：

| §11 的验收项 | 结果 |
|---|---|
| ssh 经自研 agent 认证成功 | ✅ `SSH_AUTH_SOCK=$(keyland ssh-sock) ssh -p 2222 root@127.0.0.1` → `AGENT_AUTH_OK / root / Linux`；整条连接 0.09 s（bcrypt 在 unlock 时就跑完了） |
| `~/.ssh` 无私钥落盘 | ✅ 全程只有容器侧的 `authorized_keys`；`ls ~/.ssh` 里找不到本次任何 key（`keyland` 从没往那儿写过） |
| `audit` 有每次签名 | ✅ `ssh-agent agent_sign … fp=SHA256:… data=228B`，另有 `agent_unlock`/`agent_lock`/`agent_add`；权限不够时 `agent_denied`（带"库里有条目但签不了"或"口令没解"原因，但仍回 `AGENT_FAILURE`，不告诉对面库的形状） |
| 真 OpenSSH 客户端的其余用法 | ✅ `ssh-add -l`/`-L` 列出我们的身份与 comment；`ssh-add <库里已有的 key>` 不产生重复身份；`ssh-add <库外 key>` 进临时表（`keyland status` 打"另有 1 条"）、`-d` 撤掉、`-D` 只清临时不动库 |
| 带口令的 key | ✅ 锁着时 `Permission denied`；`keyland unlock` 后 `PWKEY_AUTH_OK`；`keyland lock` 之后又 `Permission denied` |

修掉的六个真 bug（都会咬人，别退回）：

1. **应答漏了分帧长度头**：`serveSSH` 直接把 payload 写回 socket，真客户端 `ssh-add -l` 立刻 `error fetching identities: invalid format`，agent 日志还在喊"帧超过 262144 B"（客户端把裸 payload 的头 4 字节当长度，之后我们读到它吐回来的垃圾）。加 `SSHFrame.wrap`；并补 `SSHAgentSocketTests`——真 socket 上裸客户端往返，单元层直接喂 payload 是看不见这层的。
2. **换 `KEYLAND_HOME` 不再共用主密钥**：KEK/bearer 以前在钥匙串里是固定账号 `kek`/`bearer`，第二个库 `init` 会悄悄拿到第一个库的 KEK。现在账号带规范路径（`KeychainScope`+`PathUtil`）。注意 `URL.resolvingSymlinksInPath()` 对**还不存在**的目录什么都不做，`/tmp/x` 与 `/private/tmp/x` 会算成两个账号（同一个库两把 KEK）⇒ 得自己 realpath 最近的已存在祖先再把缺的那截接回去。
3. **`agent install` 把相对路径写进 plist**：`./.build/debug/keyland` 装的时候能执行，launchd 的 cwd 是 `/`，于是永远起不来——`state = spawn scheduled`、`agent.log` 空白、什么错都不报。现在装的时候就变绝对路径，并要求是**普通文件**（目录也能过 `access(X_OK)`）。M2 那次"launchd 全周期 ✅"是用绝对路径调用装的，正好绕过这个洞。
4. **多余位置参数被静悄悄忽略**：`keyland add ssh X` 会存出一个名叫 `ssh` 的条目。管钥匙的 CLI 不该猜，现在直接报错退出。
5. **CLI 顶层不接错误**：任何 `throw` 都变成 `Fatal error: Error raised at top level` + 栈回溯（重名 `add` 就中招），脚本没法分辨失败原因。子命令挪进 `dispatch()`，顶层统一 `fail("\(error)")`，退出码 2。
6. `unlock`/`lock` 的位置参数索引错了一位（`args.positional` 里已经不含命令名），永远报"缺 --name"。

顺带：`addEphemeral` 先 `refresh()`，否则看不见库里已有的条目，`ssh-add` 同一把 key 会出现两条一模一样的身份。

**发布准备（2026-12-10）**：写用户向文档（`README.md`、`docs/getting-started|cli|ssh-agent|infisical-compat|security-model|roadmap.md`、`SECURITY.md`、`CONTRIBUTING.md`）时定了条规矩：**文档里每条命令、每段输出都必须是实跑的**。于是把默认数据目录、launchd、官方 CLI 三条路全跑了一遍，抓到四条真的：

1. `keyland status` 在**没建库的目录上会把库建出来**（构造 `Vault` 就 migrate 建表 + WAL），而那行"（未建库）"的判定取在 open 之后 ⇒ 永远打印"已建库"。现在先判断再打印，未建库只报目录与 KEK 去处并 `rc=2`，`openVault()` 里给 status 开的豁免一并删掉（不再需要）。
2. `url --print-env` 先打一行裸 URL，`eval "$(keyland url --print-env)"` 会把 URL 当命令执行（zsh：`http://127.0.0.1:18080 is a virtual file`），而 help 里写着"能直接 eval"。改成只打 `export` 行；"agent 没在跑/是残骸"两种情况从 stdout 提示改成 stderr + 退出码 2。
3. `--expires 2027-03-01` 按 UTC 解析、按本地显示 ⇒ `ls` 打 `2027-03-01 08:00:00`（东八区），看着像差一天。改成按本机时区解析（用户写日期想的是自己那儿的零点）。
4. 兼容层只认 `/api/v1/projects/<id|slug>`，而新版 CLI 的 `projects get <slug>` 打 `/api/v1/projects/slug/<slug>` ⇒ `Project "work" doesn't exist`。三种寻址都认了，`testProjectDetailsAndIdentities` 补断言（总数仍 **96 例全绿**）。

两条上游事实补档：`INFISICAL_URL_NO_UPDATE` 对 `secrets-manager projects|environments …` 不生效，会退回 CLI 配置文件里的域名（实测打到上次 spike 的 18080）⇒ 文档要求每条命令显式 `--domain`；`--projectId` 在新版已标 deprecated，推荐 `projects get <slug>`。

审计现状核实：bearer 缺失/错误的 `401` 只有 `agent.log` 一行（`tcp GET /api/v4/secrets → 401 (bearer)`），**不进 `audit` 表**；这条连同 `agent.log` 轮转一起进了 M4。文档另有两处诚实修正：项目不存在时兼容层回的 `error` 码是 `SecretPathNotFound`（严格说不对，CLI 不看该字段）；`docs/security-model.md` 明确写了"防文件外流，不防同 uid 进程"。

**M4-1 已完成**（2026-12-11）：`Backup.swift`（`.klb` 容器：38 字节明文头 + AES-256-GCM、`BackupStore` 负责本地/云端两份落点与保留策略）、`BackupTests`（23 例）、CLI 加 `backup` / `restore`。测试总数 **119 例全绿**（74.9 s）。

**M4-2 已完成**（2026-12-11）：恢复口令托管（`Recovery.swift`，§4 已记）。备份派生出口令就顺手写进钥匙串 `com.keyland.recovery`，`restore` 取值顺序 = 显式输入 > 托管条目 > 交互问，并且会说明用了谁；`keyland recovery [ls|show NAME|rm NAME]` 查看与删除；`--no-keychain` / `--icloud-sync` 两端可控。顺手补上 `restore` 一直漏记的审计行（`key=stored:NAME|provided|kek`）并新增 `recovery` 动作。测试总数 **126 例全绿**（75.4 s，新增 `RecoveryTests` 7 例）。

定下来的几件事：

1. **整个 38 字节明文头做 AAD**，不是只盖密文。`kdf`、`rounds`、`salt`、`version` 里任何一个被动过都必须认证失败——否则会出现"把轮数改小照样解得开"的静默降级，那是密钥工具最不该有的失败模式。
2. **头解析必须能单独跑**（`Backup.inspect` / `Backup.parameters(of:)`）。恢复前得先知道 `kdf`/`rounds`/`salt` 才能派生密钥，所以"读头"和"解容器"是两步；第一版把解析写在 `open()` 里，抽出来之后 `restore` 的错误路径才能分句说话。
3. **两种密钥来源分工明确，不互相冒充**。`kdf=1` 口令（PBKDF2-HMAC-SHA512 60 万轮、随机 salt）能跨机，代价是口令强度就是全部边界，所以策略硬编码：少于 20 字符、首尾带空白、中间夹换行一律拒，**没有绕过开关**。`kdf=2` HKDF(本机 KEK) 不要口令，但 KEK 在钥匙串里的账号是 `kek@<数据目录规范路径>`（按目录分区是有意的），所以换机器、换 `KEYLAND_HOME` 都解不开——它只配当同机安全网，文档里就这么写。
4. **口令一律不进 `argv`**：`--stdin` / `--passphrase-from-file` / `--passphrase-from-env` / 交互回退，`ps` 里不该躺着口令。`--gen-passphrase` 的口令只打一次。
5. **恢复是两遍**。第一遍全量校验（库结构版本、项目/环境名合法、`kind` 认识、base64 可解、`ssh_key` 还得能解析且与 `public_hint` 指纹一致），第二遍才写；`--merge` 撞名不覆盖、记冲突，`--replace` 必须 `--yes`，两种模式动手前都先写一份 `pre-restore-*.klb`（`kdf=2`，真验过它解得开）。`--dry-run` 连 pre-restore 都不写，这样"库没动"是真的没动。
6. `Backup.saltSize` / `keySize` / `headerSize` 提到 `public`——它们是格式的一部分，CLI 在另一个模块，拼错误信息要用。`maxPositional` 给 `backup` 记 0，多余位置参数必须报错而不是被吞。

已知限制（写进 `docs/backup.md`）：`rotation_due_at` 随备份写出但恢复时落不回（`Vault.addItem` 不收这个字段，库里那列一直空着）；备份不含 `audit` 与 `item_history`；不压缩不增量；iCloud 那份是普通拷贝，靠容器里的口令撑强度，读回要先 `startDownloadingUbiquitousItem` 再轮询（macOS 27 上被"优化存储"腾掉的文件是占位，直接解会撞认证失败）。

**M4 收尾（2026-12-12）**：菜单栏 UI（`MenuModel.swift` + `MenuBar.swift` + `ui run|dump|smoke`）与定期 job（`Jobs.swift` + `jobs ls|run` + `serve/ui run` 里的 30 秒 tick）。测试 **142 例全绿**（75.4 s，新增 `MenuModelTests`、`JobsTests` 等）。

实测过的：`ui dump` 的列表/搜索/到期与菜单同源；`ui smoke --open` 里搜索框真拿到键盘焦点、`--query` 过滤后只剩匹配行；点一行 ⇒ `pbpaste` 就是值、`audit` 里 `actor=menu`、`--copy-ttl 2` 到点剪贴板被清而 `--copy-ttl 0` 不清；`jobs run` 打出的排期是 `+6 h` / `+7 d`、同一刻再跑就是"没有到点的 job"；`serve --tick 2` 起 6 秒内两类 job 各跑一次、`kill -TERM` 干净收摊。

踩到的坑（四条都是"看着是 A 其实是 B"）：

1. **菜单弹开之后 GCD 主队列不泵**。`performClick` 进的是 `NSEventTrackingRunLoopMode` 的模态事件跟踪，`DispatchQueue.main.async`/`asyncAfter` 在那段时间里根本不跑：`menuWillOpen` 里靠 async 把焦点给搜索框的那一下从来没生效（`ui smoke` 一开始报的是假的 `false`，因为探针自己也没跑）。凡是"菜单开着时还要做事"都得挂 `RunLoop` 的 `.common` 模式（`MenuBarController.delay(_:body:)`）。
2. **搜索框拿到焦点时，`window.firstResponder` 是 field editor**（一块 `NSTextView`），不是那个 `NSSearchField`；判焦点要跟 `search.currentEditor()` 比。
3. **`NSApp.terminate` 对从终端裸起的进程不一定管用**：退出走的是 AppleEvent，没有 bundle / 没在 LaunchServices 注册的进程收不到，于是 `run()` 不返回、进程赖着不走（`NSApp.stop` 也没让它返回）。现在 `terminate()` = `cancelTracking()` + `terminate` + 一个 common 模式 timer 兜底 `exit(0)`，菜单里的「退出」和 `ui smoke` 共用这一条路。
4. **`screencapture` 在没有"屏幕录制"授权时不报错，只给你一张全黑的图**（同一台机器两次抓图像素级相同 = 画面根本没进去）。所以渲染层的验收不能只靠截图：结构靠 `ui smoke --print-menu` 打文本，行为靠剪贴板与审计，截图只当锦上添花。
5. 顺手记一条设计回退：`--click` 原来隐含"把菜单弹开"，于是 harness 一点就卡在模态里出不来。现在 `--click` 只触发那一行的动作（不开菜单也能点，`performActionForItem` 不要求可见），弹菜单是 `--open` 的事。
