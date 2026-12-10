#!/usr/bin/env bash
# claude-trace-hook: keep the full agent trace of every Claude Code cloud session.
# https://github.com/burtowr/claude-trace-hook
#
# A Stop / SessionEnd hook. At the end of every turn it copies the session's
# transcript (and its subagents' transcripts) and pushes them to git, so the
# trace outlives the cloud VM.
#
# Where the trace goes:
#   1. $TRACE_REPO (owner/name, branch $TRACE_REPO_BRANCH) when TRACE_REPO_TOKEN
#      is set in the cloud environment: one private repo for all your traces.
#   2. Otherwise, or if that push fails: this repo's own $TRACE_BRANCH branch.
# Layout in either: <repo>/<date>_<session-id>/{transcript.jsonl,subagents/,meta.json,upload.log}
#
# It runs only in cloud sessions (CLAUDE_CODE_REMOTE=true); TRACE_UPLOAD_FORCE=1
# runs it anywhere. It never touches the project's working tree or index, never
# blocks the session, and always exits 0.

TRACE_REPO="${TRACE_REPO:-}" # owner/name of your private traces repo
TRACE_REPO_BRANCH="${TRACE_REPO_BRANCH:-main}"
TRACE_BRANCH="${TRACE_BRANCH:-traces}"

input=$(cat)
[ "${CLAUDE_CODE_REMOTE:-}" = "true" ] || [ "${TRACE_UPLOAD_FORCE:-}" = "1" ] || exit 0

field() { # field <name>: a top-level string field of the hook input
	if command -v jq >/dev/null 2>&1; then
		printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null
	else
		printf '%s' "$input" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
	fi
}

transcript=$(field transcript_path)
session=$(field session_id)
event=$(field hook_event_name)
[ -n "$session" ] && [ -f "$transcript" ] || exit 0

project="${CLAUDE_PROJECT_DIR:-$PWD}"
origin=$(git -C "$project" remote get-url origin 2>/dev/null) || exit 0
[ -n "$origin" ] || exit 0
repo_name="${origin%.git}"
repo_name="${repo_name##*/}"

state="${TMPDIR:-/tmp}/claude-trace-upload"
store="$state/store.git"
log="$state/$session.log"
mkdir -p "$state" || exit 0
exec >>"$log" 2>&1
echo "--- $(date -u +%FT%TZ) ${event:-?} session=$session"

export GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME="claude-trace" GIT_AUTHOR_EMAIL="claude-trace@users.noreply.github.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
# All git work happens in a scratch repository, never in the project's own.
sgit() { git --git-dir="$store" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20 -c push.negotiate=false "$@"; }
[ -d "$store" ] || git init -q --bare "$store" || exit 0

# The folder is dated from the transcript's first timestamp, so it is stable across turns.
day=$(grep -m 1 -o '"timestamp":"[0-9-]*' "$transcript" | head -n 1 | cut -d'"' -f4)
rel="$repo_name/${day:-undated}_$session"

work=$(mktemp -d "$state/work.XXXXXX") || exit 0
trap 'rm -rf "$work" "$work.index"' EXIT
mkdir -p "$work/$rel"

stage() { # refresh the copy of the trace that gets committed
	cp "$transcript" "$work/$rel/transcript.jsonl"
	sub="${transcript%.jsonl}/subagents"
	if [ -d "$sub" ]; then
		rm -rf "$work/$rel/subagents"
		cp -R "$sub" "$work/$rel/subagents"
	fi
	cat >"$work/$rel/meta.json" <<-EOF
		{
		  "session_id": "$session",
		  "remote_session_id": "${CLAUDE_CODE_REMOTE_SESSION_ID:-}",
		  "repo": "$repo_name",
		  "branch": "$(git -C "$project" branch --show-current 2>/dev/null)",
		  "cloud": "${CLAUDE_CODE_REMOTE:-false}",
		  "last_event": "${event:-}",
		  "updated": "$(date -u +%FT%TZ)"
		}
	EOF
	cp "$log" "$work/$rel/upload.log"
}

push_to() { # push_to <url> <branch> <label>
	url=$1 branch=$2 label=$3
	# A named remote, so the blobless fetch has somewhere to record itself.
	sgit remote add "$label" "$url" 2>/dev/null || sgit remote set-url "$label" "$url"
	for attempt in 1 2 3; do
		heads=$(sgit ls-remote --heads "$label" "$branch") || {
			echo "$label: cannot reach $branch (ls-remote failed)"
			return 1
		}
		parent=
		if [ -n "$heads" ]; then
			# Trees only: earlier traces are never downloaded.
			sgit fetch -q --depth 1 --filter=blob:none "$label" "$branch" ||
				sgit fetch -q --depth 1 "$label" "$branch" || {
				echo "$label: fetch failed"
				return 1
			}
			parent=$(sgit rev-parse FETCH_HEAD)
			if [ "$(sgit rev-parse -q --verify "$parent:$rel/transcript.jsonl")" = "$(git hash-object "$transcript")" ]; then
				echo "$label: nothing new"
				return 0
			fi
		fi

		stage
		export GIT_INDEX_FILE="$work.index"
		rm -f "$GIT_INDEX_FILE"
		[ -z "$parent" ] || sgit read-tree "$parent"
		# Stops Vercel building the traces branch of a repo it deploys.
		[ -f "$work/vercel.json" ] || printf '{ "git": { "deploymentEnabled": false } }\n' >"$work/vercel.json"
		sgit --work-tree="$work" add -A -- "$rel" vercel.json
		tree=$(sgit write-tree --missing-ok)
		unset GIT_INDEX_FILE

		commit=$(sgit commit-tree "$tree" ${parent:+-p "$parent"} \
			-m "trace: $repo_name $session (${event:-manual}) [skip ci]") || return 1
		if sgit push -q "$label" "$commit:refs/heads/$branch"; then
			echo "$label: pushed $commit to $branch"
			return 0
		fi
		echo "$label: push attempt $attempt failed"
		sleep 1
	done
	return 1
}

ok=1
if [ -n "${TRACE_REPO_TOKEN:-}" ] && [ -z "$TRACE_REPO" ]; then
	echo "TRACE_REPO_TOKEN is set but TRACE_REPO is not: using the $TRACE_BRANCH branch"
elif [ -n "${TRACE_REPO_TOKEN:-}" ]; then
	# The token travels as a header scoped to this one URL, set through the
	# environment: it is never in a URL, a config file, the arguments or the log.
	target="https://github.com/$TRACE_REPO"
	n="${GIT_CONFIG_COUNT:-0}"
	export "GIT_CONFIG_KEY_$n=http.$target.extraHeader"
	export "GIT_CONFIG_VALUE_$n=Authorization: Basic $(printf 'x-access-token:%s' "$TRACE_REPO_TOKEN" | base64 | tr -d '\n')"
	export GIT_CONFIG_COUNT=$((n + 1))
	push_to "$target" "$TRACE_REPO_BRANCH" "traces-repo" && ok=0
fi
if [ "$ok" -ne 0 ]; then
	push_to "$origin" "$TRACE_BRANCH" "same-repo" || echo "no target accepted the trace"
fi
exit 0
