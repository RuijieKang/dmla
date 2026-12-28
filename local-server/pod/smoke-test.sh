#!/usr/bin/env bash
# Pod 镜像冒烟测试（无需 GPU）：SSH 登录、经隧道执行代码、确认 3001 不对外监听
# 用法: smoke-test.sh <镜像>
set -euo pipefail

IMAGE=$1
NAME=dmla-pod-smoke-$$
WORK=$(mktemp -d)
TUNNEL_PID=""

cleanup() {
  status=$?
  [ "$status" -eq 0 ] || docker logs --tail 80 "$NAME" 2>&1 || true
  [ -z "$TUNNEL_PID" ] || kill "$TUNNEL_PID" 2>/dev/null || true
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
  exit "$status"
}
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -f "$WORK/key"
# 挂载空目录到 /data，模拟 RunPod 卷；同时映射 3001 以验证它不可从外部访问
docker run -d --name "$NAME" --tmpfs /data -p 127.0.0.1::22 -p 127.0.0.1::3001 \
  -e SSH_PUBLIC_KEY="$(cat "$WORK/key.pub")" "$IMAGE" >/dev/null
SSH_PORT=$(docker port "$NAME" 22/tcp | head -1 | sed 's/.*://')
RAW_PORT=$(docker port "$NAME" 3001/tcp | head -1 | sed 's/.*://')
SSH=(ssh -i "$WORK/key" -p "$SSH_PORT" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5
     -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

echo "== SSH 登录"
for _ in $(seq 30); do "${SSH[@]}" root@127.0.0.1 true 2>/dev/null && break; sleep 2; done
"${SSH[@]}" root@127.0.0.1 'test "$CUDA_HOME" = /usr/local/cuda && echo OK'

echo "== 等待 local-server 就绪"
LOCAL_PORT=${LOCAL_PORT:-13001}
"${SSH[@]}" -N -o ExitOnForwardFailure=yes -L "$LOCAL_PORT:localhost:3001" root@127.0.0.1 &
TUNNEL_PID=$!
URL=http://127.0.0.1:$LOCAL_PORT/api/sandbox
for _ in $(seq 120); do curl -fsS "$URL/health" >/dev/null 2>&1 && break; sleep 5; done
curl -fsS "$URL/health"; echo

echo "== 执行代码"
RESULT=$(curl -fsS "$URL/run" -H 'Content-Type: application/json' \
  -d '{"timeout":120,"code":"from shared.linear.logistic_regression import LogisticRegression\nprint(\"SMOKE\", 6*7, DATA_DIR)"}')
echo "$RESULT"
grep -q 'SMOKE 42 /data' <<<"$RESULT"

echo "== 3001 不对外监听"
if curl -fsS -m 5 "http://127.0.0.1:$RAW_PORT/api/health" >/dev/null 2>&1; then
  echo "失败: 3001 可绕过 SSH 直接访问"; exit 1
fi
echo "全部通过"
