# GitHub Actions 发布流程

项目使用独立的 npm 和 Docker 发布流程：

| Workflow | 触发条件 | Tag 格式 | 说明 |
|----------|----------|----------|------|
| `auto-tag-npm.yml` | packages/ 目录变更 | `npm-YYYY.M.D-HHMM` | npm 包自动打 Tag |
| `auto-tag.yml` | 仅手动触发（本 fork 已停用自动打 Tag） | `YYYY.M.D-HHMM` | 为镜像打 Tag，需要 `WORKFLOW_TOKEN` |
| `publish-npm.yml` | npm- 开头的 Tag | - | 发布 npm 包 |
| `publish-docker.yml` | 手动触发，或非 npm- 开头的 Tag | - | 构建并发布 Pod 镜像（GPU） |

**镜像仓库**：
- 本 fork：Docker Hub `<DOCKERHUB_NAMESPACE>/dmla-pod`，详见 [runpod-pod-image.md](runpod-pod-image.md)
- 上游：`icyfenix/dmla-sandbox`（Docker Hub）及阿里云 ACR。本 fork 不再推送 ACR，也不再更新阿里云 FC

**Variables 配置**：
- `DOCKERHUB_NAMESPACE`: Docker Hub 用户名或组织名

**Secrets 配置**：
- `NPM_TOKEN`: npm 发布认证
- `DOCKER_USERNAME/DOCKER_PASSWORD`: Docker Hub 认证（`DOCKER_PASSWORD` 使用访问令牌）
- `TENCENT_SECRET_ID/TENCENT_SECRET_KEY`：腾讯云认证信息
