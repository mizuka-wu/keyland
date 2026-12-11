---
layout: home
title: macOS 原生的 SSH 私钥 / token 保管器
hero:
  name: keyland
  text: 它自己就是自己的服务端
  tagline: 值加密存在本机 SQLite，主密钥（KEK）进登录钥匙串，并且直接充当 OpenSSH 的 agent —— SSH_AUTH_SOCK 指过来，签名走 socket，私钥永远不落盘。顺带实现了 Infisical 的只读 wire 接口。
  image:
    src: /keyland.svg
    alt: keyland
  actions:
    - theme: brand
      text: 开始用
      link: /getting-started
    - theme: alt
      text: 命令参考
      link: /cli
    - theme: alt
      text: 它防什么、不防什么
      link: /security-model
    - theme: alt
      text: 源码（MIT）
      link: https://github.com/mizuka-wu/keyland
features:
  - title: agent 协议面
    details: '`<数据目录>`/ssh.sock 上说 OpenSSH 的 agent 协议，`ssh` / `git` / IDE 直接连。签名在进程内做，私钥不写盘。目前只把 ed25519 列出去。'
  - title: 只读 HTTP 面
    details: '`127.0.0.1:<内核挑的端口>`，端口写进数据目录的 `port` 文件，凭据是 `keyland token` 显示的那条 bearer。Infisical 的只读 wire 接口，官方 CLI 能直接读。'
  - title: 存储面
    details: '`vault.db` + 登录钥匙串。每项一把 DEK，两层 AES-256-GCM；库里只有密文，KEK 的 account 按数据目录分区。'
---

库里长这样（真实输出，哈希与时间是那次运行的）：

```text
$ keyland ls
KIND     PROJECT  ENV  NAME          HINT                                                SIZE                          UPDATED
ssh_key  work     dev  id_work       SHA256:lveo0GsbzMAgM2N46TN7P8pMLxDzs08v4xF/+77KOEM  399 B                         2026-12-10 08:55:17
token    work     dev  GITHUB_TOKEN  -                                                   25 B exp 2027-03-01 00:00:00  2026-12-10 08:55:17
```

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
keyland backup --gen-passphrase                  # 抄下那条一次性口令
```

完整走法（含带口令的 key、多库、钥匙串被重置之后怎么救）在 [开始用](./getting-started.md)。

## 现在能干什么

| | |
|---|---|
| 存什么 | `kind=ssh_key`（OpenSSH / PEM 私钥，解析校验后自动记 SHA256 指纹）、`token`、`secret`；按项目 + 环境分组，支持到期日 |
| 加密 | 每项一把 DEK，两层 AES-256-GCM，`AAD` 绑 `item_id + version`；KEK 只在本机钥匙串，库文件里只有密文 |
| 当 OpenSSH agent 用 | `ssh.sock` 上说 agent 协议，`ssh` / `git` / IDE 直接连；带口令的私钥要先 `keyland unlock` |
| 给官方 CLI 读 | `infisical secrets-manager secrets export / run --domain=http://127.0.0.1:<port>` 拿到的是我们库里的值 |
| 整库备份 | `keyland backup` 出 `.klb`（PBKDF2-HMAC-SHA512 60 万轮或本机 KEK）；换机器 `restore` 先逐条校验再写库，动手前自动留一份 pre-restore。口令可顺手托管进钥匙串，同机恢复不再问（`--no-keychain` 关掉） |
| 菜单栏 | `keyland ui run`：列表 / 打字搜索 / 点一行复制（默认 15 秒后清剪贴板，且只在内容仍是自己时清），到期条目单列一组标"还剩 3 天 / 已过期 2 天"；`ui dump` 是没 GUI 时看的同一份数据 |
| 到期提醒与定期清理 | 常驻进程里 30 秒 tick 扫 `job` 表：还剩 7 天 / 1 天 / 已过期 各提醒一次（不刷屏，续期后重新提醒），备份按保留数剪（本地 14、云端 7）；`keyland jobs ls \| run` 手跑 |
| 审计 | 每次 `reveal / export / verify / 签名 / 备份 / 恢复 / 读托管口令` 落一行，只记指纹、字节数、文件名、口令来源，不记明文也不记口令 |
| 导出 | `keyland export ssh` 落成 `0600` 文件（已存在就拒绝），可选顺手 `ssh-add --apple-use-keychain` |

数据目录默认是 `~/Library/Application Support/keyland`，用 `KEYLAND_HOME` 可以换（多库并行、测试都靠它）。

::: warning 现在还不干什么（别踩）
- **备份文件的安全边界就是你那条口令**。`.klb` 里没有能绕过口令的通路，少于 20 字符的口令直接拒。唯一的例外是你自己让 keyland 托管过口令：那份只在本机钥匙串里，`keyland recovery` 能看能删，不想留就 `--no-keychain`（[备份与恢复](./backup.md)）。
- **到期提醒在裸二进制里只能打印**。`UNUserNotificationCenter` 硬要 bundle identifier，所以真通知要跑打包好的 `Keyland.app`（还没打包）。没打包时 `ui run` 在菜单里明写"通知不可用"，`serve` 与 `keyland jobs run` 把该发的打印出来 —— 不静默丢掉（[命令](./cli.md)）。
- **ssh agent 只签 ed25519**。RSA / ECDSA 存得进、导得出，但 agent 不把它们列给 `ssh`（不列就不会被挑中），避免出现"看着能用、真用时报错"。
- 没有 `keyland run`（env 注入）、没有 `import`、没有 token 生成器 —— 都还没写。
- 只有 macOS 14+。没有 Linux/Windows，没有 iOS。
- 没做 Developer ID 签名与公证。从源码自己编的人请看 [安全模型](./security-model.md) 末尾：换构建会导致钥匙串重新弹窗。
:::

## 文档

| 页面 | 讲什么 |
|---|---|
| [开始用](./getting-started.md) | 装、建库、存第一把 key、接 ssh、接 infisical CLI、备份与换机器 |
| [命令](./cli.md) | 每个子命令与参数，以及真跑过的输出长什么样 |
| [备份与恢复](./backup.md) | `.klb` 的字节布局、两种密钥来源、什么时候会解不开 |
| [当 SSH agent 用](./ssh-agent.md) | agent 协议支持到什么程度、带口令的 key 为什么要先 unlock |
| [兼容 infisical](./infisical-compat.md) | 哪些官方 CLI 命令能用、哪些命令改不动地址所以永远不能用 |
| [安全模型](./security-model.md) | 防什么、不防什么，以及威胁边界的原话 |
| [路线图](./roadmap.md) | 已完成 / 进行中 / 没做，和为什么是这个顺序 |

`docs/DESIGN.md`（as-built 设计文档，含踩过的坑与验收记录）与 `docs/RESEARCH.md`（上游调研档案）只在仓库里读，不进文档站。

## 从源码构建

```zsh
swift build              # debug
swift test               # 119 例,全绿约 75 s
swift build -c release   # .build/release/keyland
```

零第三方 SwiftPM 依赖：`SQLite` 走系统库（`Sources/CSQLite` 的 modulemap），加密走 `CryptoKit`（AES-GCM / HKDF / Curve25519）+ `CommonCrypto`（AES-CTR、PBKDF2）。理由是这是管密钥的东西，不想把供应链当信任边界的一部分。

::: info 这个站点
内容由仓库里的 `docs/*.md` 生成（VitePress 构建），所以它跟代码同一个 commit；构建产物只在 CI 里生成，不入库。所有资源都是同源的：VitePress 自己那份 JS/CSS、主题自带的一个字体文件，没有 CDN、没有统计、没有第三方请求。
:::
