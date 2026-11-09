#!/usr/bin/env bash
# _dotenv.sh — общий dotenv-парсер (sourced helper, НЕ запускается напрямую).
# Экспортирует: DECL_RE, read_env_value(), lookup_env().
# Source'ить: . "$(dirname "$0")/_dotenv.sh"

# Dotenv declaration regex: optional leading whitespace, optional `export ` prefix,
# KEY=[A-Z][A-Z0-9_]{0,63}, optional whitespace вокруг `=`.
# Group 2 — key, group 3 — raw value.
DECL_RE='^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]{0,63})[[:space:]]*=[[:space:]]*(.*)$'

# read_env_value RAW — обработать raw value (всё после `=` с leading whitespace,
# уже trimmed regex'ом). Возвращает processed value. Семантика — близко к
# python-dotenv:
#   - Double-quoted "..." — escape decode (\n/\r/\t/\"/\\) с placeholder
#     trick (\x01/\x02), cut at first un-escaped close-quote (handles
#     trailing inline comment).
#   - Single-quoted '...' — only \\ и \' decode'ятся (python-dotenv strict
#     single-quoted), cut at first un-escaped close-quote.
#   - Unquoted — strip inline `" #..."` comment, trim trailing whitespace
#     (leading уже trimmed regex'ом).
read_env_value() {
  local raw="$1" single_quote="'"
  raw="${raw%$'\r'}"
  case "$raw" in
    \"*)
      raw="${raw#\"}"
      raw="${raw//\\\\/$'\x01'}"
      raw="${raw//\\\"/$'\x02'}"
      raw="${raw%%\"*}"
      raw="${raw//\\n/$'\n'}"
      raw="${raw//\\r/$'\r'}"
      raw="${raw//\\t/$'\t'}"
      raw="${raw//$'\x01'/\\}"
      raw="${raw//$'\x02'/\"}"
      ;;
    \'*)
      raw="${raw#\'}"
      raw="${raw//\\\\/$'\x01'}"
      raw="${raw//\\\'/$'\x02'}"
      raw="${raw%%\'*}"
      raw="${raw//$'\x01'/\\}"
      # Bash 3.2 keeps the backslash from a literal `\'` replacement; a variable
      # supplies the same quote byte portably without changing other escapes.
      raw="${raw//$'\x02'/$single_quote}"
      ;;
    *)
      # Strip inline comment: `# ...` at start (whole value is comment → empty),
      # or ` #...` after a non-empty value (trailing comment).
      [[ "$raw" == \#* ]] && raw=""
      raw="${raw%%[[:space:]]#*}"
      raw="${raw%"${raw##*[![:space:]]}"}"
      ;;
  esac
  printf '%s' "$raw"
}

# lookup_env KEY FILE — найти последнее значение KEY в FILE (last-wins, как в
# GitHub Secrets при дублях). Возвращает пустую строку если ключ отсутствует или
# файл не существует. Использует DECL_RE + read_env_value для корректного парсинга
# dotenv-формата (кавычки, inline-комменты, escapes).
lookup_env() {
  local want="$1" file="$2" found="" line key raw_value
  [ -f "$file" ] || { printf '%s' ""; return 0; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ $DECL_RE ]] || continue
    key="${BASH_REMATCH[2]}"
    [[ "$key" == "$want" ]] || continue
    raw_value="${BASH_REMATCH[3]}"
    found="$(read_env_value "$raw_value")"
  done < "$file"
  printf '%s' "$found"
}
