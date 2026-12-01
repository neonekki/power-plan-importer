@echo off
setlocal
set "SELF=%~f0"

:: Self-elevate (keeps a dragged-in .pow path)
fltmc >nul 2>&1 || (
    if "%~1"=="" (set "ARG=") else (set ARG="%~1")
    powershell -NoProfile -Command "if($env:ARG){Start-Process -Verb RunAs -FilePath $env:SELF -ArgumentList $env:ARG}else{Start-Process -Verb RunAs -FilePath $env:SELF}"
    exit /b
)

:: Optional: drag and drop a .pow onto this file, otherwise a picker opens
set "POW=%~1"
powershell -NoProfile -ExecutionPolicy Bypass -STA -Command "$s=[IO.File]::ReadAllText($env:SELF); iex $s.Substring($s.IndexOf('#PS'+'BEGIN'))"
exit /b
#PSBEGIN
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

$Title = 'Power Plan Importer'
$Hive  = 'PowImportTemp'
$Base  = 'SYSTEM\CurrentControlSet\Control\Power\PowerSettings'
$script:NativeExit = 0

function Show-Msg([string]$Text, [string]$Icon = 'Information') {
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, 'OK', $Icon)
}

function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & $Exe @Arguments 2>&1 | Out-String
    $script:NativeExit = $LASTEXITCODE
    $ErrorActionPreference = $old
    return $out
}

function Unload-Hive {
    for ($i = 0; $i -lt 20; $i++) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        [void](Invoke-Native 'reg.exe' @('unload', "HKLM\$Hive"))
        if ($script:NativeExit -eq 0) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# Registry editor that opens keys with backup/restore semantics, so keys inside
# a .pow whose ACLs deny access (even to admins) can still be read and edited.
$PowEditSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class PowEdit
{
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegOpenKeyEx(IntPtr h, string sub, int opt, int sam, out IntPtr res);
    [DllImport("advapi32.dll")]
    static extern int RegCloseKey(IntPtr h);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegEnumKeyEx(IntPtr h, int idx, StringBuilder name, ref int len, IntPtr r, IntPtr c, IntPtr cl, IntPtr t);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegEnumValue(IntPtr h, int idx, StringBuilder name, ref int len, IntPtr r, IntPtr type, IntPtr d, IntPtr dl);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegQueryValueEx(IntPtr h, string name, IntPtr r, out int type, byte[] data, ref int len);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern int RegSetValueEx(IntPtr h, string name, int r, int type, byte[] data, int len);
    [DllImport("ntdll.dll")]
    static extern int NtDeleteKey(IntPtr h);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool OpenProcessToken(IntPtr p, int access, out IntPtr token);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool LookupPrivilegeValue(string sys, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TOKEN_PRIVILEGES np, int len, IntPtr prev, IntPtr ret);
    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct TOKEN_PRIVILEGES { public int Count; public long Luid; public int Attr; }

    const int BACKUP_RESTORE = 4;
    const int ALL_ACCESS = 0xF003F;

    static string BasePath;
    static IntPtr LM = new IntPtr(unchecked((int)0x80000002));
    public static List<string> Removed = new List<string>();
    public static int Converted = 0;

    static void Enable(string priv)
    {
        IntPtr tok; long luid;
        if (!OpenProcessToken(GetCurrentProcess(), 0x28, out tok)) return;
        if (LookupPrivilegeValue(null, priv, out luid))
        {
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
            tp.Count = 1; tp.Luid = luid; tp.Attr = 2;
            AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        }
        CloseHandle(tok);
    }

    static int Open(IntPtr parent, string sub, out IntPtr h)
    {
        return RegOpenKeyEx(parent, sub, BACKUP_RESTORE, ALL_ACCESS, out h);
    }

    static bool Exists(string path)
    {
        IntPtr h;
        if (RegOpenKeyEx(LM, path, BACKUP_RESTORE, 0x20019, out h) == 0) { RegCloseKey(h); return true; }
        return false;
    }

    static bool Defined(string parent, string name)
    {
        return Exists(BasePath + "\\" + parent + "\\" + name) || Exists(BasePath + "\\" + name);
    }

    static List<string> SubKeys(IntPtr key)
    {
        List<string> list = new List<string>();
        for (int i = 0; ; i++)
        {
            StringBuilder sb = new StringBuilder(256);
            int len = 256;
            if (RegEnumKeyEx(key, i, sb, ref len, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) != 0) break;
            list.Add(sb.ToString());
        }
        return list;
    }

    static bool HasValues(IntPtr key)
    {
        StringBuilder sb = new StringBuilder(16384);
        int len = 16384;
        return RegEnumValue(key, 0, sb, ref len, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) == 0;
    }

    static byte[] Query(IntPtr key, string name, out int type)
    {
        int len = 0;
        type = 0;
        if (RegQueryValueEx(key, name, IntPtr.Zero, out type, null, ref len) != 0) return null;
        byte[] data = new byte[len];
        if (RegQueryValueEx(key, name, IntPtr.Zero, out type, data, ref len) != 0) return null;
        return data;
    }

    static void Walk(IntPtr key, string parentName)
    {
        foreach (string name in SubKeys(key))
        {
            IntPtr k;
            if (Open(key, name, out k) != 0) continue;

            int t1, t2;
            byte[] ac = Query(k, "ACSettingIndex", out t1);
            byte[] dc = Query(k, "DCSettingIndex", out t2);

            if (ac != null || dc != null)
            {
                if (!Defined(parentName, name))
                {
                    NtDeleteKey(k);
                    RegCloseKey(k);
                    Removed.Add(parentName + "\\" + name);
                    continue;
                }
                Fix(k, "ACSettingIndex", ac, t1);
                Fix(k, "DCSettingIndex", dc, t2);
            }

            Walk(k, name);

            if (SubKeys(k).Count == 0 && !HasValues(k)) NtDeleteKey(k);
            RegCloseKey(k);
        }
    }

    static void Fix(IntPtr k, string name, byte[] data, int type)
    {
        if (data == null || type != 3) return;   // 3 = REG_BINARY
        byte[] b = new byte[4];
        Array.Copy(data, b, Math.Min(4, data.Length));
        if (RegSetValueEx(k, name, 0, 4, b, 4) == 0) Converted++;   // 4 = REG_DWORD
    }

    public static string Run(string hive, string basePath)
    {
        BasePath = basePath;
        Enable("SeBackupPrivilege");
        Enable("SeRestorePrivilege");
        IntPtr root;
        int e = Open(LM, hive, out root);
        if (e != 0) return "Could not open mounted hive (error " + e + ")";
        Walk(root, hive);
        RegCloseKey(root);
        return null;
    }
}
'@

# ---- Pick the file ----
$src = $env:POW
if ([string]::IsNullOrWhiteSpace($src)) {
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true; $owner.ShowInTaskbar = $false; $owner.Opacity = 0
    $owner.StartPosition = 'CenterScreen'
    $owner.Show()
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title  = 'Select a power plan (.pow) to import'
    $dlg.Filter = 'Power plan (*.pow)|*.pow|All files (*.*)|*.*'
    $dlg.InitialDirectory = [Environment]::GetFolderPath('UserProfile') + '\Downloads'
    $dlg.CheckFileExists = $true
    $res = $dlg.ShowDialog($owner)
    $owner.Close()
    if ($res -ne 'OK') { exit }
    $src = $dlg.FileName
}
if (-not (Test-Path -LiteralPath $src -PathType Leaf)) {
    Show-Msg "File not found:`n$src" 'Error'; exit
}
$src = (Resolve-Path -LiteralPath $src).Path

# ---- Work on a temp copy (never touch the original) ----
$work = Join-Path $env:TEMP ('powimport_' + [guid]::NewGuid().ToString('N') + '.pow')
function Fresh-Copy {
    Copy-Item -LiteralPath $src -Destination $work -Force
    (Get-Item -LiteralPath $work).Attributes = 'Normal'
}
Fresh-Copy

# ---- Prepare: strip undefined settings, normalize REG_BINARY -> REG_DWORD ----
$prepNote  = ''
$removed   = @()
$converted = 0

[void](Invoke-Native 'reg.exe' @('unload', "HKLM\$Hive"))   # clear any stale mount
[void](Invoke-Native 'reg.exe' @('load', "HKLM\$Hive", $work))
if ($script:NativeExit -ne 0) {
    $prepNote = "`n`nCould not open the file as a registry hive, imported it unmodified."
} else {
    $failed = $null
    try {
        Add-Type -TypeDefinition $PowEditSource -Language CSharp
        $failed = [PowEdit]::Run($Hive, $Base)
        $removed   = [PowEdit]::Removed.ToArray()
        $converted = [PowEdit]::Converted
    } catch {
        $failed = $_.Exception.Message
    }
    Start-Sleep -Milliseconds 300
    if (-not (Unload-Hive)) {
        Show-Msg "Could not unload the temporary hive HKLM\$Hive.`nReboot, or run:  reg unload HKLM\$Hive" 'Error'
        exit
    }
    if ($failed) {
        $prepNote = "`n`nPreparation failed ($failed), imported the original file instead."
        $removed = @(); $converted = 0
        Fresh-Copy
    }
}

# ---- Import (new GUID so it never collides with an existing plan) ----
$guid = [guid]::NewGuid().ToString()
$out  = Invoke-Native 'powercfg.exe' @('/import', $work, $guid)
if ($script:NativeExit -ne 0) {
    Remove-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue
    Show-Msg "powercfg /import failed:`n`n$($out.Trim())$prepNote" 'Error'; exit
}

# ---- Activate ----
[void](Invoke-Native 'powercfg.exe' @('/setactive', $guid))
$active = ($script:NativeExit -eq 0)
Remove-Item -LiteralPath $work -Force -ErrorAction SilentlyContinue

$name = ''
$m = [regex]::Match((Invoke-Native 'powercfg.exe' @('/list')), [regex]::Escape($guid) + '\s+\((.+?)\)')
if ($m.Success) { $name = $m.Groups[1].Value }

$msg = "Imported: $name`nGUID: $guid`nActive: " + $(if ($active) { 'yes' } else { 'no (activate it manually)' })
$msg += "`n`nSettings removed (not defined on this PC): $($removed.Count)"
$msg += "`nValues converted to REG_DWORD: $converted"
if ($removed.Count -gt 0) {
    $msg += "`n`n" + (($removed | Select-Object -First 12) -join "`n")
    if ($removed.Count -gt 12) { $msg += "`n..." }
}
$msg += $prepNote
Show-Msg $msg $(if ($active) { 'Information' } else { 'Warning' })
