#Requires -Version 7.0
<#
.SYNOPSIS
    Regenerates build\sba.ico -- the application icon carried by Setup, by
    Add/Remove Programs and by the Start menu and desktop shortcuts.

.DESCRIPTION
    The mark is the PRODUCT logo -- webui\logo.svg, the one in the console
    header and on the sign-in card: a ring broken into eight segments, six of
    them in the product gradient and two left grey, with a gradient tick
    inside it. The ring is the rotation this tool exists to perform, and the
    two grey segments are the part of the sweep still outstanding.

    It used to be drawn from webui\favicon.svg instead -- a rounded square
    filled with the gradient and a white tick. That is a second, older mark
    that survives only as the browser tab icon, so Setup, Add/Remove Programs
    and both shortcuts were carrying a symbol the product itself no longer
    shows anywhere a person looks.

    It is drawn here in GDI+ rather than converted from the SVG because
    nothing on a backup server can rasterise an SVG without an external tool,
    and a build that needs a tool nobody has is a build that quietly stops
    being reproducible. The geometry below is the SVG transcribed: viewBox 48,
    centre (24,24), ring radius 17 at stroke 5.2, segments every 45 degrees
    drawn for 34 of them, gradient #5847d6 -> #8b5cf6 -> #06b6d4 along
    (5,4)->(43,44), tick from (16.4,24.7) through (21.6,29.9) to (32.3,17.7).

    The eight segment angles are the SVG's arc endpoints resolved to GDI+
    degrees (clockwise from three o'clock, y down): 253, 298, 343, 28, 73,
    118, 163, 208 -- and the last two are the grey ones.

    The .ico it writes sits beside the installer script and is what an
    ordinary build consumes, so this never runs during a build. Run it only
    when the mark itself changes.

    Every image is stored as a 32-bit DIB, the 256 px one included. A PNG
    payload would be a third of the size and every Windows version this tool
    supports would read it, but the consumer that matters here is the icon
    parser inside ISCC, and DIB is the format it has always accepted.

.PARAMETER OutFile
    Where to write the icon. Defaults to sba.ico beside this script.
#>
[CmdletBinding()]
param(
    [string]$OutFile
)
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Drawing

if (-not $OutFile) {
    $OutFile = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'sba.ico'
}

# 20 and 40 are not vanity: Explorer list views and the taskbar at 125% and
# 150% scaling ask for exactly those, and without them Windows downsamples the
# 32 px image and the tick loses a limb.
$sizes = @(16, 20, 24, 32, 40, 48, 64, 128, 256)

function New-SbaMarkBitmap {
    <#
        Draws the mark at Size px. Rendered at a multiple of the target and
        reduced afterwards: GDI+ antialiasing on its own leaves the round caps
        of the tick ragged below 32 px, and a supersampled reduction does not.
    #>
    param([int]$Size)

    $factor = if ($Size -le 64) { 4 } else { 2 }
    $big    = $Size * $factor
    $k      = $big / 48.0

    $canvas = New-Object System.Drawing.Bitmap($big, $big, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g      = [System.Drawing.Graphics]::FromImage($canvas)
    try {
        $g.SmoothingMode   = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)

        # The product gradient, along the SVG's own axis (5,4) -> (43,44)
        # rather than corner to corner, so the hues land where the console
        # puts them.
        $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            (New-Object System.Drawing.PointF([single](5 * $k),  [single](4 * $k))),
            (New-Object System.Drawing.PointF([single](43 * $k), [single](44 * $k))),
            [System.Drawing.Color]::FromArgb(0x58, 0x47, 0xD6),
            [System.Drawing.Color]::FromArgb(0x06, 0xB6, 0xD4))
        try {
            $blend = New-Object System.Drawing.Drawing2D.ColorBlend(3)
            $blend.Colors = @(
                [System.Drawing.Color]::FromArgb(0x58, 0x47, 0xD6),
                [System.Drawing.Color]::FromArgb(0x8B, 0x5C, 0xF6),
                [System.Drawing.Color]::FromArgb(0x06, 0xB6, 0xD4))
            $blend.Positions = @([single]0.0, [single]0.52, [single]1.0)
            $grad.InterpolationColors = $blend

            # --- the ring -----------------------------------------------------
            #
            # Weights and the gap follow the same reasoning the tick already
            # used: hold the SVG's proportions where there are pixels to spend
            # and open them up where there are not. At 16 px the SVG's 5.2/48
            # stroke is 1.7 px and its 11-degree gaps are under one, so a
            # faithful ring is a grey smudge with a tick in it. Thicker strokes
            # and a longer sweep keep it reading as a segmented ring down to
            # the taskbar.
            $ringW = if ($Size -le 24) { 7.4 } elseif ($Size -le 32) { 6.2 } else { 5.2 }
            $sweep = if ($Size -le 24) { 40.0 } elseif ($Size -le 32) { 37.0 } else { 34.0 }

            $r    = 17.0 * $k
            $cx   = 24.0 * $k
            $cy   = 24.0 * $k
            $box  = New-Object System.Drawing.RectangleF(
                        [single]($cx - $r), [single]($cy - $r), [single](2 * $r), [single](2 * $r))
            # Centred on the 45-degree slots the SVG uses, so widening the
            # sweep eats into the gap symmetrically instead of rotating the
            # whole ring.
            $starts = @(253.0, 298.0, 343.0, 28.0, 73.0, 118.0, 163.0, 208.0)
            $grey   = [System.Drawing.Color]::FromArgb(0xD7, 0xDB, 0xEF)

            for ($n = 0; $n -lt $starts.Count; $n++) {
                # The last two segments are the outstanding part of the sweep.
                $pen = if ($n -ge 6) {
                    New-Object System.Drawing.Pen($grey, [single]($ringW * $k))
                } else {
                    New-Object System.Drawing.Pen($grad, [single]($ringW * $k))
                }
                try {
                    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                    $pen.EndCap   = [System.Drawing.Drawing2D.LineCap]::Round
                    $start = $starts[$n] - (($sweep - 34.0) / 2.0)
                    $g.DrawArc($pen, $box, [single]$start, [single]$sweep)
                } finally { $pen.Dispose() }
            }

            # --- tick -------------------------------------------------------
            # In the gradient, not white: the ring no longer carries a filled
            # background for a white tick to sit on.
            $tickW = if ($Size -le 24) { 6.0 } elseif ($Size -le 32) { 5.2 } else { 4.6 }
            $tpen = New-Object System.Drawing.Pen($grad, [single]($tickW * $k))
            try {
                $tpen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                $tpen.EndCap   = [System.Drawing.Drawing2D.LineCap]::Round
                $tpen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
                $g.DrawLines($tpen, [System.Drawing.PointF[]]@(
                    (New-Object System.Drawing.PointF([single](16.4 * $k), [single](24.7 * $k))),
                    (New-Object System.Drawing.PointF([single](21.6 * $k), [single](29.9 * $k))),
                    (New-Object System.Drawing.PointF([single](32.3 * $k), [single](17.7 * $k)))))
            } finally { $tpen.Dispose() }
        } finally { $grad.Dispose() }
    } finally { $g.Dispose() }

    if ($big -eq $Size) { return $canvas }

    $out = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g2  = [System.Drawing.Graphics]::FromImage($out)
    try {
        $g2.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g2.PixelOffsetMode   = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g2.CompositingMode   = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
        $g2.DrawImage($canvas, (New-Object System.Drawing.Rectangle(0, 0, $Size, $Size)))
    } finally { $g2.Dispose(); $canvas.Dispose() }
    return $out
}

function Get-SbaDibBytes {
    <#
        One icon image in the shape an .ico stores it: a BITMAPINFOHEADER whose
        height is doubled, the pixels bottom-up as BGRA, then the 1-bit AND
        mask. The mask is left all-zero -- for a 32-bit image the alpha channel
        is what Windows actually uses, and a mask that disagreed with it would
        only be a second, worse answer to the same question.
    #>
    param([System.Drawing.Bitmap]$Bitmap)

    $w = $Bitmap.Width
    $h = $Bitmap.Height

    $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
    $data = $Bitmap.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly,
                             [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $stride = $data.Stride
        $raw    = New-Object byte[] ($stride * $h)
        [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $raw, 0, $raw.Length)
    } finally { $Bitmap.UnlockBits($data) }

    $maskStride = [int]([Math]::Floor(($w + 31) / 32) * 4)
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    try {
        $bw.Write([uint32]40)          # biSize
        $bw.Write([int32]$w)           # biWidth
        $bw.Write([int32]($h * 2))     # biHeight -- colour rows plus mask rows
        $bw.Write([uint16]1)           # biPlanes
        $bw.Write([uint16]32)          # biBitCount
        $bw.Write([uint32]0)           # biCompression = BI_RGB
        $bw.Write([uint32]($w * $h * 4 + $maskStride * $h))
        $bw.Write([int32]0); $bw.Write([int32]0)
        $bw.Write([uint32]0); $bw.Write([uint32]0)

        for ($y = $h - 1; $y -ge 0; $y--) {
            $bw.Write($raw, $y * $stride, $w * 4)
        }
        $bw.Write((New-Object byte[] ($maskStride * $h)))
        $bw.Flush()
        return $ms.ToArray()
    } finally { $bw.Dispose(); $ms.Dispose() }
}

# --- assemble ----------------------------------------------------------------
$images = foreach ($s in $sizes) {
    $bmp = New-SbaMarkBitmap -Size $s
    try   { [pscustomobject]@{ Size = $s; Bytes = (Get-SbaDibBytes -Bitmap $bmp) } }
    finally { $bmp.Dispose() }
}

$fs = [System.IO.File]::Create($OutFile)
$bw = New-Object System.IO.BinaryWriter($fs)
try {
    $bw.Write([uint16]0)                  # reserved
    $bw.Write([uint16]1)                  # type 1 = icon
    $bw.Write([uint16]$images.Count)

    # A 6-byte header, then one 16-byte directory entry each, then the payloads.
    $offset = 6 + 16 * $images.Count
    foreach ($img in $images) {
        $dim = if ($img.Size -ge 256) { 0 } else { $img.Size }   # 256 is encoded as 0
        $bw.Write([byte]$dim)             # width
        $bw.Write([byte]$dim)             # height
        $bw.Write([byte]0)                # palette entries -- none, it is 32-bit
        $bw.Write([byte]0)                # reserved
        $bw.Write([uint16]1)              # planes
        $bw.Write([uint16]32)             # bits per pixel
        $bw.Write([uint32]$img.Bytes.Length)
        $bw.Write([uint32]$offset)
        $offset += $img.Bytes.Length
    }
    # The cast is load-bearing. Read back off a PSCustomObject property the
    # array arrives wrapped, PowerShell then resolves Write() to the Byte
    # overload instead of the Byte[] one, and every image is written as a
    # single byte -- a 159-byte .ico whose directory still claims 380 KB of
    # payload, which no viewer reports as malformed. It just shows nothing.
    foreach ($img in $images) { $bw.Write([byte[]]$img.Bytes) }
} finally { $bw.Dispose(); $fs.Dispose() }

$kb = [Math]::Round((Get-Item $OutFile).Length / 1KB, 1)
Write-Host ('Wrote {0} ({1} KB, {2} sizes: {3})' -f $OutFile, $kb, $images.Count, ($sizes -join ', '))
