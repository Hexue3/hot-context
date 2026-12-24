# 千千 8051 上下文热改（不重启引擎）— 2026-12-24
$ErrorActionPreference = 'Stop'
$base = 'http://127.0.0.1:8051'

function Get-Ctx {
    try { return [int](Invoke-RestMethod "$base/health" -TimeoutSec 3).context } catch { return $null }
}

Write-Host ''
Write-Host '  ==============================================' -ForegroundColor Cyan
Write-Host '    8051 上下文切换（热改，不重启引擎）' -ForegroundColor Cyan
Write-Host '  ==============================================' -ForegroundColor Cyan

$cur = Get-Ctx
if ($null -eq $cur) {
    Write-Host '  8051 没有响应 — 服务没起来？' -ForegroundColor Red
    Read-Host '  按回车退出' | Out-Null
    exit 1
}
Write-Host ("  当前上下文: {0} tokens ({1}K)" -f $cur, [int]($cur / 1024))
Write-Host ''
Write-Host '   [1] 262144  (256K，省内存)'
Write-Host '   [2] 524288  (512K)'
Write-Host '   [3] 1048576 (1M；32G 内存主机一般装不下，会提示失败)'
Write-Host '   [4] 手动输入 tokens'
Write-Host '   [0] 退出'
Write-Host ''

$sel = Read-Host '  请选择'
$t = $null
switch ($sel) {
    '0' { exit 0 }
    '1' { $t = 262144 }
    '2' { $t = 524288 }
    '3' { $t = 1048576 }
    '4' {
        $raw = Read-Host '  输入 tokens（如 262144）'
        if ($raw -notmatch '^\d+$') {
            Write-Host '  不是数字' -ForegroundColor Red
            Read-Host '  按回车退出' | Out-Null
            exit 1
        }
        $t = [int]$raw
    }
    default { exit 0 }
}

if ($t -eq $cur) {
    Write-Host ("  已经是 {0} 了，不用改" -f $cur) -ForegroundColor Yellow
    Read-Host '  按回车退出' | Out-Null
    exit 0
}

Write-Host ''
Write-Host ("  正在切到 {0} ..." -f $t)
try {
    $r = Invoke-RestMethod -Method Post -Uri "$base/v1/context" -ContentType 'application/json' `
        -Body (@{ tokens = $t } | ConvertTo-Json) -TimeoutSec 600
    if ($r.changed) {
        Write-Host ("  成功: {0} -> {1}  （{2} 秒，没重启引擎）" -f $r.was, $r.context, $r.seconds) -ForegroundColor Green
    } else {
        Write-Host ("  没变: 已是 {0}" -f $r.context) -ForegroundColor Yellow
    }
    Write-Host ("  /health 现在显示 context = {0}" -f (Get-Ctx))
    Write-Host ''
    Write-Host '  提醒: harness 的 contextWindow 也要改成同一个数（DSH: cordis.patch.yml）' -ForegroundColor DarkGray
} catch {
    $msg = $null
    try { $msg = ($_.ErrorDetails.Message | ConvertFrom-Json).error.message } catch { }
    if (-not $msg) { $msg = $_.Exception.Message }
    Write-Host ("  失败: {0}" -f $msg) -ForegroundColor Red
    Write-Host '  （请求进行中会 409；内存装不下会 400；引擎会保持原来的上下文）' -ForegroundColor DarkGray
}
Write-Host ''
Read-Host '  按回车退出' | Out-Null
