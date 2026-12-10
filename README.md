# claude-trace-hook

**Keep the full agent trace of every Claude Code cloud session.**

![A cloud session pushes its trace to a private git repo at the end of every turn](assets/card.png)

Claude Code cloud sessions are great until you want to learn from them. The session runs in a VM, the VM goes away, and the raw trace goes with it: every prompt, tool call, tool result and subagent run that would tell you where your workflow wastes time.

This is one small hook that fixes that. At the end of every turn it pushes the session's transcript to a private git repo of yours. No server and no extra service: just bash and git.

## What you get

One folder per session, updated every turn:

```
claude-traces/
└── my-app/
    └── 2026-12-10_74ae2295-8dc4-52f4-991f-5fd85a2019a5/
        ├── transcript.jsonl    every message, tool call and tool result
        ├── subagents/          one transcript per subagent
        ├── meta.json           session ids, repo, branch, last event
        └── upload.log          what the hook did on each push
```

## Install

In the repo you run cloud sessions on:

```bash
curl -fsSL https://raw.githubusercontent.com/burtowr/claude-trace-hook/main/install.sh | bash
```

Then commit and push `.claude/` to your default branch, because cloud sessions start from a fresh clone.

That's the whole setup. Traces now land on a `traces` branch of the same repo.

Prefer to read before you pipe to bash? [`install.sh`](install.sh) is 76 lines. It copies [`upload-trace.sh`](upload-trace.sh) to `.claude/hooks/` and adds `Stop` and `SessionEnd` entries to `.claude/settings.json`, keeping what is already there.

### One private repo for all your traces (recommended)

A cloud session can only push to the repo it was started on, so sending traces somewhere else needs its own credential.

1. Create a **private** repo, for example `you/claude-traces`.
2. Create a [fine-grained GitHub token](https://github.com/settings/personal-access-tokens/new) with access to **only that repo** and **Contents: Read and write**.
3. Add it to your Claude cloud environment's variables as `TRACE_REPO_TOKEN`.
4. Install with the repo name:

```bash
curl -fsSL https://raw.githubusercontent.com/burtowr/claude-trace-hook/main/install.sh | bash -s -- you/claude-traces
```

Every repo with the hook now pushes to `you/claude-traces`. If the token is missing or the push fails, the hook falls back to the `traces` branch, so you never lose a trace.

Name the variable `TRACE_REPO_TOKEN`, not `GH_TOKEN`: a `GH_TOKEN` would take over the session's normal GitHub access.

## Reading traces

Each line of `transcript.jsonl` is one event. A few starting points with `jq`:

```bash
# Which tools did the agent use, and how often?
jq -r 'select(.type=="assistant") | .message.content[]?
       | select(.type=="tool_use") | .name' transcript.jsonl | sort | uniq -c | sort -rn
#   6 Bash
#   1 Write
#   1 Agent

# Every shell command it ran, in order
jq -r 'select(.type=="assistant") | .message.content[]?
       | select(.type=="tool_use" and .name=="Bash") | .input.command' transcript.jsonl

# Every tool call that failed
jq -r 'select(.type=="user") | .message.content[]?
       | select(.type=="tool_result" and .is_error==true) | .content | tostring' transcript.jsonl

# Tool calls per session, across everything you have ever run
for t in */*/transcript.jsonl; do
  printf '%s\t%s\n' "$(jq -r 'select(.type=="assistant") | .message.content[]?
    | select(.type=="tool_use") | .name' "$t" | wc -l)" "$(dirname "$t")"
done | sort -rn
```

Or point Claude at the folder and ask it where your sessions get stuck.

## How it works

- Claude Code runs the hooks in a repo's `.claude/settings.json` inside cloud sessions, and passes each one the path of the session's transcript.
- On `Stop` (the end of every turn) the hook copies the transcript and any subagent transcripts, builds a commit in a scratch repo, and pushes it. It pushes every turn because nothing guarantees a hook runs when the VM is reclaimed.
- It never touches your working tree, index or branches, and it always exits 0, so it cannot break or block a session.
- It fetches trees only, so a session never downloads your older traces.
- The token is passed to git as a header scoped to the traces repo URL. It never appears in a URL, a config file or the log.
- Outside cloud sessions it does nothing. Your local sessions already keep their transcripts in `~/.claude/projects/`.

## Good to know

- **Traces contain everything the agent saw.** That includes file contents and command output, and so any secret that passed through. Keep the traces repo private. If you use the `traces` branch instead, everyone with access to that repo can read the traces.
- **The token is visible inside the environment.** Anyone who can use the cloud environment, and the agent itself, can read its variables. That is why the token should cover the traces repo and nothing else.
- **The last turn can lag.** Claude Code writes the transcript asynchronously, so the final message is sometimes picked up by the next push.
- **The transcript format is internal.** It is the same JSONL that Claude Code writes locally and it can change between versions.
- **Each repo needs the hook.** Hooks in your own `~/.claude/settings.json` do not run in cloud sessions; only the repo's do.

Tested in Claude Code cloud sessions in December 2026.

## Settings

| Variable | Default | What it does |
| --- | --- | --- |
| `TRACE_REPO_TOKEN` | none | Fine-grained GitHub token for the traces repo. Set it in the cloud environment. |
| `TRACE_REPO` | set by `install.sh` | `owner/name` of the traces repo. |
| `TRACE_REPO_BRANCH` | `main` | Branch of the traces repo to push to. |
| `TRACE_BRANCH` | `traces` | Fallback branch on the session's own repo. |
| `TRACE_UPLOAD_FORCE` | off | Set to `1` to run the hook outside cloud sessions. |

## Uninstall

Delete `.claude/hooks/upload-trace.sh` and remove its two entries from `.claude/settings.json`.

## Licence

MIT. An unofficial community tool, not affiliated with Anthropic.
