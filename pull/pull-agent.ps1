param(
    [Parameter(Mandatory = $true)]
    [string]$ControlHost,

    [string]$SshKey = ""
)

$ErrorActionPreference = "Stop"

function Read-HeaderLine {
    param([System.IO.Stream]$Stream)
    $bytes = New-Object System.Collections.Generic.List[byte]
    while ($true) {
        $b = $Stream.ReadByte()
        if ($b -eq -1) {
            return $null
        }
        if ($b -eq 10) {
            break
        }
        if ($b -ne 13) {
            $bytes.Add([byte]$b)
        }
    }
    return [System.Text.Encoding]::ASCII.GetString($bytes.ToArray())
}

function Read-ExactBytes {
    param(
        [System.IO.Stream]$Stream,
        [int]$Count
    )
    $buf = New-Object byte[] $Count
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($buf, $offset, $Count - $offset)
        if ($read -le 0) {
            throw "Unexpected EOF while reading $Count bytes"
        }
        $offset += $read
    }
    return $buf
}

function Send-Done {
    param(
        [System.IO.Stream]$Stream,
        [int]$ExitCode,
        [byte[]]$StdoutBytes,
        [byte[]]$StderrBytes
    )
    $header = "DONE $ExitCode $($StdoutBytes.Length) $($StderrBytes.Length)`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($StdoutBytes.Length -gt 0) {
        $Stream.Write($StdoutBytes, 0, $StdoutBytes.Length)
    }
    if ($StderrBytes.Length -gt 0) {
        $Stream.Write($StderrBytes, 0, $StderrBytes.Length)
    }
    $Stream.Flush()
}

$sshArgs = @("-o", "BatchMode=yes")
if ($SshKey -ne "") {
    $sshArgs += @("-i", $SshKey)
}
$sshArgs += @($ControlHost, "pull")

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "ssh.exe"
$psi.Arguments = ($sshArgs -join " ")
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.CreateNoWindow = $true

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi

$proc.add_ErrorDataReceived({
    param($sender, $e)
    if ($null -eq $e.Data) { return }
    if ($e.Data.StartsWith("E: ")) {
        [Console]::Error.WriteLine($e.Data.Substring(3))
    } else {
        [Console]::Out.WriteLine($e.Data)
    }
})

[void]$proc.Start()
$proc.BeginErrorReadLine()

$inStream = $proc.StandardOutput.BaseStream
$outStream = $proc.StandardInput.BaseStream

$hello = [System.Text.Encoding]::ASCII.GetBytes("HELLO 1 sftp=0,ctrl=0`n")
$outStream.Write($hello, 0, $hello.Length)
$outStream.Flush()

$okLine = Read-HeaderLine -Stream $inStream
if ($null -eq $okLine -or -not $okLine.StartsWith("OK ")) {
    throw "Handshake failed: $okLine"
}

$exitStatus = 0
while ($true) {
    $line = Read-HeaderLine -Stream $inStream
    if ($null -eq $line) {
        break
    }
    $parts = $line.Split(" ")
    switch ($parts[0]) {
        "EXEC" {
            $cmdLen = [int]$parts[1]
            $cmdBytes = Read-ExactBytes -Stream $inStream -Count $cmdLen
            $tmpCmd = [System.IO.Path]::ChangeExtension([System.IO.Path]::GetTempFileName(), ".ps1")
            try {
                [System.IO.File]::WriteAllBytes($tmpCmd, $cmdBytes)
                $cmdPsi = New-Object System.Diagnostics.ProcessStartInfo
                $cmdPsi.FileName = "powershell.exe"
                $cmdPsi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$tmpCmd`""
                $cmdPsi.UseShellExecute = $false
                $cmdPsi.RedirectStandardOutput = $true
                $cmdPsi.RedirectStandardError = $true
                $cmdPsi.CreateNoWindow = $true
                $cmdProc = [System.Diagnostics.Process]::Start($cmdPsi)
                $stdoutStr = $cmdProc.StandardOutput.ReadToEnd()
                $stderrStr = $cmdProc.StandardError.ReadToEnd()
                $cmdProc.WaitForExit()
                Send-Done -Stream $outStream `
                    -ExitCode $cmdProc.ExitCode `
                    -StdoutBytes ([System.Text.Encoding]::UTF8.GetBytes($stdoutStr)) `
                    -StderrBytes ([System.Text.Encoding]::UTF8.GetBytes($stderrStr))
            } finally {
                Remove-Item -Force -ErrorAction SilentlyContinue $tmpCmd
            }
        }
        "PUT_INLINE" {
            $destLen = [int]$parts[2]
            $dataLen = [int]$parts[3]
            $dest = [System.Text.Encoding]::UTF8.GetString((Read-ExactBytes -Stream $inStream -Count $destLen))
            $data = Read-ExactBytes -Stream $inStream -Count $dataLen
            $parent = Split-Path -Parent $dest
            if ($parent -and -not (Test-Path $parent)) {
                New-Item -ItemType Directory -Force -Path $parent | Out-Null
            }
            $tmpDest = Join-Path $parent (".pyinfra-tmp-" + [System.Guid]::NewGuid().ToString("N"))
            [System.IO.File]::WriteAllBytes($tmpDest, $data)
            Move-Item -Force $tmpDest $dest
            Send-Done -Stream $outStream -ExitCode 0 -StdoutBytes @() -StderrBytes @()
        }
        "GET_INLINE" {
            $srcLen = [int]$parts[1]
            $src = [System.Text.Encoding]::UTF8.GetString((Read-ExactBytes -Stream $inStream -Count $srcLen))
            if (Test-Path $src) {
                $data = [System.IO.File]::ReadAllBytes($src)
                Send-Done -Stream $outStream -ExitCode 0 -StdoutBytes $data -StderrBytes @()
            } else {
                $err = [System.Text.Encoding]::UTF8.GetBytes("File not found: $src`n")
                Send-Done -Stream $outStream -ExitCode 1 -StdoutBytes @() -StderrBytes $err
            }
        }
        "BYE" {
            if ($parts.Length -ge 2) {
                $exitStatus = [int]$parts[1]
            }
            break
        }
        default {
            $errMsg = [System.Text.Encoding]::UTF8.GetBytes("Unknown command: $($parts[0])")
            $errHeader = [System.Text.Encoding]::ASCII.GetBytes("ERR $($errMsg.Length)`n")
            $outStream.Write($errHeader, 0, $errHeader.Length)
            $outStream.Write($errMsg, 0, $errMsg.Length)
            $outStream.Flush()
            $exitStatus = 1
            break
        }
    }
}

$proc.WaitForExit()
exit $exitStatus
