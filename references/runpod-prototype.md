# RunPod 原型验证指南

**目标**：不构建新镜像，用现成的 `icyfenix/dmla-sandbox:gpu` 验证 local-server 能以 Native 模式在 RunPod Pod 中运行，并让本机文档站的 Run on GPU 按钮使用它。

```
本机浏览器 ──> localhost:3001 ══ SSH 隧道 ══> Pod:3001 local-server (native)
                                                └── python3 kernel ──> GPU
```

该镜像只有 Python/CUDA 环境，没有任何监听端口的服务，因此需要手工补上 sshd、Node 和 local-server。

> **安全**：local-server 无认证，且可执行任意代码。**不要**在 RunPod 中暴露 3001 端口，只通过 SSH 隧道访问。隧道还可避开 RunPod HTTP 代理的 100 秒连接上限。

## 1. 准备 SSH 公钥

在本机执行，复制输出的公钥，下一步会写入启动命令：

```bash
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519
cat ~/.ssh/id_ed25519.pub
```

## 2. 创建 Pod

控制台字段名称可能略有差异：

| 配置项 | 值 |
|--------|-----|
| Container image | `icyfenix/dmla-sandbox:gpu` |
| GPU | RTX 3090 / 4090 / A5000 等，单卡即可 |
| CUDA 版本 | 若有筛选项，选 13.0 或更高 |
| Container disk | 50 GB |
| Volume disk | 0（原型无需持久化） |
| Expose HTTP ports | 留空 |
| Expose TCP ports | `22` |

Container start command（镜像默认命令执行完检查就退出，必须覆盖）。将命令中的 `<你的公钥>` 替换为第 1 步输出的整行内容（以 `ssh-ed25519` 开头），保留两侧双引号。不要依赖 RunPod 的 `$PUBLIC_KEY` 变量：实测使用本镜像时公钥未能写入容器。

```bash
bash -c 'sed -i "s|http://mirrors.aliyun.com|http://archive.ubuntu.com|g" /etc/apt/sources.list; apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server git ca-certificates; mkdir -p ~/.ssh; chmod 700 ~/.ssh; echo "<你的公钥>" >> ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; service ssh start; sleep infinity'
```

首次启动需拉取约 11 GB（压缩后）的镜像。

## 3. 登录并检查 GPU

从 Connect 面板复制 **SSH over exposed TCP** 命令（不要用 `ssh.runpod.io` 那条）：

```bash
ssh root@<POD_IP> -p <SSH_PORT> -i ~/.ssh/id_ed25519
```

**若提示输入 root 密码**：容器没有 root 密码，出现该提示说明公钥未被接受，通常是启动命令中的公钥未替换或不完整。打开 Pod 的 Web Terminal，写入本机公钥（第 1 步 `cat` 的输出），然后重新登录：

```bash
mkdir -p ~/.ssh && chmod 700 ~/.ssh
echo "ssh-ed25519 AAAA...你的公钥..." >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

不要改为设置 root 密码：SSH 端口位于公网 IP，容易遭到暴力破解。

登录后，在 Pod 中执行：

```bash
nvidia-smi
time python3 -c "import torch; print(torch.__version__, torch.version.cuda, torch.cuda.is_available())"
```

**通过标准**：最后一项为 `True`。若为 `False`，多半是宿主机驱动过旧（CUDA 13 需要 580 或更高），请换一台机器，不必继续。

这一步也是预热：local-server 启动时导入 PyTorch 的限时为 10 秒，冷启动可能超时。

## 4. 安装 Node 和 local-server

在 Pod 中执行：

```bash
cat > /root/setup.sh <<'EOF'
set -euo pipefail
# 安装 Node 22（Ubuntu 22.04 自带版本过旧），并校验 SHA256
cd /tmp
BASE=https://nodejs.org/dist/latest-v22.x
curl -fsSL $BASE/SHASUMS256.txt | grep 'linux-x64.tar.gz$' > node.sha
TARBALL=$(awk '{print $2}' node.sha)
curl -fsSLO "$BASE/$TARBALL"
sha256sum -c node.sha
tar -xzf "$TARBALL" -C /usr/local --strip-components=1

# 只检出 local-server 目录
rm -rf /opt/dmla
git clone --depth 1 --filter=blob:none --sparse https://github.com/RuijieKang/dmla.git /opt/dmla
cd /opt/dmla
git sparse-checkout set local-server
cd local-server
# lock 文件与 package.json 不同步，不能用 npm ci；chalk 未在 package.json 中声明，需补装
npm install --no-save --omit=dev chalk@5
EOF
bash /root/setup.sh && node -v
```

## 5. 启动 local-server

SSH 会话不会继承镜像的 `ENV`，因此要显式设置：

```bash
cat > /root/start.sh <<'EOF'
export DMLA_MODE=native PORT=3001 DMLA_DATA_PATH=/data
export CUDA_HOME=/usr/local/cuda
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}
export TORCH_HOME=/data/cache/torch_hub
cd /opt/dmla/local-server
exec node src/index.js
EOF
nohup bash /root/start.sh > /root/server.log 2>&1 &
tail -f /root/server.log
```

看到 `Server started successfully` 后按 Ctrl+C 退出 `tail`，服务会继续运行。启动前会逐个检查依赖包，可能需要几分钟；期间出现“安装 xxx”属正常现象，已有的包会很快跳过。

确认日志中 GPU 为 `available`。

## 6. 建立隧道

在**本机**新开终端并保持运行。先停掉本机的 local-server，避免占用 3001 端口：

```bash
ssh -N -L 3001:localhost:3001 root@<POD_IP> -p <SSH_PORT> -i ~/.ssh/id_ed25519
```

## 7. 验证

在本机执行：

```bash
# 健康检查：期望 "gpu":true
curl -s http://localhost:3001/api/sandbox/health

# GPU 计算与共享模块：期望 success 为 true，输出含 cuda:0 和 OK
curl -s http://localhost:3001/api/sandbox/run \
  -H 'Content-Type: application/json' \
  -d '{"useGpu":true,"timeout":120,"code":"import torch\nfrom shared.linear.logistic_regression import LogisticRegression\nx=torch.rand(2000,2000,device=\"cuda\")\nprint((x@x).device, \"OK\")"}'

# 长任务：超过 100 秒仍应正常返回
curl -sN http://localhost:3001/api/sandbox/stream \
  -H 'Content-Type: application/json' \
  -d '{"useGpu":true,"timeout":300,"code":"import time\nfor i in range(12):\n    print(i, flush=True)\n    time.sleep(10)"}'
```

再验证浏览器：

1. 在仓库根目录运行 `npm run dev`，打开终端中显示的地址。
2. 打开站点设置，在“沙箱服务”中选择“自定义沙箱”，地址填 `http://localhost:3001`，测试连接后保存。
3. 打开任一含可运行代码的页面，点击 Run on GPU。

## 8. 清理

在 RunPod 控制台 **Terminate** Pod。仅 Stop 仍可能产生存储费用，且手工安装的内容会丢失。

## 故障排查

| 现象 | 处理 |
|------|------|
| Pod 反复重启 | 启动命令未生效，检查 Container start command |
| SSH 提示输入 root 密码 | 公钥未写入容器，按第 3 步通过 Web Terminal 补写 |
| SSH 连接被拒绝 | 等待 sshd 安装完成，并确认已暴露 TCP 22 |
| 日志提示“PyTorch 未安装”或 CUDA 不可用，但第 3 步正常 | 导入超时，重新执行第 5 步的启动命令 |
| `EADDRINUSE` | 3001 已被占用：`lsof -ti:3001 -sTCP:LISTEN`（本机）确认进程 |
| 数据集不存在 | 原型未包含数据集，先选不依赖数据集的示例 |

## 验证通过后

将第 4、5 步固化到镜像，并处理以下问题：

- 移除 Dockerfile 中的国内镜像源
- 在 `local-server/package.json` 中声明 `chalk`，并重新生成 lock 文件
- 决定正式的访问控制方式（继续用 SSH 隧道，或增加认证）
- 数据持久化：将卷挂载到 `/data`
