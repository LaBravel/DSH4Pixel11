---
# dsh-go:managed — the dsh-go app keeps this skill up to date; delete this line to keep your own edits.
name: daily-info
description: 只在日常生活话题里加载：吃饭/外卖/买菜、出行/行程、购物、健康作息、日程、常去地点、生活偏好、本地生活服务（外卖、打车、快递、账单…），或要安排日常事务时，查询这台手机上的记忆库（今天的数据与用户确认过的记忆），让回答贴合用户。编程、调试、技术问答、写代码、系统维护等非日常生活话题不要加载，也不要调用记忆工具。
whenToUse: Only when the conversation is about daily life — meals, errands, shopping, travel, health, schedule, local services, personal preferences, or arranging day-to-day matters. Do NOT use for software engineering, debugging, technical Q&A, coding, or pure system operations.
---

# daily-info：把日常生活的话题接到本机记忆库

只在**日常生活话题**里用。判断标准：用户在问吃什么/买什么、去哪、什么时候、身体/作息、日程、生活偏好、本地生活服务（外卖、打车、快递、账单…），或在安排日常事务时——加载本技能并查记忆库。

写代码、调试、技术问题、系统维护、文件/仓库/终端操作时：**不要加载、不要查、不要写记忆。**

## 读记忆（只读）

1. 先调 `mcp__today_data__today.memory.search`：`query` 填主题关键词（如「外卖」「饮食」「通勤」「酒店」）；没有明确关键词时传空串取全部。
2. 结果分栏，分开对待：
   - 已确认的事实/偏好/约定：可以当作用户真说过的话来用；
   - 叙事层（片段/印象）：只能当线索，**不能**说成“你确认过”；
   - pending（待确认）：不是事实，不要拿来当依据，也不要在回答里引用。
3. 话题涉及这些时，可以再查（同样只在日常生活语境）：
   - `mcp__today_data__today.places`：常在地（家 / 公司）
   - `mcp__today_data__today.travel`：近期行程
   - `mcp__today_data__today.usage`：今天的设备使用概况
   - `mcp__today_data__today.health`：今天的步数 / 睡眠 / 心率等（需要健康权限）
4. 记忆里没有相关条目就正常回答或反问，**不要编造记忆**；除非用户明确问「你记得我什么」，不用主动说“没有记录”。

## 提议记住（写）

只有用户明确说出值得长期记住的生活事实/偏好（例如「我住朝阳」「我不吃辣」「常订全季」）时才可以写入：
- 调 `mcp__today_data__today.memory.remember`：`name` 短标签、`text` 一句话（≤120 字）、`evidence` 出处（会话 / 原话）。
- 这**只会进确认队列**——用户需要在「设置 → 记忆」里确认后才算记住。回复时说“可以记住这件事”，**不要说“已经记住了”**。
- 用户没提起、只是你自己推断的东西不要写；敏感信息（完整证件号、银行卡、密码、精确住址、健康诊断等）不要提议记住。
- 用户说「别记」「忘掉」时，告诉用户到「设置 → 记忆」里删除/忽略（目前没有 forget 工具，不要假装已经删了）。

## 不要做

- 非日常生活话题：不加载本技能、不查记忆、不写记忆。
- 不要把记忆内容复述给其他人；只用于当前这个会话的回答。
- 工具不可用（服务没有启动 / 没有安装）时照常回答，不反复重试，不把内部错误抛给用户。
