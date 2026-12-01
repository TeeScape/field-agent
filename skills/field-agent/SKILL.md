---
name: field-agent
description: Send several OpenAI Codex agents out on jobs at once - code review, audits, independent second reads - and collect their reports. Runs on the user's ChatGPT subscription with no API key. Use when work benefits from a model that did not write the code, when several things can be looked at in parallel, or when a job would overflow this context.
---

# field-agent

Claude plans; Codex agents do the legwork; their reports come back here.

## Before you dispatch

**Every agent spends one turn of the user's ChatGPT allowance.** Say how many you are starting
and why, in one line, before the call. Three agents is a sentence worth writing; six is a
decision worth asking about.

**The brief is everything.** A dispatched agent starts cold, in the directory you name, with
none of this conversation. It cannot ask you a question. Write the brief as a self-contained
task with the paths spelled out and the shape of the answer stated.

## The tools

| | |
|---|---|
| `check_setup` | is codex installed and signed in with ChatGPT; spends nothing |
| `dispatch` | start up to six agents; returns at once |
| `collect` | read their reports, and start anything still queued |
| `follow_up` | one more turn to an agent that already ran, keeping its context |

The repository also ships `bin/field-agent`, a CLI over these same four functions, and
`field-agent ui`, a live screen with a command box. Both are there for the user at a shell, not
for you: call the tools. Never start the ui - it takes over their terminal and waits for keys. Shelling out to it would spend the same
quota while hiding the result behind a subprocess, and its text is written for a person.

## Four things that will bite you

- **Queued agents do not run by themselves.** Beyond `max_parallel` they wait, and they start
  only inside a `collect` call. There is no daemon. Dispatch six, never collect, and three of
  them never happened.
- **`review` and `follow_up` take no sandbox.** `codex exec review` and `codex exec resume`
  reject `--sandbox` outright, so those agents are less constrained than an ordinary one. Say so
  if the user is asking an agent to look at something sensitive.
- **A model name the ChatGPT plan does not cover fails the agent after it starts**, with
  `is not supported when using Codex with a ChatGPT account` - the allowance is already gone.
  Leave `model` unset and codex picks its own default, which works. If you do name one, see the
  measured list in the README and prove it with one cheap agent before a fan-out leans on it.
- **Two writable agents in one directory will fight.** field-agent cannot detect it. Give them
  separate directories, or `worktree: true`.

## Reading what comes back

Quote the agent. Do not paraphrase a verdict into agreement, and do not present a `failed` agent
as a quiet success — `collect` with `full: true` shows its stderr. An agent that returned
nothing returned nothing; say that.

A `schema` on the job makes the report a parsed object instead of prose, which is worth it
whenever you intend to act on the result rather than read it.

## When not to use this

Claude is faster at ordinary edits and already has the context. Send an agent when you want an
independent read from a model that did not write the code, when the job would overflow this
conversation, or when several things can genuinely be looked at at once. Routing routine work
here spends the user's quota to go slower.
