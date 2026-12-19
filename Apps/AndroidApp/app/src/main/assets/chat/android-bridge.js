(() => {
  'use strict';
  document.documentElement.dataset.platform = 'android';
  const IGNORED_EVENTS = new Set(['bubbleRegions', 'pressedBubble', 'syncEntryScroll', 'cancelEntryScroll']);
  // The shared renderer skips iOS geometry reporting on Android. Send only native copy data.
  document.addEventListener('pointerdown', event => {
    const target = event.target;
    const bubble = target instanceof Element && target.closest('.user-bubble[data-copy-text], .assistant .prose[data-copy-text]');
    const value = bubble ? {
      hit: true,
      messageID: bubble.dataset.messageId || '',
      copyText: bubble.dataset.copyText || '',
      codeText: target.closest('.code-wrap')?.querySelector('code')?.textContent || ''
    } : { hit: false };
    window.AndroidChat?.postMessage(JSON.stringify({ type: 'androidCopyTarget', value }));
  }, true);
  const forward = (bridgeName) => (value) => {
    if (bridgeName === 'AndroidChat' && IGNORED_EVENTS.has(value?.type)) return;
    const target = window[bridgeName];
    if (target && target.postMessage) {
      target.postMessage(JSON.stringify(value));
    }
  };
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.webkit.messageHandlers.chat = { postMessage: forward('AndroidChat') };
  window.webkit.messageHandlers.doc = { postMessage: forward('AndroidDoc') };
  window.webkit.messageHandlers.story = { postMessage: forward('AndroidStory') };
})();
