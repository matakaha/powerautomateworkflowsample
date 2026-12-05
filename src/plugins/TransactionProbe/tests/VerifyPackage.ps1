$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$source = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) "transaction-probe-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $testRoot | Out-Null

try {
    foreach ($file in @('TransactionProbePlugin.csproj', 'TransactionProbePlugin.cs', 'PluginBase.cs')) {
        Copy-Item -LiteralPath (Join-Path $source $file) -Destination $testRoot
    }

    $project = Join-Path $testRoot 'TransactionProbePlugin.csproj'
    $package = Join-Path $testRoot 'bin\Debug\wfprobe_TransactionProbePlugin.1.0.0.nupkg'
    $assembly = Join-Path $testRoot 'bin\Debug\net462\TransactionProbePlugin.dll'

    function Assert-PackageMatchesAssembly {
        $zip = [IO.Compression.ZipFile]::OpenRead($package)
        try {
            $entries = @($zip.Entries | Where-Object { $_.FullName -eq 'lib/net462/TransactionProbePlugin.dll' })
            if ($entries.Count -ne 1) {
                throw 'Expected exactly one plugin DLL in the package.'
            }
            $stream = $entries[0].Open()
            try {
                $sha256 = [Security.Cryptography.SHA256]::Create()
                try {
                    $packageHash = [BitConverter]::ToString($sha256.ComputeHash($stream)).Replace('-', '')
                }
                finally {
                    $sha256.Dispose()
                }
            }
            finally {
                $stream.Dispose()
            }
        }
        finally {
            $zip.Dispose()
        }

        $assemblyHash = (Get-FileHash -LiteralPath $assembly -Algorithm SHA256).Hash
        if ($packageHash -ne $assemblyHash) {
            throw 'The packaged DLL does not match the built DLL.'
        }
        return $assemblyHash
    }

    & dotnet build $project
    if ($LASTEXITCODE -ne 0) { throw 'Initial build failed.' }
    $initialHash = Assert-PackageMatchesAssembly

    $pluginFile = Join-Path $testRoot 'TransactionProbePlugin.cs'
    $text = [IO.File]::ReadAllText($pluginFile)
    $original = 'Intentional transaction probe failure after the history creation.'
    if (-not $text.Contains($original)) { throw 'Test input was not found.' }
    Start-Sleep -Seconds 2
    [IO.File]::WriteAllText($pluginFile, $text.Replace($original, "$original Regression test."))

    & dotnet build $project --no-restore
    if ($LASTEXITCODE -ne 0) { throw 'Incremental build failed.' }
    $updatedHash = Assert-PackageMatchesAssembly
    if ($updatedHash -eq $initialHash) {
        throw 'The test source change did not alter the DLL.'
    }
    Write-Output 'Package matches the changed DLL after an incremental build.'
}
finally {
    $resolvedTestRoot = (Resolve-Path -LiteralPath $testRoot).Path
    Remove-Item -LiteralPath $resolvedTestRoot -Recurse
}
