<p align="center"><b>简体中文</b> · <a href="README.en.md">English</a></p>

<p align="center">
  <img src="cover.png" alt="DSH4Pixel11 封面：桌面小组件的像素图" width="360">
</p>

# DSH4Pixel11

**为 Pixel 11 深度定制的 DeepSeek Harness 手机客户端。**

基于开源项目 [dsh-go](https://github.com/ccch1mneyyy/dsh-Go) 改写，做了大量删减，只保留这块手机上真正用得上的能力。

> 个人自用改版，非官方发布；只针对 Pixel 11（Android）适配，其他机型不保证。本仓库已做脱敏：不含签名材料、密钥、个人数据；代码里的默认远程服务器地址已换成示例地址（`192.0.2.10`）。

## 亮点

### 1. 基于开源 dsh-go 改写，做了内容精简

- 底层仍是 dsh-go 的架构与 DSH 引擎：内嵌 **DSH 0.3.0-rc.5** 运行时（arm64 / PRoot）、运行时补丁 177 条；
- 删掉了用不上的功能：**伙伴/伙伴小屋、语音通话、Office→PDF 转换、旧版定时任务协议、云端语音识别**（DeepSeek 云端 / 其他云端服务）等；
- 界面收敛成三个底部标签：**任务 / 对话 / 设置**；
- 语音输入只走本机：系统识别或下载的流式语音模型（中英文），不再有云端识别选项；
- 固定一套依赖组合（sherpa-onnx 2.0.4 + onnxruntime 1.28），只为这一台手机负责，不做多机型适配。

### 2. 完美接入 Pixel 11 本地 Gemini Nano

- 新对话顶部的模型选择里可选 **Gemini Nano 4 Fast（本机）** 和 **Gemini Nano 4 Full（本机 · Preview TPU）**（后者需先在 AI Core 里下载对应的完整模型），走 Pixel 的 AICore / Gemini Nano，**不联网也能对话和执行**；
- 端上能力：图片描述、摘要、校对、改写、自由提示词；设置里可看状态、按需下载；
- 本地模型也能直接建定时任务（修掉了字面 `\n` 导致 rrule 校验失败的问题）。

### 3. 定制任务功能

- 底部 **「任务」标签页**：查看/管理已设定的定时任务 —— 下次运行时间、关联对话与指令、编辑、**立即运行**、运行记录、删除；
- 在对话里直接用自然语言建任务（rrule），例如「每天早上 9 点提醒我喝水」，助手会调 `schedule_create` 创建，任务页立刻可见；
- 接通 DSH 0.3.0 的 `schedule/edit`（更新/删除）、`schedule/run`（立即运行）、`schedule/history`（运行记录）、`schedule/catalog`。

### 4. 私有数据采集与选择性使用记忆库

- **本地采集（今日）**：健康、通知、行程（短信里的航班/火车/酒店）、使用情况 → 汇总成「今日」面板；数据留在手机上；
- **记忆候选 → 确认 → 记忆库**：从已落库的数据信号里提炼带证据的候选（`signal → 候选 → 待确认队列 → 你点头 → 正式记忆`）：
  - 只在**你确认**后才写入正式记忆；
  - 一天最多问 1 条；没有证据不问；30 天未确认自动丢弃；
- **选择性使用**：只有确认进记忆库的条目才会被模型使用（记忆 MCP），可以逐条管理、删除。

## 语音输入

点输入框右侧的麦克风：

- **语音模型**：用下载的流式 zipformer 模型（约 198 MB，中英文，实时字幕同款）识别，边说边在输入框**逐字出字**，停 1 秒**自动结束**，最终文字也来自它；模型在本机 App 内，连远端主机也能用；
- **实时字幕**：同一个流式模型边说边在输入框**逐字出字**，说完停 1 秒**自动结束**；
- 识别方式只有 **自动 / 系统 / 语音模型**（没有云端识别，音频不会发给云端）。

## 构建

仓库只保留功能实现：`app/`（Flutter App + Android 工程）、`packages/`（`dsh_client` / `dsh_remote` / `dartssh2`）、`runtime/`（DSH 运行时补丁、bridge、锁文件等）。APK 用 Flutter 构建（`cd app && flutter build apk --debug --flavor arm64 --target-platform android-arm64 --no-pub`）；DSH 运行时由 `runtime/build-runtime.sh` 重建（产物很大，不入库）。本仓库不含签名材料、构建产物、测试、文档站与脚本。

## 许可证

[AGPL-3.0](LICENSE)，与上游 dsh-go 一致。改动后的完整源码即本仓库；上游项目：[ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go)。
