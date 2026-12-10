# 贡献

## 跑起来

```zsh
swift build
swift test        # 约 80 s
swift build -c release
```

CI 跑 `swift build` + `swift test`(macOS runner)。改完至少保证这两条绿。

改了 `docs/*.md` 之后跑 `python3 site/build.py`,把生成的 `site/docs/*.html` 一起提交——文档站故意不带构建工具链,Pages 的 workflow 只负责上传 `site/`,所以生成物必须入库,否则线上就是旧的。首页 `site/index.html` 与 `site/404.html` 是手写的,里面的终端输出是从 README 抄的,改 README 时记得同步。

## 硬约定

- **零第三方 SwiftPM 依赖。** 这是管密钥的东西,不想把供应链划进信任边界。需要新能力时先看系统库能不能给:`CryptoKit`(AES-GCM/HKDF/Curve25519/NIST 曲线)、`CommonCrypto`(AES-CTR、PBKDF2、SHA-512)、系统 `sqlite3`。真给不了,就先在 issue 里说,别直接加依赖。
- **stdout 是数据,stderr 是话。** `keyland get` 之类的输出要能被管道/`eval` 直接吃(`--print-env` 那种模式只能打 `export` 行)。
- 口令/密钥值**永远不进 argv**(进 `ps` 和别人能读的 `/proc`)。只走 `--stdin` / `--*-from-file` / `--*-from-env` / 交互输入。
- **明文的去向要能被审计解释**:每个出口(`get`/`export`/`reveal`/签名)都在 `audit` 里留行,`DETAIL` 里只许出现指纹、字节数、dest。
- 文件权限写死:目录 0700,库/socket/port/lock/备份 0600;`O_CREAT|O_EXCL` + `fchmod`,别赌 umask。
- 报错文案要像工具不像报错堆:说清下一步做什么(`keyland: <目录> 还没建库,先跑：keyland init` 这种)。给 Infisical 兼容面的错误体更不能写"我不是 Infisical"。
- 注释写中文,写"为什么这么判"而不是"这行在干什么";踩过的坑直接写在注释里,后面的人不会再踩一遍。
- 提交信息:`feat: …` / `fix: …` / `docs: …` 前缀 + 中文正文,正文写清**怎么验的**。

## 测试往哪儿加

`Tests/KeylandCoreTests/`。这个项目的教训是:**能在真东西上验就别只测单元**。协议类的改动要有一条真 socket 往返(`SSHAgentSocketTests` 那种 —— 分帧长度头漏了,单元层喂 payload 是看不见的);加密改动要有一条"改 1 bit 必须解不开";权限类改动要 `stat` 真实 mode。

新加的 `Vault` API 至少覆盖:正常路径、AAD/版本错配、重复插入、空值。

## 别顺手做的事

- 不要为了"以后可能要用"留接口或抽象层。
- 不要加写端点到 Infisical 兼容面(有意只读)。
- 不要把 `agent.log`、库文件、备份、`.env` 提交进来(`.gitignore` 已经挡了 `vault.db*`、`*.klb`、`*.env`)。
- `spikes/` 是探索档案,不是产品代码:改它没问题,别指望它编译。
