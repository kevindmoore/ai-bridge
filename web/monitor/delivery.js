// Completion delivery: separate, timestamped stages from "execution
// completed" to "next cycle" (summary `delivery`). MonitorDelivery is pure
// (unit-tested with `node --test`); DeliveryUI patches the DOM in place. A
// stage is green only when its destination confirmed it: GitHub
// publication or a task's fetch is never shown as delivery to you.
'use strict';

const MonitorDelivery = (() => {
  const STATE = {
    done: ['Done', 'completed'],
    missing: ['Missing', 'failed'],
    pending: ['Pending', 'unknown'],
    none: ['None', 'unknown'],
    failed: ['Failed', 'failed'],
    waiting: ['Waiting', 'unknown'],
    uncertain: ['Uncertain', 'warn'],
    not_needed: ['Not needed', 'cancelled'],
    mac_only: ['This Mac only', 'unknown'],
    accepted: ['Accepted', 'completed'],
    correction: ['Correction requested', 'warn'],
    not_met: ['Acceptance not met', 'warn'],
    launched: ['Launched', 'completed'],
    authorized: ['Authorized, not launched', 'warn'],
    ready: ['Proposed and authorized, ready', 'warn'],
    owner_recovery_required: ['Cancelled — awaiting owner decision', 'warn'],
    owner_judgment: ['Awaiting owner decision', 'warn'],
    blocked_protected: ['Blocked: protected operation', 'warn'],
    unverified: ['Not confirmed', 'unknown'],
    unconfirmed: ['Delivery unconfirmed', 'warn'],
    delivered: ['Delivered', 'completed'],
    superseded: ['Historical, not sent', 'cancelled'],
    owner_approval_required: ['Owner approval required', 'warn'],
    blocked: ['Blocked', 'warn'],
    active: ['Active', 'completed'],
    expired: ['Expired', 'warn'],
  };

  function label(stage) {
    return STATE[stage.state] || [String(stage.state), 'unknown'];
  }

  /// One line: did ChatGPT receive the completion, by the Bridge's records.
  function received(d) {
    const by = (id) => (d.stages || []).find((s) => s.id === id) || {};
    if (by('review').state && by('review').state !== 'pending') return 'ChatGPT received it: a review is recorded';
    if (by('delivered').state === 'done') return 'ChatGPT received it: the message is confirmed in your conversation';
    return 'Not confirmed as received by ChatGPT yet';
  }

  return { STATE, label, received };
})();

if (typeof module !== 'undefined') module.exports = MonitorDelivery;

const DeliveryUI = (() => {
  const $ = (id) => document.getElementById(id);
  const M = MonitorDelivery;

  function row(st) {
    const li = R.el('li', 'milestone');
    const [text, status] = M.label(st);
    li.append(R.el('span', `pill ${R.statusClass(status)}`, text), R.el('span', 'm-title', st.label));
    const meta = [st.at ? R.fmtDateTime(st.at) : '', st.detail || ''].filter(Boolean).join(' · ');
    li.append(R.el('div', 'm-detail muted', meta));
    return li;
  }

  function render(s) {
    const d = s.delivery;
    D.hide($('delivery'), !d);
    if (!d) return;
    D.text($('delivery-received'), M.received(d));
    D.text($('delivery-blocker'), d.blocker ? `Blocker: ${d.blocker}` : '');
    D.hide($('delivery-blocker'), !d.blocker);
    D.keyed($('delivery-stages'), d.stages || [], (x) => x.id, row);
    D.text($('delivery-note'), d.note || '');
  }

  return { render };
})();
