# Verschluesselung (WBK2: AES-256-CBC + HMAC-SHA256, PBKDF2-SHA256)

function Read-Exact($Stream, [byte[]]$Buffer, [int]$Count) {
    $total = 0
    while ($total -lt $Count) {
        $n = $Stream.Read($Buffer, $total, $Count - $total)
        if ($n -le 0) { break }
        $total += $n
    }
    return $total
}

function Test-BytesEqual([byte[]]$A, [byte[]]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) {
        $diff = $diff -bor ($A[$i] -bxor $B[$i])
    }
    return ($diff -eq 0)
}

# Liefert zwei getrennte 32-Byte-Schluessel (AES + HMAC) aus Passwort und Salt.
function New-KeyMaterial($Password, [byte[]]$Salt) {
    $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
        $Password, $Salt, $KDF_ITERATIONS, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        $material = $kdf.GetBytes(64)
    } finally {
        $kdf.Dispose()
    }
    $aesKey = New-Object byte[] 32
    $macKey = New-Object byte[] 32
    [Array]::Copy($material, 0, $aesKey, 0, 32)
    [Array]::Copy($material, 32, $macKey, 0, 32)
    return @{ AesKey = $aesKey; MacKey = $macKey }
}

# HMAC-SHA256 ueber die ersten $Length Bytes einer Datei.
function Get-FileMac($Path, [long]$Length, [byte[]]$MacKey) {
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($MacKey)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] $CHUNK
        $left = $Length
        while ($left -gt 0) {
            $want = [int][Math]::Min($left, [long]$buf.Length)
            $n = Read-Exact $fs $buf $want
            if ($n -le 0) { throw "Unerwartetes Dateiende." }
            [void]$hmac.TransformBlock($buf, 0, $n, $null, 0)
            $left -= $n
        }
        [void]$hmac.TransformFinalBlock($buf, 0, 0)
        return ,$hmac.Hash
    } finally {
        $fs.Dispose()
        $hmac.Dispose()
    }
}

# Neues Format: "WBK2" | Salt(16) | IV(16) | AES-CBC-Ciphertext | HMAC-SHA256(32) ueber alles davor
function Protect-BundleFile($SourcePath, $DestPath, $Password) {
    $salt = New-Object byte[] 16
    $iv = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($salt)
        $rng.GetBytes($iv)
    } finally {
        $rng.Dispose()
    }
    $keys = New-KeyMaterial $Password $salt
    $magic = [System.Text.Encoding]::ASCII.GetBytes($MAGIC)

    $aes = $null; $encryptor = $null; $inStream = $null; $outStream = $null
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $keys.AesKey
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $encryptor = $aes.CreateEncryptor()

        $inStream = [System.IO.File]::OpenRead($SourcePath)
        $outStream = [System.IO.File]::Create($DestPath)
        $outStream.Write($magic, 0, $magic.Length)
        $outStream.Write($salt, 0, 16)
        $outStream.Write($iv, 0, 16)

        $buf = New-Object byte[] $CHUNK
        $outBuf = New-Object byte[] ($CHUNK + 16)
        while ($true) {
            $n = Read-Exact $inStream $buf $CHUNK
            if ($n -lt $CHUNK) {
                $final = $encryptor.TransformFinalBlock($buf, 0, $n)
                $outStream.Write($final, 0, $final.Length)
                break
            }
            $w = $encryptor.TransformBlock($buf, 0, $CHUNK, $outBuf, 0)
            $outStream.Write($outBuf, 0, $w)
        }
    } finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($encryptor) { $encryptor.Dispose() }
        if ($aes) { $aes.Dispose() }
    }

    $len = (New-Object System.IO.FileInfo $DestPath).Length
    $mac = Get-FileMac $DestPath $len $keys.MacKey
    $fs = [System.IO.File]::Open($DestPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
    try {
        $fs.Write($mac, 0, $mac.Length)
    } finally {
        $fs.Dispose()
    }
}

function Unprotect-BundleFileV2($SourcePath, $DestPath, $Password) {
    $headerLen = 36
    $macLen = 32
    $total = (New-Object System.IO.FileInfo $SourcePath).Length
    $cipherLen = $total - $headerLen - $macLen
    if ($cipherLen -lt 16 -or ($cipherLen % 16) -ne 0) {
        throw "Datei ist beschaedigt oder abgeschnitten."
    }

    $salt = New-Object byte[] 16
    $iv = New-Object byte[] 16
    $storedMac = New-Object byte[] 32
    $fs = [System.IO.File]::OpenRead($SourcePath)
    try {
        [void]$fs.Seek(4, [System.IO.SeekOrigin]::Begin)
        if ((Read-Exact $fs $salt 16) -ne 16 -or (Read-Exact $fs $iv 16) -ne 16) {
            throw "Datei ist beschaedigt oder zu kurz."
        }
        [void]$fs.Seek($total - $macLen, [System.IO.SeekOrigin]::Begin)
        if ((Read-Exact $fs $storedMac 32) -ne 32) {
            throw "Datei ist beschaedigt oder zu kurz."
        }
    } finally {
        $fs.Dispose()
    }

    $keys = New-KeyMaterial $Password $salt

    # Erst die Integritaet pruefen, dann entschluesseln
    $calcMac = Get-FileMac $SourcePath ($total - $macLen) $keys.MacKey
    if (-not (Test-BytesEqual $calcMac $storedMac)) {
        throw "Passwort falsch oder Datei beschaedigt/veraendert."
    }

    $aes = $null; $decryptor = $null; $inStream = $null; $outStream = $null
    try {
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $keys.AesKey
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $decryptor = $aes.CreateDecryptor()

        $inStream = [System.IO.File]::OpenRead($SourcePath)
        [void]$inStream.Seek($headerLen, [System.IO.SeekOrigin]::Begin)
        $outStream = [System.IO.File]::Create($DestPath)

        $buf = New-Object byte[] $CHUNK
        $outBuf = New-Object byte[] ($CHUNK + 16)
        $remaining = $cipherLen
        while ($remaining -gt $CHUNK) {
            if ((Read-Exact $inStream $buf $CHUNK) -ne $CHUNK) { throw "Unerwartetes Dateiende." }
            $w = $decryptor.TransformBlock($buf, 0, $CHUNK, $outBuf, 0)
            $outStream.Write($outBuf, 0, $w)
            $remaining -= $CHUNK
        }
        if ((Read-Exact $inStream $buf ([int]$remaining)) -ne $remaining) { throw "Unerwartetes Dateiende." }
        $final = $decryptor.TransformFinalBlock($buf, 0, [int]$remaining)
        $outStream.Write($final, 0, $final.Length)
    } finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($decryptor) { $decryptor.Dispose() }
        if ($aes) { $aes.Dispose() }
    }
}

# Altes Format (Salt | IV | AES-CBC, ohne MAC, PBKDF2-SHA1 mit 100000 Iterationen) - nur noch zum Lesen
function Unprotect-LegacyBundleFile($SourcePath, $DestPath, $Password) {
    $inStream = $null; $outStream = $null; $cryptoStream = $null; $aes = $null; $pbkdf2 = $null
    try {
        $inStream = [System.IO.File]::OpenRead($SourcePath)
        $salt = New-Object byte[] 16
        $iv = New-Object byte[] 16
        if ((Read-Exact $inStream $salt 16) -ne 16 -or (Read-Exact $inStream $iv 16) -ne 16) {
            throw "Datei ist beschaedigt oder zu kurz."
        }

        $pbkdf2 = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000)
        $key = $pbkdf2.GetBytes(32)

        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.KeySize = 256
        $aes.Key = $key
        $aes.IV = $iv
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7

        $outStream = [System.IO.File]::Create($DestPath)
        $cryptoStream = New-Object System.Security.Cryptography.CryptoStream($inStream, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Read)
        $cryptoStream.CopyTo($outStream)
    } finally {
        if ($cryptoStream) { $cryptoStream.Dispose() }
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
        if ($aes) { $aes.Dispose() }
        if ($pbkdf2) { $pbkdf2.Dispose() }
    }
}

function Unprotect-BundleFile($SourcePath, $DestPath, $Password) {
    $head = New-Object byte[] 4
    $fs = [System.IO.File]::OpenRead($SourcePath)
    try {
        $n = Read-Exact $fs $head 4
    } finally {
        $fs.Dispose()
    }
    if ($n -eq 4 -and [System.Text.Encoding]::ASCII.GetString($head) -eq $MAGIC) {
        Unprotect-BundleFileV2 $SourcePath $DestPath $Password
    } else {
        Write-Log "Hinweis: Datei liegt im alten Format ohne Integritaetspruefung vor (wird beim naechsten Schreiben im neuen Format gespeichert)." "Yellow"
        Unprotect-LegacyBundleFile $SourcePath $DestPath $Password
    }
}

# Entschluesselt die frisch erzeugte Datei erneut und vergleicht den SHA-256 mit dem Klartext-Bundle.
function Test-Roundtrip($PlainPath, $EncPath, $Password) {
    $chk = "$EncPath.chk"
    try {
        Unprotect-BundleFile $EncPath $chk $Password
        $h1 = (Get-FileHash -LiteralPath $PlainPath -Algorithm SHA256).Hash
        $h2 = (Get-FileHash -LiteralPath $chk -Algorithm SHA256).Hash
        return ($h1 -eq $h2)
    } catch {
        return $false
    } finally {
        if (Test-Path -LiteralPath $chk) { Remove-Item -LiteralPath $chk -Force }
    }
}

function Remove-TempFiles($Paths) {
    foreach ($p in $Paths) {
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
    }
}
