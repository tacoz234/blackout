# Signs and publishes a release. Blackout only installs updates signed with this key.
#
#   release\sign.ps1 -Version 1.4.0      check, sign and publish the draft that CI made for tag v1.4.0
#   release\sign.ps1 -Backup D:\key.pfx  save a password-protected copy of the key (keep it offline)
#   release\sign.ps1 -Restore D:\key.pfx load that copy on a new PC
#   release\sign.ps1 -NewKey             create the key (once; refuses if one exists)
#
# The private key lives in this Windows account's certificate store. It must never be added to
# the repository or to GitHub: signing is what protects users if the GitHub account is taken over.
param([string]$Version, [string]$Backup, [string]$Restore, [switch]$NewKey)
$ErrorActionPreference = 'Stop'
$repo = 'tacoz234/blackout'
$root = Split-Path $PSScriptRoot
$publicKeyFile = Join-Path $PSScriptRoot 'public-key.txt'

function Get-PublicKey($cert) { [Convert]::ToBase64String($cert.PublicKey.EncodedKeyValue.RawData) }

function Get-SigningCert {
    if (-not (Test-Path $publicKeyFile)) { return $null }
    $public = (Get-Content $publicKeyFile -Raw).Trim()
    Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.HasPrivateKey -and (Get-PublicKey $_) -eq $public } | Select-Object -First 1
}

function Invoke-Native([scriptblock]$command, [string]$failure) {
    $output = & $command
    if ($LASTEXITCODE -ne 0) { throw $failure }
    $output
}

if ($NewKey) {
    if (Test-Path $publicKeyFile) { throw "A key already exists. Replacing it would stop installed copies from updating." }
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Blackout update signing' `
        -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 -KeyExportPolicy Exportable `
        -Provider 'Microsoft Software Key Storage Provider' -NotAfter (Get-Date).AddYears(30) -CertStoreLocation Cert:\CurrentUser\My
    [IO.File]::WriteAllText($publicKeyFile, (Get-PublicKey $cert) + "`n")
    Write-Host "Created the signing key. Its public half is in $publicKeyFile"
    Write-Host 'Make a backup now with -Backup: without the key, installed copies can never update again.'
    return
}

if ($Restore) {
    Import-PfxCertificate -FilePath $Restore -CertStoreLocation Cert:\CurrentUser\My -Exportable `
        -Password (Read-Host 'Backup password' -AsSecureString) | Out-Null
    if (-not (Get-SigningCert)) { throw "That backup doesn't contain the key in $publicKeyFile" }
    Write-Host 'Signing key restored.'
    return
}

$cert = Get-SigningCert
if (-not $cert) { throw 'The signing key is not on this PC. Restore it with -Restore.' }

if ($Backup) {
    $password = Read-Host 'Choose a backup password (store it in your password manager)' -AsSecureString
    $again = Read-Host 'Type it again' -AsSecureString
    $plain = (New-Object PSCredential 'x', $password).GetNetworkCredential().Password
    if ($plain -cne (New-Object PSCredential 'x', $again).GetNetworkCredential().Password) { throw "The passwords don't match." }
    if ($plain.Length -lt 12) { throw 'Use at least 12 characters.' }
    Export-PfxCertificate -Cert $cert -FilePath $Backup -Password $password -CryptoAlgorithmOption AES256_SHA256 -NoClobber | Out-Null
    Write-Host "Saved $Backup. Move it off this PC, e.g. to a USB drive."
    return
}

if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Usage: release\sign.ps1 -Version 1.4.0' }
$tag = "v$Version"
$public = (Get-Content $publicKeyFile -Raw).Trim()
foreach ($source in 'windows\Blackout.cs', 'macos\main.swift', 'linux\updater.py') {
    if (-not (Get-Content (Join-Path $root $source) -Raw).Contains($public)) { throw "$source has a different public key." }
}

$release = Invoke-Native { gh release view $tag --repo $repo --json isDraft } "No release found for $tag. Has CI finished?" | ConvertFrom-Json
if (-not $release.isDraft) { throw "$tag is already published." }
Invoke-Native { git -C $root fetch --quiet origin tag $tag } "Couldn't fetch $tag" | Out-Null
$commit = Invoke-Native { git -C $root rev-parse "$tag^{commit}" } "Couldn't read $tag"

$work = Join-Path ([IO.Path]::GetTempPath()) ('Blackout-sign-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $work | Out-Null
try {
    $names = "Blackout-$Version-linux.tar.gz", "Blackout-$Version-macos.dmg", "Blackout-$Version-windows-setup.exe", "Blackout-$Version-windows.zip"
    $lines = @("Blackout $Version")
    foreach ($name in $names) {
        Invoke-Native { gh release download $tag --repo $repo --dir $work --pattern $name } "$name is missing from the release" | Out-Null
        $file = Join-Path $work $name
        # Proves GitHub Actions built this exact file from the tagged commit, not that someone uploaded it.
        Invoke-Native { gh attestation verify $file --repo $repo --signer-workflow "$repo/.github/workflows/build.yml" --source-digest $commit } `
            "$name was not built by CI from $commit. Don't publish this release." | Out-Null
        $lines += (Get-FileHash $file -Algorithm SHA256).Hash.ToLower() + "  $name"
    }

    Write-Host "`nAll four files were built by CI from:"
    Invoke-Native { git -C $root log -1 --format='  %h  %an, %ad%n  %s' $commit } 'git log failed' | Write-Host
    if ((Read-Host "`nIs that the code you meant to release? Type $Version to sign and publish it") -ne $Version) { throw 'Cancelled. Nothing was changed.' }

    $manifest = Join-Path $work "Blackout-$Version-checksums.txt"
    $bytes = [Text.Encoding]::ASCII.GetBytes(($lines -join "`n") + "`n")
    [IO.File]::WriteAllBytes($manifest, $bytes)
    $sha256 = [Security.Cryptography.HashAlgorithmName]::SHA256
    $pkcs1 = [Security.Cryptography.RSASignaturePadding]::Pkcs1
    $signature = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert).SignData($bytes, $sha256, $pkcs1)
    if (-not [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert).VerifyData($bytes, $signature, $sha256, $pkcs1)) { throw 'Signing failed.' }
    [IO.File]::WriteAllText("$manifest.sig", [Convert]::ToBase64String($signature) + "`n")

    # A published release can't be changed, so the signature goes up while it is still a draft.
    Invoke-Native { gh release upload $tag $manifest "$manifest.sig" --repo $repo --clobber } 'Upload failed. The release is still a draft.' | Out-Null
    Invoke-Native { gh release edit $tag --repo $repo --draft=false --latest } 'Publishing failed. The release is still a draft.' | Out-Null
    Write-Host "Published https://github.com/$repo/releases/tag/$tag"
}
finally { Remove-Item $work -Recurse -Force }
