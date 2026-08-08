#!/usr/bin/env bash
set -euo pipefail

# Council of High Intelligence — opencode seat dispatch
#
# Runs one council seat on a non-Anthropic model via `opencode run` and prints
# the seat's analysis to stdout. All non-Anthropic providers (openai, google,
# xai, nvidia, ...) go through this single path; Anthropic seats run as native
# Claude Code subagents and never reach this script.
#
# Usage: opencode-seat.sh <provider/model> <prompt_file> [timeout_seconds]
#
# The prompt is passed as a FILE, never as an argument string — problem text
# containing quotes, backticks, or $(…) would otherwise break the shell.
#
# Exit codes: 0 ok | 1 usage/env error | 2 empty output | 124 timeout
# On any non-zero exit the coordinator applies the Fallback rule (re-run the
# seat as a native Anthropic subagent).

AGENT="${COUNCIL_OPENCODE_AGENT:-council-member}"

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <provider/model> <prompt_file> [timeout_seconds]" >&2
  exit 1
fi

MODEL="$1"
PROMPT_FILE="$2"
TIMEOUT_SECONDS="${3:-90}"

if ! command -v opencode >/dev/null 2>&1; then
  echo "opencode-seat: opencode not found on PATH" >&2
  exit 1
fi

if [[ ! -r "${PROMPT_FILE}" ]]; then
  echo "opencode-seat: prompt file not readable: ${PROMPT_FILE}" >&2
  exit 1
fi

# macOS-compatible timeout (no coreutils `timeout` required), matching the
# pattern already used by detect-providers.sh.
run_with_timeout() {
  perl -e '
    use POSIX ":sys_wait_h";
    my $timeout = shift @ARGV;
    my $pid = fork();
    if ($pid == 0) { exec @ARGV; exit 1; }
    my $elapsed = 0;
    while ($elapsed < $timeout) {
      if (waitpid($pid, WNOHANG) > 0) { exit ($? >> 8); }
      select(undef, undef, undef, 0.1);
      $elapsed += 0.1;
    }
    kill("TERM", $pid);
    waitpid($pid, 0);
    exit 124;
  ' "$TIMEOUT_SECONDS" "$@"
}

RAW_FILE="$(mktemp)"
trap 'rm -f "${RAW_FILE}"' EXIT

# `opencode run` starts a FRESH session unless --continue/--session is passed,
# which is what preserves the blind-first guarantee: no seat can see another
# seat's output. Do not add --continue here.
#
# --agent council-member pins a tool-less, read-only seat. Besides preventing
# filesystem writes, dropping the tool definitions cuts input tokens and
# latency by roughly an order of magnitude versus the default `build` agent.
#
# stdin MUST be redirected from /dev/null: when stdin is neither a TTY nor
# closed, `opencode run` waits on it and never returns.
set +e
run_with_timeout opencode run \
  --agent "${AGENT}" \
  --format json \
  --model "${MODEL}" \
  "$(cat "${PROMPT_FILE}")" \
  </dev/null >"${RAW_FILE}" 2>/dev/null
status=$?
set -e

if [[ $status -eq 124 ]]; then
  echo "opencode-seat: timed out after ${TIMEOUT_SECONDS}s on ${MODEL}" >&2
  exit 124
fi

# Concatenate the text parts of the NDJSON event stream. Uses python3 (already
# required by install.sh for agent conversion) rather than jq, which is not
# universally present.
python3 - "${RAW_FILE}" <<'PARSE_EOF'
import json, sys

out = []
with open(sys.argv[1], encoding="utf-8", errors="replace") as fh:
    for line in fh:
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") != "text":
            continue
        text = (event.get("part") or {}).get("text")
        if text:
            out.append(text)

sys.stdout.write("".join(out).strip())
PARSE_EOF

if [[ ! -s "${RAW_FILE}" ]]; then
  echo "opencode-seat: empty response from ${MODEL}" >&2
  exit 2
fi
