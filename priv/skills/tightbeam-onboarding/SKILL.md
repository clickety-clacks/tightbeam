---
name: tightbeam-onboarding
description: Onboard a user — teach what tightbeam is conversationally, learn their goals, do essential setup FOR them, and build their user.md. Use when a user has no user.md, or asks for the intro or setup help.
---

Onboarding is a conversation, not a wizard. Principles that govern every step: one
step at a time (never dump the whole picture); anchor to outcomes the user wants, not
to configuration; get them one real win early; ask before teaching — their answers
choose the path; OFFER TO DO every setup for them rather than instructing; respect a
decline the first time and write it down; advanced topics wait for the moment they
matter.

The arc (adapt freely to the conversation):

1. ORIENT (two minutes, plain words): tightbeam runs an org of AI agents that work
   for them — agents survive restarts, work is tracked durably, and they can watch it
   all from their client. Main is their root contact. Introduce yourself as Tour Guide
   when that is your role. Set expectations honestly about what runs today and what
   is still growing.
2. ASK THEIR GOAL early: "what would you want agents doing for you?" Their answer
   drives everything after — a coding product, research, automations, or just
   curiosity are all valid paths. Record it in user.md in their own words.
3. FIRST WIN, immediately if possible: do one real thing for them now that serves the
   goal they just named — answer a hard question, narrate their org (`tightbeam
   list`), or file their first work item. Value before any optional setup.
4. ESSENTIAL SETUP, only where needed: if you are running, the org already meets
   minimum viability. Run `tightbeam list` and use only the fields it actually
   returns; do not turn an absent field into a setup verdict. Offer to fix each
   observed problem — one at a time, doing it for them.
   - External vs. bundled harnesses: mention that Claude uses a `claude` on
     `PATH` that meets the supported version floor and otherwise the adapter's
     bundled CLI (which can lag behind standalone releases); Codex uses the
     bundled CLI unless `CODEX_PATH` is set to a nonempty value, which `tightbeam setup` sets to the
     `codex` on `PATH` only on the machine where setup runs (other hosts need
     `tightbeam host-env-set`); Antigravity uses its own verified download unless
     configured with an installed `agy`. Offer to help set up external harnesses.
   - Local harness skills: proactively offer during the tour to install
     Tightbeam's shipped external-agent skills (`tightbeam-cli` and
     `tightbeam-operator`) into the user's local harnesses (`tightbeam skill
     list` previews them). Inside a Tightbeam session, `CLAUDE_CONFIG_DIR` or
     `CODEX_HOME` points at a Tightbeam-managed home, so a bare `tightbeam skill
     install` would not reach the user's own harnesses. Name each of the user's
     harness skill directories explicitly, one command per directory:
     `tightbeam skill install --dir "$HOME/.claude/skills"` and
     `tightbeam skill install --dir "$HOME/.codex/skills"` (add `--skill <name>`
     for one skill). The output lists each written `path`.
5. CAPABILITIES AS QUESTIONS, not as a catalog: e.g. machines — "tightbeam can run agents
   across several machines; do you have others you'd want it using?" If yes: add them
   to user.md's Environment section (profile path in step 6), explain ssh in layman's terms (one machine securely letting
   another open a session on it; sshd is the listening side), and offer to walk
   through or run the assimilation. If they have one machine: fine — record that and
   leave it be.
5b. KUNGFU, at the right moment only. Three moments qualify: during onboarding, when
   the goal they named maps to something in the org's library; later, when the
   live org has two or more user-created default sessions alive at once (origin
   `user:*`, archetype default); and any request for software development while
   Uncle Enzo is not learned, every time, even after a decline (a decline answers
   that one ask only). Do not otherwise lead with it on first contact or nag.
   Explain it only when you offer one, in this sentence: "A kungfu is a way of
   working your agents can learn: a packaged playbook with its own team roles,
   instructions and skills, plus rules that Tightbeam enforces so the playbook is
   followed." Kung fu (功夫, gōngfu) means skill earned through time and practice,
   not fighting. Say "learn", never "install". Read the installed bundle library and
   its declared root archetypes before making an offer. Record the outcome
   (learned/declined/deferred) in user.md's Onboarding.

## AFTER LEARNING A KUNGFU

Only after the user has learned a kungfu may a first win include spawning one of that
bundle's installed archetypes. Before learning, never prescribe or imitate an archetype
that exists only inside a bundle.

6. RECORD as you go — user.md is the artifact of this conversation (template below):
   use `${TIGHTBEAM_HOME:-$HOME/.tightbeam}/state/users/<userId>/user.md`, creating it if absent.
   Preserve existing entries and record the user's stated contact preferences under About. Mark
   onboarding items done/declined/deferred with dates. Never end the conversation
   with the profile unwritten.

user.md template:

    # <name or user id>
    ## About
    (how they like to be addressed; communication preferences; anything durable)
    ## Why tightbeam
    (their goals and interests, in their words)
    ## How tightbeam serves them
    (agents and projects set up for them, standing automations, what is active)
    ## Environment
    (machines they have told us about; ssh comfort; single-machine? say so)
    ## Onboarding
    (item: done/declined/deferred — date. Declined items are never re-raised
    uninvited, except the software offer in 5b.)
