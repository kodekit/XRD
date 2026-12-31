# Prepares a throwaway Windows machine for the RDP test: a local test user and a script that runs in the session.
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Run this only on a GitHub runner.' }
$password = ConvertTo-SecureString 'Remote-Pw-2026!' -AsPlainText -Force
New-LocalUser xrd -Password $password -PasswordNeverExpires | Out-Null
Add-LocalGroupMember 'Remote Desktop Users' xrd
New-Item -ItemType Directory -Force C:\xrd | Out-Null
icacls C:\xrd /grant 'Everyone:(OI)(CI)F' | Out-Null
@'
Start-Process notepad
Start-Process cmd -ArgumentList '/k title XRD-Test & set /p x=type: & call echo %x%>C:\xrd\typed.txt'
$last = ''
for ($i = 0; $i -lt 90; $i++) {
  $t = Get-Clipboard -Raw
  if ($t -and $t -ne $last) { [IO.File]::WriteAllText('C:\xrd\clip.txt', $t); $last = $t; if ($t -like 'Von XRD*') { Start-Sleep 2; $last = "Von Windows $([char]0x20AC)$([char]0xFC)"; Set-Clipboard $last } }
  Start-Sleep 1
}
'@ | Set-Content -Encoding utf8 C:\xrd\session.ps1
'powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\xrd\session.ps1' | Set-Content -Encoding ascii 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp\xrd.cmd'
New-NetFirewallRule -DisplayName 'XRD test' -Direction Inbound -Protocol TCP -LocalPort 3389 -Action Allow | Out-Null
