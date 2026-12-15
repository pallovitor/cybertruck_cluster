param(
    [string]$Notas = "Atualização do painel Cybertruck RC"
)

$ErrorActionPreference = "Stop"
$Repo = "pallovitor/cybertruck_cluster"

# 1. Lê e incrementa automaticamente a versão (ex: 1.0.0+1 -> 1.0.1+2)
$pubspecPath = "pubspec.yaml"
$conteudo = Get-Content $pubspecPath -Raw

if ($conteudo -match "version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)") {
    $major = [int]$matches[1]
    $minor = [int]$matches[2]
    $patch = [int]$matches[3] + 1
    $code  = [int]$matches[4] + 1
    $novaVersaoNome = "$major.$minor.$patch"
    $novaLinha = "version: $novaVersaoNome+$code"

    $conteudo = $conteudo -replace "version:\s*\d+\.\d+\.\d+\+\d+", $novaLinha
    Set-Content -Path $pubspecPath -Value $conteudo -NoNewline
    Write-Host "Versao atualizada para $novaVersaoNome (build $code)" -ForegroundColor Cyan
} else {
    Write-Error "Nao foi possivel ler a linha version no pubspec.yaml"
}

# 2. Compila o APK Release
Write-Host "Compilando APK Release..." -ForegroundColor Yellow
flutter build apk --release

$apkPath = "build\app\outputs\flutter-apk\app-release.apk"
if (-not (Test-Path $apkPath)) {
    Write-Error "APK nao encontrado em $apkPath"
}

# 3. Gera o version.json
$manifestObj = @{
    versionCode = $code
    versionName = $novaVersaoNome
    notes       = $Notas
    apkUrl      = "https://github.com/$Repo/releases/latest/download/app-release.apk"
}
$manifestPath = "build\app\outputs\flutter-apk\version.json"
$manifestObj | ConvertTo-Json | Set-Content -Path $manifestPath -Encoding UTF8

# 4. Publica na Release "latest" do GitHub (cria se ainda nao existir)
Write-Host "Publicando no GitHub Releases ($Repo)..." -ForegroundColor Green
$releaseExiste = $true
try {
    gh release view latest --repo $Repo | Out-Null
} catch {
    $releaseExiste = $false
}

if (-not $releaseExiste) {
    gh release create latest $apkPath $manifestPath --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
} else {
    gh release upload latest $apkPath $manifestPath --repo $Repo --clobber
    gh release edit latest --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
}

Write-Host "Concluido! Abra o app no celular para receber o popup da v$novaVersaoNome." -ForegroundColor Cyan
