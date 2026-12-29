# 常用命令清单

> English: [commands.md](commands.md)

以下均是可直接 `M-x` 调用的入口命令（`org-capture` 为 Org 原生命令）。

> 视图内的局部操作（刷新、导航、标记、编辑、退出等）仅在已打开的对应视图上下文中生效；使用 Emacs 命令补全过滤时，局部命令只会出现在适用的视图中。

| 分组 | 命令 | 效果 |
| --- | --- | --- |
| 记录与整理 | `org-capture` | Org 原生记录；配合 `:supertag t` 自动补 ID（见 [初始配置](setup_cn.md)） |
| 记录与整理 | `supertag-menu` | 按「记录 / 整理 / 查找 / 维护」分组的命令总入口 |
| 记录与整理 | `supertag-add-tag` / `supertag-remove-tag-from-node` | 给标题加标签 / 去标签 |
| 记录与整理 | `supertag-schema-edit` / `supertag-fields-fill` | 声明一个标签的字段 / 填写当前笔记还缺的字段（见 [字段](fields_cn.md)） |
| 维护与修复 | `supertag-fields-migrate-preview` / `supertag-fields-migrate-apply` | 预览并将已声明的抽屉属性迁移到正文字段块（见 [字段](fields_cn.md)） |
| 记录与整理 | `supertag-promote` | 将选区或标题按模板升格为独立节点，原处自动留链 |
| 记录与整理 | `supertag-move-node` / `supertag-move-node-and-link` | 跨文件移动节点（后者在原处保留链接） |
| 记录与整理 | `supertag-add-link` / `supertag-find-node` | 插入节点链接 / 按标题查找并跳转 |
| 记录与整理 | `supertag-tag-rename` / `supertag-delete-tag-everywhere` | 全库重命名或删除标签 |
| 查看与回顾 | `supertag-view-node` | 打开节点侧栏（查看未链接提及、相似笔记等） |
| 查看与回顾 | `supertag-view-stream` / `supertag-view-stream-find` | 打开全库时间流 / 条件过滤流（`f` 下钻，`u` 返回） |
| 查看与回顾 | `supertag-view-stream-today` / `supertag-view-stream-day` | 打开今天 / 某一天的流：当天新建的节点，加上当天最后改动过的旧节点（流里按 `.` 今天，`,` 选日期，`[` `]` 前后一天） |
| 查看与回顾 | `supertag-stream-agent-open` | 在任意 Org 文件中直接打开嵌入式代理流 |
| 查看与回顾 | `supertag-discovery` | 随机浏览完整笔记；`s` 搜全库并将引用插回原笔记 |
| 查看与回顾 | `supertag-mention-mode` | 在正文高亮已知概念与别名（只读提示，不改文件） |
| 查询与自动化 | `supertag-add-query-block` / `supertag-view-query` / `supertag-query-describe-syntax` | 插入查询块 / 交互拼查询 / 查看语法速查（见 [查询语法](query_cn.md)） |
| 查询与自动化 | `supertag-automation-insert-template` / `supertag-automation-list-templates` | 按模板创建自动化规则 / 浏览内置模板（见 [自动化规则](automation_cn.md)） |
| 维护 | `supertag-sync-full-rescan` | 全量重扫建库（首次配置后运行） |
| 维护 | `supertag-semantic-rebuild` / `status` / `stop` / `resume` | 相似笔记索引重建、查进度、暂停与恢复（见 [相似笔记](semantic_cn.md)） |
| 维护 | `supertag-migrate-status` / `supertag-migrate-preview` | 查看迁移状态 / 预览旧 fields 写回效果（见 [迁移指南](migration_cn.md)） |
| 维护 | `supertag-git-setup` / `clone` / `sync-mode` / `sync-now` | Git 同步初始化、克隆、自动同步开关与立即同步（见 [同步与多机](sync_cn.md)） |
