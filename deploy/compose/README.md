# PMO：从原生服务迁移至 Compose

`compose.yaml` 是前后端共同的部署入口，无源码挂载、开发服务器或构建步骤。`api` 运行 Phoenix release，`web` 运行 Nginx 静态站点并按服务名代理 `/api/` 和 `/socket`。保留已有外部 PostgreSQL（含 pgvector）及附件目录，不把数据库搬进新卷。两个 origin 默认仅发布到宿主机回环；TLS、域名、访问控制仍在可信前置代理。RINTO-58 的 Actions 在启用后自动构建并推送镜像；镜像发布不触发 Compose 部署或切换线上。

## 构建与隔离复验

需要 Linux Docker、Compose ≥2.30（`env_file.format: raw`）、两个匹配版本的 checkout。以下命令从后端仓库根目录运行；前端目录按需调整。

```bash
docker build -t pmo-backend:trial .
docker build -t pmo-frontend:trial ../pmo_frontend
# 需要 bash、openssl、jq 和可使用 Docker 的非 root 用户
deploy/compose/smoke.sh pmo-backend:trial pmo-frontend:trial
```

冒烟使用随机 project、私网、合成凭据、临时附件目录和一次性 pgvector 卷，不发布端口。它执行与发布相同的迁移和初始化，经 web 代理上传 PNG，删除并重建服务及网络，核对原附件 ID 和下载字节；退出仅清理该测试实例。不要将该测试的 DB overlay 或 `down -v` 用于正式部署。

## Gitea Actions：发布镜像、部署已确认的镜像对

合入两仓改造前请由操作员冻结旧的原生工作流，确认没有仍在执行或排队的原生发布。新 build 默认不推送；由 Kenton 确认镜像仓库及首次发布的版本后，再在两仓设置 `PMO_IMAGE_PUBLISH_ENABLED=true` 启用自动发布。请保护 `main` 与发版 Git tag，只从已包含新工作流的提交打发版 tag，勿移动已发布的 Git tag。**生产部署仍逐次由 Kenton 确认目标环境、前后端版本/digest 和 Compose SHA，不由 build 触发。**

1. 前后端分别在 `main` 有推送（含合并 PR）时构建对应提交并更新 Gitea 容器包 `rinto/pmo_backend` / `rinto/pmo_frontend` 的 `latest`；不是定时 nightly。通过 Git 推送 `vX.Y.Z` 发版 tag 时，构建 tag 指向的提交并推送同名镜像 `vX.Y.Z`，不更新 `latest`。发版 tag 必须匹配该提交的 `VERSION`；前端还校验 `package.json` 并先跑原有测试。沿用 RINTO-57 Dockerfile，后端 Elixir/OTP 仍由固定的编译镜像 digest 决定。
2. `latest` 是移动标签：成功推送后改指向新镜像，不删除旧镜像，也不改变已经运行或已固定 digest 的容器。旧镜像若没有其他 tag，之后可能被 Gitea 清理；不要以 `latest` 或其历史作为回退记录。将两次正式版本构建日志的 `Deploy image: …@sha256:…` 连同源提交和版本记入发布记录。**Deploy 只消费已批准的 digest 对，不重新构建，也不通过 tag 重新解析版本。** 将仍可回退的正式版本 tag/digest 排除在包清理规则之外。
3. 首次切换依照下文的停写、备份和迁移步骤操作；不要用 deploy 工作流直接替换仍在运行的原生服务。后续升级同样先按变更评估数据库兼容性；有数据库变更时在批准的维护窗口停写、备份，并用**这次批准的后端镜像**显式执行 `prepare-db.sh`，按同样的 project、Compose 版本和主机配置运行。不要把 `target_ready` 当作迁移开关：工作流不执行数据库迁移，也不会改宿主机 env、密钥、systemd 或入口代理。
4. 目标已准备好后，在后端运行 `Deploy approved PMO images with Compose`，选择 `main`，填写实际批准的 `target_host`、后端 `compose_sha` 和 `backend_image` / `frontend_image`，勾选 `target_ready`。目标机以同一 `pmo` project 检查 Compose、拉取两枚 digest，再 `up --pull never --wait`；等待 API 鉴权与 Web 静态健康检查，并经 Nginx 代理执行一次鉴权 API 探针。最后再按下文第 4 步核对入口及集成。失败时不继续切流；Compose 可能已替换部分容器，不会不加判断地回退数据库或二进制。

### Actions 和目标机配置（只列名称）

| 位置 | 配置 | 用途 |
|---|---|---|
| 两仓 Actions variable | `PMO_IMAGE_PUBLISH_ENABLED` | 仅值为 `true` 时允许自动构建和推送；未设置时跳过 |
| 两仓 Actions secrets | `PMO_REGISTRY_USER`、`PMO_REGISTRY_PUSH_TOKEN` | 向 Gitea 的对应容器包写入并读取所需的私有基础镜像，优先用最小权限服务帐号 |
| 后端 Actions secrets | `DEPLOY_PRIVATE_KEY`、`DEPLOY_KNOWN_HOSTS` | 非 root 部署帐号的 SSH 私钥及经独立渠道核验的主机公钥（非 22 端口用 `[host]:port` 格式）；任何一项缺失都拒绝连接 |
| 后端 Actions variables | `DEPLOY_HOST`、`DEPLOY_USER`（缺省 `deploy`）、`DEPLOY_SSH_PORT`（缺省 `22`） | 明确目标机与帐号；`target_host` 必须匹配 |
| 后端可选通知 | secrets `LARK_APP_ID`、`LARK_APP_SECRET`、`LARK_CHAT_ID`；variables `LARK_API_BASE`、`LARK_KEYWORD` | 一张 Compose 部署卡片；通知失败不改变部署结果 |
| 目标机（不放入 Actions） | 只读 Gitea 包凭据、`/etc/pmo-compose/deploy.env`、后端运行环境文件、浏览器配置、密钥和附件路径 | 由操作员预配并校验；以部署帐号在其 Docker 凭据存储中登录 `gitea.kenton.wang`，不要把具有推送权限的 token 复制到目标机 |

两仓管理员将固定标签 `pmo-docker` 指向仅供受信任工作流使用的 Linux runner；预装 Bash、Git、Node（checkout action）、Docker CLI 和全局 Buildx 插件、`jq`，以及 deploy 所用的 OpenSSH 客户端与 `tar`。Runner 要有可用的 Docker daemon（构建架构须匹配目标机）和受信任的 Gitea TLS；deploy 要能访问配置的 SSH 地址。前端测试继续使用 `node-24.10`。目标机需要 Linux 的 Bash、`tar`、`flock`、GNU coreutils、Docker 和 Compose ≥2.30；部署帐号需可写 `/etc/pmo-compose`、可读配置并可管理 Docker（该权限等同高权限，应限制帐号访问）。只允许经授权的操作员启用镜像发布、打发版 tag 或触发部署，不能将这个 runner 暴露给不受信任的 PR。旧原生 R-Nacos 版本标记不再控制发布，也不会被新流程改写；运行时配置仍可从现有受保护的配置源交付到主机。

### 已切换 Compose 后的回退

- 目标机在 `/etc/pmo-compose/releases/` 保留每次候选的 `compose.yaml` 和 `images.env`。`current` 只在两项 Compose 健康检查和经 Web 的鉴权探针全部通过后原子更新；部署日志记录了候选和前一健康目录。`current` 是**最近一次通过检查的记录**，不是失败后的实际容器状态。保留上次可用目录及配套主机配置/备份版本。不要在部署或回退中清理这些目录。
- 无不兼容的数据库或配置变化时，先核对上一健康版本的 `images.env`、还原与它配套的受保护配置，再从经核对的后端 checkout 运行 `bash deploy/compose/apply-release.sh /etc/pmo-compose '<上一后端完整 digest 引用>' '<上一前端完整 digest 引用>' '/etc/pmo-compose/releases/<上一健康目录>/compose.yaml'`，用同一锁、project、拉取与检查流程重新应用已知可用的组合。手工停写、准备和恢复期间先禁用 deploy 调度并确认无在途运行。核对容器与入口后再放流。
- 已执行不兼容迁移、或回退将改变新写入的数据时，先停写，不执行镜像回退命令。按下文「回退」中的数据处置恢复相匹配的数据库、附件、密钥及配置，再由数据负责人决定恢复旧 Compose 组合或原生服务。首次切换如果没有上一健康 Compose 版本，使用原生回退步骤。

## 配置、密钥与磁盘

1. 将 `deploy/compose/deploy.env.example` 复制为部署目录中的 `deploy.env`，填写两个**已验证且不可变**的镜像引用（推荐 `registry/path@sha256:…`）。记录成对的前后端 Git SHA、镜像 digest、配置版本和备份位置。正常应用不需要访问镜像仓库的凭据。
2. `PMO_BACKEND_ENV` 是主机上的受限文件（部署用户可读、0600），不是构建参数。从当前受保护的配置源（原生部署为 `/etc/pmo_backend/env`）交付 `KEY=value`，无 `export`、引号或 shell 展开；美元符号按字面保留。保留 `DATABASE_URL`、`SECRET_KEY_BASE`、`RINTO_TOKEN`；如果原来设置了 `RINTO_WEBHOOK_SECRET_KEY_BASE`，沿用原值。保持 PHX_HOST 为 API/MCP 域名、BROWSER_ORIGINS 为允许的浏览器 origin。核对原有 AI、Multica、webhook、知识库、连接池、通知和确认会话等配置，见 `config/runtime.exs`、`deploy/nacos-config.example.env`。不要打印 `docker compose config` 渲染结果、容器 env 或将其附在工单中；Docker 管理员可以读取容器凭据。
3. `DATABASE_URL` 必须**从容器内可达**，不能沿用指向容器自身的 `localhost`；检查 DNS、TLS、pg_hba 和角色权限。数据库须预先存在并能使用所需扩展。`PMO_ATTACHMENTS` 填原 `RINTO_STORAGE_ROOT` 对应的绝对目录，不要新建空目录替代存量数据。容器内路径固定为 `/var/lib/pmo/attachments`。`PMO_UID`/`PMO_GID` 应匹配原服务账户的数值 ID 或授予等价的最小读写权限；不要给附件或密钥目录全局写权限。
4. `PMO_KEYS_DIR` 是专用主机目录，即使未启用文件密钥也须存在（可空）。启用飞书时，将原 0600 通知密钥放入，所有者为后端运行 UID，设置 `RINTO_NOTIFY_KEY_FILE=/run/pmo-keys/notify.key`；它只读挂载，不轮换。镜像已带 Node 和锁定的监听器 SDK。先按 `deploy/notify-relay.md` 验证外部拒绝访问通知路径，再开放可信入口。若启用确认会话，核对 `RINTO_CONFIRMATION_PROXY_IP` 是实际可信直接代理地址（必要时为代理配置固定私网地址）；不要为解决代理地址变化放开校验。
5. `PMO_RUNTIME_CONFIG` 是单独的**浏览器可读** JS 文件。可以复用当前正式前端 `current/runtime-config.js` 的经核对副本；或在前端 checkout 的干净工作目录中用 `node scripts/generate-runtime-config.mjs --mode production` 从前端专用 env 生成 `public/runtime-config.js`。配置 `API_BASE_URL=/api/v1`、`SOCKET_URL=/socket`、现有 `RESOURCE_LINK_ALLOWED_HOSTS` 与 `API_TOKEN`。后者是现行产品提供给受信浏览器的共享令牌，**不是浏览器端秘密**；沿用原有入口访问控制。不得把数据库、Multica、AI、确认凭据或通知密钥放入这个文件。主机父目录限制访问，文件本身须可被 nginx worker 读取。文件替换（rename）后重建 web 以重新绑定；更新后台 env 后重建 api 而不是 `restart`。

## 已获授权的切换窗口

以下是给操作员的步骤，不是自动发布脚本。先在脱敏副本演练恢复；禁用/冻结旧发布触发，避免 Actions 或其他节点自行启动旧 worker。

1. 维护模式封住两套入口（含 REST、WebSocket、MCP、通知）；停止所有旧 PMO 节点、后台任务和写入者，确认 systemd 不会重启它们。记录 `/apps/pmo_backend`、`pmo_backend.service`、前端 `current` 指向、原代理配置与环境。保留旧 release 和配置不动。
2. **在同一停写窗口**做 PostgreSQL 全库一致备份（例如用受限 libpq 配置运行 `pg_dump -Fc`），保存附件快照/带权限的副本以及相关加密密钥；校验可恢复到隔离数据库及目录，并用样本行、附件 ID/校验和核对。旧版本若含仓库功能，迁移会删除其数据，参见根 README 的 repository retirement。旧话题的单独破坏性迁移不在本流程，勿附带执行。
3. 从后端仓库根目录使用**同一 project 名与配置文件**：

   ```bash
   dc() { docker compose --env-file /etc/pmo-compose/deploy.env -p pmo -f compose.yaml "$@"; }
   dc config -q
   dc pull                     # 仅从镜像仓库部署时执行；使用本地镜像演练时跳过
   # 先校验部署时的原始 env（路径替换为 PMO_BACKEND_ENV）
   bash deploy/validate_env.sh /etc/pmo-compose/backend.env DATABASE_URL SECRET_KEY_BASE RINTO_TOKEN
   dc run --rm --no-deps -T api sh -ec 'test -r "$RINTO_STORAGE_ROOT" && test -w "$RINTO_STORAGE_ROOT" && test -x "$RINTO_STORAGE_ROOT"'
   dc run --rm --no-deps -T api sh -s < deploy/compose/prepare-db.sh
   dc up -d --wait --wait-timeout 120
   dc ps
   ```

   **任一步失败即停，不执行下一步或开放流量**。准备命令只运行一次，依次执行 release 的迁移、默认用户/项目及提示词初始化，不随容器每次启动执行。`api` 健康检查用配置的 token 读取 `/api/v1/actors/me`，会发现数据库、缺失用户及鉴权故障；`web` 检查首页和 runtime-config 可读。
4. 在受限入口配置前置代理：前端域名 → `127.0.0.1:${PMO_WEB_PORT}`；原 API 域名（**包括 `/mcp/*`**）→ `127.0.0.1:${PMO_API_PORT}`，保留正确 Host。代理必须覆盖不可信转发头并传递真实协议、允许 WebSocket Upgrade。若代理不在同一主机，先设计受限的私网监听/ACL，不直接改成公网发布。避免与原 Nginx 端口冲突，不要为切换单个站点停止共享代理。核对 SPA 深链、浏览器配置、鉴权 API、通道握手、MCP、历史数据与附件下载及已启用的集成。确认无误再开放写流量。

## 回退

- **未执行数据库准备且未写附件**：停止 Compose（`dc down`，不要带 `-v`），恢复先前代理、原生配置/发布路径和 systemd 服务；确认原生鉴权健康与前端可用后解除维护。
- **已开始迁移、初始化或接受新写入**：不要只换镜像/符号链接，也不要假设失败的部署没有部分迁移。停写并停止所有容器，另存失败现场的数据库与附件。由数据负责人确认切换后新增写入的核对/补录或可接受的损失窗口，再将停写快照恢复到匹配的数据库和附件目录（推荐新目标），恢复同一时期密钥、数据库指向、主机路径、所有者和权限。恢复旧后端 release、前端 `current`、systemd env/unit 及代理路由；确认仅有一组 worker 运行，核对用户、业务记录、样本附件及代理访问后才开放写入。备份不完整或新增写入未决时保持维护状态，不覆盖唯一副本。
