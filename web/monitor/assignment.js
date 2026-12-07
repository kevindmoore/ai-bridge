// Deterministic suggestions only. The owner confirms/edits them before launch.
'use strict';
const DevelopmentInstructions = (() => {
  const routineScope = 'Ordinary application and test code, tests and analyzers, documented corrections and eligible next milestones within this objective. All listed protected operations are excluded.';
  const objectiveHeading = '## Development objective';
  const scopeHeading = '## Allowed routine operations';
  function display(effort, suggested = '') {
    return effort.objective || effort.scope
      ? `${objectiveHeading}\n${effort.objective || ''}\n\n${scopeHeading}\n${effort.scope || ''}`
      : suggested;
  }
  function map(text, effort = {}) {
    const value = text.trim();
    const scope = effort.scope || routineScope;
    const normalize = value => value.replace(/\r\n?/g, '\n').trim();
    const lines = value.split(/\r?\n/);
    const objectives = lines.filter(line => line === objectiveHeading).length;
    const scopes = lines.filter(line => line === scopeHeading).length;
    let objective = value;
    if (objectives || scopes) {
      const divider = lines.indexOf(scopeHeading);
      if (objectives !== 1 || scopes !== 1 || lines[0] !== objectiveHeading || divider <= 1)
        return { error: 'The saved descriptions are ambiguous. Keep one Development objective section followed by one Allowed routine operations section, or write one complete description without those headings. Current authority is unchanged.' };
      objective = lines.slice(1, divider).join('\n').trim();
      if (normalize(lines.slice(divider + 1).join('\n')) !== normalize(scope))
        return { error: 'These instructions change the saved operation scope. Clarify the intended permission change through the existing owner-decision workflow; current authority is unchanged.' };
    }
    if (objective.length < 5) return { error: 'Describe the development effort before continuing.' };
    return { objective, scope };
  }
  return { display, map, routineScope };
})();

const AssignmentDraft = (() => {
  const label = (s) => s.replace(/^\d+[.)]\s*/, '').replace(/\*\*/g, '').replace(/:\s*$/, '').trim().toLowerCase();
  const workstream = /^workstream\s+[a-z0-9]+\s*[—–:-]\s*/i;
  const kind = (s) => {
    const name = label(s).replace(workstream, '').replace(/^final(?: milestone)?\s+/, '');
    if (/^(primary )?objective$/.test(name)) return 'objective';
    if (/^(?:(?:measurable )?acceptance[ _-]criteria|acceptance (?:and rollback|requirements)|success criteria|definition of done|completion criteria|exit criteria)$/.test(name)) return 'acceptance_criteria';
    return null;
  };
  const item = /^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s*)?/;
  const boundary = /^(?:restrictions|constraints|deliverables|rollback(?: plan| conditions)?|non-goals)$/;
  function requirements(value) {
    const items = [];
    for (const line of value.split('\n')) {
      if (!line.trim() || /^Acceptance requires:\s*$/i.test(line)) continue;
      // Only flat checklists can prove precedence. Nested context, prose,
      // multiline/code indentation and exact wording may change a requirement.
      if (/^\S/.test(line) && item.test(line)) items.push(line.replace(item, '').trim());
      else return [];
    }
    return items;
  }
  function extract(text, metadata = {}) {
    const found = { objective: [], acceptance_criteria: [] };
    const seen = { objective: false, acceptance_criteria: false };
    for (const key of Object.keys(found)) {
      if (typeof metadata[key] === 'string' && metadata[key].trim()) found[key].push({ value: metadata[key].trim(), source: 'metadata' });
    }
    const lines = text.replace(/\r\n?/g, '\n').split('\n');
    let fence = null, section = null;
    const headings = [];
    const save = () => {
      if (section) {
        const value = section.lines.join('\n').trim();
        if (value && !/^(?:tbd|tbc|to be (?:determined|defined))\.?$/i.test(value)) found[section.key].push({ ...section, value });
      }
      section = null;
    };
    for (const line of lines) {
      const fenced = line.match(/^\s{0,3}(`{3,}|~{3,})/);
      if (fenced) {
        if (!fence) fence = fenced[1];
        else if (fenced[1][0] === fence[0] && fenced[1].length >= fence.length) fence = null;
        if (section) section.lines.push(line);
        continue;
      }
      if (fence) { if (section) section.lines.push(line); continue; }
      const heading = line.match(/^\s{0,3}(#{1,6})\s+(.+?)\s*#*\s*$/);
      if (heading) {
        const depth = heading[1].length, name = label(heading[2]);
        while (headings.length && headings[headings.length - 1].depth >= depth) headings.pop();
        const scoped = workstream.test(name) || headings.some((h) => h.scoped);
        headings.push({ depth, scoped });
        if (section?.key === 'acceptance_criteria' && section.depth > 0 && kind(name) === 'acceptance_criteria' && depth > section.depth) { section.lines.push(line); continue; }
        if (section && (section.depth === 0 || depth <= section.depth || (section.key === 'acceptance_criteria' && boundary.test(name)))) save();
        const key = kind(name);
        if (key) {
          save(); seen[key] = true;
          section = { key, depth, lines: [], source: 'heading', scoped,
            canonical: /^(?:final(?: milestone)? )?(?:measurable )?acceptance[ _-]criteria$/.test(name), final: /^final(?: milestone)? /.test(name) };
        } else if (section) section.lines.push(line);
        continue;
      }
      const inline = line.match(/^\s*(?:[-*]\s+)?(?:\*\*)?([^:]+?)(?:\*\*)?\s*:(?:\*\*)?\s*(.*)$/);
      const key = inline && kind(inline[1]);
      if (key) {
        save(); seen[key] = true;
        const value = inline[2].trim();
        if (key === 'acceptance_criteria' || !value) section = { key, depth: 0, source: 'metadata', lines: value && !['|', '>'].includes(value) ? [value] : [] };
        else found[key].push({ value, source: 'metadata' });
      } else if (section && section.depth === 0 && /^[A-Za-z][A-Za-z _-]*:\s*.*$/.test(line)) save();
      else if (section) section.lines.push(line);
    }
    save();
    const result = { missing: [], ambiguous: [], reasons: {} };
    for (const [key, entries] of Object.entries(found)) {
      const distinct = [...new Map(entries.map((entry) => [entry.value, entry])).values()];
      let selected = distinct.length === 1 ? distinct[0] : null;
      if (key === 'acceptance_criteria' && distinct.length > 1) {
        const last = entries[entries.length - 1], finalItems = requirements(last.value);
        const earlier = distinct.filter((entry) => entry.value !== last.value);
        // Prefer a final milestone checklist only when it demonstrably retains
        // every earlier requirement. Different/paraphrased gates stay ambiguous.
        if (finalItems.length && earlier.every((entry) => {
          const prior = requirements(entry.value);
          const same = prior.length === finalItems.length && prior.every((x, i) => finalItems[i] === x);
          let at = 0;
          const retained = prior.every((x) => { at = finalItems.indexOf(x, at); if (at < 0) return false; at++; return true; });
          const finalSection = last.source === 'heading' && last.canonical && !last.scoped && entry.source === 'heading'
            && (last.final || entry.scoped || entry.depth > last.depth);
          return prior.length && retained && (same || finalSection);
        })) selected = last;
      }
      result[key] = selected ? selected.value : '';
      if (!result[key]) {
        result.missing.push(key);
        const field = key === 'objective' ? 'objective' : 'acceptance criteria';
        result.reasons[key] = distinct.length > 1 ? `Conflicting ${field} sections need your choice; none were combined.`
          : seen[key] ? `The ${field} section is empty or leaves the requirements undecided.` : `No recognized ${field} heading or metadata was found.`;
      }
      if (!selected && distinct.length > 1) result.ambiguous.push(key);
    }
    return result;
  }
  return { extract, development: DevelopmentInstructions };
})();
if (typeof module !== 'undefined') module.exports = AssignmentDraft;
