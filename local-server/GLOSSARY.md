# Local Server

执行文档中可运行代码块的服务及其运行环境。

## Language

**Local Server**：
接收代码执行请求并返回结果的服务，自身不包含 Python 环境。
_Avoid_: 沙箱、沙箱服务

**沙箱镜像（Sandbox Image）**：
只包含 Python/CUDA 执行环境的镜像，不含任何服务。
_Avoid_: local-server 镜像

**Pod 镜像（Pod Image）**：
同时包含沙箱环境与 Local Server 的一体化镜像，用于无法再启动容器的云 GPU 环境。
_Avoid_: 沙箱镜像、RunPod 镜像

**Docker 模式**：
Local Server 为每次执行启动一个沙箱容器的运行方式，各次执行相互隔离。

**Native 模式**：
Local Server 直接使用所在环境的 Python 执行代码的运行方式，各次执行共享文件系统与 GPU。
_Avoid_: 本地模式
