# PMO 后端开发

在宿主机的 Worktree 中用 Mix 运行 Phoenix。Oban 随应用启动，不需要单独的 worker、Sandbox API 或前端容器。

> 本文面向已实现 RINTO-84 的版本。如果当前版本仍由 mise 用 Bash 加载 `.env.dev`，请按该版本的说明准备配置，不要直接套用本文运行数据库任务。

## 工具链和依赖

Erlang 和 Elixir 版本见 [mise.toml](../../mise.toml)，应用配置见 [`.env.example`](../../.env.example)。Mix 需要 Hex 和 Rebar；编译原生依赖还需要 Make 和 C/C++ 工具链。

以下服务可以用 Docker 单独启动。参考部件只声明容器内的服务，不发布宿主端口。供原生应用使用时，按需将端口映射到宿主机回环地址。

- [PostgreSQL](../README.md#postgresql)（`5432`）：开发库和测试库分开，两者都需要 pgvector。迁移会启用 `vector` 扩展；若应用账号权限不足，需预先建库并启用扩展。
- [MinIO](../README.md#minio)（`9000`）：附件联调需要可用的 S3 存储和桶。普通测试使用存储替身，无需启动 MinIO。

## 常用操作

以下是各项操作的入口，不是每次启动都要执行的步骤。伞项目根目录即当前 Worktree 根目录。

| 操作 | 执行目录 | 命令 |
| --- | --- | --- |
| 按锁文件获取依赖 | 伞根 | `mix deps.get --check-locked` |
| 编译 | 伞根 | `mix compile` |
| 建库并迁移 | `apps/rinto_pmo` | `mix ecto.setup` |
| 对已有库执行迁移 | `apps/rinto_pmo` | `mix ecto.migrate` |
| 初始化业务用户 | `apps/rinto_pmo` | `mix rinto.actors.setup_human [--name NAME]` |
| 启动开发服务 | 伞根 | `mix phx.server` 或 `iex -S mix phx.server` |
| 运行测试或完整检查 | 伞根 | `mix test` 或 `mix check` |
| 运行指定测试 | 对应子应用 | `mix test path/to/file_test.exs:行号` |

新库需要先创建 human actor 才能访问业务 API。重复初始化会保留已有身份，不会签发令牌。联调时可通过 `/api/v1/actors/me` 核对当前身份。

测试会先建库和迁移，执行前确认实际目标是测试库。[Phoenix 开发服务](../../config/dev.exs) 默认监听所有 IPv4 网卡，直连端口不经过反向代理的访问控制，仅限受信网络使用。
