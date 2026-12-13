# SelfMusic 后端

**去中心化的个人音乐服务 —— 服务端**：设备配对 · 多设备状态同步 · 无状态转码代理。

你的音乐文件始终留在自己的 WebDAV / SMB / 本地磁盘上：SelfMusic 客户端（Flutter 四端：Linux / Android / Windows / HarmonyOS NEXT）直连播放源，本服务端只负责让多台设备「对得上」——**不存储、不索引任何音乐**。

## 特性

- **设备配对**：单用户多设备；`PAIRING_TOKEN` 配对，access / refresh token 仅存哈希，设备可管理、可撤销
- **状态同步**：权重 / 收藏 / 歌单 / 播放源 / 断点续播 / 播放偏好 / 媒体库规则 / 界面偏好 / 主题外观跨设备收敛（事件流水 + 幂等去重 + 行级 LWW）
- **转码代理（可选）**：客户端播放源切到「服务端代理」后，由本服务回源（SFTP / SMB）并用内置 ffmpeg 实时转码下发；并发由 `TRANSCODE_MAX_CONCURRENCY` 门控，超限返回 429，客户端自动回落直连
- **无状态**：容器内不落任何持久数据（状态全在 MySQL），可随时重建 / 滚动升级

## 快速开始

> 前置：需自备 MySQL 8 数据库。只需建库建账号，表结构由后端启动时 Flyway 自动创建/升级。

**1. 建库建用户**

```sql
CREATE DATABASE selfmusic CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'selfmusic_user'@'%' IDENTIFIED BY '<数据库密码>';
GRANT ALL PRIVILEGES ON selfmusic.* TO 'selfmusic_user'@'%';
FLUSH PRIVILEGES;
```

> 不需要手工执行建表 SQL；启动容器后 Flyway 会自动执行 `db/migration` 下的迁移。

**2. 启动容器**

```yaml
# docker-compose.yml
services:
  selfmusic-backend:
    image: leeshamiko/selfmusic-backend:latest
    container_name: selfmusic-backend
    ports:
      - "18088:8080"                 # 宿主机端口按需修改
    environment:
      # {xx} 为.env中的变量，推荐使用.env管理
      DB_HOST: ${DB_HOST}
      DB_PORT: ${DB_PORT}
      DB_NAME: ${DB_NAME}
      DB_USERNAME: ${DB_USERNAME}
      DB_PASSWORD: ${DB_PASSWORD}
      # PAIRING_TOKEN: ${PAIRING_TOKEN:-} # 可选；留空则首次启动随机生成，并在启动日志 WARN 打印一次
      CACHE_MAX_MIB: ${CACHE_MAX_MIB:-5120}
      CACHE_SONG_LIMIT: ${CACHE_SONG_LIMIT:-200}
      TRANSCODE_MAX_CONCURRENCY: ${TRANSCODE_MAX_CONCURRENCY:-2}
      TZ: Asia/Shanghai
    restart: unless-stopped
```

```
# .env
# MySQL 连接配置
DB_HOST=localhost
DB_PORT=3306
DB_NAME=selfmusic
DB_USERNAME=user
DB_PASSWORD=password

# 配对密钥（可选，留空则首次启动随机生成；改动后重启生效，仅影响新设备）
PAIRING_TOKEN=

# 服务端缓存建议值（客户端 follow_server 模式的建议来源；单位：MiB / 首数；
# 每次启动覆盖 settings 表，改动后重启生效）
CACHE_MAX_MIB=5120
CACHE_SONG_LIMIT=200

# 无状态转码并发上限（只 env：1-32，默认 2；超限 429 客户端回落直连）
TRANSCODE_MAX_CONCURRENCY=2
```

```bash
docker compose up -d && docker compose logs -f
```

**3. 验证**

```bash
curl http://localhost:18088/api/v1/health
# {"status":"UP","service":"SelfMusic API","timestamp":"..."}
```

**4. 配对客户端**：打开 SelfMusic App → 设置 → 网络 → 服务端 → 配对服务端，填入 `http://<主机地址>:18088` 与配对密钥（显式设置的 `PAIRING_TOKEN`，或首次启动日志中的随机值）。

## 环境变量

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `DB_HOST` | `localhost` | MySQL 地址（**必填**） |
| `DB_PORT` | `3306` | MySQL 端口 |
| `DB_NAME` | `selfmusic` | 数据库名 |
| `DB_USERNAME` | `user` | 数据库用户名 |
| `DB_PASSWORD` | `password` | 数据库密码（**必填**） |
| `PAIRING_TOKEN` | 首启随机生成 | 配对密钥；改动后重启生效，仅影响新配对设备 |
| `CACHE_MAX_MIB` | `5120` | 下发给客户端的缓存容量建议（MiB） |
| `CACHE_SONG_LIMIT` | `200` | 下发给客户端的缓存歌曲数建议 |
| `TRANSCODE_MAX_CONCURRENCY` | `2` | 转码并发上限（1–32），超限 429 |
| `EMBED_MAX_CONCURRENCY` | `1` | 服务端内嵌并发（1–8），超限 429 |
| `EMBED_MAX_MIB` | `1024` | 内嵌单文件上限（MiB） |
| `EMBED_MAX_COVER_MIB` | `8` | 内嵌请求体封面上限（MiB） |
| `EMBED_TMP_DIR` | 系统临时目录 | 内嵌临时目录，容器无卷 |
| `EMBED_JOB_TTL_SECONDS` | `900` | 终态作业保留时间 |
| `ORIGIN_TLS_INSECURE` | `false` | 回源是否信任自签名证书 |
| `TZ` | `Asia/Shanghai` | 建议 `Asia/Shanghai` |

> 构建信息：`/api/v1/meta/server` 的 `version` / `commit` / `builtAt` / `apiLevel` 在镜像构建时生成。`mvn package` 通过 Spring Boot `build-info` 写入版本与构建时间；`APP_COMMIT` 由 `build-backend.sh` 导出为 Docker build arg，`APP_VERSION` / `APP_BUILD_TIME` 可覆盖。`spring-boot:run` 下版本回退 `dev`。

## 接口速览

| 路径 | 认证 | 说明 |
|------|------|------|
| `GET /api/v1/health` | 匿名 | 健康检查 |
| `POST /api/v1/auth/pair` / `/refresh` | 匿名 | 设备配对 / 刷新令牌 |
| `GET /api/v1/meta/server` | Bearer | 版本 / commit / 构建时间 / API 级别、ffmpeg 可用性、转码水位、设备数、源凭据信封能力、服务端内嵌能力 |
| `POST/GET/DELETE /api/v1/embed/jobs` | Bearer | 服务端内嵌作业（默认由客户端设置开启；歌词/封面原地写标签后写回源） |
| 同步 / 歌单 / 设备管理 | Bearer | 完整契约见源码仓库 DEVELOPER.md「API 设计」 |

## 镜像信息

- 镜像（双线，同一镜像同 digest）：
  - Gitea Container Registry：`gitea.shamiko.site/shamiko/selfmusic-backend`（国内 / 自建；需 Gitea ≥ 1.17，容器包设为公开）
  - Docker Hub：`leeshamiko/selfmusic-backend`（https://hub.docker.com/r/leeshamiko/selfmusic-backend，海外）
- 标签：`<产品版本>`、`latest`；与客户端 `frontend/pubspec.yaml` 的核心版本一致，两边 `latest` 与最新版本 tag 必须同 digest
- 架构：`linux/amd64`
- 端口：容器内 `8080`
- 以非 root（UID 1000）运行；镜像已内置 ffmpeg
- 无数据卷：所有状态在 MySQL，容器可随时重建

> Gitea 发布前置：`docker login gitea.shamiko.site`（Personal Access Token，`write:package`）；反向代理放行 `/v2/` 并放大上传 body / 超时；容器包设为公开，客户端才能匿名查询 `/v2/.../tags/list`。发布用 `release-backend.sh.example`，同一本地镜像双推 Gitea 与 Docker Hub。

## 版本号约定与升级

客户端与后端共用同一个产品版本号 `MAJOR.MINOR.PATCH`，唯一版本源是仓库根目录 `VERSION`。发布前运行 `dart tool/version.dart sync` 写入 `frontend/pubspec.yaml`（`X.Y.Z+build`）与 `backend/pom.xml`（`X.Y.Z`）；`check` 用于校验一致性。后端 Docker build context 只有 `backend/`，Dockerfile 看不到根目录 `VERSION`，必须在 `docker compose build` 前 sync（`build-backend.sh` 已做）。两端镜像 tag 与 `latest` 同版本，`release.md` / Release 正文两端共用。

客户端「设置 → 网络 → 服务端 → 服务端版本」会按「镜像源」设置读取 Gitea Container Registry 或 Docker Hub 的 tags 检查最新版本，并给出对应镜像命令。改了根目录 `VERSION` 后，先运行 `dart tool/version.dart sync`（`build-backend.sh` 会自动执行）：

```bash
# 使用 Gitea 镜像（compose 的 backend 需配置 image: gitea.shamiko.site/shamiko/selfmusic-backend:<tag|latest>）
docker compose --env-file .env pull backend
docker compose --env-file .env up -d backend

# 使用 Docker Hub 镜像（compose 的 backend 需配置 image: leeshamiko/selfmusic-backend:<tag|latest>）
docker compose --env-file .env pull backend
docker compose --env-file .env up -d backend

# 从源码构建（本仓库自带的 compose）
git pull
dart tool/version.dart sync
docker compose --env-file .env up -d --build backend
```

> 客户端的「镜像源」在 设置 → 网络 → 服务端 中单独选择 Gitea / Docker Hub，只查所选源，不自动回退；Gitea 包未公开或 `/v2/` 不可达时请切到 Docker Hub。

升级前备份 MySQL；Flyway 启动时自动迁移，只前进不回滚。

## 许可 / 源码

- 许可证：MIT-0（MIT No Attribution）
- 源码与完整文档（部署 / API / 架构 / 客户端）：https://gitea.shamiko.site/shamiko/SelfMusic 或 https://github.com/mangNSXying/SelfMusic
