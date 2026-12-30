# Slurp - notes for Claude

Lists the links on a web page and downloads the ones picked. `Start.cmd` or `Start.ps1` (for PCs that block .cmd files; keep them the same) -> `app\Launch.ps1` -> `app\Server.ps1` (hidden localhost
server) + `app\ui\` (plain HTML/JS, no build step). `app\Slurp.ps1` finds links and downloads through Windows' curl.exe; it also
runs by itself as a plain window.

- Must work without admin rights, an installer, plugins or anything from the internet except the pages asked for and updates.
- PowerShell files stay ASCII and run on Windows PowerShell 5.1.
- **This repo is public.** Never commit names, emails, user paths, PC names, IP addresses or real links.
- **Every push to `main` that changes `app\` is a release** offered to installed copies (`app\Updater.ps1`), with the commit's first
  line as "what's new": write it for the person using the app, and run `node tests\test.mjs`, `node tests\test-find.mjs` and `tests\Test-Verify.ps1` first (side by side). Everything the app needs lives in
  `app\`, or in `$ReleaseTop`: a change elsewhere reaches nobody. Commit or push only when asked.
- `Slurp.lnk` is made by `tools\New-Shortcut.ps1`, never saved by Windows: that would put the PC's name and paths in it.
- `app\Verify.ps1` never calls a signed file Passed unless Windows trusts the certificate for signing software: it comes from the same
  place as the file, so its name alone proves nothing. What can't be confirmed is Not confirmed (`part`), never Passed and never Failed. A warning is
  only for what needs a look: a file with just a matching checksum is Checksum OK (`sum`), one that is absent is Not here (`none`).
- PGP (`app\Pgp.ps1`) has no such authority, so only keys the person added count; one found on a key server
  is shown for them to confirm, never added by itself. They are in `keys\` (ignored by git): never ship
  a key with the app or commit one. `tests\example-key.asc` is made up.
- A git checkout is never updated by the app. The copy people use is a folder without `.git`.
- `app\ui\palettes.css` is the same file as in Lab Configurator, and `style.css` follows its look: change them there first.
- The top bar is the same in all the user's apps (title, PC, permissions, Running as, updates, Help with a tour, Settings, Restart app, Quit); the
  model is Workstation Configurator. No admin rights is plain "Standard user" here, never a warning. A new place or feature gets a step in `tour.js`.
- `history.json` (scanned pages) and `keys\` belong to the person: beside `app\`, ignored by git, untouched by updates.
- `app\Find.ps1` searches the pages below an address: never outside it, one page at a time, and what was not looked at (limits, failures) is always
  said. Pages built with JavaScript are read by a hidden Edge with an empty profile, thrown away after: never the person's own profile or sign-ins.
- One server thread: anything slow (scan, folder window, GitHub) goes through `Start-Waiting`, so downloads keep moving.
- What belongs to this PC's browser (theme, folder, files at once) is in the cookie `slurp`: the port changes at each start.
