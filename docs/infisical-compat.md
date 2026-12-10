# 与官方 infisical CLI 的兼容面

keyland 实现了 Infisical 服务端的一小部分只读 wire 接口,所以官方 CLI 加 `--domain` 就能读本机库。形状不是照着文档猜的:0.45.19 版本用本机 HTTP 代理抓包得到,原始抓包在 `spikes/s10/captured/`(凭据是 `s10-cid`/`s10-csec` 这类假值)。

## 能用的

```zsh
keyland serve &
eval "$(keyland url --print-env)"      # 打两行 export:INFISICAL_URL_NO_UPDATE 与 INFISICAL_TOKEN

infisical secrets-manager secrets export --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev --format=json
infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev -- printenv GITHUB_TOKEN
infisical secrets-manager secrets get GITHUB_TOKEN --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev
infisical secrets-manager projects get --domain=$INFISICAL_URL_NO_UPDATE --projectId=work
infisical secrets-manager environments get --domain=$INFISICAL_URL_NO_UPDATE --projectId=work
infisical sm secrets get GITHUB_TOKEN --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev   # sm 是 secrets-manager 的别名
```

实测输出(`--projectId=work` 里填的是我们的项目 slug,见下):

```
$ infisical secrets-manager run --domain=$INFISICAL_URL_NO_UPDATE --projectId=work --env=dev -- printenv GITHUB_TOKEN
ghp_demo_1122334455667788

$ infisical secrets-manager secrets export --domain=http://127.0.0.1:18087/api --projectId=work --env=dev --format=dotenv
GITHUB_TOKEN='v1'

$ infisical secrets-manager secrets export --domain=http://127.0.0.1:18087/api --projectId=work --env=dev --format=yaml
GITHUB_TOKEN: v1

$ infisical secrets-manager environments get --domain=http://127.0.0.1:18088/api --projectId=work
┌──────────────────┬──────────────────┬────────────────┐
│ ENVIRONMENT NAME │ ENVIRONMENT SLUG │ ENVIRONMENT ID │
├──────────────────┼──────────────────┼────────────────┤
│ Dev              │ dev              │ dev            │
└──────────────────┴──────────────────┴────────────────┘
```

| 端点 | 谁在用 | keyland 的实现 |
|---|---|---|
| `GET /api/v4/secrets`(带 `projectId`/`environment`/`secretPath`/`recursive`/`expandSecretReferences` 等) | `secrets export`(4 种格式)、`secrets get`、`run` | 返回 `{"secrets":[{"secretKey":K,"secretValue":V}]}`,`imports` 可以缺 |
| `POST /api/v1/auth/universal-auth/login` | `login` 与 token 交换 | `200 {"accessToken":"<bearer>"}`,token 就是 keyland 的 bearer |
| `GET /api/v1/identities/details` | `login status` | 我们这个 bearer 的身份摘要 |
| `GET /api/v1/projects/<id>` | `projects get`、`environments get`(环境没有独立端点) | `{id,name,slug,environments:[…]}` |

## 不能用的(而且修不了)

**没有写端点。** `compat` 是只读子集:`infisical secrets-manager secrets set/unset` 会失败,写要走 `keyland add/rm`。这是有意的——一台别人能用 HTTP 改你私钥库的机器不算更安全。

下面这些不是"还没做",是**结构上做不到**,别浪费时间:

| 命令 | 为什么 |
|---|---|
| `infisical init`、`infisical login --method=user` | 要浏览器 + `/api/v1/admin/config` + `POST /api/v1/auth/token`,是面向云端 SaaS 的登录流 |
| `infisical org list` | 我们没有组织概念 |
| `infisical service-token create` | 同上,是服务端管理面 |
| `infisical agent` | 地址**硬编码** `https://app.infisical.com`,`--domain`、环境变量、配置文件都改不动它 —— 这正是我们自己做 agent 的原因([ssh-agent.md](ssh-agent.md)) |

## 几个省坑的细节

- **0.45.19 的命令名带 `secrets-manager`**,老教程里的 `infisical secrets …` 换了名字;`--format` 才是格式,**`-o` 是输出文件名**。
- token 认证就是 `Authorization: Bearer`,**零次认证交换**;`INFISICAL_TOKEN` 直接给 bearer 就行,不必先 `login`。
- **每条命令都显式带 `--domain`。** 实测 `INFISICAL_URL_NO_UPDATE` 只对一部分子命令生效:`secrets-manager projects …` / `environments …` 不带 `--domain` 会退回配置文件里的域名(打到上一次留下的 18080 上了)。`--domain` 带不带 `/api` 都行,CLI 自己会打 `/api/...`。
- `--projectId` 在新版被标 deprecated:`infisical secrets-manager projects get <slug>` 是推荐写法,它打 `/api/v1/projects/slug/<slug>`。keyland 三种寻址都认:裸 id、裸 slug、`slug/<slug>`。
- CLI **从不打** `/api/status`,也不发 `X-Infisical-*` 头;它 `Accept-Encoding: gzip` 但接受未压缩响应。
- 认证失败时错误体长这样(0.45.19 的终端上只会变成一句 `Unable to fetch secrets`,细节要看 `-v` 或问 keyland):
  ```json
  {"error": "SecretPathNotFound","message": "keyland: 没有项目 nope（keyland project ls 看列表）","statusCode": 404}
  ```
  没有 bearer / bearer 不对一律 `401`。
- `projectId` 与 slug 两套寻址都接受:传的 `projectId` 同时匹配我们的 `project.id` 和 `slug`,所以 `--projectId=work` 和 `--projectId=5b2954fa-…` 都行。
- HTTP 面**只绑 127.0.0.1、随机端口、必须带 bearer**,而且明文出口(`reveal`)在这条面上不存在——TCP 上 `/v1/*` 一律 404,连"存在"都不承认。同机其他进程想读明文得走 `agent.sock`(文件权限 0600 即凭据)。
