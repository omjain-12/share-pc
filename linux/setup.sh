#!/usr/bin/env bash
# =====================================================================
#  rdmesh setup - Ubuntu / Debian.
#  Run it from a terminal ON THE DESKTOP, as your normal user
#  (it asks for your sudo password itself):
#
#      bash linux/setup.sh                  # machine name = hostname
#      bash linux/setup.sh --name lab-pc    # choose the name yourself
#      bash linux/setup.sh --no-sync        # don't contact other machines
#      bash linux/setup.sh --new-mesh       # start a brand-new, separate mesh
#
#  Safe to re-run any time (after changing hotkeys, Tailscale IP, ...).
# =====================================================================
set -euo pipefail
trap 'echo "setup.sh failed at line $LINENO: $BASH_COMMAND" >&2' ERR

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUNDLE=$(dirname "$HERE")
RD_HOME=$HOME/.rdmesh
BIN=$RD_HOME/bin/rdmesh
KEY=$HOME/.ssh/rdmesh_ed25519

OPT_NAME=""; DO_SYNC=1; NEW_MESH=0
while [ $# -gt 0 ]; do
  case $1 in
    --name)    OPT_NAME=${2:?--name needs a value}; shift 2;;
    --no-sync) DO_SYNC=0; shift;;
    --new-mesh) NEW_MESH=1; shift;;
    -h|--help) sed -n '3,12p' "$0"; exit 0;;
    *) echo "unknown option: $1 (try --help)"; exit 1;;
  esac
done

if [ -t 1 ]; then C_B=$'\033[1;34m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_0=$'\033[0m'; else C_B=; C_G=; C_Y=; C_0=; fi
WARNINGS=()
step() { printf '\n%s==> %s%s\n' "$C_B" "$*" "$C_0"; }
ok()   { printf '    %s[ok]%s %s\n' "$C_G" "$C_0" "$*"; }
note() { printf '         %s\n' "$*"; }
warn() { printf '    %s[!!]%s %s\n' "$C_Y" "$C_0" "$*"; WARNINGS+=("$*"); }

[ "$(id -u)" -ne 0 ] || { echo "Run as your normal user, not with sudo (it asks for sudo when needed)."; exit 1; }
command -v apt-get >/dev/null 2>&1 || { echo "This setup is for Ubuntu/Debian (apt)."; exit 1; }
[ -f "$BUNDLE/mesh.conf" ] && [ -f "$HERE/rdmesh" ] || { echo "Run me from the rdmesh folder:  bash linux/setup.sh"; exit 1; }

# Joining an existing mesh needs ITS key. If this folder lists other machines but has no
# keys/, setup would create a second, unrelated key: those machines would reject this one
# and it would only ever list itself plus what the folder already knew.
if [ ! -f "$BUNDLE/keys/rdmesh_ed25519" ] && [ $NEW_MESH = 0 ] && [ -f "$BUNDLE/machines.conf" ]; then
  my_ip=$(tailscale ip -4 2>/dev/null | head -n1 || true)
  my_name=""; [ -f "$HOME/.rdmesh/self" ] && my_name=$(tr -d '\r\n[:space:]' < "$HOME/.rdmesh/self")
  others=$(tr -d '\r' < "$BUNDLE/machines.conf" | sed 's/#.*//' \
           | awk -v ip="$my_ip" -v me="$my_name" 'NF>=4 && $3!=ip && $1!=me {printf "%s ", $1}' || true)
  if [ -n "$others" ]; then
    cat <<MSG
This folder lists machines that already form a mesh (${others% }), but it has no keys/ folder.
Setup will NOT create a new key here: those machines would reject it.

  -> Get the keys/ folder from the person/machine that ran setup FIRST and put it in:
       $BUNDLE/keys/      (two files: rdmesh_ed25519 and rdmesh_ed25519.pub)
     On any machine already in the mesh the same two files are in ~/.ssh/
  -> then run this setup again.

(Starting a completely separate mesh instead? Run:  bash linux/setup.sh --new-mesh)
MSG
    exit 1
  fi
fi

# ---------------------------------------------------------------------
step "1/8  Packages (your sudo password may be asked once)"
sudo apt-get update -qq || warn "apt-get update reported errors - continuing"
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  openssh-server x11vnc xbindkeys tigervnc-viewer zenity libnotify-bin curl
ok "openssh-server, x11vnc, xbindkeys, tigervnc-viewer, zenity"

# ---------------------------------------------------------------------
step "2/8  Installing rdmesh into $RD_HOME"
mkdir -p "$RD_HOME/bin" "$RD_HOME/run" "$HOME/.local/bin"
# tr -d '\r': the folder may have passed through Windows (CRLF breaks bash)
# chmod 755 + the #!/usr/bin/env bash line inside: this was problem 5
tr -d '\r' < "$HERE/rdmesh" > "$BIN"; chmod 755 "$BIN"
ln -sf "$BIN" "$HOME/.local/bin/rdmesh"
# ~/.local/bin only joins PATH at your NEXT login (and only if it existed then), so
# terminals that are already open would say "rdmesh: command not found". A tiny launcher
# in /usr/local/bin (on every user's PATH already) makes 'rdmesh' work right away.
# Each user still runs their own ~/.rdmesh copy.
# shellcheck disable=SC2016  # $HOME / $@ must stay literal: they expand when rdmesh runs
printf '#!/bin/sh\nexec "$HOME/.rdmesh/bin/rdmesh" "$@"\n' | sudo tee /usr/local/bin/rdmesh >/dev/null
sudo chmod 755 /usr/local/bin/rdmesh
if [ -f "$RD_HOME/mesh.conf" ]; then ok "kept your existing $RD_HOME/mesh.conf"
else tr -d '\r' < "$BUNDLE/mesh.conf" > "$RD_HOME/mesh.conf"; ok "mesh.conf installed"; fi
MC=$RD_HOME/machines.conf
if [ -f "$MC" ]; then ok "machines.conf merged ($("$BIN" _merge "$BUNDLE/machines.conf") new machine(s) from this folder)"
else tr -d '\r' < "$BUNDLE/machines.conf" > "$MC"; ok "machines.conf installed"; fi
ok "command 'rdmesh' works in every terminal (launcher: /usr/local/bin/rdmesh)"
get() { "$BIN" _get "$1"; }

# ---------------------------------------------------------------------
step "3/8  SSH server"
sudo systemctl enable --now ssh >/dev/null 2>&1 || sudo systemctl enable --now ssh
ok "ssh service enabled + running"
if command -v ufw >/dev/null 2>&1; then
  sudo ufw allow ssh >/dev/null && ok "ufw: SSH allowed (problem 2)"
fi

# ---------------------------------------------------------------------
step "4/8  Tailscale"
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://tailscale.com/install.sh | sh
fi
TS_IP=$(tailscale ip -4 2>/dev/null | head -n1 || true)
if [ -z "$TS_IP" ]; then
  note "Log in with the SAME Tailscale account you use on your other machines:"
  sudo tailscale up || true
  TS_IP=$(tailscale ip -4 2>/dev/null | head -n1 || true)
fi
if [ -n "$TS_IP" ]; then ok "Tailscale IP: $TS_IP (problem 3)"
else warn "no Tailscale IP yet - run 'sudo tailscale up', then re-run setup"; fi

# ---------------------------------------------------------------------
step "5/8  Display server (x11vnc needs Xorg, not Wayland)"
STYPE=${XDG_SESSION_TYPE:-}
NXSESS=$(find /usr/share/xsessions -name '*.desktop' 2>/dev/null | wc -l || true)   # dir is absent on 26.04
RELOGIN=0
if [ "$STYPE" = x11 ]; then
  ok "this session is Xorg"
elif [ "$NXSESS" -eq 0 ]; then
  warn "this Ubuntu has NO Xorg session (e.g. 26.04 LTS): it can VIEW other machines but cannot be viewed"
elif [ "$STYPE" = wayland ]; then
  if [ "$(get FORCE_XORG)" = yes ] && [ -f /etc/gdm3/custom.conf ]; then
    sudo cp -n /etc/gdm3/custom.conf /etc/gdm3/custom.conf.before-rdmesh
    if grep -qE '^[[:space:]]*#?[[:space:]]*WaylandEnable=' /etc/gdm3/custom.conf; then
      sudo sed -i -E 's/^[[:space:]]*#?[[:space:]]*WaylandEnable=.*/WaylandEnable=false/' /etc/gdm3/custom.conf
    elif grep -q '^\[daemon\]' /etc/gdm3/custom.conf; then
      sudo sed -i '/^\[daemon\]/a WaylandEnable=false' /etc/gdm3/custom.conf
    else
      printf '[daemon]\nWaylandEnable=false\n' | sudo tee -a /etc/gdm3/custom.conf >/dev/null
    fi
    RELOGIN=1
    warn "this session is Wayland - GDM is now switched to Xorg: LOG OUT and back in before sharing (problem 1)"
  else
    warn "this session is Wayland - log out, click the gear icon, choose 'Ubuntu on Xorg' (problem 1)"
  fi
else
  warn "couldn't detect the session type (run setup from a terminal on the desktop); make sure you log in with 'Ubuntu on Xorg'"
fi

# ---------------------------------------------------------------------
step "6/8  Mesh SSH key (this is what removes every password prompt)"
KEYSRC=$BUNDLE/keys/rdmesh_ed25519
NEWKEY=0
if [ ! -f "$KEYSRC" ]; then
  mkdir -p "$BUNDLE/keys"
  ssh-keygen -q -t ed25519 -N '' -C rdmesh-mesh-key -f "$KEYSRC"
  NEWKEY=1
  ok "generated a NEW mesh key in $BUNDLE/keys/ (this is your first machine)"
fi
mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
( umask 077; tr -d '\r' < "$KEYSRC" > "$KEY" ); chmod 600 "$KEY"
if [ -f "$KEYSRC.pub" ]; then tr -d '\r' < "$KEYSRC.pub" > "$KEY.pub"; else ssh-keygen -y -f "$KEY" > "$KEY.pub"; fi
chmod 644 "$KEY.pub"
PUB=$(cat "$KEY.pub")
AK=$HOME/.ssh/authorized_keys
touch "$AK"; chmod 600 "$AK"
if ! grep -qxF "$PUB" "$AK"; then
  if [ -s "$AK" ] && [ -n "$(tail -c1 "$AK")" ]; then echo >> "$AK"; fi
  echo "$PUB" >> "$AK"
fi
ok "key installed at $KEY and trusted in ~/.ssh/authorized_keys"

# ---------------------------------------------------------------------
step "7/8  Registering this machine in machines.conf"
NAME=$OPT_NAME
if [ -z "$NAME" ] && [ -f "$RD_HOME/self" ]; then NAME=$(tr -d '\r\n[:space:]' < "$RD_HOME/self"); fi
if [ -z "$NAME" ] && [ -n "$TS_IP" ]; then      # already listed under our Tailscale IP?
  NAME=$(tr -d '\r' < "$MC" | sed 's/#.*//' | awk -v ip="$TS_IP" '$3==ip {print $1; exit}' || true)
fi
[ -n "$NAME" ] || NAME=$(hostname -s | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/-/g')
[[ $NAME =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "bad machine name '$NAME' - use --name with letters, digits . _ -"; exit 1; }
ADDR=${TS_IP:-$(hostname -s)}
STAMP=$(date +%s)   # newer stamp wins when lists are merged: this machine owns its own line
# Is this name already used by ANOTHER machine? (first setup here + same name, different address)
taken_by=$(tr -d '\r' < "$MC" | sed 's/#.*//' | awk -v n="$NAME" '$1==n {print $3; exit}' || true)
if [ -n "$taken_by" ] && [ "$taken_by" != "$ADDR" ] && [ ! -f "$RD_HOME/self" ]; then
  if [ -n "$OPT_NAME" ]; then
    echo "The name '$NAME' is already used by another machine ($taken_by) - pick another: --name SOMETHING"; exit 1
  fi
  base=$NAME; k=2
  while tr -d '\r' < "$MC" | sed 's/#.*//' | awk -v n="$base-$k" '$1==n {f=1} END {exit !f}'; do k=$((k+1)); done
  NAME=$base-$k
  warn "the name '$base' is already used by another machine ($taken_by) - this machine is '$NAME' (choose with --name)"
fi
if awk -v n="$NAME" '{sub(/\r$/,""); sub(/#.*/,"")} $1==n {f=1} END {exit !f}' "$MC"; then
  tmp=$(mktemp)   # we are the authority on our own line: refresh OS/HOST/USER
  awk -v n="$NAME" -v h="$ADDR" -v u="$USER" -v s="$STAMP" '
    { line=$0; sub(/\r$/,"",line); c=line; sub(/#.*/,"",c); split(c,f," ") }
    f[1]==n { printf "%-17s %-9s %-18s %-14s %s\n", n, "linux", h, u, s; next }
    { print line }' "$MC" > "$tmp"
  cat "$tmp" > "$MC"; rm -f "$tmp"
  ok "this machine is '$NAME' ($USER@$ADDR) - entry refreshed"
else
  if [ -s "$MC" ] && [ -n "$(tail -c1 "$MC")" ]; then echo >> "$MC"; fi
  printf '%-17s %-9s %-18s %-14s %s\n' "$NAME" linux "$ADDR" "$USER" "$STAMP" >> "$MC"
  ok "added '$NAME' ($USER@$ADDR) to machines.conf"
fi
echo "$NAME" > "$RD_HOME/self"

# ---------------------------------------------------------------------
step "8/8  Hotkeys (xbindkeys) + start them automatically at login"
XB=$HOME/.xbindkeysrc
if [ -f "$XB" ] && ! grep -q '>>> rdmesh >>>' "$XB"; then
  cp "$XB" "$XB.before-rdmesh"; : > "$XB"
  warn "your old ~/.xbindkeysrc (start_s.sh / stop_s.sh) was saved as ~/.xbindkeysrc.before-rdmesh and replaced - copy back any other bindings you had in it"
fi
touch "$XB"
sed -i '/>>> rdmesh >>>/,/<<< rdmesh <<</d' "$XB"
cat >> "$XB" <<EOF
# >>> rdmesh >>>  (managed by rdmesh setup: change keys in ~/.rdmesh/mesh.conf, re-run setup)
"$BIN share on"
  $(get HOTKEY_SHARE_ON)
"$BIN share off"
  $(get HOTKEY_SHARE_OFF)
"$BIN connect"
  $(get HOTKEY_CONNECT)
"$BIN disconnect"
  $(get HOTKEY_DISCONNECT)
# <<< rdmesh <<<
EOF
mkdir -p "$HOME/.config/autostart"
cat > "$HOME/.config/autostart/rdmesh-hotkeys.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=rdmesh hotkeys
Comment=Starts xbindkeys for the rdmesh remote-desktop hotkeys
Exec=$BIN hotkeys
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
ok "xbindkeys will start by itself at every login (no more typing 'xbindkeys')"
if [ -n "${DISPLAY:-}" ]; then
  "$BIN" hotkeys --restart && ok "hotkeys active now"
else
  warn "not running on the desktop - hotkeys become active at next login"
fi
if [ -f "$HOME/start_s.sh" ] || [ -f "$HOME/stop_s.sh" ]; then
  note "\$HOME/start_s.sh and \$HOME/stop_s.sh are no longer used ('rdmesh share on/off' replaces them) - delete them whenever you like"
fi

# ---------------------------------------------------------------------
if [ $DO_SYNC = 1 ]; then
  step "Sharing the machine list with the rest of the mesh"
  "$BIN" sync || warn "some machines could not be reached during sync (the '!!' lines above). 'rejected the mesh key' = that machine has a DIFFERENT keys/ folder; 'unreachable' = it is offline or not in YOUR Tailscale network. Fix that, then run: rdmesh sync"
fi

# The folder you carry to the next machine must know this machine (and everyone
# sync just learned about), otherwise machine #2 would never find machine #1.
if cp "$MC" "$BUNDLE/machines.conf" 2>/dev/null; then
  ok "updated machines.conf in $BUNDLE too - carry THIS folder to the next machine"
else
  warn "couldn't write $BUNDLE/machines.conf (read-only?) - copy $MC into the folder you carry"
fi

echo; "$BIN" list

# ---------------------------------------------------------------------
cat <<EOF

=====================================================================
 rdmesh is set up on '$NAME'.

 Hotkeys (on this machine):
   $(get HOTKEY_CONNECT)     connect to another machine (pick from a list)
   $(get HOTKEY_DISCONNECT)     disconnect everything
   $(get HOTKEY_SHARE_ON)     start sharing this screen
   $(get HOTKEY_SHARE_OFF)     stop sharing this screen
 Terminal:  rdmesh list | connect NAME | status | check --all | sync
 Others can view this screen only while you share it ($(get HOTKEY_SHARE_ON) ... $(get HOTKEY_SHARE_OFF)).
EOF
if [ $NEWKEY = 1 ]; then cat <<EOF

 FIRST MACHINE: a new mesh key was created in
     $BUNDLE/keys/
 Copy this WHOLE folder (including keys/) to every other machine and run
 setup there. keys/ is a password - never put it on GitHub or a public drive.
EOF
fi
if [ $RELOGIN = 1 ]; then echo; echo " >>> LOG OUT and log back in (Xorg) before others can view this screen. <<<"; fi
if [ ${#WARNINGS[@]} -gt 0 ]; then
  echo; echo " Things to look at:"
  for w in "${WARNINGS[@]}"; do echo "   - $w"; done
fi
echo "====================================================================="
