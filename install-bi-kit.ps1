# =============================================================================
# نصب کیت BI (نسخه ویندوز — PowerShell)
# استفاده:  .\install-bi-kit.ps1 [-Root "C:\path\to\project"]
# منبع: پوشه .\bi-claude-starter یا فایل .\bi-claude-starter.zip در ریشه پروژه
# =============================================================================
param([string]$Root = (Get-Location).Path)

$ErrorActionPreference = "Stop"

function Say-Step { param($m) Write-Host "[نصب] $m" -ForegroundColor Cyan }
function Say-Ok   { param($m) Write-Host "[تأیید] $m" -ForegroundColor Green }
function Say-Warn { param($m) Write-Host "[هشدار] $m" -ForegroundColor Yellow }
function Die      { param($m) Write-Host "[خطا] $m" -ForegroundColor Red; exit 1 }

Set-Location $Root
$Tmp = $null

try {
    # =========================================================================
    # مرحله ۱ — تشخیص منبع کیت
    # =========================================================================
    $Src = $null
    if (Test-Path ".\bi-claude-starter\.claude") {
        $Src = ".\bi-claude-starter"
        Say-Ok "منبع: پوشه .\bi-claude-starter"
    }
    elseif (Test-Path ".\bi-claude-starter.zip") {
        # استخراج zip به پوشه موقت
        $Tmp = Join-Path $env:TEMP ("bi-kit-" + [guid]::NewGuid().ToString("N"))
        Expand-Archive -Path ".\bi-claude-starter.zip" -DestinationPath $Tmp -Force
        $Candidate = Join-Path $Tmp "bi-claude-starter\.claude"
        if (-not (Test-Path $Candidate)) {
            Die "ساختار zip نامعتبر است: bi-claude-starter\.claude یافت نشد."
        }
        $Src = Join-Path $Tmp "bi-claude-starter"
        Say-Ok "منبع: فایل .\bi-claude-starter.zip"
    }
    else {
        Die "منبع کیت یافت نشد. فایل bi-claude-starter.zip یا پوشه bi-claude-starter را در ریشه پروژه قرار دهید."
    }

    # =========================================================================
    # مرحله ۲ — پشتیبان‌گیری از .claude موجود
    # =========================================================================
    $Stamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    if (Test-Path ".\.claude") {
        Copy-Item ".\.claude" ".\.claude.bak.$Stamp" -Recurse
        Say-Warn "پشتیبان ساخته شد: .\.claude.bak.$Stamp"
    }
    else {
        Say-Step "پوشه .claude موجود نبود؛ نیازی به پشتیبان نیست."
    }

    # =========================================================================
    # مرحله ۳ — نصب skills / commands / agents و settings.json
    # =========================================================================
    New-Item -ItemType Directory -Force -Path ".\.claude\skills", ".\.claude\commands", ".\.claude\agents" | Out-Null
    Copy-Item (Join-Path $Src ".claude\skills\*")   ".\.claude\skills"   -Recurse -Force
    Copy-Item (Join-Path $Src ".claude\commands\*") ".\.claude\commands" -Recurse -Force
    Copy-Item (Join-Path $Src ".claude\agents\*")   ".\.claude\agents"   -Recurse -Force
    Say-Ok "skills، commands و agents کپی شدند."

    # settings.json: اگر پروژه تنظیمات خودش را دارد، نسخه کیت را کنارش می‌گذاریم
    if (Test-Path ".\.claude\settings.json") {
        Copy-Item (Join-Path $Src ".claude\settings.json") ".\.claude\settings.kit.json" -Force
        Say-Warn "settings.json پروژه حفظ شد؛ نسخه کیت در .\.claude\settings.kit.json قرار گرفت."
    }
    else {
        Copy-Item (Join-Path $Src ".claude\settings.json") ".\.claude\settings.json"
        Say-Ok "settings.json کیت نصب شد."
    }

    # =========================================================================
    # مرحله ۴ — کپی مستندات مرجع
    # =========================================================================
    New-Item -ItemType Directory -Force -Path ".\docs\reference" | Out-Null
    if (Test-Path (Join-Path $Src "CLAUDE.md")) {
        Copy-Item (Join-Path $Src "CLAUDE.md") ".\docs\reference\kit-CLAUDE.md"
        Say-Ok "docs\reference\kit-CLAUDE.md کپی شد."
    } else { Say-Warn "CLAUDE.md در کیت یافت نشد." }

    if (Test-Path (Join-Path $Src "README.md")) {
        Copy-Item (Join-Path $Src "README.md") ".\docs\reference\kit-README.md"
        Say-Ok "docs\reference\kit-README.md کپی شد."
    } else { Say-Warn "README.md در کیت یافت نشد." }

    # =========================================================================
    # مرحله ۵ — راستی‌آزمایی نصب
    # =========================================================================
    $Nskills = @(Get-ChildItem ".\.claude\skills"   -Recurse -Filter "SKILL.md" -File).Count
    $Ncmds   = @(Get-ChildItem ".\.claude\commands" -Filter "*.md" -File).Count
    $Nagents = @(Get-ChildItem ".\.claude\agents"   -Filter "*.md" -File).Count
    Say-Step "شمارش: skills=$Nskills commands=$Ncmds agents=$Nagents"

    if ($Nskills -ne 8) { throw "شمار اسکیل‌ها ۸ نیست (=$Nskills)." }
    if ($Ncmds   -ne 4) { throw "شمار کامندها ۴ نیست (=$Ncmds)." }
    if ($Nagents -ne 4) { throw "شمار ایجنت‌ها ۴ نیست (=$Nagents)." }

    # هر SKILL.md باید با --- شروع شود
    foreach ($f in (Get-ChildItem ".\.claude\skills" -Recurse -Filter "SKILL.md" -File)) {
        if (-not (Get-Content $f.FullName -First 1) -match '^---\s*$') {
            throw "فایل $($f.FullName) با --- شروع نمی‌شود."
        }
    }
    Say-Ok "همه SKILL.mdها با --- شروع می‌شوند."

    # =========================================================================
    # مرحله ۶ — یادآوری CLAUDE.md ریشه
    # =========================================================================
    if (-not (Test-Path ".\CLAUDE.md")) {
        Say-Warn "فایل .\CLAUDE.md وجود ندارد. باید MASTER-PROMPT-CLAUDE-CODE.md را به CLAUDE.md کپی کنید."
    } else { Say-Ok "CLAUDE.md در ریشه موجود است." }

    # =========================================================================
    # پایان — نمایش درخت .claude و گام بعدی
    # =========================================================================
    Say-Step "درخت نهایی .claude:"
    Get-ChildItem ".\.claude" -Recurse -Directory |
        ForEach-Object { $_.FullName.Replace((Get-Location).Path + "\", "") } |
        Sort-Object
    Say-Ok "نصب کامل شد. گام بعدی: پرامپت شروع (BOOTSTRAP-KICKOFF.md) را از ریشه پروژه به Claude بدهید."
}
finally {
    # پاک‌سازی پوشه موقت
    if ($Tmp -and (Test-Path $Tmp)) { Remove-Item $Tmp -Recurse -Force }
}
