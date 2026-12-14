/** Active session management, transient failure recovery, missing-report nudging, rotation, and priority routing tests. */
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { key, latestAssignment } from '../src/core/index.ts'
import { transient } from '../src/executor/dsh.ts'
import { KV } from '../src/kv.ts'
import { momoTrigger } from '../src/sources/momo.ts'
import { startRuntime, type Host } from './fixtures/host.ts'

let h: Host
beforeEach(async () => { h = await startRuntime() })
afterEach(async () => { await h.stop() })

function ownerChat() {
  const settings = h.runtime.store.settings()
  h.runtime.store.saveSettings({
    ...settings,
    policy: {
      ...settings.policy,
      sources: { ...settings.policy.sources, momo: { allowed: [{ id: 'owner' }], admission: {} } },
    },
  })
  return (id: string, text: string, threadId = `chat:${id}`) =>
    momoTrigger({
      cursor: id,
      id,
      stream: 'chat',
      thread_id: threadId,
      actor_id: 'owner',
      human: true,
      addressed: 'direct',
      at: '2026-12-14T00:00:00Z',
      text,
      reply_allowed: true,
    }, 'http://127.0.0.1:18787')
}

function said(sessionId: string, text: string) {
  const agent = h.agents.get(sessionId) as unknown as { session: { snapshotEvents: () => unknown[] } }
  agent.session.snapshotEvents = () => [{
    type: 'assistant/message',
    data: { message: { role: 'assistant', content: [{ type: 'text', text }] } },
  }]
}

function emitIdle(sessionId: string) {
  const agent = h.agents.get(sessionId)!
  agent.status = 'idle'
  h.ctx.emit('agent/status', { agent, status: 'idle' } as never)
}

function deliveredTexts(sessionId: string): string[] {
  return h.deliveries.mock.calls.map(([call]) => call)
    .filter(call => call.sessionId === sessionId)
    .map(call => call.text)
}

it('classifies WebSocket 1006, stream idle timeout, connection error, and overloaded as transient while rejecting auth/quota errors', () => {
  expect(transient(new Error('LlmError: WebSocket closed before response.completed (code=1006, reason=none)'))).toBe(true)
  expect(transient(new Error('LlmError: WebSocket closed 1006'))).toBe(true)
  expect(transient(new Error('pi-ai stream idle timeout after 300000ms'))).toBe(true)
  expect(transient(new Error('Connection error.'))).toBe(true)
  expect(transient(new Error('Codex error: Our servers are currently overloaded. Please try again later.'))).toBe(true)
  expect(transient(new Error('fetch failed: Connect Timeout Error'))).toBe(true)
  expect(transient({ status: 529, message: 'Overloaded' })).toBe(true)

  expect(transient(new Error('Provided authentication token is expired. Please try signing in again.'))).toBe(false)
  expect(transient(new Error('You have no credits remaining. Add credits to continue.'))).toBe(false)
  expect(transient(new Error('Codex error: The usage limit has been reached'))).toBe(false)
  expect(transient(new Error('401 Unauthorized: WebSocket closed 1006'))).toBe(false)
  expect(transient({ status: 401, message: 'Unauthorized' })).toBe(false)
})

it('authorizes main-session failure explanation on executor error and respects settle-failure grace window', async () => {
  const chat = ownerChat()
  const origin = chat('fail-race', '修一下 PR #321 的附件问题')
  const { ticket, sessionId } = await h.acceptedTicket(origin)
  const agent = h.agents.get(sessionId)!

  // Emit a non-transient fatal error on the worker session.
  h.ctx.emit('agent/error', { agent, error: new Error('Provided authentication token is expired. Please try signing in again.') } as never)
  await vi.waitFor(() => expect(latestAssignment(h.runtime.store.tickets.get(ticket.id)!)?.report?.state).toBe('failed'))

  const failedTicket = h.runtime.store.tickets.get(ticket.id)!
  expect(failedTicket.ended).toBeUndefined()
  expect(failedTicket.answers).toContain(origin.id)
  expect(latestAssignment(failedTicket)?.report?.failedAnswerTriggerId).toBe(origin.id)

  // Gateway settle-failure with recover=false and a 45s grace window must NOT kill the ticket immediately while answer is pending.
  const deferred = await h.api('POST', `tickets/${ticket.id}/settle-failure`, {
    updatedAt: failedTicket.updatedAt,
    assignments: failedTicket.assignments.length,
    recover: false,
    graceMs: 45_000,
  })
  expect(deferred.body).toEqual({ outcome: 'unchanged' })
  expect(h.runtime.store.tickets.get(ticket.id)?.ended).toBeUndefined()

  // Main session inspects and replies with verified progress using purpose='answer' -> SUCCEEDS (no longer locked out!).
  await h.runTool(h.runtime.masterId, 'orchestrator_reply', {
    purpose: 'answer',
    trigger_id: origin.id,
    text: '本地提交 11740cf2 已完成，但模型登录失效导致后续未推送。',
  })
  const afterReply = h.runtime.store.tickets.get(ticket.id)!
  expect(afterReply.answers).not.toContain(origin.id)
  const resultId = key('chat-result', ticket.id, origin.channel!.thread, origin.channel!.address.messageId ?? '')
  expect(h.runtime.store.receipts.get(resultId)).toMatchObject({
    channel: origin.channel,
    resultOutcome: 'failed',
    text: '本地提交 11740cf2 已完成，但模型登录失效导致后续未推送。',
  })

  // Now that the main session answered, settle-failure ends the ticket immediately without waiting for graceMs.
  const settled = await h.api('POST', `tickets/${ticket.id}/settle-failure`, {
    updatedAt: afterReply.updatedAt,
    assignments: afterReply.assignments.length,
    recover: false,
    graceMs: 45_000,
  })
  expect(settled.body).toEqual({ outcome: 'failed' })
  expect(h.runtime.store.tickets.get(ticket.id)?.ended?.outcome).toBe('failed')
})

it('clears stale failedAnswerTriggerId when settle-failure retries a failed assignment', async () => {
  const chat = ownerChat()
  const origin = chat('retry-clear', '检查闪退日志位置')
  const { ticket, sessionId } = await h.acceptedTicket(origin)
  const agent = h.agents.get(sessionId)!
  h.ctx.emit('agent/error', { agent, error: new Error('Invalid request payload') } as never)
  await vi.waitFor(() => expect(h.runtime.store.tickets.get(ticket.id)?.answers).toContain(origin.id))
  const current = h.runtime.store.tickets.get(ticket.id)!

  const retried = await h.api('POST', `tickets/${ticket.id}/settle-failure`, {
    updatedAt: current.updatedAt,
    assignments: current.assignments.length,
    recover: true,
    graceMs: 45_000,
  })
  expect(retried.body).toEqual({ outcome: 'retried' })
  const restarted = h.runtime.store.tickets.get(ticket.id)!
  expect(restarted.assignments).toHaveLength(2)
  expect(restarted.answers).not.toContain(origin.id)
})

it('nudges a Turn-1 explicit MoMo chat worker once when it ends with text but no orchestrator_report, and relays text instead of discarding it if still unreported', async () => {
  const chat = ownerChat()
  const origin = chat('mindmem-like', '通过 agy 研究 MindMem 适配方案')
  const { ticket, sessionId } = await h.acceptedTicket(origin)

  // Turn 1 finishes with real answer text but forgets orchestrator_report.
  said(sessionId, '已经拿到 agy 的方案。建议优先做轻量的主动回忆层。')
  emitIdle(sessionId)

  // Worker receives automatic missing-report nudge instead of getting killed as workerResultMissing.
  await vi.waitFor(() => expect(deliveredTexts(sessionId).some(text => text.includes('orchestrator_report'))).toBe(true))
  expect(h.runtime.store.tickets.get(ticket.id)?.ended).toBeUndefined()

  // Even if the worker goes idle a second time without calling orchestrator_report, the substantive text is preserved & authorized.
  emitIdle(sessionId)
  await vi.waitFor(() => expect(h.runtime.store.tickets.get(ticket.id)?.answers).toContain(origin.id))
  const updated = h.runtime.store.tickets.get(ticket.id)!
  expect(updated.ended).toBeUndefined()
  expect(latestAssignment(updated)?.report?.state).toBe('waiting')
  expect(latestAssignment(updated)?.report?.summary).toContain('已经拿到 agy 的方案')
})

it('provides active session board context, deep inspection, nudge with attention clearing, close, and supersedes_ticket_ids', async () => {
  const chat = ownerChat()
  const first = chat('old-task', '修复 PR #318 并改 TestFlight 规则')
  const { ticket: oldTicket, sessionId: oldSession } = await h.acceptedTicket(first)
  await h.runTool(oldSession, 'orchestrator_report', {
    state: 'blocked',
    summary: '缺 workflow 权限',
    human_action: '【需要 Mac 操作】请补 workflow 权限',
    question_for_trigger_id: first.id,
  })
  expect(h.runtime.store.tickets.get(oldTicket.id)?.attention).toBeDefined()

  // Live board context reflects the open attention ticket and main session info.
  const boardText = h.runtime.sessionManager.sessionBoardPrompt()
  expect(boardText).toContain('Active Sessions & Tickets Board')
  expect(boardText).toContain(oldTicket.id)
  expect(boardText).toContain('请补 workflow 权限')

  // Inspect overview and single ticket session via tool and resource.
  const overview = await h.runTool(h.runtime.masterId, 'orchestrator_session', { op: 'inspect' }) as {
    main_session: { session_id: string }; open_tickets: { ticket_id: string }[]
  }
  expect(overview.main_session.session_id).toBe(h.runtime.masterId)
  expect(overview.open_tickets.map(item => item.ticket_id)).toContain(oldTicket.id)

  const deep = await h.runTool(h.runtime.masterId, 'orchestrator_session', { op: 'inspect', ticket_id: oldTicket.id }) as {
    ticket: { ticket_id: string; attention: { question: string } }; worker_session: { session_id: string }
  }
  expect(deep.ticket.ticket_id).toBe(oldTicket.id)
  expect(deep.ticket.attention.question).toContain('workflow')
  expect(deep.worker_session.session_id).toBe(oldSession)

  const resourceView = await h.runTool(h.runtime.masterId, 'orchestrator_read', { resource: `session/${oldTicket.id}` }) as {
    ticket: { ticket_id: string }
  }
  expect(resourceView.ticket.ticket_id).toBe(oldTicket.id)

  // Nudge with clear_attention + steer clears stale attention and wakes the worker.
  const nudged = await h.runTool(h.runtime.masterId, 'orchestrator_ticket_manage', {
    op: 'steer',
    ticket_id: oldTicket.id,
    instruction: '已改用 Codex CLI，请直接继续并汇报。',
    clear_attention: true,
  }) as { nudged: boolean; cleared_attention: boolean }
  expect(nudged).toMatchObject({ nudged: true, cleared_attention: true })
  expect(h.runtime.store.tickets.get(oldTicket.id)?.attention).toBeUndefined()
  await h.runtime.idle()
  expect(deliveredTexts(oldSession).some(text => text.includes('已改用 Codex CLI'))).toBe(true)

  // Accepting a replacement ticket with supersedes_ticket_ids atomically closes the old ticket.
  const replacement = chat('new-task', '改用新工单继续合并和发版')
  h.runtime.receive(replacement)
  await h.runtime.pump()
  await h.runtime.idle()
  const routed = await h.runTool(h.runtime.masterId, 'orchestrator_route', {
    decisions: [{
      kind: 'accept',
      trigger_id: replacement.id,
      title: '继续合并并发布',
      worktree_name: 'continue-release',
      acknowledgement: '我来接手继续合并发版。',
      supersedes_ticket_ids: [oldTicket.id],
    }],
  }) as { results: { ticket?: { ticket_id: string } }[] }
  const newTicketId = routed.results[0]!.ticket!.ticket_id
  expect(h.runtime.store.tickets.get(oldTicket.id)?.ended).toMatchObject({
    outcome: 'dropped',
    reason: expect.stringContaining(newTicketId),
  })

  // Closing the replacement ticket directly with notify_text delivers closing reply and ends ticket.
  const closed = await h.runTool(h.runtime.masterId, 'orchestrator_ticket_manage', {
    op: 'close',
    ticket_id: newTicketId,
    outcome: 'completed',
    reason: 'Already released via another workflow',
    notify_text: '这项发布已在之前完成，我把这张重复任务先结案啦。',
  }) as { closed: boolean }
  expect(closed.closed).toBe(true)
  expect(h.runtime.store.tickets.get(newTicketId)?.ended?.outcome).toBe('completed')
  expect(h.runtime.store.receipts.replied(replacement.channel!)).toBe(true)
})

it('schedules and executes clean main-session rotation with active-ticket handoff and updates KV.runtime.masterId', async () => {
  const chat = ownerChat()
  const origin = chat('keep-alive', '保持活跃的测试任务')
  const { ticket } = await h.acceptedTicket(origin)
  const originalMaster = h.runtime.masterId
  const masterAgent = h.agents.get(originalMaster)!

  // Calling rotate_main while main agent is running schedules rotation for idle transition.
  masterAgent.status = 'running'
  const scheduled = await h.runTool(originalMaster, 'orchestrator_session', {
    op: 'rotate_main',
    reason: 'session file oversized',
  }) as { status: string }
  expect(scheduled.status).toBe('scheduled')
  expect(h.runtime.masterId).toBe(originalMaster)

  // When main agent finishes its turn and goes idle, rotation runs automatically.
  masterAgent.status = 'idle'
  h.ctx.emit('agent/status', { agent: masterAgent, status: 'idle' } as never)
  await vi.waitFor(() => expect(h.runtime.masterId).not.toBe(originalMaster))

  const rotatedMaster = h.runtime.masterId
  expect(h.runtime.store.get(KV.runtime.masterId)).toBe(rotatedMaster)
  const newAgent = h.agents.get(rotatedMaster)!
  expect(newAgent).toBeDefined()
  const injectedTexts = newAgent.inject.mock.calls.map(([msg]) =>
    msg.content.map(block => (block.type === 'text' ? block.text : '')).join(''))
  expect(injectedTexts.some(text => text.includes('orchestrator_session_handoff') && text.includes(ticket.id))).toBe(true)
})

it('prioritizes explicit human chat assessments ahead of backlogged ambient transcript evaluations', async () => {
  const chat = ownerChat()
  const settings = h.runtime.store.settings()
  h.runtime.store.saveSettings({
    ...settings,
    paused: true,
    policy: {
      ...settings.policy,
      sources: { ...settings.policy.sources, momo: { allowed: [{ id: 'owner' }], admission: {} } },
    },
  })

  // Queue ambient transcript triggers first, then an explicit chat message while paused.
  for (let i = 1; i <= 3; i++) {
    h.runtime.receive(momoTrigger({
      cursor: `tr-${i}`,
      id: `transcript:s1:1:${i}:abc${i}`,
      stream: 'transcripts',
      thread_id: `transcript:s1:s${i}`,
      actor_id: 'recorder',
      human: false,
      at: `2026-12-14T00:00:0${i}Z`,
      text: `环境闲聊片段 ${i}`,
      reply_allowed: false,
    }, 'http://127.0.0.1:18787'))
  }
  const explicit = chat('urgent-chat', '帮我查一下今天日程')
  h.runtime.receive(explicit)

  // Unpause: explicit chat trigger must be evaluated and delivered first.
  h.runtime.store.saveSettings({ ...h.runtime.store.settings(), paused: false })
  await h.runtime.pump()
  await h.runtime.idle()
  expect(h.candidates()[0]).toBe(explicit.id)
})
