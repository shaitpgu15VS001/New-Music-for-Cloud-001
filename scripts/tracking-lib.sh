#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# tracking-lib.sh — כתיבת שורות מעקב CSV (הורדות והעלאות)
# נטען ע"י download-lib.sh ו- upload.sh באמצעות source; אינו מופעל ישירות.
#
# פורמט השורה — כל השדות במירכאות כפולים (בטוח לעברית, פסיקים וגרשורים):
#   timestamp,run_id,attempt,item,action,target,status,size,details
# קובץ חדש מקבל BOM של UTF-8 בשורת הכותרת — כדי שאקסל יפתח עברית נכון.
# כל הפעולות כאן אינן נכשלות מעולם (|| true): מעקב לא רשאי לשבור הורדה.
# -----------------------------------------------------------------------------

TRACK_HEADER='timestamp,run_id,attempt,item,action,target,status,size,details'

# יצירת הקובץ עם כותרת אם אינו קיים. \357\273\277 הוא BOM של UTF-8 (אוקטלי).
tracking_init() {
  [ -f "$1" ] || printf '\357\273\277%s\n' "$TRACK_HEADER" > "$1" 2>/dev/null || true
}

# הוספת שורה אחת. שימוש: track <פעולה> <מצב> <יעד> <גודל> <פרטים>
# משתני סביבה: TRACK_FILE (קובץ המעקב), TRACK_ITEM (מזהה הפריט).
track() {
  local action="${1:-}" status="${2:-}" target="${3:-}" size="${4:-}" details="${5:-}"
  local f="${TRACK_FILE:-tracking.csv}" item="${TRACK_ITEM:--}"
  local ts run attempt row sep field
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  run="${GITHUB_RUN_ID:--}"
  attempt="${GITHUB_RUN_ATTEMPT:--}"
  {
    tracking_init "$f"
    row="" sep=""
    for field in "$ts" "$run" "$attempt" "$item" "$action" "$target" "$status" "$size" "$details"; do
      field="${field//\"/\"\"}"
      row+="$sep\"$field\""
      sep=","
    done
    printf '%s\n' "$row" >> "$f"
  } 2>/dev/null || true
}
