# hostmon.ps1 - logs what Windows is doing while fullcheck.sh runs in the VM, so any slow result
# can be matched to Windows activity at that minute. Run it in a second ADMIN PowerShell right
# before starting fullcheck.sh. It stops by itself after -Minutes (default 100); Ctrl+C stops it
# early and the file keeps everything logged so far.
#   powershell -NoProfile -ExecutionPolicy Bypass -File "E:\things from d\OS\OS Project\pilot-results\hostmon.ps1"
# Columns: UTC time, whole-machine busy %, vmware-vmx and everything else in % of one logical CPU,
# the three busiest other processes, and the vmware-vmx affinity (21845 = pinned).
param([double]$Minutes = 100, [int]$Every = 15)

$OutDir = $PSScriptRoot
if (-not $OutDir) { $OutDir = (Get-Location).Path }
$OutFile = Join-Path $OutDir ('hostmon-' + (Get-Date -Format 'yyyyMMdd-HHmm') + '.csv')
$inv = [Globalization.CultureInfo]::InvariantCulture

# >>> platform calls (the test harness replaces this block with stubs)
function Get-Cim([string]$Class) { Get-CimInstance -ClassName $Class -ErrorAction Stop }
function Get-ProcCpuRaw { @(Get-Cim 'Win32_PerfRawData_PerfProc_Process' | Select-Object Name, IDProcess, PercentProcessorTime, Timestamp_Sys100NS) }
function Get-VmxAffinity {
    $p = @(Get-Process -Name 'vmware-vmx' -ErrorAction SilentlyContinue)
    if ($p.Count -ge 1) { [int64]$p[0].ProcessorAffinity } else { -1 }
}
# <<< platform calls

function Get-CpuDeltas($a, $b) {   # % of one logical CPU per process between two raw snapshots
    $idx = @{}
    foreach ($x in $a) { $idx[('{0}|{1}' -f $x.IDProcess, $x.Name)] = $x }
    $rows = @()
    foreach ($y in $b) {
        if ($y.Name -eq '_Total' -or $y.Name -eq 'Idle') { continue }
        $x = $idx[('{0}|{1}' -f $y.IDProcess, $y.Name)]
        if (-not $x) { continue }
        $dt = [double]$y.Timestamp_Sys100NS - [double]$x.Timestamp_Sys100NS
        if ($dt -le 0) { continue }
        $pct = 100.0 * ([double]$y.PercentProcessorTime - [double]$x.PercentProcessorTime) / $dt
        $rows += [pscustomobject]@{ Name = ($y.Name -replace '#\d+$', ''); ProcId = [int]$y.IDProcess; Pct = $pct }
    }
    $rows
}

$ncpu = 16
try { $n = [int](@(Get-Cim 'Win32_ComputerSystem')[0].NumberOfLogicalProcessors); if ($n -gt 0) { $ncpu = $n } } catch { }
'utc_time,machine_busy_pct,vmx_pct_one_cpu,others_pct_one_cpu,top1,top1_pct,top2,top2_pct,top3,top3_pct,vmx_affinity' | Set-Content -LiteralPath $OutFile -Encoding ASCII
$end = (Get-Date).AddMinutes($Minutes)
Write-Host ('hostmon: one line every {0} s into {1} until {2:HH:mm}. Leave this window open; Ctrl+C stops it early.' -f $Every, $OutFile, $end)
$prev = Get-ProcCpuRaw
while ((Get-Date) -lt $end) {
    Start-Sleep -Seconds $Every
    $cur = Get-ProcCpuRaw
    $rows = @(Get-CpuDeltas $prev $cur)
    $prev = $cur
    $vmx = ($rows | Where-Object { $_.Name -eq 'vmware-vmx' } | Measure-Object -Property Pct -Sum).Sum
    if ($null -eq $vmx) { $vmx = 0 }
    $oth = @($rows | Where-Object { $_.Name -ne 'vmware-vmx' })
    $othSum = ($oth | Measure-Object -Property Pct -Sum).Sum
    if ($null -eq $othSum) { $othSum = 0 }
    $busy = ([double]$vmx + [double]$othSum) / $ncpu
    $top = @($oth | Sort-Object Pct -Descending | Select-Object -First 3)
    $cells = @([datetime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss', $inv), $busy.ToString('F2', $inv), ([double]$vmx).ToString('F1', $inv), ([double]$othSum).ToString('F1', $inv))
    for ($i = 0; $i -lt 3; $i++) {
        if ($i -lt $top.Count) { $cells += ($top[$i].Name -replace ',', ' '); $cells += ([double]$top[$i].Pct).ToString('F1', $inv) }
        else { $cells += ''; $cells += '' }
    }
    $cells += [string](Get-VmxAffinity)
    $line = $cells -join ','
    Add-Content -LiteralPath $OutFile -Value $line -Encoding ASCII
    Write-Host $line
}
Write-Host ('hostmon finished: ' + $OutFile)
