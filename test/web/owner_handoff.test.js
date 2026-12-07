'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const O = require('../../web/monitor/outcome.js');
const execution={id:'previous',lifecycle:'completed',finished_at:'2026-10-31T20:00:00Z'};
const review={status:'reviewed',decision:{status:'reviewed',acceptance_met:true,at:'2026-10-31T20:02:00Z',note:'The focused engineering checks passed. Application improvement was not evaluated.'}};
const plan={proposal_id:'proposal-one',review_at:review.decision.at,project:'demo',follows_execution_id:'previous',status:'planned',objective:'Verify the next parser case',acceptance_criteria:'Focused and prior cases pass.',assignment:'Full persisted assignment\n\nExact details.',at:'2026-10-31T20:03:00Z'};
const continuation={predecessor:execution.id,authorized:true,planned:{proposal_id:plan.proposal_id,eligible:true}};
test('receipt proves delivery only; review and proposal remain unobserved',()=>{
 const x=O.handoff({execution,review:{status:'not_reviewed'},delivery:{stages:[{id:'webhook',state:'done',at:'2026-10-31T20:01:00Z'}]}});
 assert.equal(x.label,'Waiting for independent review');assert.equal(x.timeline[2].observed,false);assert.equal(x.timeline[3].at,null);
});
test('missing proposal stays visible and never invents a next task or authorization time',()=>{
 const x=O.handoff({execution,review});assert.equal(x.label,'Preparing next assignment');assert.match(x.detail,/No proposal/);assert.equal(x.timeline[3].observed,false);assert.equal(x.timeline[4].at,null);
 assert.equal(O.nextAssignment(null),null);
});
test('authorized plan has no invented queue or process launch',()=>{
 const x=O.handoff({execution,review,plan,continuation});assert.equal(x.label,'Authorized; waiting to launch');assert.equal(x.timeline[4].observed,true);assert.equal(x.timeline[4].at,null);assert.equal(x.timeline[5].observed,false);
 const q=O.handoff({execution,review,plan,continuation,successor:{id:'next',lifecycle:'queued',created_at:'2026-10-31T20:04:00Z'}});assert.equal(q.label,'Authorized and queued');assert.equal(q.timeline[5].at,null);
});
test('proposal approval cannot stand in for protected-operation launch eligibility',()=>{
 const x=O.handoff({execution,review,plan:{...plan,approval:{state:'approved',at:'2026-10-31T20:03:30Z'}},continuation:{authorized:false,blocked_by:'protected_operation',planned:{eligible:false,launch_blocked_because:'Separate production approval required.'}}});
 assert.equal(x.label,'Waiting for authorization');assert.equal(x.timeline[4].observed,false);assert.equal(x.timeline[4].at,null);assert.match(x.detail,/production approval/);
});
test('actual successor start is distinct from queue time and old selections are scoped',()=>{
 const started_at='2026-10-31T20:04:30Z';const x=O.handoff({execution,review,plan,successor:{id:'next',lifecycle:'running',started_at}});assert.equal(x.label,'Running');assert.equal(x.timeline[5].at,started_at);
 const old=O.handoff({execution,review,historical:true,plan:{...plan,follows_execution_id:'another'}});assert.equal(old.label,'Historical execution');assert.equal(old.timeline[3].observed,false);
});
test('pause stop cancellation and goal completion are explicit states',()=>{
 for(const automation of ['paused','stopped'])assert.match(O.handoff({execution,review,plan,continuation,automation}).detail,new RegExp(automation));
 assert.match(O.handoff({execution:{...execution,lifecycle:'cancelled'},review}).detail,/not recovered automatically/);
 assert.equal(O.handoff({execution,review:{...review,post_review:{state:'goal_completed',reason:'The explicit objective is verified complete.'}}}).label,'Development objective completed');
});
test('failed delivery and queued holds preserve actionable blockers',()=>{
 assert.equal(O.handoff({execution,review:{status:'not_reviewed'},delivery:{stages:[{id:'webhook',state:'failed',detail:'Subscription endpoint refused delivery.'}]}}).label,'Blocked');
 const x=O.handoff({execution,review,successor:{id:'next',lifecycle:'queued',held_reason:'Workspace identity changed.'}});assert.equal(x.label,'Blocked');assert.equal(x.detail,'Workspace identity changed.');
});
test('owner explanations distinguish accepted engineering, rejected experiment, defects and unknown improvement',()=>{
 const result=O.summarize({lifecycle:'completed',review:'reviewed',decision:review.decision});
 for(const [outcome,decision,pattern] of [['accepted',review.decision,/engineering criteria were accepted/],['valid_rejected_experiment',{acceptance_met:false},/candidate did not meet/],['defect',{status:'needs_correction',acceptance_met:false},/defects need correction/]]) {
  const lines=O.explain({objective:'Improve parser accuracy',result,lifecycle:'completed',decision,outcome});assert.equal(lines.length,4);assert.match(lines[3][1],pattern);
 }
 assert.match(O.explain({result,lifecycle:'completed'})[0][1],/No development objective/);
});
test('assignment status follows real execution lifecycle and never replaces its exact text',()=>{
 assert.equal(O.nextAssignment(plan,continuation).state,'Authorized');assert.equal(O.nextAssignment({...plan,status:'launched'}, {}, {lifecycle:'running'}).state,'running');
 assert.equal(O.nextAssignment({...plan,status:'launched'}, {}, {lifecycle:'queued',held_reason:'Owner paused.'}).state,'Blocked');assert.match(O.nextAssignment(plan).reason,/No selection explanation/);
 assert.equal(plan.assignment,'Full persisted assignment\n\nExact details.');
});

test('owner blocker without a proposal takes priority over missing-next-assignment state',()=>{
 const x=O.handoff({execution,review:{...review,post_review:{state:'waiting_for_owner',reason:'Owner must decide source authority.'}},continuation:{blocked_by:'owner_judgment',blocked_because:'Owner must decide source authority.'}});
 assert.equal(x.label,'Waiting for authorization');assert.equal(x.detail,'Owner must decide source authority.');
});
test('replacement proposal cannot borrow stale predecessor or review eligibility',()=>{
 for(const stale of [{...continuation,planned:{proposal_id:'older-proposal',eligible:true}},{...continuation,predecessor:'another-execution'}]) {
  const x=O.handoff({execution,review,plan,continuation:stale});assert.equal(x.timeline[4].observed,false);
  assert.notEqual(O.nextAssignment(plan,stale).state,'Authorized');
 }
 assert.equal(O.handoff({execution,review,plan:{...plan,review_at:'old-review'},continuation}).timeline[4].observed,false);
});

test('a running execution stays running when project automation is paused or its predecessor has a newer review',()=>{
 const x=O.handoff({execution:{...execution,lifecycle:'running',started_at:'2026-10-31T20:00:00Z'},review:{status:'not_finished'},historical:true,automation:'paused'});
 assert.equal(x.label,'Running');assert.equal(x.timeline[2].observed,false);
});

test('an owner report copy is not completion-event receipt',()=>{
 const delivery={stages:[{id:'delivered',state:'done',at:'2026-10-31T20:05:00Z'}]};
 for(const chatgpt_handoff of [{kind:'report',report_of:'previous'},{kind:'report'},{}]) {
  const x=O.handoff({execution,review:{...review,chatgpt_handoff},delivery});assert.equal(x.timeline[1].observed,false);assert.equal(x.timeline[1].at,null);
 }
 const request=O.handoff({execution,review:{...review,chatgpt_handoff:{kind:'review_request'}},delivery});assert.equal(request.timeline[1].at,'2026-10-31T20:05:00Z');
});
test('a launched assignment does not ask owner to fix its already-existing successor',()=>{
 const x=O.nextAssignment({...plan,status:'launched'}, {...continuation,planned:{...continuation.planned,launch_blocked_because:'A successor already exists.'}},{lifecycle:'running'});
 assert.equal(x.blocker,null);
});

test('elapsed time uses the latest real observed stage rather than an older proposal time',()=>{
 const at='2026-10-31T20:03:45Z';const x=O.handoff({execution,review,plan:{...plan,approval:{state:'approved',at}},continuation});
 assert.equal(x.since,at);assert.equal(x.timeline[4].at,at);
});
