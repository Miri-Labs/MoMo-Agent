// Older Android System WebViews can load the shared renderer before receiving
// the corresponding Chromium DOM and ECMAScript updates.
(() => {
  if (!Element.prototype.replaceChildren) {
    Object.defineProperty(Element.prototype, 'replaceChildren', {
      configurable: true, writable: true,
      value(...nodes) {
        const content = document.createDocumentFragment();
        content.append(...nodes);
        this.textContent = '';
        this.appendChild(content);
      },
    });
  }
  if (!Array.prototype.at) {
    Object.defineProperty(Array.prototype, 'at', {
      configurable: true, writable: true,
      value(index) {
        const offset = Math.trunc(Number(index)) || 0;
        return this[offset < 0 ? this.length + offset : offset];
      },
    });
  }
  if (!Array.prototype.findLastIndex) {
    Object.defineProperty(Array.prototype, 'findLastIndex', {
      configurable: true, writable: true,
      value(predicate, thisArg) {
        if (typeof predicate !== 'function') throw new TypeError('predicate must be a function');
        for (let i = this.length - 1; i >= 0; i -= 1) {
          if (predicate.call(thisArg, this[i], i, this)) return i;
        }
        return -1;
      },
    });
  }
  if (!Array.prototype.findLast) {
    Object.defineProperty(Array.prototype, 'findLast', {
      configurable: true, writable: true,
      value(predicate, thisArg) {
        const index = Array.prototype.findLastIndex.call(this, predicate, thisArg);
        return index >= 0 ? this[index] : undefined;
      },
    });
  }
  if (!Object.hasOwn) {
    Object.defineProperty(Object, 'hasOwn', {
      configurable: true, writable: true,
      value: (object, key) => Object.prototype.hasOwnProperty.call(object, key),
    });
  }
})();
