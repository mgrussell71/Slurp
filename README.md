# Slurp

Lists every link on a web page, lets you filter them, and downloads the ones you pick, several at a time.
Works like DownThemAll, without a browser plugin, an installer or admin rights.

## Start

1. On this page, choose **Code**, then **Download ZIP**, and unzip it to a folder of your own.
2. Double-click **Start.cmd** in it. If Windows asks whether you trust the file, that is because it was downloaded.
   If script files are blocked or open in a text editor on the PC, double-click the shortcut **Slurp** (`Slurp.lnk`) instead. It only
   works from inside this folder: for the desktop or taskbar, make a shortcut of your own to
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\your folder\Start.ps1"`.
   Without the shortcut: right-click **Start.ps1** and choose **Run with PowerShell**. Or open PowerShell in the folder
   and type `powershell -ExecutionPolicy Bypass -File .\Start.ps1`.

The app opens in a window of its own (Edge) and stops
when you close it. It updates itself from this page after that (see Updates). It needs Windows 10 (1803) or later.

## Use

1. Type the page's address and choose **Scan page**. The box offers the last 30 pages you scanned (kept in `history.json`, in this copy
   only; delete one with the × beside it, or all in **Settings > Downloads**). Addresses with a sign-in or token in them are not kept.
2. Pick types (pdf, iso) or type a filter like `*.pdf;*.iso`, then check the files you want.
   Only files are listed, not links to folders and other pages: use **Find files** to look in those too.
3. Choose **Download**.

**Find files** looks through the pages below the address too. Choose kinds (Video, Virtual machines) or type names like
`*Simulator*.zip;*.isi`, how many levels of links to follow down (0 is that page only) and the most pages to read. It never leaves the pages
below that address, reads one page at a time, and lists only what matches, wherever the file itself is kept. It says so when it did not look at everything.

Links missing? Some pages build them with JavaScript: when a page shows no files, Slurp opens it in a hidden Edge and reads it again. Set
**Run JavaScript** to **Always** to do that for every page (a few seconds each). It can't press buttons, and streaming video has no file to link to.
If a page needs a sign-in, open it in your browser, press Ctrl+A then Ctrl+C, and choose **Paste copied page**. Files that need a sign-in themselves can't be downloaded this way.

The bar at the top is always in view: the PC and account Slurp runs on, updates, **Help** (a short tour, which also starts by itself the
first time), **Settings**, **Restart app** and **Quit**.

## Checking files

Downloads are checked when they finish, if the page also had something to check them with. Slurp offers to get those files too.
**Check files** does the same for a folder you already have; it only reads.

- **Checksum**: `name.sha256`, `.sha384`, `.sha512`, `.sha1` or `.md5`. Shows that the file is whole.
- **Signature**: `name.rsig` with the certificate `name.rcerts`, and the timestamp `name.rsig.tsr` if there is one. Shows who made it.
- **Signed appliance**: an `.ova` (or `.ova.signed`) that holds its own signature.
- **OneFS package**: an `.isi`, which ends with its own signature and timestamp.
- **PGP signature** (`.asc`, `.asc.signed`): needs the signer's public key. Slurp comes with none: a missing one is
  looked for on public key servers (only its fingerprint is sent), or import it in **Settings > PGP keys**. It counts once you confirm it. Compare the key's
  fingerprint with one from the signer before you trust it: anyone can put any name on a key. RSA keys only.

| | |
|---|---|
| **Passed** | signed, and Windows confirms who by, or it was signed with a PGP key you added. If the certificate expired since, a trusted timestamp has to show it was signed in time |
| **Checksum OK** | whole, but nothing came with it that shows who made it |
| **Not confirmed** | something is signed or listed, but Slurp could not settle it, such as a signer neither Windows nor your PGP keys can confirm. The details say what |
| **Not here** | its checksum or signature is in the folder, but the file itself isn't |
| **Failed** | the file is not the one the checksum or signature is of |

Windows may ask the certificate's maker online for a missing certificate or whether one was withdrawn. No OpenSSL needed.

## Good to know

- Stopped or closed halfway? Download the same link to the same folder again and it goes on where it stopped, if the
  website allows that. Until then the folder holds an `slurp_....part` file.
- The folder to save to is made if it isn't there yet, with the folders above it.
- A file whose name is already in the folder is not downloaded again, even if the website has a newer one.
- The app runs on Windows PowerShell. A PC where IT blocks scripts will block it too.

## Updates

The app asks this repository for a newer version each time it opens. The button in the top bar says **Up to date**, **Update
available**, or **Check for updates** when it is not known. Nothing is installed by itself: choose **Update now** in Settings.

- Only `app\`, `Start.cmd`, `Start.ps1`, `Slurp.lnk`, `README.md` and `LICENSE` are replaced. The version you had is kept as a zip in `backups\` (the newest 5):
  to go back, close the app and unzip one over the folder.
- A copy that was just downloaded as a zip doesn't know its version, so it offers an update once.
- PGP keys you added are in `keys\`, and an update leaves them alone. Copy that folder to take them to another copy of Slurp.
- From a command prompt: `Start.cmd -CheckUpdate` lists what's new, `Start.cmd -Update` installs it (`Start.ps1` takes the same).
- A git checkout is never updated by the app: use `git pull`.

## What is where

| | |
|---|---|
| `Start.cmd`, `Start.ps1`, `app\Launch.ps1` | start the app |
| `app\Server.ps1` | the local server, only reachable from this PC |
| `app\ui\` | the page; `palettes.css` is the same file as in Lab Configurator |
| `app\Verify.ps1` | checks checksums and signatures |
| `app\Pgp.ps1` | reads PGP keys, finds them on key servers, and checks PGP signatures |
| `app\Updater.ps1` | finds and installs updates |
| `app\Slurp.ps1` | finds links and downloads (used by the app). Also runs by itself, as a plain window that can sign in with a token or your Windows login |
| `Slurp.lnk`, `tools\New-Shortcut.ps1` | the shortcut, and what made it |
| `tests\test.mjs` | clicks through the real app: `node tests\test.mjs` |
| `tests\Test-Verify.ps1` | checks made-up signed files |
