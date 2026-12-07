param(
    [string]$VivadoBin = "C:\AMDDesignTools\2025.2\Vivado\bin"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$BuildDir = Join-Path $RepoRoot "build\sim_xsim"

Write-Host "=== 1. Verifying Weight & Vector Sync ===" -ForegroundColor Cyan
$PythonExe = (Get-Command python -ErrorAction SilentlyContinue).Source
if (-not $PythonExe -or $PythonExe -match "WindowsApps\\python\.exe$") {
    $FallbackPy = "$env:LOCALAPPDATA\Python\pythoncore-3.15-64\python.exe"
    if (Test-Path $FallbackPy) { $PythonExe = $FallbackPy }
}
& $PythonExe "$RepoRoot\scripts\export_weights.py" --verify-only
if ($LASTEXITCODE -ne 0) { throw "Weight verification failed" }

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
Copy-Item "$RepoRoot\rtl-on-pynq-z2\weight_*.mem" $BuildDir -Force
Copy-Item "$RepoRoot\rtl-on-pynq-z2\testbench\vectors\*.mem" $BuildDir -Force

Push-Location $BuildDir
try {
    Write-Host "`n=== 2. Compiling All RTL & Testbenches (Vivado xvlog) ===" -ForegroundColor Cyan
    & "$VivadoBin\xvlog.bat" --sv -work pynq_lib `
        "$RepoRoot\rtl-on-pynq-z2\001accumulator.sv" `
        "$RepoRoot\rtl-on-pynq-z2\002lif.sv" `
        "$RepoRoot\rtl-on-pynq-z2\000Layer.sv" `
        "$RepoRoot\rtl-on-pynq-z2\testbench\tb_layer.sv"
    if ($LASTEXITCODE -ne 0) { throw "xvlog pynq_lib failed" }

    & "$VivadoBin\xvlog.bat" --sv -work syst_lib `
        "$RepoRoot\rtl-systollic-array\design\xor_shift_rng.sv" `
        "$RepoRoot\rtl-systollic-array\design\synaptic_ram.sv" `
        "$RepoRoot\rtl-systollic-array\design\lif_neuron.sv" `
        "$RepoRoot\rtl-systollic-array\design\snn_core.sv" `
        "$RepoRoot\rtl-systollic-array\design\snn_top.sv" `
        "$RepoRoot\rtl-systollic-array\design\network_top.sv" `
        "$RepoRoot\rtl-systollic-array\testbench\tb_snn_core.sv" `
        "$RepoRoot\rtl-systollic-array\testbench\tb_snn_top.sv" `
        "$RepoRoot\rtl-systollic-array\testbench\tb_network.sv"
    if ($LASTEXITCODE -ne 0) { throw "xvlog syst_lib failed" }

    $suites = @(
        @{ Lib="pynq_lib"; Top="tb_layer";    Snap="sim_layer" },
        @{ Lib="syst_lib"; Top="tb_snn_core"; Snap="sim_core"  },
        @{ Lib="syst_lib"; Top="tb_snn_top";  Snap="sim_top"   },
        @{ Lib="syst_lib"; Top="tb_network";  Snap="sim_net"   }
    )

    foreach ($s in $suites) {
        Write-Host "`n=== Running $($s.Top) ===" -ForegroundColor Green
        & "$VivadoBin\xelab.bat" "$($s.Lib).$($s.Top)" -s $s.Snap
        if ($LASTEXITCODE -ne 0) { throw "xelab $($s.Top) failed" }
        & "$VivadoBin\xsim.bat" $s.Snap -runall
        if ($LASTEXITCODE -ne 0) { throw "xsim $($s.Top) failed" }
    }

    Write-Host "`n[ALL TESTS PASSED] Both PYNQ AXI-Stream Layer and 1D Systolic Array passed self-checking XSim regression!" -ForegroundColor Green
}
finally {
    Pop-Location
}
