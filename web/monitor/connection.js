// Connection tab: separate facts for the bridge process, the MCP endpoint,
// the tunnel, authenticated ChatGPT requests and Claude executions, plus a
// sanitized recent-MCP-activity list. Rows are patched in place.
'use strict';

const Connection = (() => {
  const { el, text, keyed, slot, pill } = D;

  const KIND_LABEL = {
    bridge_start: 'Bridge started',
    probe: 'Unauthenticated probe (normal)',
    rejected: 'Token rejected (HTTP 401)',
    initialize: 'ChatGPT connected (initialize)',
    tool: 'Tool call',
  };

  function kv(rows) {
    return (row) => {
      const tr = el('tr');
      tr.append(el('td', 'muted', row.label), el('td'));
      update(tr, row);
      return tr;
    };
  }

  function update(tr, row) {
    pill(tr.lastElementChild, row.value, row.status);
  }

  function render(d, overview) {
    const tab = document.getElementById('tab-connection');
    const badge = document.getElementById('conn-badge');
    const level = d.verdict ? d.verdict.level : 'ok';
    badge.hidden = level === 'ok';
    text(badge, level === 'error' ? '!' : '?');
    keyed(slot(tab, 'verdict'), (d.verdict ? d.verdict.messages : []), (m) => m.text, (m) => {
      const it = el('div', `item verdict-${m.level}`);
      it.append(R.pill(m.level, m.level === 'warn' ? 'warn' : m.level === 'error' ? 'failed' : 'info'), document.createTextNode(' ' + m.text));
      return it;
    });
    const a = d.mcp_auth || {};
    const o = d.oauth || {};
    const pub = d.public_endpoint;
    const running = overview && overview.active_executions ? overview.active_executions.length : 0;
    const rows = [
      { label: 'Bridge process', value: d.local_bridge.ok ? 'running' : `not responding (${d.local_bridge.error || d.local_bridge.status})`, status: d.local_bridge.ok ? 'completed' : 'failed' },
      { label: 'MCP endpoint', value: d.local_mcp.detail, status: d.local_mcp.ok ? 'completed' : 'failed' },
      { label: 'Tunnel process', value: !d.tunnel.configured ? 'not configured' : d.tunnel.running ? 'running' : 'NOT running', status: !d.tunnel.configured ? null : d.tunnel.running ? 'completed' : 'failed' },
      { label: 'Public URL', value: d.tunnel.public_url ? `${d.tunnel.public_url}/mcp` : '—' },
      { label: 'Public reachability', value: !pub ? 'not checked' : pub.reachable ? `reachable from this Mac (${pub.ms} ms, ${R.fmtTime(pub.checked_at)})` : `not reachable from this Mac: ${pub.error || 'HTTP ' + pub.status}`, status: !pub ? null : pub.reachable ? 'completed' : 'warn' },
      { label: 'Authenticated ChatGPT requests', value: a.last_authenticated_at ? `last ${UI.ago(a.last_authenticated_at)} by ${a.last_authenticated_client} (${a.authenticated_requests} since bridge start)` : 'none since bridge start', status: a.last_authenticated_at ? 'completed' : null },
      { label: 'Last rejected token', value: a.last_rejected_at ? `${UI.ago(a.last_rejected_at)}: ${String(a.last_rejected_reason).replace('_', ' ')}` : 'none', status: a.rejected_since_last_success > 0 ? 'warn' : null },
      { label: 'Token refresh', value: o.last_refresh_ok_at ? `succeeded ${UI.ago(o.last_refresh_ok_at)}` : 'none since bridge start' },
      { label: 'Live tokens', value: `${o.live_access_tokens ?? '—'} access, ${o.live_refresh_tokens ?? '—'} refresh` },
      { label: 'Reauthorization required', value: d.reauthorization_required === true ? 'yes: reconnect the ChatGPT plugin' : d.reauthorization_required === false ? 'no' : 'unknown', status: d.reauthorization_required === true ? 'failed' : null },
      { label: 'Claude executions', value: running ? `${running} running` : 'none running (the bridge is still connected)', status: running ? 'running' : null },
    ];
    keyed(slot(tab, 'table', 'table', 'list kv'), rows, (r) => r.label, kv(rows), update);
    if (!tab.querySelector('[data-slot="recheck"]')) {
      const b = slot(tab, 'recheck', 'button', 'link');
      b.textContent = 'Re-check public URL';
      b.addEventListener('click', () => window.refreshDiagnostics(true));
    }
    activity(tab, overview);
  }

  /// Recent MCP activity (tool names, outcomes, times; never arguments).
  function activity(tab, overview) {
    const list = ((overview && overview.mcp_recent) || []).slice().reverse();
    text(slot(tab, 'act-h', 'h4'), 'Recent MCP activity');
    text(slot(tab, 'act-note', 'div', 'note'), list.length
      ? 'Read-only requests (status, results) do not mean Claude is working; only a run_claude_task that created an execution does.'
      : 'No MCP activity recorded yet.');
    keyed(slot(tab, 'act', 'table', 'list'), list, (x) => `${x.kind}|${x.tool || x.reason || ''}|${x.at}`, (x) => {
      const tr = el('tr');
      const what = x.kind === 'tool' ? x.tool : KIND_LABEL[x.kind] || x.kind;
      const result = x.kind === 'tool'
        ? `${x.outcome}${x.ms != null ? ` · ${x.ms} ms` : ''}${x.execution_id ? ` → started ${x.execution_id}` : ''}`
        : x.kind === 'initialize' ? (x.client || '') : x.reason ? String(x.reason).replace('_', ' ') : '';
      tr.append(el('td', 'num', R.fmtTime(x.at)), el('td', 'mono', what),
        el('td', null, `${result}${x.count > 1 ? ` (×${x.count})` : ''}`));
      return tr;
    });
  }

  return { render, activity };
})();
