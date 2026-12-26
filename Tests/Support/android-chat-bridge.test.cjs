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
  chat.postMessage({ type: 'replyToMessage', value: { sessionID: 's1', messageID: 'm1', role: 'assistant', text: 'hello' } });
  doc.postMessage({ type: 'open' });
  story.postMessage({ type: 'share' });
  assert.deepEqual(messages, [
    ['chat', { type: 'androidCopyTarget', value: { hit: true, messageID: 'm1', copyText: 'reply', codeText: 'code' } }],
    ['chat', { type: 'androidCopyTarget', value: { hit: false } }],
    ['chat', { type: 'messageFeedback' }],
    ['chat', { type: 'replyToMessage', value: { sessionID: 's1', messageID: 'm1', role: 'assistant', text: 'hello' } }],
    ['doc', { type: 'open' }], ['story', { type: 'share' }],
  ]);
  assert.equal(document.documentElement.dataset.platform, 'android');
});

test('Android chat.js enables quote-reply action trigger and popoverReply on data-platform=android', () => {
  const iosChat = fs.readFileSync(
    path.resolve(__dirname, '../../Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js'),
    'utf8',
  );
  const androidChat = fs.readFileSync(path.join(assets, 'chat.js'), 'utf8');
  assert.equal(androidChat, iosChat, 'Android and iOS chat.js must stay byte-identical');

  // Execute the real isActionTriggerEligiblePart and openReactionPopoverFor reply gate logic under data-platform="android".
  const triggerSrc = androidChat.match(/function isActionTriggerEligiblePart\([\s\S]*?\n  \}/);
  const canShowSrc = androidChat.match(/const canShowReply\s*=\s*[^;]+;/);
  assert.ok(triggerSrc, 'isActionTriggerEligiblePart must exist in chat.js');
  assert.ok(canShowSrc, 'canShowReply declaration must exist in openReactionPopoverFor');

  const harness = `
    const document = { documentElement: { dataset: { platform: 'android' } } };
    const isAndroidPlatform = () => document.documentElement.dataset.platform === 'android';
    const isSettledAssistantPart = () => true;
    const hasReplyableProse = (text) => typeof text === 'string' && text.trim().length > 0;
    let latest = { chatFeedbackSupported: true };
    ${triggerSrc[0]}
    function evalCanShowReply(copyText) {
      ${canShowSrc[0]}
      return canShowReply;
    }
    const results = {
      triggerFeedbackOn: isActionTriggerEligiblePart({}, { text: 'Hello from MoMo' }),
      canShowFeedbackOn: evalCanShowReply('Hello from MoMo'),
      canShowEmpty: evalCanShowReply('   '),
    };
    latest = { chatFeedbackSupported: false };
    results.triggerFeedbackOff = isActionTriggerEligiblePart({}, { text: 'Hello from MoMo' });
    results.triggerFeedbackOffEmpty = isActionTriggerEligiblePart({}, { text: '   ' });
    results.canShowFeedbackOff = evalCanShowReply('Hello from MoMo');
    results;
  `;
  const results = vm.runInNewContext(harness);
  assert.equal(results.triggerFeedbackOn, true);
  assert.equal(results.canShowFeedbackOn, true);
  assert.equal(results.canShowEmpty, false);
  assert.equal(results.triggerFeedbackOff, true, 'Android must still allow Reply trigger when chatFeedbackSupported is false');
  assert.equal(results.triggerFeedbackOffEmpty, false);
  assert.equal(results.canShowFeedbackOff, true, 'Android must show Reply in popover when chatFeedbackSupported is false');
});
