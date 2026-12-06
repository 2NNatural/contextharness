import type { Register } from 'claude-code'

const DESCRIPTION =
  "Compact this conversation's context at the end of the current turn. Call it at natural breakpoints (a task finished, switching topics) when the context is large and the earlier detail is no longer needed verbatim. Don't call it if you still need exact earlier content. Optional `focus`: what the summary must preserve."

// Module-level state: a reload mid-turn is rare, so this is not persisted.
let pending: { focus?: string } | undefined

// Fires once: clears pending first, then runs /compact (not awaited).
async function trySubmit($: any): Promise<void> {
  if (pending === undefined) return
  const { focus } = pending
  pending = undefined
  void $.command
    .run({ command: 'compact', args: focus ?? '' })
    .catch(() => {})
}

// Detached: wait, then try; a no-op if another trigger already fired.
function later($: any, ms: number): void {
  $.session.waitUntil($.clock.sleep(ms).then(() => trySubmit($)), { label: 'self-compact' })
}

export const register: Register = (on) => {
  on('session.start', async ($, e, next) => {
    await $.tool.register({
      name: 'compact_context',
      description: DESCRIPTION,
      isDeferred: false,
      inputSchema: {
        type: 'object',
        properties: { focus: { type: 'string', description: 'What the summary must preserve.' } },
      },
    })
    return next(e)
  })

  on('tool.call', { tool: 'mcp__self-compact__compact_context' }, async ($, e) => {
    pending = { focus: typeof e.focus === 'string' && e.focus.trim() ? e.focus.trim() : undefined }
    later($, 2000)
    return { result: 'Compaction queued: /compact will run when this turn ends.' }
  })

  on('session.append', async ($, e, next) => {
    if (pending !== undefined && (e as any).door === 'response') later($, 500)
    return next(e)
  })
}
