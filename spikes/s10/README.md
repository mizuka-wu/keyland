# S10：官方 `infisical` CLI 的 HTTP 请求面（一手抓包）

目的：为 keyland 的「Infisical 只读兼容子集」定下**必须实现的端点与响应字段**。全部结论来自对官方 CLI 的一手抓包，不做二手引用。

## 0. 环境与工具

| 项 | 值 |
|---|---|
| CLI | `/opt/homebrew/bin/infisical` **0.45.19**（`User-Agent: cli/0.45.19`） |
| 黄金样本实例 | `infisical/infisical:v0.167.23` @ `127.0.0.1:18081`（s4 spike 栈：pg + valkey + api，数据卷 `spikes/s4/data`） |
| 记录型代理 | `proxy.py`，监听 `127.0.0.1:18099` → 原样转发 `127.0.0.1:18081`，每次交互一个 JSON 落在 `captured/NNN-<path-slug>.json` |
| 认证 | s4 的机器身份访问令牌（Keychain `com.infshell.spike.s4.v2` / `INFISICAL_TOKEN`，经 `s4 inject` 注入子进程 env），长度 898，前缀 `Bearer eyJ` |
| 令牌脱敏 | 代理只记 `authorization: {len, prefix}`；正文里凡等于令牌的值替换成 `<<TOKEN_REMOVED>>`。收尾扫描：`captured/` + `tmp/` 里令牌全文命中 **0 个文件** |
| 项目 | slug `s4spike`、id `c3fb9135-803c-4721-b4bd-4f0099bcfdee`、环境 `dev`（Contract 里写的 `s4proj` 在实例中不存在） |

脚本：

```
proxy.py    记录型转发代理；控制端点：GET /__proxy/mark/<名>（分隔标记）、
            GET|POST /__proxy/mangle（响应改写规则，做删字段实验）、GET /__proxy/state
cli.sh      打标记 + 带 Bearer 跑一条 CLI 命令（--domain 指到代理、HOME 隔离在 tmp/home、stdin=/dev/null、默认 timeout 30s）
api.sh      带 Bearer 直打 18081/18099（令牌只走 curl 的 stdin 配置，不进 argv）
mangle.sh   下/清响应改写规则；exp.sh  一次实验 = 下规则 → 跑 CLI → 清规则 → 摘要
```

复现：`cd ../s4 && ./flow.sh restart`（需先 `orb start`）→ 起 `proxy.py` → `./cli.sh <标记> <CLI 参数...>`。
真实实例的写测试（`secrets create` / `secrets delete`）建的 `S10_PROBE_TOKEN`、`S10_WRITE_PROBE` 两条 secret 已删回原状。

**domain 语义（先确认过）**：`--domain` 的默认值是 `https://app.infisical.com/api`，但 CLI 会把路径拼成 `/api/...`——实测 `--domain http://127.0.0.1:18099` 与 `--domain http://127.0.0.1:18099/api` **都**打 `/api/v4/secrets`（`046`）。即：末尾 `/api` 被规范化掉，再由 CLI 补上 `/api/…`。我们的服务只需在根上挂 `/api/…`，两种写法都吃。

## 1. 表一：命令 → 依次发出的请求

只列 CLI 自己发的请求（UA=`cli/0.45.19`）。「文件」列是 `captured/` 里的编号。

| 命令 | 请求序列（method path + query/body 关键字段 → 状态） | 文件 |
|---|---|---|
| `secrets-manager secrets export --env=dev --format=json --projectId=<id>` | ① `GET /api/v4/secrets?projectId=<id>&environment=dev&secretPath=/&recursive=false&includeImports=true&includePersonalOverrides=true&expandSecretReferences=true` → 200 `{secrets:[…],imports:[…]}` | `001` |
| 同上，默认 dotenv 格式 | 同上（一次请求，格式纯客户端渲染） | `002` |
| 同上 `--format=yaml` / `--format=csv` | 同上（四种格式 json/dotenv/yaml/csv 都是同一次请求，差别只在本地渲染） | `048`,`049` |
| `secrets-manager secrets get NAME --env=dev --projectId=<id>` | 同 ① | `003` |
| `run --env=dev --projectId=<id> -- sh -c '…'` | 同 ①（**只此一个请求**，不探测 `/api/status`） | `004` |
| `run --env=dev`，仅有 legacy `.infisical.json`（`workspaceId`） | **0 个请求**，本地即失败：`Project ID is required when using machine identity`（机器身份令牌不吃项目配置文件） | 无（`tmp/out/30-run-infisical-json.log`） |
| `run`，改用 `INFISICAL_PROJECT_ID=<id>` 环境变量 | 同 ① → 200 | `045` |
| `run --path /api --recursive`（路径不存在） | ① 同端点，`secretPath=%2Fapi&recursive=true` → **404** `{statusCode:404,error:"SecretPathNotFound",message:"Folder with path '/api' …"}` | `034` |
| `secrets-manager secrets export --include-imports=false --expand=false` | ① 同端点，`includeImports=false&expandSecretReferences=false` → 200 | `035` |
| `login status` | ① `GET /api/v1/identities/details` → 200 `{identityDetails:{organization:{id,name,slug}}}` | `009` |
| `secrets-manager projects get --projectId=<id>` | ① `GET /api/v1/projects/<id>` → 200 `{project:{id,slug,name,environments:[…]}}` | `014` |
| `secrets-manager environments get --projectId=<id>` | ① `GET /api/v1/projects/<id>`（环境直接取自 `project.environments`，**没有** 独立的 environments 调用） | `015` |
| `secrets-manager secrets create K=V --projectId --env dev` | ① `GET /api/v4/secrets?…`（先做"已存在就整体失败"的存在性检查）→ ② `POST /api/v3/secrets/raw/K`，body `{workspaceId,type:"shared",environment:"dev",secretPath:"/",secretValue:"V"}` → 200 `{secret:{…}}` | `032`+`033` |
| `secrets-manager secrets delete K… --type shared --env dev --projectId --yes` | ① `DELETE /api/v3/secrets/raw/K`（**无 query，参数在 body**：`{secretName,workspaceId,environment,type,secretPath}`）→ 200 `{secret:{…}}`，每个 key 一次 | `043`,`044` |
| `login --method=universal-auth --client-id X --client-secret Y --plain` | ① `POST /api/v1/auth/universal-auth/login` body `{clientId,clientSecret}`；真实凭据缺失时 401 `{statusCode,message:"Invalid credentials",error:"UnauthorizedError"}` | `020` |
| `init --project-id=<id>`（非交互） | **0 个 CLI API 调用**：直接判定"无登录会话"并开浏览器 `GET <domain>/login?callback_port=<port>`；随后**是浏览器**在打 `GET /api/status`、`GET /api/v1/admin/config`、`POST /api/v1/auth/token`(404) 与一堆静态资源 | `005`–`008` |
| `org list`、`service-token create …` | 同上：token-auth 下直接回落浏览器登录，无任何 CLI API 调用 | `010`–`013`、`016`–`019` |
| `agent start --config <yaml>` | **一个请求都没打到我们的域**（见 §5） | — |
| `secrets export`（顶层旧名） | 本地失败：0.45.19 顶层 `secrets` 只剩 `agent-proxy/delete/folders/generate-example-env/get/set`，**没有 `export`**；`export` 与 `set`→`update` 一代命令已改名到 `secrets-manager secrets …` | — |

请求头实测（对 CLI 的全部请求做过全量统计）：

- 恒定：`User-Agent: cli/0.45.19`、`Accept-Encoding: gzip`、`Connection: close`、`Host`
- `Authorization: Bearer <token>`（GET/POST/DELETE 都带；token-auth 全程只有这一个凭据头）
- `Accept: application/json`（**例外**：`GET /api/v1/projects/<id>` 连 `Accept` 都不带）
- `Content-Type: application/json` + `Content-Length`（仅 POST/DELETE）
- **没有任何 `X-Infisical-*` 头**（全量统计 0 次命中）；真实实例返回的一堆安全头（CSP/ETag/`x-frame-options`…）CLI 一概不看
- 实例响应**未 gzip**（无 `content-encoding`），CLI 照收 → keyland 不必实现 gzip

## 2. 表二：每个端点我们自己实现时的最小响应字段集

删字段实验是通过代理改写真实响应（`mangle.sh`）后重跑 CLI 做的，破坏性实验已做 7 组。

### `GET /api/v4/secrets`（唯一必需的读端点）

真实响应：`{"secrets":[{id,_id,workspace,environment,version,type,secretKey,secretValue,secretComment,secretReminderNote,secretReminderRepeatDays,skipMultilineEncoding,createdAt,updatedAt,secretValueHidden,isRotatedSecret,rotationId,secretPath,secretMetadata,tags}],"imports":[]}`

| 字段 | 最小集判定 | 实验证据 |
|---|---|---|
| `secrets[]` 键本身 | **可缺**，缺＝"0 条 secret"，CLI 不报错（`Injecting 0 Infisical secrets`，rc=0） | 删掉整个 `secrets` 键：`026` |
| `secrets[].secretKey` | **必需**。删掉后 CLI 静默把条目压扁（3 条只剩 1 条且值取不到）——它同时是环境变量名 | `024`（`Injecting 1`、`V=` 空） |
| `secrets[].secretValue` | **被消费**；缺失不报错，只注入空值 | `025`（`Injecting 3`、`V=[]`） |
| `imports` | **可缺** | `022`（rc=0，注入正常） |
| `id`/`_id`/`version`/`workspace`/`environment`/`createdAt`/`updatedAt`/`tags`/`secretMetadata`/`secretReminderNote`/`secretReminderRepeatDays`/`skipMultilineEncoding`/`secretValueHidden`/`isRotatedSecret`/`rotationId` | **全可缺**（一次性删掉 14 个：`run` 仍 rc=0 且值正确） | `023` |
| `type`、`secretPath` | **可缺**，只影响展示：`export --format=json` 里变成 `"type":""`、`"secretPath":""`，rc=0 | `027` |
| `secretComment` | INFERENCE：仅展示用（`export --format=json` 的 `comment` 列）。判据：`run` 完全不提它，且与 `type`/`secretPath` 同类的"透传到导出结构"字段；未单独做删除实验 | — |

最小可用响应：`{"secrets":[{"secretKey":"K","secretValue":"v"}]}`（其余按需加 `type`/`secretPath`/`secretComment`）。

错误面（CLI 只消费 `message`）：

- 路径/环境不存在 → **404** + `{statusCode,error:"SecretPathNotFound",message:"…"}`，CLI 原样打印 `message`（`034`）
- 令牌不被接受 → **401** + `message`；改写实验把 200 改成 401 并塞自定义 `message`，CLI 输出 `[status-code=401] [message="keyland: token not accepted"]`（`042`）→ 错误体只要有 `message` 就够；`reqId`/`error` 只进它的报错串

### `GET /api/v1/projects/<projectId>`

| 字段 | 判定 | 证据 |
|---|---|---|
| `project.id` | **必需**（表格 PROJECT ID 列即使他字段全删仍显示） | `031` |
| `project.name`、`project.slug` | 仅展示：删掉后表格对应单元格空白，rc=0 | `031` |
| `project.environments[]`（每项 `id`/`name`/`slug`） | `environments get` 的全部数据来源：删掉后打印空表格、rc=0（不报错） | `030` |

最小：`{"project":{"id":"…","slug":"…","name":"…","environments":[{"id":"…","slug":"dev","name":"Development"}]}}`

### `GET /api/v1/identities/details`

真实响应只有 `{"identityDetails":{"organization":{"id","name","slug"}}}`。删掉 `organization.slug` 后 `login status` 输出**逐字不变**（`028` vs `009`）。
INFERENCE：token-auth 路径下 CLI 对该响应基本无消费——打印用的 Domain / Auth method / Identity id / Token source 分别来自 `--domain`、本地判定、**Bearer JWT 的声明**、`INFISICAL_TOKEN` 环境变量；判据＝响应体里根本没有这些值，删字段无影响。实现时返回 `{}` 或固定组织对象即可（未做空对象实验）。

### `POST /api/v1/auth/universal-auth/login`

请求：`{clientId, clientSecret}`（`020`）。响应最小集**做了定位实验**（一次把 9 个候选字段填成不同值，看 CLI 打印哪个）：

| 实验 | 响应 | CLI 行为 | 结论 |
|---|---|---|---|
| `047` | 200 `{"accessToken":"plain-not-a-jwt"}`（**只有这一个字段**，值还不是 JWT） | `>>>> Successfully authenticated with universal auth!` 并原样打印该值 | **顶层 `accessToken` 就是被消费的字段，且只要它非空**；`identity.*` 全可缺 |
| `041` | 200 `{"identity":{"credentials":{"type","token":"<jwt>","expireAt"}}}` | 打印成功横幅但 `Access Token:` 为空 | `identity.credentials.token` **不被** UA 路径消费 |
| `036`/`037` | 200 有 `identity.*`（含 `credentials.token`）但无顶层 `accessToken` | rc=0，**无任何输出**（既不报成功也不报错） | 缺 `accessToken` → 静默失败，兼容层必须给 |
| `020` | 401 `{statusCode,message:"Invalid credentials",error:"UnauthorizedError"}` | 报错含 message | 失败面同 §2.1：`message` 够用 |

最小：**200 `{"accessToken":"<非空字符串>"}`**——不需要 `identity`，不需要 JWT 形状（`047`）。实现上只要发一个 keyland 自己认得、后续能当 Bearer 用的字符串即可。
补充：`047`/`039` 表明"成功横幅 + 打印"由顶层 `accessToken` 驱动；`041`/`038` 表明只有 `identity.credentials.token` 时也会打横幅但打印为空（INFERENCE：CLI 回退去把 `credentials.token` 按 JWT 解析——非 JWT 形状的 `036`/`037` 连横幅都没有）。两种字段都给（值相同）是最稳的写法。

### 写端点（只读子集之外，一并记下）

- `POST /api/v3/secrets/raw/<KEY>`：请求体 `{workspaceId,type,environment,secretPath,secretValue}`；成功 200 `{secret:{…}}`。**调用前 CLI 必先 `GET /api/v4/secrets` 做存在性检查**（`032`+`033`），所以兼容层若只实现 POST 会先被那次 GET 打回。
- `DELETE /api/v3/secrets/raw/<KEY>`：参数在 **body**（`{secretName,workspaceId,environment,type,secretPath}`），无 query（`043`）。响应 `{secret:{…}}`，INFERENCE：CLI 只看状态码/`message`（打印的是它自己的文案）。

## 3. 结论：`compat=subset` 最少要实现的端点

**核心只读集＝1 个端点**，加两个"让常见命令不难看"的：

1. `GET /api/v4/secrets` — 撑起 `secrets export`（json/dotenv/csv/yaml）、`secrets get`、`run`（含 `--path`/`--recursive`/`--include-imports`/`--expand` 全部变体）。**必需**（`001`–`004`、`034`、`035`、`045`）
2. `GET /api/v1/identities/details` — 只为 `login status` 好看（`009`）。可选
3. `GET /api/v1/projects/<id>` — 只为 `projects get` / `environments get`（`014`、`015`）。可选

按需扩：

4. `POST /api/v3/secrets/raw/<KEY>`（写，`033`）
5. `DELETE /api/v3/secrets/raw/<KEY>`（删，`043`、`044`）
6. `POST /api/v1/auth/universal-auth/login`（`020`、`040`）——只当我们想让 `login --method=universal-auth` 或 agent 能用

**注定不兼容的命令**（要么需要人类浏览器登录会话，要么打我们不会实现的端点）：

- `init`：即使给了 `--project-id` 也先要求登录会话，直接开浏览器（`005`–`008`）
- `org list`/`org switch`、`service-token create`：token-auth 下同样回落浏览器登录（`010`–`013`、`016`–`019`）
- `login`（默认 `--method=user`，邮箱密码/`/v3/auth/login1`、`login2`、`select-organization` 一路）、`logout`、`profile`：人类会话与 web 侧 `/api/v1/auth/token`、`/api/v1/admin/config`（`006`、`007`）
- `agent` / `agent-vault` / `gateway` / `relay` / `proxy` / `cert-manager` / `kmip` / `pam` / `ssh` / `dynamic-secrets` / `scan`（打 posthog）：各自的端点面，全部不在只读子集
- 顶层旧命令名 `secrets export`、`secrets set` 在 0.45.19 已不存在 → 我们的兼容层**不需要**为它们留路径

## 4. 认证路径：token-auth 与 universal-auth 的区别（实测）

- **token-auth（Bearer 直用）**：`INFISICAL_TOKEN` 或 `--token`，CLI **不发任何认证请求**，直接把令牌当 `Authorization: Bearer` 用在业务请求上；机器身份令牌下 `init`/`org`/`service-token` 这类"管理类"命令不给用（回落浏览器登录），但 `secrets export`/`get`/`run`/`projects get` 全通。→ keyland 只要发一种不透明/JWT 字符串并在校验处认它即可。
- **universal-auth**：`login --method=universal-auth --client-id --client-secret`，多一次 `POST /api/v1/auth/universal-auth/login`，响应**必须含顶层 `accessToken`**（§2.4）。非交互、无浏览器。
- **agent**：`infisical agent` / `agent start --config <yaml>`。实测 `auth.type` 只认 `universal-auth`（`auth.type: token` 与 `token-auth` 都明确报 `The auth method 'token' is not supported.`）→ **agent 不能直接用 Bearer 令牌**，这条差异必须记进设计。配置文件不接受 `version:`（带 `version` 会被判成 cert-manager 配置），骨架是 `auth:{type,…}` + `sinks:[{type:dev-null}]`（这套能过解析），clientId/clientSecret 走二进制里的 `ClientIDPath`/`ClientSecretPath`（yaml 键名没试出来，内联 `client-id`/`client-secret`、`clientId`/`client_id`、`client-id-path` 全部读成空路径：`unable to get client id: unable to read file content from file path ''`）。更关键：**agent 的地址恒为 `https://app.infisical.com`**，`--domain`、`INFISICAL_DOMAIN`、配置里的 `infisical.domain`/`general.domain` 都不改它 → 本次无法把 agent 抓到我们的代理上（也因此没向 infisical.com 发出任何凭据）。INFERENCE：agent 的域来自我们没找到的自有配置项或已登录 profile，判据是四种写法均无效。agent 想跑通至少要 UA 登录端点（`020`/`040`）+ 令牌续期（二进制里有 `/v1/auth/token/renew`、`/v2/auth/introspect`、`/v1/auth/checkAuth` 等串，未抓包，不作为实现依据）。

## 5. 实现时的注意事项

- **不能自称 Infisical。** 兼容层只是 **wire-compatible**：keyland 是 keyland，日志/文档/健康检查/错误文案都不得声称自己是 Infisical 实例或"官方服务端"，也不要在响应里伪造厂商标识、版本号、`/api/status` 的 Infisical 语义（实测 CLI 读密钥**根本不问** `/api/status`，`004` 全程只有 1 个请求，所以我们连"假装成 Infisical"的必要都没有）；`error:"SecretPathNotFound"` 这类**字符串错误码是协议的一部分**，可以照抄形状，但文案应说明来自 keyland（`042` 证明 `message` 会原样进用户终端）。
- 不做 E2E 加密/服务端加密的暗示：真实 Infisical 的"encrypted"语义与我们的列级 AES-256-GCM 不是一回事，兼容层只保证字段与状态码形状。
- 关掉 CLI 的遥测是用户侧的事（我们跑测试时 `INFISICAL_DISABLE_TELEMETRY=1`）；keyland 不得充当遥测出口。
- 只要 `/api/…` 前缀正确，`--domain` 带不带 `/api` 都能用（`046`）；不需要为 web UI 提供任何静态资源（CLI 从不取，浏览器登录流除外）。
- 不必实现 gzip / ETag / 304（CLI 带 `Accept-Encoding: gzip` 但接受未压缩；对 API 不发 `If-None-Match`）。

## 6. 收尾状态

- 栈已拆：容器 `infshell-s4-api/pg/valkey` 删除、网络 `infshell-s4` 删除、`orb status` = **Stopped**
- 令牌全文：**`captured/` 与 `tmp/` 内 0 命中**（只留 `authorization` 的 `len`+`prefix`）
- 真实实例上由本 spike 建的两条 secret（`S10_PROBE_TOKEN`、`S10_WRITE_PROBE`）已用 `secrets-manager secrets delete --yes` 删除（`043`、`044`）
- `captured/` 已剔除浏览器登录页拉的静态资源抓包（JS/字体/图片等，CLI 不发这些），保留 `40-init`/`51-org-list`/`60-service-token-create` 三组的 `/login`、`/api/status`、`/api/v1/admin/config`、`/api/v1/auth/token` 作为"这些命令需要浏览器登录"的证据
- 编号：按时间顺序 `001`–`049`，唯一；`021`/`029` 两个空洞是并发跑端口探测留下的 `GET /`（`Go-http-client`，非 CLI 流量），已删
