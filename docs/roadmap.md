# 路线图

原则:**先把"数据会不会丢"解决掉,再谈好用。** 一个没有备份的密钥库是单点,单点的东西不该先做界面。

## 已完成(都跑绿过,不是"写完就算")

| | 内容 | 怎么验的 |
|---|---|---|
| M0 | 钥匙串 KEK + 两层信封 + SQLite 库 + `init/add/get/ls` | 重启进程取回一致;AAD 改 1 bit 必解不开;`strings vault.db` 搜不到明文;目录 0700、文件 0600 |
| M1 | `kind=ssh_key`:解析校验 + 导出 + `ssh-add --apple-use-keychain` | `keyland verify ssh` 三方指纹一致;导出权限精确 0600;对真 sshd `ssh -T` 成功 |
| M2 | Infisical 兼容只读面 + 常驻 agent(TCP+UDS) | 官方 CLI 0.45.19 `secrets-manager run/export(json/dotenv/yaml)`、`secrets get`、`projects get`、`environments get` 全部拿到库里的值 |
| M3 | 自研 OpenSSH agent(`ssh.sock`,ed25519) | 容器里真 sshd(`PasswordAuthentication no`)认证成功;`~/.ssh` 无私钥落盘;每次签名一行审计;带口令的 key 锁/解锁行为正确 |
| | 发布前修的 CLI 毛病 | `status` 不再顺手建库;`url --print-env` 真的能被 `eval`;`--expires` 按本机时区算;兼容层认 `slug/<slug>` 寻址 |

## 在做:M4 —— 备份/恢复、菜单栏 UI、定期 job

顺序上先做备份,UI 可以晚一点,但同一个里程碑里一起收尾:

1. **`.klb` 备份容器 + `keyland backup` / `restore`**。PBKDF2-HMAC-SHA512(600k 轮、随机 salt)从口令派生密钥,KEK 不参与 ⇒ 备份自洽、可跨机;恢复要逐条校验(ssh 项推公钥对 `public_hint`),全对才写库,写之前先自动做一份 pre-restore 快照。落地位置含 iCloud Drive(`~/Library/Mobile Documents/com~apple~CloudDocs/keyland/`),macOS 27 上读回要 `startDownloadingUbiquitousItem` + 轮询下载状态。
2. **菜单栏 UI**。列表/搜索/复制(剪贴板 N 秒后清,且只在内容仍是自己时清)/到期显示。逻辑放可测的 view-model,`NSStatusItem` 只做绑定。
3. **定期 job**。`jobs` 表 + 30 s tick,`UPDATE ... WHERE status='pending'` 的受影响行数当锁;先跑定期备份与保留策略(本地 14 份、云端 7 份),到期提醒留给 M5。
4. 审计补认证失败(`401`)条目;`agent.log` 加轮转(现在会长大)。

## 然后:M5 —— token 特性

- 生成器:GitHub PAT(`ghp_`/`github_pat_`)、AWS(`AKIA`+secret)、Stripe(`sk_live/sk_test`)、JWT 长度校验。
- `expires_at` 到期前 7/1 天发 `UNUserNotification`;轮换写 `item_history` 并给 `keyland history` 看。
- 明文值在 UI 里的复制/遮罩策略。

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
