# rdmesh: remote desktop between every pair of your computers

Your old setup let **one Windows PC view one Ubuntu PC** (Tailscale + SSH tunnel +
x11vnc + TightVNC). rdmesh turns that into a **mesh**: with N computers, *any* of them
can view *any* other, with **no passwords**, and adding a computer is one script.

```
            Tailscale (works across networks/locations)
   ┌──────────────┐        ┌──────────────┐        ┌──────────────┐
   │  ubuntu-pc   │◄──────►│  home-win    │◄──────►│  lab-pc      │  ... N machines
   │ x11vnc       │  SSH   │ TightVNC Srv │  SSH   │ x11vnc       │
   │ + viewer     │ tunnel │ + viewer     │ tunnel │ + viewer     │
   └──────────────┘        └──────────────┘        └──────────────┘
   every VNC server listens on 127.0.0.1 only -> reachable only through SSH with the mesh key
```

---

## 1. What's in this folder

| Path | What it is |
|---|---|
| `rdmesh` | Setup + Linux command (`bash rdmesh setup`, `rdmesh connect`, `share on`, `sync`, ...) |
| `rdmesh.ps1` | Setup + Windows 10/11 command (`rdmesh.ps1 setup`, same subcommands as Linux) |
| `machines.conf` | The list of computers (filled in automatically) |
| `keys/` | **Created by the first setup.** The shared mesh SSH key. Treat it like a password. |

---

## 2. How to run it

### 2.1 First machine (any machine, Ubuntu or Windows)

**Ubuntu** - open a terminal *on the desktop* (not over SSH), `cd` into this folder, and run:

```bash
bash rdmesh setup                 # machine name = hostname
bash rdmesh setup --name lab-pc   # or choose the name
```

It asks for your sudo password once, and for a Tailscale login if this machine isn't
logged in yet.

**Windows** - open PowerShell or Command Prompt in this folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File rdmesh.ps1 setup                 # machine name = hostname
powershell -ExecutionPolicy Bypass -File rdmesh.ps1 setup -Name home-win  # or choose the name
```

It automatically asks for administrator rights (UAC) and installs `rdmesh` into your user profile.

Because there is no `keys/` folder yet, this first setup **creates the mesh key in
`keys/`** and adds this machine to `machines.conf` (both inside this folder).

> `machines.conf` already contains your existing Ubuntu PC as `ubuntu-pc`
> (`100.84.224.109`, user `hacker2005`). When you run setup on that PC it recognises
> itself by its Tailscale IP. Rename the line before the first run if you want another name.

### 2.2 Every other machine

> **Use the folder from the FIRST machine** - the one that now contains `keys/`. A fresh
> download of rdmesh has no `keys/`; if someone runs setup from that, setup stops and
> asks for the key (older versions silently made a second key, and that machine could
> never see the others).

1. **Copy this whole folder - including `keys/` - to the next machine.** USB stick,
   `scp`, or Taildrop (`tailscale file cp`) all work. Don't email it or put it on a
   public drive: `keys/` is your master key.
2. Run setup there exactly as in 2.1.

Setup installs the key, adds the machine to the list, and runs `rdmesh sync`, which
tells every other machine about the new one. **No password for any other machine is
ever asked.** It also writes the updated list back into the folder, so the folder you
carry always knows everyone.

> Even if you carry an old copy of the folder, or several people run setup **at the same
> time**, nothing is lost: `sync` *exchanges* lists with every machine it can reach (each
> side merges the other's list, nothing is ever overwritten) and also contacts every
> machine it learns about on the way, so all lists end up identical.

### 2.3 Check that every pair works

On any machine:

```bash
rdmesh check --all
```

```
ubuntu-pc -> home-win          OK    (sharing on)
ubuntu-pc -> lab-pc            OK    (sharing off)
home-win -> ubuntu-pc          OK    (sharing off)
...                            (one line per ordered pair)
```

### 2.4 Daily use

| Hotkey (both OSes) | Does |
|---|---|
| **Ctrl+Alt+C** | Connect: pick a machine from a list, its screen opens |
| **Ctrl+Alt+D** | Disconnect everything |
| **Ctrl+Alt+S** | Start sharing *this* screen |
| **Ctrl+Alt+X** | Stop sharing *this* screen |

**A machine can only be viewed while it is sharing.** Someone sitting at that machine
presses **Ctrl+Alt+S** first; until then every connection attempt is refused with
"*X is not sharing its screen*". **Ctrl+Alt+X** stops sharing and cuts off anyone
watching. Nothing shares by itself - not after setup, not after a reboot. (Only for an
unattended machine that nobody sits at, you can set `ALLOW_REMOTE_START=yes` in *its*
`mesh.conf`, which lets a connection start sharing there.) Hotkeys always act on the
machine you are physically using; set `NOTIFY=yes` if you want desktop notifications.

Terminal commands (any terminal on Linux; a **new** terminal on Windows):

```bash
rdmesh list                # all machines (+ the local tunnel port for each)
rdmesh connect lab-pc      # connect without the menu
rdmesh disconnect lab-pc   # close one connection (no name = all)
rdmesh share on | off      # same as Ctrl+Alt+S / Ctrl+Alt+X
rdmesh status              # sharing? desktop Xorg/Wayland? hotkeys? open tunnels?
rdmesh check [--all]       # test connections from here (or every pair)
rdmesh sync [--force]      # share machines.conf with every machine
```

### 2.5 Adding a machine later
Copy the folder to it, run setup. Done - the other machines learn about it through sync.

### 2.6 Removing a machine
On any machine: delete its line from `~/.rdmesh/machines.conf`
(Windows: `%USERPROFILE%\.rdmesh\machines.conf`), then run `rdmesh sync --force`.
(`--force` pushes your list as-is; a normal sync only ever *adds* machines.)

### 2.7 Adding other people's computers
Two things must be true for everyone to see (and reach) everyone:

1. **One Tailscale network.** Every computer must be in *your* tailnet. In the Tailscale
   admin console go to **Users -> Invite users** and send each person the invite link
   (the free Personal plan allows 6 users). They accept it, then on their computer:
   `sudo tailscale logout && sudo tailscale up` and pick *your* network when logging in.
   Check: `tailscale status` on each computer must list all the other computers.
2. **One mesh key.** Everyone needs the same `keys/` folder - the one created on the
   first machine (it's also in `~/.ssh/rdmesh_ed25519` + `.pub` on every machine already
   in the mesh). Each person puts those two files into the `keys/` folder of their
   rdmesh folder and runs setup (again, if they already ran it).

Then `rdmesh list` on any computer shows everyone, and `rdmesh check --all` tests every
pair. Someone was offline? Run `rdmesh sync` on any computer later.

**Before you hand out `keys/`, read section 7**: it is more than a screen-sharing key.

### 2.8 Coming from the old 2-machine setup
- **Windows:** delete the old shortcuts for `connect.bat` / `disconnect.bat` - they use
  the same Ctrl+Alt+C / Ctrl+Alt+D hotkeys and would fight with the new ones (setup
  lists any it finds). PuTTY/plink is no longer used.
- **Ubuntu:** `~/start_s.sh` and `~/stop_s.sh` are no longer used. Your old
  `~/.xbindkeysrc` is saved as `~/.xbindkeysrc.before-rdmesh`.

---

## 3. How a connection works

When you connect from A to B:

1. A asks B over SSH (using the mesh key) whether B is sharing. If nobody at B has
   pressed Ctrl+Alt+S, B refuses and the connection stops here. If B is sharing - x11vnc
   (Ubuntu) or the TightVNC service (Windows), listening on **127.0.0.1 only** - B
   replies with its port.
2. A opens an SSH tunnel: local `127.0.0.1:<15900+N>` -> B's `127.0.0.1:5900`.
   Every machine gets its **own** local port (shown by `rdmesh list`), so you can view
   several machines at once, and a machine that is itself sharing on 5900 never ends up
   looking at its own screen.
3. As soon as the tunnel is really listening (no fixed sleep), A opens the viewer
   (TigerVNC on Ubuntu, TightVNC Viewer on Windows) on that port.

**Why there are no passwords:** the first setup creates one SSH key (`keys/`). Every
setup installs it *and* marks it trusted, so every machine accepts every other.
`BatchMode=yes` makes ssh fail immediately with a clear reason instead of ever waiting
on a hidden password prompt.

---

## 4. Configuration

`mesh.conf` (created by setup at `~/.rdmesh/mesh.conf` or
`%USERPROFILE%\.rdmesh\mesh.conf` - edit the installed copy):

| Setting | Default | Meaning |
|---|---|---|
| `VNC_PORT` | 5900 | Port of this machine's VNC server (127.0.0.1 only). Machines may differ - each reports its own port. |
| `TUNNEL_BASE_PORT` | 15900 | Local tunnel ports are BASE+1, BASE+2, ... (one per machine in the list) |
| `TUNNEL_WAIT` | 20 | Windows: max seconds to wait for a tunnel |
| `ALLOW_REMOTE_START` | no | `no` = this machine can be viewed only after someone at it presses Ctrl+Alt+S. `yes` = a connection may start sharing here (unattended machines only) |
| `NOTIFY` | no | `yes` = desktop notifications on connect / disconnect / share on / off (errors always pop up) |
| `FORCE_XORG` | yes | Ubuntu: if you're on Wayland, setup switches GDM to Xorg |
| `HOTKEY_*` | control+alt+... | Ubuntu hotkeys (xbindkeys syntax) |
| `WIN_HOTKEY_*` | CTRL+ALT+... | Windows hotkeys (shortcut syntax) |
| `LINUX_VIEWER` / `WIN_VIEWER` | auto | Viewer program; `auto` finds TigerVNC / TightVNC |

After changing a hotkey, re-run setup on that machine (`rdmesh setup` on Linux, or
`powershell -ExecutionPolicy Bypass -File rdmesh.ps1 setup` on Windows). Re-running setup is always safe.

`machines.conf` - one line per machine: `NAME  OS  HOST  USER  STAMP`, where HOST is the
Tailscale IP (`100.x.y.z`) or MagicDNS name and STAMP is written by that machine's own
setup (when two lists disagree about a machine, the newer stamp wins). Setup writes your machine's line itself;
if a machine's Tailscale IP ever changes, re-run setup on it - it updates its own line
and syncs it everywhere.

---

## 5. Every problem, and how it's handled now

### The 7 problems from the original setup

**Problem 1 - Wayland not supported.**
*What happened:* x11vnc didn't work. *Why:* x11vnc can
only capture an Xorg (X11) display; Ubuntu defaults to Wayland. *Old fix:* log out ->
gear icon -> "Ubuntu on Xorg". *Now:* setup checks the session type. If it's Wayland
and `FORCE_XORG=yes`, it sets `WaylandEnable=false` in `/etc/gdm3/custom.conf` (the
original is kept as `custom.conf.before-rdmesh`) and tells you to log out and back in.
If someone tries to view a machine that is on Wayland, they get a clear message instead
of a broken session. rdmesh also **finds the X display by itself** (it is not always `:0`
- with Wayland disabled in GDM it is often `:1`), so the old hard-coded `-display :0`
can't break.
*Note:* **Ubuntu 26.04 LTS removed the Xorg session entirely.** setup detects this:
such a machine can *view* others, but cannot *be viewed* with x11vnc.

**Problem 2 - SSH connection timed out.**
*Why:* the SSH server wasn't running / the firewall (ufw) blocked port 22. *Now:*
setup enables + starts `ssh` and runs `ufw allow ssh` (it does not turn ufw on or off).
On Windows it installs the built-in OpenSSH Server, sets it to start automatically,
and adds a firewall rule allowing port 22 from Tailscale addresses (`100.64.0.0/10`).

**Problem 3 - Different network / location.**
*Why:* plain SSH can't cross NAT between networks. *Now:* setup installs Tailscale if
missing, runs the login if needed, and records this machine's Tailscale IP in
`machines.conf` for you. All machines must use the **same Tailscale account**.

**Problem 4 - `~/.xbindkeysrc` not found.**
*Now:* setup creates it with a managed block (old file saved as
`~/.xbindkeysrc.before-rdmesh`), and also adds an autostart entry so **xbindkeys starts
at every login** - you no longer type `xbindkeys` each session.

**Problem 5 - x11vnc not starting (missing `#!/bin/bash`).**
*Now:* every script has a shebang; setup installs them with `chmod 755`, and strips
Windows line endings (CRLF), which give the same kind of "won't run" failure if the
folder passed through Windows. You run setup as `bash rdmesh setup`, so it works even
if the executable bit was lost on a USB stick / zip.

**Problem 6 - Ctrl+Alt+K hung Ubuntu.**
*Now:* stop sharing is **Ctrl+Alt+X**; all hotkeys are configurable in `mesh.conf`.

**Problem 7 - TightVNC launched before the tunnel was ready (fixed 3 s -> 6 s wait).**
*Now:* no fixed wait. On Ubuntu, `ssh -f -o ExitOnForwardFailure=yes` only returns once
the tunnel is listening; on Windows rdmesh polls the tunnel port (up to `TUNNEL_WAIT`).
A connect typically takes well under a second on a fast link, and a slow link just
waits a bit longer instead of failing.

### New problems a full mesh brings (all handled by setup)

| # | Problem | How rdmesh handles it |
|---|---|---|
| 8 | A password for every machine and every connection | One shared mesh key, trusted by every machine; ssh runs in `BatchMode` so it never waits on a hidden prompt |
| 9 | PuTTY's password prompt / "Access granted - press Enter" | plink replaced by Windows' built-in OpenSSH, which uses the same key format as Ubuntu (plink needs `.ppk` keys) |
| 10 | Everyone tunnelling to local port 5900 (clash; or seeing your own screen when you're also sharing) | Each target has its own local port 15900+N; an open tunnel is reused; a taken port is skipped |
| 11 | Windows must also *share* its screen | TightVNC **Server** installed as a service that runs only between Ctrl+Alt+S and Ctrl+Alt+X (manual start, never at boot): loopback-only, "allow loopback connections" turned on (it's **off** by default and would block every tunnel), no VNC password. Setup then test-connects to it and warns if it still asks for a password or refuses |
| 12 | Windows ignores `~\.ssh\authorized_keys` for administrator accounts | The key also goes into `C:\ProgramData\ssh\administrators_authorized_keys` with the strict permissions Windows requires |
| 13 | Windows ssh refuses keys others can read ("UNPROTECTED PRIVATE KEY FILE") | Key file permissions restricted to you, SYSTEM and Administrators |
| 14 | `authorized_keys` saved as UTF-16 by PowerShell (`echo >`) is silently ignored | Written as UTF-8; an existing UTF-16 file is converted |
| 15 | Windows blocks `.ps1` scripts (execution policy, "downloaded from internet") | Setup runs with `-ExecutionPolicy Bypass` (and auto-elevates via UAC); hotkey shortcuts do too; files are unblocked |
| 16 | "Are you sure you want to continue connecting (yes/no)?" on first contact | `StrictHostKeyChecking=accept-new`: new hosts are accepted silently, a *changed* host key is still refused |
| 17 | Being viewed without agreeing to it | A machine is viewable only while someone at it has pressed Ctrl+Alt+S; connections are refused otherwise. `ALLOW_REMOTE_START=yes` exists only for unattended machines |
| 18 | Keeping the machine list identical on N machines, even when several people run setup at once | Setup registers each machine itself; `rdmesh sync` *exchanges* lists with every machine (both sides merge, nothing is overwritten, the newest entry per machine wins) and also contacts every machine it learns about on the way |
| 19 | Two machines viewing the same one at once | x11vnc runs with `-shared`; TightVNC with `AlwaysShared` |
| 20 | Files edited on Windows have CRLF line endings / a BOM | Every config reader on both OSes accepts them; `.gitattributes` keeps line endings right if you use git |

---

## 6. Troubleshooting

Every error names the machine and the reason. What to do:

| Message / symptom | Fix |
|---|---|
| `X rejected the mesh key` | Setup hasn't been run on X yet, or with a different `keys/` folder. Run setup on X with *this* folder. |
| `X is unreachable (offline, asleep, or Tailscale not connected)` | Wake/boot X; check `tailscale status` on both machines. For machines you want to reach remotely, turn off automatic suspend. |
| `SSH server is not running on X` | Ubuntu: `sudo systemctl enable --now ssh`. Windows: re-run setup (or `Start-Service sshd` as admin). |
| `X is running a Wayland session` | On X: log out -> gear icon -> "Ubuntu on Xorg" (or re-run setup with `FORCE_XORG=yes` and log out/in). |
| `nobody is logged in to the desktop on X` | x11vnc shares a logged-in session. Log in on X (for unattended machines: Settings -> (System ->) Users -> Automatic Login). |
| `X is not sharing its screen` | Working as intended: someone at X must press Ctrl+Alt+S first. |
| `X's SSH host key changed` | X was reinstalled or its Tailscale IP now belongs to another device. Run `ssh-keygen -R <its HOST>` on the machine you connect from. |
| `rdmesh is not set up on X` | Run setup on X. |
| Windows setup warns TightVNC "asks for a password" / "refused" | Open *TightVNC Service - Configuration*: Server tab -> untick *Require VNC authentication*; Access Control tab -> tick *Allow loopback connections*. |
| Windows hotkey does nothing | Sign out and back in once (Windows sometimes registers new shortcut hotkeys late); delete old shortcuts with the same hotkey (setup lists them). |
| Ubuntu hotkeys do nothing | `rdmesh status` -> if "hotkeys NOT active": `rdmesh hotkeys`. |
| `rdmesh list` shows only some machines | Run `rdmesh sync` on a machine that is missing others, and read the `!!` lines. `rejected the mesh key` = that machine set up with a different `keys/` folder: put the first machine's `keys/` in its folder and re-run setup there. `unreachable` = it is offline or not in your Tailscale network (`tailscale status` must show it). See 2.7. |
| `rdmesh: command not found` | Ubuntu: re-run setup (it installs the `/usr/local/bin/rdmesh` launcher), or run it by full path: `~/.rdmesh/bin/rdmesh`. Windows: open a *new* terminal window (restart Windows Terminal completely if it was already open). |
| Viewer opens but stays black/grey | Check the target's logs (below); on Ubuntu make sure it's an Xorg session (`rdmesh status`). |

Logs live in `~/.rdmesh/run/` (Windows: `%USERPROFILE%\.rdmesh\run\`):
`tunnel-NAME.log` (ssh errors), `viewer-NAME.log`, `x11vnc.log`.

---

## 7. Security notes

- `keys/rdmesh_ed25519` (and the copy in `~/.ssh/`) opens **every** machine in the mesh
  to anyone who also has access to your Tailscale network. Keep the folder private;
  `.gitignore` already excludes `keys/`.
- **It is a full login key, not just a screen-sharing key.** Whoever has it can open a
  terminal on every machine in the mesh, as that machine's user: read and change files,
  run programs. The Ctrl+Alt+S rule only protects the *screen*. Between your own
  computers that is fine; with other people, give `keys/` only to people you would give
  your laptop password to.
- The VNC servers have no VNC password but listen only on 127.0.0.1, so the only way in
  is SSH with the mesh key.
- **Lost a machine?** Remove it in the Tailscale admin console - that cuts it off at
  once. To replace the key afterwards: delete `keys/`, run setup on one machine (new
  key), then on every machine remove the old line containing `rdmesh-mesh-key` from
  `~/.ssh/authorized_keys` (Windows: also
  `C:\ProgramData\ssh\administrators_authorized_keys`) and re-run setup with the new folder.

---

## 8. Uninstall

**Ubuntu**
```bash
pkill -x x11vnc; pkill -x xbindkeys
rm -rf ~/.rdmesh ~/.local/bin/rdmesh ~/.config/autostart/rdmesh-hotkeys.desktop ~/.ssh/rdmesh_ed25519*
sudo rm -f /usr/local/bin/rdmesh      # only if no other user on this machine uses rdmesh
sed -i '/>>> rdmesh >>>/,/<<< rdmesh <<</d' ~/.xbindkeysrc
sed -i '/rdmesh-mesh-key/d' ~/.ssh/authorized_keys
# optional: restore GDM's Wayland setting
sudo cp /etc/gdm3/custom.conf.before-rdmesh /etc/gdm3/custom.conf
```

**Windows** (elevated PowerShell)
```powershell
Remove-Item -Recurse "$env:USERPROFILE\.rdmesh", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\rdmesh"
Remove-Item "$env:USERPROFILE\.ssh\rdmesh_ed25519*"
Remove-NetFirewallRule -Name rdmesh-ssh
# remove the line containing rdmesh-mesh-key from:
#   %USERPROFILE%\.ssh\authorized_keys  and  C:\ProgramData\ssh\administrators_authorized_keys
# optional: uninstall TightVNC from Settings -> Apps
```
