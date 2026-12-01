---
description: Send several Codex agents out on jobs and collect their reports
argument-hint: "<what you want looked at>"
---

Send agents out on: $ARGUMENTS

1. **Say what you are about to spend, before you spend it.** Each agent is one turn of the
   user's ChatGPT allowance. Name how many you are starting and what each one is for, in one
   line, then call `dispatch`.

2. **Write each brief as if to a stranger**, because that is what it is. Codex starts cold in
   the directory you give it and shares none of this conversation. "Review the auth changes" is
   not a brief; "read src/auth/*.py in this repo and list every place a token is logged" is.

3. Three ways to shape a job:
   - plain — a prompt and a `cwd`; read-only unless you set `writable`
   - `review: {uncommitted: true}` or `{base: "main"}` — runs `codex exec review`, which is built
     for exactly this. Note it accepts no sandbox flag, so it is less constrained
   - `schema: {...}` — a JSON Schema, so the report comes back structured instead of as prose

4. **Collect, always.** Agents past `max_parallel` are queued and **only start when you call
   `collect`** — nothing runs in the background. Dispatch six and walk away and three never ran.
   Use `wait_seconds` to block.

5. **Report what came back, not what you asked for.** Quote the agent's own words. If one
   failed, say so and show `full: true` stderr rather than smoothing over it.

6. Use `follow_up` to ask one agent more, keeping everything it already read. It resumes the
   real session, so it is cheap in context and expensive in nothing else — but a resumed turn
   carries no sandbox flag.

7. Do not route work here that Claude should do itself. The reasons to send an agent are: an
   independent read from a model that did not write the code, work that would blow this context,
   and several things at once. Ordinary edits are faster here.
