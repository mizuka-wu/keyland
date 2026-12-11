# 安全模型

这里写的是**已经实现**的东西与其边界,不是计划。计划见 [roadmap.md](roadmap.md)。

## 一句话边界

keyland 防的是**文件外流**:库文件丢了、备份被拷走了、笔记本不在你手上了。它**不防**"这台机器已经被同用户进程或 root 完全控制"——那种前提下 Apple 自己的钥匙串也救不了你(钥匙串 ACL 只管应用程序,不管同 uid)。

任何号称"防同 uid 恶意进程"的本地密钥管理器都是在卖假东西,所以这里明说不装。

## 加密布局

- 每条值一把独立 DEK;值本身用 **AES-256-GCM**,`AAD` 绑 `item_id + version`。跨行搬密文、或者版本对不上(轮换/回滚写错)都会解密失败,不会静默解出错的东西 —— 这条有测试守着。
- 两层:DEK 再由 KEK 加密(`wrapped_dek`),库里同时存 `nonce`×2 与 `tag`(拼在密文尾部)。`alg` 与 `kdf_ver` 两列留着,将来换包装方式不用改语义。
- **KEK** 是 32 B `SecRandomCopyBytes`,存登录钥匙串:`kSecClassGenericPassword`,service `com.keyland.kek`,account `kek@<数据目录规范路径>`,`kSecAttrAccessibleAfterFirstUnlock`。按目录分区是有意为之:两个不同的 `KEYLAND_HOME` 以前会共用同一把主密钥,那是真 bug。
- OpenSSH 私钥段自带的 AES-CTR / bcrypt-PBKDF 是自己实现的(`CryptoKit` 不给 CTR,`CommonCrypto` 给),用系统库,没引第三方。
- `Keychain` 单项写入超过 900 KiB 直接报错而不是被系统悄悄截断(值都存在库里,这条主要是护栏)。

## 文件与socket

| 东西 | 位置与权限 |
|---|---|
| 数据目录 | `~/Library/Application Support/keyland`,`0700` |
| `vault.db` / `-wal` / `-shm` | `0600`(进程启动就把 `umask` 设成 `0077`,所以 wal/shm 建出来就是 0600) |
| `agent.sock` `ssh.sock` `port` `agent.lock` | `0600`,UDS accept 后再用 `getpeereid` 校验 uid == 自己 |
| KEK / bearer | 登录钥匙串,按数据目录分账号 |
| `agent.log` | `0600`,里面是请求行(方法/路径/状态),不写值 |

## 三条面各自的凭据

- **TCP `127.0.0.1:<随机端口>`** —— 必须带 bearer,恒定时间比较;只读;写端点一个都没有;`/v1/*` 这类明文出口在这条面上 404(连"存在"都不承认)。bearer 是 JWT 形状但**签名段是随机数**:整串本身就是凭据,claims 不许当可信输入。它是"防误连"的门槛,不是权限边界 —— 同机任何进程只要读到 `port` 文件或拿到 bearer 就能读值。
- **UDS `agent.sock`** —— 免 bearer,文件权限即凭据。`reveal` 只在这条面上有。
- **UDS `ssh.sock`** —— OpenSSH agent 协议。注意这是 agent 模型的固有性质:**任何能连上它的进程都能请它签名**。缓解手段是:只签 ed25519、带口令的 key 必须 `keyland unlock` 才列出来、`keyland lock` 随时收回、每次签名落审计。想收紧就把 TTL 调短,或者需要时用 `launchctl` 停掉 agent。

## 明文在内存里

- 解密只发生在 agent 进程内;用完对 `Data` 缓冲显式 `resetBytes(in:)`。**这是尽力而为**:Swift 的 `Data`/`String` 会留下不可控的临时拷贝,想做到强保证得全程自定义缓冲区,还没做。
- `keyland get NAME` 把明文写 stdout —— 进了 shell、管道、终端回滚缓冲区、`history`,那就不是 keyland 能管的范围了。
- `keyland export ssh` 落成 `0600` 文件(`O_CREAT|O_EXCL`,已存在就拒绝),写审计;这是**故意留的逃生口**,因为有些工具就是要文件。
- `unlock` 之后口令派生的签名材料在 agent 内存里,`--ttl` 到期自动收回,`lock` 立刻收回。

## 明文离开进程的两条路

菜单栏把值送出去两次，都超出进程内存的范围：

- **剪贴板**。点一行 = `reveal(actor:"menu")` 之后写 `NSPasteboard`，于是值落到系统里，任何同机进程都能读、任何剪贴板管理器都可能归档。三条缓解：附一条 `org.nspasteboard.ConcealedType`（KeePassXC / 1Password 那套社区约定，说"这是密码，别归档别同步"）、默认 15 秒后清（`--copy-ttl`）、而且**只在 `changeCount` 还是我们的时候清** —— 把用户后来复制的心血清掉比不清更糟。注意"到点清"不是安全保证：那 15 秒里值就是公开的，和 `keyland get` 进管道没本质区别。
- **通知**。到期提醒的正文只有名字、项目/环境与相对时间（`MEET_JWT 一周内要到期 · work/dev · 还剩 1 天`），**永远没有值** —— 通知中心是别的 app 也看得见、还会同步到配对设备的地方。发通知这件事本身要求 bundle identifier，所以裸二进制里这条不通：`ui run` 在菜单里明写不可用，`serve` 与 `jobs run` 退成打印（落在 `agent.log`，那是明文文件，同上一节最后一条）。

审计里看得见是哪一条被复制了（`actor=menu`），看不见复制到了哪儿。

## 审计能看到什么

`add / update / delete / reveal / export / verify / login / backup / restore / recovery`，ssh agent 那边是 `agent_sign / agent_add / agent_remove / agent_unlock / agent_lock`；`DETAIL` 只允许指纹、字节数、dest、条数、文件名与"口令从哪儿来的"（`key=stored:NAME` / `key=provided` / `key=kek`），**任何情况下审计里都不会出现明文值或口令**（备份那条只有 `2 条 kdf=pbkdf2:600000 file=keyland-…klb`）。`recovery` 只在读/删本机托管的恢复口令时写（`show NAME` / `rm NAME`），名字算线索、口令值不进。

要诚实说的两点:认证失败的请求(`401`)不进 `audit` 表,只在 `agent.log` 里有一行(列在 roadmap);`agent.log` 本身是明文,别把它同步到云上。

## 备份（`.klb`）

`keyland backup` 把整库加密成一个自洽文件（字节布局与语义见 [backup.md](backup.md)）。安全上要知道的五件事：

- **口令就是唯一屏障**。`kdf=1` 的容器与本机 KEK 完全无关：PBKDF2-HMAC-SHA512、60 万轮、随机 16 B salt。60 万轮只把离线爆破抬到"每条口令约 0.25 s 的单机成本"，救不了短口令。所以 CLI **硬**拒绝少于 20 个字符、首尾带空白、中间夹换行的口令，没有绕过开关。
- **默认情况下，口令在本机还有一份托管副本**。备份时口令会进钥匙串 `com.keyland.recovery`（按数据目录分区，默认不进 iCloud），这样同机 `restore` 不必再报口令。它不是"后门"——换机器、删库、`keyland recovery rm` 之后它就不在了——但它意味着**能读你登录钥匙串的进程也能读到那条口令**，于是能解开你在这台机器上备份过的每一份 `.klb`。不想要就 `--no-keychain`；想让它跟着你换机器才需要显式 `--icloud-sync`。
- **明文头 38 字节整块作为 GCM 的 AAD**。`kdf`、`rounds`、`salt`、`version` 任何一个被改都直接认证失败，不会出现"静默降级到弱派生然后解出垃圾"这种最难查的失败模式。
- **`kdf=2`（`--from-kek`、恢复前的 `pre-restore-*.klb`）不是备份的替代品**。密钥是 HKDF-SHA256(本机 KEK)，而 KEK 在钥匙串里按数据目录分区，换机器、换 `KEYLAND_HOME` 都解不开。它的定位是"动手改库之前的同机反悔药"。
- **`.klb` 是新的明文等价物**。库里的值不再"永远不落盘"——它会被打包加密写进文件，`--cloud` 还会送进 iCloud Drive。云端留几份（`--cloud-keep`）是个安全参数，不是磁盘参数；口令派生那份的强度就等于口令本身。

另一面也要说清楚：**这正是抗"钥匙串被重置"的机制**。未签名构建的 CDHash 一变、或用户清理了钥匙串，旧库就永远解不开；口令那份 `.klb` 不依赖 KEK，是唯一能把数据救回来的东西。

## 编译与签名(从源码构建的人必看)

这台机器上没配签名身份,所以现在发不出签名版。后果:

- 未签名二进制的 Keychain ACL 认的是 CDHash。**重新编译一次,CDHash 就变了**,老条目不再被认 → 访问钥匙串时 SecurityAgent 弹窗**阻塞**。launchd 里的 agent 表现为 `state = running`、pid 在、但没有 socket、`agent.log` 一个字不写,`pgrep -x SecurityAgent` 能看到在等授权。
- 处置:`security delete-generic-password -s com.keyland.kek -a "kek@<数据目录>"`(bearer 同理,service 换成 `com.keyland.api`)之后重新 `keyland init`。**代价是旧库再也解不开** —— 所以拿到签名身份之前,别把重要东西存在自己编的二进制里。
- 自动化/CI:要么固定一个签名身份,要么显式用 `KEYLAND_INSECURE_KEK_FILE=<path>`(测试专用,每次调用都会打警告)。
- 正式发布要走 Developer ID + notarization,并换掉 `com.keyland.*` 这个占位 bundle id 前缀。沙盒暂不开(iCloud Drive 与 UDS 在非沙盒下省事),那是之后的安全升级。

## 数据在哪(删干净要动几处)

```
~/Library/Application Support/keyland/     库、wal/shm、socket、port、lock、agent.log
~/Library/LaunchAgents/com.keyland.agent.plist   只有跑过 keyland agent install 才有
钥匙串:com.keyland.kek / kek@<数据目录>    主密钥
钥匙串:com.keyland.api / bearer@<数据目录> HTTP 面凭据
```
