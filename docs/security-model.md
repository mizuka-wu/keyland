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

## 审计能看到什么

`add / update / delete / reveal / export / verify / login`,ssh agent 那边是 `agent_sign / agent_add / agent_remove / agent_unlock / agent_lock`(`backup` / `restore` 两个动作名已经预留,但备份功能还没做);`DETAIL` 只允许指纹、字节数、dest,**任何情况下审计里都不会出现明文值**。

要诚实说的两点:认证失败的请求(`401`)不进 `audit` 表,只在 `agent.log` 里有一行(列在 roadmap);`agent.log` 本身是明文,别把它同步到云上。

## 备份(现在还没有)

M4 之前**没有导出/导入全库的能力**,换机器只能逐个 `keyland get` 重存。计划里的方案是 `.klb` 容器:PBKDF2-HMAC-SHA512(600k 轮、随机 salt)从口令派生密钥,KEK 不参与 —— 好处是备份自洽可跨机,代价是**口令强度直接就是安全边界**,口令弱等于备份裸奔。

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
