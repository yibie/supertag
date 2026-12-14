# Similar Notes (Semantic Search)

> 中文: [semantic_cn.md](semantic_cn.md)

Similar notes is an optional feature, off by default. Connected to a local or cloud embedding service, Node View surfaces notes that are semantically close to the current one.

> **Behavior boundary:** Similar candidates are suggestions only—Supertag never auto-links or modifies your Org files.

## Prerequisites

- `curl` available on your machine
- A running embedding server: Ollama, or any OpenAI-compatible `/v1/embeddings` endpoint (LM Studio, vLLM, llama.cpp, or a hosted API)
- An embedding model ready on that server (default: `bge-m3`)

## Configuration

Set `supertag-semantic-endpoint` to the server root URL; Supertag appends `/api/embed` or `/v1/embeddings` automatically.

### Option 1: Ollama (Default)

```emacs-lisp
(setq supertag-semantic-endpoint "http://localhost:11434"
      supertag-semantic-model "bge-m3")
```

### Option 2: OpenAI-Compatible Endpoint

```emacs-lisp
(setq supertag-semantic-api 'openai
      supertag-semantic-endpoint "http://localhost:1234/v1" ; with or without /v1
      supertag-semantic-model "text-embedding-nomic-embed-text-v1.5"
      ;; Only for endpoints requiring auth; use a function to avoid plaintext keys
      supertag-semantic-api-key
      (lambda () (auth-source-pick-first-password :host "api.example.com")))
```

## Indexing & Control

1. Run `M-x supertag-semantic-rebuild`. Supertag probes the endpoint and model first; only when reachable does it save the enabled state and build embeddings in the background. Once indexed, a **Similar** section appears in Node View.
2. Control commands:
   - `M-x supertag-semantic-status`: Check indexing progress
   - `M-x supertag-semantic-stop`: Pause indexing
   - `M-x supertag-semantic-resume`: Resume indexing

## Tuning & Privacy

- **Similarity threshold**: `supertag-semantic-min-similarity` (default `0.55`) is tuned for `bge-m3`. Different models have different score distributions—adjust the threshold and re-run `supertag-semantic-rebuild` when switching models (for example, unrelated notes under EmbeddingGemma 2 score around `0.74`, so set the floor near `0.82`).
- **Task prefix**: Models requiring an input prefix can be configured via `supertag-semantic-input-format` (e.g., `"task: sentence similarity | query: %s"` for EmbeddingGemma).
- **Privacy boundary**: Each request sends only the heading title, outline path, and the first 1,500 characters of the body. Requests go to localhost by default; review data privacy before pointing the endpoint at a remote or third-party service.
