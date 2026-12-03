# The start.ps1 banner: INKLING in block letters, with MIA AI LAB under it. Dot-sourced by start.ps1, which sets M, D and R.
# (The Linux banner.sh is the same text; PowerShell prints it through the console's UTF-8 output so the box drawing lands.)
function Banner {
    $m = if ($M) { $M } else { '' }
    $d = if ($D) { $D } else { '' }
    $r = if ($R) { $R } else { '' }
    Write-Host $m -NoNewline
    Write-Host @'
  ██╗███╗   ██╗██╗  ██╗██╗     ██╗███╗   ██╗ ██████╗
  ██║████╗  ██║██║ ██╔╝██║     ██║████╗  ██║██╔════╝
  ██║██╔██╗ ██║█████╔╝ ██║     ██║██╔██╗ ██║██║  ███╗
  ██║██║╚██╗██║██╔═██╗ ██║     ██║██║╚██╗██║██║   ██║
  ██║██║ ╚████║██║  ██╗███████╗██║██║ ╚████║╚██████╔╝
  ╚═╝╚═╝  ╚═══╝╚═╝  ╚═╝╚══════╝╚═╝╚═╝  ╚═══╝ ╚═════╝
'@
    Write-Host "$d  Inkling 2 Mini · TensorFold · RTX Spark · Windows$r"
    Write-Host "$m  M I A   A I   L A B$r"
}
