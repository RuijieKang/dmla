# Pod 镜像：构建、发布与 RunPod 部署

Pod 镜像将沙箱环境、local-server（Native 模式）和 sshd 打包在一起，部署后无需再安装任何内容。它是 `local-server/Dockerfile.sandbox` 的 `pod` 构建目标。

不构建镜像的替代方案见 [runpod-manual-deployment.md](runpod-manual-deployment.md)。

## 一、首次配置 GitHub 与 Docker Hub

1. 在 Docker Hub 创建公开仓库 `dmla-pod`，并生成具有 Read & Write 权限的访问令牌。
2. 在本机执行（命令会提示输入 Secret，不会留在 shell 历史中）：

```bash
gh variable set DOCKERHUB_NAMESPACE -R RuijieKang/dmla --body "<Docker Hub 用户名>"
gh secret set DOCKER_USERNAME -R RuijieKang/dmla
gh secret set DOCKER_PASSWORD -R RuijieKang/dmla   # 填访问令牌，不要用账号密码
```

## 二、构建与发布

工作流 `publish-docker.yml` 支持两种触发方式：

```bash
# 手动触发，版本号为“日期-提交哈希”
gh workflow run publish-docker.yml -R RuijieKang/dmla --ref develop

# 推送 Tag 触发，版本号为 Tag 名（不能以 npm- 开头）
git tag 2026.12.28 && git push origin 2026.12.28
```

镜像通过冒烟测试后才会推送，标签如下：

| 标签 | 说明 |
|------|------|
| `<用户名>/dmla-pod:gpu-<版本>` | 固定版本，RunPod 模板应使用此标签 |
| `<用户名>/dmla-pod:gpu` | 最近一次构建，会变化 |

GitHub 的构建机没有 GPU，冒烟测试只覆盖 SSH、代码执行和端口隔离，**GPU 功能需在 RunPod 上验证**。

## 三、RunPod 模板

| 配置项 | 值 |
|--------|-----|
| Container image | `<用户名>/dmla-pod:gpu-<版本>` |
| Container start command | **留空** |
| Container disk | 50 GB |
| Volume mount path | `/data` |
| Expose HTTP ports | 留空 |
| Expose TCP ports | `22` |
| 环境变量 `SSH_PUBLIC_KEY` | `~/.ssh/id_ed25519.pub` 的整行内容 |

部署时选择 CUDA 13.0 或更高（驱动 580 或更高）的机器，然后在本机建立隧道：

```bash
ssh -N -L 3001:localhost:3001 root@<POD_IP> -p <SSH_PORT> -i ~/.ssh/id_ed25519
curl -s http://localhost:3001/api/sandbox/health   # 期望包含 "gpu":true
```

local-server 无认证，因此在镜像中只监听 `127.0.0.1`，即使误将 3001 暴露也无法从外部访问。

日志在 RunPod 的 Container Logs 中查看。修改代码后需重启服务时，在 Pod 中执行 `curl -X POST http://localhost:3001/api/shutdown`，服务会在约 5 秒后自动重启。

## 四、本地构建与测试

需要 x86_64 环境及约 60 GB 可用磁盘：

```bash
npm run build:pod:gpu
bash local-server/pod/smoke-test.sh dmla-pod:gpu
```
