<#
.SYNOPSIS
  Windows 上编译 Qwen4 (PolyStrata) 引擎，任意 CUDA 架构：30 系 sm_86 / 40 系 sm_89 / 50 系 sm_120。

.DESCRIPTION
  上游 appergb/Qwen4-8G-Turbo 的自动编译只在 Linux + 40 系 (deploy/linux/build-engine.sh, sm_89)。
  这个脚本是同一套流程的 Windows 版，架构自动探测（或 -Arch 指定）：
    1. 源码树：git clone PolyStrata @ 5d1dc8a0，依次打本仓库的 3 个补丁
       qwen4-sm89.patch -> local-sm120-msvc-fix.patch -> hot-context.patch
    2. cmake -G Ninja 配置，-DCMAKE_CUDA_ARCHITECTURES=<arch>-real，编译 target strata-poly
    3. 产物复制成 lowbit\poly\qwen4-sm<arch>.exe，打印 sha256

  需要（一次性装好）：VS 2022 Build Tools（C++ 桌面生成工具 / MSVC 14.3x+）、CUDA Toolkit 12.8（nvcc）、
  CMake >= 3.24、Ninja、git。

  用法（仓库根目录）：
    powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1              # 自动探测架构
    powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 86    # 30 系
    powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 89    # 40 系
    powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 120   # 50 系
    powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Source D:\PolyStrata -BuildDir D:\build-sm86
#>
[CmdletBinding()]
param(
    [string]$Arch = '',        # '' = 从 nvidia-smi compute_cap 自动探测；也可写 86 / 8.6 / sm_86
    [string]$Source = '',      # PolyStrata 源码目录（默认 <仓库>\PolyStrata；没有就 clone + 打补丁）
    [string]$BuildDir = '',    # 构建目录（默认 <仓库>\build-sm<arch>）
    [int]$Jobs = 0,            # 并行数（默认 = CPU 核数）
    [string]$CudaPath = '',    # CUDA Toolkit（默认 %CUDA_PATH%，否则找 v12.8）
    [switch]$ConfigureOnly     # 只跑 cmake 配置，不编译（冒烟测试）
)

$ErrorActionPreference = 'Stop'
$Repo = Split-Path -Parent $PSScriptRoot
$UpstreamRepo = 'https://github.com/simplexai-labs/PolyStrata'
$UpstreamRev = '5d1dc8a09b4fb8dacd18886c2c6e1a72d9dd0c30'
$Patches = @('qwen4-sm89.patch', 'local-sm120-msvc-fix.patch', 'hot-context.patch')

function Fail([string]$msg) { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

function Get-ArchNumber([string]$spec) {
    $a = $spec.Trim()
    if (-not $a) {
        $cap = & nvidia-smi --query-gpu=compute_cap --format=csv,noheader,nounits 2>$null | Select-Object -First 1
        if (-not $cap) { Fail "-Arch 没给，而且 nvidia-smi 读不到算力（显卡驱动？）。手动指定：-Arch 86 (30系) / 89 (40系) / 120 (50系)" }
        $a = ([string]$cap).Trim()
        Write-Host "== 自动探测到 compute_cap = $a"
    }
    $a = $a -replace '^(sm_|compute_)', ''
    if ($a -match '^\d+\.\d+$') { $a = $a -replace '\.', '' }
    if ($a -notmatch '^\d{2,3}$') { Fail "看不懂的 -Arch '$spec'：写 86 / 89 / 120（或 8.6 / 8.9 / 12.0）" }
    $n = [int]$a
    if ($n -lt 60) { Fail "CUDA 架构 sm_$n 太老，PolyStrata 最低 sm_60" }
    return $n
}

function Find-VsVars {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null | Select-Object -First 1
        if ($vs) {
            $bat = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
            if (Test-Path $bat) { return $bat }
        }
    }
    foreach ($p in @(
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat'),
        (Join-Path $env:ProgramFiles 'Microsoft Visual Studio\2022\Professional\VC\Auxiliary\Build\vcvars64.bat')
    )) { if (Test-Path $p) { return $p } }
    Fail "找不到 vcvars64.bat：装一个 VS 2022 Build Tools（勾 '使用 C++ 的桌面生成工具'）"
}

function Find-Cuda([string]$want) {
    $cands = @()
    if ($want) { $cands += $want }
    if ($env:CUDA_PATH) { $cands += $env:CUDA_PATH }
    $root = 'C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA'
    if (Test-Path $root) {
        $cands += (Get-ChildItem $root -Directory | Sort-Object Name -Descending | ForEach-Object { $_.FullName })
    }
    foreach ($c in $cands) { if (Test-Path (Join-Path $c 'bin\nvcc.exe')) { return $c } }
    Fail "找不到 CUDA Toolkit（nvcc.exe）：装 CUDA 12.8，或用 -CudaPath 指定"
}

function Import-VsEnv([string]$vcvars) {
    Write-Host "== 载入 MSVC 环境: $vcvars"
    $lines = & cmd.exe /c "call `"$vcvars`" >nul 2>&1 && set"
    if ($LASTEXITCODE -ne 0) { Fail "vcvars64.bat 执行失败：$vcvars" }
    foreach ($line in $lines) {
        if ($line -match '^([^=]+)=(.*)$') { Set-Item -Path ("Env:" + $Matches[1]) -Value $Matches[2] }
    }
}

function Test-Patched([string]$dir) {
    if (-not (Test-Path (Join-Path $dir 'engine\src\poly\prefill_prof.hpp'))) { return $false }
    return [bool](Select-String -Path (Join-Path $dir 'engine\src\poly\qwen4.hpp') -Pattern 'resize_context' -Quiet)
}

function Apply-Patches([string]$dir) {
    foreach ($name in $Patches) {
        $p = Join-Path $PSScriptRoot $name
        if (-not (Test-Path $p)) { Fail "缺补丁：$p" }
        & git -C $dir -c core.autocrlf=false apply --check $p
        if ($LASTEXITCODE -ne 0) { Fail "补丁打不上：$name（源码必须是 PolyStrata $($UpstreamRev.Substring(0,8)) 且行尾 LF；checkout 时 core.autocrlf 要设 false）" }
        & git -C $dir -c core.autocrlf=false apply $p
        if ($LASTEXITCODE -ne 0) { Fail "补丁应用失败：$name" }
        Write-Host "   applied $name"
    }
}

$arch = Get-ArchNumber $Arch
$engineName = "qwen4-sm$arch"
Write-Host "== CUDA 架构 sm_$arch -> $engineName.exe"

if (-not $Source) { $Source = Join-Path $Repo 'PolyStrata' }
$Source = [IO.Path]::GetFullPath($Source)
if (-not $BuildDir) { $BuildDir = Join-Path $Repo "build-sm$arch" }
$BuildDir = [IO.Path]::GetFullPath($BuildDir)
if ($Jobs -le 0) { $Jobs = [Environment]::ProcessorCount }

# ---- 1) 源码树 ----
if (Test-Patched $Source) {
    Write-Host "== 源码树已就绪（补丁已打）: $Source"
} elseif (Test-Path (Join-Path $Source 'engine\src\poly\prefill_prof.hpp')) {
    Write-Host "== 源码树在，但没打补丁 -> 打补丁: $Source"
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail "需要 git" }
    & git -C $Source config core.autocrlf false
    Apply-Patches $Source
} else {
    if (Test-Path $Source) { Fail "$Source 存在但不是 PolyStrata 树（没有 engine\src\poly\prefill_prof.hpp）：删掉它或换 -Source" }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail "需要 git 才能 clone $UpstreamRepo" }
    Write-Host "== git clone PolyStrata @ $($UpstreamRev.Substring(0,8)) -> $Source"
    & git -c core.autocrlf=false clone --quiet $UpstreamRepo $Source
    if ($LASTEXITCODE -ne 0) { Fail "git clone 失败" }
    & git -C $Source config core.autocrlf false
    & git -C $Source -c core.autocrlf=false checkout --quiet $UpstreamRev
    if ($LASTEXITCODE -ne 0) { Fail "git checkout $UpstreamRev 失败" }
    Apply-Patches $Source
}

# ---- 2) 工具链 ----
$vcvars = Find-VsVars
$cuda = Find-Cuda $CudaPath
Import-VsEnv $vcvars

$vsRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $vcvars))
$cmake = Join-Path $vsRoot 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
if (-not (Test-Path $cmake)) {
    $c = Get-Command cmake.exe -ErrorAction SilentlyContinue
    if ($c) { $cmake = $c.Source } else { Fail "找不到 cmake.exe：装 CMake >= 3.24（winget install Kitware.CMake）" }
}
$ninja = Join-Path $vsRoot 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe'
if (-not (Test-Path $ninja)) {
    $n = Get-Command ninja.exe -ErrorAction SilentlyContinue
    if ($n) { $ninja = $n.Source } else { Fail "找不到 ninja.exe：VS Build Tools 里带，或 winget install Ninja-build.Ninja" }
}

$env:CUDA_PATH = $cuda
$env:PATH = (Join-Path $cuda 'bin') + ';' + (Split-Path -Parent $ninja) + ';' + (Split-Path -Parent $cmake) + ';' + $env:PATH
Write-Host "== CUDA   : $cuda"
Write-Host "== cmake  : $cmake"
Write-Host "== ninja  : $ninja"

# ---- 3) 配置 + 编译 ----
Write-Host "== cmake configure -> $BuildDir"
& $cmake -G Ninja -S (Join-Path $Source 'engine') -B $BuildDir `
    -DCMAKE_BUILD_TYPE=Release -DSTRATA_ENABLE_CUDA=ON -DSTRATA_BUILD_TESTS=OFF `
    -DSTRATA_NATIVE_EXPERTS=ON -DSTRATA_PORTABLE=ON `
    "-DCMAKE_CUDA_ARCHITECTURES=$arch-real"
if ($LASTEXITCODE -ne 0) { Fail "cmake 配置失败" }

if ($ConfigureOnly) { Write-Host "== 配置通过（-ConfigureOnly：没编译）"; exit 0 }

Write-Host "== cmake --build strata-poly（并行 $Jobs）"
& $cmake --build $BuildDir --target strata-poly --parallel $Jobs
if ($LASTEXITCODE -ne 0) { Fail "编译失败" }

$built = Join-Path $BuildDir 'strata-poly.exe'
if (-not (Test-Path $built)) { Fail "编译结束但没找到 $built" }

$outDir = Join-Path $Repo 'lowbit\poly'
New-Item -ItemType Directory -Force $outDir | Out-Null
$outExe = Join-Path $outDir "$engineName.exe"
Copy-Item $built $outExe -Force
$sha = (Get-FileHash $outExe -Algorithm SHA256).Hash.ToLower()

Write-Host ""
Write-Host "== 完成: $outExe"
Write-Host "   target_arch = sm_$arch"
Write-Host "   sha256      = $sha"
Write-Host "   把它拷进 Qwen4 目录的 lowbit\poly\（同名替换），并让 native\build-info.json 的 target_arch = sm_$arch"
