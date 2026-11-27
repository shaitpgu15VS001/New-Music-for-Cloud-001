#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# upload.sh — העלמה של קבצי המדיה שהורדו לענן המשתמש דרך rclone
# נקרא ע"י download.yml; ידנית: ./scripts/upload.sh [מזהה-פריט]
#
# משתני סביבה:
#   RCLONE_CONF    — טקסט מלא של rclone.conf. בענן: סוד בגיטאב; ריק = דילוג
#                    שקט (skip). מקומית: ריק = משתמש בקונפיג המקומי של rclone.
#   UPLOAD_TARGETS — נתיב קובץ הייעדים (ברירת מחדל: upload-targets.txt)
#   UPLOAD_MODE    — chain (ברירת מחדל: שרשרת נפילה) | all (העלאה לכולם)
#   OUTPUT_DIR     — תיקיית ההורדה (ברירת מחדל: downloads)
#   TRACK_FILE / TRACK_ITEM — כב-download.sh
#
# עקרונות (ההחלטות: docs/investigations/rclone-upload.md):
#   * נבדקים רק עננים שרשומים בקובץ הייעדים — לא כל מה שבסוד.
#   * שרשרת נפילה: הראשון לפי סדר הקובץ → לא הצליח → השני → השלישי.
#   * כשלון העלאה = אזהרה (::warning:: + טבלת Summary), לא נפילה של ה-job.
#   * עולים רק מדיה: mp3/m4a/mp4/mkv/webm + quality.txt — רשימת-לבנה (לפי verify_output).
# -----------------------------------------------------------------------------
set -u -o pipefail

OUTPUT_DIR="${OUTPUT_DIR:-downloads}"
TARGETS_FILE="${UPLOAD_TARGETS:-upload-targets.txt}"
MODE="${UPLOAD_MODE:-chain}"
case "$MODE" in chain|all) ;; *) MODE="chain" ;; esac
RCLONE_VERSION="1.75.2"   # מקובעת (התקנה בכל הרצה ב-CI); מקומית — rclone המותקן

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tracking-lib.sh
source "$SCRIPT_DIR/tracking-lib.sh"

TRACK_FILE="${TRACK_FILE:-$OUTPUT_DIR/tracking.csv}"
TRACK_ITEM="${TRACK_ITEM:-${1:-local}}"
LOG_FILE="$OUTPUT_DIR/upload.log"
CONF=""        # נתיב קונפיג זמני מהסוד (ריק = שימוש בקונפיג המקומי)
TMP_DIR=""     # תיקיית התקנה זמנית של rclone
RCLONE=""
LOCAL_BYTES=0
declare -a SUMMARY_ROWS=()
mkdir -p "$OUTPUT_DIR" 2>/dev/null || true

# המרה לנתיב וינדוז עבור רץ-ה-Windows של rclone (Git-Bash); לינוקס/Mac — ללא שינוי
native_path() { command -v cygpath >/dev/null 2>&1 && cygpath -m "$1" || printf '%s' "$1"; }
ulog() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG_FILE"; }

# שורת טבלת Summary ( markdown) — נקייה מ-| ושורות חדשות שלא לשבור את הטבלה
add_row() {
  local t s n
  t=$(printf '%s' "$1" | tr '|\n' '/ ')
  s=$(printf '%s' "$2" | tr '|\n' '/ ')
  n=$(printf '%s' "$3" | tr '|\n' '/ ')
  SUMMARY_ROWS+=("$t | $s | $n")
}
# רישום בשלושה מקומות: לוג + קובץ CSV + טבלת Summary
note_skip() { ulog "דילוג: $1"; track upload skip - "" "$1"; add_row "-" "⏭️" "$1"; }
note_fail() { ulog "✖ $1"; track upload fail - "" "$1"; add_row "-" "❌" "$1"; }
human_size() { numfmt --to=iec "$1" 2>/dev/null || printf '%s bytes' "$1"; }

# rc_ — ריצה אחת של rclone: עם הקונפיג הזמני אם יש (הסוד), אחרת המקומי
rc_() {
  if [ -n "$CONF" ]; then "$RCLONE" --config "$CONF" "$@"; else "$RCLONE" "$@"; fi
}

# התקנת rclone: מקומית — רץ המותקן אם יש; ב-CI (אין) — הורדה מקובעת מהאתר הרשמי
ensure_rclone() {
  if command -v rclone >/dev/null 2>&1; then
    RCLONE="rclone"
    ulog "rclone: $(rclone version 2>/dev/null | head -1)"
    return 0
  fi
  local os arch zip tmp bin
  os=$(uname -s); arch=$(uname -m)
  case "$os-$arch" in
    Linux-x86_64)             zip="rclone-v${RCLONE_VERSION}-linux-amd64.zip" ;;
    Linux-aarch64|Linux-arm64) zip="rclone-v${RCLONE_VERSION}-linux-arm64.zip" ;;
    Darwin-x86_64)            zip="rclone-v${RCLONE_VERSION}-osx-amd64.zip" ;;
    Darwin-arm64)             zip="rclone-v${RCLONE_VERSION}-osx-arm64.zip" ;;
    MINGW*-*|MSYS*-*|CYGWIN*-*|Windows-*) zip="rclone-v${RCLONE_VERSION}-windows-amd64.zip" ;;
    *) return 1 ;;
  esac
  tmp=$(mktemp -d) || return 1
  ulog "מתקין rclone v${RCLONE_VERSION} (לא נמצא מותקן)..."
  curl -fsSL --max-time 180 -o "$tmp/rclone.zip" \
    "https://downloads.rclone.org/v${RCLONE_VERSION}/${zip}" || { rm -rf "$tmp"; return 1; }
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$tmp/rclone.zip" -d "$tmp" || { rm -rf "$tmp"; return 1; }
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' \
      "$tmp/rclone.zip" "$tmp" || { rm -rf "$tmp"; return 1; }
  else
    rm -rf "$tmp"; return 1
  fi
  bin=$(find "$tmp" -maxdepth 2 -type f \( -name rclone -o -name rclone.exe \) | head -1)
  [ -n "$bin" ] || { rm -rf "$tmp"; return 1; }
  TMP_DIR="$tmp"
  RCLONE="$(native_path "$bin")"
  return 0
}

# העלאה ליעד אחד. 0 = הצלחה (כולל אימות גודל), 1 = כשלון (נרשם וממשיכים ליעד הבא)
upload_to() {
  local target="$1" dest="$2" spec="${1}:${2}" err lj
  ulog "מעלה ל-$target → $dest"
  if rc_ copy "$(native_path "$OUTPUT_DIR")" "$spec" \
       --include '*.mp3' --include '*.m4a' --include '*.mp4' \
       --include '*.mkv' --include '*.webm' --include 'quality.txt' \
       >>"$LOG_FILE" 2>&1; then
    # אימות גודל — best effort: בענן לא פחות מהתיקייה המקומית (python3 חובה ב-runner)
    lj="$(rc_ size --json "$spec" 2>/dev/null \
          | python3 -c 'import json,sys;print(json.load(sys.stdin).get("bytes",0))' 2>/dev/null)"
    if [ -n "$lj" ] && [ "$lj" -lt "$LOCAL_BYTES" ] 2>/dev/null; then
      err="אימות כשל: בענן $lj בתים מול $LOCAL_BYTES מקומית"
      ulog "✖ $target: $err"
      track upload fail "$target" "$LOCAL_BYTES" "$err"
      add_row "$target" "❌" "$err"
      return 1
    fi
    ulog "✔ $target: הועלו $(human_size "$LOCAL_BYTES")"
    track upload ok "$target" "$LOCAL_BYTES" "$dest"
    add_row "$target" "✅" "$(human_size "$LOCAL_BYTES") → $dest"
    return 0
  fi
  err=$(tail -n 3 "$LOG_FILE" | tr '\n' ' ' | cut -c1-300)
  ulog "✖ $target: $err"
  track upload fail "$target" "$LOCAL_BYTES" "$err"
  add_row "$target" "❌" "$err"
  return 1
}

# טבלת Summary לריצת ה-workflow (אם יש GITHUB_STEP_SUMMARY)
emit_summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  [ ${#SUMMARY_ROWS[@]} -gt 0 ] || return 0
  local r
  {
    echo "## העלמה לענן — ${TRACK_ITEM}"
    echo ""
    echo "| יעד | מצב | הערה |"
    echo "|---|---|---|"
    for r in ${SUMMARY_ROWS[@]+"${SUMMARY_ROWS[@]}"}; do echo "| $r |"; done
    echo ""
  } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
}

# סוף ריצה: ניקוי, טבלת Summary, ותמיד יציאה ב-0 — כשלון העלאה הוא אזהרה
on_exit() {
  local rc=$?
  [ -n "$CONF" ] && rm -f "$CONF"
  [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
  if [ "$rc" -ne 0 ]; then
    note_fail "שגיאה פנימית ב-upload.sh (קוד $rc)"
    echo "::warning::upload.sh הסתיים בשגיאה פנימית (קוד $rc)"
  fi
  emit_summary
  exit 0
}
trap on_exit EXIT

main() {
  local -a files=() targets=()
  local f line target available item datestr conf_raw ok=0 attempted=0

  ulog "מתחיל: פריט=$TRACK_ITEM | מצב=$MODE"

  # אין דגל הורדה מוצלחת → אין מה לעלות
  if [ ! -f "$OUTPUT_DIR/.download-ok" ]; then note_skip "אין דגל הצלחת הורדה ($OUTPUT_DIR/.download-ok) — ההעלאה דולגה"; return 0; fi

  # בענן: בלי סוד אין מה לנסות (רשום כדי שהמשתמש ידע); מקומית: קונפיג מקומי
  if [ -z "${RCLONE_CONF:-}" ] && [ "${GITHUB_ACTIONS:-}" = "true" ]; then note_skip "סוד RCLONE_CONF לא מוגדר בגיטאב — ההעלאה דולגה"; return 0; fi

  # רשימת-לבנה: מדיה ו-quality.txt בלבד (לוגים וקבצי-עזר לא עולים)
  while IFS= read -r f; do files+=("$f"); done < <(
    find "$OUTPUT_DIR" -maxdepth 1 -type f \
      \( -name '*.mp3' -o -name '*.m4a' -o -name '*.mp4' \
         -o -name '*.mkv' -o -name '*.webm' -o -name 'quality.txt' \) 2>/dev/null)
  if [ ${#files[@]} -eq 0 ]; then
    note_skip "אין קבצי מדיה בתיקיית $OUTPUT_DIR — ההעלאה דולגה"
    return 0
  fi
  LOCAL_BYTES=$(wc -c "${files[@]}" | awk 'END { print $1 }')

  # סוד → קונפיג זמני (הסוד עלול להגיע עם CRLF מהעתקה מוינדוז — מנקים)
  if [ -n "${RCLONE_CONF:-}" ]; then
    conf_raw="$(mktemp)" || conf_raw=""
    [ -n "$conf_raw" ] && printf '%s\n' "$RCLONE_CONF" | tr -d '\r' > "$conf_raw" || true
    if [ -z "$conf_raw" ] || [ ! -s "$conf_raw" ]; then
      [ -n "$conf_raw" ] && rm -f "$conf_raw"
      note_fail "כתיבת קובץ הקונפיג הזמני נכשלה"
      return 0
    fi
    CONF="$(native_path "$conf_raw")"
  fi

  # קריאת קובץ הייעדים — רק שמות שרשומים כאן ייבחנו; הסדר = סדר שרשרת הנפילה
  if [ -f "$TARGETS_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"
      line=$(printf '%s' "$line" | tr -d '[:space:]')
      [ -n "$line" ] && targets+=("$line")
    done < "$TARGETS_FILE"
  fi
  if [ ${#targets[@]} -eq 0 ]; then
    note_skip "קובץ הייעדים ריק או לא קיים ($TARGETS_FILE) — ההעלאה דולגה"
    return 0
  fi

  if ! ensure_rclone; then
    note_fail "rclone לא זמין (התקנה נכשלה) — ההעלאה לא בוצעה"
    return 0
  fi
  if ! available="$(rc_ listremotes 2>&1)"; then
    note_fail "קריאת הקונפיג נכשלה: $(printf '%s' "$available" | tail -c 200)"
    return 0
  fi

  # מבנה היעד: yt/תאריך-ריצה/מזהה-הפריט/ (המזהה = הטוקן הראשון של הפריט)
  datestr="$(date -u +%F)"
  item=$(printf '%s' "${TRACK_ITEM%% *}" | tr -c 'A-Za-z0-9_-' '-' | sed 's/^-*//;s/-*$//')
  [ -n "$item" ] || item="item"

  for target in "${targets[@]}"; do
    if ! printf '%s\n' "$available" | grep -qx "${target}:"; then
      ulog "⚠ $target לא נמצא ב-conf — לא נוסה"
      track upload warn "$target" "" "היעד לא רשום בקובץ הקונפיג — לא נוסה"
      add_row "$target" "⚠️" "לא נמצא ב-conf — לא נוסה"
      continue
    fi
    attempted=$((attempted + 1))
    if upload_to "$target" "yt/$datestr/$item"; then
      ok=1
      [ "$MODE" = "chain" ] && break
    elif [ "$MODE" = "chain" ]; then
      ulog "שרשרת נפילה: $target לא הצליח — עובר ליעד הבא בסדר הקובץ"
    fi
  done

  # אזהרה גלויה אם שום העלאה לא צלחה (ההחלטה: אזהרה, לא נפילה של ה-job)
  if [ "$ok" -eq 0 ]; then
    if [ "$attempted" -eq 0 ]; then
      echo "::warning::אף יעד מהקובץ לא נמצא ב-conf — ההעלאה לא בוצעה (ראו טבלת הסיכום)"
    else
      echo "::warning::ההעלאה לענן לא הושלמה באף יעד — הקבצים נשמרו ב-Artifact (ראו טבלת הסיכום)"
    fi
  fi
  return 0
}

main "$@"
