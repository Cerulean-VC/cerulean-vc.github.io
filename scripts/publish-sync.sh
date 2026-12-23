#!/usr/bin/env bash
set -euo pipefail

# Safely commit and push _data/writing.yml and writing.html to origin/main.
# Preserves concurrent remote edits via rebase + re-verification, and aborts
# cleanly on conflict without overwriting anyone's work.

BRANCH="${TARGET_BRANCH:-main}"
REMOTE="${TARGET_REMOTE:-origin}"
VERIFY_CMD="${VERIFY_CMD:-JEKYLL_ENV=production bundle exec jekyll build --strict_front_matter && bundle exec ruby scripts/audit-seo.rb}"
COMMIT_MESSAGE="${COMMIT_MESSAGE:-Sync new Substack post(s) to Writing}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"

# Ensure only the two permitted files are modified.
CHANGED="$(git status --porcelain --untracked-files=no | awk '{print $2}' | sort)"
for file in $CHANGED; do
  if [[ "$file" != "_data/writing.yml" && "$file" != "writing.html" ]]; then
    echo "ERROR: Refusing to publish unexpected modified file: $file" >&2
    exit 1
  fi
done

if [[ -z "$CHANGED" ]]; then
  echo "No changes to publish."
  exit 0
fi

git add -- _data/writing.yml writing.html

if git diff --cached --quiet; then
  echo "No staged changes to publish."
  exit 0
fi

# Verify before committing.
eval "$VERIFY_CMD"

git commit -m "$COMMIT_MESSAGE"

attempt=1
while [[ "$attempt" -le "$MAX_ATTEMPTS" ]]; do
  if git push "$REMOTE" "HEAD:${BRANCH}"; then
    echo "Published commit $(git rev-parse HEAD) to ${REMOTE}/${BRANCH}."
    exit 0
  fi

  echo "Push attempt ${attempt} rejected; checking whether ${REMOTE}/${BRANCH} advanced..." >&2
  git fetch "$REMOTE" "$BRANCH"

  BEHIND="$(git rev-list --count "HEAD..${REMOTE}/${BRANCH}")"
  if [[ "$BEHIND" -eq 0 ]]; then
    echo "ERROR: Push failed even though ${REMOTE}/${BRANCH} did not advance." >&2
    exit 1
  fi

  if ! git rebase "${REMOTE}/${BRANCH}"; then
    git rebase --abort || true
    echo "CONFLICT: ${REMOTE}/${BRANCH} changed overlapping lines mid-run; aborted cleanly without overwriting remote work." >&2
    exit 1
  fi

  echo "Rebased cleanly onto ${REMOTE}/${BRANCH}; re-verifying build and audit..." >&2
  eval "$VERIFY_CMD"
  attempt=$((attempt + 1))
done

echo "ERROR: Exceeded ${MAX_ATTEMPTS} push attempts due to continuous concurrent updates." >&2
exit 1
