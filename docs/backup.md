# 备份与恢复（`.klb`）

一句话：`keyland backup` 把整个库加密成一个自洽的文件，`keyland restore` 先把里面每条都校验一遍，全对才动库。

## 备份

```console
$ keyland backup
口令（不回显）：
备份 2 条 → /Users/wuyiwei/Library/Application Support/keyland/backups/keyland-20261211T100155Z-9d65543b.klb(959 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令没记在 keyland 里。忘了就谁也解不开这份备份,包括 keyland 自己。
本地留 14 份,这次清掉 0 份最旧的
```

时间戳、装机 id、字节数每台机器都不一样，别对着抄。

口令怎么给，四选一：终端里直接敲（不回显）、`--stdin`、`--passphrase-from-file PATH`、`--passphrase-from-env NAME`。懒得想就 `--gen-passphrase`，它生成一条并**只打印这一次**：

```console
$ keyland backup --gen-passphrase
备份 2 条 → /Users/wuyiwei/Library/Application Support/keyland/backups/keyland-20261211T100214Z-9d65543b.klb(959 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令(只打这一次,抄进密码管理器):bw6vw5-AsD8SW-pG9gBx-Q4yvpH
本地留 14 份,这次清掉 1 份最旧的
```

口令**绝不进命令行参数**：`ps` 里躺着的口令等于贴在备份文件上。策略上也别想绕过：少于 20 个字符、首尾带空白、中间夹换行的口令会被直接拒掉，并告诉你为什么（备份文件是能被拷走慢慢试的东西）。

想连 `--out` 一起用：

```console
$ keyland backup --out /Volumes/crypt/kland/2026-12-11.klb
备份 2 条 → /Volumes/crypt/kland/2026-12-11.klb(959 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令没记在 keyland 里。忘了就谁也解不开这份备份,包括 keyland 自己。
```

给了 `--out` 就是"我要这个文件名"：不参与 `backups/` 的排序与保留，文件已存在会拒绝覆盖（确实要覆盖加 `--force`）。顺带 `--cloud` 会把默认目录里那份拷进 iCloud Drive 的 `keyland/`。

## 恢复

```console
$ keyland restore ~/backups/keyland-20261211T100155Z-9d65543b.klb --dry-run
口令（不回显）：
这份备份来自另一次装机(install 9d65543b),恢复就是把那边的条目搬进这个库
试演(库没动):备份 2 条 → 写入 2,跳过 0,冲突 0
```

`--dry-run` 一条都不写，连 pre-restore 都不写，用来看"真跑会发生什么"。真跑：

```console
$ keyland restore ~/backups/keyland-20261211T100155Z-9d65543b.klb
口令（不回显）：
这份备份来自另一次装机(install 9d65543b),恢复就是把那边的条目搬进这个库
合并:备份 2 条 → 写入 2,跳过 0,冲突 0
动手前给库留了一份:在 /Users/wuyiwei/Library/Application Support/keyland/backups 里找 pre-restore-*.klb
```

撞上同名条目时（默认 `--merge`）：

```console
$ keyland restore ~/backups/keyland-20261211T100155Z-9d65543b.klb
口令（不回显）：
这份备份来自另一次装机(install 9d65543b),恢复就是把那边的条目搬进这个库
合并:备份 2 条 → 写入 0,跳过 1,冲突 1
冲突的这几条库里原有值保持不动(merge 不覆盖):
  work/dev/token/GITHUB_TOKEN
动手前给库留了一份:在 /Users/wuyiwei/Library/Application Support/keyland/backups 里找 pre-restore-*.klb
```

**merge 绝不覆盖**：库里那 `ghp_LOCAL_不同` 还是 `ghp_LOCAL_不同`。要覆盖就先 `keyland rm` 再用 `--replace`。

`--replace` 会把库里**所有**条目删掉再按备份重建，所以要额外一个 `--yes`：

```console
$ keyland restore ~/backups/…klb --replace
keyland: --replace 会先把库里所有条目删掉再写。想清楚加 --yes;先想看看结果就跑 --dry-run
$ echo $?
2
```

不管 merge 还是 replace，动手前都会先给当前库做一份 `pre-restore-*.klb`（用本机 KEK 派生，不需要口令）。这份是**真能解开的**，不是走过场：

```console
$ keyland restore "$HOME/Library/Application Support/keyland/backups/pre-restore-20261211T100216Z-25fdf446.klb" --from-kek --dry-run
试演(库没动):备份 2 条 → 写入 0,跳过 2,冲突 0
```

## 容器长什么样

| 偏移 | 长度 | 内容 |
|---|---|---|
| 0 | 4 | `KLB1` |
| 4 | 1 | 容器版本，现在恒为 1 |
| 5 | 1 | 密钥来源：1=口令 PBKDF2，2=本机 KEK 的 HKDF |
| 6 | 4 | 轮数（大端）；来源 2 时恒为 0 |
| 10 | 16 | salt；来源 2 时是 16 个 0 |
| 26 | 12 | AES-GCM nonce |
| 38 | … | 密文 + 16 B 认证标签 |

**明文头那 38 个字节整块作为 AAD**。所以把 `kdf` 从 1 改成 2、把轮数改小、把 salt 换掉，结果都是认证失败，而不是"悄悄换成弱一点的派生然后解出一堆垃圾"。

明文是 manifest（JSON，条目按 `project/env/kind/name` 排好序，方便两份备份直接 diff）。v1 装的是：装机 id、库结构版本、备份时间、每条的 `值（base64）/ 类型 / 项目 / 环境 / 名字 / 指纹 / 到期`。**不含**审计表和条目的历史版本 —— 备份是为了把密钥救回来，不是为了还原操作日志。

## 两种密钥来源

| | 怎么派生 | 能跨机吗 | 用在哪儿 |
|---|---|---|---|
| `kdf=1` 口令 | PBKDF2-HMAC-SHA512，60 万轮，随机 16 B salt | 能 | 真正的灾备/迁移。代价是**口令就是唯一屏障** |
| `kdf=2` KEK | HKDF-SHA256(本机 KEK, info=`keyland-backup-v1`) | **不能** | 同机安全网（pre-restore、`--from-kek`）。不需要口令，但换台机器——甚至换个 `KEYLAND_HOME`——都解不开 |

为什么换目录也解不开：KEK 在钥匙串里的账号是 `kek@<数据目录规范路径>`，故意按目录分区（以前两个库共用一把主密钥，那是 bug）。所以 `--from-kek` 那份只该被当作"我在这台机器这个目录里还能反悔"。

## 什么时候会解不开（诚实清单）

- 口令不对 → `解不开:口令不对,或者这个文件被改过(认证标签不匹配)`。**这时不要拿它去覆盖库**,先确认口令。
- 文件被改过一个 bit（含头部任何一个字段）→ 同一句认证失败。
- 文件短得连头部+标签都放不下、开头不是 `KLB1`、容器版本比这个构建新 → 各自一句不同的话，好知道下一步做什么。
- `--from-kek` 那份换机/换目录 → 认证失败（不是 bug，见上）。
- 口令忘了：**没有任何后门**。keyland 自己解不开，也没有"重置口令"这条路。这就是为什么 `--gen-passphrase` 要把口令打印出来让你存进密码管理器。

## 已知限制

- `rotation_due_at` 会被带进备份，但恢复时落不回库：`Vault.addItem` 目前不收这个字段，库里该列也一直是空的。等轮换功能真做起来再补。
- 备份不压缩、不增量：一条 1 MiB 的值就是 1.4 MiB 的 base64 再加密。
- iCloud 那份只是拷贝，不走 CloudKit，没有端到端额外加密——它靠的就是这个容器里的口令。iCloud Drive 没开时 `--cloud` 只是一句提示，不算失败。
- iCloud 上被"优化存储"腾掉的文件是占位；`keyland restore` 读之前会 `startDownloadingUbiquitousItem` 并最多等 30 s，等不到会明确报错，而不是解一个占位文件。
