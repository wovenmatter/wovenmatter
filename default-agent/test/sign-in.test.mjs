import test from 'node:test';
import assert from 'node:assert/strict';
import { loginMethod } from '../src/control.mjs';

// The choice pi-ai's ChatGPT sign-in offers.
const chatGPT = [
  { id: 'browser', label: 'Browser login (default)' },
  { id: 'device_code', label: 'Device code login (headless)' },
];

test('a sign-in from a browser on this machine uses the regular browser sign-in', () => {
  assert.equal(loginMethod(chatGPT, { browser: true }), 'browser');
});

test('a sign-in from anywhere else uses the headless device code sign-in', () => {
  assert.equal(loginMethod(chatGPT, { browser: false }), 'device_code');
  assert.equal(loginMethod([...chatGPT].reverse(), { browser: false }), 'device_code');
});

test('a choice with no headless method takes its first', () => {
  assert.equal(loginMethod([{ id: 'one', label: 'One' }, { id: 'two', label: 'Two' }], { browser: false }), 'one');
});
