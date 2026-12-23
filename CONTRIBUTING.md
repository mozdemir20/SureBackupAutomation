# Contributing

## Reporting a problem

Open an issue with the tool's version, the Veeam Backup & Replication version, what you did, what you
expected and what happened.

**Do not attach a diagnostic bundle to a public issue.** It holds no passwords, but it does hold the
names of your machines, labs, jobs and hosts. Quote the lines that matter, with names changed.

## Changing the code

1. For anything larger than a fix, open an issue first.
2. Fork, make a branch, keep the change to one subject.
3. Run the tests. They use a throw-away database and touch no Veeam server:

   ```powershell
   pwsh -NoProfile -File tests\Invoke-SbaTests.ps1
   ```

4. Say in the pull request what you tested on a real backup server, and with which version. A change
   to runs, labs or networks cannot be judged by the tests alone.

Good to know:

- PowerShell 7 only, and no new runtime downloads: the tool must work without internet access.
- A function called from another module must be listed in `FunctionsToExport` in `src\Sba.psd1`.
- A new file must be listed in `build\installer.iss`; the build stops when a module is not.
- Never put real customer, host or machine names in code, tests, comments or commit messages.

Contributions are accepted under the [MIT license](LICENSE).
