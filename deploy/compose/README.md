# PMO：从原生服务迁移至 Compose

`compose.yaml` 是前后端共同的部署入口，无源码挂载、开发服务器或构建步骤。`api` 运行 Phoenix release，`web` 运行 Nginx 静态站点并按服务名代理 `/api/` 和 `/socket`。保留已有外部 PostgreSQL（含 pgvector）及附件目录，不把数据库搬进新卷。两个 origin 默认仅发布到宿主机回环；TLS、域名、访问控制仍在可信前置代理。此变更不执行线上切换；现有原生 Actions 保留到 RINTO-58。

## 构建与隔离复验

需要 Linux Docker、Compose ≥2.30（`env_file.format: raw`）、两个匹配版本的 checkout。以下命令从后端仓库根目录运行；前端目录按需调整。

```bash
docker build -t pmo-backend:trial .
docker build -t pmo-frontend:trial ../pmo_frontend
# 需要 bash、openssl、jq 和可使用 Docker 的非 root 用户
deploy/compose/smoke.sh pmo-backend:trial pmo-frontend:trial
```

冒烟使用随机 project、私网、合成凭据、临时附件目录和一次性 pgvector 卷，不发布端口。它执行与发布相同的迁移和初始化，经 web 代理上传 PNG，删除并重建服务及网络，核对原附件 ID 和下载字节；退出仅清理该测试实例。不要将该测试的 DB overlay 或 `down -v` 用于正式部署。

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
   dc pull                     # 生产使用固定镜像；本地演练使用已构建镜像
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
