# PMO：从原生服务迁移至 Compose

`infra/release/compose.yaml` 是前后端共同的部署入口，无源码挂载、开发服务器或构建步骤。`api` 运行 Phoenix release，`web` 运行 Nginx 静态站点并按服务名代理 `/api/` 和 `/socket`。保留已有外部 PostgreSQL（含 pgvector），附件使用私有 S3 桶，不把数据库搬进新卷。两个 origin 默认仅发布到宿主机回环；TLS、域名、访问控制仍在可信前置代理。Gitea Actions 按下文的分支和标签规则调用 `infra/release/` 下的脚本自动构建并推送镜像；镜像发布不触发 Compose 部署或切换线上。

### 业务正文搜索的 HTTP 入口

`GET /api/v1/business-search` 支持 `draft_book_item` 和 `requirement_body` 任选或组合。查询仍限 4,096 UTF-8 字节（去首尾空白后），标准 percent 编码最多占 12,288 字节。Bandit HTTP/1 请求行上限为 16 KiB；逐跳复测须带实际两源参数和服务端签发的续页游标，不沿用单源时的请求行测量。旧单源游标不可跨版本续用，升级取首页。未改 Header、请求体或 HTTP/2 的限制。

使用 Web Nginx 或其他代理转发时，部署前须核对每一跳也能接收该请求行；只升级 API 镜像不会改变代理限制。Nginx 未显式配置时，一个默认 8 KiB 的大缓冲区不够（请求行不能跨缓冲区）；由代理责任人在适用的 `http`/`server` 层核对或设置 `large_client_header_buffers 4 16k;`，并在隔离路由实测最长查询的首页和游标续页。此处不授权修改共享代理。

## RINTO-34：需求正文专属版本

仅限另行授权的发布操作。切换前排空旧 API、worker 与管理写入口，确认不能回连再执行绑定迁移：旧需求只标记来源，不复制正文、不删旧列；数据库随后拒绝以旧格式插入新需求。按实证配对启用支持同版写入、确版历史和双源游标的前后端。检查合成环境中的旧需求读取、原值更新与新建确版后，再按发布决定恢复服务。

兼容组合且能证明无新格式写入才可成对退回；已有专属正文、回执或附件引用则停受影响入口，保留版本和关联，优先前向修复。禁止降级覆盖数据或将专属正文回灌到旧列。

## RINTO-268

单次不兼容迁移，**禁止滚动混跑或直接套用下文日常更新**。仅限另经授权的发布人。旧 cleanup 能删除尚未绑定的标签，新外键和 NOT NULL 都挡不住。

1. 冻结两端 digest、配置及授撤基线；维护模式封住代理和直连 REST、MCP、WS、通知、管理入口。停调度、队列消费、重试和自动重启。逐笔核对旧创建/清理在途请求结果，排空旧会话及任务，停全部旧 api、worker、旁路 release；核退出时间、副本数、systemd、旧 DB 连接及等待事务为零。证据不全、请求悬挂或标签 ID 异常减少立即停查。
2. 停写后备份 DB、附件版本、匹配配置与密钥，校验并试恢复。实查 PG 版本、编码、provider、datcollate 和 datctype (LC_CTYPE)，匹配的隔离库完成下列验证。核对 RINTO-266 迁移 20261211184431：若待执行且 requirements（含归档）非空，立即停报 Kenton；不要扩大清理范围。若已执行，不要求需求表为空。确认本版迁移未提前执行且版本顺序正确后只用一个 N release 运行 `bin/pmo_backend eval 'RintoPMO.Release.migrate()'`，不跑带其他初始化写入的 prepare-db。RINTO-268 在事务内锁 labels 和五张绑定表，DDL 前须全部为空；非空立即回滚、保持封闭并上报 Kenton，绝不清理或迁入存量。核两张空目录表、五表约束及凭据不变。
3. 仅启 N 配对版本；核节点与代理、唯一 worker 组、健康、只读目录、旧 POST 路由与 MCP 工具已移除且无旧节点回连。不能用 401 证明退役；拒调测试仅限隔离环境，不在生产试清理。放流后监控锁、死锁、错误及授撤变化。
4. 迁后不得只退镜像或用 down。能证明零新写、零授撤时停应用、保全现场，在新目标恢复一致备份与 N−1 两端及配置，复核附件/数据/权限，隔离旧清理入口后再决定复流。已有写入或证据不明时停写，另存现场 DB 与附件，优先前向修复，逐笔核对补录和撤权；无数据负责人书面批准禁止快照覆盖。

隔离复验（严禁用于生产）：专用空库迁至 20261211184431，psql -X -v ON_ERROR_STOP=1 运行 `test_support/property_migration.before.sql`，迁至 20261212072937 后运行 `test_support/property_migration.after.sql`，复跑 migrate 确认无增量。另取两个独立迁前空库，运行 before 时分别加 `-v nonempty=1`、`-v nonempty=1 -v bound=1`；核迁移失败且表结构、版本、原标签和边不变。分别在 en_US.utf8、C 和匹配目标 locale 的隔离库核验实际 PG lower 幂等、Unicode 空白、收缩与膨胀及四处查询。不得复用已执行旧草案的开发库。

## 构建与隔离复验

需要 Linux Docker、Compose ≥2.30（`env_file.format: raw`）、两个匹配版本的 checkout。以下命令从后端仓库根目录运行；前端目录按需调整。

```bash
docker build -f infra/release/Dockerfile -t pmo-backend:trial .
docker build -f ../pmo_frontend/infra/release/Dockerfile -t pmo-frontend:trial ../pmo_frontend
# 需要 bash、openssl、jq 和可使用 Docker 的非 root 用户
infra/release/smoke.sh pmo-backend:trial pmo-frontend:trial
```

冒烟使用随机 project、私网、合成凭据、临时 S3Mock 桶和一次性 pgvector 卷，不发布端口。它执行与发布相同的迁移和初始化，验证健康的 `web` 返回符合预期的 `/config.json`，且后端专用变量未进入 `web` 或其 JSON。修改前端允许域名后，只重建 `web`，验证镜像未换、`api` 和 `db` 未重建且 JSON 已更新。最后经 web 代理鉴权、上传 PNG，删除并重建服务及网络，核对原附件 ID 和下载字节。脚本不打印配置正文或展开的 env；退出仅清理该测试实例。不要将该测试的 DB overlay 或 `down -v` 用于正式部署。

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
| 目标机（不放入 Actions） | 只读 Gitea 包凭据、`/etc/pmo-compose/deploy.env`、后端与前端各自的运行环境文件、密钥和 S3 配置 | 由操作员预配并校验；以部署帐号在其 Docker 凭据存储中登录 `gitea.kenton.wang`，不要把具有推送权限的 token 复制到目标机 |

合并前确认两仓均能继承 Rinto 组织的发布配置，且没有同名仓库配置覆盖；若配置不可用，打包步骤在登录前报错，不使用宿主机登录或 Actions 内建 token。

| Job | 执行环境 | 责任 |
|---|---|---|
| `compile` | 后端 `elixir-1.20.2-erlang-29.0.4-debain-trixie-slim`；前端 `node-24.10` | 调用 `infra/release/check-version.sh` 和 `infra/release/compile.sh` 校验版本、编译；前端还跑 Vitest。使用与 `infra/release/Dockerfile` 一致的固定编译镜像，向同一 Actions run 上传仅含产物和打包文件的 tar。 |
| `build` | `image-builder` | 检出同一次提交（`persist-credentials: false`），下载 `image-input.tar` 后调用 `infra/release/publish.sh`，用 Buildx 将 Dockerfile 的 `build` 阶段替换为已编译产物，打包后直接推到 Gitea 并记录镜像 digest。不编译业务代码、不跑测试、不装开发工具，也不部署。 |

打包镜像目前为 `linux/amd64`；后端 release 自带 ERTS，编译环境的 Linux 架构和 libc 须与运行镜像相容。升级 Elixir/OTP 或 Node 时，更新对应编译 `runs-on`（若版本标签变化）、`compile.container`、`infra/release/Dockerfile` 的固定 digest 和开发版本配置；打包 runner 不需要更换语言工具链。工件用 Gitea Actions v4 artifact 接口，仅供同次运行交接，保留 3 天。`image-builder` 需要受信任的 Linux Docker daemon、全局 Buildx 插件、Git、jq、运行 JS action（如 `checkout`、`download-artifact`）的 Node 和受信任的 Gitea TLS，并能拉取固定的运行基础镜像及 BuildKit 镜像。只有编译产物跨 job 传输，不另存或传输成品镜像。执行 Actions 的 runner 需要能访问配置的 action 下载源（默认 GitHub）。

`latest` 在推送前用 `git ls-remote` 检查 `main` 是否已前进；当前两仓须允许匿名读取 `main`。若改为私有，应先为检出和这项检查配置受限的只读认证，否则 `latest` 会停止更新（不会误推）。不要把打包 runner 暴露给不受信任的 PR，也不要为 Actions 配置到目标机的 SSH 凭据。目标机继续由管理员使用现有 Compose 管理入口（Compose ≥2.30）。

从后端仓库根目录运行 `python3 infra/release/image_release_test.py ../pmo_frontend`，可用 Bash、Node、jq 和 Python 3（需 PyYAML）在本机验证两仓发布规则及 `infra/release/` 脚本；测试使用命令替身，不会登录镜像仓库或推送镜像。

### 现有 Compose 管理入口：更新与回退

模板是 `infra/release/compose.yaml`，配套示例位于 `infra/release/`（`deploy.env.example`、`frontend.env.example`）。把模板交给现有 Compose 管理入口；不要把目标机或部署命令交给 Actions。首次使用需要完成下文的配置、数据库准备和入口切换。有数据库变更时，先在批准的维护窗口停写、备份，再用**这次批准的后端镜像**完成显式迁移；镜像启动不自动迁移。

在后端仓库根目录先定义日常更新和首次切换共用的 `dc`，确保使用同一个 Compose project：

```bash
dc() (
  unset PMO_BACKEND_IMAGE PMO_FRONTEND_IMAGE &&
    docker compose --env-file /etc/pmo-compose/deploy.env -p pmo -f infra/release/compose.yaml "$@"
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

### RINTO-262 首次启用与兼容修复发布

此处仅描述另经授权后的生产操作。首次从 N−1 启用 N 是单实例交接，管理入口和 MCP 会短暂中断；没有 schema 或数据迁移，不在此切换中运行 `prepare-db.sh`。

上线前，用 Linux Docker、Compose、本地 release 镜像和隔离的合成数据演练：`bash infra/release/smoke-mcp-grants.sh <N-1> <N> <兼容前滚镜像>`。脚本创建独立项目且不发布端口，验证名单交接点、未服务退回和服务后前滚；前滚可用同一代码的独立重包镜像演练。它固定一个已过的绝对 T 以验证前滚不重开窗口；窗口内输入归一化由 ExUnit 验证。

1. 保存配套 N−1 digest/配置，记录 N digest、现有入口维护状态，确认无其余写入者。`dc config -q`、`dc pull` 在停机前完成。设置 `PMO_BACKEND_ENV` 的 `RINTO_MCP_LEGACY_KEY_ISSUANCE_UNTIL` 为执行时刻 +28 天（UTC ISO 8601，发布记录保留绝对时刻 T）；格式非法启动失败，留空值也不是合法时间。可做摸底导出，但不是最终名单。
2. 记录旧 `api` 容器 ID，执行 `dc stop api`，按该 ID 取 `docker inspect --format '{{.State.FinishedAt}}'` 并确认已退出。立即按 [名单与只读核验](../../deploy/mcp-credentials.md#名单与只读核验) 最终导出到 0600 文件；记录 `stat` mtime、校验和、行数和三类计数。全库含任一新键的行数必须为 **0**，非零保留名单、不启 N，查明来源交 Kenton 后才复验。
3. 执行 `dc up -d --pull never --wait --wait-timeout 600`。记录新容器 ID，从 `docker inspect --format '{{.State.StartedAt}}'` 取启动时刻；同一时基严格满足 **旧容器停止 < 最终名单 mtime < 新容器启动**。在任何验证或管理写入前，以同一查询导出第二份文件并 `cmp` 逐行一致。任一步失败或证据有差异即停，不放流量、不覆盖冻结文件。
4. 受限入口验证旧凭据工具调用成功、目录和列表投影新键；窗口内用指定名单外的验收凭据验证旧输入兼容且库中只存新键，不用写响应代替查库。随后记录开放时刻和证据。所有管理页面重新载入后才可编辑，按 [手工撤权与对账](../../deploy/mcp-credentials.md#每批手工处置) 执行。T 到达记录对账、命中归因并复测旧键签发拒绝但旧凭据仍可用。

**失败/回退边界**：用 N 容器 ID/digest、UTC 入口维护/开放记录、外部请求历史（含受限验证、区别于容器内部健康探针）及验证写入记录判定。进入过服务、已有验证写入或证据不完整，一律按已服务。`dc ps` 快照、健康超时、零新键计数都不是证据。只有能证明 N 从启动到停止全程入口未开放、无直连服务/外部请求/写入，才恢复匹配的 N−1 digest/配置；保留现场，不自动重跑或覆盖名单。否则只前滚至保留双读、投影与签发兼容的修复版：沿用原 T，不重冻名单，新键计数只记不挡。验证已收敛与未清理的凭据用各自原 token 仍可用，过 T 输入旧键仍 422，按原名单复核。不要恢复数据库快照回退手工撤权。

### 运行配置由管理员手动交付

镜像构建和 Compose 部署都不依赖 R-Nacos。管理员通过现有受保护的管理入口，将后端和前端环境文件分别交付到 `PMO_BACKEND_ENV` 和 `PMO_FRONTEND_ENV` 指向的位置。`deploy.env.example` 只填镜像引用和路径，不放任何运行凭据。生产环境文件不进入 Git、Actions、构建上下文或镜像。旧的 R-Nacos 部署完成标记不再读取或写入。

## 配置、密钥与磁盘

1. 将 `infra/release/deploy.env.example` 复制为部署目录中的 `deploy.env`，填写两个**已验证且不可变**的镜像引用（推荐 `registry/path@sha256:…`）。记录成对的前后端 Git SHA、镜像 digest、配置版本和备份位置。正常应用不需要访问镜像仓库的凭据。
2. `PMO_BACKEND_ENV` 是主机上的受限文件（部署用户可读、0600），不是构建参数。从当前受保护的配置源（原生部署为 `/etc/pmo_backend/env`）交付 `KEY=value`，无 `export`、引号或 shell 展开；美元符号按字面保留。保留 `DATABASE_URL`、`SECRET_KEY_BASE`、`RINTO_TOKEN`；如果原来设置了 `RINTO_WEBHOOK_SECRET_KEY_BASE`，沿用原值。保持 PHX_HOST 为 API/MCP 域名、BROWSER_ORIGINS 为允许的浏览器 origin。设置 `RINTO_FRONTEND_ORIGIN` 为公开的 HTTPS 前端 origin，供[稳定资源链接](../../deploy/stable-references.md)使用。核对原有 AI、Multica、webhook 与连接池等配置，见 `config/runtime.exs`、`deploy/nacos-config.example.env`。不要打印 `docker compose config` 渲染结果、容器 env 或将其附在工单中；Docker 管理员可以读取容器凭据。
3. `DATABASE_URL` 必须**从容器内可达**，不能沿用指向容器自身的 `localhost`；检查 DNS、TLS、pg_hba 和角色权限。数据库须预先存在并能使用所需扩展。在后端 env 设置 `RINTO_S3_ENDPOINT`（支持 path-style 的 HTTP(S) 服务地址，不含桶名）、`RINTO_S3_REGION`、`RINTO_S3_BUCKET`、`RINTO_S3_ACCESS_KEY_ID`、`RINTO_S3_SECRET_ACCESS_KEY`。预建私有桶，仅授权后端对 `attachments/*` 读、写和删除。切换不迁移旧附件，也不会自动清空历史记录或文件。MCP 签发地址在生产环境必须是 HTTPS，未设置 `RINTO_S3_DOWNLOAD_ENDPOINT` 时回退到内部端点。内部端点使用 HTTP 或客户端无法访问时，须另配客户端可访问的同桶 path-style HTTPS 下载地址；代理须保留签名请求的 Host、路径及查询串。代理不得缓存 MCP 下载换链响应或记录签名查询串。
4. 新部署不挂载飞书密钥。若库里已有旧 bot 或扫码会话，在常规数据库准备后、启动应用前，执行[飞书凭据离线转换及验证](../../deploy/notify-relay.md#已有飞书凭据升级与回退-rinto-75)。原密钥只在一次性命令中挂载，留存受限备份。镜像已带 Node 和锁定的监听器 SDK。开放可信入口前确认外部不能访问通知路径。
5. 从 `infra/release/frontend.env.example` 单独准备 `frontend.env`（部署用户可读、0600）。和后端一样，使用 raw `KEY=value`：不加 `export`、引号或 shell 展开。`web` **只读取这一份 env**。使用支持新契约的前端镜像（RINTO-76 或更新）：镜像启动时按白名单生成浏览器读取的 `/config.json`，不手写或挂载 JS/JSON。只设置实际需要的 `RESOURCE_LINK_ALLOWED_HOSTS`（逗号分隔的 hostname）和已提供给受信浏览器的 `API_TOKEN`（如无需鉴权则留空）；API `/api/v1` 和 WebSocket `/socket` 默认同源。JSON 对原入口的访问者可见，不能放私密后端 env 或任何数据库、Multica、AI、通知凭据。迁移时仅从经核对的旧浏览器配置保留原允许域名及现有浏览器令牌；若旧站需要跨源地址或不能保持同一访问边界，先停止切换，不放宽入口权限。

只修改 `frontend.env` 时，用上文的 `dc` **重建 `web`**，不重建镜像或其他服务；`restart` 不会重新注入 env：

```bash
dc config -q &&
  dc up -d --no-deps --pull never --force-recreate --wait --wait-timeout 120 web
```

随后从原受限入口刷新页面，核对新配置和鉴权，不把 `/config.json` 正文打印到日志。修改后端 env 则按后端更新流程重建 `api`，也不是 `restart`。

### 需求关联 Multica issue

可在 `PMO_BACKEND_ENV` 设置 `RINTO_MULTICA_WEB_ORIGIN=https://multica.example.com`，使用浏览器可访问的 HTTP(S) origin，不带路径、凭据、查询参数或片段。不要用聊天 API 的 `RINTO_MULTICA_CHAT_ORIGIN` 代替，也不要在前端配置域名或设置全局工作区。未配置时详情只返回绑定的 issue UUID，链接为 `null`。

同一需求可登记不同 Multica 工作区的 issue，每条绑定保存自己的 `workspace_slug`。同一套 Multica 更换网页域名时，只更新后端 env 并按后端更新流程重建 `api`；刷新需求详情即可取新链接，无需重绑、迁移数据或重建前端。首次上线先运行后端迁移并部署后端，再发布前端；用有权访问的浏览器核对链接是否打开对应 issue 详情。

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
     bash deploy/validate_env.sh /etc/pmo-compose/backend.env \
       DATABASE_URL SECRET_KEY_BASE RINTO_TOKEN RINTO_FRONTEND_ORIGIN \
       RINTO_S3_ENDPOINT RINTO_S3_REGION RINTO_S3_BUCKET RINTO_S3_ACCESS_KEY_ID RINTO_S3_SECRET_ACCESS_KEY &&
     dc run --rm --no-deps -T api sh -s < infra/release/prepare-db.sh
   ```

   确认上述命令成功。若存在旧飞书凭据，在这里完成前述一次性离线转换，验证后再继续。

   ```bash
   dc up -d --pull never --wait --wait-timeout 600 &&
     dc ps
   ```

   **任一步失败即停，不执行下一步或开放流量**。等待超时按上文的更新与回退流程排查。准备命令只运行一次，依次执行 release 的迁移、默认用户/项目及提示词初始化，不随容器每次启动执行。`api` 健康检查用配置的 token 读取 `/api/v1/actors/me`，会发现数据库、缺失用户及鉴权故障；`web` 检查首页及镜像生成的 `/config.json` 可读。
4. 在受限入口配置前置代理：前端域名 → `127.0.0.1:${PMO_WEB_PORT}`；原 API 域名（**包括 `/mcp`**）→ `127.0.0.1:${PMO_API_PORT}`，保留正确 Host。代理必须覆盖不可信转发头并传递真实协议、允许 WebSocket Upgrade。MCP 图片原图上限为 20,000,000 字节；前置代理仍需允许 `POST /mcp` JSON 至少 30,000,000 字节（Nginx 的 `client_max_body_size` 接受十进制字节值）。聊天图片通过鉴权申请直接 PUT 到私有存储，不走 API 代理传文件；无需为已移除的 `/api/v1/attachments` 上传设置代理特例。按 [聊天直传说明](../../deploy/multica-chat.md#chat-image-upload-application-rinto-151) 验证存储可达性与 CORS。其他路由保留原限制。若代理不在同一主机，先设计受限的私网监听/ACL，不直接改成公网发布。避免与原 Nginx 端口冲突，不要为切换单个站点停止共享代理。核对 SPA 深链、浏览器配置、鉴权 API、通道握手、MCP、历史数据与附件下载及已启用的集成。确认无误再开放写流量。

## 回退

- **回退到使用 `runtime-config.js` 的旧 Compose 发布**：切换前保留旧模板、旧 `deploy.env`、旧 JS 和对应的已批准镜像 digest；不要删除旧回退文件。回退时在同一个 project 内恢复整套旧模板、配套旧配置（含 `PMO_RUNTIME_CONFIG` 指向的旧 JS）与旧镜像，不能混用新旧模板或只换镜像。若数据库或附件有不兼容变更，先按下方的数据恢复流程处理。
- **未执行数据库准备且未写附件**：停止 Compose（`dc down`，不要带 `-v`），恢复先前代理、原生配置/发布路径和 systemd 服务；确认原生鉴权健康与前端可用后解除维护。
- **已开始迁移、初始化或接受新写入**：不要只换镜像/符号链接，也不要假设失败的部署没有部分迁移。停写并停止所有容器，另存失败现场的数据库与附件。由数据负责人确认切换后新增写入的核对/补录或可接受的损失窗口，再将停写快照恢复到匹配的数据库和附件目录（推荐新目标），恢复同一时期密钥、数据库指向、主机路径、所有者和权限。恢复旧后端 release、前端 `current`、systemd env/unit 及代理路由；确认仅有一组 worker 运行，核对用户、业务记录、样本附件及代理访问后才开放写入。备份不完整或新增写入未决时保持维护状态，不覆盖唯一副本。
