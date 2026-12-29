# Supertag

> English: [README.md](README.md)

Emacs Org-mode 的轻量知识管理与标签系统：**免打扰记录，按需整理，本地数据库驱动检索与关联**。

> **版本说明**：Supertag V2 从 `v0.1.1` 重新编号（原 `v5.x` / `v6.x` 为上一代产品）。数据库格式独立演进；现有 Org 文件与属性保持原样，不会被删除。

---

## 设计取舍

- **先记再理**：直接用 Org 原生 `org-capture`，记录时不强制分类、不填表。
- **纯文本优先**：`#tag`、链接与 Org 属性均保留在源文件，不锁死格式。
- **本地库加速**：搜索、关联发现与视图由本地数据库驱动，免去全盘扫描。
- **做减法**：V2 移除了高维护成本的 `fields`、专用 capture 与 `table` 视图，改由流视图与原生 Org 属性承接（详见 [迁移指南](doc/migration_cn.md)）。

---

## 核心体验

### 1. 输入：不打断心流

- **沿用原生习惯**：继续用你自己的 `org-capture` 模板；只对带 `:ID:` 属性的标题建节点，普通正文不受干扰。
- **行内即时补全**：输入 `#` 补全或新建标签；输入 `[[` 补全或新建笔记链接，落盘仍是普通 Org 文本。
- **层级标签**：输入 `#emacs/package/elpa` 自动建立 `emacs › package › elpa` 层级；正文只写 `#elpa`，按父标签查询自动涵盖下级。

### 2. 整理：随时按需沉淀

- **事后打标**：`M-x supertag-add-tag` 为标题追加 `#tag`。
- **词句升格**：选中文本或置于标题，执行 `M-x supertag-promote` 按模板新建或复用节点，原处自动替换为链接。
- **发现潜在联系**：
  - `M-x supertag-view-node`（Node View）：为概念节点列出**未链接提及**（支持单处/整篇一键转链或忽略）与可选的**语义相似笔记**。
  - `M-x supertag-mention-mode`：在正文高亮已知概念与别名；只提示，不改写文件。
- **灵活迁移**：`M-x supertag-move-node` 跨文件移动节点（`-and-link` 在原处留链）。

### 3. 回顾：随用随查

不做强制复习排期，需要时直接切入：

- **流视图（Stream）**：`M-x supertag-view-stream` 按时间倒序浏览全库；按 `f` 实时下钻子流（支持关键词、`tag:prj`、`STATUS:todo` 与 S-exp 查询），`u` 返回上级，`A` 切换显示归档节点。`M-x supertag-view-stream-today`（或在流里按 `.`）就是当天的日志：今天新建的，加上今天最后改动过的，不用手写任何链接；`[` `]` 前后翻一天，`,` 选日期。
- **随机漫游（Discovery）**：`M-x supertag-discovery` 随机呈现笔记完整正文；按 `s` 全库搜索，看中的片段直接插回原笔记。

---

## 安装与配置

要求 **Emacs 29.1+**。无需 API key，无需外部数据库，直接读取现有 Org 文件。

### 1. 安装

`TextUI` 仅托管在 GitHub，需先于 Supertag 安装；`ht`（MELPA）与 `corfu`（GNU ELPA）会随包管理器自动安装。

**方式 A：straight.el**

```emacs-lisp
(straight-use-package '(textui :host github :repo "yibie/textui"))
(straight-use-package '(supertag :host github :repo "yibie/supertag"))
```

**方式 B：Emacs 29+ 内置 `package-vc`**

```emacs-lisp
;; 确保 package-archives 已包含 MELPA，然后依次执行：
(package-vc-install "https://github.com/yibie/textui")
(package-vc-install "https://github.com/yibie/supertag")
```

### 2. 基本配置（开箱即用）

指定同步目录后即可加载。`supertag-sync-directories` **必须在 `(require 'supertag)` 之前设置**。

```emacs-lisp
(setq supertag-sync-directories '("~/Documents/notes/")) ; 存放 Org 笔记的目录
(require 'supertag)
(global-corfu-mode 1)                                    ; 启用 # 标签补全（已开启可省略）
```

首次启动后执行两步即可上手：

1. 运行 `M-x supertag-sync-full-rescan` 扫描目录并建立本地索引。
2. 随时用 `M-x supertag-menu` 打开按场景分组的命令菜单。

### 3. 高级配置（按需叠加）

在基本配置基础上，可按习惯开启 `org-capture` 自动建节点、自定义词句升格模板、调整侧栏与自动同步：

```emacs-lisp
;; --- 1. 加载前配置（必须在 require 之前）---
(setq supertag-sync-directories '("~/Documents/notes/" "~/Documents/projects/")
      supertag-org-capture-auto-enable t) ; 允许带 :supertag t 的 capture 模板自动补 ID

(require 'supertag)
(global-corfu-mode 1)

;; --- 2. org-capture 集成模板（可选）---
(with-eval-after-load 'org-capture
  (add-to-list 'org-capture-templates
               '("n" "笔记" entry
                 (file+headline "~/Documents/notes/inbox.org" "Inbox")
                 "* %?\n"
                 :supertag t)
               t))

;; --- 3. 自定义升格模板与快捷命令（可选）---
(setq supertag-creation-templates
      '((:key "concept" :name "Concept"
         :target-file "~/Documents/notes/concepts.org"
         :tags ("concept"))))
;; 宏展开需放在 (require 'supertag) 之后，之后可直接 M-x my/supertag-promote-concept
(supertag-define-promote-command my/supertag-promote-concept "concept")

;; --- 4. 视图与同步偏好（可选）---
(setq supertag-file-id-source 'auto       ; 同时兼容 org-roam / denote / supertag 文件 ID
      supertag-view-node-side 'right      ; Node View 侧栏位置与宽度
      supertag-view-node-side-size 0.33)
```

> 更多专项配置（Git 多机同步、相似笔记、查询块、自动化规则及全部可调参数）见下方文档导航。

### 依赖

**必需依赖**（`Package-Requires` 声明）：

| 依赖 | 版本 | 来源 | 用途 |
| --- | --- | --- | --- |
| Emacs | 29.1+ | — | 运行环境 |
| Org | 9.6+ | Emacs 内置 | 笔记格式 |
| [ht](https://github.com/Wilfred/ht.el) | 2.4+ | MELPA | 数据库哈希表 |
| [TextUI](https://github.com/yibie/textui) | 0.9.0+ | GitHub | 渲染 Discovery 与汇总面板 |
| [Corfu](https://github.com/minad/corfu) | 1.0+ | GNU ELPA | `#` 标签补全（支持显示嵌套路径） |

> `Company` 也可补全标签，但不显示 `a › b` 层级路径。

**可选依赖**（用到对应功能时安装）：

| 功能 | 所需工具 / 包 |
| --- | --- |
| Git 备份与同步 | `git` |
| 相似笔记 | `curl` + Ollama 或 OpenAI 兼容嵌入服务（LM Studio、vLLM、llama.cpp 等） |
| 光标处操作 | [Embark](https://github.com/oantolin/embark)（加载后自动注册动作） |
| AI 命令 | `superchat`（1.x 或 2） |
| 让聊天代理把笔记库当工具用 | `superchat` 2，并在配置里 Supertag 加载之后调用 `(supertag-superchat-enable)`：模型可以查询笔记、读一条笔记、查看标签、列出某天的日志。只读；它读到的内容（标题、正文、文件路径）会不经询问发给你的模型服务商。在流或 Node View 里对一条笔记按 `?`（Org 标题上用 `M-x supertag-superchat-ask`），就在一个新聊天里就这条笔记提问；提示行写明发给哪个模型，不会往笔记里写任何东西 |
| 汇总面板与 Stream 代理 | `superchat` 或 [gptel](https://github.com/karthink/gptel)（见 `supertag-summary-provider`） |

---

## 文档导航

- **入门与参考**
  - [初始配置与 org-capture 集成](doc/setup_cn.md)
  - [常用命令清单](doc/commands_cn.md)
  - [全部自定义配置项](doc/customization_cn.md)
  - [V1 → V2 迁移与包改名指南](doc/migration_cn.md)
- **进阶功能**
  - [Git 备份与多机同步](doc/sync_cn.md)
  - [相似笔记（本地 / 云端语义检索）](doc/semantic_cn.md)
  - [S-exp 查询语法](doc/query_cn.md)
  - [自动化规则与模板](doc/automation_cn.md)
  - [属性提示与补全](doc/properties_cn.md)
  - [未链接提及的行为边界](doc/mentions_cn.md)
- **项目与开发**
  - [开发与测试](test/README.md) · [变更历史](CHANGELOG.org) · [历史设计记录](archive/docs/README.md)
