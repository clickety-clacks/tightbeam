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

## Docs line on code work

Where the organization has set the docs rule, it refuses a completion on an assignment whose effect kind is code until the attest says which docs you updated (skills, manuals, CLI help, guidance) or why none needed it. Add one line:

- `--memento uncle-enzo/docs-updated="<the docs you changed>"`
- `--memento uncle-enzo/no-docs-needed="<reason>"`

Assignments opened without `--effect-kind` count as code, so when you open non-code work here, set its effect kind.

## A separate agent updates the end-to-end tests

Where the organization has set the end-to-end rule, every feature added gets its own E2E-modification agent: a session other than the builder, whose job is to make the end-to-end tests cover what the user asked for. The delivery owner spawns it once the builder's change can be read, at medium effort unless the job needs more:

```sh
tightbeam spawn --display "E2E tests: <feature>" --name e2e-mod-<product>:<feature> --archetype <e2e-modifier> \
  --effort medium
tightbeam assign --session <its key> --reviews <builder's assignment> --work-item <id> \
  --subject "E2E for <PR URL>"
tightbeam wake --session <its key> --assignment <its assignment> --prompt "<brief>"
```

The `e2e-modifier` archetype carries the instructions for this work and a default model. Give its name as `tightbeam list` shows it, which can include the bundle's name: `uncle-enzo.e2e-modifier`.

The product is the project that owns the PR's repository. When work spans projects, use the project whose repository holds the PR. Put the feature's full GitHub PR URL in the subject, and use a new session for each feature. The role name, that URL and the session's own model are how the cost of this work is counted per product, PR and model. Always open the assignment with `--reviews`: that links it to the builder's work and keeps the rule from asking for a second E2E-modification agent.

The brief gives it the user's original ask in the user's words, the diff or PR, and where the end-to-end suite lives. It changes the tests on the builder's branch, files an `e2e-updated` or `no-e2e-needed` verdict on its own assignment, then completes it.

### Optional: test the original promise

For projects opting in, select this check in the existing E2E brief. Use a fresh
`e2e-modifier` independent of the builder and keep the full PR URL in the linked
assignment's subject. Give the tester the original request in the user's words,
its source and agreed clarifications first. Omit implementation, the author's
explanation and test results from this first brief. The tester saves observable
expectations outside the implementation checkout before opening the change or
suite; the artifact timestamp records when it was saved. Reading order depends
on the tester following these instructions. Leave the governing specification
in place.

After that record, provide the change and suite location for the ordinary
coverage work described above. Once the exact candidate package is available,
follow `enzo-github-release` to dispatch a separate evidence assignment to the
same tester on the original work item. The coverage assignment can close before
packaging. This check adds no agent type, saved rule, watcher, event or release
requirement; the existing code completion rule still uses the coverage verdict.
The repository decides how candidate findings affect release.

The end-to-end rule refuses a completion on an assignment whose effect kind is code until that verdict exists, so the builder completes after it. Code work with no behavior to test, such as docs, a chore, a refactor, uploading a build of merged code, or the end-to-end tests themselves, needs no separate agent: the builder adds `--memento uncle-enzo/no-e2e-needed="<reason>"` to its own completion.

## Do what was asked, and nothing more

Build what the ask says. Don't add limits, thresholds, caps, quotas, guards, refusals, checks or security that nobody asked for. Don't restrict what another system already accepts: that system decides what's allowed. Don't turn an ask into a bigger one. If you think more is needed, tell whoever owns the ask, with your reason, and build it only once they agree. This applies to every brief, spec, change and review: anything a change adds beyond the ask is a defect until someone with the authority to decide accepts it.

## Prefer end-to-end tests over unit tests

We prefer not to write unit tests, except for code implementing complicated algorithms or calculations. Unit test coverage is not a goal, but end-to-end test coverage is. Test functionality using end-to-end tests instead.
