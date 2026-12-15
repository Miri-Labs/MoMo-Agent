const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const chat = path.resolve(__dirname, '../../Apps/AndroidApp/app/src/main/assets/chat');
const marked = require(path.join(chat, 'vendor/marked.js'));
let uriPolicy;
const window = {};
const document = {
  documentElement: { dataset: {} },
  querySelector: () => ({ replaceChildren() {} }),
  createElement: () => ({ content: { querySelectorAll: () => [] } }),
  addEventListener() {},
};
vm.runInNewContext(fs.readFileSync(path.join(chat, 'markdown-document.js'), 'utf8'), {
  window, document, marked,
  DOMPurify: { sanitize(html, options) { uriPolicy = options.ALLOWED_URI_REGEXP; return html; } },
});

test('wiki links survive the configured URI policy and escape display text', () => {
  window.MoMoMarkdownDocument.render({ markdown: '[[note]]' });
  const html = marked.parse('Read [[a b/C++.md#heading|<note>]] or [[a b/C++.md]]');
  const address = 'momoagent://memory/a%20b%2FC%2B%2B.md';
  assert.ok(html.includes(`<a href="${address}">&lt;note&gt;</a>`));
  assert.ok(html.includes(`<a href="${address}">C++</a>`));
  assert.match(address, uriPolicy);
  assert.match('momoagent://source/id', uriPolicy);
  for (const url of ['momoagent://memory.evil/note', 'momoagent://other/note', 'javascript:alert(1)', 'file:///local']) {
    assert.doesNotMatch(url, uriPolicy);
  }
});

test('wiki syntax stays literal inside code', () => {
  const html = marked.parse('`[[example]]`\n\n```\n[[example]]\n```');
  assert.doesNotMatch(html, /momoagent:/);
  assert.match(html, /\[\[example\]\]/);
});
