# DMLA 架构与运行机制指南

**用途**：说明代码从网页的 Run 按钮到 Python/GPU 的完整执行过程，以及 `dmla` 命令、对话模式、模型文件和 RunPod 部署各自的作用。

> 内容依据 2026-12-28 的 `develop` 分支（`6867cbc`）源码整理，未实际运行验证。标注“疑似”的问题尚未复现。

## 目录

1. [整体架构](#一整体架构)
2. [Node 与 Python 的分工](#二node-与-python-的分工)
3. [Docker 模式与 Native 模式](#三docker-模式与-native-模式)
4. [kernel_runner.py 的输入输出](#四kernel_runnerpy-的输入输出)
5. [一次性模式与对话模式](#五一次性模式与对话模式)
6. [PyTorch 与 GPU](#六pytorch-与-gpu)
7. [模型与数据](#七模型与数据)
8. [示例：RAG 实验](#八示例rag-实验)
9. [dmla 命令](#九dmla-命令)
10. [部署到 RunPod](#十部署到-runpod)
11. [已知问题](#十一已知问题)

## 一、整体架构

`local-server` 是一个很薄的 HTTP 外壳：接收代码，启动 Python 执行，再把输出传回浏览器。

```
浏览器 Run / Run on GPU
   │ HTTP：POST /api/sandbox/stream  {code, useGpu, timeout, mode}
   ▼
index.js（Express，默认端口 3001）
   │ 启动时由 DMLA_MODE 决定后端
   ├─ 默认   → routes/sandbox.js → sandbox.js         → 新建 Docker 容器
   └─ native → routes/native.js  → native_executor.js → 启动本机 Python 进程
                                        │
                       两条路径在此汇合：kernel_runner.py
                                        │ Jupyter 协议（jupyter_client）
                                        ▼
                               IPython Kernel（执行用户代码）
```

三个互相独立的选择：

| 选择 | 选项 | 何时决定 |
|------|------|----------|
| Python 在哪里运行 | Docker / Native | 启动服务时 |
| 是否请求 GPU | Run / Run on GPU | 点击按钮时 |
| 执行后是否保留 Kernel | 一次性 / 对话 | 代码块是否标记 `mode=chat` |

另有两种部署形态：

- **阿里云 FC（在线版）**：没有 Node，由 `fc_handler.py` 提供 HTTP 接口并调用 `kernel_runner.py`，执行完一次性返回。
- **Pod 镜像**：Node、Python 和 sshd 在同一镜像中，以 Native 模式运行。

## 二、Node 与 Python 的分工

**Node 负责网站、工具和调度，Python 负责机器学习计算。**

| 部分 | 技术 | 用途 |
|------|------|------|
| `docs/*.md` | Markdown + Python | 教程正文和可运行代码 |
| `docs/.vuepress/` | VuePress、Vue、Vite | 静态网站及 Run 按钮等插件 |
| `local-server/src/*.js` | Express、dockerode | HTTP API，启动容器或进程 |
| `local-server/src/*.py` | jupyter_client | 执行代码、报告进度、检查 CUDA |
| `local-server/shared/` | PyTorch 等 | 从文档提取的可复用类 |
| `packages/cli`、`packages/install` | commander、enquirer | `dmla` 命令和安装向导 |
| `scripts/` | Node | 提取共享类、格式化文档、刷新 CDN |
| `Dockerfile.sandbox*` | Docker | CPU 与 GPU 执行环境 |

两个容易改错的地方：

- **共享类**：修改文档中的代码块，再运行 `npm run extract:shared`，不要直接改 `shared/`。
- **CLI 内的服务端代码**：`packages/cli/src/server/` 是 `local-server/src/` 的构建副本，不要直接修改。

Python 依赖没有 `requirements.txt`，新增时需同步修改 `native_env_check.js` 的 `SOFT_DEPS` 和两个 Dockerfile，见 [image-deps-and-dev.md](image-deps-and-dev.md)。

## 三、Docker 模式与 Native 模式

区别在于 Node 是 Python 的**父进程**，还是 **Docker 的客户端**：

```
Native：Node ──spawn──► python kernel_runner.py
Docker：Node ──Docker API──► Docker Engine ──► 容器内 python kernel_runner.py
```

| 环节 | Native | Docker |
|------|--------|--------|
| 启动 | `spawn()` | `createContainer()` + `start()` |
| 读取输出 | `proc.stdout` / `stderr` | `container.logs({ follow: true })`，需拆 8 字节帧头 |
| 环境变量 | 继承 Node 的全部变量 | 只传入指定的几项 |
| 文件 | 直接使用宿主机路径 | 挂载，如 `~/dmla-data` → `/data` |
| 中止 | `SIGTERM` | 停止并删除容器 |
| 内存限制 | 无 | CPU 容器 4GB，GPU 容器不限 |
| 隔离 | 无 | 每次执行使用独立容器，但可联网、可写 `/data` |

### Docker API 的角色

Docker Engine 自带的 HTTP API 只管理容器和传输字节流，并不了解 Python Kernel：

| dockerode 调用 | Docker API | 用途 |
|----------------|------------|------|
| `createContainer()` | `POST /containers/create` | 代码作为启动参数传入 |
| `container.start()` | `POST /containers/{id}/start` | 开始运行 |
| `container.logs()` | `GET /containers/{id}/logs` | 实时读取输出 |
| `container.wait()` | `POST /containers/{id}/wait` | 等待结束 |
| `container.remove()` | `DELETE /containers/{id}` | 清理 |
| `container.attach()` | `POST /containers/{id}/attach` | 仅对话模式，写入 stdin |

沙箱容器不开放端口，内部也没有 HTTP 服务。

### 安全

服务没有认证，CORS 全开，默认监听所有网卡，且能执行任意代码。只在本机使用时设置 `DMLA_HOST=127.0.0.1`，不要将端口暴露到公网。

## 四、kernel_runner.py 的输入输出

### 输入

```bash
python3 kernel_runner.py --code "print('hi'); 1+1" --timeout 60 --stream
```

| 参数 | 作用 |
|------|------|
| `--code` / `--code-file` | 代码内容或文件（Windows 的 Native 模式使用文件） |
| `--timeout` | 超时秒数 |
| `--stream` | 边执行边输出 |
| `--serve` | 对话模式 |
| `--check-cuda` | 只检查 CUDA |

环境变量 `DMLA_DATA_PATH` 会注入为代码中的 `DATA_DIR`，默认 `/data`。

### 流式输出

每行一个 JSON：

```json
{"type":"stream","name":"stdout","text":"hi\n"}
{"type":"execute_result","data":{"text/plain":"2"},"metadata":{},"execution_count":2}
{"type":"result","success":true,"outputs":[],"executionTime":1.234}
```

| `type` | 含义 | 关键字段 |
|--------|------|----------|
| `stream` | `print()` 或 stderr | `name`、`text` |
| `execute_result` | 最后一个表达式的值 | `data` |
| `display_data` | 图像等 | `data["image/png"]`（base64） |
| `progress` | `ProgressReporter` 进度 | `percent`、`message` |
| `error` | 异常或超时 | `ename`、`evalue`、`traceback` |
| `result` | 执行结束 | `success`、`executionTime` |

- `result.outputs` 汇总图像、表达式结果和错误，不含 `print` 文本。上例为简化省略了内容。
- 用户代码报错时进程仍正常退出，应以 `success` 字段判断成败。
- `status` 消息由 Node 添加，不来自 `kernel_runner.py`。

非流式模式只在结束后输出一个 JSON，其 `outputs` 包含全部消息。

## 五、一次性模式与对话模式

选择依据是**执行完后是否还要继续使用内存中的内容**，与是否使用 PyTorch 无关。

| 任务 | 模式 |
|------|------|
| 普通 Python、画图 | 一次性 |
| 训练模型 | 一次性，结果保存到 `DATA_DIR` |
| 固定输入的推理、评测 | 一次性 |
| 反复向同一个模型提问 | 对话 |

典型流程：一次性模式训练并保存权重，对话模式加载权重并反复提问。

### 实现差异

| | 一次性 | 对话（`--serve`） |
|---|--------|------------------|
| Kernel | 执行完即关闭 | 常驻，直到 stdin 关闭 |
| 代码来源 | 启动参数 | 启动参数 + stdin 中的 JSON 指令 |
| 结束标志 | `result` | 每轮 `result` + `idle` |
| 变量和模型 | 不保留 | 保留 |

### 编写对话代码块

只需提供一次 Python 代码，其中必须定义名为 `chat` 的函数：

````markdown
```python runnable gpuonly mode=chat
model = ...                      # 从 DATA_DIR 加载模型

def chat(user_message, history=None):
    ...
    return response              # 返回字符串
```

<ChatDemo />
````

### 消息流程

```
① 点击 Run on GPU（一次）
   /api/sandbox/stream {mode:"chat"} → 以 --serve 启动 Python
   → chat-manager.cjs 持有 stdin → 收到 idle 后就绪

② 发送消息（多次）
   /api/chat/send {message}
   → 向 stdin 写入 {"action":"execute","code":"print(chat(\"你好\"))"}
   → 累积输出，收到 result 后一次性返回（最多等待 60 秒）
```

限制：全局只有一个会话；不支持并发消息；`history` 不会传入，因此没有多轮记忆。需要记忆时，可在 Python 代码中用全局列表保存。

## 六、PyTorch 与 GPU

`kernel_runner.py` 不处理 PyTorch 逻辑，只把代码交给 Kernel 执行，与 Jupyter Notebook 相同。张量和模型留在 Kernel 进程中，传回的只有文本、图像等输出。

### Run on GPU 的作用

它只让运行环境**能够访问**显卡，是否使用由代码决定：

- **Docker**：使用 GPU 镜像，并在创建容器时添加 GPU 设备，相当于 `--gpus all`。
- **Native**：只检查 CUDA 是否可用。即使点击普通 Run，代码仍能使用 GPU。

PyTorch 默认在 CPU 上计算，需要显式移动模型和数据：

```python
device = "cuda" if torch.cuda.is_available() else "cpu"
model = model.to(device)
x = x.to(device)
```

Docker 模式下的四种组合：

| | 未写 `.to("cuda")` | 写了 `.to("cuda")` |
|---|-------------------|-------------------|
| Run | CPU 计算 | 报错 |
| Run on GPU | CPU 计算，显卡闲置 | GPU 计算 |

NumPy、pandas 始终使用 CPU。vLLM 和 `device_map="auto"` 会自动使用 GPU。这里的 GPU 指 NVIDIA 显卡，Mac 需借助云主机。

## 七、模型与数据

`dmla model`、Node 和 Python 之间的唯一联系是**共享文件夹**：

```
dmla model ──git clone + git lfs pull──► ~/dmla-data/models/...
Node ──挂载目录或传递路径──► kernel_runner.py 注入 DATA_DIR
用户代码 ──from_pretrained(os.path.join(DATA_DIR, "models", ...))──► 内存 / 显存
```

Node 不检查模型是否存在，也不启动模型服务。

| 模型 | `models/` 下的位置 | 用途 |
|------|-------------------|------|
| Qwen3.5-0.8B-Instruct | `llm/qwen3.5-0.8b-instruct` | RAG、Agent、推理实验 |
| BGE-small-zh-v1.5 | `pretrained/bge-small-zh-v1.5` | RAG 检索 |
| MiniMind | `llm/minimind` | 小型语言模型 |
| AlexNet | `alexnet` | 图像分类 |

- 下载需要 Git LFS，否则只得到权重的指针文件。
- 每次 Run 都会重新加载模型，对话模式除外。
- 数据目录由 `~/.dmla/config.json` 指定，默认 `~/dmla-data`。环境变量 `DMLA_DATA_PATH` 只对 Native 模式的服务有效。

目录约定见 [data-directory.md](data-directory.md)。

## 八、示例：RAG 实验

`docs/agent-applications/vector-retrieval-rag/rag-experiment.md` 用对话模式让检索索引和大模型常驻内存。

**启动时执行一次**：文档按标题切块 → 建立 BGE 向量索引和 BM25 索引 → 加载 Qwen → 定义 `chat()`。

**每次提问时执行**：

1. 向量与 BM25 各取 15 个候选，用 RRF 融合，保留 5 个。
2. 拼接上下文，总长约限 3000 字符。
3. 构造要求标注来源的提示词。
4. Qwen 生成最多 512 个 token。
5. 附上来源列表。

运行前需准备知识库文档以及 BGE、Qwen 模型。对话代码块会自行重建索引，不必先运行前面的阶段。

## 九、dmla 命令

`dmla` 是 npm 包 `@icyfenix-dmla/cli` 提供的一个命令行工具，只管理 Node 服务和镜像。沙箱容器由服务在每次执行时创建和删除。

| 命令 | 作用 |
|------|------|
| `start` | 后台启动服务，并等待健康检查通过 |
| `start --sync` | 在当前终端运行，直接显示日志 |
| `start --native` | 以 Native 模式启动 |
| `start --dev` | 将本地 Python 文件挂载进容器 |
| `stop` | 调用 `/api/shutdown`，失败时强制结束进程 |
| `status` / `doctor` | 查看状态 / 诊断环境 |
| `images` | 拉取 Docker 镜像 |
| `data` / `model` | 管理数据集 / 模型 |
| `update` | 更新 CLI，不更新镜像 |

### 何时需要

| 场景 | 是否需要 |
|------|----------|
| 没有源码，在自己电脑上运行 | 需要 |
| 下载教程模型和数据集 | 推荐 |
| 有源码，在本机开发 | 不需要 |
| 部署到 RunPod | 不需要 |

### 从源码启动

```bash
npm run server                       # Docker 模式
DMLA_MODE=native npm run server      # Native 模式
DMLA_HOST=127.0.0.1 npm run server   # 只监听本机
npm run local                        # 同时启动文档站和服务
```

从 npm 安装的 `dmla` 是上游版本，不含本 fork 的改动。要用它运行本仓库代码：

```bash
npm install
npm run build --prefix packages/cli
npm link ./packages/cli
```

## 十、部署到 RunPod

```
本机浏览器 → localhost:3001 ══ SSH 隧道 ══► Pod：local-server (Native) → Python → GPU
```

1. **发布镜像**：配置 Docker Hub 后运行工作流。必须指定 `develop`，`main` 上仍是旧工作流。
   ```bash
   gh workflow run publish-docker.yml -R RuijieKang/dmla --ref develop
   ```
2. **创建 Pod**：使用 `<用户名>/dmla-pod:gpu-<版本>`，启动命令留空，暴露 TCP 22，卷挂载到 `/data`，设置 `SSH_PUBLIC_KEY`；选择 CUDA 13.0 或更高（驱动 580 或更高）的机器。
3. **建立隧道并检查**：
   ```bash
   ssh -N -L 3001:localhost:3001 root@<POD_IP> -p <SSH_PORT> -i ~/.ssh/id_ed25519
   curl -s http://localhost:3001/api/sandbox/health   # 期望包含 "gpu":true
   ```
4. **连接网站**：运行 `npm run dev`，在站点设置中将自定义沙箱设为 `http://localhost:3001`。

完整步骤见 [runpod-pod-image.md](runpod-pod-image.md)。

### 为什么不需要 dmla

RunPod 负责拉取镜像，`pod/start.sh` 负责启动服务并在退出后重启，数据目录固定为 `/data`。Pod 本身就是容器，内部无法使用 Docker 模式。

模型仍需自行下载。可在 Pod 中临时安装 `dmla`，并先指定数据目录：

```bash
apt-get update && apt-get install -y git git-lfs
npm install -g @icyfenix-dmla/cli
mkdir -p ~/.dmla && echo '{"dataVolumePath":"/data"}' > ~/.dmla/config.json
dmla model
```

不要在 Pod 中运行 `dmla start`，3001 端口已被占用。

用完后应 Terminate；仅 Stop 仍可能产生存储费用。Terminate 会删除 Volume disk，长期保留数据需使用 Network volume。

## 十一、已知问题

### 服务与执行

| 问题 | 影响 | 建议 |
|------|------|------|
| `/api/shutdown` 不清理正在运行的任务 | `dmla stop` 后可能残留容器 | 退出前执行与 SIGTERM 相同的清理 |
| 服务端不监听客户端断开 | 关闭网页后任务继续运行 | 主动点击停止，或监听断开事件 |
| 对话任务启动后被移出活跃列表（疑似） | `/abort` 可能停不掉对话，显存持续占用 | 对话结束后再移出 |
| 对话超时后未中断 Kernel（疑似） | 迟到的输出可能混入下一条回复 | 中断 Kernel，并按 `parent_header.msg_id` 过滤 |
| Native 模式继承全部环境变量 | 用户代码可读取 API key 等 | 只传递必要变量 |

### dmla CLI

| 问题 | 影响 |
|------|------|
| 开发路径少一级 `../` | 总是运行构建副本，`--dev` 也受影响；修改源码后须重新构建 |
| 构建副本已过期 | 缺少 `DMLA_HOST` 支持和 `jsonschema` 依赖 |
| `--gpu` 不决定执行方式 | 服务端不读取 `USE_GPU`，由网页按钮决定 |
| `--shm-size` 无效 | 参数未作用于容器 |
| 提示中的 `dmla install` 不存在 | 应使用 `dmla images` |

### 文档与实验

| 问题 | 影响 |
|------|------|
| MiniMind 下载到 `models/llm/minimind`，训练实验使用 `models/minimind/` | 下载的权重不会被自动使用 |
| RAG 每次都会重建索引 | “复用”分支不会生效，启动较慢 |
| RAG 的 `chunk_id` 只含文件名 | 同名文件的内容块可能混淆 |
| RAG 来源列表包含被截断的内容 | 列出的来源未必提供给了模型 |
| `runpod-manual-deployment.md` 称默认分支为 `develop` | 默认分支已改为 `main`，该模板将拉取 `main` |
