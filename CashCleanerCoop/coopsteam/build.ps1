# Builds coopsteam.exe with the C# compiler of .NET Framework 4 (part of Windows): 64-bit, to load steam_api64.dll;
# a windowed program, so that the game starting it shows no console (dump/lobby print only when started from one).
$csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /nologo /optimize+ /platform:x64 /target:winexe "/out:$PSScriptRoot\coopsteam.exe" "$PSScriptRoot\coopsteam.cs"
if ($LASTEXITCODE -eq 0) { "built $PSScriptRoot\coopsteam.exe" }
