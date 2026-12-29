import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import type { Ticket } from '../src/core/index.ts'
import type { ExecutorToolsHost } from '../src/app/tools/executor.ts'
import { momoMemorySessionTools, momoPimTools } from '../src/app/tools/momo-pim.ts'

let directory: string
let ticket: Ticket
const get = vi.fn(() => ticket)
const host = { store: { tickets: { get } } } as unknown as ExecutorToolsHost

beforeEach(async () => {
  directory = await mkdtemp(join(tmpdir(), 'momo-pim-test-'))
  await mkdir(join(directory, 'superagent/state'), { recursive: true })
  await writeFile(join(directory, 'superagent/state/momo-bridge.json'), JSON.stringify({ secret: 'pim-secret' }))
  vi.stubEnv('MOMO_DATA_DIR', directory)
  vi.stubEnv('MOMO_COMPUTER_BRIDGE', 'http://127.0.0.1:12345')
  ticket = { id: 'ticket-pim-1', assignments: [{ id: 'run-pim-1', state: 'running' }] } as Ticket
})

afterEach(async () => {
  vi.unstubAllEnvs()
  vi.unstubAllGlobals()
  vi.clearAllMocks()
  await rm(directory, { recursive: true, force: true })
})

it('registers all Today Todo, Reminders/Calendar/Notes, Unified Stream & Dream Notebook tools only in a loopback MoMo host', () => {
  const names = momoPimTools(host, ticket.id).map(t => t.name)
  expect(names).toHaveLength(39)
  expect(names).toContain('list_today_todos')
  expect(names).toContain('create_today_todo')
  expect(names).toContain('update_today_todo')
  expect(names).toContain('complete_today_todo')
  expect(names).toContain('dismiss_today_todo')
  expect(names).toContain('renew_today_todo')
  expect(names).toContain('refresh_today_todos')
  expect(names).toContain('query_streams')
  expect(names).toContain('search_streams')
  expect(names).toContain('read_stream_event')
  expect(names).toContain('list_people_roster')
  expect(names).toContain('session_search')
  expect(names).not.toContain('list_recordings')
  expect(names).not.toContain('read_recording')
  expect(names).not.toContain('phone_context')
  expect(names).not.toContain('list_connector_activity')
  expect(names).toContain('create_reminder')
  expect(names).toContain('complete_reminder')
  expect(names).toContain('create_calendar_event')
  expect(names).toContain('create_note')
  expect(names).toContain('list_memory_notebooks')
  expect(names).toContain('read_memory_notebook')
  expect(names).toContain('write_memory_notebook')
  expect(names).toContain('move_memory_notebook')
  expect(names).toContain('remove_memory_notebook')
  expect(names).toContain('update_core_memory')
  expect(names).toContain('relabel_recording_speakers')
  expect(names).toContain('exclude_recording_speaker')
  vi.stubEnv('MOMO_COMPUTER_BRIDGE', '')
  expect(momoPimTools(host, ticket.id)).toEqual([])
  vi.stubEnv('MOMO_COMPUTER_BRIDGE', 'https://outside.example')
  expect(() => momoPimTools(host, ticket.id)).toThrow('loopback')
})

it('injects ticket authority outside the schema and calls /momo/internal/superagent/pim', async () => {
  const receipt = { ok: true, state: 'succeeded', resource: { kind: 'reminder', id: 'rem-1', fields: { title: '跟进合同' } } }
  const fetch = vi.fn().mockResolvedValue({ ok: true, json: async () => receipt })
  vi.stubGlobal('fetch', fetch)
  const createReminder = momoPimTools(host, ticket.id).find(t => t.name === 'create_reminder')!
  expect(createReminder.schema.safeParse({ title: '跟进合同', ticket_id: 'other' }).success).toBe(false)
  const parsed = createReminder.schema.parse({ title: '跟进合同', due_at: '2026-11-06T10:00:00+08:00' })
  expect(await createReminder.execute(parsed, new AbortController().signal)).toEqual(receipt)
  const [url, init] = fetch.mock.calls[0]!
  expect(String(url)).toBe('http://127.0.0.1:12345/momo/internal/superagent/pim')
  expect(init.headers['x-momo-bridge']).toBe('pim-secret')
  expect(JSON.parse(init.body)).toEqual({
    ticket_id: 'ticket-pim-1',
    assignment_id: 'run-pim-1',
    op: 'create_reminder',
    args: {
      title: '跟进合同',
      due_at: '2026-11-06T10:00:00+08:00',
      notes: '',
      priority: 0,
      list_name: '',
      list_id: '',
      remind_at: '',
    },
  })
})

it('aborts cleanly and refuses stopped tickets before calling the bridge', async () => {
  const fetch = vi.fn()
  vi.stubGlobal('fetch', fetch)
  const searchReminders = momoPimTools(host, ticket.id).find(t => t.name === 'search_reminders')!
  ticket = { ...ticket, assignments: [] }
  await expect(searchReminders.execute(searchReminders.schema.parse({}), new AbortController().signal)).rejects.toThrow('not running')
  const controller = new AbortController()
  controller.abort()
  await expect(searchReminders.execute(searchReminders.schema.parse({}), controller.signal)).rejects.toThrow()
  expect(fetch).not.toHaveBeenCalled()
})

it('bounds stream search queries and forwards stream event revisions and keyframe flags unchanged', async () => {
  const fetch = vi.fn().mockResolvedValue({ ok: true, json: async () => ({ ok: true, matches: [] }) })
  vi.stubGlobal('fetch', fetch)
  const tools = momoPimTools(host, ticket.id)
  const search = tools.find(t => t.name === 'search_streams')!
  expect(search.schema.safeParse({ query: 'release', limit: 50 }).success).toBe(true)
  expect(search.schema.safeParse({ query: 'release', limit: 51 }).success).toBe(false)
  expect(search.schema.safeParse({ query: 'release', alternative_queries: ['a', 'b', 'c', 'd'] }).success).toBe(false)
  const args = search.schema.parse({ query: '发布扛不住', alternative_queries: ['连接池 高并发'], modalities: ['audio', 'screen'] })
  await search.execute(args, new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[0]![1].body).args).toEqual({
    query: '发布扛不住',
    alternative_queries: ['连接池 高并发'],
    modalities: ['audio', 'screen'],
    limit: 12,
  })
  const read = tools.find(t => t.name === 'read_stream_event')!
  expect(read.schema.safeParse({}).success).toBe(false)
  await read.execute(
    read.schema.parse({ id: 'screen:mac:1', revision: '2', offset: 1200, include_keyframes: true }),
    new AbortController().signal,
  )
  expect(JSON.parse(fetch.mock.calls[1]![1].body).args).toEqual({
    id: 'screen:mac:1',
    revision: '2',
    offset: 1200,
    limit: 12000,
    include_keyframes: true,
  })
})

it('requires speaker evidence without a model-controlled consent flag and pages stream windows', async () => {
  const fetch = vi.fn().mockResolvedValue({ ok: true, json: async () => ({ ok: true, state: 'pending', changed: false }) })
  vi.stubGlobal('fetch', fetch)
  const tools = momoPimTools(host, ticket.id)
  const relabel = tools.find(t => t.name === 'relabel_recording_speakers')!
  const args = { source_id: 'recording', target_speaker: '小林', span_ids: ['span'], reason: 'Self introduction' }
  expect(relabel.schema.safeParse({ ...args, approved: true }).success).toBe(false)
  expect(relabel.schema.safeParse({ ...args, reason: '' }).success).toBe(false)
  expect(await relabel.execute(relabel.schema.parse(args), new AbortController().signal)).toMatchObject({ state: 'pending', changed: false })
  expect(JSON.parse(fetch.mock.calls[0]![1].body).args).toMatchObject({ importance: 'incidental', benefit: '' })
  expect(relabel.schema.safeParse({ ...args, importance: 'everyone' }).success).toBe(false)
  expect(relabel.schema.safeParse({ ...args, supporting_source_ids: Array(11).fill('source') }).success).toBe(false)
  const query = tools.find(t => t.name === 'query_streams')!
  await query.execute(query.schema.parse({ modalities: ['location', 'screen'], limit: 25, cursor: 'c1' }), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[1]![1].body).args).toMatchObject({ modalities: ['location', 'screen'], limit: 25, cursor: 'c1' })
})

it('scopes isolated memory sessions to read/write memory tools and subagents to read-only exploration', async () => {
  const fetch = vi.fn().mockResolvedValue({ ok: true, json: async () => ({ ok: true }) })
  vi.stubGlobal('fetch', fetch)
  const coordNames = momoMemorySessionTools('momo-review-1', false).map(t => t.name)
  const subNames = momoMemorySessionTools('momo-review-1', true).map(t => t.name)
  expect(coordNames).toContain('write_memory_notebook')
  expect(coordNames).toContain('update_core_memory')
  expect(coordNames).toContain('query_streams')
  expect(coordNames).toContain('search_streams')
  expect(coordNames).toContain('read_stream_event')
  expect(coordNames).toContain('read_daily_evidence')
  expect(coordNames).not.toContain('create_reminder')
  expect(coordNames).not.toContain('create_calendar_event')
  expect(coordNames).not.toContain('create_today_todo')
  expect(subNames).toContain('query_streams')
  expect(subNames).toContain('search_streams')
  expect(subNames).toContain('read_stream_event')
  expect(subNames).toContain('list_people_roster')
  expect(subNames).not.toContain('write_memory_notebook')
  expect(subNames).not.toContain('update_core_memory')
  expect(subNames).not.toContain('read_daily_evidence')
  const roster = momoMemorySessionTools('momo-review-1', true).find(t => t.name === 'list_people_roster')!
  await roster.execute(roster.schema.parse({}), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[0]![1].body)).toEqual({
    memory_session_id: 'momo-review-1',
    read_only: true,
    op: 'list_people_roster',
    args: { days: 14 },
  })
})

it('validates and dispatches MoMo Today Todo tools through the authenticated bridge', async () => {
  const receipt = { ok: true, created: true, deduplicated: false, item: { id: 'tda_1', category: 'work', title: '和 Haoyu 对齐排期' } }
  const fetch = vi.fn().mockResolvedValue({ ok: true, json: async () => receipt })
  vi.stubGlobal('fetch', fetch)
  const tools = momoPimTools(host, ticket.id)
  const listTodos = tools.find(t => t.name === 'list_today_todos')!
  const createTodo = tools.find(t => t.name === 'create_today_todo')!
  const updateTodo = tools.find(t => t.name === 'update_today_todo')!
  const completeTodo = tools.find(t => t.name === 'complete_today_todo')!
  const dismissTodo = tools.find(t => t.name === 'dismiss_today_todo')!
  const renewTodo = tools.find(t => t.name === 'renew_today_todo')!
  const refreshTodos = tools.find(t => t.name === 'refresh_today_todos')!

  expect(listTodos.schema.safeParse({ day: 'not-a-date' }).success).toBe(false)
  expect(createTodo.schema.safeParse({ title: '   ' }).success).toBe(false)
  expect(createTodo.schema.safeParse({ title: '买猫粮', category: 'other' }).success).toBe(false)
  expect(createTodo.schema.safeParse({ title: '买猫粮', ticket_id: 'forged' }).success).toBe(false)
  expect(updateTodo.schema.safeParse({ todo_id: 'tda_1', completion_hint: 'x'.repeat(25) }).success).toBe(false)

  await createTodo.execute(
    createTodo.schema.parse({ title: '和 Haoyu 对齐排期', category: 'work', due: '今天 16:00' }),
    new AbortController().signal,
  )
  expect(JSON.parse(fetch.mock.calls[0]![1].body)).toEqual({
    ticket_id: 'ticket-pim-1',
    assignment_id: 'run-pim-1',
    op: 'create_today_todo',
    args: {
      title: '和 Haoyu 对齐排期',
      category: 'work',
      detail: '',
      due: '今天 16:00',
      source: 'MoMo',
      status: 'confirmed',
    },
  })

  await updateTodo.execute(
    updateTodo.schema.parse({ todo_id: 'tda_1', due: '明天', completion_hint: '飞书似已确认' }),
    new AbortController().signal,
  )
  expect(JSON.parse(fetch.mock.calls[1]![1].body)).toMatchObject({
    op: 'update_today_todo',
    args: { todo_id: 'tda_1', due: '明天', completion_hint: '飞书似已确认' },
  })

  await completeTodo.execute(completeTodo.schema.parse({ todo_id: 'tda_1' }), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[2]![1].body)).toMatchObject({
    op: 'complete_today_todo',
    args: { todo_id: 'tda_1', completed: true },
  })

  await dismissTodo.execute(dismissTodo.schema.parse({ todo_id: 'tda_1' }), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[3]![1].body)).toMatchObject({
    op: 'dismiss_today_todo',
    args: { todo_id: 'tda_1' },
  })

  await renewTodo.execute(renewTodo.schema.parse({ todo_id: 'tda_1' }), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[4]![1].body)).toMatchObject({
    op: 'renew_today_todo',
    args: { todo_id: 'tda_1' },
  })

  await refreshTodos.execute(refreshTodos.schema.parse({ wait: true }), new AbortController().signal)
  expect(JSON.parse(fetch.mock.calls[5]![1].body)).toMatchObject({
    op: 'refresh_today_todos',
    args: { wait: true },
  })
})
