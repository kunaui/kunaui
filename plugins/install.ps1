$ErrorActionPreference = 'Stop'
$magpie = (Get-Command magpie -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$folder = Join-Path $HOME '.config\kunaui'
[System.IO.Directory]::CreateDirectory($folder) | Out-Null
$config = Join-Path $folder 'magpie.json'
if (-not (Test-Path -LiteralPath $config)) {
    $stream = [System.IO.File]::Open($config, 'CreateNew', 'Write', 'None')
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes("{}`n")
        $stream.Write($bytes, 0, $bytes.Length)
    } finally {
        $stream.Dispose()
    }
}
& $magpie plugin add (Join-Path $PSScriptRoot 'kunaui.agent.js')
exit $LASTEXITCODE
