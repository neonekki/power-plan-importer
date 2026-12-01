# Power Plan Importer

One-click repair and import for Windows power plans (`.pow`) that Windows cumulative updates (or a different Windows build) broke.

Drag a `.pow` onto **`Power-Plan-Importer.bat`**, or double-click it and pick a file. It repairs a temporary copy, imports it under a fresh GUID, activates it, and shows exactly what it had to change.

## Why

`powercfg /export` saves a power plan as a registry hive. Importing that file on another build - or after a cumulative update - often fails, even though the file itself is fine:

- The plan references power settings that do not exist on this PC (newer or older build, OEM-only settings, removed features). `powercfg` validates every setting and rejects the whole import.
- Some exports store `ACSettingIndex` / `DCSettingIndex` as `REG_BINARY` instead of `REG_DWORD`. The numbers are right, the type is not, and the plan imports with dead settings.
- The hive can carry ACLs that deny access even to administrators, so ordinary registry tools cannot open the keys.

The plan is usually not corrupt - it is just written for a different machine. This tool makes it valid for this one.

## What it does

1. Self-elevates through UAC, keeping a dragged-in `.pow` path.
2. Works on a copy in `%TEMP%`; the original file is never touched.
3. Mounts the copy as a temporary hive, `HKLM\PowImportTemp`.
4. Repairs it:
   - **Drops settings this PC does not define**, because one unknown GUID is enough to make `powercfg /import` reject the plan.
   - **Converts `ACSettingIndex` / `DCSettingIndex` from `REG_BINARY` to `REG_DWORD`** when an export has the wrong type.
   - **Deletes keys left empty** after the cleanup.
   - **Reads and edits keys with restrictive ACLs** by opening them with backup/restore semantics and enabling `SeBackupPrivilege` / `SeRestorePrivilege`.
5. Unloads the hive and imports with `powercfg /import <file> <new-guid>`. A brand-new GUID means it can never collide with an existing plan.
6. Activates the plan with `powercfg /setactive`.
7. Shows the plan name, GUID, active state, and the number of settings removed and values converted (the first 12 removed paths are listed).
8. Falls back to importing the unmodified file if the mount or repair step fails, and says so.

## What it fixes

| Problem | Fix |
| --- | --- |
| Setting GUID not present on this build | Removed (and listed) |
| `ACSettingIndex` / `DCSettingIndex` stored as `REG_BINARY` | Converted to `REG_DWORD` |
| Hive ACLs block access | Opened with backup/restore privileges |
| Plan GUID already exists | Imported under a fresh GUID |
| Empty keys after cleanup | Removed |

## Requirements

- Windows 10 or 11
- Administrator (the script elevates itself)
- The built-in `powercfg.exe` and `reg.exe`
- A `.pow` exported with `powercfg /export` or Power Options → **Export power plan**

## Usage

1. Download `Power-Plan-Importer.bat`.
2. Either drag a `.pow` file onto it, or double-click it and select the file.
3. Approve the UAC prompt.
4. Read the result dialog.

The imported plan is activated immediately. You can switch plans normally afterwards.

## Notes and limitations

- Settings the current Windows build does not know are dropped on purpose. They cannot work on this PC; the dialog tells you which ones.
- Every import gets a new GUID, so importing the same file twice creates two plans with the same name. Delete extras in Power Options.
- The plan keeps the name stored inside the `.pow`.
- A file that is not a valid registry hive is passed to `powercfg` unchanged; `powercfg` reports its own error.
- If a previous run left `HKLM\PowImportTemp` mounted, the script unloads it first. If Windows will not release it after about 10 seconds, it stops and asks you to reboot (or run `reg unload HKLM\PowImportTemp`).
- Self-elevating scripts that edit registry hives can trip antivirus heuristics. The file is plain text: the batch header, the PowerShell and the embedded C# helper are all readable.

## How it works

- It is a batch/PowerShell polyglot. The batch part handles elevation, then reads its own file and passes everything from `#PSBEGIN` to `iex`. One file, no installer, no extra scripts.
- Elevation is detected with `fltmc`, which only works in an elevated shell. If needed, the script relaunches itself through `Start-Process -Verb RunAs`.
- The repair helper is C# compiled at runtime with `Add-Type`, using `RegOpenKeyEx` with `REG_OPTION_BACKUP_RESTORE` and `NtDeleteKey` so ACLs and validation do not get in the way.
- A mounted hive can fail to unload while handles are open, so unloading is retried (20 tries, 500 ms apart, with a GC between tries).
- After importing, the script reads `powercfg /list` back to resolve the plan's display name.

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| "Could not unload the temporary hive" | Reboot, or run `reg unload HKLM\PowImportTemp` as admin |
| `powercfg /import failed` | The `.pow` is corrupt or not a power plan export; try exporting it again on the source PC |
| Plan imports but a setting is missing | It was listed as removed; that setting does not exist on this Windows build |
| SmartScreen blocks the file | More info → Run anyway (the script is unsigned) |

## License

MIT - see [LICENSE](LICENSE).
