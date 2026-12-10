# 报漏洞

**别开公开 issue。** 用 GitHub 的私密漏洞报告:<https://github.com/mizuka-wu/keyland/security/advisories/new>。

值得报的:

- 任何能让明文离开本机、或让别的 uid/用户读到它的东西(socket 权限、路径拼接、`getpeereid` 绕过、HTTP 面上不该存在的端点)
- agent 协议的解析问题(超长帧、畸形长度、把越界字节当数据)
- 钥匙串作用域串台(两个 `KEYLAND_HOME` 共用一把 KEK 这类)
- 审计里出现了明文的值
- 信封/AAD 能被绕过(拿 A 条目的密文当 B 条目解、版本混淆)

不用报的(设计如此,写在 [docs/security-model.md](docs/security-model.md)):同 uid 进程能读钥匙串和进程内存;root 能读一切;`keyland get` 把明文打到你终端上;`ssh.sock` 被同 uid 进程连上请签名——那是 agent 模型的固有性质。

报告里请带上:macOS 版本、keyland 版本(`keyland version`,现在是 `0.1.0 (schema 1, M3)`)、复现步骤、以及你是不是用了 `KEYLAND_INSECURE_KEK_FILE`。**别在报告里贴真实密钥或库文件。**

没有 SLA,也没有赏金;我自己用这东西,所以真问题会尽快修。
