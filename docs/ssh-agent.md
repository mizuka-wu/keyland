# 当 OpenSSH 的 agent 用

`keyland serve` 在数据目录里开一个 `ssh.sock`(0600),上面说的是 **OpenSSH 的 agent 协议**,不是 HTTP。把它指过去就行:

```zsh
eval "$(keyland ssh-sock --print-env)"    # export SSH_AUTH_SOCK="…/ssh.sock"
```

`ssh`、`git`、IDE、`ssh-add` 说的都是这个协议,它们不需要知道背后是 keyland。

## 支持的到什么地方

| 消息 | 行为 |
|---|---|
| `SSH2_AGENTC_REQUEST_IDENTITIES` | 列库里可签的 `ssh_key` 条目 + `ssh-add` 临时加进来的,comment 是 `keyland:<项目>/<环境>/<名字>` |
| `SSH2_AGENTC_SIGN_REQUEST` | **只签 ed25519**。`flags` 里带确认位的一律拒(不做确认式签名) |
| `SSH2_AGENTC_ADD_IDENTITY` | 收进**临时表**(内存,不落库),`ssh-add <库里没有的文件>` 就是这个效果 |
| `SSH2_AGENTC_REMOVE_IDENTITY` | 撤临时表里的那条 |
| `SSH2_AGENTC_REMOVE_ALL_IDENTITIES` | **只清临时表**,库里的条目一条都不会少 |
| `SSH2_AGENTC_EXTENSION`(含 `session-bind@openssh.com`) | 回 `SSH_AGENT_EXTENSION_FAILURE` |
| `SSH2_AGENTC_ADD_IDENTITY_CONSTRAINED` | 拒(不支持约束,不假装收下) |
| 其它未知消息 | 回 `SSH_AGENT_FAILURE`,**不断连接**(真客户端会在同一条连接上继续问别的) |

帧格式按上游:`uint32 长度 + payload`,长度不含自己;`IDENTITIES_ANSWER` 的条目数是 `uint32`。这些看着是细节,但漏掉长度头的话 `ssh-add -l` 立刻 `invalid format`——M3 真的踩过,测试里也留了一条真 socket 往返(`SSHAgentSocketTests`)。

`session-bind` 为什么诚实拒绝:客户端认证成功后问这个,是让 agent 验一次服务器对 session id 的签名,好喂 `restrict-destination` 的**目标约束**。我们连约束都不支持,没有可喂的东西,所以回扩展失败;`ssh` 对这个失败是无感的,认证照常完成(实测)。

## 只签 ed25519

RSA / ECDSA 的签名要手写字节布局(`ssh-rsa` blob、`SecKeyCreateSignature` 的 DER↔raw 转换),写错一位就是"看起来能用、真用时报错"。所以现在的策略是**干脆不把它们列给 `ssh`**:库里存得进、`keyland export ssh` 导得出,但 agent 不列 —— 不列就不会被挑中,不会出现半支持状态。要临时用 rsa key,`ssh-add` 那个文件即可(进临时表,`keyland status` 会显示"另有 N 条")。

## 带口令的私钥:必须先 unlock

不是实现取巧,是格式使然:openssh 新格式私钥加了口令后,连公钥部分的密钥标量都是加密的(bcrypt-PBKDF + aes256-ctr),没有口令就推不出公钥 —— 而"列身份"这一步就要给公钥。所以:

```
$ keyland unlock id_work
口令：
可以签了 ✓ 到期 2026-12-10 10:02:11（到期后 agent 自己收回）
```

- 口令四种给法:`--stdin`、`--passphrase-from-file P`、`--passphrase-from-env V`、交互式输入(推荐,别写进参数)。
- `--ttl 秒` 决定内存里留多久,到期 agent 自己收回;`keyland lock id_work` 立刻收回。
- 锁着的时候 `ssh` 的表现是 `Permission denied (publickey)` —— 因为那条身份根本没被列出去。
- 解锁状态是**每条**独立的,不是全局开关。审计里对应 `agent_unlock` / `agent_lock`。

## 用起来长什么样

```
$ keyland status | tail -4
ssh     在听 /Users/wuyiwei/Library/Application Support/keyland/ssh.sock
条目                指纹                                                  状态
work/dev/id_work  SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A  可签

$ ssh-add -l
256 SHA256:lYQyuPm+Wb7Q8BbHTp/JZAsEPhYb+ubBF2mvQV6BD7A keyland:work/dev/id_work (ED25519)
```

真机验过的组合(服务端是容器里的 alpine + openssh sshd,听 `127.0.0.1:2222`,`PasswordAuthentication no`,只放公钥):

| 场景 | 结果 |
|---|---|
| `SSH_AUTH_SOCK=… ssh -p 2222 root@127.0.0.1` | 认证成功,`~/.ssh` 里没有任何私钥文件 |
| launchd 起的 agent + 真钥匙串 KEK | 同上(`keyland agent install` 那条路) |
| 带口令的 key,锁着 | `Permission denied (publickey)` |
| 带口令的 key,`unlock` 后 | 认证成功;`lock` 之后又 `Permission denied` |
| `ssh-add <库里已有的 key>` | 不产生重复身份 |
| `ssh-add -D` | 客户端固定打 `All identities removed.` —— 那句是 `ssh-add` 的措辞,和后端删了什么无关 |

## 出问题先看这几条

- **`ssh-add -l` 说 `invalid format`**:你指的 socket 不是 keyland 的(或者压根没有 agent 在听)。`keyland status` 看 `ssh 在听 …` 那行。
- **`Permission denied (publickey)`**:先 `keyland status` 看那条身份是不是"可签";带口令的先 `keyland unlock`。
- **`keyland agent install` 之后没有 socket、`agent.log` 一个字不写**:`pgrep -x SecurityAgent` 有进程就是钥匙串弹窗被卡住 —— 你重新编译过二进制,CDHash 变了,老条目的 ACL 不认它。处置在 [security-model.md](security-model.md)。
- **同一数据目录起第二个 agent** 会失败:`flock(agent.lock)` 保证全系统一个 agent 摸同一个库。
