[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$output = Join-Path $PSScriptRoot 'bin'
New-Item -ItemType Directory -Force -Path $output | Out-Null

$zip = Join-Path $output 'Issue7ChangeSetProbe.zip'
pac solution pack --folder (Join-Path $PSScriptRoot 'src') --zipfile $zip --packagetype Unmanaged
if ($LASTEXITCODE -ne 0) {
    throw 'ChangeSet probe solution pack failed.'
}

Write-Output $zip
