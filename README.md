# keyland

macOS 原生的 SSH 私钥 / token 保管器。它自己就是自己的服务端:值加密存在本机 SQLite,主密钥(KEK)进登录钥匙串,并且**直接充当 OpenSSH 的 agent**——`SSH_AUTH_SOCK` 指过来,签名走 socket,私钥永远不落盘。顺带把 Infisical 的只读 wire 接口实现了,所以官方 `infisical` CLI 加个 `--domain` 就能读本机库。

```
$ keyland ls
KIND     PROJECT  ENV  NAME          HINT                                                SIZE                          UPDATED
ssh_key  work     dev  id_work       SHA256:lveo0GsbzMAgM2N46TN7P8pMLxDzs08v4xF/+77KOEM  399 B                         2026-12-10 08:55:17
token    work     dev  GITHUB_TOKEN  -                                                   25 B exp 2027-03-01 00:00:00  2026-12-10 08:55:17
```

![CI](https://github.com/mizuka-wu/keyland/actions/workflows/ci.yml/badge.svg)

文档站：<https://mizuka-wu.github.io/keyland/>（跟仓库同一个 commit,内容由下面的 `docs/*.md` 生成）。

## 三百秒上手

```zsh
swift build -c release
alias keyland="$PWD/.build/release/keyland"      # 或者拷到 /opt/homebrew/bin

keyland init                                     # 建库 + KEK 进钥匙串 + default 项目
printf 'ghp_你的token' | keyland add GITHUB_TOKEN --stdin --project work --expires 2027-03-01
keyland add id_work --kind ssh_key --value-from-file ~/.ssh/id_ed25519 --project work
ssh-keygen -y -f ~/.ssh/id_ed25519 > /tmp/id_work.pub
keyland verify ssh --name id_work --project work --pub /tmp/id_work.pub   # 三方指纹一致才算存对
# 确认 agent 能签通之后,~/.ssh 里的原文件就可以自己删掉了 —— 这一步 keyland 不代劳

keyland serve &                                  # 常驻 agent（或 keyland agent install 开机自启）
eval "$(keyland ssh-sock --print-env)"           # 设 SSH_AUTH_SOCK
ssh-add -l                                       # 256 SHA256:lveo… keyland:work/dev/id_work (ED25519)
ssh -T git@github.com                            # 签名走 agent,~/.ssh 里没有私钥
```

完整走法在 [docs/getting-started.md](docs/getting-started.md)。

## 现在能干什么

| | |
|---|---|
| 存什么 | `kind=ssh_key`（OpenSSH / PEM 私钥,解析校验后自动记 SHA256 指纹）、`token`、`secret`;按项目 + 环境分组,支持到期日 |
| 加密 | 每项一把 DEK,两层 AES-256-GCM,`AAD` 绑 `item_id + version`;KEK 只在本机钥匙串,库文件里只有密文 |
| 当 OpenSSH agent 用 | `ssh.sock` 上说 agent 协议,`ssh` / `git` / IDE 直接连;带口令的私钥要先 `keyland unlock` |
| 给官方 CLI 读 | `infisical secrets-manager secrets export / run --domain=http://127.0.0.1:<port>` 拿到的是我们库里的值 |
| 审计 | 每次 `reveal / export / verify / 签名` 落一行,只记指纹与长度,不记明文 |
| 导出 | `keyland export ssh` 落成 `0600` 文件(已存在就拒绝),可选顺手 `ssh-add --apple-use-keychain` |

## 现在还不干什么(别踩)

- **没有备份/恢复**。库坏了或换机目前没办法,这条是 M4 的头一项(`docs/roadmap.md`)。在此之前别把 keyland 当成唯一的私钥存放处。
- **没有图形界面**。菜单栏 UI 也在 M4。
- **ssh agent 只签 ed25519**。RSA / ECDSA 存得进、导得出,但 agent 不把它们列给 `ssh`(不列就不会被挑中),避免出现"看着能用、真用时报错"。
- 没有 `keyland run`(env 注入)、没有 `import`、没有剪贴板复制 —— 都还没写。
- 只有 macOS 14+。没有 Linux/Windows,没有 iOS。
- 没做 Developer ID 签名与公证。从源码自己编的人请看 [docs/security-model.md](docs/security-model.md) 末尾:换构建会导致钥匙串重新弹窗。

## 文档

| 文件 | 讲什么 |
|---|---|
| [docs/getting-started.md](docs/getting-started.md) | 装、建库、存第一把 key、接 ssh、接 infisical CLI |
| [docs/cli.md](docs/cli.md) | 每个子命令与参数,以及输出长什么样 |
| [docs/ssh-agent.md](docs/ssh-agent.md) | agent 协议支持到什么程度、带口令的 key 为什么要先 unlock |
| [docs/infisical-compat.md](docs/infisical-compat.md) | 哪些官方 CLI 命令能用、哪些命令改不动地址所以永远不能用 |
| [docs/security-model.md](docs/security-model.md) | 防什么、不防什么,以及威胁边界的原话 |
| [docs/roadmap.md](docs/roadmap.md) | 已完成/进行中/没做,和为什么是这个顺序 |
| [docs/DESIGN.md](docs/DESIGN.md) | as-built 设计文档(含踩过的坑与验收记录) |
| [docs/RESEARCH.md](docs/RESEARCH.md) | 上游调研档案(Infisical 依赖、macOS 限制、agent 协议实测) |

## 从源码构建

```zsh
swift build              # debug
swift test               # 96 例,全绿约 80 s
swift build -c release   # .build/release/keyland
```

零第三方 SwiftPM 依赖:`SQLite` 走系统库(`Sources/CSQLite` 的 modulemap),加密走 `CryptoKit`(AES-GCM / HKDF / Curve25519)+ `CommonCrypto`(AES-CTR、PBKDF2)。理由是这是管密钥的东西,不想把供应链当信任边界的一部分。

## 仓库结构

```
Sources/keyland/        CLI(单文件分发)与菜单栏模式的落点
Sources/KeylandCore/    库/加密/HTTP/UDS/agent 协议/LaunchAgent
Sources/CSQLite/        系统 SQLite 的 modulemap
Tests/KeylandCoreTests/ 96 例
docs/                   用户文档 + DESIGN + RESEARCH
spikes/                 探索过程的脚本、抓包与结论(不是产品代码;第三方转载见 spikes/NOTICE-upstream-docs.md)
```

## 许可

MIT,见 [LICENSE](LICENSE)。`spikes/r1/envars.md`、`spikes/r1/hard.md` 是 Infisical 官方文档的逐字转载,来源与许可证见 [spikes/NOTICE-upstream-docs.md](spikes/NOTICE-upstream-docs.md)。
