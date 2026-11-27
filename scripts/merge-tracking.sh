#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# merge-tracking.sh — מיזוג פרגמנטי המעקב של הריצה אל ההיסטוריה המצטברת
# נקרא ע"י job הדיווח ב-download.yml; ניתן להריץ ידנית מקומית:
#   ./scripts/merge-tracking.sh
#
# קלט: קבצי tracking.csv ב-.tracking-fragments/** (פרגמנטים מה-Artifacts של
#       הריצה) ו/או downloads/tracking.csv (ריצה מקומית).
# פלט: reports/history.csv — קובץ המידע למשתמש; נפתח בדפדפן ובאקסל (BOM).
# דחיפה: רק אם יש origin — עם 3 נסיונות (ריצה מקבילה עשויה לדחוף במקביל;
#       המיזוג הוא איחוד שורות, ולכן כל נסיון מתכנס מחדש למצב העדכני).
#       בלי origin (מקומית) — נשמר קובץ בלבד.
# -----------------------------------------------------------------------------
set -u -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tracking-lib.sh
source "$SCRIPT_DIR/tracking-lib.sh"

OUT="reports/history.csv"
FRAG_DIRS=(.tracking-fragments downloads)

tmp="$(mktemp -d)" || { echo "::warning::merge-tracking: mktemp נכשל"; exit 0; }
did_checkout=0

# סוף ריצה: ניקוי + החזרת הענף המקורי (הריצה עוברת זמנית לענף tracking-push)
on_exit() {
  rm -rf "$tmp"
  if [ "$did_checkout" -eq 1 ] && [ -n "${orig_branch:-}" ]; then
    git checkout --quiet "$orig_branch" 2>/dev/null || true
    git merge --ff-only --quiet tracking-push 2>/dev/null || true  # עדכון ענף המקור
  fi
}
trap on_exit EXIT
rows="$tmp/rows" remote="$tmp/remote" new="$tmp/new" merged="$tmp/merged"
: > "$rows"

# 1) איסוף שורות מהפרגמנטים — כל שורת כותרת (עם או בלי BOM) אינה נתון
found=0
for d in "${FRAG_DIRS[@]}"; do
  [ -d "$d" ] || continue
  while IFS= read -r f; do
    found=1
    if head -n 1 "$f" | grep -q 'timestamp,run_id'; then
      tail -n +2 "$f" >> "$rows"
    else
      cat "$f" >> "$rows"
    fi
  done < <(find "$d" -type f -name 'tracking.csv' 2>/dev/null)
done
# ניקוי CRLF ושכפולים, תוך שמירת הסדר
tr -d '\r' < "$rows" | awk '!seen[$0]++' > "$rows.u" && mv "$rows.u" "$rows"
[ "$found" -eq 0 ] && echo "merge-tracking: לא נמצאו קבצי מעקב בריצה זו"

# זיהוי ענף היעד: ב-CI — GITHUB_REF_NAME; מקומית — הענף הנוכחי, אלא אם נשאר
# ענף-מעקב זמני מריצה קודמת (אזי הענף שממנו הוא נבנה / main).
branch="${GITHUB_REF_NAME:-}"
if [ -z "$branch" ]; then
  branch="$(git branch --show-current 2>/dev/null || true)"
  [ "$branch" = "tracking-push" ] && branch=""
fi
[ -n "$branch" ] || branch="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
[ -n "$branch" ] || branch="main"
in_repo=0; has_origin=0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 && in_repo=1
[ "$in_repo" -eq 1 ] && git remote get-url origin >/dev/null 2>&1 && has_origin=1
orig_branch="$(git branch --show-current 2>/dev/null || true)"
[ "$orig_branch" = "tracking-push" ] && orig_branch="$(git rev-parse --abbrev-ref tracking-push@{upstream} 2>/dev/null | sed 's|^origin/||')"

# 2) בניית הקובץ הממוזג: היסטוריה עדכנית + שורות חדשות בלבד.
#    עם origin — מה-origin העדכני; בלי origin — מהקובץ המקומי הקיים
#    (אחרת ההיסטוריה המקומית הייתה נמחקת). בכל נסיון נבנה מחדש —
#    מונע סכסוכי מיזוג ומجعل את המיזוג אידמפוטנטי.
build_merged() {
  : > "$remote"
  if [ "$has_origin" -eq 1 ]; then
    git fetch --quiet origin "+refs/heads/$branch:refs/remotes/origin/$branch" || true
    git show "origin/$branch:$OUT" 2>/dev/null | tr -d '\r' | tail -n +2 >> "$remote" || true
  elif [ -f "$OUT" ]; then
    tr -d '\r' < "$OUT" | tail -n +2 >> "$remote"
  fi
  grep -Fxv -f "$remote" "$rows" > "$new" 2>/dev/null || true
  {
    printf '\357\273\277%s\n' "$TRACK_HEADER"
    cat "$remote"
    cat "$new"
  } > "$merged"
}

# 3) דחיפה עם retry; זהות הבוט נקבעת ל-commit אחד בלבד (לא נשמרת ב-repo המקומי)
mkdir -p "$(dirname "$OUT")"

for attempt in 1 2 3; do
  build_merged
  if [ "$has_origin" -eq 1 ]; then
    git checkout --quiet -B tracking-push "origin/$branch" 2>/dev/null || { sleep 5; continue; }
    did_checkout=1
  fi
  cp "$merged" "$OUT"
  n=$(grep -c . "$new" 2>/dev/null); n="${n:-0}"
  if [ "$has_origin" -eq 0 ]; then
    echo "merge-tracking: נשמר ב-$OUT ($n שורות חדשות) — אין origin, אין דחיפה"
    exit 0
  fi
  if [ -z "$(git status --porcelain -- "$OUT" 2>/dev/null)" ]; then
    echo "merge-tracking: אין שורות חדשות — כל השורות כבר בהיסטוריה"
    exit 0
  fi
  if git add -- "$OUT" \
     && git -c user.name="github-actions[bot]" \
        -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
        commit --quiet -m "מעקב: עדכון היסטוריה מריצה ${GITHUB_RUN_ID:-''}" \
     && git push --quiet origin "HEAD:refs/heads/$branch"; then
    echo "merge-tracking: נדחף ל-$branch ($n שורות חדשות)"
    exit 0
  fi
  sleep 5
done

echo "::warning::merge-tracking: הדחיפה ל-$branch נכשלה 3 פעמים — הפרגמנטים נשמרים 30 יום ב-Artifacts וניתן לאחדם שוב"
exit 0
