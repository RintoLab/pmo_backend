# PMO：从原生服务迁移至 Compose

`compose.yaml` 是前后端共同的部署入口，无源码挂载、开发服务器或构建步骤。`api` 运行 Phoenix release，`web` 运行 Nginx 静态站点并按服务名代理 `/api/` 和 `/socket`。保留已有外部 PostgreSQL（含 pgvector）及附件目录，不把数据库搬进新卷。两个 origin 默认仅发布到宿主机回环；TLS、域名、访问控制仍在可信前置代理。Gitea Actions 按下文的分支和标签规则自动构建并推送镜像；镜像发布不触发 Compose 部署或切换线上。

## 构建与隔离复验

需要 Linux Docker、Compose ≥2.30（`env_file.format: raw`）、两个匹配版本的 checkout。以下命令从后端仓库根目录运行；前端目录按需调整。

```bash
docker build -t pmo-backend:trial .
docker build -t pmo-frontend:trial ../pmo_frontend
# 需要 bash、openssl、jq 和可使用 Docker 的非 root 用户
deploy/compose/smoke.sh pmo-backend:trial pmo-frontend:trial
```

冒烟使用随机 project、私网、合成凭据、临时附件目录和一次性 pgvector 卷，不发布端口。它执行与发布相同的迁移和初始化，经 web 代理上传 PNG，删除并重建服务及网络，核对原附件 ID 和下载字节；退出仅清理该测试实例。不要将该测试的 DB overlay 或 `down -v` 用于正式部署。

## Gitea Actions：只构建和推送镜像

合入两仓改造前请由操作员冻结旧的原生工作流，确认没有仍在执行或排队的原生发布。不要对改造前的提交推送发版 tag：Gitea 会执行该提交中的旧工作流，仍可能启动原生部署。只有首次 Compose 切换验收通过、原生回退保留期结束，并经管理员确认、核对共享依赖后，才能退役旧原生脚本及撤销只供该旧流程使用的 R-Nacos、SSH 等凭据；不要撤销其他服务仍在使用的共享凭据。

镜像发布无需配置开关。**合并至 `main` 即可能更新 `latest`**，请在合并前确认镜像仓库、发布凭据和此次提交。请保护 `main` 与发版 Git tag，只从已包含新工作流的提交打发版 tag，勿移动已发布的 Git tag。**生产部署仍逐次由 Kenton 确认目标环境、前后端版本/digest 和 Compose SHA，不由 build 触发。**

1. 前后端分别在 `main` 有推送（含合并 PR）时验证、构建对应提交，成功后更新 Gitea 容器包 `rinto/pmo_backend` / `rinto/pmo_frontend` 的 `latest`；不是定时 nightly。通过 Git 推送 `vX.Y.Z` 发版 tag 时，构建 tag 指向的提交并推送同名镜像 `vX.Y.Z`，不更新 `latest`。普通分支、PR、引用删除和不匹配的发版 tag 均不发布。发版 tag 必须匹配该提交的 `VERSION`；前端还校验 `package.json` 并先跑原有测试。沿用 RINTO-57 的固定编译基础镜像；本地仍用同一个多阶段 Dockerfile 一次构建。
2. `latest` 是移动标签：成功推送后改指向新镜像，不改变已经运行或已固定 digest 的容器。旧镜像若没有其他 tag，之后可能被 Gitea 清理；不要以 `latest` 或其历史作为回退记录。将两次正式版本构建日志的 `Deploy image: …@sha256:…` 连同源提交和版本记入发布记录，交给现有的 Compose 管理流程。实际部署与回退均用已批准的 digest 对，不重新构建或通过 tag 重新解析。将仍可回退的正式版本 tag/digest 排除在包清理规则之外。

Gitea 的正式镜像标签也可被覆盖。不要重跑已经推送成功的正式版本构建；如果运行报告失败，先核对仓库是否已经出现该版本标签。已发布版本如需重发，提升版本号并创建新 Git tag，不覆盖原标签。

Actions 不连目标机、不执行部署或数据库迁移，也不发送通知。PMO 接管运行通知前，请在 Gitea Actions 的运行历史与日志中查看结果。

### Actions 和目标机配置（只列名称）

| 位置 | 配置 | 用途 |
|---|---|---|
| 两仓 `build` job 的打包并推送步骤 | 复用现有 Actions Variable `PACKAGE_PUBLISH_USER` 和 Actions Secret `PACKAGE_PUBLISH_TOKEN`，不新增 PMO 专用凭据 | 发布服务帐号及其 token 需已有对应容器包的写权限（`write:package`），后端打包仍需读取基础镜像 `rinto/node`（前端打包不拉取编译镜像）。编译、测试不接收这些凭据 |
| 目标机（不放入 Actions） | 只读 Gitea 包凭据、`/etc/pmo-compose/deploy.env`、后端运行环境文件、浏览器配置、密钥和附件路径 | 由操作员预配并校验；以部署帐号在其 Docker 凭据存储中登录 `gitea.kenton.wang`，不要把具有推送权限的 token 复制到目标机 |

合并前确认两仓均能继承 Rinto 组织的发布配置，且没有同名仓库配置覆盖；若配置不可用，打包步骤在登录前报错，不使用宿主机登录或 Actions 内建 token。

| Job | 执行环境 | 责任 |
|---|---|---|
| `compile` | 后端 `elixir-1.20.2-erlang-29.0.4-debain-trixie-slim`；前端 `node-24.10` | 校验版本、编译；前端还跑 Vitest。使用与 Dockerfile 一致的固定编译镜像，向同一 Actions run 上传仅含产物和打包文件的 tar。 |
| `build` | `image-builder` | 用 Buildx 将 Dockerfile 的 `build` 阶段替换为已编译产物，打包后直接推到 Gitea 并记录镜像 digest。不编译业务代码、不跑测试、不装开发工具，也不部署。 |

打包镜像目前为 `linux/amd64`；后端 release 自带 ERTS，编译环境的 Linux 架构和 libc 须与运行镜像相容。升级 Elixir/OTP 或 Node 时，更新对应编译 `runs-on`（若版本标签变化）、`compile.container`、Dockerfile 的固定 digest 和开发版本配置；打包 runner 不需要更换语言工具链。工件用 Gitea Actions v4 artifact 接口，仅供同次运行交接，保留 3 天。`image-builder` 需要受信任的 Linux Docker daemon、全局 Buildx 插件、Git、jq、运行 JS action（如 `download-artifact`）的 Node 和受信任的 Gitea TLS，并能拉取固定的运行基础镜像及 BuildKit 镜像。只有编译产物跨 job 传输，不另存或传输成品镜像。执行 Actions 的 runner 需要能访问配置的 action 下载源（默认 GitHub）。

`latest` 在推送前用 `git ls-remote` 检查 `main` 是否已前进；当前两仓须允许匿名读取 `main`。若改为私有，应先为这项检查配置受限的只读认证，否则 `latest` 会停止更新（不会误推）。不要把打包 runner 暴露给不受信任的 PR，也不要为 Actions 配置到目标机的 SSH 凭据。目标机继续由管理员使用现有 Compose 管理入口（Compose ≥2.30）。

从后端仓库根目录运行 `python3 deploy/image_release_test.py ../pmo_frontend`，可用 Bash、Node、jq 和 Python 3（需 PyYAML）在本机验证两仓发布规则；测试使用命令替身，不会登录镜像仓库或推送镜像。

### 现有 Compose 管理入口：更新与回退

模板是仓库根目录的 `compose.yaml` 和 `deploy/compose/deploy.env.example`。把模板交给现有 Compose 管理入口；不要把目标机或部署命令交给 Actions。首次使用需要完成下文的配置、数据库准备和入口切换。有数据库变更时，先在批准的维护窗口停写、备份，再用**这次批准的后端镜像**完成显式迁移；镜像启动不自动迁移。

在模板所在目录先定义日常更新和首次切换共用的 `dc`，确保使用同一个 Compose project：

```bash
dc() (
  unset PMO_BACKEND_IMAGE PMO_FRONTEND_IMAGE &&
    docker compose --env-file /etc/pmo-compose/deploy.env -p pmo -f compose.yaml "$@"
)
```

已切换后的更新：先备份当前镜像对及匹配的配置，再将获批的两个 digest 选入 `deploy.env`，然后执行：

```bash
dc config -q &&
  dc pull &&
  dc up -d --pull never --wait --wait-timeout 600 &&
  dc ps
```

此处最多等待 10 分钟让容器通过健康检查，通过就立即返回；镜像已在 Actions 构建，这里不编译。任一步失败即停；Compose 可能已替换部分容器。等待超时不等于已回退：保持维护状态，先在受管入口检查 `dc ps` 和 `dc logs --tail 100 api web`，确认是启动慢还是健康检查失败，再决定复验或回退。不要盲目重跑或开放流量。用受限入口核对 SPA、经 Web 代理的鉴权 API 和所用集成，确认后才记录为当前健康版本、开放流量。数据库和配置能安全回退时，用同一个 project 重新应用上一健康的 Compose 配置及配套的 digest 对。若已执行不兼容迁移或可能影响新写入数据，按下文「回退」处理，不能只换镜像。

### 运行配置由管理员手动交付

镜像构建和 Compose 部署都不依赖 R-Nacos。管理员通过现有受保护的管理入口，将实际的后端环境文件拷到目标机 `PMO_BACKEND_ENV` 指向的位置，并单独准备浏览器 `runtime-config.js`。`deploy.env.example` 只是镜像引用和路径的模板，不是后端环境文件。生产环境文件不进入 Git、Actions、构建上下文或镜像。旧的 R-Nacos 部署完成标记不再读取或写入。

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
   # 使用上文定义的 dc。使用本地镜像演练时，省略 dc pull && 那一行。
   # 环境文件路径按实际的 PMO_BACKEND_ENV 替换。
   dc config -q &&
     dc pull &&
     bash deploy/validate_env.sh /etc/pmo-compose/backend.env DATABASE_URL SECRET_KEY_BASE RINTO_TOKEN &&
     dc run --rm --no-deps -T api sh -ec 'test -r "$RINTO_STORAGE_ROOT" && test -w "$RINTO_STORAGE_ROOT" && test -x "$RINTO_STORAGE_ROOT"' &&
     dc run --rm --no-deps -T api sh -s < deploy/compose/prepare-db.sh &&
     dc up -d --pull never --wait --wait-timeout 600 &&
     dc ps
   ```

   **任一步失败即停，不执行下一步或开放流量**。等待超时按上文的更新与回退流程排查。准备命令只运行一次，依次执行 release 的迁移、默认用户/项目及提示词初始化，不随容器每次启动执行。`api` 健康检查用配置的 token 读取 `/api/v1/actors/me`，会发现数据库、缺失用户及鉴权故障；`web` 检查首页和 runtime-config 可读。
4. 在受限入口配置前置代理：前端域名 → `127.0.0.1:${PMO_WEB_PORT}`；原 API 域名（**包括 `/mcp/*`**）→ `127.0.0.1:${PMO_API_PORT}`，保留正确 Host。代理必须覆盖不可信转发头并传递真实协议、允许 WebSocket Upgrade。若代理不在同一主机，先设计受限的私网监听/ACL，不直接改成公网发布。避免与原 Nginx 端口冲突，不要为切换单个站点停止共享代理。核对 SPA 深链、浏览器配置、鉴权 API、通道握手、MCP、历史数据与附件下载及已启用的集成。确认无误再开放写流量。

## 回退

- **未执行数据库准备且未写附件**：停止 Compose（`dc down`，不要带 `-v`），恢复先前代理、原生配置/发布路径和 systemd 服务；确认原生鉴权健康与前端可用后解除维护。
- **已开始迁移、初始化或接受新写入**：不要只换镜像/符号链接，也不要假设失败的部署没有部分迁移。停写并停止所有容器，另存失败现场的数据库与附件。由数据负责人确认切换后新增写入的核对/补录或可接受的损失窗口，再将停写快照恢复到匹配的数据库和附件目录（推荐新目标），恢复同一时期密钥、数据库指向、主机路径、所有者和权限。恢复旧后端 release、前端 `current`、systemd env/unit 及代理路由；确认仅有一组 worker 运行，核对用户、业务记录、样本附件及代理访问后才开放写入。备份不完整或新增写入未决时保持维护状态，不覆盖唯一副本。
