#!/usr/bin/env bash
#
# install_git_hooks.sh — install local Git hooks that rebuild and refresh the
# Photo Search Raycast extension whenever Git updates files under raycast/.
#
# Usage:
#   scripts/install_git_hooks.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GIT_COMMON_DIR="$(git -C "$REPO_ROOT" rev-parse --git-common-dir)"
if [[ "$GIT_COMMON_DIR" != /* ]]; then
  GIT_COMMON_DIR="$(cd "$REPO_ROOT/$GIT_COMMON_DIR" && pwd)"
fi
HOOKS_DIR="$GIT_COMMON_DIR/hooks"
mkdir -p "$HOOKS_DIR"

MARKER="# managed-by: photo-search/install_git_hooks.sh"

install_hook() {
  local name="$1"
  local content="$2"
  local target="$HOOKS_DIR/$name"

  if [[ -e "$target" ]] && ! grep -Fq "$MARKER" "$target"; then
    echo "Refusing to overwrite existing custom hook: $target" >&2
    exit 1
  fi

  printf '%s\n' "$content" > "$target"
  chmod +x "$target"
}

POST_COMMIT_HOOK=$(cat <<'EOF'
#!/usr/bin/env bash
# managed-by: photo-search/install_git_hooks.sh
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ -n "$REPO_ROOT" && -x "$REPO_ROOT/scripts/refresh_raycast.sh" ]] || exit 0

if git diff-tree --no-commit-id --name-only -r --root -m HEAD 2>/dev/null | grep '^raycast/' >/dev/null; then
  "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
fi
EOF
)

POST_MERGE_HOOK=$(cat <<'EOF'
#!/usr/bin/env bash
# managed-by: photo-search/install_git_hooks.sh
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ -n "$REPO_ROOT" && -x "$REPO_ROOT/scripts/refresh_raycast.sh" ]] || exit 0

if git rev-parse --verify -q ORIG_HEAD >/dev/null 2>&1; then
  if git diff --name-only ORIG_HEAD HEAD 2>/dev/null | grep '^raycast/' >/dev/null; then
    "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
  fi
elif git diff-tree --no-commit-id --name-only -r --root -m HEAD 2>/dev/null | grep '^raycast/' >/dev/null; then
  "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
fi
EOF
)

POST_CHECKOUT_HOOK=$(cat <<'EOF'
#!/usr/bin/env bash
# managed-by: photo-search/install_git_hooks.sh
set -euo pipefail

prev_head="${1:-}"
new_head="${2:-}"
is_branch="${3:-0}"

[[ "$is_branch" == "1" ]] || exit 0

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ -n "$REPO_ROOT" && -x "$REPO_ROOT/scripts/refresh_raycast.sh" ]] || exit 0

if [[ "$prev_head" == "0000000000000000000000000000000000000000" ]]; then
  if [[ -f "$REPO_ROOT/raycast/package.json" ]]; then
    "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
  fi
elif [[ "$prev_head" != "$new_head" ]]; then
  if git diff --name-only "$prev_head" "$new_head" 2>/dev/null | grep '^raycast/' >/dev/null; then
    "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
  fi
fi
EOF
)

POST_REWRITE_HOOK=$(cat <<'EOF'
#!/usr/bin/env bash
# managed-by: photo-search/install_git_hooks.sh
set -euo pipefail

rewrite_cmd="${1:-}"

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ -n "$REPO_ROOT" && -x "$REPO_ROOT/scripts/refresh_raycast.sh" ]] || exit 0

if [[ "$rewrite_cmd" == "amend" ]]; then
  # post-commit already refreshed Raycast if HEAD itself touches raycast/.
  if git diff-tree --no-commit-id --name-only -r --root -m HEAD 2>/dev/null | grep '^raycast/' >/dev/null; then
    exit 0
  fi
fi

touched=0
while read -r old_sha new_sha _; do
  [[ -n "${old_sha:-}" && -n "${new_sha:-}" ]] || continue
  if git diff --name-only "$old_sha" "$new_sha" 2>/dev/null | grep '^raycast/' >/dev/null \
     || git diff-tree --no-commit-id --name-only -r --root -m "$new_sha" 2>/dev/null | grep '^raycast/' >/dev/null; then
    touched=1
  fi
done

if [[ "$touched" -eq 1 ]]; then
  "$REPO_ROOT/scripts/refresh_raycast.sh" --from-hook
fi
EOF
)

install_hook "post-commit" "$POST_COMMIT_HOOK"
install_hook "post-merge" "$POST_MERGE_HOOK"
install_hook "post-checkout" "$POST_CHECKOUT_HOOK"
install_hook "post-rewrite" "$POST_REWRITE_HOOK"

echo "Installed Raycast refresh Git hooks in $HOOKS_DIR:"
echo "  - post-commit"
echo "  - post-merge"
echo "  - post-checkout"
echo "  - post-rewrite"
