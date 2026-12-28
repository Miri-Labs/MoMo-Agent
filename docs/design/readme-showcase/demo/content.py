"""Fictional README demo content. People, places, projects and articles are invented."""

ZH = {
    "chat": [
        # (hour, role, markdown)
        (8.85, "user", "把早会上答应的事跟进一下"),
        (8.87, "assistant",
         "早会上你答应了三件事，我都处理好了：\n\n"
         "- **周四 18:00 前**把发布说明终稿发给周宁，已加到提醒事项\n"
         "- **首页文案**按会上意见，把主按钮改成「免费试用 14 天」，草稿在 `春季发布/首页文案.md`\n"
         "- **设计评审**约在周五 15:00，邀请已发给 Mia 和阿哲\n\n"
         "埋点方案还在等数据组回复，我先放进今天的待办。"),
        (9.45, "user", "妈妈生日那天安排一下"),
        (9.47, "assistant",
         "12 月 20 日是周六，按她的习惯拟了个安排：\n\n"
         "1. **中午**在她常去的梅园订靠窗位，4 位（爸爸和舅舅也来）\n"
         "2. **蛋糕**她不吃奶油，选了栗子蒙布朗，周五晚上取\n"
         "3. **礼物**上周散步时她提到想要一条羊绒围巾，三个候选放在备忘录里\n\n"
         "订座还没提交，你确认后我再下单。"),
    ],
    "briefing": (
        "# 12月7日\n"
        "## 状态与节律\n"
        "昨晚睡了 7 小时 20 分，深睡比上周多一些。上午会议集中，下午留了两小时专注时间。\n"
        "## 今日脉络与最新进展\n"
        "- **春季发布** · 首页文案已按早会意见改完，等周宁确认\n"
        "- **京都旅行** · 机票比上周便宜 8%，酒店免费取消到周五为止\n"
        "- **妈妈生日** · 梅园订座等你确认，蛋糕周五晚上取\n"
    ),
    "todos": [
        ("work", "把发布说明终稿发给周宁", "早会上答应的", "周四 18:00", "confirmed", False),
        ("work", "确认埋点方案", "等数据组回复后再定", "", "suggested", False),
        ("work", "周五设计评审", "和 Mia、阿哲过首页改版", "周五 15:00", "confirmed", False),
        ("life", "确认梅园订座", "12 月 20 日中午，4 位", "今天", "confirmed", False),
        ("life", "取栗子蒙布朗", "", "周五晚上", "confirmed", False),
        ("life", "续订健身房月卡", "", "", "confirmed", True),
    ],
    "reading": [
        ("cover-kyoto.jpg", "京都的春天，可以避开人潮", "Slow Travel Notes",
         "四月去京都，早上七点前的小巷几乎没人",
         "你在看 4 月的京都行程，这篇讲了怎么错峰。", 6, "travel"),
        ("cover-desk.jpg", "发布前一周，只做三件事", "Product Field Guide",
         "发布前最后一周，砍需求比加需求更重要",
         "春季发布还有十天，正好对上你今天的待办。", 5, "work"),
        ("cover-sleep.jpg", "深睡多一点，靠的不是早睡", "Sleep Science Weekly",
         "睡得久不等于睡得好，节律更重要",
         "你最近深睡在变多，这篇解释了原因。", 7, "health"),
    ],
    "memories": [
        ("projects/春季发布/发布说明.md", "project",
         "# 春季发布 · 发布说明\n\n"
         "## 核心共识\n"
         "- 终稿周四 18:00 前发给 [[people/周宁.md]]，对齐对外宣发节奏 [08:24 原音]\n"
         "- 首页主按钮文案统一为「免费试用 14 天」，详见 [[projects/春季发布/首页文案.md]]\n\n"
         "## 待跟进事项\n"
         "- 周五 15:00 与 Mia、阿哲完成首页改版评审\n"
         "- 埋点口径待数据组确认后再合入发布清单"),
        ("projects/春季发布/首页文案.md", "project",
         "# 首页文案 v3\n"
         "- 主标题：把生活变成上下文；配合 [[projects/春季发布/发布说明.md]] 同步更新\n"
         "- 副标题突出本地优先与隐私，等 [[people/周宁.md]] 确认"),
        ("projects/京都旅行/行程.md", "project",
         "# 京都 · 4 月行程\n"
         "- 4/3 早班机出发，4/8 返程\n"
         "- 住在祇园附近，免费取消到周五\n"
         "- 想去哲学之道和伏见稻荷"),
        ("people/妈妈.md", "person",
         "# 妈妈\n"
         "- 生日 12 月 20 日，今年中午定在梅园靠窗位\n"
         "- 不吃奶油，喜欢栗子和抹茶\n"
         "- 最近提到想要一条羊绒围巾"),
        ("people/周宁.md", "person",
         "# 周宁 · 市场负责人\n"
         "- 负责春季发布对外节奏，跟进 [[projects/春季发布/发布说明.md]] 与 [[projects/春季发布/首页文案.md]]\n"
         "- 偏好周四 18:00 前拿到终稿"),
        ("journal/2026-12/2026-12-06.md", "journal",
         "# 2026-12-06 · 周六\n"
         "- 上午和 Mia 在咖啡馆敲定了 [[projects/春季发布/发布说明.md]] 的改版重点\n"
         "- 傍晚沿河散步，银杏叶都黄了"),
        ("topics/睡眠.md", "topic",
         "# 睡眠节律\n"
         "- 近两周平均 7 小时 10 分\n"
         "- 深睡在固定起床时间后明显增加"),
        ("core/偏好.md", "user",
         "# 我的偏好\n"
         "- 喜欢简洁的界面，先看到内容和能做的操作\n"
         "- 周五下午不安排会议\n"
         "- 出行偏好靠窗座位、早班机"),
    ],
    "timeline": [
        # (hour, [speaker turns]) — all before 09:41
        (8.4, ["早上先把发布说明过一遍，终稿周四六点前给周宁。", "好，首页主按钮就改成免费试用十四天吧。", "设计评审约周五下午三点，我来发邀请。"]),
        (8.95, ["埋点方案还要等数据组，先别定。", "那我把它记成待办，明天再问一次。"]),
        (9.4, ["妈妈说上次那条围巾挺好看的，想要一条灰色的羊绒的。", "她生日那天中午去梅园吧，记得订靠窗的位子。"]),
    ],
    "summaries": {
        "发布说明": "早会：发布说明周四交给周宁，首页主按钮改为免费试用 14 天，周五 15:00 设计评审。",
        "埋点": "埋点方案等数据组回复，先记为待办。",
        "围巾": "妈妈想要一条灰色羊绒围巾；生日午饭定在梅园靠窗位。",
    },
    "lunch_pr": [(14.8, "assistant",
        "**听见你中午答应阿哲回来改注册流程，我顺手先把草稿 PR 写好了。**\n\n"
        "按你说的缩到了邮箱和验证码两步，也记住了最后那句「模板得留着」，挪到首次建项目时再弹。你只需看一眼，决定要不要发出去。\n\n"
        "```momo-choices\n"
        '{"id": "open-pr", "kind": "decision", "title": "要在 GitHub 上开这个草稿 PR 吗？", '
        '"detail": "studio/web · signup/two-steps → main", "reply": "开草稿 PR", '
        '"submit_label": "开草稿 PR", "dismiss_label": "稍后"}\n'
        "```")],
    "lunch_pr_opened": (14.82, "assistant",
        "草稿 PR 已开好：**`studio/web#142`** —— 两步注册，模板保留在首次建项目。"),
    "lunch_followup": [(14.8, "assistant",
        "**听见你中午答应陈总回来发报价单，我顺手把邮件和会议邀请都备好了。**\n\n"
        "报价单 PDF 已附上，也记住了他临时改到周四上午 10:00 并抄送林总监。你确认一眼就能发出去。\n\n"
        "```momo-choices\n"
        '{"id": "send-followup", "kind": "decision", "title": "要发送邮件并约好周四会议吗？", '
        '"detail": "收件人：陈总 · 抄送：林总监 · 日历：周四 10:00", "reply": "发送并预约", '
        '"submit_label": "发送并预约", "dismiss_label": "稍后"}\n'
        "```")],
    "lunch_followup_opened": (14.82, "assistant",
        "已全部发出：报价邮件已发送（已抄送林总监），周四 10:00 会议已加入**日历**。"),
    "stickers": [
        # (file, hour_start, hour_end, place, summary, lat, lon)
        ("sticker-morning.png", 8.15, 8.5, "家", "早上在书桌前过发布说明", 39.9925, 116.4740),
        ("sticker-meeting.png", 8.8, 9.1, "公司", "早会讨论埋点和设计评审", 39.9960, 116.4810),
        ("sticker-walk.png", 9.3, 9.55, "亮马河", "和妈妈通话，商量生日安排", 39.9480, 116.4630),
    ],
}

EN = {
    "chat": [
        (8.85, "user", "Follow up on what I promised in this morning's stand-up"),
        (8.87, "assistant",
         "You committed to three things this morning. All handled:\n\n"
         "- **By Thu 6 PM**: send the final release notes to Nina. Added to Reminders\n"
         "- **Homepage copy**: changed the main button to \"Try free for 14 days\". Draft in `Spring Launch/homepage.md`\n"
         "- **Design review**: booked Fri 3 PM, invites sent to Mia and Leo\n\n"
         "The analytics plan is still waiting on the data team, so I put it on today's list."),
        (9.45, "user", "Plan Mom's birthday"),
        (9.47, "assistant",
         "Dec 20 is a Saturday. Here's a plan that fits her:\n\n"
         "1. **Lunch** at Plum Garden, her favorite, window table for 4 (Dad and Uncle Ray too)\n"
         "2. **Cake** she skips cream, so a chestnut Mont Blanc, pick up Friday evening\n"
         "3. **Gift** she mentioned a cashmere scarf on last week's walk. Three picks are in Notes\n\n"
         "The booking isn't submitted yet. Confirm and I'll place it."),
    ],
    "briefing": (
        "# Dec 7\n"
        "## 状态与节律\n"
        "You slept 7 h 20 min with more deep sleep than last week. Meetings cluster this morning; two focus hours are open this afternoon.\n"
        "## 今日脉络与最新进展\n"
        "- **Spring launch** · Homepage copy updated per stand-up, waiting on Nina\n"
        "- **Kyoto trip** · Flights are 8% cheaper than last week; free cancellation ends Friday\n"
        "- **Mom's birthday** · Plum Garden booking needs your OK, cake pickup Friday\n"
    ),
    "todos": [
        ("work", "Send final release notes to Nina", "Promised at stand-up", "Thu 6 PM", "confirmed", False),
        ("work", "Decide the analytics plan", "After the data team replies", "", "suggested", False),
        ("work", "Design review", "Homepage redesign with Mia and Leo", "Fri 3 PM", "confirmed", False),
        ("life", "Confirm Plum Garden booking", "Dec 20 lunch, 4 people", "Today", "confirmed", False),
        ("life", "Pick up the Mont Blanc", "", "Fri evening", "confirmed", False),
        ("life", "Renew gym membership", "", "", "confirmed", True),
    ],
    "reading": [
        ("cover-kyoto.jpg", "Kyoto in spring, without the crowds", "Slow Travel Notes",
         "Before 7 AM, Kyoto's lanes are almost empty",
         "You're planning April in Kyoto. This one is about timing.", 6, "travel"),
        ("cover-desk.jpg", "The week before launch, do only three things", "Product Field Guide",
         "In the last week, cutting scope beats adding it",
         "Your spring launch is ten days out.", 5, "work"),
        ("cover-sleep.jpg", "More deep sleep isn't about going to bed early", "Sleep Science Weekly",
         "Rhythm matters more than hours",
         "Your deep sleep has been rising lately.", 7, "health"),
    ],
    "memories": [
        ("projects/spring-launch/release-notes.md", "project",
         "# Spring Launch · Release Notes\n\n"
         "## Core Decisions\n"
         "- Send final draft to [[people/nina.md]] by Thu 6 PM to match launch timing ([08:24 Audio](momoagent://source/demo-0))\n"
         "- Main homepage CTA set to \"Try free for 14 days\"; see [[projects/spring-launch/homepage.md]]\n\n"
         "## Next Steps\n"
         "- Complete homepage review with Mia and Leo on Fri at 3 PM\n"
         "- Confirm analytics events with data team before freeze"),
        ("projects/spring-launch/homepage.md", "project",
         "# Homepage Copy v3\n"
         "- Headline: Make life your context — aligned with [[projects/spring-launch/release-notes.md]]\n"
         "- Subhead leads with local-first privacy; waiting on [[people/nina.md]]"),
        ("projects/kyoto-trip/itinerary.md", "project",
         "# Kyoto · April\n"
         "- Fly out Apr 3 early, back Apr 8\n"
         "- Near Gion, free cancellation until Friday\n"
         "- Philosopher's Path, Fushimi Inari"),
        ("people/mom.md", "person",
         "# Mom\n"
         "- Birthday Dec 20 — lunch at Plum Garden by the window\n"
         "- No cream; loves chestnut and matcha\n"
         "- Mentioned wanting a cashmere scarf"),
        ("people/nina.md", "person",
         "# Nina · Marketing Lead\n"
         "- Owns launch schedule for [[projects/spring-launch/release-notes.md]] and [[projects/spring-launch/homepage.md]]\n"
         "- Prefers final drafts by Thursday 6 PM"),
        ("journal/2026-12/2026-12-06.md", "journal",
         "# 2026-12-06 · Saturday\n"
         "- Finalized [[projects/spring-launch/release-notes.md]] priorities with Mia at the cafe\n"
         "- Evening walk by the river; the ginkgo leaves have turned"),
        ("topics/sleep.md", "topic",
         "# Sleep Rhythm\n"
         "- Two-week average 7 h 10 min\n"
         "- Deep sleep up since keeping a fixed wake time"),
        ("core/preferences.md", "user",
         "# My Preferences\n"
         "- Clean interfaces: content and actions first\n"
         "- No meetings on Friday afternoons\n"
         "- Window seats and early flights"),
    ],
    "timeline": [
        (8.4, ["Let's go over the release notes first. Final goes to Nina by six on Thursday.",
               "OK. And make the main button \"Try free for fourteen days\".",
               "Design review Friday at three, I'll send the invite."]),
        (8.95, ["The analytics plan still needs the data team. Let's not decide yet.",
                "I'll note it and ask again tomorrow."]),
        (9.4, ["Mom said she liked that scarf, a gray cashmere one.",
               "Let's do lunch at Plum Garden on her birthday. Get a window table."]),
    ],
    "summaries": {
        "release notes": "Stand-up: release notes to Nina by Thursday, main button becomes \"Try free for 14 days\", design review Fri 3 PM.",
        "analytics": "Analytics plan waits on the data team; kept as a to-do.",
        "scarf": "Mom wants a gray cashmere scarf; birthday lunch at Plum Garden by the window.",
    },
    "lunch_pr": [(14.8, "assistant",
        "**Heard you promise Sam the signup fix at lunch — I drafted the PR.**\n\n"
        "Cut it to two steps (email + code), and caught your last note to keep the template picker for a user’s first project. All that’s left is your call.\n\n"
        "```momo-choices\n"
        '{"id": "open-pr", "kind": "decision", "title": "Open this draft PR on GitHub?", '
        '"detail": "studio/web · signup/two-steps → main", "reply": "Open draft PR", '
        '"submit_label": "Open draft PR", "dismiss_label": "Later"}\n'
        "```")],
    "lunch_pr_opened": (14.82, "assistant",
        "Draft PR opened: **`studio/web#142`** — two-step signup with the template picker on a user’s first project."),
    "lunch_followup": [(14.8, "assistant",
        "**Heard you promise Alex the Q4 proposal over coffee — I prepared the email.**\n\n"
        "Attached the PDF, moved the meeting to Thursday at 10 AM as he asked, and added Claire on CC. Ready whenever you are.\n\n"
        "```momo-choices\n"
        '{"id": "send-followup", "kind": "decision", "title": "Send this email and Thursday’s invite?", '
        '"detail": "To: Alex · CC: Claire · Calendar: Thu 10:00 AM", "reply": "Send & invite", '
        '"submit_label": "Send & invite", "dismiss_label": "Later"}\n'
        "```")],
    "lunch_followup_opened": (14.82, "assistant",
        "Sent: Proposal email is out (CC Claire) and Thursday’s 10 AM meeting is on **Calendar**."),
    "stickers": [
        ("sticker-morning.png", 8.15, 8.5, "Home", "Reviewing release notes at the desk", 37.7793, -122.4193),
        ("sticker-meeting.png", 8.8, 9.1, "Office", "Stand-up on analytics and design review", 37.7890, -122.4010),
        ("sticker-walk.png", 9.3, 9.55, "Embarcadero", "Call with Mom about her birthday", 37.7955, -122.3937),
    ],
}

CONTENT = {"zh": ZH, "en": EN}
