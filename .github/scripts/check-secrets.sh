#!/usr/bin/env bash
# Fails when a file git tracks is a signing key, or holds a secret value.
#
# Two kinds of hit:
#   1. a file name that only ever holds key material (a keystore, a
#      key.properties, a local.properties, a .env);
#   2. a line that holds a private key, a password assigned to a quoted string,
#      a known token prefix, or a long random token.
#
# The signing key and its password were committed here once and stayed public
# for months. This is the check that stops the next one. Run by the `secrets`
# job in .github/workflows/build.yml and by the pre-commit hook in .githooks/.
#
# Exit 0: nothing found. Exit 1: something found (each hit is printed).
set -uo pipefail

root=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "check-secrets: not inside a git working tree" >&2
  exit 2
}
cd "$root" || exit 2

fail=0
hit() {
  printf 'check-secrets: %s: %s\n' "$1" "$2"
  fail=1
}

# --- 1. file names -----------------------------------------------------------
# Straight quotes on purpose: this list is a plain shell glob, not a regex.
# Compared on the base name, not the path: `key.properties` must match
# android/key.properties too. A first version compared whole paths and let
# android/key.properties through.
while IFS= read -r name; do
  base=${name##*/}
  case "$base" in
    *.jks | *.keystore | *.p12 | *.pfx | *.mobileprovision | \
      key.properties | keystore.properties | *.keystore.properties | \
      local.properties | .env | *.env)
      hit "$name" "file name is a key or secret file; it must not be tracked"
      ;;
  esac
done <<EOF
$(git ls-files)
EOF

# --- 2. file contents --------------------------------------------------------
# Only tracked files, only text files (grep skips binary), and none of the
# script's own patterns, the docs that describe them, or lock files whose
# hashes look random but are not secrets.
#
# One pattern per line, no blank lines: an empty pattern matches every line,
# which is exactly the bug a first version of this script had.
pattern_file=$(mktemp)
trap 'rm -f "$pattern_file"' EXIT
# What a hit looks like: a private key block, a signing password written as a
# literal, a secret-looking name given a long value, a known token prefix, or a
# long random token assigned to a token-ish name. Short test fixtures such as
# `secret: 'ABCD-2345'` and long alphabet constants like
# 'ABCDEFGHIJKLMNOPQRSTUVWXYZ...' do not match, because neither is a value:
# one is assigned to nothing secret, the other is a 9- or 26-character run.
cat >"$pattern_file" <<'PATTERNS'
-----BEGIN [A-Z ]*PRIVATE KEY-----
# A quoted value that starts with `$` is a shell reference ("$STORE_PASSWORD",
# "$(openssl rand -hex 24)"), not a literal secret: those lines are how the
# workflow moves a secret from one variable to another.
(storePassword|keyPassword)[[:space:]]*[:=][[:space:]]*["'][^"$][^"']{5,}["']
(password|passwd)[[:space:]]*[:=][[:space:]]*["'][^"$][^"']{5,}["']
(secret|api[_-]?key|apikey|access[_-]?token|auth[_-]?token|private[_-]?key)[[:space:]]*[:=][[:space:]]*["'][^"$][^"']{15,}["']
(token|secret|password|passwd|api[_-]?key|auth)[[:space:]]*[:=][[:space:]]*["']?[A-Za-z0-9+/=_-]{32,}["']?
AIza[0-9A-Za-z_-]{35}
gh[pousr]_[0-9A-Za-z]{36,}
github_pat_[0-9A-Za-z_]{22,}
xox[baprs]-[0-9A-Za-z-]{10,}
sk-[A-Za-z0-9]{32,}
AKIA[0-9A-Z]{16}
eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{10,}
PATTERNS

while IFS= read -r name; do
  case "$name" in
    # The guard itself, and the pages that explain the guard: their example
    # lines are patterns, not values.
    .github/scripts/check-secrets.sh | docs/SECURITY.md | README.md | CHANGELOG.md | \
      *.lock | *.sum) continue ;;
  esac
  matches=$(grep -nIE -f "$pattern_file" "$name" 2>/dev/null | cut -d: -f1)
  if [ -n "$matches" ]; then
    for line in $matches; do
      hit "$name" "line $line looks like a password, a key or a token"
    done
  fi
done <<EOF
$(git ls-files)
EOF

if [ "$fail" -ne 0 ]; then
  cat >&2 <<'MSG'

check-secrets: FAILED.

A tracked file looks like a signing key, a password or a token. Do not commit
it. If it is a real value, treat it as burned: remove the file, make a new key
or token, and read docs/SECURITY.md. If it is a false positive, narrow the
pattern in .github/scripts/check-secrets.sh rather than skipping the file.
MSG
  exit 1
fi

echo "check-secrets: clean — no tracked key, password or token found"
