#Requires -Version 5.1

# Writes a macOS flat package (.pkg) without pkgbuild, so packages can be built on
# Windows, Linux and macOS alike. A flat component package is a xar archive:
#
#   Bom          bill of materials - only the "." directory
#   PackageInfo  XML: identifier, version, install location, which scripts to run
#   Payload      gzip-compressed cpio (odc) archive holding only "." - installs nothing,
#                but a pkg WITH a payload makes macOS write a receipt (pkgutil --pkgs)
#                named after the identifier; a --nopayload pkg leaves none. Intune can
#                then detect "postinstall succeeded" by that receipt id.
#   Scripts      gzip-compressed cpio (odc) archive holding ./postinstall
#
# The Bom layout mirrors bomutils' mkbom byte for byte; the xar layout follows the
# xar 1.x format (28-byte header, zlib-compressed XML TOC, SHA1-checksummed heap).

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# The empty payload's "." lands here. A dedicated folder, never "/", so the installer can
# not touch permissions of a system folder; overwrite-permissions="false" on top of that.
$payloadInstallLocation = "/Library/Application Support/intune-homebrew"

$xarMagic             = [byte[]](0x78, 0x61, 0x72, 0x21)   # "xar!"
$xarHeaderSize        = 28
$xarFormatVersion     = 1
$xarChecksumSha1      = 1
$sha1Length           = 20
$zlibHeader           = [byte[]](0x78, 0x9C)
$adlerModulus         = 65521

$bomHeaderSize        = 512
$bomTreeBlockSize     = 4096
$bomVIndexBlockSize   = 128
$bomTypeDirectory     = 2
$bomArchitecture      = 3

$cpioMagic            = "070707"
$cpioTrailerName      = "TRAILER!!!"
$modeDirectory755     = 0x41ED    # 040755
$modeExecutable755    = 0x81ED    # 0100755
$rootUserId           = 0
$wheelGroupId         = 0
$adminGroupId         = 80

# ---------------------------[ Byte helpers ]---------------------------

function ConvertTo-BigEndianBytes {
    param([uint64]$Value, [int]$ByteCount)

    $bytes = New-Object byte[] $ByteCount
    for ($position = $ByteCount - 1; $position -ge 0; $position--) {
        $bytes[$position] = [byte]($Value -band 0xFF)
        $Value = $Value -shr 8
    }
    return , $bytes
}

function Join-ByteArrays {
    param([object[]]$Parts)

    $stream = New-Object System.IO.MemoryStream
    try {
        foreach ($part in $Parts) {
            $partBytes = [byte[]]$part
            $stream.Write($partBytes, 0, $partBytes.Length)
        }
        return , $stream.ToArray()
    }
    finally {
        $stream.Dispose()
    }
}

function ConvertTo-AsciiBytes {
    param([string]$Text)
    return , [System.Text.Encoding]::ASCII.GetBytes($Text)
}

function ConvertTo-UnixTime {
    param([datetime]$Time)
    return [uint32]([DateTimeOffset]$Time.ToUniversalTime()).ToUnixTimeSeconds()
}

# ---------------------------[ Compression and checksums ]---------------------------

function ConvertTo-GzipBytes {
    param([byte[]]$Data)

    $output = New-Object System.IO.MemoryStream
    try {
        $gzip = New-Object System.IO.Compression.GZipStream($output, [System.IO.Compression.CompressionMode]::Compress)
        $gzip.Write($Data, 0, $Data.Length)
        $gzip.Dispose()   # flushes the final block; must happen before ToArray
        return , $output.ToArray()
    }
    finally {
        $output.Dispose()
    }
}

function Get-Adler32Checksum {
    param([byte[]]$Data)

    [long]$sumA = 1
    [long]$sumB = 0
    foreach ($dataByte in $Data) {
        $sumA = ($sumA + $dataByte) % $adlerModulus
        $sumB = ($sumB + $sumA) % $adlerModulus
    }
    return [uint32](($sumB -shl 16) -bor $sumA)
}

function ConvertTo-ZlibBytes {
    # .NET Framework (PowerShell 5.1) has no ZLibStream, so wrap raw deflate by hand:
    # 2-byte zlib header + deflate data + big-endian Adler-32 of the uncompressed input.
    param([byte[]]$Data)

    $output = New-Object System.IO.MemoryStream
    try {
        $deflate = New-Object System.IO.Compression.DeflateStream($output, [System.IO.Compression.CompressionMode]::Compress)
        $deflate.Write($Data, 0, $Data.Length)
        $deflate.Dispose()
        $deflated = $output.ToArray()
    }
    finally {
        $output.Dispose()
    }

    $adler = ConvertTo-BigEndianBytes -Value (Get-Adler32Checksum -Data $Data) -ByteCount 4
    return , (Join-ByteArrays @($zlibHeader, $deflated, $adler))
}

function Get-Sha1Bytes {
    param([byte[]]$Data)

    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        return , $sha1.ComputeHash($Data)
    }
    finally {
        $sha1.Dispose()
    }
}

function ConvertTo-HexString {
    param([byte[]]$Data)
    return [System.BitConverter]::ToString($Data).Replace("-", "").ToLowerInvariant()
}

# ---------------------------[ Bom ]---------------------------

function ConvertTo-BomTree {
    param([uint32]$ChildBlock, [uint32]$BlockSize, [uint32]$PathCount)

    return , (Join-ByteArrays @(
        (ConvertTo-AsciiBytes "tree"),
        (ConvertTo-BigEndianBytes 1 4),
        (ConvertTo-BigEndianBytes $ChildBlock 4),
        (ConvertTo-BigEndianBytes $BlockSize 4),
        (ConvertTo-BigEndianBytes $PathCount 4),
        [byte[]](0)
    ))
}

function ConvertTo-BomEmptyLeaf {
    return , (Join-ByteArrays @(
        (ConvertTo-BigEndianBytes 1 2),   # isLeaf
        (ConvertTo-BigEndianBytes 0 2),   # count
        (ConvertTo-BigEndianBytes 0 4),   # forward
        (ConvertTo-BigEndianBytes 0 4)    # backward
    ))
}

function ConvertTo-BomStore {
    # Serialises numbered blocks (index 1..n, in list order) and named variables
    # into the BOMStore container exactly as mkbom lays it out.
    param(
        [System.Collections.Generic.List[byte[]]]$Blocks,
        [System.Collections.Specialized.OrderedDictionary]$Variables
    )

    $variableParts = @(, (ConvertTo-BigEndianBytes $Variables.Count 4))
    foreach ($variableName in $Variables.Keys) {
        $variableParts += , (ConvertTo-BigEndianBytes $Variables[$variableName] 4)
        $variableParts += , [byte[]]($variableName.Length)
        $variableParts += , (ConvertTo-AsciiBytes $variableName)
    }
    $variableBytes = Join-ByteArrays $variableParts
    $blockBytes    = Join-ByteArrays $Blocks.ToArray()

    $dataStart     = $bomHeaderSize + $variableBytes.Length
    $tableParts    = @((ConvertTo-BigEndianBytes ($Blocks.Count + 1) 4), (ConvertTo-BigEndianBytes 0 8))
    $blockOffset   = 0
    foreach ($block in $Blocks) {
        $tableParts  += , (ConvertTo-BigEndianBytes ($dataStart + $blockOffset) 4)
        $tableParts  += , (ConvertTo-BigEndianBytes $block.Length 4)
        $blockOffset += $block.Length
    }
    # Empty free list, plus the two spare null pointers mkbom always appends.
    $tableParts += , (ConvertTo-BigEndianBytes 0 4)
    $tableParts += , (New-Object byte[] 16)
    $indexBytes = Join-ByteArrays $tableParts

    $headerBytes = New-Object byte[] $bomHeaderSize
    $headerFields = Join-ByteArrays @(
        (ConvertTo-AsciiBytes "BOMStore"),
        (ConvertTo-BigEndianBytes 1 4),
        (ConvertTo-BigEndianBytes $Blocks.Count 4),
        (ConvertTo-BigEndianBytes ($dataStart + $blockBytes.Length) 4),
        (ConvertTo-BigEndianBytes $indexBytes.Length 4),
        (ConvertTo-BigEndianBytes $bomHeaderSize 4),
        (ConvertTo-BigEndianBytes $variableBytes.Length 4)
    )
    [System.Array]::Copy($headerFields, $headerBytes, $headerFields.Length)

    return , (Join-ByteArrays @($headerBytes, $variableBytes, $blockBytes, $indexBytes))
}

function New-RootOnlyBom {
    # The Bom of a payload-free package: a single "." directory entry.
    param([uint32]$ModifiedTime)

    $blocks = New-Object 'System.Collections.Generic.List[byte[]]'

    # 1: BomInfo - version 1, paths = entries + 1, one (zeroed) info entry
    $blocks.Add((Join-ByteArrays @((ConvertTo-BigEndianBytes 1 4), (ConvertTo-BigEndianBytes 2 4), (ConvertTo-BigEndianBytes 1 4), (New-Object byte[] 16))))
    # 2: PathInfo2 for "."
    $blocks.Add((Join-ByteArrays @(
        [byte[]]($bomTypeDirectory, 1),
        (ConvertTo-BigEndianBytes $bomArchitecture 2),
        (ConvertTo-BigEndianBytes $modeDirectory755 2),
        (ConvertTo-BigEndianBytes $rootUserId 4),
        (ConvertTo-BigEndianBytes $adminGroupId 4),
        (ConvertTo-BigEndianBytes $ModifiedTime 4),
        (ConvertTo-BigEndianBytes 0 4),   # size
        [byte[]](1),
        (ConvertTo-BigEndianBytes 0 4),   # checksum
        (ConvertTo-BigEndianBytes 0 4)    # link name length
    )))
    # 3: PathInfo1 - path id 1 -> block 2
    $blocks.Add((Join-ByteArrays @((ConvertTo-BigEndianBytes 1 4), (ConvertTo-BigEndianBytes 2 4))))
    # 4: BOMFile - parent 0, name "."
    $blocks.Add((Join-ByteArrays @((ConvertTo-BigEndianBytes 0 4), (ConvertTo-AsciiBytes "."), [byte[]](0))))
    # 5: leaf node with the single path (info1 = block 3, file = block 4)
    $blocks.Add((Join-ByteArrays @(
        (ConvertTo-BigEndianBytes 1 2), (ConvertTo-BigEndianBytes 1 2),
        (ConvertTo-BigEndianBytes 0 4), (ConvertTo-BigEndianBytes 0 4),
        (ConvertTo-BigEndianBytes 3 4), (ConvertTo-BigEndianBytes 4 4)
    )))
    # 6: Paths tree
    $blocks.Add((ConvertTo-BomTree -ChildBlock 5 -BlockSize $bomTreeBlockSize -PathCount 1))
    # 7-8: HLIndex (empty)
    $blocks.Add((ConvertTo-BomEmptyLeaf))
    $blocks.Add((ConvertTo-BomTree -ChildBlock 7 -BlockSize $bomTreeBlockSize -PathCount 0))
    # 9-11: VIndex (empty tree behind a VIndex header)
    $blocks.Add((ConvertTo-BomEmptyLeaf))
    $blocks.Add((ConvertTo-BomTree -ChildBlock 9 -BlockSize $bomVIndexBlockSize -PathCount 0))
    $blocks.Add((Join-ByteArrays @((ConvertTo-BigEndianBytes 1 4), (ConvertTo-BigEndianBytes 10 4), (ConvertTo-BigEndianBytes 0 4), [byte[]](0))))
    # 12-13: Size64 (empty)
    $blocks.Add((ConvertTo-BomEmptyLeaf))
    $blocks.Add((ConvertTo-BomTree -ChildBlock 12 -BlockSize $bomTreeBlockSize -PathCount 0))

    $variables = [ordered]@{ BomInfo = 1; Paths = 6; HLIndex = 8; VIndex = 11; Size64 = 13 }
    return , (ConvertTo-BomStore -Blocks $blocks -Variables $variables)
}

# ---------------------------[ cpio (odc) ]---------------------------

function ConvertTo-OctalField {
    param([uint64]$Value, [int]$Width)
    return [Convert]::ToString([long]$Value, 8).PadLeft($Width, '0')
}

function ConvertTo-CpioOdcRecord {
    param([string]$Name, [int]$Mode, [int]$Inode, [int]$LinkCount, [uint32]$ModifiedTime, [byte[]]$Data)

    $nameBytes = ConvertTo-AsciiBytes "$Name`0"
    $header = $cpioMagic +
        (ConvertTo-OctalField 0 6) +                  # dev
        (ConvertTo-OctalField $Inode 6) +
        (ConvertTo-OctalField $Mode 6) +
        (ConvertTo-OctalField $rootUserId 6) +
        (ConvertTo-OctalField $wheelGroupId 6) +
        (ConvertTo-OctalField $LinkCount 6) +
        (ConvertTo-OctalField 0 6) +                  # rdev
        (ConvertTo-OctalField $ModifiedTime 11) +
        (ConvertTo-OctalField $nameBytes.Length 6) +
        (ConvertTo-OctalField $Data.Length 11)

    return , (Join-ByteArrays @((ConvertTo-AsciiBytes $header), $nameBytes, $Data))
}

function New-EmptyPayloadArchive {
    # gzip(cpio odc) holding only "." (0755, root:wheel): installs nothing, earns the receipt.
    param([uint32]$ModifiedTime)

    $cpioBytes = Join-ByteArrays @(
        (ConvertTo-CpioOdcRecord -Name "." -Mode $modeDirectory755 -Inode 1 -LinkCount 2 -ModifiedTime $ModifiedTime -Data ([byte[]]@())),
        (ConvertTo-CpioOdcRecord -Name $cpioTrailerName -Mode 0 -Inode 0 -LinkCount 1 -ModifiedTime 0 -Data ([byte[]]@()))
    )
    return , (ConvertTo-GzipBytes -Data $cpioBytes)
}

function New-ScriptsArchive {
    # gzip(cpio odc) of "." and "./postinstall" (0755, root:wheel). The mode is set here,
    # so a checkout on Windows (no exec bit) still produces an executable script.
    param([byte[]]$PostinstallBytes, [uint32]$ModifiedTime)

    $cpioBytes = Join-ByteArrays @(
        (ConvertTo-CpioOdcRecord -Name "." -Mode $modeDirectory755 -Inode 1 -LinkCount 2 -ModifiedTime $ModifiedTime -Data ([byte[]]@())),
        (ConvertTo-CpioOdcRecord -Name "./postinstall" -Mode $modeExecutable755 -Inode 2 -LinkCount 1 -ModifiedTime $ModifiedTime -Data $PostinstallBytes),
        (ConvertTo-CpioOdcRecord -Name $cpioTrailerName -Mode 0 -Inode 0 -LinkCount 1 -ModifiedTime 0 -Data ([byte[]]@()))
    )
    return , (ConvertTo-GzipBytes -Data $cpioBytes)
}

# ---------------------------[ PackageInfo ]---------------------------

function New-PackageInfoXml {
    param([string]$Identifier, [string]$Version)

    $escapedIdentifier = [System.Security.SecurityElement]::Escape($Identifier)
    $escapedVersion    = [System.Security.SecurityElement]::Escape($Version)
    $escapedLocation   = [System.Security.SecurityElement]::Escape($payloadInstallLocation)

    return @(
        '<?xml version="1.0" encoding="utf-8"?>'
        "<pkg-info overwrite-permissions=`"false`" relocatable=`"false`" identifier=`"$escapedIdentifier`" postinstall-action=`"none`" version=`"$escapedVersion`" format-version=`"2`" install-location=`"$escapedLocation`" auth=`"root`">"
        '    <payload numberOfFiles="1" installKBytes="0"/>'
        '    <bundle-version/>'
        '    <upgrade-bundle/>'
        '    <update-bundle/>'
        '    <atomic-update-bundle/>'
        '    <strict-identifier/>'
        '    <relocate/>'
        '    <scripts>'
        '        <postinstall file="./postinstall"/>'
        '    </scripts>'
        '</pkg-info>'
    ) -join "`n"
}

# ---------------------------[ xar ]---------------------------

function New-XarTocXml {
    # $Entries: objects with Name, Offset, Bytes (stored uncompressed), Sha1Hex.
    param([object[]]$Entries, [datetime]$CreationTime)

    $timestamp = $CreationTime.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss")
    $lines = @(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<xar>'
        ' <toc>'
        "  <creation-time>$timestamp</creation-time>"
        '  <checksum style="sha1">'
        '   <offset>0</offset>'
        "   <size>$sha1Length</size>"
        '  </checksum>'
    )

    $fileId = 1
    foreach ($entry in $Entries) {
        $lines += @(
            "  <file id=`"$fileId`">"
            '   <data>'
            "    <length>$($entry.Bytes.Length)</length>"
            "    <offset>$($entry.Offset)</offset>"
            "    <size>$($entry.Bytes.Length)</size>"
            '    <encoding style="application/octet-stream"/>'
            "    <extracted-checksum style=`"sha1`">$($entry.Sha1Hex)</extracted-checksum>"
            "    <archived-checksum style=`"sha1`">$($entry.Sha1Hex)</archived-checksum>"
            '   </data>'
            "   <name>$([System.Security.SecurityElement]::Escape($entry.Name))</name>"
            '   <type>file</type>'
            '   <mode>0644</mode>'
            "   <uid>$rootUserId</uid>"
            "   <gid>$wheelGroupId</gid>"
            '   <user>root</user>'
            '   <group>wheel</group>'
            '  </file>'
        )
        $fileId++
    }

    $lines += @(' </toc>', '</xar>')
    return ($lines -join "`n")
}

function New-XarArchive {
    # $Files: ordered dictionary of archive name -> byte[]. Files are stored uncompressed.
    param(
        [System.Collections.Specialized.OrderedDictionary]$Files,
        [datetime]$CreationTime
    )

    # The heap starts with the TOC checksum; file data follows it.
    $entries    = @()
    $heapOffset = $sha1Length
    foreach ($fileName in $Files.Keys) {
        $fileBytes = [byte[]]$Files[$fileName]
        $entries += [PSCustomObject]@{
            Name    = $fileName
            Offset  = $heapOffset
            Bytes   = $fileBytes
            Sha1Hex = ConvertTo-HexString (Get-Sha1Bytes $fileBytes)
        }
        $heapOffset += $fileBytes.Length
    }

    $tocBytes           = $utf8NoBom.GetBytes((New-XarTocXml -Entries $entries -CreationTime $CreationTime))
    $compressedTocBytes = ConvertTo-ZlibBytes -Data $tocBytes

    $headerBytes = Join-ByteArrays @(
        $xarMagic,
        (ConvertTo-BigEndianBytes $xarHeaderSize 2),
        (ConvertTo-BigEndianBytes $xarFormatVersion 2),
        (ConvertTo-BigEndianBytes $compressedTocBytes.Length 8),
        (ConvertTo-BigEndianBytes $tocBytes.Length 8),
        (ConvertTo-BigEndianBytes $xarChecksumSha1 4)
    )

    $parts = @($headerBytes, $compressedTocBytes, (Get-Sha1Bytes $compressedTocBytes))
    foreach ($entry in $entries) { $parts += , $entry.Bytes }
    return , (Join-ByteArrays $parts)
}

# ---------------------------[ Public ]---------------------------

function New-FlatPackage {
    # Writes a flat .pkg whose only job is to run $PostinstallContent as root. Its empty
    # payload installs nothing but makes macOS record the receipt "$Identifier".
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Identifier,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$PostinstallContent,
        [datetime]$BuildTime = (Get-Date)
    )

    $modifiedTime     = ConvertTo-UnixTime -Time $BuildTime
    $postinstallBytes = $utf8NoBom.GetBytes(($PostinstallContent -replace "`r`n", "`n"))

    $files = [ordered]@{
        "Bom"         = New-RootOnlyBom -ModifiedTime $modifiedTime
        "PackageInfo" = $utf8NoBom.GetBytes((New-PackageInfoXml -Identifier $Identifier -Version $Version))
        "Payload"     = New-EmptyPayloadArchive -ModifiedTime $modifiedTime
        "Scripts"     = New-ScriptsArchive -PostinstallBytes $postinstallBytes -ModifiedTime $modifiedTime
    }

    $packageBytes = New-XarArchive -Files $files -CreationTime $BuildTime
    [System.IO.File]::WriteAllBytes($Path, $packageBytes)
}

Export-ModuleMember -Function New-FlatPackage, New-RootOnlyBom
