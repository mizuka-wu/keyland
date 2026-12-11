# 路线图

原则:**先把"数据会不会丢"解决掉,再谈好用。** 一个没有备份的密钥库是单点,单点的东西不该先做界面。

## 已完成(都跑绿过,不是"写完就算")

| | 内容 | 怎么验的 |
|---|---|---|
| M0 | 钥匙串 KEK + 两层信封 + SQLite 库 + `init/add/get/ls` | 重启进程取回一致;AAD 改 1 bit 必解不开;`strings vault.db` 搜不到明文;目录 0700、文件 0600 |
| M1 | `kind=ssh_key`:解析校验 + 导出 + `ssh-add --apple-use-keychain` | `keyland verify ssh` 三方指纹一致;导出权限精确 0600;对真 sshd `ssh -T` 成功 |
| M2 | Infisical 兼容只读面 + 常驻 agent(TCP+UDS) | 官方 CLI 0.45.19 `secrets-manager run/export(json/dotenv/yaml)`、`secrets get`、`projects get`、`environments get` 全部拿到库里的值 |
| M3 | 自研 OpenSSH agent(`ssh.sock`,ed25519) | 容器里真 sshd(`PasswordAuthentication no`)认证成功;`~/.ssh` 无私钥落盘;每次签名一行审计;带口令的 key 锁/解锁行为正确 |
| | 发布前修的 CLI 毛病 | `status` 不再顺手建库；`url --print-env` 真的能被 `eval`；`--expires` 按本机时区算；兼容层认 `slug/<slug>` 寻址 |
| M4-1 | `.klb` 备份容器 + `keyland backup` / `restore`（口令 PBKDF2-HMAC-SHA512 60 万轮或本机 KEK） | 23 例单测：AAD 整块绑住 `kdf`/`rounds`/`salt`（改一个 bit 就解不开，不会静默降级）、错口令与格式坏是两句不同的话、1 MiB 的值往返、prune 只删最旧的且不动别的文件；端到端真跑：口令备份 → 空库恢复后值一致（含私钥字节全等）、冲突不覆盖本地值、`--replace` 没 `--yes` 就退出码 2、pre-restore 真解得开、`--from-kek` 换目录解不开、`.klb` 与 `vault.db` 里搜不到明文与口令 |
| M4-2 | 恢复口令托管：备份口令进钥匙串 `com.keyland.recovery`（按数据目录分区），`restore` 取值顺序=显式输入 > 托管条目 > 交互问，用了托管的会打印一句；`keyland recovery [ls|show NAME|rm NAME]` 查看与删除；`--no-keychain` 不托管、`--icloud-sync` 交给 iCloud 钥匙串同步 | 7 例单测（同名条目覆盖不攒账、装机 tag 只认 8 位十六进制、文件 0600、显式口令不被托管条目抢走、托管回来的口令真能解开当时那份容器）；端到端真跑：托管后 `restore --dry-run` 不再问口令、错口令优先用调用方给的、`--no-keychain` 明说没记、`rm` 之后回落到交互问 |
| M4-3 | 菜单栏 UI：`NSStatusItem` 列表 / 搜索 / 复制 / 到期，`keyland ui run`；`ui dump` 是没有 GUI 时看的同一份 view-model；`ui smoke` 把"弹菜单、填搜索框、点一行"脚本化 | 实跑：`ui dump --query GH` 只剩匹配行且计数变成 2/5；`ui smoke --open` 报"搜索框拿到键盘：true"（这条真抓到 bug：菜单的模态事件跟踪里 GCD 主队列不泵，原先那次聚焦从来没生效过）；`--click GITHUB_TOKEN` 之后 `pbpaste` 就是值、`audit` 里 `actor=menu`；`--copy-ttl 2` 到点剪贴板被清空、`--copy-ttl 0` 留着不动（且只在内容仍是自己时清，判 `changeCount`）；复制时附 `org.nspasteboard.ConcealedType` |
| M4-4 | 定期 job（`Jobs.swift`）：一张 `job` 表 + 常驻进程里 30 秒 tick（`serve` / `ui run`，`--tick` 可调），受影响行数当锁；`expiry-scan` 6 小时一轮（还剩 7 天 / 1 天 / 已过期 三档各提醒一次，去重键带着 `expires_at` 所以续期会重新提醒），`backup-prune` 一周一轮（本地 14、云端 7）；`keyland jobs ls \| run [--now TS]` | 9 例单测：排期幂等（重启不把下次时间拨回当下）、同一行不被抢两次、跑完 `run_at` 推到 `+6 h`/`+7 d` 且回到 pending、三档边界（正好 7 天算进窗口、正好 1 天报 1 天那档）、发过不刷屏、续期之后重新提醒、不认识的类型失败但不卡死；端到端真跑：`jobs run` 打出两条提醒（`OLD_API_KEY 已经过期`、`MEET_JWT 还剩 1 天`）后再跑就是"没有到点的 job"；`serve --tick 2` 起 6 秒内两类 job 各跑一次、`kill -TERM` 干净收摊 |

## 在做：M4 剩下的边角

菜单栏与定期 job 都落地了（上面 M4-3 / M4-4），只剩：

1. 审计补认证失败（`401`）条目；`agent.log` 加轮转（现在会长大）。
2. 打包成 `Keyland.app`（`LSUIElement` + bundle id），装了它到期提醒才会真的进通知中心 —— `UNUserNotificationCenter` 硬要 bundle identifier。签名与公证等月底的 Apple Developer。

## 然后:M5 —— token 特性

- 生成器:GitHub PAT(`ghp_`/`github_pat_`)、AWS(`AKIA`+secret)、Stripe(`sk_live/sk_test`)、JWT 长度校验。
- 轮换写 `item_history` 并给 `keyland history` 看（到期提醒本身已经在 M4-4 落地）。
- 明文值在 UI 里的复制/遮罩策略；`--expires` 的续期开关（现在只能 `add` 的时候给）。
- 插件钩子：`install` / `uninstall` / 续期这些动作让外部脚本挂钩子进来，到期检测就是它的第一个消费者。

## 明确不做

多用户 / RBAC / 组织、35 种云集成、PAM、PKI 与动态密钥、folders、服务端多实例协调(队列、分布式锁)、Webhook、E2EE 客户端加密(我们的模型就是"你自己机器上的服务端加密")、Linux/Windows、把官方 `infisical agent` 指到本机(地址硬编码,做不到)。

## 攒着的待办(实测发现的,按值不值得做排)

| 事项 | 为什么值得 |
|---|---|
| RSA / ECDSA 的 agent 签名 | 现在只签 ed25519;要手写 `ssh-rsa` blob 与 DER↔raw,必须配 `ssh-keygen` 交叉验证 |
| `keyland run -- NAME=… -- cmd` | 比 `keyland get > 环境变量` 少一次明文落地 |
| `keyland import ssh-dir` / `import infisical` | 首次迁移最烦的就是这一步 |
| 兼容层错误码语义 | 项目不存在时我们回 `SecretPathNotFound`,严格说码不对(CLI 不看这个字段,但别的客户端看) |
| `--pub` 支持 stdin | 现在得先 `ssh-keygen -y -f k > x.pub` 落个文件 |
| 明文缓冲的强保证 | 现在清零是尽力;要做强保证得换自定义缓冲区 |
| Secure Enclave / 硬件绑定 KEK | 换机就解不开是现在的代价,值不值得换要看备份做完之后的体验 |
| 沙盒 + entitlements、Developer ID + 公证、brew formula | 发布三件套,需要先有签名身份 |
