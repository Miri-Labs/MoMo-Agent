const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const assets = path.resolve(__dirname, '../../Apps/AndroidApp/app/src/main/assets/chat');

test('Android copy targets do not depend on iOS geometry events', () => {
  const messages = [];
  const send = name => ({ postMessage: json => messages.push([name, JSON.parse(json)]) });
  const window = { AndroidChat: send('chat'), AndroidDoc: send('doc'), AndroidStory: send('story') };
  let press;
  const document = {
    documentElement: { dataset: {} },
    addEventListener(type, listener) { if (type === 'pointerdown') press = listener; },
  };
  class Element {
    closest(selector) {
      if (selector === '.code-wrap') return { querySelector: () => ({ textContent: 'code' }) };
      return { dataset: { messageId: 'm1', copyText: 'reply' } };
    }
  }
  vm.runInNewContext(fs.readFileSync(path.join(assets, 'android-bridge.js'), 'utf8'), { window, document, Element });
  const { chat, doc, story } = window.webkit.messageHandlers;
  for (const type of ['pressedBubble', 'bubbleRegions', 'syncEntryScroll']) chat.postMessage({ type });
  press({ target: new Element() });
  press({ target: null });
  chat.postMessage({ type: 'messageFeedback' });
  doc.postMessage({ type: 'open' });
  story.postMessage({ type: 'share' });
  assert.deepEqual(messages, [
    ['chat', { type: 'androidCopyTarget', value: { hit: true, messageID: 'm1', copyText: 'reply', codeText: 'code' } }],
    ['chat', { type: 'androidCopyTarget', value: { hit: false } }],
    ['chat', { type: 'messageFeedback' }], ['doc', { type: 'open' }], ['story', { type: 'share' }],
  ]);
});
