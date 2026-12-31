# 手机 UI 测试

2026-10-15：产品计划功能已退役，付费 UI 旅程现为 ASR → 直接回答 → 来源回听 → 重启恢复聊天，不再检查计划页面。下文旧计划步骤保留为历史说明，当前执行以 Swift 用例为准。

普通 UI 旅程使用独立 UUID 档案和公开音频，验证转写、回放、重启、删除、计划编辑、系统分享及容量。测试不连接 Watch。运行命令与模型准备见 [iPhone 集成测试](../iPhoneIntegrationTests/README.md)。

## 聊天输入区与实际软件键盘

`PhoneComposerHardwareKeyboardTests` 是显式启用的硬件按键诊断：仅在 **test runner** 环境设置 `MOMO_RUN_HARDWARE_KEYBOARD_DIAGNOSTIC=1` 后执行，默认明确跳过，不计验收通过。Xcode 27 的 XCTest `typeKey(.return, modifierFlags: .shift)` 与 Device Hub 直接按键观察到了不同结果，尚未定位差异所在层；保留精确换行、六/七行高度、未发送与重启断言，不能用普通文本插入代替硬件按键。原始 SwiftUI 输入框的直接两行观察及剩余边界见[本轮记录](../../docs/implementation/watch-capture-reliability-20261016.md)。

`PhoneNavigationTests.testComposerDraftRemainsEditableAfterNavigation` 验证普通字号下的多行草稿、键盘上方操作可达性、离开页面返回后的完整草稿及继续编辑，不发模型请求。按 2026-10-16 用户要求，当前测试不再包含大字号或辅助字号用例；下面已执行的历史结果和截图保留原样。VoiceOver、减弱动态效果及普通字号的可访问性检查继续保留。

运行前在专用 iPhone 的 Device Hub 确认软件键盘可见：必要时断开 Hardware Keyboard，聚焦输入框后使用原生 Toggle Software Keyboard，并实际核对屏幕出现 QWERTY。这是测试前环境准备；自动用例运行期间不再操作宿主 UI。仅有 `app.keyboards` 元素不代表键盘在屏幕内，硬件键盘模式可能仍暴露零可见区域的 AX 元素。

用例先确认键盘存在，再最多等待 45 秒至 `hittable`；随后仍严格要求键盘与 App frame 的交集高度大于 100pt，并核对输入和发送控件可达。超时或不可见必须失败，不改成可选检查，也不靠增加产品延迟掩盖。返回后点击输入框可以将光标放在中间，验证要求新增文本只出现一次，移除新增部分后逐字等于完整原稿，而非假设系统总把输入追加到末尾。

证据分轮保留：Phone02 五项计划/录音/设置通过、两个键盘门槛失败；Keyboard03 两项仍未进入实际软件键盘场景；`20261015-mobile-design-phone-keyboard-04` 的两个实际键盘门槛和可达性已通过，最终仅错误的“必须尾部追加”断言失败。修正该预期后 `20261015-mobile-design-phone-keyboard-05` **2/2**，0 跳过/运行时警告，XCTest 42.526 秒，336 项输入稳定；相对 Phone02 只有测试变化，未改产品行为。普通与最大字号 QWERTY 截图分别保留。紧凑叶子导航的后续 `20261015-mobile-design-phone-inline-06` **2/2** 另记，不能把这些轮次合称一次 7/7。

注：早期依赖手机本地 ASR 与 Pi runtime 的收费 Live UI Agent 旅程测试与独立 runner 已退役移除；历史验收记录见[真实模型验收记录](../../docs/implementation/live-agent-e2e.md)。
