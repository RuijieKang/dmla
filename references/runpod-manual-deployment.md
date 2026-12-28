# RunPod 手动部署指南（模板方式）

**用途**：用 RunPod 模板一键启动带 GPU 的 DMLA 沙箱，供本机文档站使用。无需构建镜像：模板使用现成的 `icyfenix/dmla-sandbox:gpu`，由启动命令自动安装 sshd、Node 和 local-server。

```
本机浏览器 ──> localhost:3001 ══ SSH 隧道 ══> Pod:3001 local-server (native)
                                                └── python3 kernel ──> GPU
```

逐步手工安装及原理说明见 [runpod-prototype.md](runpod-prototype.md)。

> **安全**：local-server 无认证，且可执行任意代码。**不要**在 RunPod 中暴露 3001 端口，只通过 SSH 隧道访问。

## 一、首次配置（只做一次）

### 1. 准备 SSH 公钥

在本机执行，复制输出的公钥，下一步会写入启动命令：

```bash
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519
cat ~/.ssh/id_ed25519.pub
```

### 2. 创建模板

在控制台进入 Templates → New Template（字段名称可能略有差异）：

| 配置项 | 值 |
|--------|-----|
| Name | `dmla-gpu` |
| Type | Pod，设为私有 |
| Container image | `icyfenix/dmla-sandbox:gpu` |
| Container disk | 50 GB |
| Volume disk | 50 GB；不需要保留数据时填 0 |
| Volume mount path | `/data` |
| Expose HTTP ports | 留空 |
| Expose TCP ports | `22` |

Container start command：

将命令中的 `<你的公钥>` 替换为第 1 步输出的整行内容（以 `ssh-ed25519` 开头），保留两侧双引号。不要依赖 RunPod 的 `$PUBLIC_KEY` 变量：实测使用本镜像时公钥未能写入容器。

cat ~/.ssh/id_ed25519.pub


```bash
bash -c 'sed -i "s|http://mirrors.aliyun.com|http://archive.ubuntu.com|g" /etc/apt/sources.list; apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server git ca-certificates; mkdir -p ~/.ssh; chmod 700 ~/.ssh; echo "<你的公钥>" >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; service ssh start; ( set -e; curl -fsSL https://nodejs.org/dist/v22.24.0/node-v22.24.0-linux-x64.tar.gz -o /tmp/node.tgz; echo "041b90ba23e6cdf953295aa9eb437e4eba1e161eb492d52b63c1860ae428a463  /tmp/node.tgz" | sha256sum -c; tar -xzf /tmp/node.tgz -C /usr/local --strip-components=1; rm -rf /opt/dmla; git clone --depth 1 --filter=blob:none --sparse https://github.com/RuijieKang/dmla.git /opt/dmla; cd /opt/dmla; git sparse-checkout set local-server; cd local-server; npm install --no-save --omit=dev chalk@5; python3 -c "import torch; print(torch.cuda.is_available())"; export DMLA_MODE=native PORT=3001 DMLA_DATA_PATH=/data; exec node src/index.js ) > /root/server.log 2>&1 & sleep infinity'
```

该命令依次完成：

1. 将 apt 源换回 Ubuntu 官方源，安装并启动 sshd。
2. 安装固定版本的 Node，并校验 SHA256。
3. 拉取 fork 默认分支（`develop`）的最新代码，安装 local-server 依赖。
4. 预热 PyTorch（local-server 的导入检测限时 10 秒，冷启动可能超时）。
5. 以 Native 模式启动 local-server，日志写入 `/root/server.log`。

安装或启动失败时 Pod 仍会保持运行，可登录查看日志。

## 二、日常使用

### 1. 启动 Pod

从 `dmla-gpu` 模板部署，选择单卡 GPU，宿主机 CUDA 版本需为 13.0 或更高（驱动 580 或更高）。新机器首次启动需拉取约 11 GB（压缩后）的镜像。

### 2. 建立隧道

从 Connect 面板的 **SSH over exposed TCP** 获取 IP 和端口（每次部署都会变化），在本机执行并保持运行：

```bash
ssh -N -L 3001:localhost:3001 root@<POD_IP> -p <SSH_PORT> -i ~/.ssh/id_ed25519
```

本机若已有 local-server 占用 3001 端口，需先停止。

### 3. 确认就绪

sshd 会先于 local-server 就绪，因此隧道建立后可能还需等待几分钟：

```bash
curl -s http://localhost:3001/api/sandbox/health
```

返回内容包含 `"gpu":true` 即可使用。

### 4. 连接文档站

1. 在仓库根目录运行 `npm run dev`，打开终端中显示的地址。
2. 在站点设置的“沙箱服务”中选择“自定义沙箱”，地址填 `http://localhost:3001`，测试连接后保存（浏览器会记住，只需设置一次）。
3. 在含可运行代码的页面点击 Run on GPU。

### 5. 用完清理

在控制台 **Terminate** Pod。仅 Stop 仍可能产生存储费用。

## 三、数据保留

| 存储 | Stop 后 | Terminate 后 | 适用场景 |
|------|---------|--------------|----------|
| Container disk | 丢失 | 丢失 | 系统与代码，由启动命令重建 |
| Volume disk（`/data`） | 保留 | 丢失 | 单个 Pod 生命周期内的数据 |
| Network volume（`/data`） | 保留 | 保留 | 跨 Pod 复用数据集与模型 |

Network volume 单独计费，且 Pod 只能部署在该卷所在的数据中心。镜像不含数据集，目录约定见 [data-directory.md](data-directory.md)。

## 四、更新 local-server

启动命令每次都会拉取默认分支 `develop`，因此将改动推送到该分支后，重新部署 Pod 即可生效。

## 五、故障排查

先登录 Pod 查看日志：`tail -n 100 /root/server.log`

| 现象 | 处理 |
|------|------|
| SSH 提示输入 root 密码 | 容器没有 root 密码，说明公钥未写入或不匹配。检查模板启动命令中的公钥是否已替换且完整；当前 Pod 可通过 Web Terminal 将公钥追加到 `~/.ssh/authorized_keys` |
| SSH 连接被拒绝 | 等待 sshd 安装完成，并确认已暴露 TCP 22 |
| Pod 反复重启 | 启动命令未生效，检查是否完整粘贴（含首尾单引号） |
| 隧道提示 `channel ... open failed: connect failed` | local-server 尚未就绪或启动失败，查看日志 |
| 隧道提示 `Address already in use` | 本机 3001 被占用，用 `lsof -ti:3001 -sTCP:LISTEN` 确认进程 |
| health 返回 `"gpu":false` | 用 `nvidia-smi` 检查驱动版本，低于 580 则换一台机器；否则按下方命令重启服务 |
| 日志提示“PyTorch 未安装” | 导入超时，按下方命令重启服务 |

重启 local-server（在 Pod 中执行）。SSH 会话不会继承镜像的 `ENV`，因此需显式设置：

```bash
lsof -v >/dev/null 2>&1 || { apt-get update && apt-get install -y --no-install-recommends lsof; }
lsof -ti:3001 -sTCP:LISTEN | xargs -r kill
export DMLA_MODE=native PORT=3001 DMLA_DATA_PATH=/data
export CUDA_HOME=/usr/local/cuda TORCH_HOME=/data/cache/torch_hub
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
cd /opt/dmla/local-server
nohup node src/index.js > /root/server.log 2>&1 &
```

## 六、局限

- 每次启动都要重新安装，耗时较长，并依赖 GitHub、npm、nodejs.org 和 Ubuntu 源可用。
- 基础镜像使用上游的可变标签 `:gpu`，上游更新后行为可能变化。
- 所有运行共享同一个 Pod 的文件系统和 GPU，没有逐次隔离，仅适合单人使用。

如需更快、更稳定的启动，使用自建的 Pod 镜像，见 [runpod-pod-image.md](runpod-pod-image.md)。
