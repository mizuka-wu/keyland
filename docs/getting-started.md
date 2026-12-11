# 快速开始

下面每一段都是在这台机器上真跑过的输出（macOS 27.2.1 / OpenSSH_10.5p1）。`install` 那行的 UUID、端口、时间戳每台机器不一样,别对着抄。

## 装

没有 `.app`、没有 brew formula,目前只有源码构建:

```zsh
git clone https://github.com/mizuka-wu/keyland && cd keyland
swift build -c release
mkdir -p ~/bin && cp .build/release/keyland ~/bin/keyland   # 或 /opt/homebrew/bin
keyland version                                             # keyland 0.1.0 (schema 1, M3)
```

要求 macOS 14+。没做 Developer ID 签名与公证,所以从源码编出来的二进制是未签名的:**每次重新编译,钥匙串都会认为它是新程序并重新弹窗**——这是 Apple 的 ACL 行为,不是 keyland 的 bug,处置办法见 [security-model.md](security-model.md) 末尾。

## 建库

```
$ keyland status
数据目录 /Users/wuyiwei/Library/Application Support/keyland  （未建库）
KEK     Keychain com.keyland.kek/kek@/Users/wuyiwei/Library/Application Support/keyland
keyland: /Users/wuyiwei/Library/Application Support/keyland 还没建库，先跑：keyland init
```

`status` 是只读的:没建库就直接报没建库,不会顺手把库建出来。KEK 那行是"将来会存到哪",钥匙串账号带数据目录的规范路径,所以两个不同的 `KEYLAND_HOME` 不会共用同一把主密钥。

```
$ keyland init
数据目录 /Users/wuyiwei/Library/Application Support/keyland
库      /Users/wuyiwei/Library/Application Support/keyland/vault.db
KEK     Keychain com.keyland.kek/kek@/Users/wuyiwei/Library/Application Support/keyland
bearer  Keychain com.keyland.api/bearer@/Users/wuyiwei/Library/Application Support/keyland（HTTP 面的凭据，keyland token 看）
install 90a3536e-ef9a-4565-a42e-523c88f7bda6
下一步：printf 'ghp_xxx' | keyland add GITHUB_TOKEN --stdin；keyland serve
```

目录 `0700`,里面的 `vault.db` / `-wal` / `-shm` 一律 `0600`。32 B 的 KEK 进钥匙串(`kSecAttrAccessibleAfterFirstUnlock`),从此不出进程。

## 存第一条 token

```
$ keyland project add work --name 工作
work	工作	5b2954fa-0ced-4c1d-9b74-a62c890ea984

$ printf 'ghp_demo_1122334455667788' | keyland add GITHUB_TOKEN --stdin --project work --expires 2027-03-01
已存 work/dev/token/GITHUB_TOKEN v1（25 B）
```

值有三种来源:`--stdin`、`--value-from-file PATH`、`--value-from-env VAR`。别把密钥写在命令行参数里——`ps` 看得见,shell 历史也留着一份。`--expires` 按**本机时区**的零点算,`2027-03-01` 就是你那儿的 3 月 1 号 00:00。

```
$ keyland ls
KIND     PROJECT  ENV  NAME          HINT                                                SIZE                          UPDATED
ssh_key  work     dev  id_work       SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A  399 B                         2026-12-10 09:28:30
token    work     dev  GITHUB_TOKEN  -                                                   25 B exp 2027-03-01 00:00:00  2026-12-10 09:28:30
```

`ls` 不解密,只给指纹和字节数。要明文:

```
$ keyland get GITHUB_TOKEN --project work
ghp_demo_1122334455667788
```

`get` 往 stdout 写的是**原样字节**,不多打换行,所以 `keyland get X > x.txt` 和 `KEY=$(keyland get X)` 都拿得到准确内容(后者会吃掉结尾换行,如果你的值本身有换行就用 `--out`)。

## 存第一把 SSH 私钥

```
$ keyland add id_work --kind ssh_key --value-from-file /tmp/kl-guide/id_work --project work
私钥：ssh-ed25519 openssh SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
已存 work/dev/ssh_key/id_work v1（399 B）
```

`--kind ssh_key` 会当场解析私钥(OpenSSH 新格式或 PEM),推不出公钥指纹就警告你一句(带口令的私钥推不出,这是格式使然,见 [ssh-agent.md](ssh-agent.md))。存完用 OpenSSH 自己对一遍指纹,三方一致才算真存对:

```
$ ssh-keygen -y -f /tmp/kl-guide/id_work > /tmp/kl-guide/id_work.pub
$ keyland verify ssh --name id_work --project work --pub /tmp/kl-guide/id_work.pub
库里记的指纹   SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
库里字节推的    SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
OpenSSH 算的    SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A
一致 ✓
```

## 让它当你的 ssh agent

```zsh
keyland serve &                          # 前台常驻;Ctrl-C 停
eval "$(keyland ssh-sock --print-env)"   # 设 SSH_AUTH_SOCK
ssh-add -l                               # 256 SHA256:lYQy… keyland:work/dev/id_work (ED25519)
ssh -T git@github.com                    # 第一次会问 host key,照常答 yes
```

开机自启换成 `keyland agent install`(往 `~/Library/LaunchAgents/com.keyland.agent.plist` 写,程序路径 realpath 成绝对路径):

```
$ keyland agent install
装好并起了：/Users/wuyiwei/Library/LaunchAgents/com.keyland.agent.plist
  日志 /Users/wuyiwei/Library/Application Support/keyland/agent.log

$ keyland agent status
注册在 gui/501/com.keyland.agent
  state = running  pid = 93082  （在跑）
  program = /Users/wuyiwei/.../.build/out/Products/Debug/keyland
  plist = /Users/wuyiwei/Library/LaunchAgents/com.keyland.agent.plist
```

之后 `keyland status` 会把三条面一起报出来:

```
agent   在跑 http://127.0.0.1:59846（UDS /Users/wuyiwei/Library/Application Support/keyland/agent.sock）
ssh     在听 /Users/wuyiwei/Library/Application Support/keyland/ssh.sock
条目                指纹                                                  状态
work/dev/id_work  SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A  可签
```

签过名之后审计里就有账(`ssh-add -l` 只列身份,不签名,所以不留签名行):

```
$ keyland audit --limit 2
WHEN                 ACTOR       ACTION  PROJECT  ITEM     KIND     OK  DETAIL
2026-12-10 09:28:30  cli:uid501  verify  work     id_work  ssh_key  y   指纹一致 SHA256:lYQy…
2026-12-10 09:28:30  cli:uid501  reveal  work     id_work  ssh_key  y   env=dev v1 bytes=399
```

## 让官方 infisical CLI 读它

```zsh
keyland serve &
eval "$(keyland url --print-env)"     # 只打两行 export，能直接 eval
infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev -- printenv GITHUB_TOKEN
```

细节与"哪些命令永远用不了"在 [infisical-compat.md](infisical-compat.md)。

## 想换个目录试

`KEYLAND_HOME` 换数据目录(钥匙串账号跟着变,主密钥不共用):

```zsh
KEYLAND_HOME=$HOME/tmp/keyland-try keyland init
KEYLAND_HOME=$HOME/tmp/keyland-try keyland ls
```

## 卸载 / 清干净

```zsh
keyland agent uninstall
rm -rf "$HOME/Library/Application Support/keyland"
security delete-generic-password -s com.keyland.kek -a "kek@$HOME/Library/Application Support/keyland"
security delete-generic-password -s com.keyland.api -a "bearer@$HOME/Library/Application Support/keyland"
```

注意第二条:删目录容易,**钥匙串里那把 KEK 得单独删**;反过来也一样——库删了 KEK 还在,换新机时那把 KEK 帮不了你(见下)。

## 备份与换机器

```console
$ printf 'correct-horse-battery-staple-9K' | keyland backup --stdin
备份 2 条 → /Users/wuyiwei/Library/Application Support/keyland/backups/keyland-20261211T082853Z-255f5ca8.klb(353 B,0600)
密钥:口令派生 PBKDF2-HMAC-SHA512,600000 轮
口令也托管了:keyland-20261211T082853Z-255f5ca8 → Keychain com.keyland.recovery/keyland-20261211T082853Z-255f5ca8@/Users/wuyiwei/Library/Application Support/keyland(不进 iCloud ⇒ 换机器还是得靠口令本身)
本地留 14 份,这次清掉 0 份最旧的
```

口令少于 20 个字符会被直接拒掉（备份文件是能被拷走慢慢试的东西）。懒得想就 `keyland backup --gen-passphrase`，它生成一条并只打印一次，抄进密码管理器。

托管那句的意思是：**这条口令在本机钥匙串里留了一份**（`com.keyland.recovery`，按数据目录分区，默认不进 iCloud），所以同一台机器上再 `restore` 不用重新报口令——它会先说一句"用了本机托管的口令：…"。换机器时那份并不在那儿，照旧要你自己输。不想留这份就 `--no-keychain`，想让它跟你换机器就 `--icloud-sync`；看和删是 `keyland recovery` / `keyland recovery rm NAME`（[口令放哪儿](backup.md#口令放哪儿)）。

新机器上先 `keyland init`，然后把 `.klb` 拷过去，**先看 `--dry-run`**：

```console
$ keyland restore keyland-20261211T100155Z-9d65543b.klb --dry-run
口令（不回显）：
这份备份来自另一次装机(install 9d65543b),恢复就是把那边的条目搬进这个库
试演(库没动):备份 2 条 → 写入 2,跳过 0,冲突 0
```

满意了把 `--dry-run` 去掉再跑一遍。同名条目默认不覆盖（记成冲突，库里原值不动）；`--replace` 会清空重建、必须额外 `--yes`；两种模式动手前都会先给当前库留一份 `pre-restore-*.klb`。容器格式、两种密钥来源的区别、以及"口令忘了会怎样（含本机托管那份口令的边界）"写在 [backup.md](backup.md)。

顺带一句要紧的：钥匙串被重置（换签名身份、重新编译导致 CDHash 变了）或库文件坏了之后，**口令那份 `.klb` 照样解得开** —— 它不依赖 KEK。这正是备份存在的意义；`--from-kek` 那种反而救不了这个场景。
