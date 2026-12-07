# Intune-Homebrew

**Deploy Homebrew apps to Macs with Microsoft Intune, from one PowerShell menu.**

Search Homebrew, tick the apps you want, press Enter. Intune-Homebrew builds a small
installer for every app, uploads it to Intune, creates the assignment groups and makes
sure Homebrew itself is on every Mac first. Homebrew then keeps the apps up to date.

- Runs on **Windows, Linux and macOS** - Windows PowerShell 5.1 or PowerShell 7.
- Needs **no Mac to build** - no Xcode, no `pkgbuild`, no Homebrew on your machine.
- **Every Homebrew cask** (GUI apps like Chrome, VS Code, Zoom) and **formula** (command-line tools like `sevenzip`).

<!-- VIDEO: 60-second overview - start the launcher, search "firefox", tick it, "Build and deploy", show the app appearing in the Intune portal. -->

---

## Contents

1. [How it works](#how-it-works)
2. [What you need](#what-you-need)
3. [Quick start](#quick-start)
4. [Step by step](#step-by-step)
5. [Without the menu (automation)](#without-the-menu-automation)
6. [Settings: config.json](#settings-configjson)
7. [What ends up in Intune](#what-ends-up-in-intune)
8. [What happens on the Mac](#what-happens-on-the-mac)
9. [Troubleshooting](#troubleshooting)
10. [Limits](#limits)
11. [Repository layout](#repository-layout)

---

## How it works

```
 Your PC (Windows / Linux / macOS)                    Microsoft Intune               Managed Mac
 ---------------------------------                    ----------------               -----------
 Start-IntuneHomebrew.ps1
   search Homebrew, tick apps
   build a small .pkg per app        ── upload ──▶   macOS app (PKG)     ── install ─▶  brew install --cask <app>
   (or a shell script per formula)                    shell scripts                     brew install <formula>
   deploy Homebrew prerequisites     ── upload ──▶   📦 App - Homebrew    ── run ─────▶  Command Line Tools + Homebrew
                                                      🔄 Update - Homebrew Apps ──────▶  brew upgrade, every day
```

The package that goes to Intune does not contain the app. It contains a short script that
asks **Homebrew** to install the app on the Mac. That keeps every package tiny (about 8 KB),
always installs the newest version, and lets Homebrew update the app later.

---

## What you need

**On your PC (the admin machine)**

| | |
|---|---|
| PowerShell | Windows PowerShell 5.1 or PowerShell 7 (any OS) |
| Graph module | `Microsoft.Graph.Authentication` (install command below) |
| Intune account | An account that may manage Intune apps, scripts and Entra groups - for example *Intune Administrator* |
| Permissions | Granted once at the first sign-in: `DeviceManagementApps.ReadWrite.All`, `DeviceManagementScripts.ReadWrite.All`, `Group.ReadWrite.All` |
| Internet | `formulae.brew.sh`, `raw.githubusercontent.com`, `graph.microsoft.com` |

**On the managed Macs**

| | |
|---|---|
| Hardware / OS | Apple Silicon, macOS 15 or newer (the official Homebrew installer supports nothing else) |
| Management | Enrolled in Intune |
| Internet | `github.com` (Homebrew installer) and the app vendors' download servers |

You do **not** need Homebrew, Xcode or a Mac on your admin machine.

---

## Quick start

```powershell
# 1. Get the tool
git clone https://github.com/Barg0/Intune-Homebrew.git
cd Intune-Homebrew

# 2. Install the Microsoft Graph sign-in module (once)
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser

# 3. Start the menu
./Start-IntuneHomebrew.ps1
```

On Windows, if scripts are blocked:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
Unblock-File -Path .\Start-IntuneHomebrew.ps1, .\modules\*.psm1
```

The menu opens:

```
        .  ~   .  ~            Intune-Homebrew
      .-~~~~~~~~~~~~~-.        menu    : Main
     ( ~   ~   ~   ~   )
      |~~~~~~~~~~~~~~~|--.     selected: none
      |  o     o    o |  |     config  : 0 apps in config.json
      |     o     o   |  |     intune  : not signed in
      |  o    o     o |  |     prereqs : not checked
      |     o    o    |  |
      |  o     o    o |--'     host    : my-pc
      |    o     o    |        user    : admin
      '---------------'        shell   : PS 7.6.9
  --------------------------------------------------------------

  What do you want to do?

  Apps
  > Search Homebrew and select apps

  Intune
    Check Homebrew prerequisites (read-only)
    Deploy Homebrew prerequisites (All devices)

    Exit
```

Keys: **Up/Down** move, **Enter** select, **Space** tick, **Backspace** back, **Esc** cancel.

---

## Step by step

### 1. Put Homebrew on every Mac (once)

Choose **Deploy Homebrew prerequisites (All devices)**. Your browser opens - sign in with your
Intune admin account. The tool creates two shell scripts in Intune and assigns them to
**All devices**:

| Intune script | What it does on the Mac |
|---|---|
| **📦 App - Homebrew** | Installs the Command Line Tools, then the official Homebrew installer (checked against its published SHA-256 and Gatekeeper; an unnotarized release passes only with a valid signature from the team id pinned in `TRUSTED_TEAM_IDS`) |
| **🔄 Update - Homebrew Apps** | Every day: upgrades all apps installed by Homebrew |

Run **Check Homebrew prerequisites** any time to see if the scripts in Intune still match the
repository - after you update the repository, deploy again and only changed scripts are
replaced.

<!-- VIDEO: Sign-in in the browser, "Deploy Homebrew prerequisites", the two scripts appearing under Devices > macOS > Scripts. -->

### 2. Find and tick your apps

Choose **Search Homebrew and select apps** and type a name, a word from the description or
the Homebrew token:

```
  Search Homebrew (name, token or description): chrome

  12 packages match 'chrome'
  Tick the apps to build. Casks (GUI apps) become PKG apps, formulae (CLI tools) shell scripts.

  > [x]  google-chrome                Google Chrome 157.0 - Web browser
    [ ]  google-chrome@beta           Google Chrome Beta 158.0 - Web browser
    [ ]  chromedriver                 [formula - shell script] ...
```

Search again to add more apps. **Review selection** lets you untick apps.

<!-- VIDEO: Searching "chrome", "7zip" and "visual studio", ticking three apps, Review selection. -->

### 3. Build and deploy

Choose **Build and deploy selected apps to Intune**. First you decide which apps get
assignment groups:

```
  Create assignment groups?
  Ticked: groups created (if missing) and assigned. Not ticked: uploaded without groups.

  > [x]  google-chrome        macOS - SW - RQ / AV - Google Chrome
    [ ]  visual-studio-code   macOS - SW - RQ / AV - Microsoft Visual Studio Code
```

Then the tool builds every app, makes sure the Homebrew prerequisites are current, and
uploads the apps:

```
[ o.k.  ] 📦 App - Homebrew: up to date, assigned to All devices.
[ run   ] Group 'macOS - SW - RQ - Google Chrome' missing - creating...
[ run   ] Google Chrome: not in Intune - creating PKG app...
[ run   ] Google Chrome: uploading Google_Chrome.pkg (encrypted)...
[ o.k.  ] Google Chrome: deployed (detection: receipt com.intune-homebrew.google-chrome).
```

**Build selected apps** only builds (into the `apps/` folder); the menu then offers
**Deploy built apps to Intune** so you can upload later in the same session.

<!-- VIDEO: The tick list, the deploy log, then the app in the Intune portal with icon, "Version: Homebrew" and its two groups. -->

### 4. Choose who gets the app

The groups are created **empty**. Add members in the Entra / Intune portal:

| Group | Assignment | Members |
|---|---|---|
| `macOS - SW - RQ - <App>` | **Required** - installed automatically | devices or users |
| `macOS - SW - AV - <App>` | **Available** - offered in Company Portal | users |

That's it. On the next check-in the Mac installs the app through Homebrew.

---

## Without the menu (automation)

```powershell
# Build one app into apps/<token>/ (no upload)
./Start-IntuneHomebrew.ps1 -Token firefox

# Build and deploy one app, prerequisites included
./Start-IntuneHomebrew.ps1 -Token firefox -Deploy

# Build and deploy every app listed in config.json
./Start-IntuneHomebrew.ps1 -Deploy

# Only deploy the Homebrew prerequisites (config.json lists no apps)
./Start-IntuneHomebrew.ps1 -Deploy

# Sign in without a browser (SSH, servers): prints a code for microsoft.com/devicelogin
./Start-IntuneHomebrew.ps1 -Deploy -UseDeviceCode

# Build the config.json list without the menu (scheduled tasks)
./Start-IntuneHomebrew.ps1 -NoMenu

# Use another settings file
./Start-IntuneHomebrew.ps1 -Deploy -ConfigPath ./config.prod.json
```

| Parameter | Meaning |
|---|---|
| `-Token <name>` | Build only this cask or formula, no menu |
| `-Deploy` | No menu; build, deploy prerequisites, deploy the apps |
| `-Update` | No menu; rebuild every cask app already in Intune and upload it again, even at the same version (use after a change to the install script). Assignments stay untouched. With `-Token`: only that app |
| `-NoMenu` | Build the `config.json` list without the menu |
| `-UseDeviceCode` | Sign in with a code instead of the browser |
| `-ConfigPath <file>` | Settings file (default: `config.json`) |

The exit code is `0` on success and `1` when any build or deploy failed - ready for CI.

---

## Settings: config.json

```json
{
  "apps": ["google-chrome", "firefox", "sevenzip"],
  "tenantId": "",
  "packageIdentifierPrefix": "com.intune-homebrew",
  "upgradeOnReinstall": false,
  "requireBrewTracking": true,
  "installTimeoutSeconds": 480,
  "forceRebuild": true,
  "createAssignmentGroups": true
}
```

| Setting | Meaning |
|---|---|
| `apps` | Homebrew tokens for `-Deploy` / `-NoMenu` and the "... from config.json" menu items |
| `tenantId` | Sign in to this tenant; empty = your home tenant |
| `packageIdentifierPrefix` | Start of each package's receipt id (`<prefix>.<token>`). Keep it equal to `RECEIPT_PREFIX` in `macos/update-brewapps.sh` |
| `upgradeOnReinstall` | When Intune re-runs an installed app's package, also upgrade it |
| `requireBrewTracking` | Report a failure when the app landed on disk but Homebrew did not register it |
| `installTimeoutSeconds` | Longest time one `brew install` may take on the Mac |
| `forceRebuild` | Rebuild packages that already exist in `apps/` |
| `createAssignmentGroups` | Without the menu: create and assign the RQ/AV groups for every app |

`true` / `false` must be written without quotes.

---

## What ends up in Intune

| Kind | Intune object | Name | Assigned to |
|---|---|---|---|
| Homebrew | Shell script | 📦 App - Homebrew | All devices |
| Updates | Shell script | 🔄 Update - Homebrew Apps | All devices |
| Cask (GUI app) | macOS app (PKG) | the app's name, e.g. *Google Chrome* | RQ / AV group (if ticked) |
| Formula (CLI tool) | Shell script | 📦 App - \<name\> | RQ group (if ticked) |

Every PKG app gets the app's icon, the version **Homebrew**, the pre-install check
`check-brew.sh` (blocks the install until Homebrew is installed; Intune retries) and **Ignore app version = Yes**.

**Running the tool again is safe.** Apps whose version is already in Intune are skipped, a
new version is uploaded into the same Intune app, and unchanged scripts are left alone.

---

## What happens on the Mac

**Installing an app (cask)**

1. Intune runs the pre-install check - until **📦 App - Homebrew** has finished it blocks the
   install, and Intune tries again on a later check-in.
2. The package runs `brew install --cask <app>` as the Mac's Homebrew user.
3. It checks the app really landed, then the Mac records the package receipt
   `com.intune-homebrew.<app>` - that is what Intune looks for to show **Installed**.

**Installing a formula** - the shell script waits for Homebrew (they start at the same time
on a new Mac), waits if another Homebrew process is busy, then installs.

**Updates** - **🔄 Update - Homebrew Apps** runs every day and upgrades everything Homebrew
installed. If a user deleted an app, it removes the app's receipt so Intune reinstalls it.

**Logs** - all in `/Library/Logs/intune-logs/`, one file per day, the newest 14 kept:

```
/Library/Logs/intune-logs/
├── apps/<app>/                 app installs (casks)
└── scripts/
    ├── app-homebrew/           Command Line Tools + Homebrew
    ├── app-<formula>/          formula installs
    ├── check-brew/             pre-install checks
    └── update-brewapps/        daily updates
```

```bash
# on the Mac
tail -f /Library/Logs/intune-logs/scripts/app-homebrew/$(date +%F).log
pkgutil --pkgs | grep intune-homebrew          # apps installed by this tool
```

<!-- VIDEO: A test Mac - Company Portal installs an app, Terminal shows the log and the receipt. -->

---

## Troubleshooting

| You see | Do this |
|---|---|
| `PowerShell module 'Microsoft.Graph.Authentication' is missing` | `Install-Module Microsoft.Graph.Authentication -Scope CurrentUser` |
| `Sign-in failed` | Use an Intune admin account; on a machine without a browser add `-UseDeviceCode` |
| `Graph ... failed: ... \| <reason>` | The text after `\|` is Microsoft's reason. Missing permissions: sign in again and accept the consent prompt |
| App stays *Failed* / *Pending* on the Mac | Read `/Library/Logs/intune-logs/apps/<app>/` and `scripts/check-brew/`. "Homebrew missing" means **📦 App - Homebrew** has not finished yet - it retries daily |
| `No user logged in` in the Homebrew log | The official Homebrew installer needs a logged-in user; it retries on the next run |
| An app in the search has no icon | Icons come from the [IntuneBrew](https://github.com/ugurkocde/IntuneBrew) collection; apps without one get Intune's default icon |
| Search finds nothing for "7zip" | Try other words - 7-Zip is the formula `sevenzip` |

Logs of the tool itself: `logs/` next to the script. Intune's own agent logs on the Mac:
`/Library/Logs/Microsoft/Intune/`.

---

## Limits

- **Apple Silicon with macOS 15+ only** - the official Homebrew installer has no Intel build.
- **Formulae have no icon and cannot be "Available"** - Intune shell scripts support neither.
- **Groups are created empty** - you decide who is a member.
- Status after a user deletes an app updates within about a day (daily update run + Intune check-in).

---

## Repository layout

| Path | What it is |
|---|---|
| `Start-IntuneHomebrew.ps1` | The launcher - menu and parameters |
| `config.json` | Settings |
| `modules/` | PowerShell modules (search, package builder, Intune upload, menu, logging) |
| `macos/` | Scripts that run on the Macs (Homebrew install, daily update, pre-install check) |
| `templates/` | Install scripts the builder fills in per app |
| `tests/Test-Modules.ps1` | Offline self-test: `./tests/Test-Modules.ps1` |
| `apps/`, `logs/` | Build output and tool logs (not committed) |
| `legacy/` | The original Mac-only builder, kept for reference |

---

## Credits

- [Homebrew](https://brew.sh) - the package manager doing the real work on every Mac.
- [IntuneBrew](https://github.com/ugurkocde/IntuneBrew) - app icons.
