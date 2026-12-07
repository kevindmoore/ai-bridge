// Minimal in-place DOM patching. Routine updates change only the text,
// classes and child nodes whose values actually changed; existing nodes
// (and their scroll position, open <details> and focus) are kept.
'use strict';

const D = (() => {
  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined && text !== null) n.textContent = String(text);
    return n;
  }

  /// Sets text only when it differs (no layout work when unchanged).
  function text(node, value) {
    const v = value === undefined || value === null ? '' : String(value);
    if (node.textContent !== v) node.textContent = v;
    return node;
  }

  function cls(node, value) {
    if (node.className !== value) node.className = value;
    return node;
  }

  function hide(node, hidden) {
    if (node.hidden !== hidden) node.hidden = hidden;
  }

  /// One reusable pill inside [host]; neutral when there is no status, so
  /// the element is never swapped for plain text and back.
  function pill(host, label, status) {
    let p = host.firstElementChild;
    if (!p || !p.classList.contains('pill')) {
      host.textContent = '';
      p = el('span');
      host.append(p);
    }
    text(p, label);
    cls(p, `pill ${status ? R.statusClass(status) : 's-neutral'}`);
  }

  /// Reconciles [container]'s children with [items] by key. New items are
  /// created, changed items updated in place, missing ones removed, and
  /// nodes are moved only when their position actually changed.
  function keyed(container, items, keyOf, create, update) {
    const existing = new Map();
    for (const c of Array.from(container.children)) {
      if (c.dataset && c.dataset.key !== undefined) existing.set(c.dataset.key, c);
    }
    const seen = new Set();
    let prev = null;
    for (const item of items) {
      const key = String(keyOf(item));
      seen.add(key);
      const sig = JSON.stringify(item);
      let node = existing.get(key);
      if (!node) {
        node = create(item);
        node.dataset.key = key;
        node._sig = sig;
      } else if (node._sig !== sig) {
        if (update) update(node, item);
        else morph(node, create(item));
        node._sig = sig;
      }
      const want = prev ? prev.nextSibling : container.firstChild;
      if (node !== want) container.insertBefore(node, want);
      prev = node;
    }
    for (const [key, node] of existing) if (!seen.has(key)) node.remove();
  }

  /// Makes [target] look like [source] by patching classes, titles and
  /// text in place; nodes are only added or removed where the structure
  /// really differs. Event listeners on [target] are kept.
  function morph(target, source) {
    if (target.className !== source.className) target.className = source.className;
    if ((target.title || '') !== (source.title || '')) target.title = source.title || '';
    const a = Array.from(target.childNodes), b = Array.from(source.childNodes);
    for (let i = 0; i < b.length; i++) {
      const t = a[i], n = b[i];
      if (!t) { target.append(n.cloneNode(true)); continue; }
      if (t.nodeType !== n.nodeType || t.nodeName !== n.nodeName) {
        target.replaceChild(n.cloneNode(true), t);
      } else if (t.nodeType === 3) {
        if (t.nodeValue !== n.nodeValue) t.nodeValue = n.nodeValue;
      } else if (t.nodeName === 'DETAILS') {
        const open = t.open;
        morph(t, n);
        t.open = open; // Keep the user's expanded state.
      } else {
        morph(t, n);
      }
    }
    for (let i = a.length - 1; i >= b.length; i--) a[i].remove();
  }

  /// A child container created once per host and reused afterwards.
  function slot(host, name, tag = 'div', className) {
    let n = host.querySelector(`:scope > [data-slot="${name}"]`);
    if (!n) {
      n = el(tag, className);
      n.dataset.slot = name;
      host.append(n);
    }
    return n;
  }

  return { el, text, cls, hide, pill, keyed, slot, morph };
})();
