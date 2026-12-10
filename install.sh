#!/usr/bin/env bash
# Installs claude-trace-hook into the git repository you run it from.
#
#   install.sh [owner/traces-repo]
#
# It writes .claude/hooks/upload-trace.sh and adds Stop and SessionEnd entries to
# .claude/settings.json, keeping whatever is already there. Safe to run again.
set -euo pipefail

RAW="https://raw.githubusercontent.com/burtowr/claude-trace-hook/main"
# shellcheck disable=SC2016 # literal text, expanded later by Claude Code / the hook
CMD='"$CLAUDE_PROJECT_DIR"/.claude/hooks/upload-trace.sh'
traces_repo="${1:-}"

root=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "Run this inside the git repository you want traces from." >&2
	exit 1
}
if [ -n "$traces_repo" ] && ! printf '%s' "$traces_repo" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
	echo "The traces repo must look like owner/name, got: $traces_repo" >&2
	exit 1
fi

hook="$root/.claude/hooks/upload-trace.sh"
settings="$root/.claude/settings.json"
mkdir -p "$root/.claude/hooks"

# From a clone, use the file beside this script; piped from curl, download it.
here=$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd || true)
if [ -n "$here" ] && [ -f "$here/upload-trace.sh" ]; then
	cp "$here/upload-trace.sh" "$hook"
else
	curl -fsSL "$RAW/upload-trace.sh" -o "$hook"
fi
if [ -n "$traces_repo" ]; then
	tmp=$(mktemp)
	# shellcheck disable=SC2016 # literal text, expanded later by Claude Code / the hook
	sed 's#^TRACE_REPO="${TRACE_REPO:-}"#TRACE_REPO="${TRACE_REPO:-'"$traces_repo"'}"#' "$hook" >"$tmp"
	cat "$tmp" >"$hook" && rm -f "$tmp"
fi
chmod 755 "$hook"
echo "wrote ${hook#"$root"/}"

if ! command -v jq >/dev/null 2>&1; then
	cat <<-EOF
		jq is not installed, so .claude/settings.json was left alone. Add this to it:

		  "hooks": {
		    "Stop":       [{ "hooks": [{ "type": "command", "command": "\\"\$CLAUDE_PROJECT_DIR\\"/.claude/hooks/upload-trace.sh", "timeout": 60 }] }],
		    "SessionEnd": [{ "hooks": [{ "type": "command", "command": "\\"\$CLAUDE_PROJECT_DIR\\"/.claude/hooks/upload-trace.sh", "timeout": 30 }] }]
		  }
	EOF
	exit 0
fi

[ -f "$settings" ] || echo '{}' >"$settings"
# Keep the file's own indentation, so the diff is only the new entries.
indent=(--indent 2)
if grep -q "^$(printf '\t')" "$settings"; then
	indent=(--tab)
elif ! grep -q '^  "' "$settings" && grep -q '^    "' "$settings"; then
	indent=(--indent 4)
fi
tmp=$(mktemp)
jq "${indent[@]}" --arg cmd "$CMD" '
	def add(event; secs):
		.hooks[event] = ((.hooks[event] // [])
			| if any(.[]; any(.hooks[]?; .command == $cmd)) then .
			  else . + [{hooks: [{type: "command", command: $cmd, timeout: secs}]}] end);
	add("Stop"; 60) | add("SessionEnd"; 30)
' "$settings" >"$tmp"
cat "$tmp" >"$settings" && rm -f "$tmp"
echo "updated ${settings#"$root"/}"

echo
echo "Next:"
echo "  1. Commit and push .claude/ to your default branch (cloud sessions clone it)."
if [ -n "$traces_repo" ]; then
	echo "  2. Add TRACE_REPO_TOKEN to your cloud environment to send traces to $traces_repo."
else
	echo "  2. Traces will go to this repo's \"traces\" branch. For one shared private"
	echo "     repo instead, rerun with: install.sh owner/traces-repo"
fi
