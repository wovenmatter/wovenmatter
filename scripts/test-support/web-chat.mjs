import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// Run only in a new chat on the isolated --stand-in-runtime server. Every
// send targets that runtime, including the first turn that creates the chat.
export async function testChat(page) {
  const input = page.getByPlaceholder('Message Stand-in…')
  const button = name => page.getByRole('button', { name, exact: true })
  const response = text => page.locator('.msg-assistant').filter({ hasText: text }).first().waitFor()
  const send = async text => {
    await input.fill(text)
    await button('Send').click()
  }

  await send('Hello from the browser')
  await response('Turn 1: Hello from the browser')
  await send('Ask me:')
  await button('Blue').click()
  await response('You answered.')
  await send('hold until interrupted')
  await button('Stop').click()
  await button('Send').waitFor()

  const bytes = Buffer.from('a small file\n')
  await page.locator('.chat-composer input[type=file]').setInputFiles({
    name: 'example.txt', mimeType: 'text/plain', buffer: bytes
  })
  await send('With an attachment')
  await response('With an attachment')
  const heads = page.locator('.msg-turn-head')
  await heads.filter({ hasText: 'Stopped' }).first().waitFor()
  assert.doesNotMatch((await heads.allTextContents()).join(' '), /null|undefined/)
  await heads.first().click()
  await page.locator('.msg-turn-work:visible').getByText('Echo', { exact: true }).first().waitFor()
  await heads.first().click()
  const [download] = await Promise.all([
    page.waitForEvent('download'), button('Download example.txt').click()
  ])
  assert.deepEqual(await readFile(await download.path()), bytes)
  assert.equal(await page.locator('.chat-prompt').count(), 0)
}
