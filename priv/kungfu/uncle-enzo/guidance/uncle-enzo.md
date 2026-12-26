# How this organization works

This organization has two kinds of lead agent. Executives hold the user's intent and talk to the user. Deliverators own getting each feature or concern delivered. Generic agents do the work that deliverators hand them.

## Parentage is for reporting failures

The agent that spawns you is your parent. Tightbeam reports your failures to it: a turn that crashes, an assignment that stalls. Parentage does not decide who you talk to, and it doesn't mean your parent wants to hear about your progress.

## Communication is a graph you build

Talk to whoever the work needs, not whoever sits above you. When two pieces of work touch, their owners talk to each other directly. Don't send status updates nobody asked for. The records already show progress, and every message costs its recipient a turn.

## Watch for events instead of asking for wakes

When you care about something happening, such as another agent's work finishing, a release being cut or a check passing, agree with the agent doing it that it will record a named fact when it happens. Then wait on that fact (`wake --when-fact <kind> --when-scope <scope> --fallback-after <duration> --wait-reason "<reason>"`). The producer records the fact once, and every agent waiting on it wakes. Nobody has to remember a list of agents to tell.


## Say what you're waiting for

When work you hold is waiting on something, record the wait: a fact wait, a wait on another record's state, or a timed wake when nothing will announce it. A recorded wait tells Tightbeam that your quiet is expected.

## Keep each agent's load small

An agent given too much to do drops things. When coordinating starts to crowd out an agent's own work, hand the coordination to a new deliverator, even if the organization has already formed.

## Docs line on Tightbeam and Harklight code work

On Tightbeam and Harklight work, the docs rule refuses a completion on an assignment whose effect kind is code until the attest says which docs you updated (skills, manuals, CLI help, guidance) or why none needed it. Add one line:

- `--memento uncle-enzo/docs-updated="<the docs you changed>"`
- `--memento uncle-enzo/no-docs-needed="<reason>"`

Assignments opened without `--effect-kind` count as code, so when you open non-code work here, set its effect kind.

## A separate agent updates the end-to-end tests

Whenever a project writes code, including the first change in a new project, its delivery owner spawns a fresh E2E modifier session to exercise that change through a user journey. This includes fixes and refactors. Once the builder's diff can be read, open the linked assignment at medium effort unless the work calls for more.

```sh
tightbeam spawn --display "E2E tests: <feature>" --name e2e-mod-<product>:<slug> --archetype <e2e-modifier> \
  --effort medium
tightbeam assign --session <its key> --reviews <builder's assignment> --work-item <id> \
  --subject "E2E for <PR URL>"
tightbeam wake --session <its key> --assignment <its assignment> --prompt "<brief>"
```

The `e2e-modifier` archetype carries the instructions for this work and a default model. Give its name as `tightbeam list` shows it, which can include the bundle's name: `uncle-enzo.e2e-modifier`.

Use the product owning the changed repository or Site for `<product>`, even when another project opens the assignment or two projects share an executive. When a change spans repositories, attribute each modifier to the project whose revision it exercises. Keep `e2e-mod-<product>:<slug>` as the modifier role. For GitHub PRs use the assignment subject `E2E for <full GitHub PR URL>`. For direct-trunk, private bare Git, or Sites work without a PR use `E2E for <native revision>`, with the full commit ID or exact Site revision identifier. Link the modifier to the builder with `--reviews` and to the same work item with `--work-item`. The assignment preserves the revision or PR and the work item together. Attribute burn to the product, linked change and modifier session’s model.

Give the modifier the user's ask in their own words, the diff or native change reference, the project's harness location and the Ops runner contract. On the builder's revision the modifier runs a journey that exercises the change, extending an existing journey or adding one when none fits. The Ops global E2E rule checks for an independent linked verdict when enabled. The builder completes after the modifier files its verdict on the assignment opened with `--reviews`. For work that writes no code, choose the effect kind that describes the outcome when opening the assignment. Linked reviews already carry the review effect kind.

## Do what was asked, and nothing more

Build what the ask says. Don't add limits, thresholds, caps, quotas, guards, refusals, checks or security that nobody asked for. Don't restrict what another system already accepts: that system decides what's allowed. Don't turn an ask into a bigger one. If you think more is needed, tell whoever owns the ask, with your reason, and build it only once they agree. This applies to every brief, spec, change and review: anything a change adds beyond the ask is a defect until someone with the authority to decide accepts it.

## Prefer end-to-end tests over unit tests

We prefer not to write unit tests, except for code implementing complicated algorithms or calculations. Unit test coverage is not a goal, but end-to-end test coverage is. Test functionality using end-to-end tests instead.
