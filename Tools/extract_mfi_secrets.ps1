param(
    [string]$IpaPath = "",
    [string]$IpaUrl = "",
    [string]$OutFile = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($IpaPath) -and [string]::IsNullOrWhiteSpace($IpaUrl)) {
    Write-Host "用法：" -ForegroundColor Cyan
    Write-Host "  1) 从本地已有的 CarWithin IPA 提取并生成 GitHub Secrets："
    Write-Host "     .\Tools\extract_mfi_secrets.ps1 -IpaPath C:\path\to\CarWithin.ipa"
    Write-Host "  2) 从远程 IPA 下载链接提取（例如工作 1.0.5 包）："
    Write-Host "     .\Tools\extract_mfi_secrets.ps1 -IpaUrl https://example.com/carwithin.ipa"
    exit 1
}

$tmpDir = Join-Path $env:TEMP ("mfi_extract_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir | Out-Null

try {
    $zipPath = Join-Path $tmpDir "package.zip"
    if (-not [string]::IsNullOrWhiteSpace($IpaUrl)) {
        Write-Host "正在下载 IPA..." -ForegroundColor Yellow
        Invoke-WebRequest -Uri $IpaUrl -OutFile $zipPath -UseBasicParsing
    } else {
        if (-not (Test-Path $IpaPath)) {
            throw "找不到 IPA 文件：$IpaPath"
        }
        Copy-Item -Path $IpaPath -Destination $zipPath
    }

    $extractDir = Join-Path $tmpDir "unzipped"
    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $appDir = Get-ChildItem -Path (Join-Path $extractDir "Payload") -Filter "*.app" -Directory | Select-Object -First 1
    if ($null -eq $appDir) {
        throw "IPA 中未找到 Payload/*.app 目录。"
    }

    $mapping = @(
        @{ File = "certificate.p7b"; Secret = "MFI_CERT_P7B_B64" },
        @{ File = "leaf.cer";        Secret = "MFI_LEAF_CER_B64" },
        @{ File = "private.x963";    Secret = "MFI_PRIVATE_X963_B64" }
    )

    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($item in $mapping) {
        $filePath = Join-Path $appDir.FullName $item.File
        if (-not (Test-Path $filePath)) {
            throw "未在 .app 中找到 $($item.File)"
        }
        $bytes = [System.IO.File]::ReadAllBytes($filePath)
        $b64 = [System.Convert]::ToBase64String($bytes)
        $lines.Add("$($item.Secret)=$b64")
    }

    if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
        [System.IO.File]::WriteAllLines($OutFile, $lines)
        Write-Host "已写入 Secrets 到 $OutFile（请添加到 GitHub 后删除该本地文件）。" -ForegroundColor Green
    } else {
        Write-Host "`n请将以下 3 个 Secret 添加到 GitHub 仓库 Settings -> Secrets and variables -> Actions：`n" -ForegroundColor Green
        foreach ($line in $lines) {
            $parts = $line.Split("=", 2)
            Write-Host "Secret 名称: $($parts[0])" -ForegroundColor Yellow
            Write-Host $parts[1]
            Write-Host ""
        }
    }
} finally {
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
