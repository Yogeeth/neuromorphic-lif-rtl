param(
    [string]$VivadoBin = "C:\AMDDesignTools\2025.2\Vivado\bin"
)

$ErrorActionPreference = "Stop"
$RepoRoot   = Split-Path -Parent $PSScriptRoot
$BuildDir   = Join-Path $RepoRoot "build\vivado_impl"
$ReportsDir = Join-Path $RepoRoot "reports"

New-Item -ItemType Directory -Force -Path $BuildDir   | Out-Null
New-Item -ItemType Directory -Force -Path $ReportsDir | Out-Null

Copy-Item "$RepoRoot\rtl-on-pynq-z2\weight_*.mem" $BuildDir -Force
Copy-Item "$RepoRoot\rtl-on-pynq-z2\testbench\vectors\*.mem" $BuildDir -Force

Push-Location $BuildDir
try {
    Write-Host "=== 1. Capturing XSim SAIF Switching Activity (PYNQ Layer + Systolic 784) ===" -ForegroundColor Cyan
    & "$VivadoBin\xvlog.bat" --sv -work pynq_lib `
        "$RepoRoot\rtl-on-pynq-z2\001accumulator.sv" `
        "$RepoRoot\rtl-on-pynq-z2\002lif.sv" `
        "$RepoRoot\rtl-on-pynq-z2\000Layer.sv" `
        "$RepoRoot\rtl-on-pynq-z2\testbench\tb_layer.sv"
    if ($LASTEXITCODE -ne 0) { throw "xvlog pynq_lib failed" }

    & "$VivadoBin\xelab.bat" -debug all pynq_lib.tb_layer -s sim_layer_saif
    if ($LASTEXITCODE -ne 0) { throw "xelab sim_layer_saif failed" }

@"
open_saif layer_activity.saif
log_saif [get_objects -r /tb_layer/dut/*]
run all
close_saif
exit
"@ | Set-Content -Path (Join-Path $BuildDir "saif_layer.tcl") -Encoding ASCII

    & "$VivadoBin\xsim.bat" sim_layer_saif -tclbatch saif_layer.tcl
    if ($LASTEXITCODE -ne 0) { throw "xsim saif_layer failed" }

@'
`timescale 1ns / 1ps
module tb_network_saif;
    tb_network #(.NUM_INPUTS(784), .NUM_NEURONS(10)) u_tb();
endmodule
module tb_network_256_saif;
    tb_network #(.NUM_INPUTS(256), .NUM_NEURONS(10)) u_tb();
endmodule
'@ | Set-Content -Path (Join-Path $BuildDir "tb_network_saif.sv") -Encoding ASCII

    & "$VivadoBin\xvlog.bat" --sv -work syst_lib `
        "$RepoRoot\rtl-systollic-array\design\xor_shift_rng.sv" `
        "$RepoRoot\rtl-systollic-array\design\synaptic_ram.sv" `
        "$RepoRoot\rtl-systollic-array\design\lif_neuron.sv" `
        "$RepoRoot\rtl-systollic-array\design\snn_core.sv" `
        "$RepoRoot\rtl-systollic-array\design\network_top.sv" `
        "$RepoRoot\rtl-systollic-array\testbench\tb_network.sv" `
        (Join-Path $BuildDir "tb_network_saif.sv")
    if ($LASTEXITCODE -ne 0) { throw "xvlog syst_lib failed" }

    & "$VivadoBin\xelab.bat" -debug all syst_lib.tb_network_saif -s sim_syst_saif
    if ($LASTEXITCODE -ne 0) { throw "xelab sim_syst_saif failed" }

@"
open_saif systolic_activity.saif
log_saif [get_objects -r /tb_network_saif/u_tb/dut/*]
run all
close_saif
exit
"@ | Set-Content -Path (Join-Path $BuildDir "saif_syst.tcl") -Encoding ASCII

    & "$VivadoBin\xsim.bat" sim_syst_saif -tclbatch saif_syst.tcl
    if ($LASTEXITCODE -ne 0) { throw "xsim saif_syst failed" }

    & "$VivadoBin\xelab.bat" -debug all syst_lib.tb_network_256_saif -s sim_syst256_saif
    if ($LASTEXITCODE -ne 0) { throw "xelab sim_syst256_saif failed" }

@"
open_saif systolic_256_activity.saif
log_saif [get_objects -r /tb_network_256_saif/u_tb/dut/*]
run all
close_saif
exit
"@ | Set-Content -Path (Join-Path $BuildDir "saif_syst_256.tcl") -Encoding ASCII

    & "$VivadoBin\xsim.bat" sim_syst256_saif -tclbatch saif_syst_256.tcl
    if ($LASTEXITCODE -ne 0) { throw "xsim saif_syst_256 failed" }

    Write-Host "`n=== 2. Running Vivado Synthesis, Place & Route, Timing, and SAIF Power ===" -ForegroundColor Cyan
    & "$VivadoBin\vivado.bat" -mode batch -nojournal -log (Join-Path $BuildDir "vivado_impl.log") `
        -source "$RepoRoot\scripts\build_vivado.tcl" -tclargs $RepoRoot $BuildDir $ReportsDir
    if ($LASTEXITCODE -ne 0) { throw "vivado build failed" }

    Write-Host "`n[VIVADO REPORTS GENERATED SUCCESSFULLY] -> $ReportsDir" -ForegroundColor Green
}
finally {
    Pop-Location
}
