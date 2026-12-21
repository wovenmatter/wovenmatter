import assert from 'node:assert/strict'
import { test } from 'node:test'
import { draftChoices, follow, Transcript } from '../../web/chat-state.js'

test('a session snapshot precedes live events, including events received before its reply', async () => {
  const log = []
  let send, end
  const stop = follow(async (method, params, event, machineID, onEnd) => {
    assert.equal(method, 'session.subscribe')
    assert.deepEqual(params, { sessionID: 'selected' })
    assert.equal(machineID, 'owner')
    send = event
    end = onEnd
    send('early')
    return { result: 'snapshot', close: () => log.push('close') }
  }, 'session.subscribe', { sessionID: 'selected' }, 'owner',
  snapshot => log.push(snapshot), event => log.push(event), () => log.push('unexpected end'))
  await Promise.resolve()
  send('live')
  stop()
  send('stale')
  end()
  assert.deepEqual(log, ['snapshot', 'early', 'live', 'close'])
})

test('leaving a chat drops a late snapshot and unsubscribes', async () => {
  const log = []
  const stop = follow(async () => ({ result: 'snapshot', close: () => log.push('closed') }),
    'session.subscribe', {}, 'owner', () => log.push('stale'), () => {}, () => {})
  stop()
  await Promise.resolve()
  assert.deepEqual(log, ['closed'])
})

test('paging does not disturb live tools or duplicate the item a stream finishes', () => {
  const block = { id: 'work', sequence: 2, sequences: [2, 3] }
  const message = { id: 'message', sequence: 4, content: { type: 'userMessage', text: 'Example' } }
  const rows = new Transcript({ start: 4, items: [message], work: [] })
  const call = { name: 'inspect', start: { after: 4, order: 1 } }
  rows.apply({ type: 'itemStarted', item: { id: 'tool', content: { type: 'toolCall', call } } })
  rows.apply({ type: 'toolOutput', itemID: 'tool', delta: 'first ' })
  rows.apply({ type: 'toolActivity', itemID: 'tool', call: { ...call, title: 'Reading' } })
  rows.apply({ type: 'toolOutput', itemID: 'tool', delta: 'second' })
  rows.apply({ type: 'itemStarted', item: { id: 'reply', content: { type: 'assistantMessage', text: '' } } })
  rows.apply({ type: 'text', itemID: 'reply', delta: 'Here' })
  rows.apply({ type: 'text', itemID: 'reply', delta: ' it is' })
  rows.prepend({ start: 1, items: [{ id: 'first', sequence: 1 }], work: [block] })
  assert.equal(rows.start, 1)
  assert.equal(rows.rows.get('reply').content.text, 'Here it is')
  assert.equal(rows.rows.get('tool').content.call.output, 'first second')
  rows.apply({ type: 'itemFinished', item: { ...rows.rows.get('reply'), sequence: 5 } })
  rows.apply({ type: 'itemFinished', item: { ...rows.rows.get('tool'), sequence: 6 } })
  rows.apply({ type: 'itemStarted', item: { id: 'abandoned', content: { type: 'assistantMessage', text: '' } } })
  rows.apply({ type: 'itemDropped', itemID: 'abandoned' })
  assert.deepEqual(rows.ordered().map(item => item.id), ['first', 'work', 'message', 'tool', 'reply'])
  assert.equal(rows.rows.get('message'), message)
})

test('new chat choices use the selected machine and respect unavailable models and levels', () => {
  const settings = {
    'lastChoices.piDurable': { model: 'remote', thinking: 'high' },
    'agentDefaults.piDurable': { tools: ['timers'] },
    'agentDefaults.piDurable.home': { model: 'local', tools: [] }
  }
  const available = { models: [{ id: 'local' }] }
  const choices = draftChoices('piDurable', 'home', settings, available, {})
  assert.equal(choices.model, 'local')
  assert.deepEqual(choices.tools, [])
  assert.equal(choices.thinking, undefined)
  const other = draftChoices('piDurable', 'other', settings, available, {})
  assert.equal(other.model, undefined)
  assert.deepEqual(other.tools, ['timers'])
  const options = { models: [{ id: 'remote' }], modelThinkingLevels: { remote: [{ id: 'low' }] } }
  assert.equal(draftChoices('piDurable', 'home', settings, options, { model: 'remote' }).thinking, undefined)
  const chosen = draftChoices('piDurable', 'home', settings, options, { model: 'remote', thinking: 'low' })
  assert.equal(chosen.model, 'remote')
  assert.equal(chosen.thinking, 'low')
})
