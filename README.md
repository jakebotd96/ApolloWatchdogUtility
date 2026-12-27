# Apollo watchdog: install and test

Ends the running Apollo app after a Moonlight client has been gone for 3 minutes, so the virtual display closes and your monitors come back. Plain PowerShell, nothing to install.

While it runs, a basic web page at http://localhost:8095/ shows status and the recent log, and lets you change the wait time, turn dry run on or off, pause, or close the running app now. Settings from the page are kept in `%LOCALAPPDATA%\ApolloWatchdog\settings.json`.

## 1. Put it in place
Copy `ApolloWatchdog.ps1` to `C:\Tools\ApolloWatchdog\` (any folder works; adjust paths below).

## 2. Save your Apollo web UI login (once)
Open PowerShell as your normal user (not admin):
```
powershell -ExecutionPolicy Bypass -File C:\Tools\ApolloWatchdog\ApolloWatchdog.ps1 -SetupCredential
```
Enter the username and password you use for Apollo's web page (https://localhost:47990). It's saved encrypted to your Windows account at `%LOCALAPPDATA%\ApolloWatchdog\apollo-cred.xml`.

## 3. Dry run test (closes nothing)
```
powershell -ExecutionPolicy Bypass -File C:\Tools\ApolloWatchdog\ApolloWatchdog.ps1 -DryRun
```
Then:
1. Start a stream from Moonlight. The window should stay quiet (client connected).
2. Kill the Moonlight connection without quitting the app (close Moonlight, or turn off wifi on the client).
3. Within about 15 s you should see "running with no client connected. Starting 3 min grace."
4. About 3 minutes later: "DRY RUN: would close app ...".
Ctrl+C to stop. Log: `%LOCALAPPDATA%\ApolloWatchdog\watchdog.log`.

Tip: set the wait to 1 minute on the web page while testing.

## 4. Live test
Same steps without `-DryRun`. After the grace period the app should close and your physical monitors should come back.

## 5. Run at logon (Task Scheduler)
In PowerShell (normal user):
```
$a = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Tools\ApolloWatchdog\ApolloWatchdog.ps1"'
$t = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'Apollo Watchdog' -Action $a -Trigger $t -Settings $s
```
It must run as your user, since the saved login only opens for that account. To remove: `Unregister-ScheduledTask -TaskName 'Apollo Watchdog'`.

## Updating to a new version of the script
1. Copy the new `ApolloWatchdog.ps1` over `C:\Tools\ApolloWatchdog\ApolloWatchdog.ps1`.
2. Stop the running copy and start the task again (PowerShell, normal user):
```
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object CommandLine -like '*ApolloWatchdog.ps1*' | ForEach-Object { Stop-Process -Id $_.ProcessId }
Start-ScheduledTask -TaskName 'Apollo Watchdog'
```
3. Open http://localhost:8095/ to check it's running. (Signing out and back in also works.)

## Web page from other devices (optional, off by default)
The page only answers on the gaming PC itself. To reach it from your phone or another PC on the LAN:
1. Change `$WebPrefix` at the top of the script to `'http://+:8095/'`.
2. Once, in an admin PowerShell: `netsh http add urlacl url=http://+:8095/ user=$env:USERNAME` and `New-NetFirewallRule -DisplayName 'Apollo Watchdog page' -Direction Inbound -Protocol TCP -LocalPort 8095 -Action Allow -Profile Private`.
3. Also add your PC's LAN address to the allowed hosts in `Invoke-Request` (the `$hostOk` line), or requests will get 403.

Risk: the page has no login, so anyone on your network could pause the watchdog or close the running app. Keep it localhost unless that's fine for your home network.

## Notes
- Only one copy runs at a time: a second copy sees the page's port in use, logs it and exits.
- The page refuses requests that come from other websites, so a web page open in your browser can't press its buttons for you.
- It only accepts Apollo's self-signed certificate for localhost addresses.
- If Apollo isn't running, the script logs it once and keeps waiting.
