# 第三方内容说明

本目录里有两份**逐字转载**的上游文档，不是本项目写的，也不要当成 keyland 的行为依据：

| 文件 | 来源 | 抓取时间 |
|---|---|---|
| `r1/envars.md` | <https://infisical.com/docs/self-hosting/configuration/envars.md>（"Environment variables (self-hosted)"） | 2026-12-07 |
| `r1/hard.md` | <https://infisical.com/docs/self-hosting/guides/production-hardening.md>（"Production hardening"） | 2026-12-07 |

保留原文（含它们自带的 `llms.txt` 索引头）是为了日后复查"当初为什么判定 Infisical 的自部署栈在 macOS 桌面上不成立"能对着原始材料看，而不是对着我的转述看。结论与逐条依据在 `docs/RESEARCH.md`。

许可证：上游仓库 <https://github.com/Infisical/infisical> 用的是自定义 LICENSE —— `ee/` 目录之外按 MIT（Expat）授权，`ee/` 之内是商业授权；`docs/` 不在 `ee/` 下，故按 MIT 条件转载，此处保留来源与版权声明。keyland 自己的代码（`Sources/`、`Tests/`、`docs/`、`site/`）不含来自该仓库的源码：Infisical 只作为**互操作目标**被引用，兼容层的端点形状来自本机抓包（`s10/captured/`，凭据是 `s10-cid`/`s10-csec` 假值）。
