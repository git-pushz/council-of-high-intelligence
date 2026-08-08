#!/usr/bin/env bash
set -euo pipefail

# Council of High Intelligence — Provider Detection Script
# Detects available LLM providers and outputs structured JSON to stdout.
# Usage: ./scripts/detect-providers.sh
#
# Topology: Claude Code is the coordinator host. Anthropic seats run as native
# subagents; every non-Anthropic seat is dispatched through a single `opencode
# run` gateway (scripts/opencode-seat.sh). There are no per-vendor CLI
# dependencies — no codex, gemini, cursor-agent, or direct NIM curl.
#
# Provider-spread note: opencode is an aggregator, but it is reported here as
# one entry PER underlying model family (openai, google, xai, nvidia, ...).
# Collapsing it to a single "opencode" provider would make provider spread
# meaningless, since every non-Anthropic seat shares the one gateway. GPT and
# Gemini are distinct training lineages regardless of which binary reaches them.

TIMEOUT_SECONDS=10

# Families that are never useful as council seats (opencode's own bundled
# gateway models).
#
# Detection reports a family as available when it appears in `opencode models`
# and its provider is authenticated — it does NOT prove the endpoint answers in
# time. A family that is listed but slow or dead will be seated by the routing
# algorithm and then fall back to Anthropic on every round, which wastes a
# round-trip per seat per round. Exclude such families explicitly:
#
#   COUNCIL_EXCLUDE_FAMILIES="nvidia" /council ...
#
# Space-separated. Verify a family before trusting it:
#   opencode run --agent council-member -m <provider>/<model> "ping"
# Resolution order: env var wins, else `exclude_families:` in
# auto-route-defaults.yaml (looked up next to this script, then in the repo).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
config_excludes=""
for candidate in \
  "${SCRIPT_DIR}/../configs/auto-route-defaults.yaml" \
  "${SCRIPT_DIR}/../../configs/auto-route-defaults.yaml"; do
  if [[ -r "$candidate" ]]; then
    config_excludes="$(grep -E '^exclude_families:' "$candidate" 2>/dev/null \
      | sed -E 's/^exclude_families:[[:space:]]*//; s/#.*//; s/[][",]/ /g' \
      | tr -s ' ')"
    break
  fi
done

EXCLUDED_FAMILIES="opencode ${COUNCIL_EXCLUDE_FAMILIES:-${config_excludes}}"

json_provider() {
  local name="$1" available="$2" exec_method="$3" binary="$4" models="$5"
  printf '{"name":"%s","available":%s,"exec_method":"%s","binary":"%s","models":[%s]}' \
    "$name" "$available" "$exec_method" "$binary" "$models"
}

# macOS-compatible timeout using perl (no coreutils required)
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
  ' "$TIMEOUT_SECONDS" "$@" 2>/dev/null
}

providers=()

# --- Anthropic: the host runtime, always available ---
providers+=("$(json_provider "anthropic" "true" "subagent" "native" '"opus","sonnet","haiku"')")

# --- Everything else: via the opencode gateway ---
opencode_bin="$(command -v opencode 2>/dev/null || echo "")"
opencode_ok=false
model_list=""

if [[ -n "$opencode_bin" ]]; then
  if model_list="$(run_with_timeout opencode models </dev/null)"; then
    [[ -n "$model_list" ]] && opencode_ok=true
  fi
fi

if [[ "$opencode_ok" == true ]]; then
  # `opencode models` prints one "provider/model..." per line. Model ids may
  # themselves contain slashes (e.g. nvidia/deepseek-ai/deepseek-v4-pro), so
  # the family is the first segment and the model id is everything after it.
  families="$(printf '%s\n' "$model_list" | cut -d/ -f1 | sort -u)"

  for family in $families; do
    case " ${EXCLUDED_FAMILIES} " in
      *" ${family} "*) continue ;;
    esac

    # Reasoning-capable models only: drop image/video/audio/embedding endpoints
    # that would fail as council seats. `sort -Vr` puts the highest version
    # first so the truncation below keeps the newest models rather than the
    # alphabetically-first ones (plain `head` would surface gpt-4.1 and hide
    # gpt-5.6).
    family_models="$(printf '%s\n' "$model_list" \
      | grep "^${family}/" \
      | sed "s|^${family}/||" \
      | grep -viE 'embed|tts|image|video|audio|realtime|transcribe|moderation|sora|dall|veo|lyria|guard|robotics|computer-use|live-|flux|bge|paligemma|esm|nemoretriever|rerank|ocr|parse' \
      | sort -Vr \
      | head -12 \
      | sed 's/.*/"&"/' \
      | paste -sd ',' -)"

    if [[ -z "$family_models" ]]; then
      continue
    fi

    providers+=("$(json_provider "$family" "true" "opencode_run" "$opencode_bin" "$family_models")")
  done
else
  # opencode absent or unconfigured: council still runs, single-provider.
  providers+=("$(json_provider "opencode" "false" "opencode_run" "${opencode_bin:-not_found}" '')")
fi

# --- Build JSON output ---

available_count=0
for p in "${providers[@]}"; do
  if echo "$p" | grep -q '"available":true'; then
    ((available_count+=1))
  fi
done

multi_provider=false
if [[ "$available_count" -ge 2 ]]; then
  multi_provider=true
fi

provider_json=""
for i in "${!providers[@]}"; do
  if [[ $i -gt 0 ]]; then
    provider_json+=","
  fi
  provider_json+="${providers[$i]}"
done

printf '{"providers":[%s],"provider_count":%d,"multi_provider":%s,"gateway":"opencode"}\n' \
  "$provider_json" "$available_count" "$multi_provider"
