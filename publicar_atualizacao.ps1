param(
    [string]$Notas = "Atualizacao do painel Cybertruck RC"
)

$ErrorActionPreference = "Continue"
$Repo = "pallovitor/cybertruck_cluster"

# 1. Le e incrementa automaticamente a versao (ex: 1.0.2+3 -> 1.0.3+4)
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
    throw "Nao foi possivel ler a linha version no pubspec.yaml"
}

# 2. Compila o APK Release
Write-Host "Compilando APK Release..." -ForegroundColor Yellow
flutter build apk --release
if ($LASTEXITCODE -ne 0) { throw "Falha na compilacao do Flutter." }

$apkPath = "build\app\outputs\flutter-apk\app-release.apk"
if (-not (Test-Path $apkPath)) {
    throw "APK nao encontrado em $apkPath"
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

# 4. Verifica se a Release "latest" ja existe e cria ou atualiza
Write-Host "Publicando no GitHub Releases ($Repo)..." -ForegroundColor Green
gh release view latest --repo $Repo 2>$null | Out-Null

if ($LASTEXITCODE -ne 0) {
    Write-Host "Criando release 'latest' pela primeira vez..." -ForegroundColor Yellow
    gh release create latest $apkPath $manifestPath --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
} else {
    Write-Host "Atualizando arquivos da release 'latest'..." -ForegroundColor Yellow
    gh release upload latest $apkPath $manifestPath --repo $Repo --clobber
    gh release edit latest --repo $Repo --title "Versao $novaVersaoNome" --notes $Notas
}

if ($LASTEXITCODE -ne 0) {
    throw "Erro ao publicar arquivos no GitHub Releases."
}

Write-Host "Concluido! Abra o app no celular para receber o popup da v$novaVersaoNome." -ForegroundColor Cyan
