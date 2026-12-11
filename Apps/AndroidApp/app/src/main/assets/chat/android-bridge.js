(() => {
  'use strict';
  const forward = (bridgeName) => (value) => {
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
