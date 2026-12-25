#!/bin/bash
# Lets your iPhone reach the bridge on this Mac from any network, through
# Tailscale Funnel, and keeps the bridge running. The phone doesn't need Tailscale.
#   bash Tools/anywhere.sh        set up, or repair
#   bash Tools/anywhere.sh off    close the internet address, keep the bridge on Wi-Fi
#   bash Tools/anywhere.sh status
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
home="$HOME/Library/Application Support/Mobile Dive"; net="$home/tailscale"
agents="$HOME/Library/LaunchAgents"
port=8765; outer=8766
daemon=$(brew --prefix tailscale 2>/dev/null)/bin/tailscaled
[[ -x "$daemon" ]] || { echo "Install Tailscale first: brew install tailscale"; exit 1; }
ts() { tailscale --socket="$net/d.sock" "$@"; }

# Writes an agent from a JSON description and starts it afresh.
agent() {
    local file="$agents/$1.plist" n
    mkdir -p "$agents"
    plutil -convert xml1 -o "$file" - <<<"$2"
    launchctl bootout "gui/$UID/$1" 2>/dev/null || true
    # It can take a moment to let go of the name.
    for n in 1 2 3 4 5 6 7 8; do launchctl bootstrap "gui/$UID" "$file" 2>/dev/null && return; sleep 1; done
    echo "Couldn't start $1."; exit 1
}
network() {
    mkdir -p "$net"; chmod 700 "$home" "$net"
    # In user space: no admin rights, and the Mac's own network settings stay as they are.
    agent io.github.afreedy.mobiledive.tailscale "$(node -e '
        const [daemon, net] = process.argv.slice(1);
        console.log(JSON.stringify({ Label: "io.github.afreedy.mobiledive.tailscale", RunAtLoad: true, KeepAlive: true, ThrottleInterval: 15,
            ProgramArguments: [daemon, "--tun=userspace-networking", "--port=0", `--statedir=${net}`, `--socket=${net}/d.sock`],
            StandardOutPath: "/dev/null", StandardErrorPath: `${net}/log.txt` }));' "$daemon" "$net")"
}
bridge() {
    # caffeinate -s keeps the Mac awake only while it is plugged in.
    agent io.github.afreedy.mobiledive.bridge "$(node -e '
        const [repo, home, away, port, outer, node, path] = process.argv.slice(1);
        console.log(JSON.stringify({ Label: "io.github.afreedy.mobiledive.bridge", RunAtLoad: true, KeepAlive: true, ThrottleInterval: 15, WorkingDirectory: repo,
            ProgramArguments: ["/usr/bin/caffeinate", "-s", node, `${repo}/Bridge/mac.mjs`, "--quiet"],
            EnvironmentVariables: { PATH: path, PORT: port, AWAY_PORT: outer, ...(away && { AWAY: away }) },
            StandardOutPath: `${home}/bridge.log`, StandardErrorPath: `${home}/bridge.log` }));' \
        "$repo" "$home" "$1" "$port" "$outer" "$(command -v /opt/homebrew/bin/node || command -v node)" \
        "$HOME/.local/bin:$HOME/.bun/bin:$HOME/.antigravity/antigravity/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")"
}
name() { ts status --json | node -e 'const s = JSON.parse(require("fs").readFileSync(0)); if (s.BackendState === "Running") console.log(s.Self.DNSName.replace(/\.$/, ""))'; }

case "${1:-on}" in
status) ts status || true; ts funnel status || true; launchctl list | grep io.github.afreedy.mobiledive. || true ;;
off) ts funnel reset; bridge ""; echo "Closed. The bridge answers on your Wi-Fi only." ;;
on)
    ts status --json >/dev/null 2>&1 || { network; sleep 3; }
    other=$(lsof -nP -tiTCP:$port -sTCP:LISTEN || true)
    if [[ -n "$other" ]] && ! launchctl list io.github.afreedy.mobiledive.bridge >/dev/null 2>&1; then
        echo "A bridge started by hand is using port $port. Stop it first: kill $other"; exit 1
    fi
    [[ -n "$(name)" ]] || ts up --hostname=kestrel --accept-dns=false --accept-routes=false
    away=$(name)
    # The guarded door first, then the way to it.
    bridge "$away"
    ts funnel --bg --yes --tls-terminated-tcp=443 "tcp://127.0.0.1:$outer"
    echo "Your iPhone can reach this Mac at $away. It learns that by itself the next time it reaches the bridge on Wi-Fi." ;;
*) echo "on, off or status"; exit 1 ;;
esac
