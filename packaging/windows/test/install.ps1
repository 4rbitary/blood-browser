# Offline install, replacement and corrupted asset checks against the actual release PE.
param([Parameter(Mandatory)][string]$Exe)
$ErrorActionPreference = 'Stop'
$installer = Join-Path $PSScriptRoot '..\..\..\install.ps1'
$root = Join-Path $env:TEMP ([guid]::NewGuid().ToString('N'))
$dest = Join-Path $root 'Windows & npm'
$bin = Join-Path $dest 'blood-browser.exe'
$asset = 'blood-browser-windows-x64.exe'
$expected = (Get-FileHash -LiteralPath $Exe).Hash
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    Copy-Item -LiteralPath $Exe -Destination (Join-Path $root $asset)
    Set-Content -LiteralPath (Join-Path $root 'NOTICES.txt') -Value 'Test notices'
    $sums = foreach ($file in @($asset, 'NOTICES.txt')) {
        $hash = (Get-FileHash -LiteralPath (Join-Path $root $file)).Hash.ToLowerInvariant()
        "$hash  $file"
    }
    $sums | Set-Content -LiteralPath (Join-Path $root 'SHA256SUMS')
    # -Version downloads that release, and only installs the version it asked for.
    $downloads = [Collections.Generic.List[string]]::new()
    function Invoke-WebRequest([switch]$UseBasicParsing, $Uri, $OutFile) {
        $downloads.Add($Uri)
        Copy-Item -LiteralPath (Join-Path $root (Split-Path -Leaf $Uri)) -Destination $OutFile
    }
    $releases = 'https://github.com/context-dot-dev/blood-browser/releases'
    $tag = "$(& $Exe version)" -replace '^blood-browser ', 'v'
    foreach ($case in @(@{ Options = @{}; From = "$releases/latest/download" }, @{ Options = @{ Version = $tag }; From = "$releases/download/$tag" })) {
        $downloads.Clear()
        $options = $case.Options
        & $installer -InstallDir $dest @options
        $wanted = @('SHA256SUMS', $asset, 'NOTICES.txt' | ForEach-Object { "$($case.From)/$_" })
        if ("$downloads" -ne "$wanted") { throw "Downloaded $downloads, not $wanted" }
    }
    # A syntactically valid but unavailable release is fetched, then rejected without replacing the old installation.
    $downloads.Clear()
    $failure = ''
    try { & $installer -InstallDir $dest -Version 'v0.0.0' } catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*not v0.0.0*') { throw "-Version v0.0.0 gave '$failure'" }
    if ($downloads.Count -ne 3) { throw "-Version v0.0.0 downloaded $downloads" }
    if ((Get-FileHash -LiteralPath $bin).Hash -ne $expected) { throw 'A refused version damaged the old installation' }
    # Malformed tags fail before any download. Construct the Arabic digits to keep this script Windows PowerShell 5.1-safe when BOM-less.
    $nonAsciiTag = 'v' + [string][char]0x0661 + '.' + [string][char]0x0660 + '.' + [string][char]0x0660
    foreach ($case in @(
        @{ Version = ''; Error = '*release tag*' }
        @{ Version = 'V1.0.0'; Error = '*release tag*' }
        @{ Version = "v1.0.0`n"; Error = '*release tag*' }
        @{ Version = $nonAsciiTag; Error = '*release tag*' }
        @{ Version = '../v1.0.0'; Error = '*release tag*' }
    )) {
        $downloads.Clear()
        $failure = ''
        try { & $installer -InstallDir $dest -Version $case.Version } catch { $failure = $_.Exception.Message }
        if ($failure -notlike $case.Error) { throw "-Version $($case.Version) gave '$failure'" }
        if ($downloads.Count -ne 0) { throw "Refused -Version $($case.Version) downloaded $downloads" }
        if ((Get-FileHash -LiteralPath $bin).Hash -ne $expected) { throw 'A refused version damaged the old installation' }
    }
    Remove-Item -LiteralPath Function:\Invoke-WebRequest
    & $installer -InstallDir $dest -FromDirectory $root
    # An empty HKEY_CURRENT_USER for this process, so that the real PATH is never touched.
    Add-Type -Namespace BloodTest -Name Registry -MemberDefinition '[DllImport("advapi32.dll")] public static extern int RegOverridePredefKey(IntPtr key, IntPtr replacement);'
    $hkcu = [IntPtr]::new([int]-2147483647)
    $hiveName = "Software\blood-browser-test-$([guid]::NewGuid().ToString('N'))"
    $hive = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hiveName)
    $sessionPath = $env:Path
    try {
        $environment = $hive.CreateSubKey('Environment')
        function Set-TestPath($value) { $environment.SetValue('Path', $value, 'ExpandString') }
        function Assert-TestPath($expected) {
            $found = $environment.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
            if ($found -ne $expected) { throw "PATH is '$found', not '$expected'" }
            if ($environment.GetValueKind('Path') -ne 'ExpandString') { throw 'PATH no longer expands variables' }
        }
        Set-TestPath 'only in the test'
        if ([BloodTest.Registry]::RegOverridePredefKey($hkcu, $hive.Handle.DangerousGetHandle()) -ne 0 -or
            [Environment]::GetEnvironmentVariable('Path', 'User') -ne 'only in the test') { throw 'Could not replace HKEY_CURRENT_USER' }

        # -AddToPath keeps the variables in other entries, and adds its own only once.
        $folder = [IO.Path]::GetFullPath($dest)
        Set-TestPath '%USERPROFILE%\bin;C:\Other'
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath "%USERPROFILE%\bin;C:\Other;$folder"
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath "%USERPROFILE%\bin;C:\Other;$folder"
        # Its own entry may use a variable too.
        $env:BLOOD_BROWSER_TEST = Split-Path $folder
        Set-TestPath '%BLOOD_BROWSER_TEST%\Windows & npm'
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath '%BLOOD_BROWSER_TEST%\Windows & npm'
        # A trailing backslash on a variable-based path is still the same directory.
        Set-TestPath '%BLOOD_BROWSER_TEST%\Windows & npm\'
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath '%BLOOD_BROWSER_TEST%\Windows & npm\'
        # An empty REG_SZ is distinct from an absent value: preserve its type.
        $environment.SetValue('Path', '', 'String')
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        $found = $environment.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
        if ($found -ne $folder -or $environment.GetValueKind('Path') -ne 'String') { throw 'Empty REG_SZ PATH did not retain its type' }
        # A trailing separator remains present and does not prevent duplicate detection.
        Set-TestPath "%USERPROFILE%\bin;$folder;"
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath "%USERPROFILE%\bin;$folder;"
        # An account may have no PATH of its own.
        $environment.DeleteValue('Path')
        & $installer -InstallDir $dest -FromDirectory $root -AddToPath
        Assert-TestPath $folder
    } finally {
        [BloodTest.Registry]::RegOverridePredefKey($hkcu, [IntPtr]::Zero) | Out-Null
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hiveName)
        $env:Path = $sessionPath
        $env:BLOOD_BROWSER_TEST = $null
    }
    & $installer -InstallDir $dest -FromDirectory $root
    if ((Get-FileHash -LiteralPath $bin).Hash -ne $expected) { throw 'Wrong installed binary' }
    Set-Content -LiteralPath (Join-Path $root $asset) -Value 'corrupt'
    try {
        & $installer -InstallDir $dest -FromDirectory $root
        throw 'Installed an unverified executable'
    } catch {
        if ($_.Exception.Message -notlike 'SHA-256 mismatch*') { throw }
    }
    if ((Get-FileHash -LiteralPath $bin).Hash -ne $expected) { throw 'Update damaged the old installation' }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
