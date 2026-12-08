/** Built-in MoMo personal tools for Today Todo List (今日待办), Apple Reminders, Calendar, Notes, and shared memory on the user's Mac. */
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { z } from 'zod'
import { liveTicket, runningAssignment } from '../../core/index.ts'
import type { ExecutorToolsHost } from './executor.ts'
import type { Tool } from './tool.ts'

type BridgeCall = (op: string, args: unknown, signal: AbortSignal) => Promise<unknown>

function loopbackBridge(): { url: URL; data: string } | undefined {
  const bridge = process.env.MOMO_COMPUTER_BRIDGE, data = process.env.MOMO_DATA_DIR
  if (!bridge || !data) return undefined
  const url = new URL(bridge)
  if (url.protocol !== 'http:' || url.hostname !== '127.0.0.1') throw new Error('MoMo PIM bridge must be loopback')
  return { url, data }
}

async function postBridge(url: URL, data: string, body: Record<string, unknown>, signal: AbortSignal) {
  const secret = JSON.parse(await readFile(join(data, 'superagent/state/momo-bridge.json'), 'utf8')) as { secret: string }
  signal.throwIfAborted()
  const response = await fetch(new URL('/momo/internal/superagent/pim', url), {
    method: 'POST',
    signal: AbortSignal.any([signal, AbortSignal.timeout(25000)]),
    headers: { 'content-type': 'application/json', 'x-momo-bridge': secret.secret },
    body: JSON.stringify(body),
  })
  const result = await response.json() as { error?: string }
  if (!response.ok) throw new Error(result.error ?? `PIM bridge returned ${response.status}`)
  return result
}

function momoMemoryTools(call: BridgeCall, opts: { readOnly: boolean; includeDailyEvidence?: boolean }): Tool[] {
  const readTools: Tool[] = [
    {
      name: 'search_memory',
      description: 'Search all shared Markdown memory, original recording spans, chat, and external connectors by relevance. Supply up to 3 focused alternative_queries for aliases or missing aspects; read full hits with read_memory_evidence.',
      schema: z.object({
        query: z.string().trim().min(1).max(300),
        alternative_queries: z.array(z.string().trim().min(1).max(300)).max(3).optional(),
        kind: z.enum(['all', 'note', 'recording', 'chat', 'connector']).default('all'),
        limit: z.number().int().min(1).max(50).default(10),
      }).strict(),
      execute: (args, signal) => call('search_memory', args, signal),
    },
    {
      name: 'read_memory_evidence',
      description: 'Read the complete current source of a search hit. Pass its id and revision and follow next_offset until null; a changed or deleted source requires a fresh search. Recording offsets here are within this span, not the full recording.',
      schema: z.object({
        id: z.string().min(1),
        revision: z.string().min(1),
        offset: z.number().int().min(0).default(0),
        limit: z.number().int().min(1).max(24000).default(12000),
      }).strict(),
      execute: (args, signal) => call('read_memory_evidence', args, signal),
    },
    {
      name: 'list_memory_notebooks',
      description: 'List pure Markdown (.md) living notebook pages across the multi-level memories/ vault (optionally filtered by category or folder path prefix).',
      schema: z.object({
        category: z.string().max(180).optional(),
        path: z.string().max(240).optional(),
      }).strict(),
      execute: (args, signal) => call('list_memory_notebooks', args, signal),
    },
    {
      name: 'read_memory_notebook',
      description: 'Read a pure Markdown (.md) living notebook page or core memory file by relative multi-level `path` (e.g. "projects/AI访谈/双月OKR.md", "BRIEFING.md", "MEMORY.md") or `(category, slug)`.',
      schema: z.object({
        path: z.string().max(240).optional(),
        category: z.string().max(180).optional(),
        slug: z.string().max(180).optional(),
      }).strict(),
      execute: (args, signal) => call('read_memory_notebook', args, signal),
    },
    {
      name: 'list_recordings',
      description: 'List synchronized phone recordings newest-first with source_id, source_revision, local timestamps, speaker breakdowns, and previews. Optionally filter by `since`/`until` (YYYY-MM-DD, ISO-8601, or Unix epoch).',
      schema: z.object({
        since: z.union([z.string().max(80), z.number()]).optional(),
        until: z.union([z.string().max(80), z.number()]).optional(),
        after: z.string().max(200).default(''),
        limit: z.number().int().min(1).max(50).default(20),
      }).strict(),
      execute: (args, signal) => call('list_recordings', args, signal),
    },
    {
      name: 'search_recordings',
      description: 'Rank synchronized recording passages by relevance. Supply focused alternative_queries for synonyms or missing aspects. Returns source_id, span_id, current speaker labels and evidence id/revision for full reading with read_memory_evidence.',
      schema: z.object({
        query: z.string().trim().min(1).max(300),
        alternative_queries: z.array(z.string().trim().min(1).max(300)).max(3).optional(),
        limit: z.number().int().min(1).max(50).default(15),
      }).strict(),
      execute: (args, signal) => call('search_recordings', args, signal),
    },
    {
      name: 'read_recording',
      description: 'Read original transcript spans (with span id, speaker, speaker_role, recorded_at_local) by source_id and character offset.',
      schema: z.object({
        source_id: z.string().min(1).max(200),
        location_offset: z.number().int().min(0).optional().describe('Page location_context.next_offset with the same transcript offset'),
        source_revision: z.string().max(200).default(''),
        offset: z.number().int().min(0).default(0),
        limit: z.number().int().min(1).max(24000).default(12000),
      }).strict(),
      execute: (args, signal) => call('read_recording', args, signal),
    },
    {
      name: 'list_connector_activity',
      description: 'List thread-grouped Feishu chats/docs and Emails in a [since, until] time window, optionally filtered by connector ("feishu"|"email"|"all") or sender name substring.',
      schema: z.object({
        since: z.union([z.string().max(80), z.number()]).optional(),
        until: z.union([z.string().max(80), z.number()]).optional(),
        connector: z.enum(['all', 'feishu', 'email']).default('all'),
        sender: z.string().max(120).optional(),
        limit: z.number().int().min(1).max(50).default(25),
      }).strict(),
      execute: (args, signal) => call('list_connector_activity', args, signal),
    },
    {
      name: 'list_people_roster',
      description: 'Inspect confirmed voiceprints (`voice_profiles`), existing `people/*.md` dossiers and their last-updated timestamps, and recent active speakers/collaborators.',
      schema: z.object({
        days: z.number().int().min(1).max(60).default(14),
      }).strict(),
      execute: (args, signal) => call('list_people_roster', args, signal),
    },
    {
      name: 'phone_context',
      description: 'Read synchronized iPhone snapshots: visits, motion, calendar, reminders, health, or all. Follow next_cursor when present.',
      schema: z.object({
        kind: z.enum(['all', 'visits', 'motion', 'calendar', 'reminders', 'health']).default('all'),
        cursor: z.string().max(200).optional(),
        limit: z.number().int().min(1).max(100).default(30),
      }).strict(),
      execute: (args, signal) => call('phone_context', args, signal),
    },
    {
      name: 'session_search',
      description: 'Search past user-assistant chat turns, optionally bounded by `since`/`until` time window.',
      schema: z.object({
        query: z.string().max(300).default(''),
        since: z.union([z.string().max(80), z.number()]).optional(),
        until: z.union([z.string().max(80), z.number()]).optional(),
        limit: z.number().int().min(1).max(50).default(20),
      }).strict(),
      execute: (args, signal) => call('session_search', args, signal),
    },
  ]
  if (opts.readOnly) return readTools
  const writeTools: Tool[] = [
    {
      name: 'write_memory_notebook',
      description: 'Create or update a pure Markdown (.md) living notebook page anywhere in the multi-level memories/ vault (e.g. "projects/AI访谈/双月OKR.md", "journal/2026-12/2026-12-07.md", "people/盛立.md", "BRIEFING.md"). Writing `people/*.md` auto-links matching voiceprints.',
      schema: z.object({
        path: z.string().max(240).optional(),
        category: z.string().max(180).optional(),
        slug: z.string().max(180).optional(),
        title: z.string().max(200).optional(),
        content: z.string().min(1).max(32000),
        mode: z.enum(['replace', 'append']).default('replace'),
      }).strict(),
      execute: (args, signal) => call('write_memory_notebook', args, signal),
    },
    {
      name: 'move_memory_notebook',
      description: 'Move or rename a Markdown notebook page to reorganize the memories/ vault into multi-level directories (automatically prunes empty folders and updates linked voiceprints).',
      schema: z.object({
        from_path: z.string().min(1).max(240),
        to_path: z.string().min(1).max(240),
        overwrite: z.boolean().default(false),
      }).strict(),
      execute: (args, signal) => call('move_memory_notebook', args, signal),
    },
    {
      name: 'remove_memory_notebook',
      description: 'Remove an obsolete or merged Markdown notebook page by `path` or `(category, slug)`.',
      schema: z.object({
        path: z.string().max(240).optional(),
        category: z.string().max(180).optional(),
        slug: z.string().max(180).optional(),
      }).strict(),
      execute: (args, signal) => call('remove_memory_notebook', args, signal),
    },
    {
      name: 'update_core_memory',
      description: 'Add, patch, remove, or batch-compact entries in core MEMORY.md (target="memory") or USER.md (target="user").',
      schema: z.object({
        action: z.enum(['add', 'patch', 'remove']).optional(),
        target: z.enum(['memory', 'user']).default('memory'),
        content: z.string().max(4000).optional(),
        old_text: z.string().max(2000).optional(),
        new_text: z.string().max(4000).optional(),
        operations: z.array(z.record(z.string(), z.unknown())).max(40).optional(),
      }).strict(),
      execute: (args, signal) => call('update_core_memory', args, signal),
    },
    {
      name: 'exclude_recording_speaker',
      description: 'Reject an incorrect speaker identity without naming or training a replacement. Use source_id plus exact span_ids for individual turns, or recorded_from with an ISO 8601 offset when explicitly excluded from a time onward.',
      schema: z.object({
        speaker: z.string().trim().min(1).max(80),
        source_id: z.string().min(1).optional(),
        span_ids: z.array(z.string().uuid()).min(1).max(200).optional(),
        recorded_from: z.string().datetime({ offset: true }).optional(),
      }).strict(),
      execute: (args, signal) => call('exclude_recording_speaker', args, signal),
    },
    {
      name: 'relabel_recording_speakers',
      description: 'Propose anonymous ([说话人 N]) or misattributed speaker labels for explicit user confirmation in chat. Pending proposals do not change recordings or iPhone voiceprints.',
      schema: z.object({
        source_id: z.string().min(1).max(200),
        target_speaker: z.string().trim().min(1).max(64),
        is_owner: z.boolean().default(false),
        from_speaker: z.string().max(64).optional(),
        span_ids: z.array(z.string().min(1)).max(200).optional(),
        scope: z.enum(['cluster', 'selection']).default('selection'),
        reason: z.string().trim().min(1).max(400),
        importance: z.enum(['incidental', 'recurring', 'task']).default('incidental').describe('Quiet by default; only a real current task or a useful recurring person justifies asking'),
        benefit: z.string().trim().max(80).default('').describe('Concrete benefit to the user, not completing a people database'),
        supporting_source_ids: z.array(z.string().min(1)).max(10).optional().describe('Recording evidence on at least two days for recurring people'),
      }).strict(),
      execute: (args, signal) => call('relabel_recording_speakers', args, signal),
    },
  ]
  if (opts.includeDailyEvidence) {
    writeTools.push({
      name: 'read_daily_evidence',
      description: 'Fetch the next Dream evidence page ONLY while next_page is not null. Pass completed_page after finishing the preceding page. Do NOT call once next_page is null.',
      schema: z.object({
        review_id: z.string().min(1),
        page: z.number().int().min(1),
        completed_page: z.number().int().min(1).optional(),
      }).strict(),
      execute: (args, signal) => call('read_daily_evidence', args, signal),
    })
  }
  return [...readTools, ...writeTools]
}

/** Memory-only MoMo tools for isolated Dream sessions (`readOnly=false`) and their recursive subagents (`readOnly=true`). */
export function momoMemorySessionTools(sessionId: string, readOnly: boolean): Tool[] {
  const cfg = loopbackBridge()
  if (!cfg) return []
  const call: BridgeCall = (op, args, signal) =>
    postBridge(cfg.url, cfg.data, { memory_session_id: sessionId, read_only: readOnly, op, args }, signal)
  return momoMemoryTools(call, { readOnly, includeDailyEvidence: !readOnly })
}

export function momoPimTools(host: ExecutorToolsHost, ticketId: string): Tool[] {
  const cfg = loopbackBridge()
  if (!cfg) return []
  const call: BridgeCall = async (op, args, signal) => {
    const current = host.store.tickets.get(ticketId)
    const assignment = current && runningAssignment(current)
    if (!current || !liveTicket(current) || current.attention || !assignment) throw new Error('Ticket is not running')
    return postBridge(cfg.url, cfg.data, { ticket_id: ticketId, assignment_id: assignment.id, op, args }, signal)
  }

  return [
    // ── Reminders (待办 / 提醒事项) ────────────────────────────────────────────
    {
      name: 'list_reminder_lists',
      description: 'List Apple Reminders lists on the Mac (synced via iCloud with iPhone).',
      schema: z.object({}).strict(),
      execute: (args, signal) => call('list_reminder_lists', args, signal),
    },
    {
      name: 'search_reminders',
      description: 'Search todos in Apple Reminders. Always search before creating, updating, completing, or deleting a reminder to avoid duplicates and find exact reminder_id.',
      schema: z.object({
        query: z.string().max(300).default(''),
        status: z.enum(['incomplete', 'completed', 'all']).default('incomplete'),
        list_name: z.string().max(200).default(''),
        list_id: z.string().max(200).default(''),
        limit: z.number().int().min(1).max(100).default(30),
      }).strict(),
      execute: (args, signal) => call('search_reminders', args, signal),
    },
    {
      name: 'read_reminder',
      description: 'Read full details of one Apple Reminder by reminder_id.',
      schema: z.object({ reminder_id: z.string().min(1).max(300) }).strict(),
      execute: (args, signal) => call('read_reminder', args, signal),
    },
    {
      name: 'create_reminder',
      description: 'Create a todo in Apple Reminders. due_at accepts ISO-8601 datetime (e.g. "2026-11-05T10:00:00+08:00") or date-only ("2026-11-05"). priority: 0=none, 1=high, 5=medium, 9=low.',
      schema: z.object({
        title: z.string().trim().min(1).max(500),
        due_at: z.string().max(64).default(''),
        notes: z.string().max(4000).default(''),
        priority: z.number().int().min(0).max(9).default(0),
        list_name: z.string().max(200).default(''),
        list_id: z.string().max(200).default(''),
        remind_at: z.string().max(64).default(''),
      }).strict(),
      execute: (args, signal) => call('create_reminder', args, signal),
    },
    {
      name: 'update_reminder',
      description: 'Update an existing Apple Reminder (title, due_at — pass "" to clear due date, notes, priority, list, or completed).',
      schema: z.object({
        reminder_id: z.string().min(1).max(300),
        title: z.string().trim().min(1).max(500).optional(),
        due_at: z.string().max(64).optional(),
        notes: z.string().max(4000).optional(),
        priority: z.number().int().min(0).max(9).optional(),
        list_name: z.string().max(200).optional(),
        list_id: z.string().max(200).optional(),
        completed: z.boolean().optional(),
      }).strict(),
      execute: (args, signal) => call('update_reminder', args, signal),
    },
    {
      name: 'complete_reminder',
      description: 'Mark an Apple Reminder completed (completed=true) or reopen it (completed=false).',
      schema: z.object({
        reminder_id: z.string().min(1).max(300),
        completed: z.boolean().default(true),
      }).strict(),
      execute: (args, signal) => call('complete_reminder', args, signal),
    },
    {
      name: 'delete_reminder',
      description: 'Delete an Apple Reminder by reminder_id.',
      schema: z.object({ reminder_id: z.string().min(1).max(300) }).strict(),
      execute: (args, signal) => call('delete_reminder', args, signal),
    },

    // ── Calendar (日历日程) ────────────────────────────────────────────────────
    {
      name: 'list_calendars',
      description: 'List Apple Calendar calendars and whether each allows modifications.',
      schema: z.object({}).strict(),
      execute: (args, signal) => call('list_calendars', args, signal),
    },
    {
      name: 'search_calendar_events',
      description: 'Search Apple Calendar events within a date range (ISO-8601 start_at / end_at; defaults to -24h..+14d).',
      schema: z.object({
        start_at: z.string().max(64).default(''),
        end_at: z.string().max(64).default(''),
        query: z.string().max(300).default(''),
        calendar_name: z.string().max(200).default(''),
        calendar_id: z.string().max(200).default(''),
        limit: z.number().int().min(1).max(100).default(30),
      }).strict(),
      execute: (args, signal) => call('search_calendar_events', args, signal),
    },
    {
      name: 'read_calendar_event',
      description: 'Read details of one Apple Calendar event by event_id.',
      schema: z.object({ event_id: z.string().min(1).max(300) }).strict(),
      execute: (args, signal) => call('read_calendar_event', args, signal),
    },
    {
      name: 'create_calendar_event',
      description: 'Create an event in Apple Calendar. start_at / end_at use ISO-8601 ("2026-11-05T14:00:00+08:00" or "2026-11-05" for all_day).',
      schema: z.object({
        title: z.string().trim().min(1).max(500),
        start_at: z.string().min(1).max(64),
        end_at: z.string().max(64).default(''),
        all_day: z.boolean().default(false),
        location: z.string().max(500).default(''),
        notes: z.string().max(4000).default(''),
        calendar_name: z.string().max(200).default(''),
        calendar_id: z.string().max(200).default(''),
        alert_minutes_before: z.number().int().min(0).max(10080).optional(),
      }).strict(),
      execute: (args, signal) => call('create_calendar_event', args, signal),
    },
    {
      name: 'update_calendar_event',
      description: 'Update an existing Apple Calendar event by event_id.',
      schema: z.object({
        event_id: z.string().min(1).max(300),
        title: z.string().trim().min(1).max(500).optional(),
        start_at: z.string().max(64).optional(),
        end_at: z.string().max(64).optional(),
        all_day: z.boolean().optional(),
        location: z.string().max(500).optional(),
        notes: z.string().max(4000).optional(),
        calendar_name: z.string().max(200).optional(),
        calendar_id: z.string().max(200).optional(),
      }).strict(),
      execute: (args, signal) => call('update_calendar_event', args, signal),
    },
    {
      name: 'delete_calendar_event',
      description: 'Delete an Apple Calendar event by event_id.',
      schema: z.object({ event_id: z.string().min(1).max(300) }).strict(),
      execute: (args, signal) => call('delete_calendar_event', args, signal),
    },

    // ── Notes (备忘录) ─────────────────────────────────────────────────────────
    {
      name: 'list_note_folders',
      description: 'List folders in Apple Notes.',
      schema: z.object({}).strict(),
      execute: (args, signal) => call('list_note_folders', args, signal),
    },
    {
      name: 'search_notes',
      description: 'Search Apple Notes by title or body text.',
      schema: z.object({
        query: z.string().max(300).default(''),
        folder_name: z.string().max(200).default(''),
        folder_id: z.string().max(200).default(''),
        limit: z.number().int().min(1).max(50).default(20),
      }).strict(),
      execute: (args, signal) => call('search_notes', args, signal),
    },
    {
      name: 'read_note',
      description: 'Read full plaintext content of an Apple Note by note_id.',
      schema: z.object({ note_id: z.string().min(1).max(500) }).strict(),
      execute: (args, signal) => call('read_note', args, signal),
    },
    {
      name: 'create_note',
      description: 'Create a memo in Apple Notes.',
      schema: z.object({
        title: z.string().trim().min(1).max(500),
        body: z.string().max(20000).default(''),
        folder_name: z.string().max(200).default(''),
        folder_id: z.string().max(200).default(''),
      }).strict(),
      execute: (args, signal) => call('create_note', args, signal),
    },
    {
      name: 'update_note',
      description: 'Update an existing Apple Note (set append=true to append body lines instead of replacing).',
      schema: z.object({
        note_id: z.string().min(1).max(500),
        title: z.string().trim().min(1).max(500).optional(),
        body: z.string().max(20000).optional(),
        append: z.boolean().default(false),
      }).strict(),
      execute: (args, signal) => call('update_note', args, signal),
    },
    {
      name: 'delete_note',
      description: 'Delete an Apple Note by note_id.',
      schema: z.object({ note_id: z.string().min(1).max(500) }).strict(),
      execute: (args, signal) => call('delete_note', args, signal),
    },

    // ── MoMo Today Todo List (今日待办 · Work & Life) ─────────────────────────
    {
      name: 'list_today_todos',
      description: 'Read MoMo\'s Today Todo List (Work & Life items shown on the iPhone/Mac Today tab, including carried-over and aging backlog items). Always call before creating, updating, completing, renewing, or dismissing a Today todo to avoid duplicates and locate exact todo_id.',
      schema: z.object({
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional().describe('Optional YYYY-MM-DD day; defaults to MoMo logical today.'),
        category: z.enum(['all', 'work', 'life']).default('all'),
        include_completed: z.boolean().default(true),
        include_dismissed: z.boolean().default(false),
      }).strict(),
      execute: (args, signal) => call('list_today_todos', args, signal),
    },
    {
      name: 'create_today_todo',
      description: 'Add an actionable Work or Life item to MoMo\'s Today Todo List (shown on the Today tab across Mac & iPhone; requires zero macOS permissions). Deduplicates open items by normalized title; confirmed items persist across refreshes and roll over across days.',
      schema: z.object({
        title: z.string().trim().min(1).max(120).describe('Concise verb-first todo title.'),
        category: z.enum(['work', 'life']).default('work'),
        detail: z.string().max(180).default('').describe('Optional concise context or acceptance note.'),
        due: z.string().max(40).default('').describe('Optional explicit time anchor (e.g. "今天", "今天 15:00", "本周五"); leave "" if unscheduled.'),
        source: z.string().max(32).default('MoMo').describe('Short natural source label such as "MoMo", "近期对话", "昨日录音", "飞书".'),
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional().describe('Optional YYYY-MM-DD day; defaults to MoMo logical today.'),
        status: z.enum(['confirmed', 'suggested']).default('confirmed'),
      }).strict(),
      execute: (args, signal) => call('create_today_todo', args, signal),
    },
    {
      name: 'update_today_todo',
      description: 'Update an existing item in MoMo\'s Today Todo List by todo_id (title, detail, due — pass "" to clear, category, source, status, completed, completion_hint — pass "" to clear, or day). Editing content promotes a suggested item to confirmed unless status="suggested" is explicitly passed.',
      schema: z.object({
        todo_id: z.string().min(1).max(120),
        title: z.string().trim().min(1).max(120).optional(),
        detail: z.string().max(180).optional(),
        due: z.string().max(40).optional(),
        category: z.enum(['work', 'life']).optional(),
        source: z.string().max(32).optional(),
        status: z.enum(['confirmed', 'suggested']).optional(),
        completed: z.boolean().optional(),
        completion_hint: z.string().max(24).optional().describe('Gentle hint when background evidence suggests the user may already have finished this offline (never silently auto-complete without confirmation).'),
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      }).strict(),
      execute: (args, signal) => call('update_today_todo', args, signal),
    },
    {
      name: 'complete_today_todo',
      description: 'Mark a MoMo Today Todo completed (completed=true) or reopen it (completed=false) by todo_id.',
      schema: z.object({
        todo_id: z.string().min(1).max(120),
        completed: z.boolean().default(true),
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      }).strict(),
      execute: (args, signal) => call('complete_today_todo', args, signal),
    },
    {
      name: 'dismiss_today_todo',
      description: 'Remove/dismiss a MoMo Today Todo by todo_id (also records negative feedback so auto-extraction will not re-suggest it).',
      schema: z.object({
        todo_id: z.string().min(1).max(120),
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      }).strict(),
      execute: (args, signal) => call('dismiss_today_todo', args, signal),
    },
    {
      name: 'renew_today_todo',
      description: 'Bring an aging carried-over Today Todo (carried_days > 3, in "之前未完成") back into today\'s active focus (resets carried_days to 0 and confirms it).',
      schema: z.object({
        todo_id: z.string().min(1).max(120),
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      }).strict(),
      execute: (args, signal) => call('renew_today_todo', args, signal),
    },
    {
      name: 'refresh_today_todos',
      description: 'Trigger holistic re-extraction ("重新梳理") of MoMo\'s Today Todo List from recent recordings, connectors, calendar, reminders, and notes while preserving confirmed, manual, completed, and dismissed items.',
      schema: z.object({
        day: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
        wait: z.boolean().default(false).describe('Set true to wait briefly (up to 18s) for refreshed items before returning.'),
      }).strict(),
      execute: (args, signal) => call('refresh_today_todos', args, signal),
    },

    // ── Shared Memory, Recordings, Connectors & People Tools ──────────────────
    ...momoMemoryTools(call, { readOnly: false }),
  ]
}
