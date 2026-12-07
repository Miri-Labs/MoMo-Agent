/** Main-session assessor per-eval state and context loading. */
import { expect, it, vi } from 'vitest'
import type { Agent } from '@deepseek-ai/dsh-agent'
import { AssessmentSchema, EvalReadSchema, MasterAssessor, type AssessorHost } from '../src/app/assessment.ts'
import { mainAdmissionPolicy } from '../src/app/context.ts'
import { Engine, MemoryRepositories, type Executor, type Policy, type Trigger } from '../src/core/index.ts'
import type { Commands } from '../src/infra/commands.ts'
import { SettingsSchema } from '../src/policy.ts'
import { testDeployment } from './fixtures/deployment.ts'
import { deferred } from './fixtures/async.ts'
import { githubKind } from '../src/sources/github.ts'
import { admissionContext } from '../src/sources/admission-context.ts'
import { SourceRegistry } from '../src/sources/registry.ts'

/** Assessor fixture backed by in-memory repositories and fake GitHub Issue and file reads. */
function setup(strength: 'explicit' | 'inferred' = 'inferred', bodies = Array.from({ length: 5 }, (_, i) => `comment ${i}`),
  threadContext?: AssessorHost['threadContext']) {
  const comments = bodies.map((body, i) => ({ id: i, html_url: `https://github.com/acme/widgets/issues/1#c${i}`,
    user: { login: 'bob' }, created_at: '2026-09-09T00:00:00Z', body }))
  const gate = { issue: undefined as Promise<void> | undefined }
  const commands = {
    repository: 'acme/widgets', deployment: testDeployment(),
    withSignal() { return commands },
    gh: vi.fn(async (args: string[]) => {
      await gate.issue
      const number = Number(/issues\/(\d+)/.exec(args[1]!)?.[1])
      return args[1]!.includes('/comments') ? comments : { id: 100 + number, number, state: 'open',
        html_url: `https://github.com/acme/widgets/issues/${number}`,
        user: { login: 'bob' }, created_at: '2026-09-09T00:00:00Z', title: 'Issue', body: 'body' }
    }),
    run: vi.fn(async () => 'export const value = 1\n'),
    // A string first argument is a raw file path; otherwise validate the fake gh response against the schema.
    api: vi.fn(async (schema: unknown, ...rest: string[]) => typeof schema === 'string' ? 'export const value = 1\n'
      : (schema as { parse(value: unknown): unknown }).parse(await (commands as unknown as { gh(args: string[]): Promise<unknown> }).gh(['api', rest[0]!]))),
  } as unknown as Commands
  const repo = new MemoryRepositories()
  const sources = new SourceRegistry(() => SettingsSchema.parse({}))
  sources.register(githubKind)
  let engine!: Engine
  const host: AssessorHost = {
    get engine() { return engine }, commands, deployment: testDeployment(), settings: () => SettingsSchema.parse({}),
    threadContext: threadContext ?? (trigger => sources.threadContext(trigger)),
    effects: { enqueue: () => {}, handle: () => {} }, paused: () => false, deliver: async () => {}, candidateCard: async candidate => ({ eval_id: candidate.evalId }),
  }
  const assessor = new MasterAssessor(host)
  const policy: Policy = { version: 'v1', paused: false, evalTimeoutMs: 600_000, gate: () => ({ admissible: true, strength, basis: { via: 'followup' } }),
    revalidate: () => true, admitsInferred: rules => rules.length > 0 }
  const executor: Executor = { start: async () => {}, deliver: async () => {}, stop: async () => {} }
  const scope = { scope: () => ({ listened: true as const, observed: true }) }
  const outbox = { send: () => {}, status: () => undefined, withdraw: () => {} }
  engine = new Engine({ repo, policy: () => policy, scope, assessor, executor, outbox })
  const tools: Record<string, (args: unknown, signal: AbortSignal) => Promise<unknown>> = {}
  tools.orchestrator_eval_read = (args, signal) => assessor.read({} as Agent, EvalReadSchema.parse(args), signal)
  tools.orchestrator_eval_decide = (args, signal) => {
    const { trigger_id, ...result } = args as { trigger_id: string }
    return assessor.decide(trigger_id, AssessmentSchema.parse(result), signal)
  }
  // Per-Eval state retained by the assessor and released when the Eval ends.
  const kept = assessor as unknown as { evals: Map<string, unknown> }
  const size = () => kept.evals.size
  return { repo, engine, assessor, tools, size, gate }
}
const issue = (n: number): Trigger => ({ id: `issue-${n}`, source: 'github', threads: [{ source: 'github', id: String(n) }], actor: { source: 'github', id: 'bob' }, human: true,
  at: new Date(Date.UTC(2026, 8, 9, 0, 0, n)).toISOString(), text: `issue ${n}`, url: `https://github.com/acme/widgets/issues/${n}`, meta: { number: n } })
const signal = new AbortController().signal

it('keeps nothing for an Eval once it is decided, as for one that timed out', async () => {
  const s = setup()
  for (let n = 1; n <= 3; n++) {
    s.engine.receive(issue(n)); s.engine.evaluateDue()
    await s.assessor.context(`issue-${n}`, signal)
    await s.tools.orchestrator_eval_read!({ trigger_id: `issue-${n}`, resource: 'file', path: 'src/value.ts', offset: 0 }, signal)
    expect(s.size()).toBeGreaterThan(0)
    s.engine.decide(`issue-${n}`, { kind: 'ignore', reason: 'not a request' })
    expect(s.size()).toBe(0)
  }
  s.engine.receive(issue(9)); s.engine.evaluateDue()
  await s.assessor.context('issue-9', signal)
  const thread = s.repo.threads.get('github:9')!
  s.repo.threads.save({ ...thread, expired: 2, evaluating: { ...thread.evaluating!, delivered: '2000-01-01T00:00:00.000Z', deadline: '2000-01-01T00:00:00.000Z' } })
  s.engine.evaluateDue()
  expect(s.size()).toBe(0)
})

it('keeps nothing from a context read that finishes after its Eval was decided', async () => {
  const s = setup()
  const hold = deferred()
  s.gate.issue = hold.promise
  s.engine.receive(issue(1)); s.engine.evaluateDue()
  const details = s.assessor.context('issue-1', signal)
  s.engine.decide('issue-1', { kind: 'ignore', reason: 'not a request' })
  hold.resolve()
  await expect(details).rejects.toThrow('This assessment has finished')
  expect(s.size()).toBe(0)
})

it('reads the context of a Trigger through its Source, and none for a Source that gives none', async () => {
  const s = setup()
  s.engine.receive(issue(1)); s.engine.evaluateDue()
  const context = await s.assessor.context('issue-1', signal)
  expect(context.thread).toMatchObject({ complete: true, loaded_messages: 6, source_found: true })
  const page = await s.tools.orchestrator_eval_read!({ trigger_id: 'issue-1', resource: 'thread', offset: 0 }, signal) as { text: string }
  expect(JSON.parse(page.text)).toMatchObject({ next_read: null,
    messages: expect.arrayContaining([expect.objectContaining({ text: 'comment 0' })]) })
  const other: Trigger = { ...issue(2), id: 'other-2', source: 'probe', threads: [{ source: 'probe', id: '2' }], actor: { source: 'probe',
    id: 'bob' } }
  s.engine.receive(other); s.engine.evaluateDue()
  expect((await s.assessor.context('other-2', signal)).thread).toMatchObject({ error: expect.stringContaining('gives no Thread context') })
  await expect(s.tools.orchestrator_eval_read!({ trigger_id: 'other-2', resource: 'thread', offset: 0 },
    signal)).rejects.toThrow('gives no Thread context')
  // The Trigger's own text is still readable when its Source provides no Thread context.
  expect(await s.tools.orchestrator_eval_read!({ trigger_id: 'other-2', resource: 'message', offset: 0 },
    signal)).toMatchObject({ text: 'issue 2' })
})
it('routes an explicit candidate instead of assessing it: each eval tool names the routing tools', async () => {
  const s = setup('explicit')
  s.engine.receive(issue(1)); s.engine.evaluateDue()
  const routed = 'orchestrator_route with its trigger_id and kind accept, attach, stop or ignore'
  await expect(s.assessor.context('issue-1', signal)).rejects.toThrow(routed)
  await expect(s.tools.orchestrator_eval_read!({ trigger_id: 'issue-1', resource: 'message', offset: 0 }, signal)).rejects.toThrow(routed)
  const direction = { implementation_requested: false, target_basis: 'undetermined', requires_design_decision: false, evidence: 'chatter' }
  const decision = { trigger_id: 'issue-1', decision: 'ignore', rule_assessments: [], direction, title: 't', scope: 's', reason: 'r' }
  await expect(s.tools.orchestrator_eval_decide!(decision, signal)).rejects.toThrow(routed)
})

it('asks the assessment only for decisions its tool accepts, which no longer include reopen or stop', () => {
  expect(mainAdmissionPolicy).not.toMatch(/reopen|decision=stop/)
  const direction = { implementation_requested: true, target_basis: 'specified', requires_design_decision: false, evidence: 'e' }
  const result = (decision: string, extra = {}) =>
    AssessmentSchema.safeParse({ decision, rule_assessments: [], direction, title: 't', scope: 's', reason: 'r', ...extra }).success
  expect([result('ignore'), result('unavailable'), result('reopen'), result('stop')]).toEqual([true, true, false, false])
  expect(result('ignore', { ticket_id: 't' })).toBe(false)
})

it('loads a window without the assessment instructions: the trigger once, cut messages with their length, and stubs for the rest',
  async () => {
  const bodies = Array.from({ length: 30 }, (_, i) => `comment ${i}: ${'the label reads oddly on the settings page. '.repeat(i % 4 === 0
    ? 40 : 3)}`)
  const s = setup('inferred', bodies)
  const trigger = { ...issue(1), id: 'c15', text: bodies[15]!, url: 'https://github.com/acme/widgets/issues/1#c15', meta: { number: 1,
    kind: 'comment' } }
  s.engine.receive(trigger); s.engine.evaluateDue()
  const result = await s.assessor.context('c15', signal) as Record<string, unknown> & { thread: { messages: Record<string, unknown>[] } }
  expect(result).not.toHaveProperty('instructions')
  expect(result.text).toBe(bodies[15])
  const messages = new Map(result.thread.messages.map(message => [message.id as string, message]))
  const at = (i: number) => messages.get(`https://github.com/acme/widgets/issues/1#c${i}`)!
  // The trigger's own text is given once at top level; its two nearest neighbours keep more text than the rest of the window.
  expect(at(15)).toEqual({ id: expect.any(String), from: 'bob', at: expect.any(String), trigger: true })
  expect(at(16)).toMatchObject({ chars: bodies[16]!.length, text: `${bodies[16]!.slice(0, 1200)}…` })
  expect(at(12)).toMatchObject({ chars: bodies[12]!.length, text: `${bodies[12]!.slice(0, 400)}…` })
  expect(at(14)).toMatchObject({ text: bodies[14] })
  expect(at(14)).not.toHaveProperty('chars')
  // Messages outside the window are stubs that orchestrator_eval_read can read in full.
  expect(at(8)).toEqual({ id: expect.any(String), from: 'bob', preview: bodies[8]!.slice(0, 50) })
  const whole = await s.tools.orchestrator_eval_read!({ trigger_id: 'c15', resource: 'message', message_id: at(8).id }, signal)
  expect(JSON.stringify(whole)).toContain(bodies[8]!.slice(-40))
  expect(JSON.stringify(result).length).toBeLessThan(9000)
})

it('lets the main Session read on from the cursor its loaded window ends with, and points a cut batch message at its whole text', async () => {
  // Every page returns a next cursor so the bounded window ends with a continuation cursor.
  const page = (cursor?: string) => {
    const n = Number(cursor ?? 0)
    const message = { id: `m${n}`, from: 'bob', at: new Date(Date.UTC(2026, 8, 9, 0, 0, n)).toISOString(), text: `message ${n}` }
    return { messages: [message], next: String(n + 1), body: { messages: [message] } }
  }
  const context = { messageId: 'm0', read: async (_commands: Commands, _part: string, cursor?: string) => page(cursor), images: () => [],
    image: async () => { throw new Error('No images') } }
  const s = setup('inferred', undefined, () => context)
  s.engine.receive(issue(1))
  const long = { ...issue(2), id: 'long', threads: issue(1).threads, text: 'a long follow-up. '.repeat(40) }
  s.engine.receive(long); s.engine.evaluateDue()
  const result = await s.assessor.context('long', signal) as { thread: { next_cursor?: string }, batch: Record<string, unknown>[] }
  expect(result.thread.next_cursor).toBe('10')
  const more = await s.tools.orchestrator_eval_read!({ trigger_id: 'long', resource: 'thread', cursor: '10' }, signal)
  expect(JSON.stringify(more)).toContain('message 10')
  const shorter = { trigger_id: 'issue-1' }
  expect(result.batch).toEqual([expect.objectContaining(shorter)])
  const s2 = setup('inferred', undefined, () => context)
  s2.engine.receive(long); s2.engine.receive({ ...issue(3), threads: issue(1).threads }); s2.engine.evaluateDue()
  const other = await s2.assessor.context('issue-3', signal) as { batch: Record<string, unknown>[] }
  expect(other.batch).toEqual([expect.objectContaining({ trigger_id: 'long', chars: long.text.length, read: 'trigger/long' })])
})

it('collapses distant out-of-window stubs into omitted counts only for MoMo sources while preserving GitHub stubs', async () => {
  const bodies = Array.from({ length: 45 }, (_, i) => `passage ${i}: discussion content ${i}.`)
  // Non-MoMo (GitHub) keeps individual stub IDs and previews unchanged.
  const gh = setup('inferred', bodies)
  const ghTrigger = { ...issue(1), id: 'c25', text: bodies[25]!, url: 'https://github.com/acme/widgets/issues/1#c25', meta: { number: 1,
    kind: 'comment' } }
  gh.engine.receive(ghTrigger); gh.engine.evaluateDue()
  const ghResult = await gh.assessor.context('c25', signal) as { thread: { messages: Record<string, unknown>[] } }
  expect(ghResult.thread.messages.some(item => typeof item.omitted === 'number')).toBe(false)
  expect(ghResult.thread.messages.some(item => item.id === 'https://github.com/acme/widgets/issues/1#c10' && 'preview' in item)).toBe(true)

  // MoMo sources collapse distant out-of-window stubs into `{ omitted }` while keeping nearby stubs readable.
  const momoMessages = bodies.map((text, i) => ({ id: `momo-msg-${i}`, from: 'owner', at: new Date(Date.UTC(2026, 8, 9, 0, i)).toISOString(), text }))
  const momoContext = {
    messageId: 'momo-msg-25',
    read: async () => ({ messages: momoMessages, body: { thread_id: 'chat:1' } }),
    images: () => [],
    image: async () => { throw new Error('No images') },
  }
  const momo = setup('inferred', undefined, () => momoContext)
  const momoTrigger = {
    ...issue(1),
    id: 'momo:chat:25',
    source: 'momo',
    threads: [{ source: 'momo', id: 'chat:1' }],
    actor: { source: 'momo', id: 'owner' },
    text: bodies[25]!,
    url: undefined,
    meta: { stream: 'chat', messageId: 'momo-msg-25' },
  }
  momo.engine.receive(momoTrigger); momo.engine.evaluateDue()
  const momoResult = await momo.assessor.context('momo:chat:25', signal) as { thread: { messages: Record<string, unknown>[] } }
  const omitted = momoResult.thread.messages.filter(item => typeof item.omitted === 'number')
  expect(omitted.length).toBeGreaterThanOrEqual(2)
  const totalOmitted = omitted.reduce((sum, item) => sum + Number(item.omitted), 0)
  // 45 messages total; first 5 (0..4) + 11 window (20..30) + 3 nearby stubs on each side (17..19, 31..33) = 22 shown; remaining 23 collapsed.
  expect(totalOmitted).toBe(23)
  expect(momoResult.thread.messages.some(item => item.id === 'momo-msg-17' && 'preview' in item)).toBe(true)
  expect(momoResult.thread.messages.some(item => item.id === 'momo-msg-33' && 'preview' in item)).toBe(true)
  expect(momoResult.thread.messages.some(item => item.id === 'momo-msg-10')).toBe(false)
})

it('limits momo transcript admission context to page 1 with includeBody=false and caps trigger text at 2400 chars', async () => {
  const calls: { cursor?: string; includeBody?: boolean }[] = []
  const context = {
    messageId: 'transcript:s1:r9',
    read: async (_commands: Commands, _part: string, cursor?: string, options?: { includeBody?: boolean }) => {
      calls.push({ cursor, includeBody: options?.includeBody })
      return {
        messages: [
          { id: 'rec-s1-p20', from: 'owner', at: '2026-12-07T04:00:00Z', text: 'earlier passage' },
          { id: 'transcript:s1:r9', from: 'owner', at: '2026-12-07T04:05:00Z', text: 'latest passage' },
        ],
        next: 'before:20',
        body: { source_id: 's1' },
      }
    },
    images: () => [],
    image: async () => { throw new Error('No images') },
  }
  const s = setup('inferred', undefined, () => context)
  const hugeText = '录音转写正文。'.repeat(600)
  const trigger = {
    ...issue(1),
    id: 'momo:transcript:s1:r9',
    source: 'momo',
    threads: [{ source: 'momo', id: 'transcript:s1:s0' }],
    actor: { source: 'momo', id: 'recorder' },
    text: hugeText,
    meta: { stream: 'transcripts', messageId: 'transcript:s1:r9', sourceId: 's1' },
  }
  s.engine.receive(trigger); s.engine.evaluateDue()
  const result = await s.assessor.context('momo:transcript:s1:r9', signal) as {
    text: string; chars?: number; thread: { next_cursor?: string; loaded_messages: number }
  }
  expect(calls).toEqual([{ cursor: undefined, includeBody: false }])
  expect(result.thread.loaded_messages).toBe(2)
  expect(result.thread.next_cursor).toBe('before:20')
  expect(result.chars).toBe(hugeText.length)
  expect(result.text.length).toBe(2401)
})

it('preserves strict chronological order across multi-page before: cursors and caps non-transcript MoMo sourceId triggers to page 1', async () => {
  const pages: Record<string, { messages: { id: string; from: string; at: string; text: string }[]; next?: string }> = {
    '': {
      messages: [
        { id: 'p20', from: 'owner', at: '2026-12-07T04:20:00Z', text: 'passage 20' },
        { id: 'p21', from: 'owner', at: '2026-12-07T04:21:00Z', text: 'passage 21' },
      ],
      next: 'before:20',
    },
    'before:20': {
      messages: [
        { id: 'p18', from: 'owner', at: '2026-12-07T04:18:00Z', text: 'passage 18' },
        { id: 'p19', from: 'owner', at: '2026-12-07T04:19:00Z', text: 'passage 19' },
      ],
      next: 'before:18',
    },
    'before:18': {
      messages: [
        { id: 'p16', from: 'owner', at: '2026-12-07T04:16:00Z', text: 'passage 16' },
        { id: 'p17', from: 'owner', at: '2026-12-07T04:17:00Z', text: 'passage 17' },
      ],
    },
  }
  const backwardContext = {
    messageId: 'p21',
    read: async (_commands: Commands, _part: string, cursor?: string) => ({
      ...pages[cursor ?? '']!,
      body: { source_id: 's1' },
    }),
    images: () => [],
    image: async () => { throw new Error('No images') },
  }
  const loaded = await admissionContext(backwardContext, {} as Commands, 3)
  expect(loaded.messages.map(m => m.id)).toEqual(['p16', 'p17', 'p18', 'p19', 'p20', 'p21'])
  expect(loaded.complete).toBe(true)

  // Non-transcript MoMo trigger carrying sourceId (e.g. life_signals / chat reference) also stops at page 1 in MasterAssessor.
  const calls: (string | undefined)[] = []
  const singlePageContext = {
    messageId: 'sig:s1:1',
    read: async (_commands: Commands, _part: string, cursor?: string) => {
      calls.push(cursor)
      return {
        messages: [{ id: 'sig:s1:1', from: 'owner', at: '2026-12-07T04:21:00Z', text: 'signal with source_id' }],
        next: 'before:10',
        body: { source_id: 's1' },
      }
    },
    images: () => [],
    image: async () => { throw new Error('No images') },
  }
  const s = setup('inferred', undefined, () => singlePageContext)
  const trigger = {
    ...issue(1),
    id: 'momo:signal:s1:1',
    source: 'momo',
    threads: [{ source: 'momo', id: 'chat:ref' }],
    actor: { source: 'momo', id: 'owner' },
    text: 'signal referencing recording',
    meta: { stream: 'life_signals', messageId: 'sig:s1:1', sourceId: 's1' },
  }
  s.engine.receive(trigger); s.engine.evaluateDue()
  const assessed = await s.assessor.context('momo:signal:s1:1', signal) as { thread: { next_cursor?: string; loaded_messages: number } }
  expect(calls).toEqual([undefined])
  expect(assessed.thread.loaded_messages).toBe(1)
  expect(assessed.thread.next_cursor).toBe('before:10')
})
