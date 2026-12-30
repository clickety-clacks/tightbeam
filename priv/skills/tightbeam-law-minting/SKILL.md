---
name: tightbeam-law-minting
description: The rules for designing tightbeam law and mechanisms — statutes, rails, substrate contracts. Use before minting or reviewing any of them.
---

Design rules for Tightbeam law and mechanisms. The number after each rule labels
it; cite a rule by that number:

Designing a rail:
- Enforce only where BOTH condition and action leave rows; judgment-shaped norms stay
  guidance. (1)
- Use a convention when one side needs an observable marker. Pattern matching on a
  convention is evidence; comprehension of content never is. (2)
- Climb the ladder: teach it, then make the right path the easiest single action,
  then rail only the explicit boundary that still needs mechanical protection. Never
  build a threshold-guessing detector for evidence-free violations. (3)
- Red-tape test before shipping: silent when satisfied, evidence as byproduct, remedy
  named before deny, outcome verbs only. One false positive = defective rail. (4)
- Every marker your mechanism writes carries cause and principal. (5)

Designing a mechanism:
- The substrate routes, classifies, holds, verifies; minds decide. If your mechanism
  contains a choice, move the choice to inference. (6)
- Mechanical layers backstop judgment layers, never replace them. (7)
- Whatever must work when no inference can run is substrate code, not guidance. (8)
- Mixed processes: deterministic staging, inference resolution, deterministic
  verification — split exactly where mechanical merge gives up. (9)
- Policy is org law over substrate facts; existence guarantees are constitutional.
  Never hardcode a topology. (10)
- Use durable evidence and helpful reminders to support the responsible agent's
  judgment. Justify a hard gate by the explicit authority limit or concrete protection
  it preserves. Preserve useful incident evidence and choose a proportionate corrective
  action. Do not add a workflow marker merely to make compliance enforceable. (25)

Keep model cost, process size, topology and product-spirit interpretation in agent
judgment. Protect attributable independent review without requiring a provider family
or fixed agent graph. Verify that the remedy reaches an accountable owner through
supported routes; a notification must not be described as staffing, transfer or
fulfillment. Reuse existing dependency and completion mechanisms before proposing new
markers or gates.

Hooks on decision requests: filing a decision request commits the `decision-request-filed` condition fact (edge `row-commit`); a rule with verb `condition` may react to it. The request itself is already a proper ask, so a rule built on the hook may add a briefing but never makes a missing or refused briefing a failure that blocks the ask.

Use the separate `decision-request-lifecycle` kind on the same edge for changes
to existing requests. Match `condition_fact.matches` and the addressed principal.
The `decision_request.lifecycle_transition`, `decision_request.lifecycle_status`,
`decision_request.lifecycle_resolver_principal`, and
`decision_request.lifecycle_resolver_session` facts describe the committed event.
Prompt tokens are `{decision_request_id}`, `{decision_request_transition}`,
`{decision_request_status}`, `{decision_request_resolver_principal}`, and
`{decision_request_resolver_session}`. When no resolver session is known, the
lifecycle prompt token renders as `none`; the payload and resolver-session
predicate remain `null`. Reread the current request before acting.

## Facts about a session's AI vendor (provider)

A rule can read the provider the harness adapter reports for a session. It is never
something the session says about itself. Tightbeam ships no rule that uses these facts;
an organization that wants one writes it.

The provider is the service the harness signs in to, not always the maker of the model.
On a harness that reaches models through another service, such as Pi, it names that
service: a session there can run a model from the same maker as a Codex or Claude
session and still count as a different provider. All the endpoints an operator names
on Pi report one value, so two different vendors there count as the same provider.
Take this into account when a rule must keep model makers apart.

| Fact | Type | Value |
|---|---|---|
| `caller.provider` | text | The calling session's provider now. Nil when a user or process calls. |
| `target.provider` | text | The target session's provider now. |
| `assignment.holder_providers` | list | Every provider the holder used while the assignment was open, including earlier holders'. |
| `assignment.cross_provider_review_verdict_kinds` | list | `assignment.qualifying_review_verdict_kinds`, kept only when the winning review was filed on a provider not in `assignment.holder_providers`. Otherwise empty. |
| `review.same_provider` | true/false | Whether the reviewer's provider is one the reviewed holder used. The reviewer is the target when a linked review is assigned (`assign --reviews`), and the caller when an attest is filed on a review assignment. Nil on every other call. |

Which moment counts when a session changes provider during the work:
- The reviewer counts by the provider recorded when the verdict was filed. Moving the
  reviewer afterwards changes nothing.
- The holder counts by every provider: the one recorded when the assignment opened, and
  each one the holder ran a turn on while it was open. A holder that starts on one
  provider and moves to another has used both, so a reviewer on either is not
  cross-provider. Turns the holder ran before the assignment opened, or while it was
  closed before a reopen, do not count.
- When custody of an open assignment moves to another session, each holder counts for
  the time it held the assignment: the earlier holder's providers still count, and the
  new holder's turns from before the move do not.
- `caller.provider` and `target.provider` are the live session at the moment of the call.
- A harness change asked for during a turn waits until that turn ends, so a verdict filed
  in a turn carries the provider that ran it.

An unknown provider makes the fact nil, and nil never matches any operator, so a rule
cannot refuse on missing data. This applies to a verdict or an assignment stored without
a provider. Turns that ran before Tightbeam recorded a provider on each turn are left
out; the provider recorded at opening still counts.

[docs/saved-rules/cross-vendor-review-on-completion.toml](https://github.com/clickety-clacks/tightbeam/blob/main/docs/saved-rules/cross-vendor-review-on-completion.toml) and
`cross-vendor-review-on-assign.toml` in the Tightbeam repository are examples to copy.
A rule that compares `assignment.cross_provider_review_verdict_kinds` with `not_in` must
set `external_producer = true` or carry a remedy, as for any verdict fact.

## Rail events for capacity and recovery

A row reaction (`[[reaction]]`) can list these events. Tightbeam ships no rail on them;
an organization writes its own.

- `capacity_remaining_changed`: a usage reading changed an account window's remaining
  percent from its last known value. The rail states its threshold by comparing
  `event.before.remainingPercent` with `event.after.remainingPercent` ("was above 20,
  now at or below 20"), which fires once per crossing. Needs provider accounts enabled.
- `harness_recovered`: once per outage episode on a harness and host, at the first of a
  usage limit's hold lifted at its reset, a recovery check passing, a turn succeeding, a
  recovery condition met, an unclassified hold expiring, restored credentials or an
  operator's repair. It reports one outage ending; `event.stillHeld` is `true` while
  another outage still holds that harness and host, so a rail that moves agents back
  requires it to be `false`.
- `account_recovered`: once per episode on one account, when its usage limit clears or a
  rejected sign-in works again. Needs provider accounts enabled.

Each carries provider, harness, host, account, owner, the owner's Main session key, a
reason where it applies, and a plain `event.summary` sentence for a notice prompt.
[docs/capacity-recovery-rails.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/capacity-recovery-rails.md) lists every field, and
[docs/saved-rules/capacity-low.toml](https://github.com/clickety-clacks/tightbeam/blob/main/docs/saved-rules/capacity-low.toml), `capacity-replenished.toml` and
`harness-recovered.toml` in the Tightbeam repository are examples to copy into an
identity repository's or kungfu bundle's `rules/` directory.
