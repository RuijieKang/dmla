#!/usr/bin/env bash
# Pod 镜像启动脚本：配置 SSH 公钥 -> 启动 sshd -> 以 Native 模式守护 local-server
set -uo pipefail

log() { echo "[pod] $*"; }

# 1. 写入 SSH 公钥。SSH_PUBLIC_KEY 由模板显式设置；PUBLIC_KEY 由 RunPod 注入（不一定存在）
AUTH_KEYS=/root/.ssh/authorized_keys
mkdir -p /root/.ssh && chmod 700 /root/.ssh
touch "$AUTH_KEYS" && chmod 600 "$AUTH_KEYS"
for key in "${SSH_PUBLIC_KEY:-}" "${PUBLIC_KEY:-}"; do
  if [ -n "$key" ] && ! grep -qxF -- "$key" "$AUTH_KEYS"; then
    printf '%s\n' "$key" >> "$AUTH_KEYS"
  fi
done
[ -s "$AUTH_KEYS" ] || log "警告: 未配置 SSH 公钥，请设置环境变量 SSH_PUBLIC_KEY"

# 2. 为当前 Pod 生成主机密钥并启动 sshd
ssh-keygen -A
mkdir -p /run/sshd
/usr/sbin/sshd && log "sshd 已启动"

# 3. 挂载到 /data 的卷会遮住镜像内的目录，需重新创建
mkdir -p "$DMLA_DATA_PATH"/{datasets,models,outputs} "$DMLA_DATA_PATH"/cache/torch_hub

# 4. 预热 PyTorch：local-server 的导入检测限时 10 秒，冷启动可能超时
log "预热 PyTorch..."
python3 -c "import torch; print('[pod] torch', torch.__version__, 'cuda', torch.cuda.is_available())" \
  || log "警告: PyTorch 导入失败"

# 5. 守护 local-server：异常退出后重启，保持 Pod 可登录排查
NODE_PID=""
stop() {
  if [ -n "$NODE_PID" ]; then
    kill -TERM "$NODE_PID" 2>/dev/null
    wait "$NODE_PID" 2>/dev/null
  fi
  exit 0
}
trap stop TERM INT

while true; do
  node /opt/dmla/local-server/src/index.js &
  NODE_PID=$!
  wait "$NODE_PID"
  log "local-server 已退出（代码 $?），5 秒后重启"
  sleep 5
done
