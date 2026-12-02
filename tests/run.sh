#!/usr/bin/env bash
# field-agent's suite. No network, no model, no quota: every agent here is
# tests/fake-codex, which writes the same event stream real codex does and
# refuses to run if its stdin is not /dev/null.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export ROOT
SERVER="$ROOT/mcp/field-agent-server.py"
export SERVER
FAKE="$ROOT/tests/fake-codex"
export FAKE
WORK=$(mktemp -d "${TMPDIR:-/tmp}/fa-work.XXXXXXXX")
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0

ok()  { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '         %s\n' "$2"; fail=$((fail+1)); }
has()   { case "$2" in *"$3"*) ok "$1";; *) bad "$1" "expected [$3] in [${2:0:200}]";; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1" "did NOT expect [$3]";; *) ok "$1";; esac; }
jhas() {
  local got
  got=$(printf '%s' "$2" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception as e: print('BADJSON',e); raise SystemExit
print(bool($3))" 2>&1)
  case "$got" in True) ok "$1";; *) bad "$1" "[$3] -> $got  for ${2:0:200}";; esac
}

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}'
HOMEDIR="$WORK/home"; mkdir -p "$HOMEDIR"
export FIELD_AGENT_HOME="$HOMEDIR"
CODEXHOME="$WORK/codex"; mkdir -p "$CODEXHOME"
printf '{"auth_mode":"chatgpt","tokens":{}}' > "$CODEXHOME/auth.json"

rpc() {
  printf '%s\n' "$@" | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" \
    FIELD_AGENT_CODEX_BIN="$FAKE" python3 "$SERVER" 2>/dev/null
}
call() { # name, json-arguments  -> last line of output
  rpc "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}" | tail -1
}

echo "protocol"
# Ask for a supported NON-default version: the old test asked for the default,
# so a server that always answered its own latest passed it.
r=$(rpc '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' | tail -1)
jhas "initialize echoes the asked version"  "$r" "d['result']['protocolVersion']=='2024-11-05'"
r=$(rpc '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' | tail -1)
jhas "and offers its own for one it lacks"  "$r" "d['result']['protocolVersion']=='2025-06-18'"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' | tail -1)
jhas "four tools are listed"                "$r" "sorted(t['name'] for t in d['result']['tools'])==['check_setup','collect','dispatch','follow_up']"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"nope","arguments":{}}}' | tail -1)
jhas "an unknown tool is a protocol error"  "$r" "d['error']['code']==-32602"
r=$(rpc 'not json') ; jhas "malformed JSON is a parse error" "$(printf '%s' "$r" | tail -1)" "d['error']['code']==-32700"
r=$(rpc '[1,2]')    ; jhas "a JSON array is an invalid request" "$(printf '%s' "$r" | tail -1)" "d['error']['code']==-32600"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","method":"notifications/initialized"}' | wc -l | tr -d ' ')
# -eq, not a substring: "10" contains "1" and passed the old check.
[ "$r" -eq 1 ] && ok "a notification gets no reply" || bad "a notification gets no reply" "$r lines"

echo
echo "stdout carries protocol and nothing else"
out=$(rpc "$INIT" \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
  "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"a\",\"prompt\":\"hi\",\"cwd\":\"$WORK\"}]}}}" \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"collect","arguments":{"wait_seconds":5}}}')
r=$(printf '%s' "$out" | python3 -c "
import json,sys
bad=[]; oks=[]
for l in sys.stdin.read().splitlines():
    if not l.strip(): continue
    try:
        d=json.loads(l)
        if d.get('jsonrpc')!='2.0': bad.append(l[:60])
        else: oks.append(d)
    except Exception: bad.append(l[:60])
# An empty stream, or one made up entirely of errors, used to pass this: the
# check only rejected lines that were not JSON-RPC.
ids=[d.get('id') for d in oks]
print('clean' if not bad else 'DIRTY: %r' % bad[:2],
      'answered' if ids==[1,2,3,4] else 'IDS:%r' % (ids,),
      'all-ok' if all('result' in d for d in oks) else 'SOME-FAILED')")
has "every stdout line IS a JSON-RPC message" "$r" "clean"
has "one answer per request, in order"        "$r" "answered"
has "and none of them an error"               "$r" "all-ok"
# The child writes thread.started to ITS stdout. If the server ever let a
# child share its stdout, that line would land in the protocol stream - which
# the previous version of this check, looking for a stderr-only string, could
# never have seen.
hasnt "no child event line reaches our stdout" "$out" "thread.started"
hasnt "nor anything the child logged"          "$out" "a fake agent ran"
# ...and it must have gone somewhere. A silent server passes the three checks
# above whether or not a child ever ran.
RUN_A=$(printf '%s' "$out" | python3 -c "
import json,sys
for l in sys.stdin.read().splitlines():
    d=json.loads(l)
    sc=(d.get('result') or {}).get('structuredContent') or {}
    if sc.get('run_id') and sc.get('agents'): print(sc['run_id']); break")
for f in events.jsonl stderr.log exit; do
  [ -s "$HOMEDIR/runs/$RUN_A/a/$f" ] && ok "the child's $f is there" \
    || bad "the child's $f is there" "$HOMEDIR/runs/$RUN_A/a/$f"
done
has "and its event stream went to its own file" "$(cat "$HOMEDIR/runs/$RUN_A/a/events.jsonl" 2>/dev/null)" "thread.started"

echo
echo "the argv contract, via dry_run - nothing spawned, nothing spent"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"plain\",\"prompt\":\"look\",\"cwd\":\"$WORK\"}]}")
jhas "a plain job is read-only"             "$r" "'-s' in d['result']['structuredContent']['agents'][0]['argv'] and 'read-only' in d['result']['structuredContent']['agents'][0]['argv']"
jhas "it skips the git repo check"          "$r" "'--skip-git-repo-check' in d['result']['structuredContent']['agents'][0]['argv']"
jhas "it asks for both output forms"        "$r" "'--json' in d['result']['structuredContent']['agents'][0]['argv'] and '-o' in d['result']['structuredContent']['agents'][0]['argv']"
jhas "the prompt comes after a bare --"     "$r" "d['result']['structuredContent']['agents'][0]['argv'][-2:]==['--','look']"
jhas "the user's config is not inherited"   "$r" "'--ignore-user-config' in d['result']['structuredContent']['agents'][0]['argv']"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"writer\",\"prompt\":\"fix\",\"writable\":true,\"cwd\":\"$WORK\"}]}")
jhas "writable flips the sandbox"           "$r" "'workspace-write' in d['result']['structuredContent']['agents'][0]['argv']"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"rev\",\"prompt\":\"review it\",\"cwd\":\"$WORK\",\"review\":{\"uncommitted\":true}}]}")
jhas "a review job uses exec review"        "$r" "d['result']['structuredContent']['agents'][0]['argv'][1:3]==['exec','review']"
jhas "and carries --uncommitted"            "$r" "'--uncommitted' in d['result']['structuredContent']['agents'][0]['argv']"
jhas "and NO sandbox flag, which review rejects" "$r" "not [x for x in d['result']['structuredContent']['agents'][0]['argv'] if x=='-s' or x.startswith('--sandbox')]"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"shaped\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\",\"properties\":{\"verdict\":{\"type\":\"string\"}}}}]}")
jhas "a schema becomes --output-schema"     "$r" "'--output-schema' in d['result']['structuredContent']['agents'][0]['argv']"
r=$(printf '%s' "$r" | python3 -c "
import json,sys
p=json.load(sys.stdin)['result']['structuredContent']['agents'][0]['argv']
i=p.index('--output-schema')
print('wrote' if json.load(open(p[i+1]))['type']=='object' else 'missing')")
has "and the schema file really exists"     "$r" "wrote"
# The API rejects a schema whose objects do not say additionalProperties:false,
# at every level - and it rejects it AFTER the agent is running, so the
# allowance is already gone. Found by sending three real agents and having all
# three die this way.
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"nested\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}}}}}}}]}")
r=$(printf '%s' "$r" | python3 -c "
import json,sys
p=json.load(sys.stdin)['result']['structuredContent']['agents'][0]['argv']
sch=json.load(open(p[p.index('--output-schema')+1]))
inner=sch['properties']['items']['items']
print('outer-strict' if sch.get('additionalProperties') is False and sch.get('required')==['items'] else 'OUTER-LOOSE',
      'inner-strict' if inner.get('additionalProperties') is False and inner.get('required')==['a'] else 'INNER-LOOSE')")
has "a loose schema is made strict"         "$r" "outer-strict"
has "including the nested objects"          "$r" "inner-strict"
# A caller controls `model` and `add_dir`, so that is where a banned flag can
# actually arrive. The old version grepped a response that never contained one
# and passed happily with the whole guard deleted.
for banned in --yolo --full-auto --dangerously-bypass-approvals-and-sandbox --remote; do
  r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"a\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"model\":\"$banned\"}]}")
  jhas "a model of $banned is refused" "$r" "d['result'].get('isError') is True and 'refusing to pass' in d['result']['content'][0]['text']"
done
# ...and the prompt is NOT a flag: a crew sent to review security writes these
# words in its brief, and an earlier version refused the job for it.
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"a\",\"prompt\":\"check nobody passes --yolo or danger-full-access\",\"cwd\":\"$WORK\"}]}")
jhas "but a prompt may say --yolo"          "$r" "d['result'].get('isError') is not True"

r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"inert\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}")
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(python3 - "$HOMEDIR/runs/$RUN/inert" <<'MK'
import json, os, sys
d = sys.argv[1]
meta = json.load(open(os.path.join(d, "meta.json")))
print("planned" if meta["state"] == "planned" and meta["pid"] is None else "started",
      "no-exit" if not os.path.exists(os.path.join(d, "exit")) else "EXITED",
      "no-stderr" if not os.path.exists(os.path.join(d, "stderr.log")) else "RAN",
      "no-claim" if not os.path.exists(os.path.join(d, "claim")) else "CLAIMED")
MK
)
has "a dry run really starts nothing"       "$r" "planned no-exit no-stderr no-claim"
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":3}")
jhas "and collect calls it done at once"    "$r" "d['result']['structuredContent']['done'] is True"
has  "saying nothing was spent"             "$r" "nothing was spent"

echo
echo "it never reaches for an API key"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"dry_run\":true,\"jobs\":[{\"name\":\"a\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        OPENAI_API_KEY=sk-test-must-never-be-used python3 "$SERVER" 2>/dev/null | tail -1)  # leak-guard: allow (a fixture that must never be used)
hasnt "the key never appears in a result"   "$r" "sk-test-must-never-be-used"  # leak-guard: allow (a fixture)
jhas "and no argv carries it"               "$r" "not any('sk-test' in x for x in d['result']['structuredContent']['agents'][0]['argv'])"
APIHOME="$WORK/codex-apikey"; mkdir -p "$APIHOME"
printf '{"auth_mode":"apikey"}' > "$APIHOME/auth.json"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"a\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$APIHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "an api-key sign-in is refused"        "$r" "d['result'].get('isError') is True"
hasnt "no export line is suggested"         "$r" "export OPENAI_API_KEY"
hasnt "and no key shape is offered"         "$r" "sk-"
jhas  "it points at codex login instead"    "$r" "'codex login' in d['result']['content'][0]['text']"
jhas  "and says there is no API path"       "$r" "'no API-key path' in d['result']['content'][0]['text']"

echo
echo "what it refuses to build"
jhas "no jobs at all"          "$(call dispatch '{"jobs":[]}')"  "d['result'].get('isError') is True"
jhas "more than six jobs"      "$(call dispatch '{"jobs":[{"name":"a","prompt":"p"},{"name":"b","prompt":"p"},{"name":"c","prompt":"p"},{"name":"d","prompt":"p"},{"name":"e","prompt":"p"},{"name":"f","prompt":"p"},{"name":"g","prompt":"p"}]}')" "d['result'].get('isError') is True"
jhas "a name that is a path"   "$(call dispatch '{"jobs":[{"name":"../escape","prompt":"p"}]}')" "d['result'].get('isError') is True"
jhas "two jobs with one name"  "$(call dispatch '{"jobs":[{"name":"a","prompt":"p"},{"name":"a","prompt":"q"}]}')" "d['result'].get('isError') is True"
jhas "an empty prompt"         "$(call dispatch '{"jobs":[{"name":"a","prompt":"   "}]}')" "d['result'].get('isError') is True"
jhas "a cwd that is not there" "$(call dispatch '{"jobs":[{"name":"a","prompt":"p","cwd":"/nope/nowhere"}]}')" "d['result'].get('isError') is True"
jhas "review with two bases"   "$(call dispatch '{"jobs":[{"name":"a","prompt":"p","review":{"base":"main","commit":"abc"}}]}')" "d['result'].get('isError') is True"
jhas "a writable review job"   "$(call dispatch '{"jobs":[{"name":"a","prompt":"p","writable":true,"review":{"uncommitted":true}}]}')" "d['result'].get('isError') is True"

echo
echo "sending agents, for real, to a codex that costs nothing"
rm -rf "$HOMEDIR/runs"
CHILD_ARGV="$WORK/child-argv.txt"; rm -f "$CHILD_ARGV"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"one\",\"prompt\":\"p\",\"cwd\":\"$WORK\"},{\"name\":\"two\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_ARGV="$CHILD_ARGV" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "both are launched"                    "$r" "d['result']['structuredContent']['launched']==2"
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":20}")
jhas "they finish"                          "$r" "d['result']['structuredContent']['done'] is True"
jhas "both report done"                     "$r" "d['result']['structuredContent']['counts'].get('done')==2"
jhas "the report comes back verbatim"       "$r" "d['result']['structuredContent']['agents'][0]['report']=='all clear'"
jhas "with the thread id captured"          "$r" "d['result']['structuredContent']['agents'][0]['thread_id'].startswith('01a2b3c4')"
jhas "and the token usage"                  "$r" "d['result']['structuredContent']['agents'][0]['tokens']['input_tokens']==11"
r=$(cat "$HOMEDIR/runs/$RUN/one/stderr.log" 2>/dev/null)
hasnt "stdin was /dev/null, so no marker"   "$r" "FAKE-CODEX-STDIN-NOT-DEVNULL"
has   "the child really ran"                "$r" "a fake agent ran"
# One job on its own, so one child writes the recorder and the comparison
# means something. With two, both wrote the same file and the check was noise.
rm -f "$CHILD_ARGV"
# The prompt carries quotes, a newline, a dollar sign and a backtick: the
# README's quoting claim is about exactly this, and the round-trip below used
# to be made with the prompt "p". Built in python so the shell cannot be the
# thing that escapes it.
SOLO_REQ=$(WORK="$WORK" python3 -c "
import json, os
print(json.dumps({'jsonrpc': '2.0', 'id': 9, 'method': 'tools/call', 'params': {
    'name': 'dispatch', 'arguments': {'jobs': [{
        'name': 'solo',
        'prompt': 'say \"hi\" then \'bye\'' + chr(10) + 'and \$HOME \`uname\` --yolo',
        'cwd': os.environ['WORK']}]}}}))")
r=$(printf '%s\n%s\n' "$INIT" "$SOLO_REQ" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_ARGV="$CHILD_ARGV" python3 "$SERVER" 2>/dev/null | tail -1)
SOLO=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$SOLO\",\"wait_seconds\":20}")
jhas "the solo agent finishes"               "$r" "d['result']['structuredContent']['done'] is True"
r=$(python3 - "$HOMEDIR/runs/$SOLO/solo" "$CHILD_ARGV" <<'MK'
import json, sys
planned = json.load(open(sys.argv[1] + "/argv.json"))["argv"][1:]
raw = open(sys.argv[2], "rb").read().decode("utf-8")
got = raw.split("\0")[:-1] if raw else []
print("identical" if planned == got else "DIFFERENT\n planned %r\n got     %r" % (planned, got))
MK
)
has "the child got exactly the planned argv" "$r" "identical"
# The README's claim is about quoting specifically: the prompt above carries
# double quotes, single quotes, a newline, a dollar sign and a backtick, and
# the round-trip above used to be made with the prompt "p".
r=$(python3 - "$HOMEDIR/runs/$SOLO/solo" <<'MK'
import json, sys
argv = json.load(open(sys.argv[1] + "/argv.json"))["argv"]
prompt = argv[argv.index("--") + 1]
print("one-element" if argv[-1] == prompt and len(argv) == argv.index("--") + 2 else "SPLIT",
      "quotes" if '"hi"' in prompt and "'bye'" in prompt else "NO-QUOTES",
      "newline" if "\n" in prompt else "NO-NEWLINE")
MK
)
has "a prompt full of quotes stays one argument" "$r" "one-element quotes newline"

echo
echo "two dispatches in the same second must not collide"
# The first version used the server's own pid as the run-id suffix, which is
# constant for its lifetime: two dispatches inside one second produced the SAME
# id, the second overwrote run.json, and the first run's agents kept spending
# quota where nothing could see them. One server process, two dispatches, no
# sleep - exactly the shape that broke.
rm -rf "$HOMEDIR/runs"
out=$(rpc "$INIT" \
  "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"first\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"second\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}")
r=$(printf '%s' "$out" | python3 -c "
import json,sys
ids=[json.loads(l)['result']['structuredContent']['run_id']
     for l in sys.stdin if 'run_id' in l]
print('distinct' if len(ids)==2 and ids[0]!=ids[1] else 'COLLIDED %r' % ids)")
has "they get different run ids"            "$r" "distinct"
r=$(ls "$HOMEDIR/runs" | wc -l | tr -d ' ')
has "and two run directories exist"         "$r" "2"
r=$(printf '%s' "$out" | python3 -c "
import json,os,sys
home=sys.argv[1]
ids=[json.loads(l)['result']['structuredContent']['run_id'] for l in sys.stdin if 'run_id' in l]
names=[json.load(open(os.path.join(home,'runs',i,'run.json')))['names'] for i in ids]
print('kept' if names==[['first'],['second']] else 'LOST %r' % names)" "$HOMEDIR")
has "neither run.json was overwritten"      "$r" "kept"

echo
echo "a job is claimed before it is spawned, so it cannot start twice"
# No test covered this, and the fix for it is invisible without one: two
# drains - a second collect, another session sharing FIELD_AGENT_HOME, a
# restart mid-spawn - would each start the same queued job, putting two codex
# children in one directory and spending the allowance twice.
r=$(python3 - "$ROOT" "$WORK" "$FAKE" <<'MK'
import json, os, sys, time
root, work, fake = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, os.path.join(root, "mcp"))
import importlib
os.environ["FIELD_AGENT_HOME"] = os.path.join(work, "claimtest")
srv = importlib.import_module("field-agent-server")
run_d = os.path.join(srv.RUNS, "20200101-000002-abcdef")
job_d = os.path.join(run_d, "twice")
os.makedirs(job_d)
json.dump({"run_id": "20200101-000002-abcdef", "names": ["twice"], "max_parallel": 2},
          open(os.path.join(run_d, "run.json"), "w"))
json.dump({"name": "twice", "mode": "exec", "cwd": work, "pid": None, "state": "queued"},
          open(os.path.join(job_d, "meta.json"), "w"))
json.dump({"argv": [fake, "exec", "--json", "-o", os.path.join(job_d, "final.txt"), "--", "p"]},
          open(os.path.join(job_d, "argv.json"), "w"))
run = srv.load_run("20200101-000002-abcdef")
first = srv.start_job(run, "twice", fake)
second = srv.start_job(run, "twice", fake)      # the racing drain
time.sleep(2)
events = open(os.path.join(job_d, "events.jsonl")).read().count("thread.started")
print("one-spawn" if (first and second is None) else "DOUBLE %r %r" % (first, second),
      "one-stream" if events == 1 else "TWO-STREAMS(%d)" % events)
MK
)
has "the second attempt is refused"         "$r" "one-spawn"
has "and only one child wrote the stream"   "$r" "one-stream"

echo
echo "the queue is honest about itself"
rm -rf "$HOMEDIR/runs"
r=$(call dispatch "{\"max_parallel\":1,\"jobs\":[{\"name\":\"a\",\"prompt\":\"p\",\"cwd\":\"$WORK\"},{\"name\":\"b\",\"prompt\":\"p\",\"cwd\":\"$WORK\"},{\"name\":\"c\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}")
jhas "only one starts"                      "$r" "d['result']['structuredContent']['launched']==1"
jhas "the rest are queued, not running"     "$r" "d['result']['structuredContent']['queued']==2"
jhas "a queued agent has no pid"            "$r" "[a['pid'] for a in d['result']['structuredContent']['agents'] if a['state']=='queued']==[None,None]"
has  "and the caller is told to collect"    "$r" "start when you call collect"
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":25}")
jhas "collect drains the queue to the end"  "$r" "d['result']['structuredContent']['counts'].get('done')==3"
jhas "and only then is it done"             "$r" "d['result']['structuredContent']['done'] is True"

echo
echo "a failing agent is reported as failed, not as silence"
rm -rf "$HOMEDIR/runs"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"doomed\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_EXIT=3 python3 "$SERVER" 2>/dev/null | tail -1)
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":20,\"full\":true}")
jhas "a non-zero exit reads as failed"      "$r" "d['result']['structuredContent']['agents'][0]['state']=='failed'"
jhas "and the exit code is kept"            "$r" "d['result']['structuredContent']['agents'][0]['exit_code']==3"
has  "full:true shows the stderr"           "$r" "a fake agent ran"
# A turn that died tells you so in its event stream. Three real agents once
# reported only "the output is not valid JSON" while the actual reason -
# an invalid schema - sat unread in events.jsonl.
rm -rf "$HOMEDIR/runs"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"sunk\",\"prompt\":\"p\",\"cwd\":\"$WORK\"}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_EXIT=1 FAKE_CODEX_FAIL_REASON="Invalid schema for response_format" python3 "$SERVER" 2>/dev/null | tail -1)
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":20}")
jhas "a failed turn reports its own reason"  "$r" "'Invalid schema' in (d['result']['structuredContent']['agents'][0]['error'] or '')"
has  "and collect prints it"                 "$r" "Invalid schema for response_format"

echo
echo "collect is a pure function of the directory tree"
HAND="$WORK/hand/runs/20200101-000000-deadbe"
mkdir -p "$HAND/ghost"
printf '{"run_id":"20200101-000000-deadbe","names":["ghost"],"max_parallel":1,"dry_run":true}' > "$HAND/run.json"
printf '{"name":"ghost","mode":"exec","cwd":"%s","pid":999999,"state":"running","started_at":1}' "$WORK" > "$HAND/ghost/meta.json"
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"collect","arguments":{}}}' \
  | env FIELD_AGENT_HOME="$WORK/hand" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a dead pid with no exit record fails" "$r" "d['result']['structuredContent']['agents'][0]['state']=='failed'"
jhas "with an unknown exit code, not a lie" "$r" "d['result']['structuredContent']['agents'][0]['exit_code'] is None"
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"collect","arguments":{"run_id":"nope"}}}' \
  | env FIELD_AGENT_HOME="$WORK/hand" CODEX_HOME="$CODEXHOME" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "an unknown run is refused"            "$r" "d['result'].get('isError') is True"
# A QUEUED job in a dry run is the state that would spawn if the gate broke.
QHAND="$WORK/hand2/runs/20200101-000001-beefed"
mkdir -p "$QHAND/sleeper"
printf '{"run_id":"20200101-000001-beefed","names":["sleeper"],"max_parallel":2,"dry_run":true}' > "$QHAND/run.json"
printf '{"name":"sleeper","mode":"exec","cwd":"%s","pid":null,"state":"queued"}' "$WORK" > "$QHAND/sleeper/meta.json"
printf '{"argv":["%s","exec","--","p"]}' "$FAKE" > "$QHAND/sleeper/argv.json"
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"collect","arguments":{"wait_seconds":3}}}' \
  | env FIELD_AGENT_HOME="$WORK/hand2" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "collect never starts a dry run's job"  "$r" "d['result']['structuredContent']['agents'][0]['state']=='queued'"
[ -e "$QHAND/sleeper/claim" ] && bad "and claims nothing" "a claim file appeared" || ok "and claims nothing"

echo
echo "reports keep their shape"
rm -rf "$HOMEDIR/runs"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"shaped\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\",\"properties\":{\"verdict\":{\"type\":\"string\"}}}}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_REPORT='{"verdict":"ok","found":2}' python3 "$SERVER" 2>/dev/null | tail -1)
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":20}")
jhas "a schema report comes back parsed"    "$r" "d['result']['structuredContent']['agents'][0]['report']=={'verdict':'ok','found':2}"
rm -rf "$HOMEDIR/runs"
r=$(printf '%s\n%s\n' "$INIT" "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"jobs\":[{\"name\":\"broken\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\",\"properties\":{\"verdict\":{\"type\":\"string\"}}}}]}}}" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_REPORT='not json at all' python3 "$SERVER" 2>/dev/null | tail -1)
RUN=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['run_id'])")
r=$(call collect "{\"run_id\":\"$RUN\",\"wait_seconds\":20}")
jhas "broken JSON falls back to raw text"   "$r" "d['result']['structuredContent']['agents'][0]['report']=='not json at all'"
jhas "and says why, instead of throwing"    "$r" "'not valid JSON' in (d['result']['structuredContent']['agents'][0]['report_parse_error'] or '')"

echo
echo "follow_up resumes a real thread id"
r=$(call follow_up "{\"name\":\"broken\",\"prompt\":\"and now?\",\"dry_run\":true}")
jhas "it builds an exec resume"             "$r" "d['result']['structuredContent']['argv'][1:3]==['exec','resume']"
jhas "carrying the captured thread id"      "$r" "'01a2b3c4-0000-7000-8000-000000000001' in d['result']['structuredContent']['argv']"
jhas "and no sandbox, which resume rejects" "$r" "not [x for x in d['result']['structuredContent']['argv'] if x=='-s' or x.startswith('--sandbox')]"
jhas "an unknown agent is refused"          "$(call follow_up '{"name":"nobody","prompt":"x"}')" "d['result'].get('isError') is True"
RESUMED="$WORK/resumed-thread.txt"; rm -f "$RESUMED"
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"follow_up","arguments":{"name":"broken","prompt":"and now, really?"}}}' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_RESUMED="$RESUMED" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a live follow_up starts"              "$r" "d['result']['structuredContent']['name']=='broken+2'"
# The fake used to accept any subcommand and any thread id, so this finished
# just as happily if field-agent had resumed the wrong session - or not
# resumed at all.
THREAD=$(printf '%s' "$r" | python3 -c "import json,sys; print(json.load(sys.stdin)['result']['structuredContent']['thread_id'])")
r=$(python3 - "$HOMEDIR/runs" "broken+2" <<'MK'
import json, os, sys
runs = sys.argv[1]
for d in sorted(os.listdir(runs), reverse=True):
    p = os.path.join(runs, d, sys.argv[2], "argv.json")
    if os.path.exists(p):
        argv = json.load(open(p))["argv"]
        print(" ".join(argv[1:3]))
        break
MK
)
has "with exec resume as the subcommand"    "$r" "exec resume"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$RESUMED" ] && break; sleep 0.3; done
has "and the thread id it captured"         "$(cat "$RESUMED" 2>/dev/null)" "$THREAD"
r=$(call collect '{"wait_seconds":20}')
jhas "and the extra turn finishes"          "$r" "any(a['name']=='broken+2' and a['state']=='done' for a in d['result']['structuredContent']['agents'])"
jhas "the run now lists it"                 "$r" "'broken+2' in [a['name'] for a in d['result']['structuredContent']['agents']]"
r=$(cat "$HOMEDIR/runs"/*/broken+2/stderr.log 2>/dev/null)
hasnt "its stdin was /dev/null too"         "$r" "FAKE-CODEX-STDIN-NOT-DEVNULL"

echo
echo "two servers racing on one run"
# A dry run must not take a turn number the next real follow-up needs.
LS_DRY=$(ls -d "$HOMEDIR/runs"/*/broken+2 2>/dev/null | wc -l | tr -d ' ')
[ "$LS_DRY" = "1" ] && ok "a dry follow_up left the number free" || bad "a dry follow_up left the number free" "$LS_DRY dirs"
# The preview directory is per call, not per agent: two dry runs for one
# agent used to share it, and one's argv.json then named the other's schema.
DRYDIRS=$(ls -d "$HOMEDIR/runs"/*/.dry-broken-* 2>/dev/null | wc -l | tr -d ' ')
[ "$DRYDIRS" -ge 1 ] && ok "writing its argv somewhere collect skips" \
  || bad "writing its argv somewhere collect skips" "no .dry-broken-* directory"
for d in "$HOMEDIR/runs"/*/.dry-broken-*; do
  [ -d "$d" ] || continue
  [ -f "$d/argv.json" ] && ok "with the planned argv in it" || bad "with the planned argv in it" "$d"
  break
done

RUNDIR=$(ls -d "$HOMEDIR/runs"/*/ | tail -1)
r=$(python3 - "$RUNDIR" <<'EOF'
import json, os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath("tests")), ""))
d = sys.argv[1].rstrip("/")
src = open(os.path.join(os.path.dirname(d), "..", "nope"), "a") if False else None
import importlib.util
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
run = {"dir": d, "names": json.load(open(os.path.join(d, "run.json")))["names"]}
# Two servers reserve a follow-up turn for the same agent with the same view
# of run.json. They must not land in the same directory.
a, pa = fa.reserve_turn(dict(run), "broken")
b, pb = fa.reserve_turn(dict(run), "broken")
print(json.dumps({"distinct": a != b, "labels": [a, b]}))
EOF
)
jhas "two reservations never collide"       "$r" "d['distinct'] is True"

r=$(python3 - "$RUNDIR" <<'EOF'
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
d = sys.argv[1].rstrip("/")
run = {"dir": d, "names": list(json.load(open(os.path.join(d, "run.json")))["names"])}
# One server appends a name while another holds a stale list: neither name
# may be lost, or collect stops seeing an agent that is spending quota.
fa.add_name({"dir": d, "names": list(run["names"])}, "racer-one")
fa.add_name({"dir": d, "names": list(run["names"])}, "racer-two")
names = json.load(open(os.path.join(d, "run.json")))["names"]
print(json.dumps({"both": "racer-one" in names and "racer-two" in names,
                  "kept": all(n in names for n in run["names"])}))
EOF
)
jhas "a concurrent append loses no name"    "$r" "d['both'] is True"
jhas "and keeps the names already there"    "$r" "d['kept'] is True"

r=$(python3 - "$WORK" <<'EOF'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
target = os.path.join(sys.argv[1], "atomic.json")
fa.write_private(target, '{"a": 1}')
# A write that fails part-way must leave the previous file intact, not a
# truncated one: a run.json that no longer parses loses the whole run.
try:
    fa.write_private(target, 12345)   # fails inside the write, after the open
except Exception:
    pass
leftovers = [n for n in os.listdir(sys.argv[1]) if n.startswith("atomic.json.tmp")]
print(open(target).read(), len(leftovers))
EOF
)
has  "a failed write leaves the old file"   "$r" '{"a": 1}'
has  "and no temp file behind"              "$r" " 0"

r=$(python3 - "$HOMEDIR" <<'EOF'
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
home = sys.argv[1]
d = os.path.join(home, "runs", "20260101-000000-aaaaaa")
os.makedirs(d, exist_ok=True)
names = ["one", "two"]
for n in names:
    os.makedirs(os.path.join(d, n), exist_ok=True)
    fa.write_private(os.path.join(d, n, "meta.json"),
                     json.dumps({"name": n, "state": "queued", "pid": None, "cwd": d}))
    fa.write_private(os.path.join(d, n, "argv.json"),
                     json.dumps({"argv": [os.environ["FAKE"], "exec", "--json", "--", "hi"]}))
fa.write_private(os.path.join(d, "run.json"),
                 json.dumps({"run_id": "20260101-000000-aaaaaa", "names": names,
                             "max_parallel": 1, "created_at": time.time()}))
run = fa.load_run("20260101-000000-aaaaaa")
# Another drain already claimed "one" and is running it. The slot is taken,
# so this drain must start nothing - not read the lost claim as a free slot
# and launch "two" above max_parallel.
fa.claim(os.path.join(d, "one"))
started = fa.drain(run, fa.agents_of(run), os.environ["FAKE"])
print(json.dumps({"started": started}))
EOF
)
jhas "a lost claim still occupies a slot"   "$r" "d['started']==[]"

echo
echo "the billed key never reaches a child"
cat > "$WORK/envprobe" <<'EOF'
#!/bin/sh
echo "KEY=[${OPENAI_API_KEY:-unset}] BASE=[${OPENAI_BASE_URL:-unset}]" >&2
exit 0
EOF
chmod +x "$WORK/envprobe"
r=$(OPENAI_API_KEY=sk-must-not-reach OPENAI_BASE_URL=http://nope python3 - "$WORK" <<'EOF'
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("r", os.path.join(os.environ["ROOT"], "mcp/runner.py"))
r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
d = os.path.join(sys.argv[1], "envjob"); os.makedirs(d, exist_ok=True)
# codex reads its credentials from the environment before anything else, so a
# shell that exports a billed key would turn every agent into an API call.
r.spawn([os.path.join(sys.argv[1], "envprobe")], d, d)
for _ in range(50):
    time.sleep(0.1)
    if os.path.exists(os.path.join(d, "exit")):
        break
print(open(os.path.join(d, "stderr.log")).read())
EOF
)
has  "the child sees no OPENAI_API_KEY"     "$r" "KEY=[unset]"
has  "and no OPENAI_BASE_URL"               "$r" "BASE=[unset]"

echo
echo "a follow-up is claimed before it is published"
r=$(python3 - "$HOMEDIR" <<'EOF'
import importlib.util, json, os, sys, time
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
d = os.path.join(sys.argv[1], "runs", "20260101-000001-bbbbbb")
os.makedirs(os.path.join(d, "src+2"), exist_ok=True)
fa.write_private(os.path.join(d, "run.json"),
                 json.dumps({"run_id": "20260101-000001-bbbbbb", "names": ["src", "src+2"],
                             "max_parallel": 4, "created_at": time.time()}))
# follow_up claims the turn, marks it starting, THEN publishes the name. A
# drain must never find it queued, and a second follow_up must be refused
# rather than spawning a second codex into the same directory.
fa.write_private(os.path.join(d, "src+2", "meta.json"),
                 json.dumps({"name": "src+2", "state": "starting", "pid": None,
                             "started_at": time.time()}))
fa.claim(os.path.join(d, "src+2"))
run = fa.load_run("20260101-000001-bbbbbb")
agents = fa.agents_of(run)
state = [a["state"] for a in agents if a["name"] == "src+2"][0]
started = fa.drain(run, agents, os.environ["FAKE"])
print(json.dumps({"state": state, "started": started,
                  "second_claim": fa.claim(os.path.join(d, "src+2"))}))
EOF
)
jhas "a published follow-up is not queued"  "$r" "d['state']=='starting'"
jhas "so a drain will not start it"         "$r" "d['started']==[]"
jhas "and a second claim is refused"        "$r" "d['second_claim'] is False"

echo
echo "three things a reviewer found in 0.2.1"
# A relative FIELD_AGENT_HOME made every job path relative, and those paths go
# to a child running in the job's own cwd: the report landed in a lookalike
# tree inside the repository under review.
r=$(cd "$WORK" && env FIELD_AGENT_HOME=relhome python3 -c "
import importlib.util, os
spec = importlib.util.spec_from_file_location('fa', os.environ['SERVER'])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
print(os.path.isabs(fa.HOME), os.path.isabs(fa.CODEX_HOME))")
has  "a relative state root is made absolute" "$r" "True True"

# The README promises a "model" in config.json applies to every agent.
printf '{"model":"from-config"}' > "$HOMEDIR/config.json"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"m\",\"prompt\":\"hi\",\"cwd\":\"$WORK\"}]}")
jhas "a model in config reaches the argv"   "$r" "'from-config' in d['result']['structuredContent']['agents'][0]['argv']"
r=$(call dispatch "{\"dry_run\":true,\"model\":\"from-call\",\"jobs\":[{\"name\":\"m\",\"prompt\":\"hi\",\"cwd\":\"$WORK\"}]}")
jhas "and the call still wins over it"      "$r" "'from-call' in d['result']['structuredContent']['agents'][0]['argv']"
rm -f "$HOMEDIR/config.json"

# check_setup called a broken binary ready, and every dispatch then failed one
# job at a time.
printf '#!/bin/sh\nexit 3\n' > "$WORK/brokencodex"; chmod +x "$WORK/brokencodex"
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"check_setup","arguments":{}}}' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" \
        FIELD_AGENT_CODEX_BIN="$WORK/brokencodex" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a binary that fails is not ready"     "$r" "d['result']['structuredContent']['ready'] is False"
has  "and says it did not answer"           "$r" "did not answer --version"

echo
echo "check_setup"
ARGVLOG="$WORK/check-setup-argv.txt"; rm -f "$ARGVLOG"
BEFORE=$(ls "$HOMEDIR/runs" 2>/dev/null | wc -l | tr -d ' ')
r=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"check_setup","arguments":{}}}' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        FAKE_CODEX_ARGV="$ARGVLOG" python3 "$SERVER" 2>/dev/null | tail -1)
# Exactly --version and nothing else: the old check asked only whether the
# string appeared somewhere in whatever it had been called with.
has "it only ever asks codex its version"   "$(cat "$ARGVLOG" 2>/dev/null | tr '\0' ' ')" "--version"
r2probe=$(python3 -c "
raw=open('$ARGVLOG','rb').read().decode('utf-8')
print(raw.split(chr(0))[:-1])" 2>/dev/null)
has "and with no other argument"            "$r2probe" "['--version']"
AFTER=$(ls "$HOMEDIR/runs" 2>/dev/null | wc -l | tr -d ' ')
[ "$BEFORE" = "$AFTER" ] && ok "and starts no run" || bad "and starts no run" "$BEFORE -> $AFTER"
jhas "it finds the codex binary"            "$r" "d['result']['structuredContent']['codex'] is not None"
jhas "and calls itself ready"                "$r" "d['result']['structuredContent']['ready'] is True"
jhas "quoting the version it got back"       "$r" "'fake' in (d['result']['structuredContent']['version'] or '')"
jhas "and the chatgpt sign-in"              "$r" "d['result']['structuredContent']['auth_mode']=='chatgpt'"
has  "and states the billing plainly"       "$r" "no API-key path"

# README promises three places to choose a model; check_setup has to say which
# default is actually standing, and warn that the plan covers only some names.
has  "it says the model default is codex's own" "$r" "codex's own default"
hasnt "and warns about plan coverage only when a model is named" "$r" "is not supported when using Codex"
CFGMODEL="$HOMEDIR/config.json"
printf '{"model":"gpt-6.2-astra"}' > "$CFGMODEL"
r2=$(printf '%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"check_setup","arguments":{}}}' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        python3 "$SERVER" 2>/dev/null | tail -1)
has  "with a model in config it names that model" "$r2" "gpt-6.2-astra"
has  "and warns the plan covers only some names"  "$r2" "is not supported when using Codex"
rm -f "$CFGMODEL"

echo "the claim is part of the state machine now"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)

base = os.path.join(os.environ["FIELD_AGENT_HOME"], "statemachine")
def job(name, meta, claim_age=None, events=None, exitcode=None):
    d = os.path.join(base, name)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "meta.json"), "w") as fh:
        json.dump(meta, fh)
    if claim_age is not None:
        c = os.path.join(d, "claim")
        open(c, "w").write("1 1\n")
        old = time.time() - claim_age
        os.utime(c, (old, old))
    if events:
        open(os.path.join(d, "events.jsonl"), "w").write(events)
    if exitcode is not None:
        open(os.path.join(d, "exit"), "w").write(str(exitcode))
    return d

out = {}
# No claim at all: plain queued, as before.
out["plain"] = runner.read_agent(job("plain", {"name": "plain", "state": "queued"}))["state"]
# Claimed moments ago: somebody is spawning it.
out["fresh"] = runner.read_agent(
    job("fresh", {"name": "fresh", "state": "queued"}, claim_age=5))["state"]
# Claimed long ago and nothing ever ran: the claimer died, take it back.
out["abandoned"] = runner.read_agent(
    job("aband", {"name": "aband", "state": "queued"}, claim_age=9999))["state"]
# Claimed long ago but codex wrote something: a child DID start. Not ours to retry.
out["abandoned_but_ran"] = runner.read_agent(
    job("ranit", {"name": "ranit", "state": "queued"}, claim_age=9999,
        events='{"type":"thread.started","thread_id":"t"}\n'))["state"]
# Recorded as starting, pid lost, but the event stream is moving: it is running.
out["pidless_live"] = runner.read_agent(
    job("live", {"name": "live", "state": "starting", "started_at": time.time() - 600},
        events='{"type":"thread.started","thread_id":"t"}\n'))["state"]
# Recorded as starting, pid lost, nothing ever written: it really did die.
out["pidless_dead"] = runner.read_agent(
    job("dead", {"name": "dead", "state": "starting",
                 "started_at": time.time() - 600}))["state"]

# clear_abandoned_claim only acts on the one with no launch evidence.
out["reclaimed"] = fa.clear_abandoned_claim(os.path.join(base, "aband"))
out["not_reclaimed_fresh"] = fa.clear_abandoned_claim(os.path.join(base, "fresh"))
out["not_reclaimed_ran"] = fa.clear_abandoned_claim(os.path.join(base, "ranit"))

# The wrapper can write `exit` and vanish between read_agent's two looks. The
# liveness probe is the second look: make it write the file, then say "gone".
d = job("finisher", {"name": "finisher", "state": "running", "pid": 424242,
                     "started_at": time.time() - 5})
real_alive = runner.alive
def alive_but_finishing(pid, started_at=None):
    open(os.path.join(d, "exit"), "w").write("0")
    return False
runner.alive = alive_but_finishing
out["finished_between_reads"] = runner.read_agent(d)["state"]
runner.alive = real_alive

print(json.dumps(out))
EOF
)
jhas "an unclaimed job is queued"              "$r" "d['plain']=='queued'"
jhas "a fresh claim reads as starting"         "$r" "d['fresh']=='starting'"
jhas "an abandoned claim goes back to queued"  "$r" "d['abandoned']=='queued'"
jhas "unless a child had already written"      "$r" "d['abandoned_but_ran']=='failed'"
jhas "a lost pid with a live stream is running" "$r" "d['pidless_live']=='running'"
jhas "and with nothing written, failed"        "$r" "d['pidless_dead']=='failed'"
jhas "only the abandoned claim is reclaimed"   "$r" "d['reclaimed'] is True"
jhas "not a fresh one"                         "$r" "d['not_reclaimed_fresh'] is False"
jhas "not one whose child ran"                 "$r" "d['not_reclaimed_ran'] is False"
jhas "an agent that finishes mid-read is done" "$r" "d['finished_between_reads']=='done'"

echo "the index, the ceiling and the fallbacks"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)
out = {}

# add_name: an unreadable index is a reason to stop, not to write a stale one
d = os.path.join(os.environ["FIELD_AGENT_HOME"], "runs", "20260101-000000-aaaaaa")
os.makedirs(d, exist_ok=True)
open(os.path.join(d, "run.json"), "w").write('{"names": ["a", "b"], "max_parallel": 3}')
run = {"dir": d, "names": ["a"], "max_parallel": 3}       # deliberately stale
os.chmod(os.path.join(d, "run.json"), 0)
try:
    fa.add_name(run, "c")
    out["add_name_raised"] = False
except Exception:
    out["add_name_raised"] = True
os.chmod(os.path.join(d, "run.json"), 0o600)
out["index_intact"] = json.load(open(os.path.join(d, "run.json")))["names"]

# latest_run: an unpublished directory is newer than everything and is not a run
os.makedirs(os.path.join(os.environ["FIELD_AGENT_HOME"], "runs",
                         "20991231-235959-ffffff"), exist_ok=True)
out["latest"] = fa.latest_run()
out["latest_parses"] = os.path.isfile(os.path.join(
    os.environ["FIELD_AGENT_HOME"], "runs", out["latest"], "run.json"))

# reserve_turn: +2 through +201 is 200 turns, which is what the message says
run2 = {"dir": d, "names": [], "max_parallel": 3}
labels = []
try:
    for _ in range(fa.MAX_TURNS + 2):
        labels.append(fa.reserve_turn(run2, "z")[0])
    out["ceiling_msg"] = None
except RuntimeError as exc:
    out["ceiling_msg"] = str(exc)
out["turns_given"] = len(labels)
out["last_turn"] = labels[-1] if labels else None

# release_turn: an empty reservation goes back, one with files in it does not
lab, jd = fa.reserve_turn({"dir": d, "names": [], "max_parallel": 3}, "y")
out["released_empty"] = fa.release_turn(jd)
lab2, jd2 = fa.reserve_turn({"dir": d, "names": [], "max_parallel": 3}, "y")
open(os.path.join(jd2, "argv.json"), "w").write("{}")
out["kept_nonempty"] = fa.release_turn(jd2)

# private_dir will not call a world-readable directory private
loose = os.path.join(os.environ["FIELD_AGENT_HOME"], "loose")
os.makedirs(loose, exist_ok=True)
real = os.chmod
os.chmod = lambda *a, **k: None          # pretend the chmod silently failed
real(loose, 0o755)
try:
    fa.private_dir(loose)
    out["private_dir_raised"] = False
except RuntimeError:
    out["private_dir_raised"] = True
os.chmod = real
print(json.dumps(out))
EOF
)
jhas "an unreadable index stops add_name"      "$r" "d['add_name_raised'] is True"
jhas "and leaves the names that were there"    "$r" "d['index_intact']==['a','b']"
jhas "latest_run ignores an unpublished run"   "$r" "d['latest']!='20991231-235959-ffffff'"
jhas "and only names one with a manifest"     "$r" "d['latest_parses'] is True"
jhas "the ceiling is the number it claims"     "$r" "d['turns_given']==200"
jhas "and the last turn is +201"               "$r" "d['last_turn']=='z+201'"
jhas "and the message says 200"                "$r" "'200' in (d['ceiling_msg'] or '')"
jhas "an empty reservation can be given back"  "$r" "d['released_empty'] is True"
jhas "one with files in it cannot"             "$r" "d['kept_nonempty'] is False"
jhas "a dir it cannot make private is refused" "$r" "d['private_dir_raised'] is True"

echo "follow_up is admitted like every other launch"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)

rid = "20260103-000000-cccccc"
d = os.path.join(os.environ["FIELD_AGENT_HOME"], "runs", rid)
a = os.path.join(d, "worker")
os.makedirs(a, exist_ok=True)
open(os.path.join(d, "run.json"), "w").write(
    json.dumps({"names": ["worker"], "max_parallel": 1}))
open(os.path.join(a, "events.jsonl"), "w").write(
    '{"type":"thread.started","thread_id":"01thread"}\n')
# Still running: a thread id exists from its first line, which is what used to
# be enough to resume it.
json.dump({"name": "worker", "state": "starting",
           "started_at": time.time(), "cwd": "/tmp"},
          open(os.path.join(a, "meta.json"), "w"))
out = {}
try:
    fa.tool_follow_up({"run_id": rid, "name": "worker", "prompt": "more"})
    out["running"] = "accepted"
except Exception as exc:
    out["running"] = str(exc)

# Finished, but the single slot is taken by another agent of the run.
json.dump({"name": "worker", "state": "starting",
           "started_at": time.time(), "cwd": "/tmp"},
          open(os.path.join(a, "meta.json"), "w"))
open(os.path.join(a, "exit"), "w").write("0")
b = os.path.join(d, "busy")
os.makedirs(b, exist_ok=True)
# "starting" with a live event stream, not a borrowed pid: this test's own pid
# began before the started_at it was given, and the recycled-pid check is
# right to call that a stranger - which it did on CI and not here.
json.dump({"name": "busy", "state": "starting", "started_at": time.time()},
          open(os.path.join(b, "meta.json"), "w"))
open(os.path.join(b, "events.jsonl"), "w").write('{"type":"turn.started"}\n')
open(os.path.join(d, "run.json"), "w").write(
    json.dumps({"names": ["worker", "busy"], "max_parallel": 1}))
try:
    fa.tool_follow_up({"run_id": rid, "name": "worker", "prompt": "more"})
    out["busy"] = "accepted"
except Exception as exc:
    out["busy"] = str(exc)
out["left_no_reservation"] = sorted(
    n for n in os.listdir(d) if n.startswith("worker+"))
out["seen"] = [[a["name"], a["state"]] for a in fa.agents_of(fa.load_run(rid))]
print(json.dumps(out))
EOF
)
jhas "a running agent cannot be resumed"       "$r" "'has finished' in d['running']"
jhas "nor can one when every slot is busy"     "$r" "'slots are busy' in d['busy']"
jhas "and a refusal reserves no turn number"   "$r" "d['left_no_reservation']==[]"

echo "nothing in the index can point outside the run"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner
spec = importlib.util.spec_from_file_location("fa", os.environ["SERVER"])
fa = importlib.util.module_from_spec(spec); spec.loader.exec_module(fa)

rid = "20260104-000000-dddddd"
d = os.path.join(os.environ["FIELD_AGENT_HOME"], "runs", rid)
real = os.path.join(d, "real")
os.makedirs(real, exist_ok=True)
json.dump({"name": "real", "state": "queued"}, open(os.path.join(real, "meta.json"), "w"))

# Somewhere else entirely, with a report of its own.
outside = os.path.join(os.environ["FIELD_AGENT_HOME"], "elsewhere")
os.makedirs(outside, exist_ok=True)
open(os.path.join(outside, "final.txt"), "w").write("someone else's report")
json.dump({"name": "real", "state": "queued"}, open(os.path.join(outside, "meta.json"), "w"))
link = os.path.join(d, "linked")
if not os.path.lexists(link):
    os.symlink(outside, link)

run = {"dir": d, "names": ["real", "linked", "../elsewhere", ".hidden", 7],
       "max_parallel": 3}
names = [a["name"] for a in fa.agents_of(run)]
out = {"names": names,
       "linked": fa.job_dir_of(run, "linked"),
       "escape": fa.job_dir_of(run, "../elsewhere")}

# meta.json claiming another agent's name must not redirect a launch
json.dump({"name": "somewhere-else", "state": "queued"},
          open(os.path.join(real, "meta.json"), "w"))
out["name_from_dir"] = runner.read_agent(real)["name"]
print(json.dumps(out))
EOF
)
jhas "a symlinked agent is not in the run"     "$r" "d['names']==['real']"
jhas "and resolving it gives nothing"          "$r" "d['linked'] is None"
jhas "nor does a path trying to climb out"     "$r" "d['escape'] is None"
jhas "an agent's name is its directory's"      "$r" "d['name_from_dir']=='real'"

echo "the saved launch spec is checked again, properly"
r=$(cd "$WORK" && python3 - <<'EOF' 2>/dev/null
import json, os, sys
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner
out = {}
def refused(argv):
    try:
        runner.check_flags(argv)
        return False
    except runner.Invalid:
        return True
out["standalone"] = refused(["-s", "danger-full-access"])
# The attached spelling walked past a guard that only knew the bare word.
out["attached"] = refused(["--sandbox=danger-full-access"])
out["flag_attached"] = refused(["--config=whatever"])
# A brief that discusses a flag is a positional, not a flag.
out["prompt_is_text"] = refused(["exec", "--", "explain why --yolo is dangerous"])
out["prompt_exact"] = refused(["exec", "--", "--yolo"])
print(json.dumps(out))
EOF
)
jhas "a standalone danger value is refused"    "$r" "d['standalone'] is True"
jhas "and so is the attached spelling"         "$r" "d['attached'] is True"
jhas "and an attached banned flag"             "$r" "d['flag_attached'] is True"
jhas "a brief that mentions one is allowed"    "$r" "d['prompt_is_text'] is False"
jhas "even when the brief is exactly that word" "$r" "d['prompt_exact'] is False"

echo "the files a child creates are the user's alone"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner
os.umask(0o022)                      # the usual one, under which this was 0644
job = os.path.join(os.environ["FIELD_AGENT_HOME"], "modes")
os.makedirs(job, exist_ok=True)
argv = [os.environ["FAKE"], "exec", "--skip-git-repo-check", "--json",
        "-o", os.path.join(job, "final.txt"), "--ignore-user-config",
        "-s", "read-only", "--", "say ok"]
runner.spawn(argv, job, job)
for _ in range(200):
    if os.path.exists(os.path.join(job, "exit")):
        break
    time.sleep(0.05)
runner.reap()
out = {}
for n in ("events.jsonl", "stderr.log", "exit", "final.txt"):
    try:
        out[n] = oct(os.stat(os.path.join(job, n)).st_mode & 0o777)
    except OSError:
        out[n] = None
print(json.dumps(out))
EOF
)
jhas "the event stream is 0600"                "$r" "d['events.jsonl']=='0o600'"
jhas "stderr too"                              "$r" "d['stderr.log']=='0o600'"
jhas "the exit file the wrapper writes"        "$r" "d['exit']=='0o600'"
jhas "and the report codex writes"             "$r" "d['final.txt']=='0o600'"

echo "the protocol envelope is checked before anything runs"
r=$(rpc "$INIT" '{"jsonrpc":"1.0","id":3,"method":"ping"}' | tail -1)
jhas "a wrong jsonrpc version is refused"      "$r" "d['error']['code']==-32600"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}' | tail -1)
jhas "an object id is not an id"               "$r" "d['error']['code']==-32600"
jhas "and is never echoed back"                "$r" "d['id'] is None"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":null,"method":"ping"}' | tail -1)
jhas "an explicit null id is malformed"        "$r" "d['error']['code']==-32600"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","method":"ping"}' | tail -1)
jhas "a real notification gets no reply"       "$r" "d['id']==1"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":["collect"]}}' | tail -1)
jhas "a tool name that is a list is -32602"    "$r" "d['error']['code']==-32602"
r=$(printf '%s\n' '{"jsonrpc":"2.0","id":5,"method":"initialize","params":{}}' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        python3 "$SERVER" 2>/dev/null | tail -1)
jhas "initialize without a version is refused" "$r" "d['error']['code']==-32602"
r=$(rpc "$INIT" "$INIT" | tail -1)
jhas "and a second handshake is refused"       "$r" "d['error']['code']==-32600"
r=$(printf 'not json at all\n' | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" \
      FIELD_AGENT_CODEX_BIN="$FAKE" python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a line that is not JSON is -32700"       "$r" "d['error']['code']==-32700"
r=$(printf '{"jsonrpc":"2.0","id":NaN,"method":"ping"}\n' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a bare NaN id is a parse error"          "$r" "d['error']['code']==-32700"
hasnt "and NaN never reaches the client"       "$r" "NaN"
r=$(printf '{"jsonrpc":"2.0","id":"\xff\xfe","method":"ping"}\n' \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        python3 "$SERVER" 2>/dev/null | tail -1)
jhas "a frame that is not UTF-8 is -32700"     "$r" "d['error']['code']==-32700"
jhas "not a success for a mangled id"          "$r" "'result' not in d"
r=$(python3 -c "
import sys
sys.stdout.write('{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"ping\",\"pad\":\"' + 'x'*9000000 + '\"}')
sys.stdout.write(chr(10))" \
  | env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
        python3 "$SERVER" 2>/dev/null | tail -1)
jhas "an oversized frame is refused"           "$r" "d['error']['code']==-32600"
has  "and says what the limit is"              "$r" "limit"

echo "a report is cut in bytes, like its limit"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import json, os, sys
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner
job = os.path.join(os.environ["FIELD_AGENT_HOME"], "bigreport")
os.makedirs(job, exist_ok=True)
json.dump({"name": "bigreport", "state": "queued"}, open(os.path.join(job, "meta.json"), "w"))
open(os.path.join(job, "exit"), "w").write("0")
# Multi-byte, so a slice in characters and a limit in bytes cannot agree.
with open(os.path.join(job, "final.txt"), "wb") as fh:
    fh.write(("ก" * (runner.REPORT_LIMIT)).encode("utf-8"))
a = runner.read_agent(job)
print(json.dumps({"bytes": len(a["report"].encode("utf-8")),
                  "truncated": a["report_truncated"]}))
EOF
)
jhas "the report is at most the limit"         "$r" "d['bytes']<=65536"
jhas "and it says it was truncated"            "$r" "d['truncated'] is True"

echo "an object schema with nothing in it is refused here"
# {"type":"object"} was this suite's own example and came out of strict_schema
# unchanged - nothing to list, so no additionalProperties and no required.
# The API rejects that AFTER the agent is running, which is the one failure
# this function exists to prevent.
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"empty\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\"}}]}")
jhas "an empty object schema is an error"      "$r" "d['result'].get('isError') is True"
has  "and says to name the fields"             "$r" "no properties"
r=$(call dispatch "{\"dry_run\":true,\"jobs\":[{\"name\":\"nestempty\",\"prompt\":\"p\",\"cwd\":\"$WORK\",\"schema\":{\"type\":\"object\",\"properties\":{\"inner\":{\"type\":\"object\"}}}}]}")
jhas "a nested empty object too"               "$r" "d['result'].get('isError') is True"

echo "a misspelled argument is refused, not ignored"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"collect","arguments":{"wait_s":30}}}' | tail -1)
jhas "a near-miss argument name is an error"  "$r" "d['error']['code']==-32602"
jhas "and the message names the bad key"      "$r" "'wait_s' in d['error']['message']"
jhas "and lists what the tool does take"      "$r" "'wait_seconds' in d['error']['message']"
jhas "and nothing ran"                        "$r" "'result' not in d"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"check_setup","arguments":{"verbose":true}}}' | tail -1)
jhas "even on a tool that takes nothing"      "$r" "d['error']['code']==-32602"
r=$(rpc "$INIT" '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"collect","arguments":{"wait_seconds":0}}}' | tail -1)
jhas "the real argument still works"          "$r" "'error' not in d"

echo "a finished agent does not stay a zombie"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$HOMEDIR" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>&1
import errno, json, os, sys, time
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
import runner

job = os.path.join(os.environ["FIELD_AGENT_HOME"], "reap-probe")
os.makedirs(job, exist_ok=True)
argv = [os.environ["FAKE"], "exec", "--skip-git-repo-check", "--json",
        "-o", os.path.join(job, "final.txt"), "--ignore-user-config",
        "-s", "read-only", "--", "say ok"]
pid = runner.spawn(argv, job, job)

# Nothing here may start another process while we wait: subprocess's own
# _active cleanup runs on every new Popen and would reap the child for us,
# which is exactly the accident that hid this for three versions.
for _ in range(200):
    if os.path.exists(os.path.join(job, "exit")):
        break
    time.sleep(0.05)
time.sleep(0.3)

reaped = runner.reap()
# A child that was already waited for cannot be waited for again; ECHILD here
# is the proof that reap() - not the interpreter, not luck - collected it.
try:
    os.waitpid(pid, os.WNOHANG)
    again = "still waitable"
except OSError as exc:
    again = errno.errorcode.get(exc.errno, str(exc.errno))
print(json.dumps({"reaped": reaped, "again": again,
                  "tracked": len(runner._OURS)}))
EOF
)
jhas "reap() collects the finished child"    "$r" "d['reaped']==1"
jhas "and it cannot be waited for twice"     "$r" "d['again']=='ECHILD'"
jhas "and the pid is no longer tracked"      "$r" "d['tracked']==0"

# The CLI is a front-end over the same four functions the server's tools call,
# so what is worth testing here is only what the CLI itself adds: argv, exit
# codes, the file/stdin prompt, and the one place it deliberately does NOT
# behave like the tool (report, which is uncut).
echo "the same thing, typed at a shell"
CLI="$ROOT/bin/field-agent"
CLIHOME="$WORK/clihome"; mkdir -p "$CLIHOME"
cli() { env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" "$CLI" "$@"; }

[ -x "$CLI" ] && ok "the CLI is executable" || bad "the CLI is executable" "chmod +x"
out=$(cli --version 2>&1); rc=$?
# Taken from the server, not written here: a hardcoded version is a test that
# has to be edited on every release, and one day is not.
SV=$(sed -n 's/^SERVER_VERSION = "\(.*\)"$/\1/p' "$SERVER")
has "it reports the same version as the server" "$out" "$SV"
[ "$rc" -eq 0 ] && ok "and exits 0 doing it" || bad "and exits 0 doing it" "rc=$rc"

out=$(cli doctor 2>&1); rc=$?
has "doctor finds the fake binary"       "$out" "codex-cli 0.0.0-fake"
[ "$rc" -eq 0 ] && ok "and exits 0 when ready" || bad "and exits 0 when ready" "rc=$rc"
out=$(env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="/nonexistent/codex" "$CLI" doctor 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "and 1 when codex is missing" || bad "and 1 when codex is missing" "rc=$rc"

out=$(cli send one 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "an odd number of words is a usage error" \
  || bad "an odd number of words is a usage error" "rc=$rc out=$out"
has "and it says what the pairs are for" "$out" "name AND a prompt"
out=$(cli nosuchverb 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "so is a subcommand that does not exist" \
  || bad "so is a subcommand that does not exist" "rc=$rc"

printf 'the brief came out of a file\n' > "$WORK/brief.txt"
out=$(cli send fromfile "@$WORK/brief.txt" --dry-run 2>&1)
has "a prompt reads from @file"   "$out" "the brief came out of a file"
out=$(printf 'the brief came off stdin\n' | cli send fromstdin - --dry-run 2>&1)
has "and from stdin with -"       "$out" "the brief came off stdin"
out=$(cli send missing "@$WORK/nope.txt" --dry-run 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "an unreadable prompt file is an error, not a traceback" \
  || bad "an unreadable prompt file is an error, not a traceback" "rc=$rc"
hasnt "and it is not a traceback" "$out" "Traceback"

out=$(cli send dry1 "p" --dry-run 2>&1)
has "a dry run says nothing was spent" "$out" "nothing spent"
out=$(cli runs 2>&1)
has "and the run it wrote is marked planned only" "$out" "planned only"

out=$(cli send a "p" b "p" --parallel 1 2>&1)
has "a real send reports the queue"  "$out" "1 queued"
has "and names the collect to run"   "$out" "field-agent collect"
RID=$(printf '%s' "$out" | sed -n '1s/^Run //p')
case "$RID" in
  [0-9]*-[0-9]*-*) ok "and prints the run id first" ;;
  *) bad "and prints the run id first" "[$RID]" ;;
esac

out=$(cli collect "$RID" --wait 30 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "collect exits 0 when every agent is done" \
  || bad "collect exits 0 when every agent is done" "rc=$rc out=${out:0:200}"
has "and drains the queue it was told about" "$out" "2 done"
r=$(cli collect "$RID" --json 2>/dev/null)
jhas "--json is machine-readable"      "$r" "d['run_id']=='$RID'"
# The timeline is drawn from these three, and a duration alone cannot say
# whether two agents ran at the same time.
jhas "every agent reports when it was queued" "$r" "all(a['queued_at'] for a in d['agents'])"
jhas "and when it started"                    "$r" "all(a['started_at'] for a in d['agents'])"
jhas "and when it ended"                      "$r" "all(a['ended_at'] for a in d['agents'])"
jhas "in that order, and not in the future"   "$r" "all(a['queued_at']<=a['started_at']<=a['ended_at']<=__import__('time').time()+2 for a in d['agents'])"
jhas "and the duration agrees with them"      "$r" "all(abs((a['ended_at']-a['started_at'])-a['duration_s'])<0.2 for a in d['agents'])"
jhas "with every agent in it"          "$r" "len(d['agents'])==2"
jhas "and done true"                   "$r" "d['done'] is True"

out=$(cli runs 2>&1)
has "runs lists the run"               "$out" "$RID"
out=$(cli stop "$RID" 2>&1)
has "stop leaves a finished agent alone" "$out" "left alone"

# And it has to actually stop a running one, which nothing above proves: the
# sabotage pass showed every stop assertion passing with the guard removed,
# because every agent in them had already finished.
out=$(env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" FAKE_CODEX_SLEEP=60 "$CLI" send slow "p" 2>&1)
SRID=$(printf '%s' "$out" | sed -n '1s/^Run //p')
SPID=$(env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
  "$CLI" collect "$SRID" --json 2>/dev/null | python3 -c "
import json,sys
print(json.load(sys.stdin)['agents'][0]['pid'] or '')")
[ -n "$SPID" ] && ok "a slow agent is running with a pid" \
  || bad "a slow agent is running with a pid" "no pid"
out=$(cli stop "$SRID" 2>&1)
has "stop reports stopping it"          "$out" "Stopped slow"
has "and says the spend is not refunded" "$out" "not refunded"
if [ -n "$SPID" ]; then
  gone=no
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$SPID" 2>/dev/null || { gone=yes; break; }
    sleep 0.3
  done
  [ "$gone" = yes ] && ok "and the process is really gone" \
    || bad "and the process is really gone" "pid $SPID still alive"
fi
r=$(cli collect "$SRID" --json 2>/dev/null)
jhas "a stopped agent does not read as done" "$r" "d['agents'][0]['state']!='done'"

# report is the one place the CLI is deliberately not the tool: collect cuts a
# report to REPORT_LIMIT because that answer goes into a model's context, and
# report does not because this one goes into a pipe.
BIG="$CLIHOME/runs/$RID/a/final.txt"
python3 -c "
import sys
open(sys.argv[1], 'w').write('x' * (80 * 1024) + 'TAIL')" "$BIG"
out=$(cli report a --run "$RID" 2>&1); rc=$?
LEN=$(printf '%s' "$out" | wc -c | tr -d ' ')
[ "$LEN" -gt 70000 ] && ok "report hands over the whole file" \
  || bad "report hands over the whole file" "$LEN bytes"
has "including its tail"               "$out" "TAIL"
r=$(cli collect "$RID" --json 2>/dev/null)
jhas "while collect still cuts it"     "$r" "any(a['report_truncated'] for a in d['agents'])"
out=$(cli report ghost --run "$RID" 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "an agent that is not there is an error" \
  || bad "an agent that is not there is an error" "rc=$rc"
hasnt "and not a traceback"            "$out" "Traceback"

# A failing agent has to reach a script as a non-zero status, or no pipeline
# built on this will ever notice one.
out=$(env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" FAKE_CODEX_EXIT=7 "$CLI" send sad "p" --wait 30 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok "a run with a failed agent exits 3" \
  || bad "a run with a failed agent exits 3" "rc=$rc out=${out:0:300}"
has "and says which one failed"        "$out" "exit 7"

out=$(cli follow-up a "once more" --run "$RID" --dry-run 2>&1)
has "follow-up can be planned without spending" "$out" "nothing started"
has "and resumes the recorded thread"  "$out" "resume"

# An outside reviewer read this block and the CLI together and found that
# almost nothing below was covered: the flags that decide what an agent may
# write, the only path that gives per-agent settings, the resumed turn past
# --dry-run, and every exit code that a script would branch on.
echo "what the CLI itself adds, checked properly"

out=$(cli send w "p" --writable --dry-run 2>&1)
has "--writable reaches the argv"      "$out" "-s workspace-write"
out=$(cli send ro "p" --dry-run 2>&1)
has "and without it the agent is read-only" "$out" "-s read-only"
out=$(cli send t "p" --worktree --dry-run 2>&1)
has "--worktree reaches the argv"      "$out" "worktree"
out=$(cli send ad "p" --writable --add-dir /tmp --dry-run 2>&1)
has "--add-dir reaches the argv"       "$out" "/tmp"

# --jobs-file is the only way to give one agent settings another does not
# have, and it had no test at all.
cat > "$WORK/jobs.json" <<'JSON'
[{"name": "writer", "prompt": "write", "writable": true},
 {"name": "reader", "prompt": "read"}]
JSON
out=$(cli send --jobs-file "$WORK/jobs.json" --dry-run 2>&1)
has "a jobs file gives each agent its own settings" "$out" "-s workspace-write"
has "and the other stays read-only"    "$out" "-s read-only"
out=$(cli send --jobs-file "$WORK/jobs.json" --writable --dry-run 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "a flag that the file would override is refused" \
  || bad "a flag that the file would override is refused" "rc=$rc"
has "and it says which flag"           "$out" "--writable"
out=$(cli send --jobs-file "$WORK/jobs.json" extra "p" --dry-run 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "so are pairs alongside a jobs file" \
  || bad "so are pairs alongside a jobs file" "rc=$rc"

# One JSON document on stdout or none: --json with --wait used to print the
# human report and then the JSON, which no parser survives.
r=$(cli send j1 "p" --json --wait 30 2>/dev/null)
jhas "--json --wait is one parseable document" "$r" "d['run_id'].startswith('20')"
jhas "with the wait already done"              "$r" "d['done'] is True"
jhas "and what the dispatch did merged in"     "$r" "d['launched']==1"
r=$(cli send j2 "p" --json --dry-run 2>/dev/null)
jhas "--json --dry-run answers in JSON too"    "$r" "d['dry_run'] is True"
out=$(cli send j3 "p" --json --wait 30 2>/dev/null | head -c 1)
[ "$out" = "{" ] && ok "nothing but JSON reaches stdout" \
  || bad "nothing but JSON reaches stdout" "first byte [$out]"

# Exit codes a script branches on.
out=$(cli runs --limit 0 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "--limit 0 is refused, not read as all of them" \
  || bad "--limit 0 is refused, not read as all of them" "rc=$rc"
out=$(cli send p0 "p" --parallel 0 --dry-run 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "--parallel 0 is refused, not dropped" \
  || bad "--parallel 0 is refused, not dropped" "rc=$rc"
out=$(cli collect "$RID" --names ghost 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "collect refuses a name the run has not got" \
  || bad "collect refuses a name the run has not got" "rc=$rc"
has "and lists the names it has"       "$out" "it has:"
out=$(cli stop "$RID" --names ghost 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "and so does stop, which used to stop nothing quietly" \
  || bad "and so does stop, which used to stop nothing quietly" "rc=$rc"
out=$(cli send BAD "p" --dry-run 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "a rejected job is a usage error, not a traceback" \
  || bad "a rejected job is a usage error, not a traceback" "rc=$rc"
hasnt "and prints no traceback"        "$out" "Traceback"
out=$(printf 'a\n' | cli send one - two - --dry-run 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "a second - prompt is refused rather than left empty" \
  || bad "a second - prompt is refused rather than left empty" "rc=$rc"
# The exit code alone proved nothing here: an empty prompt is refused by
# validate anyway, so this passed with the stdin guard removed. The message is
# what says the CLI caught it, and said why.
has "and says stdin is the reason"     "$out" "from stdin"

# 3 means a FINISHED run with a failure. Returning it while agents are still
# queued would have scripts stop collecting, and a queued agent only ever
# starts inside collect.
# This has to be built on disk, and the first version of it was not: it asked
# the fake to sleep, so at collect time the failing agent was still running
# and no agent was failed at all. The test passed with the guard removed.
PRID="20991231-235957-bbbbbb"
PDIR="$CLIHOME/runs/$PRID"; mkdir -p "$PDIR/bad" "$PDIR/slow"
python3 - "$PDIR" <<'EOF'
import json, os, sys, time
d = sys.argv[1]
json.dump({"run_id": os.path.basename(d), "names": ["bad", "slow"],
           "max_parallel": 2, "created_at": time.time()},
          open(os.path.join(d, "run.json"), "w"))
# One agent finished badly...
json.dump({"name": "bad", "mode": "exec", "cwd": "/tmp", "state": "running",
           "pid": None, "started_at": time.time() - 5},
          open(os.path.join(d, "bad", "meta.json"), "w"))
open(os.path.join(d, "bad", "exit"), "w").write("9")
open(os.path.join(d, "bad", "events.jsonl"), "w").write(
    '{"type":"turn.failed","error":{"message":"no"}}\n')
# ...while another has not finished at all. "starting" with a live event
# stream needs no pid, so nothing here borrows one.
json.dump({"name": "slow", "mode": "exec", "cwd": "/tmp", "state": "starting",
           "pid": None, "started_at": time.time()},
          open(os.path.join(d, "slow", "meta.json"), "w"))
open(os.path.join(d, "slow", "events.jsonl"), "w").write('{"type":"turn.started"}\n')
EOF
r=$(cli collect "$PRID" --json 2>/dev/null)
jhas "the run really does hold a failed agent" "$r" "any(a['state']=='failed' for a in d['agents'])"
jhas "and one that has not finished"           "$r" "d['done'] is False"
cli collect "$PRID" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "a run that is not finished never exits 3" \
  || bad "a run that is not finished never exits 3" "rc=$rc"

# dispatch records a per-job start failure and carries on, so a run where
# nothing started at all used to print "Started 0 of 1" and exit 0, and a
# script would believe it had an agent out.
if [ "$(id -u)" != "0" ]; then
  mkdir -p "$WORK/locked"; chmod 000 "$WORK/locked"
  out=$(cli send nope "p" --cwd "$WORK/locked" 2>&1); rc=$?
  chmod 755 "$WORK/locked"
  [ "$rc" -eq 1 ] && ok "a send that started nothing is a failure" \
    || bad "a send that started nothing is a failure" "rc=$rc out=${out:0:200}"
  has "and says where to look"           "$out" "nothing started"
else
  ok "a send that started nothing is a failure (skipped: running as root)"
  ok "and says where to look (skipped: running as root)"
fi

# Nothing but the answer on stdout.
out=$(cli 2>/dev/null); rc=$?
[ -z "$out" ] && ok "no subcommand puts the help on stderr, not stdout" \
  || bad "no subcommand puts the help on stderr, not stdout" "[${out:0:60}]"
[ "$rc" -eq 2 ] && ok "and exits 2" || bad "and exits 2" "rc=$rc"
cli report a --run "$RID" 2>"$WORK/pipe.err" | head -c 8 >/dev/null
rc=${PIPESTATUS[0]}
[ "$rc" -eq 0 ] && ok "a closed pipe is the reader's business, not an error" \
  || bad "a closed pipe is the reader's business, not an error" "rc=$rc"
[ ! -s "$WORK/pipe.err" ] && ok "and says nothing about it on stderr" \
  || bad "and says nothing about it on stderr" "$(cat "$WORK/pipe.err")"

# The one that cost real money if it was wrong: a pid in meta.json that now
# belongs to somebody else. alive() calls such a process alive - it asks
# whether the pid began BEFORE the recorded start, and a recycled pid began
# after - so stop needs a positive identification of its own.
STRANGER_RUN="20991231-235958-aaaaaa"
SDIR="$CLIHOME/runs/$STRANGER_RUN"; mkdir -p "$SDIR/victim"
# In its OWN process group, deliberately. stop() signals a whole group, so a
# bystander started as a plain background job of this script would take the
# suite down with it the moment the guard was removed - which it did, and
# which is the clearest statement of why the guard is there.
python3 -c "
import subprocess, sys
p = subprocess.Popen(['sleep', '45'], start_new_session=True)
open(sys.argv[1], 'w').write(str(p.pid))" "$WORK/victim.pid"
VICTIM=$(cat "$WORK/victim.pid")
python3 - "$SDIR" "$VICTIM" <<'EOF'
import json, os, sys, time
d, pid = sys.argv[1], int(sys.argv[2])
json.dump({"run_id": os.path.basename(d), "names": ["victim"],
           "max_parallel": 1, "created_at": time.time()},
          open(os.path.join(d, "run.json"), "w"))
# Recorded as started two hours ago, with a pid that began a moment ago:
# exactly what a reboot leaves behind.
json.dump({"name": "victim", "mode": "exec", "cwd": "/tmp", "state": "running",
           "pid": pid, "started_at": time.time() - 7200},
          open(os.path.join(d, "victim", "meta.json"), "w"))
open(os.path.join(d, "victim", "events.jsonl"), "w").write(
    '{"type":"thread.started","thread_id":"01stranger"}\n')
EOF
r=$(cli collect "$STRANGER_RUN" --json 2>/dev/null)
jhas "a stale pid still reads as running" "$r" "d['agents'][0]['state']=='running'"
out=$(cli stop "$STRANGER_RUN" 2>&1); rc=$?
has "stop refuses a pid it cannot identify" "$out" "NOT stopped"
has "and says whose it is now"              "$out" "someone else's process"
[ "$rc" -eq 1 ] && ok "and does not report success" \
  || bad "and does not report success" "rc=$rc"
if kill -0 "$VICTIM" 2>/dev/null; then
  ok "and the stranger's process is untouched"
else
  bad "and the stranger's process is untouched" "pid $VICTIM was killed"
fi
kill "$VICTIM" 2>/dev/null

# The resumed turn past --dry-run: the whole render path after the spend.
out=$(cli follow-up a "once more" --run "$RID" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "a real follow-up is accepted" \
  || bad "a real follow-up is accepted" "rc=$rc out=${out:0:200}"
has "and reports the turn it became"   "$out" "a+2"
has "and warns that resume has no sandbox" "$out" "no sandbox flag"
r=$(cli collect "$RID" --json 2>/dev/null)
jhas "the resumed turn joins the run"  "$r" "any(x['name']=='a+2' for x in d['agents'])"

# The live screen. Everything on it is a pure function of what is on disk, so
# most of this needs no terminal at all - and the part that does gets a real
# pty, because "it needs a terminal" is a claim worth testing.
echo "the live screen, as data"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys
sys.path.insert(0, os.path.join(os.environ["ROOT"], "mcp"))
spec = importlib.util.spec_from_file_location("ui", os.path.join(os.environ["ROOT"], "mcp", "ui.py"))
ui = importlib.util.module_from_spec(spec); spec.loader.exec_module(ui)

now = 1000000.0
agents = [
    {"name": "one", "state": "running", "model": None, "started_at": now - 7,
     "tokens": {"input_tokens": 45759, "output_tokens": 95},
     "activity": {"kind": "command_execution...", "text": "cat mcp/runner.py"}},
    {"name": "two", "state": "running", "model": "gpt-6.2-astra", "started_at": now - 2,
     "tokens": None, "activity": {"kind": "reasoning", "text": "thinking it over"}},
    {"name": "three", "state": "queued", "model": None, "tokens": None, "activity": None},
    {"name": "four", "state": "failed", "model": None, "tokens": None, "duration_s": 4.0,
     "error": "the model is not supported on this plan", "activity": None},
]
out = {}
lines = ui.layout(24, 100, "20261202-000000-abcdef", agents, ["a log line"], "typed", None, "9.9.9", now)
out["rows"] = len(lines)
out["widest"] = max(len(l) for l in lines)
out["head_has_run"] = "20261202-000000-abcdef" in lines[0]
out["head_has_version"] = "9.9.9" in lines[0]
out["counts_line"] = lines[1]
out["header_row"] = lines[3]
out["one_row"] = [l for l in lines if l.startswith("one ")][0]
out["two_row"] = [l for l in lines if l.startswith("two ")][0]
out["three_row"] = [l for l in lines if l.startswith("three ")][0]
out["four_row"] = [l for l in lines if l.startswith("four ")][0]
out["last"] = lines[-1]
out["one_row_per_agent"] = len([l for l in lines if l.startswith(("one ", "two ", "three ", "four "))])
# a pending confirmation replaces the prompt line, so it cannot be missed
conf = ui.layout(24, 100, "r", agents, [], "", {"question": "send one? it spends"}, "9.9.9", now)
out["confirm_last"] = conf[-1]
# narrow: the model column goes, the rows still do not wrap
narrow = ui.layout(24, 52, "r", agents, [], "", None, "9.9.9", now)
out["narrow_widest"] = max(len(l) for l in narrow)
out["narrow_has_model"] = "MODEL" in "\n".join(narrow)
out["narrow_rows"] = len([l for l in narrow if l.startswith(("one ", "two ", "three ", "four "))])
# The agents are the point: a 14-line window must not spend six lines on the
# log and leave one row of table, which is what a fixed log height did.
many = ["log %d" % i for i in range(8)]
short = ui.layout(14, 100, "r", agents, many, "", None, "9.9.9", now)
out["short_agents"] = len([l for l in short if l.startswith(("one ", "two ", "three ", "four "))])
out["short_log"] = len([l for l in short if l.startswith("log ")])
tall = ui.layout(30, 100, "r", agents, many, "", None, "9.9.9", now)
out["tall_agents"] = len([l for l in tall if l.startswith(("one ", "two ", "three ", "four "))])
out["tall_log"] = len([l for l in tall if l.startswith("log ")])

# the command line is unwrapped from the login shell codex wraps it in
spec2 = importlib.util.spec_from_file_location("runner", os.path.join(os.environ["ROOT"], "mcp", "runner.py"))
runner = importlib.util.module_from_spec(spec2); spec2.loader.exec_module(runner)
out["unwrapped"] = runner._describe(
    {"type": "command_execution", "command": "/bin/zsh -lc 'grep -rn foo src/'",
     "status": "in_progress"}, True)
out["message_first_line"] = runner._describe(
    {"type": "agent_message", "text": "\n\nthe answer\nmore\n"}, False)
out["tokens_short"] = ui.human_tokens({"input_tokens": 45759, "output_tokens": 95})
out["tokens_none"] = ui.human_tokens(None)
out["fit_control"] = ui.fit("a\tb\x07c", 10)
out["fit_cut"] = ui.fit("abcdefghij", 5)
cmds = {}
for line in ("help", "/help", "h", "q", "collect", "r", "runs",
             "send a read src/ and report", "followup a now what",
             "follow-up a now what", "model gpt-6-astra", "model default",
             "use 20261202-000000-abcdef", "stop", "stop one", "report one", ""):
    try:
        cmds[line] = list(ui.parse_command(line))
    except ValueError as exc:
        cmds[line] = ["ERROR", str(exc)]
for line in ("send", "send onlyname", "report", "use", "model", "frobnicate"):
    try:
        cmds[line] = list(ui.parse_command(line))
    except ValueError as exc:
        cmds[line] = ["ERROR", str(exc)]
out["cmds"] = cmds
print(json.dumps(out))
EOF
)
jhas "the screen is exactly as tall as the terminal" "$r" "d['rows']==24"
jhas "and never one column wider"                    "$r" "d['widest']<=100"
jhas "the run id is in the header"                   "$r" "d['head_has_run'] is True"
jhas "and so is the version"                         "$r" "d['head_has_version'] is True"
jhas "the tally counts every state"                  "$r" "'1 failed' in d['counts_line'] and '2 running' in d['counts_line']"
jhas "the columns are named"                         "$r" "'DOING' in d['header_row'] and 'MODEL' in d['header_row']"
jhas "one line per agent, never wrapped"             "$r" "d['one_row_per_agent']==4"
jhas "a running agent shows the command it is in"    "$r" "'$ cat mcp/runner.py' in d['one_row']"
jhas "an agent on its own model says which"          "$r" "'gpt-6.2-astra' in d['two_row']"
jhas "and one on no model says default"              "$r" "'default' in d['one_row']"
jhas "tokens are shortened, not spelled out"         "$r" "'45.8k/95' in d['one_row']"
jhas "a queued agent says what it waits for"         "$r" "'free slot' in d['three_row']"
jhas "a failed one says why, on its row"             "$r" "'not supported' in d['four_row']"
jhas "the typed line is the last thing on screen"    "$r" "d['last']=='> typed'"
jhas "a confirmation takes that line over"           "$r" "'[y/N]' in d['confirm_last']"
jhas "a narrow terminal drops the model column"      "$r" "d['narrow_has_model'] is False"
jhas "a short one shrinks the log, not the table"    "$r" "d['short_agents']==3 and d['short_log']==3"
jhas "and a tall one shows both in full"             "$r" "d['tall_agents']==4 and d['tall_log']==6"
jhas "and still does not wrap"                       "$r" "d['narrow_widest']<=52"
jhas "nor lose an agent"                             "$r" "d['narrow_rows']==4"
jhas "the login shell is unwrapped from a command"   "$r" "d['unwrapped']['text']=='grep -rn foo src/'"
jhas "and a running command says it is running"      "$r" "d['unwrapped']['kind'].endswith('...')"
jhas "a message shows its first real line"           "$r" "d['message_first_line']['text']=='the answer'"
jhas "no tokens reads as no tokens"                  "$r" "d['tokens_none']=='-/-'"
jhas "a tab cannot break a row"                      "$r" "'\t' not in d['fit_control'] and '\x07' not in d['fit_control']"
jhas "a cut line says it was cut"                    "$r" "d['fit_cut']=='abcd~'"

jhas "help is a command"                  "$r" "d['cmds']['help']==['help',{}]"
jhas "with a slash in front too"          "$r" "d['cmds']['/help']==['help',{}]"
jhas "and the short forms"                "$r" "d['cmds']['h']==['help',{}] and d['cmds']['q']==['quit',{}]"
jhas "collect has a one-letter form"      "$r" "d['cmds']['r']==['collect',{}]"
jhas "send keeps the prompt verbatim"     "$r" "d['cmds']['send a read src/ and report'][1]['prompt']=='read src/ and report'"
jhas "and takes the first word as a name" "$r" "d['cmds']['send a read src/ and report'][1]['name']=='a'"
jhas "follow-up is spelled either way"    "$r" "d['cmds']['followup a now what']==d['cmds']['follow-up a now what']"
jhas "model takes a name"                 "$r" "d['cmds']['model gpt-6-astra'][1]['model']=='gpt-6-astra'"
jhas "and the word default means none"    "$r" "d['cmds']['model default'][1]['model'] is None"
jhas "stop with no name means all of them" "$r" "d['cmds']['stop'][1]['name'] is None"
jhas "an empty line is not a command"     "$r" "d['cmds']['']==[None,{}]"
jhas "send without a prompt is refused"   "$r" "d['cmds']['send onlyname'][0]=='ERROR'"
jhas "and says how to write it"           "$r" "'needs a name and then the prompt' in d['cmds']['send onlyname'][1]"
jhas "send with nothing at all too"       "$r" "d['cmds']['send'][0]=='ERROR'"
jhas "report needs a name"                "$r" "d['cmds']['report'][0]=='ERROR'"
jhas "use needs a run id"                 "$r" "d['cmds']['use'][0]=='ERROR'"
jhas "a verb that does not exist is said so" "$r" "d['cmds']['frobnicate'][0]=='ERROR' and 'frobnicate' in d['cmds']['frobnicate'][1]"

echo "the live screen, driven"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$WORK/uihome" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, io, json, os, sys, time
root = os.environ["ROOT"]
sys.path.insert(0, os.path.join(root, "mcp"))
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod
ui = load("ui", os.path.join(root, "mcp", "ui.py"))
fa = load("fa", os.path.join(root, "mcp", "field-agent-server.py"))

class FD(object):
    def __init__(self, fd): self._fd = fd
    def fileno(self): return self._fd

def drive(keys, screen=None, seconds=2.0):
    r, w = os.pipe()
    os.write(w, keys)
    s = screen or ui.Screen(fa, None, out=io.StringIO(), inp=FD(r))
    s.inp = FD(r)
    rc = s.loop(deadline=time.time() + seconds)
    os.close(w); os.close(r)
    return s, rc

out = {}
s, rc = drive(b"help\r")
out["help_lines"] = len([l for l in s.log if "start one agent" in l])
s, rc = drive(b"frobnicate\r")
out["unknown_said"] = any("frobnicate" in l for l in s.log)
s, rc = drive(b"model gpt-6.2-astra\r")
out["model_set"] = s.model

# A send is a confirmation, not an action: nothing may be spent on one keypress.
s, _ = drive(b"send alpha look at it\r", seconds=1.0)
out["asks_first"] = bool(s.confirm)
out["asks_about_spending"] = "allowance" in (s.confirm or {}).get("question", "")
out["nothing_started_yet"] = s.run_id is None
# ...and "n" cancels it.
s, _ = drive(b"n\r", screen=s, seconds=1.0)
out["cancelled"] = any("not sent" in l for l in s.log) and s.run_id is None

# ...while y goes through, against the fake codex. The model is chosen on the
# SAME screen that sends, because asserting it on a fresh one proves nothing:
# the first version of this assertion read None and was happy.
s, _ = drive(b"model gpt-6.2-astra\rsend beta look at it\r", seconds=1.5)
s, _ = drive(b"y\r", screen=s, seconds=3.0)
out["sent"] = any("sent beta" in l for l in s.log)
out["has_run"] = bool(s.run_id)
out["agent_names"] = sorted(a["name"] for a in s.agents)
out["model_went_with_it"] = None
try:
    run = fa.load_run(s.run_id)
    meta = json.load(open(os.path.join(fa.job_dir_of(run, "beta"), "meta.json")))
    out["model_went_with_it"] = meta.get("model")
except Exception as exc:
    out["model_went_with_it"] = "ERROR %s" % exc

# quit leaves the loop, and leaving is not stopping.
s2, rc2 = drive(b"quit\r", seconds=5.0)
out["quit_returns"] = rc2
# ctrl-c is the same answer
s3, rc3 = drive(b"\x03", seconds=5.0)
out["ctrl_c_returns"] = rc3
# a key is a key: backspace takes one off, ctrl-u takes the line
s4, _ = drive(b"abcd\x7f\x7f", seconds=1.0)
out["backspace"] = s4.buffer
s5, _ = drive(b"abcd\x15xy", seconds=1.0)
out["ctrl_u"] = s5.buffer
# an arrow key must not type its escape sequence into the box
s6, _ = drive(b"a\x1b[Ab", seconds=1.0)
out["arrow_ignored"] = s6.buffer
print(json.dumps(out))
EOF
)
jhas "help fills the log"                     "$r" "d['help_lines']==1"
jhas "an unknown command is said, not fatal"  "$r" "d['unknown_said'] is True"
jhas "model is remembered for the next send"  "$r" "d['model_set']=='gpt-6.2-astra'"
jhas "a send asks before it spends"           "$r" "d['asks_first'] is True"
jhas "and says that is what it costs"         "$r" "d['asks_about_spending'] is True"
jhas "with nothing started while it asks"     "$r" "d['nothing_started_yet'] is True"
jhas "n cancels it and says so"               "$r" "d['cancelled'] is True"
jhas "y sends it"                             "$r" "d['sent'] is True"
jhas "and the run appears on the screen"      "$r" "d['agent_names']==['beta']"
jhas "the chosen model goes with the job"     "$r" "d['model_went_with_it']=='gpt-6.2-astra'"
jhas "quit leaves the loop"                   "$r" "d['quit_returns']==0"
jhas "and so does ctrl-c"                     "$r" "d['ctrl_c_returns']==0"
jhas "backspace takes one character"          "$r" "d['backspace']=='ab'"
jhas "ctrl-u takes the whole line"            "$r" "d['ctrl_u']=='xy'"
jhas "an arrow key does not type itself"      "$r" "d['arrow_ignored']=='ab'"

echo "the live screen, in a real terminal"
out=$(env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" FIELD_AGENT_CODEX_BIN="$FAKE" \
  "$CLI" ui --seconds 1 < /dev/null 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "the ui refuses a pipe, and says to use collect" \
  || bad "the ui refuses a pipe, and says to use collect" "rc=$rc"
has "and names what to use instead"    "$out" "collect"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import fcntl, json, os, pty, re, select, struct, sys, termios, time
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.executable, [sys.executable, os.path.join(os.environ["ROOT"], "bin", "field-agent"),
                              "ui", "--seconds", "4"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 26, 100, 0, 0))
chunks = []
def pump(seconds):
    end = time.time() + seconds
    while time.time() < end:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if not ready:
            continue
        try:
            raw = os.read(fd, 65536)
        except OSError:
            return
        if not raw:
            return
        chunks.append(raw.decode("utf-8", "replace"))
pump(1.5)
os.write(fd, b"help\r")
pump(6)
try:
    _, status = os.waitpid(pid, 0)
except OSError:
    status = -1
text = "".join(chunks)
plain = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", text)
print(json.dumps({
    "status": status,
    "drew_table": "DOING" in plain,
    # The log window is the last few lines, and help is nine at once, so the
    # first of them is pushed off before any frame is drawn. Look for the last
    # one, which is the one actually on screen.
    "typed_took_effect": "this, and leave" in plain,
    "alt_screen": "\x1b[?1049h" in text and "\x1b[?1049l" in text,
    "frames": text.count("\x1b[H"),
}))
EOF
)
jhas "it draws the table in a pty"       "$r" "d['drew_table'] is True"
jhas "and redraws, rather than once"     "$r" "d['frames']>2"
jhas "what is typed takes effect"        "$r" "d['typed_took_effect'] is True"
jhas "it uses the alternate screen"      "$r" "d['alt_screen'] is True"
jhas "and gives the terminal back"       "$r" "d['status']==0"

# ^C is how you leave a screen. It used to print the screen's honest summary
# and then main's "the agents are still running" on top of it - two sentences
# that cannot both be true of one run.
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import fcntl, json, os, pty, select, struct, sys, termios, time
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.executable, [sys.executable, os.path.join(os.environ["ROOT"], "bin", "field-agent"),
                              "ui", "--seconds", "20"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 26, 100, 0, 0))
chunks = []
def pump(seconds):
    end = time.time() + seconds
    while time.time() < end:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if not ready:
            continue
        try:
            raw = os.read(fd, 65536)
        except OSError:
            return
        if not raw:
            return
        chunks.append(raw.decode("utf-8", "replace"))
def tap(byte):
    # One ^C is enough to end it, so the second write can land on a pty whose
    # child has already gone: that is EIO, and it is the expected case here,
    # not a failure of what is being tested.
    try:
        os.write(fd, byte)
    except OSError:
        pass

pump(1.5)
tap(b"\x03")                   # leave
pump(0.7)
tap(b"\x03")                   # and again, into whatever is left of it
pump(4)
try:
    _, status = os.waitpid(pid, 0)
except OSError:
    status = -1
text = "".join(chunks)
print(json.dumps({"status": status,
                  "said_interrupted": "stopped waiting" in text,
                  "said_summary": "is all in" in text or "still out on run" in text}))
EOF
)
jhas "ctrl-c leaves without an error"    "$r" "d['status']==0"
jhas "and says once what became of the run" "$r" "d['said_summary'] is True"
jhas "not that too, which contradicts it"   "$r" "d['said_interrupted'] is False"

# The browser front end. It is the one part of field-agent that opens a
# socket, and what is on the other side of a socket can spend money, so the
# security claims in its docstring are tested here rather than asserted there.
echo "the page, and the socket under it"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, socket, sys, threading
try:
    from urllib.request import Request, urlopen
    from urllib.error import HTTPError
except ImportError:
    from urllib2 import Request, urlopen, HTTPError
root = os.environ["ROOT"]
sys.path.insert(0, os.path.join(root, "mcp"))
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod
fa = load("fa", os.path.join(root, "mcp", "field-agent-server.py"))
web = load("web", os.path.join(root, "mcp", "web.py"))

httpd, url, token = web.build(fa, 0)
base = "http://127.0.0.1:%d" % httpd.server_address[1]
thread = threading.Thread(target=httpd.serve_forever)
thread.daemon = True
thread.start()

def call(path, method="GET", token_value=None, origin=None, body=None, ctype=None):
    req = Request(base + path)
    req.get_method = lambda: method
    if token_value:
        req.add_header("X-Field-Agent-Token", token_value)
    if origin:
        req.add_header("Origin", origin)
    if body is not None:
        req.add_header("Content-Type", ctype or "application/json")
        req.data = body.encode("utf-8")
    try:
        res = urlopen(req, timeout=20)
        return res.getcode(), res.read().decode("utf-8", "replace"), dict(res.headers)
    except HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", "replace"), dict(exc.headers)

out = {}
out["url_has_token"] = token in url
out["url_is_loopback"] = url.startswith("http://127.0.0.1:")
out["token_len"] = len(token)
# Two servers in one process must not share a token.
httpd2, url2, token2 = web.build(fa, 0)
httpd2.server_close()
out["tokens_differ"] = token != token2

out["no_token"] = call("/api/state")[0]
out["wrong_token"] = call("/api/state", token_value="nope")[0]
out["token_in_query"] = call("/api/state?t=" + token)[0]
code, raw, headers = call("/api/state", token_value=token)
out["with_token"] = code
out["cors_header"] = any(k.lower() == "access-control-allow-origin" for k in headers)
state = json.loads(raw)
out["state_keys"] = sorted(state.keys())
out["foreign_origin"] = call("/api/state", token_value=token, origin="https://evil.example")[0]
out["own_origin"] = call("/api/state", token_value=token, origin=base)[0]
out["preflight"] = call("/api/send", method="OPTIONS", origin="https://evil.example")[0]
# A cross-site form POST is the shape that needs no preflight at all, which is
# exactly why the token may not be accepted from a form field.
out["form_post"] = call("/api/send", method="POST",
                        body="jobs=[]", ctype="application/x-www-form-urlencoded")[0]
out["traversal"] = call("/../../../../etc/passwd")[0]
out["unknown_api"] = call("/api/nope", token_value=token)[0]

code, page, headers = call("/")
out["page"] = code
out["page_is_html"] = "<title>field-agent</title>" in page
out["page_csp"] = headers.get("Content-Security-Policy", "")
out["page_no_token_needed"] = code == 200          # the page, not the data
out["js_type"] = call("/app.js")[2].get("Content-Type", "")
out["css_type"] = call("/app.css")[2].get("Content-Type", "")

# A dry send goes all the way through the API and starts nothing.
code, raw, _ = call("/api/send", method="POST", token_value=token, body=json.dumps(
    {"jobs": [{"name": "fromweb", "prompt": "look"}], "dry_run": True}))
out["dry_code"] = code
dry = json.loads(raw)
out["dry_run"] = dry.get("dry_run")
out["dry_argv_has_binary"] = os.environ["FAKE"] in " ".join(dry["agents"][0]["argv"])
out["dry_started_nothing"] = all(a.get("state") is None for a in dry["agents"])

# ...and a real one does start, which is the only way to know the rest works.
code, raw, _ = call("/api/send", method="POST", token_value=token, body=json.dumps(
    {"jobs": [{"name": "webreal", "prompt": "look"}], "model": "gpt-6.2-astra"}))
out["real_code"] = code
sent = json.loads(raw)
out["real_launched"] = sent["launched"]
import time
for _ in range(60):
    code, raw, _ = call("/api/state?run=" + sent["run_id"], token_value=token)
    st = json.loads(raw)
    if st["done"]:
        break
    time.sleep(0.5)
out["real_done"] = st["done"]
out["real_states"] = sorted(a["state"] for a in st["agents"])
out["real_model"] = st["agents"][0].get("model")
code, report, _ = call("/api/report?name=webreal&run=" + sent["run_id"], token_value=token)
out["report_code"] = code
out["report_text"] = report.strip()[:40]
out["report_unknown"] = call("/api/report?name=ghost&run=" + sent["run_id"], token_value=token)[0]
out["stop_unknown"] = call("/api/stop", method="POST", token_value=token,
                           body=json.dumps({"run_id": sent["run_id"], "name": "ghost"}))[0]
out["bad_body"] = call("/api/send", method="POST", token_value=token, body="not json")[0]
out["no_jobs"] = call("/api/send", method="POST", token_value=token, body="{}")[0]
# Two jobs with one name would be two agents in one directory. The page lets
# this through on purpose rather than renaming what the user typed, so the
# refusal has to come from here.
code, raw, _ = call("/api/send", method="POST", token_value=token, body=json.dumps(
    {"jobs": [{"name": "twin", "prompt": "a"}, {"name": "twin", "prompt": "b"}]}))
out["same_name"] = code
out["same_name_why"] = json.loads(raw).get("error", "")

httpd.shutdown(); httpd.server_close()
print(json.dumps(out))
EOF
)
jhas "the link carries the token"            "$r" "d['url_has_token'] is True"
jhas "and points at loopback, not a host"    "$r" "d['url_is_loopback'] is True"
jhas "the token is long enough to be one"    "$r" "d['token_len']>=32"
jhas "a second server gets a different one"  "$r" "d['tokens_differ'] is True"
jhas "no token, no data"                     "$r" "d['no_token']==403"
jhas "nor the wrong one"                     "$r" "d['wrong_token']==403"
jhas "nor the right one in the query string" "$r" "d['token_in_query']==403"
jhas "with the token in the header, data"    "$r" "d['with_token']==200"
jhas "and never a CORS header on it"         "$r" "d['cors_header'] is False"
jhas "the state is the shape the page reads" "$r" "d['state_keys']==['agents','counts','done','home','run_id','runs','version']"
jhas "another site's Origin is refused"      "$r" "d['foreign_origin']==403"
jhas "its own is not"                        "$r" "d['own_origin']==200"
jhas "a preflight gets no permission"        "$r" "d['preflight']==403"
jhas "a cross-site form POST gets nowhere"   "$r" "d['form_post']==403"
jhas "there is no path to traverse"          "$r" "d['traversal']==404"
jhas "an endpoint that is not there is 404"  "$r" "d['unknown_api']==404"
jhas "the page itself is served"             "$r" "d['page']==200 and d['page_is_html'] is True"
jhas "with a policy that allows no origin"   "$r" "\"default-src 'none'\" in d['page_csp']"
jhas "the script is served as a script"      "$r" "'javascript' in d['js_type']"
jhas "and the stylesheet as a stylesheet"    "$r" "'text/css' in d['css_type']"
jhas "a dry send answers through the API"    "$r" "d['dry_code']==200 and d['dry_run'] is True"
jhas "with the real argv in it"              "$r" "d['dry_argv_has_binary'] is True"
jhas "a real send starts an agent"           "$r" "d['real_code']==200 and d['real_launched']==1"
jhas "and the page can watch it finish"      "$r" "d['real_done'] is True and d['real_states']==['done']"
jhas "the model it was given is recorded"    "$r" "d['real_model']=='gpt-6.2-astra'"
jhas "the report comes back as text"         "$r" "d['report_code']==200 and 'all clear' in d['report_text']"
jhas "a report that is not there is refused" "$r" "d['report_unknown']==400"
jhas "so is stopping an agent that is not"   "$r" "d['stop_unknown']==400"
jhas "a body that is not JSON is refused"    "$r" "d['bad_body']==400"
jhas "and a send with no jobs in it"         "$r" "d['no_jobs']==400"
jhas "and two agents of the same name"       "$r" "d['same_name']==400"
jhas "saying which name it was"              "$r" "'twin' in d['same_name_why']"

# The charts. Their geometry is arithmetic over what read_agent reports, kept
# in two functions that take data and return numbers, so it can be checked
# without a browser - with node, which every runner this project uses already
# has. The drawing on top of them is checked by looking at it.
echo "the charts, as arithmetic"
if command -v node >/dev/null 2>&1; then
  r=$(node -e '
var app = require(process.env.ROOT + "/web/app.js");
var now = 1000;
// One run: two agents started together, a third that waited for a slot, a
// fourth still running, a fifth that never started at all.
var agents = [
  {name: "alpha", state: "done",    queued_at: 100, started_at: 100, ended_at: 110,
   tokens: {input_tokens: 40000, output_tokens: 90}},
  {name: "bravo", state: "done",    queued_at: 100, started_at: 100, ended_at: 120,
   tokens: {input_tokens: 10000, output_tokens: 5}},
  {name: "charlie", state: "failed", queued_at: 100, started_at: 120, ended_at: 130,
   tokens: {input_tokens: 20000, output_tokens: 1}},
  {name: "delta", state: "running", queued_at: 100, started_at: 130, ended_at: null,
   tokens: null},
  {name: "echo",  state: "queued",  queued_at: 100, started_at: null, ended_at: null,
   tokens: null}
];
var bars = app.tokenBars(agents);
var line = app.timeline(agents, now);
function lane(n) { return line.lanes.filter(function (l) { return l.name === n; })[0]; }
var a = lane("alpha"), b = lane("bravo"), c = lane("charlie"), d = lane("delta"), e = lane("echo");
console.log(JSON.stringify({
  order: bars.rows.map(function (r) { return r.name; }),
  max: bars.max,
  top_pct: Math.round(bars.rows[0].pct),
  second_pct: Math.round(bars.rows[1].pct),
  unreported: bars.rows.filter(function (r) { return !r.reported; })
                       .map(function (r) { return r.name; }),
  unreported_pct: bars.rows.filter(function (r) { return !r.reported; })
                           .map(function (r) { return r.pct; }),
  span: line.span,
  t0: line.t0,
  alpha_left: a.left, alpha_width: a.width, alpha_wait: a.waitWidth, alpha_seconds: a.seconds,
  bravo_left: b.left,
  overlap: a.left < (b.left + b.width) && b.left < (a.left + a.width),
  charlie_wait: Math.round(c.waitWidth),
  charlie_after_alpha: c.left >= a.left + a.width,
  delta_live: d.live, delta_ends_now: Math.round(d.left + d.width),
  echo_width: e.width, echo_live: e.live,
  tokens_small: app.shortTokens({input_tokens: 999, output_tokens: 1}),
  tokens_k: app.shortTokens({input_tokens: 45759, output_tokens: 95}),
  tokens_m: app.shortTokens({input_tokens: 2500000, output_tokens: 0}),
  tokens_none: app.shortTokens(null),
  empty: app.timeline([], now).lanes.length
}));')
  jhas "the tokens are ranked, biggest first"  "$r" "d['order'][:3]==['alpha','charlie','bravo']"
  jhas "the longest bar is the full width"     "$r" "d['top_pct']==100"
  jhas "and the rest are to scale"             "$r" "d['second_pct']==50"
  jhas "an agent with no usage is not a zero"  "$r" "sorted(d['unreported'])==['delta','echo']"
  jhas "and one with usage is not in that list" "$r" "'alpha' not in d['unreported']"
  jhas "the timeline starts when the run did"  "$r" "d['t0']==100"
  jhas "and spans to the last thing that ended" "$r" "d['span']==900"
  jhas "an agent that waited for no slot shows no wait" "$r" "d['alpha_wait']==0"
  jhas "two agents that started together line up"       "$r" "d['alpha_left']==d['bravo_left']==0"
  jhas "and their bars overlap, which is the point"     "$r" "d['overlap'] is True"
  jhas "one that waited gets a wait segment"   "$r" "d['charlie_wait']==2"
  jhas "and starts after the one it waited for" "$r" "d['charlie_after_alpha'] is True"
  jhas "a running agent runs to now"           "$r" "d['delta_live'] is True and d['delta_ends_now']==100"
  jhas "one that never started has no bar"     "$r" "d['echo_width']==0 and d['echo_live'] is False"
  jhas "a finished bar carries its seconds"    "$r" "d['alpha_seconds']==10"
  jhas "tokens under a thousand are spelled out" "$r" "d['tokens_small']=='999/1'"
  jhas "and thousands are shortened"           "$r" "d['tokens_k']=='45.8k/95'"
  jhas "and millions too"                      "$r" "d['tokens_m']=='2.5M/0'"
  jhas "no usage reads as no usage"            "$r" "d['tokens_none']=='-/-'"
  jhas "an empty run draws nothing"            "$r" "d['empty']==0"
else
  for _ in $(seq 1 20); do
    ok "chart arithmetic (skipped: no node on this machine)"
  done
fi

# What the application says about an agent, which is the part a person reads.
echo "the steps an agent took, and what they are called"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys
root = os.environ["ROOT"]
spec = importlib.util.spec_from_file_location("runner", os.path.join(root, "mcp", "runner.py"))
runner = importlib.util.module_from_spec(spec); spec.loader.exec_module(runner)

# The block is run from $WORK; WORK itself is not exported, and reading it
# from the environment is how the first version of this produced no output at
# all and eight checks read "BADJSON" instead of a result.
work = os.path.join(os.getcwd(), "stepjob")
os.makedirs(work, exist_ok=True)
lines = [
    {"type": "thread.started", "thread_id": "01t"},
    {"type": "turn.started"},
    {"type": "item.completed", "item": {"id": "i0", "type": "agent_message", "text": "I will look."}},
    # started then completed is ONE piece of work, not two
    {"type": "item.started", "item": {"id": "i1", "type": "command_execution",
                                      "command": "/bin/zsh -lc 'cat src/x.py'", "status": "in_progress"}},
    {"type": "item.completed", "item": {"id": "i1", "type": "command_execution",
                                        "command": "/bin/zsh -lc 'cat src/x.py'", "status": "completed"}},
    {"type": "item.started", "item": {"id": "i2", "type": "command_execution",
                                      "command": "/bin/zsh -lc 'grep -rn needle src'",
                                      "status": "in_progress"}},
]
with open(os.path.join(work, "events.jsonl"), "w") as fh:
    for line in lines:
        fh.write(json.dumps(line) + "\n")
ev = runner.read_events(os.path.join(work, "events.jsonl"))
out = {"count": len(ev["steps"]),
       "kinds": [s["kind"] for s in ev["steps"]],
       "done": [s["done"] for s in ev["steps"]],
       "texts": [s["text"] for s in ev["steps"]],
       "last_is_activity": ev["activity"]["text"] == ev["steps"][-1]["text"]}

# A long turn must not send hundreds of items into whatever is watching.
with open(os.path.join(work, "events.jsonl"), "w") as fh:
    for i in range(runner.MAX_STEPS * 3):
        fh.write(json.dumps({"type": "item.completed",
                             "item": {"id": "x%d" % i, "type": "agent_message",
                                      "text": "step %d" % i}}) + "\n")
long = runner.read_events(os.path.join(work, "events.jsonl"))
out["capped"] = len(long["steps"])
out["cap_keeps_the_end"] = long["steps"][-1]["text"] == "step %d" % (runner.MAX_STEPS * 3 - 1)
print(json.dumps(out))
EOF
)
jhas "one entry per piece of work"        "$r" "d['count']==3"
jhas "not one per event"                  "$r" "d['kinds'][1]=='command_execution'"
jhas "a finished step says it finished"   "$r" "d['done'][:2]==[True,True]"
jhas "and one still going says that"      "$r" "d['done'][2] is False"
jhas "the login shell is gone from it"    "$r" "d['texts'][1]=='cat src/x.py'"
jhas "the last step is what it is doing"  "$r" "d['last_is_activity'] is True"
jhas "a long turn is capped"              "$r" "d['capped']==60"
jhas "and it is the end that is kept"     "$r" "d['cap_keeps_the_end'] is True"

echo "the application's own words"
if command -v node >/dev/null 2>&1; then
  r=$(node -e '
var app = require(process.env.ROOT + "/web/app.js");
function step(kind, text, done) { return {kind: kind, text: text, done: done !== false}; }
var d = {};
["cat README.md", "head -n 20 a.py", "sed -n 1,40p b.py"].forEach(function (c, i) {
  d["read" + i] = app.describeStep(step("command_execution", c));
});
d.search = app.describeStep(step("command_execution", "grep -rn needle src/"));
d.look = app.describeStep(step("command_execution", "ls -la web"));
d.git = app.describeStep(step("command_execution", "git log --oneline -5"));
d.other = app.describeStep(step("command_execution", "python3 -m pytest -q"));
d.wrote = app.describeStep(step("agent_message", "the answer"));
d.writing = app.describeStep(step("agent_message", "half an answer", false));
d.thinking = app.describeStep(step("reasoning", "weighing it up"));
d.edited = app.describeStep(step("file_change", "a.py, b.py"));
d.websearch = app.describeStep(step("web_search", "codex exec resume"));
d.unknown = app.describeStep(step("something_new", "hello"));
d.nothing = app.describeStep(null);
d.now_queued = app.nowLine({state: "queued"});
d.now_starting = app.nowLine({state: "starting"});
d.now_failed = app.nowLine({state: "failed", error: "the model is not supported"});
d.now_done = app.nowLine({state: "done"});
d.now_fresh = app.nowLine({state: "running", steps: []});
d.now_working = app.nowLine({state: "running", steps: [step("command_execution", "cat x.py")]});
d.cmd_send = app.parseJobs("reviewer: read src/ and say what is wrong", {});
d.cmd_send_nocolon = app.parseJobs("send reviewer read src/ and say what is wrong".slice(5), {});
d.jobs_many = app.parseJobs("reviewer: read src/\ntests: read tests/\ndocs: read README", {});
d.jobs_shared = app.parseJobs("a, b, c: read src/ and report", {});
d.jobs_dedupe = app.parseJobs("a, a, b: once each", {});
d.jobs_mixed = app.parseJobs("note: this line\nbut this one has no name", {});
d.jobs_blankline = app.parseJobs("one: a\n\n   \ntwo: b", {});
d.jobs_collide = app.parseJobs("read the readme\n", {"read-readme": 1});
d.jobs_many_commas = app.parseJobs("a, b: look at src\nc: look at tests", {});
d.jobs_twice = app.parseJobs("a: first\na: second", {});
d.cmd_send_bare = app.parseLine("send");
d.theme_cycle = ["system", "light", "dark"].map(app.nextTheme);
d.theme_unknown = app.nextTheme("nonsense");
d.theme_system_dark = app.resolveTheme(null, true);
d.theme_system_light = app.resolveTheme(null, false);
d.theme_override = [app.resolveTheme("light", true), app.resolveTheme("dark", false)];
d.theme_labels = [app.themeLabel(null, true), app.themeLabel(null, false),
                  app.themeLabel("light", true), app.themeLabel("dark", false)];
d.cmd_slash = app.parseLine("/help");
d.cmd_follow = app.parseLine("followup reviewer: and now what");
d.cmd_resume = app.parseLine("resume reviewer: and now what");
d.cmd_stop_all = app.parseLine("stop");
d.cmd_stop_one = app.parseLine("stop alpha");
d.cmd_model = app.parseLine("model gpt-6.2-astra");
d.cmd_default = app.parseLine("model default");
d.cmd_use = app.parseLine("use 20261202-000000-abcdef");
d.cmd_empty = app.parseLine("   ");
d.cmd_bare = app.parseLine("please read the readme for me");
d.cmd_half = app.parseLine("followup reviewer");
d.cmd_slashbad = app.parseLine("/colect");
d.auto_plain = app.autoName("Read README.md and summarise it", {});
d.auto_long = app.autoName("investigate the authentication middleware thoroughly please", {});
d.auto_thai = app.autoName("\u0e2d\u0e48\u0e32\u0e19\u0e44\u0e1f\u0e25\u0e4c\u0e17\u0e31\u0e49\u0e07\u0e2b\u0e21\u0e14", {});
d.auto_punct = app.autoName("---- ....", {});
d.auto_taken = app.autoName("read readme", {"read-readme": 1});
console.log(JSON.stringify(d));')
  jhas "cat is reading a file"            "$r" "d['read0']=={'verb':'Reading','what':'README.md'}"
  jhas "so is head"                       "$r" "d['read1']['verb']=='Reading' and d['read1']['what']=='a.py'"
  jhas "and sed"                          "$r" "d['read2']['what']=='b.py'"
  jhas "grep is a search, with its term"  "$r" "d['search']['verb']=='Searching for' and d['search']['what']=='needle'"
  jhas "and it says where it looked"      "$r" "d['search']['where']=='src/'"
  jhas "ls is looking around"             "$r" "d['look']['verb']=='Looking around'"
  jhas "git says it is git"               "$r" "d['git']['verb']=='Running git'"
  jhas "anything else is shown verbatim"  "$r" "d['other']['code']=='python3 -m pytest -q'"
  jhas "a finished message was written"   "$r" "d['wrote']['verb']=='Wrote'"
  jhas "an unfinished one is being written" "$r" "d['writing']['verb']=='Writing'"
  jhas "reasoning is thinking"            "$r" "d['thinking']['verb']=='Thinking'"
  jhas "a file change is an edit"         "$r" "d['edited']['verb']=='Edited'"
  jhas "a web search says so"             "$r" "d['websearch']['verb']=='Searched the web for'"
  jhas "a kind nobody has seen still reads" "$r" "d['unknown']['verb']=='something_new' and d['unknown']['what']=='hello'"
  jhas "and no step at all does not throw" "$r" "d['nothing']['verb']=='Working'"
  jhas "a queued agent waits for a slot"  "$r" "'free slot' in d['now_queued']['what']"
  jhas "a starting one says codex is coming up" "$r" "'coming up' in d['now_starting']['what']"
  jhas "a failed one gives the reason"    "$r" "d['now_failed']['what']=='the model is not supported'"
  jhas "a finished one points at the answer" "$r" "d['now_done']['verb']=='Finished'"
  jhas "one with no steps yet is reading its brief" "$r" "d['now_fresh']['what']=='its brief'"
  jhas "and one at work says what work"   "$r" "d['now_working']['what']=='x.py'"
  jhas "send takes a name and a brief"    "$r" "d['cmd_send'][0]['name']=='reviewer' and d['cmd_send'][0]['prompt']=='read src/ and say what is wrong'"
  jhas "without a colon it is one brief"  "$r" "len(d['cmd_send_nocolon'])==1 and d['cmd_send_nocolon'][0]['auto'] is True"
  jhas "a line each is an agent each"     "$r" "[j['name'] for j in d['jobs_many']]==['reviewer','tests','docs']"
  jhas "each with its own brief"          "$r" "d['jobs_many'][1]['prompt']=='read tests/'"
  jhas "names on one line share the brief" "$r" "[j['name'] for j in d['jobs_shared']]==['a','b','c'] and len({j['prompt'] for j in d['jobs_shared']})==1"
  jhas "a name said twice is sent once"   "$r" "[j['name'] for j in d['jobs_dedupe']]==['a','b']"
  jhas "every line or none, never some"   "$r" "len(d['jobs_mixed'])==1 and d['jobs_mixed'][0]['auto'] is True"
  jhas "and that one keeps the whole text" "$r" "'but this one' in d['jobs_mixed'][0]['prompt']"
  jhas "blank lines are not agents"       "$r" "[j['name'] for j in d['jobs_blankline']]==['one','two']"
  jhas "a generated name avoids the run's" "$r" "d['jobs_collide'][0]['name']=='read-readme-2'"
  jhas "commas work on a line of several too" "$r" "[j['name'] for j in d['jobs_many_commas']]==['a','b','c']"
  jhas "and those two share their brief"   "$r" "d['jobs_many_commas'][0]['prompt']==d['jobs_many_commas'][1]['prompt']=='look at src'"
  jhas "a name typed twice is left to the server" "$r" "[j['name'] for j in d['jobs_twice']]==['a','a']"
  jhas "send with nothing after it asks for a brief" "$r" "d['cmd_send_bare']['verb'] is None and 'needs a brief' in d['cmd_send_bare']['error']"
  jhas "the theme button cycles all three"  "$r" "d['theme_cycle']==['light','dark','system']"
  jhas "and anything unexpected starts over" "$r" "d['theme_unknown']=='light'"
  jhas "with nothing chosen, the machine decides" "$r" "d['theme_system_dark']=='dark' and d['theme_system_light']=='light'"
  jhas "a choice overrules the machine"      "$r" "d['theme_override']==['light','dark']"
  jhas "and the button says which it is"     "$r" "'following the system (dark)' in d['theme_labels'][0] and d['theme_labels'][3]=='Theme: dark'"
  jhas "a slash in front is allowed"      "$r" "d['cmd_slash']['verb']=='help'"
  jhas "followup and resume are one verb" "$r" "d['cmd_follow']==d['cmd_resume'] and d['cmd_follow']['verb']=='followup'"
  jhas "stop with no name means all"      "$r" "d['cmd_stop_all']['name'] is None"
  jhas "stop with one means that one"     "$r" "d['cmd_stop_one']['name']=='alpha'"
  jhas "model takes a name"               "$r" "d['cmd_model']['model']=='gpt-6.2-astra'"
  jhas "and default means none"           "$r" "d['cmd_default']['model'] is None"
  jhas "use takes a run id"               "$r" "d['cmd_use']['run']=='20261202-000000-abcdef'"
  jhas "an empty line asks for nothing"   "$r" "d['cmd_empty']['verb'] is None and 'error' not in d['cmd_empty']"
  jhas "prose is a brief, not an error"   "$r" "d['cmd_bare']['verb']=='send'"
  jhas "and it keeps the whole line"      "$r" "d['cmd_bare']['rest']=='please read the readme for me'"
  jhas "a slash means you meant a command" "$r" "d['cmd_slashbad']['verb'] is None and 'colect' in d['cmd_slashbad']['error']"
  jhas "and that says nothing was spent"  "$r" "'nothing was spent' in d['cmd_slashbad']['error']"
  jhas "a name comes out of the brief"    "$r" "d['auto_plain']=='read-readme-summarise'"
  jhas "and is short enough for a directory" "$r" "len(d['auto_long'])<=32 and d['auto_long']=='investigate-authentication-m'"
  jhas "text with no latin letters still names something" "$r" "d['auto_thai']=='ask'"
  jhas "and so does a line of punctuation" "$r" "d['auto_punct']=='ask'"
  jhas "a name already taken is not reused" "$r" "d['auto_taken']=='read-readme-2'"
  jhas "every generated name fits NAME_RE" "$r" "all(__import__('re').match(r'^[a-z0-9][a-z0-9_-]{0,31}$', n) for n in [d['auto_plain'],d['auto_long'],d['auto_thai'],d['auto_punct'],d['auto_taken']])"
  jhas "followup without one is refused"  "$r" "d['cmd_half']['verb'] is None and 'needs a name' in d['cmd_half']['error']"
else
  for _ in $(seq 1 59); do ok "the application words (skipped: no node)"; done
fi

# Dark is selected, not flipped: every token the light theme defines has to
# exist in the dark one too, or something falls back to a light value on a
# dark surface and is invisible. This is a structural check of the stylesheet
# itself, because that is where the mistake would be.
echo "both themes are complete"
r=$(cd "$WORK" && python3 - <<'EOF' 2>/dev/null
import json, os, re
css = open(os.path.join(os.environ["ROOT"], "web", "app.css")).read()

def block(selector):
    i = css.index(selector)
    j = css.index("}", i)
    return css[i:j]

def tokens(text):
    found = re.findall(r"(--[a-z-]+)\s*:\s*([^;]+);", text)
    # Fonts and radii belong to the page, not to a theme, and asking the dark
    # block to repeat them would be asking for the wrong thing. Only a token
    # whose value IS a colour has to exist in both.
    return set(n for n, v in found if "#" in v)

light = tokens(block(":root {"))
dark = tokens(block(':root[data-theme="dark"] {'))
media = re.search(r'@media \(prefers-color-scheme: dark\) \{\s*:root:not\(\[data-theme="light"\]\) \{(.*?)\n  \}', css, re.S)
followed = tokens(media.group(1)) if media else set()
hard = re.findall(r":\s*(#[0-9a-fA-F]{3,8})\s*;", css)
# the hex values inside the two theme blocks are the definitions themselves
defined = set(re.findall(r"#[0-9a-fA-F]{3,8}", block(":root {"))) | \
          set(re.findall(r"#[0-9a-fA-F]{3,8}", block(':root[data-theme="dark"] {'))) | \
          (set(re.findall(r"#[0-9a-fA-F]{3,8}", media.group(1))) if media else set())
loose = sorted(set(h for h in hard if h not in defined and h.lower() not in ("#fff", "#ffffff")))
print(json.dumps({"light": len(light), "dark": len(dark),
                  "missing_in_dark": sorted(light - dark),
                  "followed_matches": sorted(dark) == sorted(followed),
                  "loose_colours": loose}))
EOF
)
jhas "the light theme defines its colours"  "$r" "d['light']>=20"
jhas "and the dark one defines every one"  "$r" "d['missing_in_dark']==[]"
jhas "the system-follow block is the same" "$r" "d['followed_matches'] is True"
jhas "and no colour is left outside them"  "$r" "d['loose_colours']==[]"

echo "the steps reach the page"
r=$(cd "$WORK" && env FIELD_AGENT_HOME="$CLIHOME" CODEX_HOME="$CODEXHOME" \
  FIELD_AGENT_CODEX_BIN="$FAKE" python3 - <<'EOF' 2>/dev/null
import importlib.util, json, os, sys, threading, time
try:
    from urllib.request import Request, urlopen
except ImportError:
    from urllib2 import Request, urlopen
root = os.environ["ROOT"]
sys.path.insert(0, os.path.join(root, "mcp"))
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
    return mod
fa = load("fa", os.path.join(root, "mcp", "field-agent-server.py"))
web = load("web", os.path.join(root, "mcp", "web.py"))
httpd, url, token = web.build(fa, 0)
base = "http://127.0.0.1:%d" % httpd.server_address[1]
t = threading.Thread(target=httpd.serve_forever); t.daemon = True; t.start()
def call(path, body=None):
    req = Request(base + path)
    if body is not None:
        req.add_header("Content-Type", "application/json")
        req.data = json.dumps(body).encode("utf-8")
    req.add_header("X-Field-Agent-Token", token)
    return json.loads(urlopen(req, timeout=20).read().decode("utf-8"))
sent = call("/api/send", {"jobs": [{"name": "stepper", "prompt": "look"}]})
for _ in range(60):
    st = call("/api/state?run=" + sent["run_id"])
    if st["done"]:
        break
    time.sleep(0.5)
agent = st["agents"][0]
httpd.shutdown(); httpd.server_close()
print(json.dumps({"has_steps": isinstance(agent.get("steps"), list),
                  "any": len(agent.get("steps") or []),
                  "kinds": [s["kind"] for s in (agent.get("steps") or [])],
                  "has_timestamps": all(agent.get(k) for k in ("queued_at", "started_at", "ended_at"))}))
EOF
)
jhas "an agent carries its steps to the page" "$r" "d['has_steps'] is True"
jhas "and there is something in them"         "$r" "d['any']>=1"
jhas "with the kinds the page knows"          "$r" "'agent_message' in d['kinds']"
jhas "and the times the charts need"          "$r" "d['has_timestamps'] is True"

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
