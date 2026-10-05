#!/usr/bin/env bash
# =============================================================================
# نصب کیت BI (پوسته لینوکس/مک)
# استفاده:
#   bash install-bi-kit.sh
#   bash install-bi-kit.sh /path/to/project
# منبع: پوشه ./bi-claude-starter یا فایل ./bi-claude-starter.zip در ریشه پروژه
# =============================================================================
set -euo pipefail

PROJECT_ROOT="${1:-$(pwd)}"
cd "$PROJECT_ROOT"

# --- رنگ‌ها و توابع کمکی ---
C_G="\033[1;32m"; C_Y="\033[1;33m"; C_R="\033[1;31m"; C_B="\033[1;36m"; C_0="\033[0m"
say() { printf "${C_B}[نصب]${C_0} %s\n" "$*"; }
ok()  { printf "${C_G}[تأیید]${C_0} %s\n" "$*"; }
warn(){ printf "${C_Y}[هشدار]${C_0} %s\n" "$*"; }
die() { printf "${C_R}[خطا]${C_0} %s\n" "$*" >&2; exit 1; }

# --- پاک‌سازی پوشه موقت هنگام خروج ---
TMP=""
cleanup() { [ -n "$TMP" ] && [ -d "$TMP" ] && rm -rf "$TMP" || true; }
trap cleanup EXIT

# =============================================================================
# مرحله ۱ — تشخیص منبع کیت
# =============================================================================
SRC=""
if   [ -d "./bi-claude-starter/.claude" ]; then
  SRC="./bi-claude-starter"
  ok "منبع: پوشه ./bi-claude-starter"
elif [ -f "./bi-claude-starter.zip" ]; then
  command -v unzip >/dev/null 2>&1 || die "فایل zip موجود است اما unzip نصب نیست. ابتدا unzip را نصب کنید."
  TMP="$(mktemp -d)"
  unzip -q ./bi-claude-starter.zip -d "$TMP"
  [ -d "$TMP/bi-claude-starter/.claude" ] || die "ساختار zip نامعتبر است: \$TMP/bi-claude-starter/.claude یافت نشد."
  SRC="$TMP/bi-claude-starter"
  ok "منبع: فایل ./bi-claude-starter.zip"
else
  die "منبع کیت یافت نشد. فایل bi-claude-starter.zip یا پوشه bi-claude-starter را در ریشه پروژه قرار دهید."
fi

# =============================================================================
# مرحله ۲ — پشتیبان‌گیری از .claude موجود
# =============================================================================
STAMP="$(date +%Y%m%d-%H%M%S)"
if [ -d "./.claude" ]; then
  cp -R "./.claude" "./.claude.bak.$STAMP"
  warn "پشتیبان ساخته شد: ./.claude.bak.$STAMP"
else
  say "پوشه .claude موجود نبود؛ نیازی به پشتیبان نیست."
fi

# =============================================================================
# مرحله ۳ — نصب skills / commands / agents و settings.json
# =============================================================================
mkdir -p ./.claude/skills ./.claude/commands ./.claude/agents
cp -R "$SRC/.claude/skills/."   "./.claude/skills/"
cp -R "$SRC/.claude/commands/." "./.claude/commands/"
cp -R "$SRC/.claude/agents/."   "./.claude/agents/"
ok "skills، commands و agents کپی شدند."

# settings.json: اگر پروژه تنظیمات خودش را دارد، نسخه کیت را کنارش می‌گذاریم
if [ -f "./.claude/settings.json" ]; then
  cp "$SRC/.claude/settings.json" "./.claude/settings.kit.json"
  warn "settings.json پروژه حفظ شد؛ نسخه کیت در ./.claude/settings.kit.json قرار گرفت."
else
  cp "$SRC/.claude/settings.json" "./.claude/settings.json"
  ok "settings.json کیت نصب شد."
fi

# =============================================================================
# مرحله ۴ — کپی مستندات مرجع (نکته: از if کامل استفاده می‌کنیم تا set -e متوقف نشود)
# =============================================================================
mkdir -p ./docs/reference
if [ -f "$SRC/CLAUDE.md" ]; then
  cp "$SRC/CLAUDE.md" "./docs/reference/kit-CLAUDE.md"
  ok "docs/reference/kit-CLAUDE.md کپی شد."
else
  warn "CLAUDE.md در کیت یافت نشد."
fi
if [ -f "$SRC/README.md" ]; then
  cp "$SRC/README.md" "./docs/reference/kit-README.md"
  ok "docs/reference/kit-README.md کپی شد."
else
  warn "README.md در کیت یافت نشد."
fi

# =============================================================================
# مرحله ۵ — راستی‌آزمایی نصب (شمارش‌ها باید دقیق باشند)
# =============================================================================
N_SKILLS=$(find ./.claude/skills -name SKILL.md | wc -l | tr -d ' ')
N_CMDS=$(find ./.claude/commands -name '*.md' | wc -l | tr -d ' ')
N_AGENTS=$(find ./.claude/agents -name '*.md' | wc -l | tr -d ' ')
say "شمارش: skills=$N_SKILLS commands=$N_CMDS agents=$N_AGENTS"

[ "$N_SKILLS" -eq 8 ] || die "شمار اسکیل‌ها ۸ نیست (=$N_SKILLS)."
[ "$N_CMDS"   -eq 4 ] || die "شمار کامندها ۴ نیست (=$N_CMDS)."
[ "$N_AGENTS" -eq 4 ] || die "شمار ایجنت‌ها ۴ نیست (=$N_AGENTS)."

# هر SKILL.md باید با --- شروع شود (فرانت‌متر YAML)
while IFS= read -r f; do
  if ! head -1 "$f" | grep -q '^---$'; then
    die "فایل $f با --- شروع نمی‌شود."
  fi
done < <(find ./.claude/skills -name SKILL.md | sort)
ok "همه SKILL.mdها با --- شروع می‌شوند."

# =============================================================================
# مرحله ۶ — یادآوری CLAUDE.md ریشه
# =============================================================================
if [ ! -f "./CLAUDE.md" ]; then
  warn "فایل ./CLAUDE.md وجود ندارد. باید MASTER-PROMPT-CLAUDE-CODE.md را به CLAUDE.md کپی کنید."
else
  ok "CLAUDE.md در ریشه موجود است."
fi

# =============================================================================
# پایان — نمایش درخت .claude و گام بعدی
# =============================================================================
say "درخت نهایی .claude:"
find ./.claude -maxdepth 2 -type d | sort
ok "نصب کامل شد. گام بعدی: پرامپت شروع (BOOTSTRAP-KICKOFF.md) را از ریشه پروژه به Claude بدهید."
