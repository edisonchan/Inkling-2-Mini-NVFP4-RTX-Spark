# Inkling 2 Mini 在 RTX Spark 上——TensorFold 引擎原生构建

[English](README.md) · **简体中文**

作者 **edisonchan** · [仓库](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark)

## 长话短说

在单台 **NVIDIA RTX Spark** 机器（GB10，`sm_121`，128 GB 统一内存）的
**Windows 11 ARM64** 上直接跑 Thinking Machines 的 **Inkling 2 Mini**（26.4B MoE，
激活 3.4B）——不用 Docker，不用 WSL，不用 Linux 容器。[最新
release](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark/releases)
提供**预构建**引擎：下载、解压、双击菜单即可，目标机不需要 Zig、nvcc 或 MSVC；
也可从源码在本机原生编译（`aarch64-windows`）。两条路都对外提供 OpenAI 兼容
API。面向不想为了用这台机器而先装 Linux 的 RTX Spark 用户。

本仓库是 [MiaAI-Lab](https://github.com/MiaAI-Lab)
[`Inkling-2-Mini-DGX-Spark-TensorFold`](https://github.com/MiaAI-Lab/Inkling-2-Mini-DGX-Spark-TensorFold)
Linux 配方的 Windows 11 ARM64 迁移版，以
[`edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark`](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark)
维护。Windows 侧的补丁、脚本与实测数据均为本仓库原创工作；所有上游在下文与
[CREDITS.md](CREDITS.md) 中署名。

## 快速体验

RTX Spark 机器 + Windows 11 ARM64——实测机型为**华硕 ProArt GR1X**——PowerShell
5.1 或 7（系统自带即可）。

**预构建（推荐）。** 从[最新 release](https://github.com/edisonchan/Inkling-2-Mini-NVFP4-RTX-Spark/releases)
下载 `Inkling-2-Mini-NVFP4-RTX-Spark-2026.12.03.zip`，解压到 **Program Files 以外**
的任意位置。zip 内只有一个同名顶层目录 `Inkling-2-Mini-NVFP4-RTX-Spark`；程序写入的
状态、日志和缓存全部放在该目录的 `work\` 下，不往用户文件夹写任何东西。引擎 exe、
CUDA 内核与 JPEG/WebP 解码器都在包里，无需编译。然后：

```
menu.bat          # 双击启动；也可在终端里跑 menu.ps1 / menu.bat <参数>
```

首次部署按菜单顺序：

- **12** —— 下载模型（约 18 GiB 权重 + 约 1 GiB DFlash2，自动检测本地已有文件并
  断点续传；探测 huggingface.co / hf-mirror.com / modelscope.cn 选最快可达源）
- **1** —— 启动

权重里已经带上 vision tower，所以图片输入只需要 **12** 这一步下载。JPEG/WebP
解码器已随包部署在 `dist\native\lib\turbojpeg.dll` 和
`dist\native\lib\webpdecoder.dll`，**预构建的首次运行不需要 10/11**。

**从源码构建。** 克隆本仓库，在前面加工具链步骤：

- **6** —— 检查工具链（Zig 0.17、nvcc、MSVC ARM64、git、curl、python）
- **7** —— 下载各安装包；手动装完后回 6 复查
- **8** —— 构建引擎（打补丁 + zig build，几分钟）
- **10** —— `Download (Vision)`：下载 libjpeg-turbo 3.1.4.1 与 libwebp 1.6.0
  源码包；**11** —— `Build (Vision)`：用 zig cc 编译并部署
  `turbojpeg.dll`、`webpdecoder.dll` 到 `dist\native\lib\`
- **12** —— 模型，**1** —— 启动

两条轨道完全分开：**6/7/8** 是 TensorFold 工具链与引擎，**10/11** 只管 vision
解码器。**10** 只把源码下载到 `.build\codecs\`；**11** 只编译并部署 DLL，不下载。

然后验证：

```powershell
curl.exe http://127.0.0.1:8888/health
# {"status":"ok"}

curl.exe -s http://127.0.0.1:8888/v1/chat/completions -H "Content-Type: application/json" -d '{\"model\":\"Inkling-2-Mini\",\"messages\":[{\"role\":\"user\",\"content\":\"Say OK\"}],\"max_tokens\":8}'
```

目录结构：项目目录除权重外自包含；权重默认放在同级的 `models\` 下（项目在
`D:\llm\Inkling-2-Mini-NVFP4-RTX-Spark` 时即 `D:\llm\models\Inkling-2-Mini`）。release
包里的 `.env.example` 是模板，复制成 `.env` 后可设置 `MODEL_DIR`、`DRAFTER_DIR` 与
`ZIG`（仅源码构建需要）；两个模型路径留空即采用同级目录默认值。可自行选择任意分区
和文件夹；若配置的盘符不存在，脚本会点名要改的设置项，而不是报成下载失败。PNG
输入无需任何解码依赖；JPEG/WebP 在首次请求时加载上面两个 DLL。

### Vision 依赖来源

| 依赖 | 下载（菜单 **10**） | 构建并部署（菜单 **11**） |
|---|---|---|
| libjpeg-turbo 3.1.4.1 | `https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.1.4.1/libjpeg-turbo-3.1.4.1.tar.gz` | `dist\native\lib\turbojpeg.dll` |
| libwebp 1.6.0 | `https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz` | `dist\native\lib\webpdecoder.dll` |

两个源码包都放在 `.build\codecs\`。要在 `.env` 里换镜像，可设置
`VISION_TURBOJPEG_URL` 和 `VISION_WEBP_URL`。预构建包不需要这一步。

## 操作

| 命令 | 作用 |
|---|---|
| `menu.bat` | 交互菜单：启停重启、状态、依赖检查、下载、构建 |
| `menu.bat -Action <动作> [-Force]` | 脚本化执行单个动作；`-Force` 跳过 y/N 确认 |
| `start.ps1 [restart] [flags...]` | 启动（或重启）；额外参数透传给 `tensorfold-native serve` 并生效 |
| `stop.ps1 [-KeepEnv]` | 按 pid 文件停止，并校验进程确属本仓库；`-KeepEnv` 保留会话环境变量 |

动作名：`start`、`stop`、`restart`、`status`、`setup`、`deps-tf`、`download-tf`、
`build-tf`、`deps-vision`、`download-vision`、`build-vision`、`download-model`。

配置放 `.env` 或环境变量，每次运行重新读取（脚本先把本项目拥有的变量名从会话里
清空，别的工程残留的 `MODEL_DIR` 进不来；`TF_KEEP_ENV=1` 关闭此行为）。常用项：
`PORT`（8888）、`CONTEXT`（262144）、`PARALLEL`（4）、`KV_DTYPE`（fp8）、
`DRAFTS`/`DRAFTER`（1 / dflash2）、`VISION`（1）。示例：

```powershell
$env:CONTEXT=131072; .\start.ps1 restart   # 缩短窗口，给并发/缓存留显存
$env:DRAFTS=0;      .\start.ps1 restart    # 不用草稿模型
menu.bat -Action status                    # pid、health、端口
```

注意：同一时刻只跑一个 GPU 负载——第二台服务器会因端口/显存被占用而拒启，不会
崩溃。日志在 `%LOCALAPPDATA%\tensorfold-inkling2\logs`。其他 TensorFold 部署
（同名 exe、不同目录）永远不会被这些脚本停掉。

## 亮点

- **原生而非模拟**：引擎由本机 Zig 0.17 + nvcc（`sm_121`）+ MSVC ARM64 编译。
  Linux 轨道的补丁 0001-0049 原样适用；**0050** 把四个 Linux 专有的 libc 调用换成
  对应的 Win32 API，使引擎能在 `aarch64-windows` 上编译并对外服务；**0051** 重写
  权重加载（reader 池让读盘与 H2D 拷贝重叠）：61.3 秒 → 14.5 秒进入服务。
- **华硕 ProArt GR1X 实测数字**（见"性能"）：1K-128K 提示词 prefill
  5.2K-8.1K tok/s；DFlash2 草稿解码 4 路并发聚合最高 173.9 tok/s（code 单流
  123.9 tok/s）；262,144 token 上下文，fp8 KV 缓存。
- **一个菜单管全程**：工具链、源码、解码器、模型、引擎——每个动作幂等、可续传
  （下载断点续传，构建按摘要命中即跳过），全部有 y/N 确认门槛。
- **视觉 + 结构化输出**：JPEG/WebP/PNG 走原生 `inkling2_vision`；同一棵树编译出
  `tfgrammar.dll` 做语法约束解码。

## 性能

以下所有数字都测自一台**华硕 ProArt GR1X**（NVIDIA RTX Spark，GB10，`sm_121`，Windows 11 ARM64），使用本仓库构建（补丁 `0001`-`0051`）与上游权重
（`thinkingmachines/Inkling-2-Mini`，修订号 `7a67ae23`），2026-12-02/03。集中趋势
一律为算术均值，区间为 min→max。非受控基准。

**模型加载——14.5 秒进入服务**：18.6 GiB 权重经 O_DIRECT 分阶段读入，约
3.9 GiB/s；GPU 上专家打包 981 ms；24 层注意力 2.2 s；外加视觉塔与 DFlash2 草稿
模型。0051 之前这一步是 61.3 秒。

### Prefill（3 轮均值）

| 提示词 token | prefill tok/s | TTFT |
|---:|---:|---:|
| 1,024 | 6,051 | 0.34 s |
| 2,048 | 8,125 | 0.47 s |
| 4,096 | 8,089 | 0.73 s |
| 8,192 | 7,492 | 1.31 s |
| 16,384 | 7,180 | 2.50 s |
| 32,768 | 6,896 | 4.97 s |
| 65,536 | 6,194 | 10.80 s |
| 131,072 | 5,159 | 25.63 s |

### Decode（sparkDash，400 token，`top_k 20`，DFlash2——1-4 路并发的聚合 tok/s）

| 场景 | ×1 | ×2 | ×3 | ×4 |
|---|---|---|---|---|
| Prose · temp 0.7 · 思考开 | 79.4 | 110.9 | 140.9 | 166.7 |
| Code · temp 0 · 思考关 | 123.9 | 161.9 | 163.3 | 173.9 |

## 致谢

- **[MiaAI-Lab](https://github.com/MiaAI-Lab)** —— [`Inkling-2-Mini-DGX-Spark-TensorFold`](https://github.com/MiaAI-Lab/Inkling-2-Mini-DGX-Spark-TensorFold)：本仓库向其 Windows 11 ARM64 迁移所依托的 Linux 容器配方，含补丁 0001-0049（Apache-2.0）。补丁 0050/0051 为本仓库原创工作（0050 基于该配方的 Linux 侧补丁）。
- **[Jürgen Schmied](https://github.com/jschmied)** —— 以 TensorFold PR #4441 贡献的 Inkling 2 Mini CUDA 引擎；[TensorFold](https://github.com/jschmied/TensorFold) 归功于其全体贡献者。
- **knapcio** —— 补丁 0031-0037 与 0042 的思路来源。**plotarmordev** —— PR #6/#7（补丁 0029-0030）。
- **incoai** —— [Inkling-2-Mini-DFlash2](https://huggingface.co/incoai/Inkling-2-Mini-DFlash2) 草稿模型（修订号 `4f9088ea`）。
- **[Thinking Machines](https://thinkingmachines.ai)** —— Inkling 2 Mini 模型。
- 本构建依托的工具链：Zig、NVIDIA CUDA、MSVC、libjpeg-turbo、libwebp、xgrammar。

完整署名见 [CREDITS.md](CREDITS.md)。

## 协议与许可

**Apache-2.0**（[LICENSE](LICENSE)）——本仓库所延伸的 MiaAI-Lab 配方的许可证；
本仓库 Windows 侧的补丁、脚本与文档同样按 Apache-2.0 发布。钉住的 TensorFold
引擎构建随附其自己的许可文件（[NOTICE](NOTICE)）。随包分发的第三方二进制依赖
（libjpeg-turbo、libwebp、xgrammar）保留各自许可，文本见
[licenses/THIRD_PARTY_LICENSES.txt](licenses/THIRD_PARTY_LICENSES.txt)。模型权重不随本仓库分发、也不
在本仓库许可范围内：`thinkingmachines/Inkling-2-Mini` 受 Thinking Machines
[模型条款与可接受使用政策](https://thinkingmachines.ai/model-acceptable-use-policy/)约束，
`incoai/Inkling-2-Mini-DFlash2` 为 Apache-2.0。对外提供服务前请先核对这些条款。
