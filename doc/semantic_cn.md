# 相似笔记（语义检索）

> English: [semantic.md](semantic.md)

相似笔记是可选功能，默认关闭。接入本地或云端嵌入服务后，Node View 会列出与当前笔记语义相近的候选。

> **行为边界**：相似候选仅作提示，不会自动建链，也不会改写你的 Org 文件。

## 前置条件

- 本机可用 `curl`
- 一个运行中的嵌入服务（Ollama，或任意 OpenAI 兼容的 `/v1/embeddings` 服务，如 LM Studio、vLLM、llama.cpp）
- 服务上已拉取或部署好嵌入模型（默认 `bge-m3`）

## 配置

`supertag-semantic-endpoint` 填写根地址，Supertag 会自动拼接 `/api/embed` 或 `/v1/embeddings`。

### 方式一：Ollama（默认）

```emacs-lisp
(setq supertag-semantic-endpoint "http://localhost:11434"
      supertag-semantic-model "bge-m3")
```

### 方式二：OpenAI 兼容服务

```emacs-lisp
(setq supertag-semantic-api 'openai
      supertag-semantic-endpoint "http://localhost:1234/v1" ; 带不带 /v1 均可
      supertag-semantic-model "text-embedding-nomic-embed-text-v1.5"
      ;; 仅需要鉴权的服务设置；建议用函数从 auth-source 读取，避免明文写 key
      supertag-semantic-api-key
      (lambda () (auth-source-pick-first-password :host "api.example.com")))
```

## 建库与控制

1. 运行 `M-x supertag-semantic-rebuild`：探测服务与模型是否可用，通过后在后台为节点建立索引，随后 Node View 即出现「相似」候选（服务不通时不会写入启用状态）。
2. 常用控制命令：
   - `M-x supertag-semantic-status`：查看索引进度
   - `M-x supertag-semantic-stop`：暂停索引
   - `M-x supertag-semantic-resume`：继续索引

## 模型调优与隐私说明

- **相似度阈值**：`supertag-semantic-min-similarity`（默认 `0.55`）针对 `bge-m3` 校准。不同模型的相似度分布不同，更换模型后需相应调整阈值并重新运行 `supertag-semantic-rebuild`（例如 EmbeddingGemma 2 下无关笔记约为 `0.74`，下限建议调至 `0.82` 左右）。
- **任务前缀**：需要任务提示前缀的模型可通过 `supertag-semantic-input-format` 配置（例如 EmbeddingGemma 使用 `"task: sentence similarity | query: %s"`）。
- **隐私边界**：每条笔记仅发送标题、大纲路径和正文前 1500 字符。默认发往本机；改为远程或第三方服务前请确认数据隐私要求。
