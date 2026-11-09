#!/usr/bin/env bash
# _lint-workflow-self.sh — grep-based linter for vibecoder deploy.yml workflows.
# Usage: _lint-workflow-self.sh <path-to-workflow-yaml>
# Exit codes: 0 ok, 1 forbidden pattern detected, 2 file not found.
# shellcheck disable=SC2016  # All $-strings below are regex literals, not shell expansions.
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: _lint-workflow-self.sh <workflow.yml>" >&2
  exit 2
fi

target="$1"
if [ ! -f "$target" ]; then
  echo "file not found: $target" >&2
  exit 2
fi

violations=0

check() {
  local pattern="$1"
  local description="$2"
  if grep -nE "$pattern" "$target" >/dev/null; then
    echo "VIOLATION: $description" >&2
    grep -nE "$pattern" "$target" >&2
    violations=$((violations + 1))
  fi
}

# --- Existing rules (preserve from inline lint job) ---
# shellcheck disable=SC2016  # $SANDBOX — regex-literal, not shell variable
check 'echo[[:space:]]+\$SANDBOX'                         'echo $SANDBOX_*'
check 'echo[[:space:]].*\$SANDBOX[X_]'                    'echo $SANDBOX* (expanded form)'
check 'printf[[:space:]].*\$SANDBOX[X_]'                  'printf $SANDBOX*'
check 'env[[:space:]]*\|[[:space:]]*grep'                 'env | grep'
check 'printenv[[:space:]]*\|[[:space:]]*grep'            'printenv | grep'
check 'curl[[:space:]]+-[a-z]*v.*Authorization'           'curl -v with Authorization'
check 'wget[[:space:]]+(-d|--debug)'                      'wget -d / --debug'
check 'cat[[:space:]]+.*\.netrc'                          'cat .netrc'
check 'ACTIONS_STEP_DEBU[G]'                              'ACTIONS_STEP_DEBUG'
check 'ACTIONS_RUNNER_DEBU[G]'                            'ACTIONS_RUNNER_DEBUG'
check 'set[[:space:]]+-x'                                 'set -x'
check 'bash[[:space:]]+-x'                                'bash -x'
check '\$DEPLOY_I[D]'                                     '$DEPLOY_ID'
check '\$\{DEPLOY_I[D]\}'                                 '${DEPLOY_ID}'

# --- New rules: substring-leak vectors (OQ-A6-4 spec §7) ---
# ${X:N} or ${X:N:M} — substring extraction
check '\$\{[A-Z_][A-Z0-9_]*:[0-9]'                       'substring expansion ${X:N} or ${X:N:M}'
# ${X: -N} — negative-offset substring
check '\$\{[A-Z_][A-Z0-9_]*:[[:space:]]*-[0-9]'          'negative-offset substring ${X: -N}'
# ${X//pat/repl} — string-replace pattern
check '\$\{[A-Z_][A-Z0-9_]*//[^}]*\}'                    'string-replace pattern ${X//pat/repl}'
# head/tail/cut on a line also containing a secret-like variable (pipe pattern)
check '\$[A-Z_][A-Z0-9_]*.*\|.*(head|tail|cut)[[:space:]]' 'head/tail/cut on secret-like variable (pipe)'
check '(head|tail|cut)[[:space:]].*\$[A-Z_][A-Z0-9_]*'    'head/tail/cut on secret-like variable (arg)'
# xxd/hexdump/od on secret-like variable
check '\$[A-Z_][A-Z0-9_]*.*\|.*(xxd|hexdump|od)[[:space:]]' 'xxd/hexdump/od on secret-like variable (pipe)'
check '(xxd|hexdump|od)[[:space:]].*\$[A-Z_][A-Z0-9_]*'   'xxd/hexdump/od on secret-like variable (arg)'
# awk substr on secret-like variable
check 'awk[[:space:]].*substr.*\$[A-Z_][A-Z0-9_]*'        'awk substr on secret-like variable'

# --- runs-on sync check между lint-workflow-self и deploy jobs ---
# Проверяем ТОЛЬКО эти два job'а (не все) — future workflow может legitimately
# добавить utility job (audit, dependabot-style) на разном runner'е, не блокировать.
# Extracts runs-on под каждым job-block через awk state machine.
runs_on_lint=$(awk '/^  lint-workflow-self:/{f=1; next} f && /^  [a-zA-Z_]/{f=0} f && /^    runs-on:/{sub(/^[ \t]*runs-on:[ \t]*/,""); print; exit}' "$target")
runs_on_deploy=$(awk '/^  deploy:/{f=1; next} f && /^  [a-zA-Z_]/{f=0} f && /^    runs-on:/{sub(/^[ \t]*runs-on:[ \t]*/,""); print; exit}' "$target")
if [ -n "$runs_on_lint" ] && [ -n "$runs_on_deploy" ] && [ "$runs_on_lint" != "$runs_on_deploy" ]; then
  echo "VIOLATION: runs-on mismatch между jobs 'lint-workflow-self' и 'deploy'" >&2
  echo "  lint-workflow-self: $runs_on_lint" >&2
  echo "  deploy:             $runs_on_deploy" >&2
  violations=$((violations + 1))
fi

# Warn if block-style runs-on detected (awk extracts empty when value is on next line(s)).
# Lint covers only inline form for now; block-style requires full YAML parser.
# Pilots using block form should refactor to inline: runs-on: <expr>
for job in lint-workflow-self deploy; do
  has_block_runs_on=$(awk -v job="^  ${job}:" '$0 ~ job {f=1; next} f && /^  [a-zA-Z_]/{f=0} f && /^    runs-on:[[:space:]]*$/{print "1"; exit}' "$target")
  if [ -n "$has_block_runs_on" ]; then
    echo "VIOLATION: block-style 'runs-on:' (multi-line array) detected в job '$job' — lint требует inline form 'runs-on: <expr>'" >&2
    violations=$((violations + 1))
  fi
done

if [ "$violations" -gt 0 ]; then
  echo "lint-workflow-self: $violations violation(s)" >&2
  exit 1
fi

echo "lint-workflow-self: clean"
