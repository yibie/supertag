# 字段

> English: [fields.md](fields.md)

字段是紧接在标题和抽屉下面的 `- key :: value` 行：

```org
* 招一个司机 #Task
:PROPERTIES:
:ID:       …
:END:
- when :: <2026-12-17 Thu>
- project :: [[id:…][更换 ERP]]
- kind :: task

正文从这里开始。
```

遇到第一行既不是这种条目、也不是它的子项或空行的内容，字段就结束了。再往下出现的描述列表
是普通正文。

## 字段和属性抽屉

信息面板、Stream 代理、查询、自动化规则和 AI 提取把字段和抽屉里的属性当作同一种东西读：
`(property "kind" "task")` 两处都能查到。名字不分大小写。

- 两处都有同名的值时，以字段为准；空字段不算，仍然读抽屉里的值。
- 值是链接的字段，查询时写链接的文字就行：`(property "project" "更换 ERP")`。
- `ID`、`CREATED`、`EFFORT`、`DEADLINE`、`…_ALL` 这类由 Org 或 Supertag 读取的键只属于抽屉或
  计划行：叫这些名字的条目不算字段，标签也不能声明它们。
- 字段的值里不能有 ` :: `，Org 会把它当成字段名的结尾。

规则、代理、AI 提取和创建模板写一个值时：笔记里已有这个字段，或者它的标签声明过，就写成
字段，并删掉抽屉里的同名属性；否则写进抽屉。规则写 `today` 时，日期的写法也按声明来。

没有声明过的抽屉属性不会被搬动，照旧能读能写。

升级后运行一次 `M-x supertag-sync-full-rescan`：没有改动过的文件不会重新读取，里面已有的字段要
重扫才能查到。

## 声明一个标签的字段

`M-x supertag-schema-edit` 打开这个标签的文件，即笔记目录下的 `schemas/标签名.eld`。
保存时会告诉你它能不能用。

```elisp
(:format 1
 :tag "Task"
 :fields ((:key "when"     :type date)
          (:key "how-long" :type text)
          (:key "project"  :type node :target-tag "Project")
          (:key "kind"     :type choice :values ("task" "note") :default "task")))
```

| 类型 | 值 |
| --- | --- |
| `text`、`number` | 一行文字；一个数字 |
| `date`、`datetime` | 活动时间戳，会出现在 agenda 里；加 `:inactive t` 则写成 `[…]` |
| `choice` | `:values` 中的一个 |
| `node` | 指向一条笔记的链接；写了 `:target-tag` 就只列出带这个标签的笔记 |

`:default` 直接写入，不询问。日期的默认值写 Org 日期提示能识别的内容，如 `"."` 或 `"+1w"`。

Supertag 的 Git 同步包含这些文件。

## 填写

**打完标签之后。** 在标题上打一个标签，就会逐项询问它声明的字段。空回车跳过一项；`C-g` 结束，
已经回答的会保留。用空格结束的标签，会等你停顿下来再问（`supertag-fields-ask-delay`）。把
`supertag-fields-after-tag` 设为 `insert`，就改为插入空字段而不询问；设为 nil 则什么都不做。

**从正文行或列表项出发。** 在普通正文行或列表项末尾打一个声明了字段的 `#tag`，会先把它提升为
子标题（复选框自动转为 `TODO`/`DONE`），再紧接着填字段。位于小节末尾时原地提升；若下方还有
同级正文或列表项，则把新子标题追加到父子树末尾，并在原位留下 `id:` 链接（按 `C-u C-SPC` 可跳
回）。把 `supertag-fields-promote-on-tag` 设为 `all` 可对任意已注册标签生效，设为 nil 则关闭。

**随时。** `M-x supertag-fields-fill` 询问当前笔记还缺的字段。

**直接打字。** 在字段区里新起一行 `- `，会补全声明过的字段，接着补全它的值：选项、接下来几天的
日期，或者笔记。还不存在的标题可以当场新建，并自动带上标签。

**字段块外警告。** 如果声明过的字段误写在了正文段落后面或缩进在子列表里，Node View 会显示
`FIELD WARNING` 警告区并提供 `[MOVE TO FIELD BLOCK]` 按钮一键移入（也可直接运行
`M-x supertag-fields-move-stray-to-block`）。未声明的键不会报警告。

## 从属性抽屉迁移

`M-x supertag-fields-migrate-preview` 预览所有由标签 schema 声明过、且仍在属性抽屉里的键值，
不改动任何文件。没有声明过的抽屉属性和程序保留键（`ID`、`CREATED`、`EFFORT` 等）不会搬动；
抽屉与字段块值冲突或含 ` :: ` 的条目会列出并保持原样。

`M-x supertag-fields-migrate-apply` 先显示预览并确认，再把可迁移项写入字段块、删掉抽屉里的
重复键，并保存、重新投影受影响的节点。
