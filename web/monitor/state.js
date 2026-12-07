// Pure dashboard logic with no DOM access, so it can be unit-tested with
// `node --test`: event de-duplication, stale-response guards, execution
// following, search matching, section change detection and preferences.
'use strict';

const MonitorState = (() => {
  /// Accepts each event sequence number once, in order.
  function seqFilter() {
    let last = -1;
    return {
      accept(seq) {
        if (typeof seq !== 'number' || seq <= last) return false;
        last = seq;
        return true;
      },
      get last() { return last; },
      reset() { last = -1; },
    };
  }

  /// Latest-request-wins guard: a response is applied only if no newer
  /// request of the same kind (or a selection change) happened meanwhile.
  function requestGuard() {
    const tokens = new Map();
    return {
      begin(kind) {
        const t = (tokens.get(kind) || 0) + 1;
        tokens.set(kind, t);
        return t;
      },
      isCurrent(kind, token) { return tokens.get(kind) === token; },
      invalidateAll() { for (const k of tokens.keys()) tokens.set(k, tokens.get(k) + 1); },
    };
  }

  /// Which execution to show after an overview update, or null to keep the
  /// current one. Follows a new active execution of the *selected project*
  /// only when following is enabled and the user has not pinned one.
  function nextExecution({ overview, projectId, current, follow, pinned }) {
    const p = overview && overview.projects.find((x) => x.id === projectId);
    if (!p) return null;
    if (!current) {
      return p.active_execution || (p.executions[0] && p.executions[0].id) || null;
    }
    if (!follow || pinned) return null;
    if (p.active_execution && p.active_execution !== current) return p.active_execution;
    const newest = p.executions[0];
    const cur = p.executions.find((e) => e.id === current);
    if (!p.active_execution && newest && cur && newest.id !== current &&
        newest.created_at > cur.created_at) {
      return newest.id;
    }
    return null;
  }

  /// A newer running execution exists for the project being viewed.
  function newerActive(overview, projectId, current) {
    const p = overview && overview.projects.find((x) => x.id === projectId);
    return p && p.active_execution && p.active_execution !== current ? p.active_execution : null;
  }

  /// Lower-cased searchable text for an event.
  function searchText(ev) {
    return [ev.title, ev.tool, ev.target, ev.detail, ev.agent, ev.kind, ev.cat]
      .filter(Boolean).join('\n').toLowerCase();
  }

  /// Every whitespace-separated term must occur somewhere in the text.
  function matches(text, query) {
    const q = (query || '').trim().toLowerCase();
    if (!q) return true;
    return q.split(/\s+/).every((term) => text.includes(term));
  }

  /// JSON signature per summary section; renderers run only for sections
  /// whose signature changed since the last summary.
  function changedSections(prev, next, sections) {
    const out = [];
    for (const [name, pick] of Object.entries(sections)) {
      const sig = JSON.stringify(pick(next));
      if (!prev || prev[name] !== sig) out.push(name);
      if (prev) prev[name] = sig;
    }
    return out;
  }

  function prefs(storage) {
    const read = (k, d) => {
      try { const v = storage && storage.getItem(`monitor.${k}`); return v === null || v === undefined ? d : JSON.parse(v); } catch (_) { return d; }
    };
    const write = (k, v) => { try { storage && storage.setItem(`monitor.${k}`, JSON.stringify(v)); } catch (_) { /* private mode */ } };
    return { read, write };
  }

  return { seqFilter, requestGuard, nextExecution, newerActive, searchText, matches, changedSections, prefs };
})();

if (typeof module !== 'undefined') module.exports = MonitorState;
