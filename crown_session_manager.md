# Crown Bot Session Manager

This document covers how to manage the `crown_bot.sh` session for the Crown game bot (`calne`).

## Overview

`crown_bot.sh` is a self-contained bash script that:

1. Kills any stale playwright/chromium processes on startup.
2. Joins the game at `https://sebland.com/crown` via its REST API.
3. Polls for game start, then plays each turn by calculating bids and POSTing them.
4. Automatically re-joins when a game ends.

---

## Killing stale sessions manually

If the bot gets stuck or you need to stop it forcefully:

```bash
# Kill the bot script itself
pkill -f crown_bot.sh

# Kill any lingering chromium or playwright processes
pkill -f chromium 2>/dev/null || true
pkill -f playwright 2>/dev/null || true
```

To verify nothing is left:

```bash
pgrep -la chromium || echo "no chromium"
pgrep -la playwright || echo "no playwright"
pgrep -la crown_bot || echo "no crown_bot"
```

---

## How auto-cleanup works

Every time `crown_bot.sh` starts (including after each automatic re-join loop), it runs:

```bash
pkill -f chromium 2>/dev/null || true
pkill -f playwright 2>/dev/null || true
```

This is done unconditionally so that any zombie browser sessions from a previous crashed run are cleared before a fresh session begins. The `|| true` ensures the script does not abort if no matching processes exist.

---

## How to restart the bot

### Foreground (development / manual supervision)

```bash
chmod +x /home/ubuntu/agent/crown_bot.sh
/home/ubuntu/agent/crown_bot.sh
```

Press `Ctrl-C` to stop.

### Background with logging

```bash
nohup /home/ubuntu/agent/crown_bot.sh >> /tmp/crown_bot.log 2>&1 &
echo "Bot PID: $!"
```

Tail the log:

```bash
tail -f /tmp/crown_bot.log
```

Stop the background bot:

```bash
pkill -f crown_bot.sh
```

### systemd service (persistent, auto-restart on failure)

Create `/etc/systemd/system/crown_bot.service`:

```ini
[Unit]
Description=Crown game bot (calne)
After=network.target

[Service]
ExecStart=/home/ubuntu/agent/crown_bot.sh
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
```

Enable and start:

```bash
sudo systemctl daemon-reload
sudo systemctl enable crown_bot
sudo systemctl start crown_bot
sudo journalctl -u crown_bot -f   # follow logs
```

---

## Environment requirements

| Dependency | Purpose                         |
|------------|---------------------------------|
| `bash`     | Script runtime                  |
| `curl`     | REST API calls                  |
| `python3`  | JSON parsing and bid arithmetic |

No playwright or chromium is required by the bot itself — those are only killed if they are already present from a previous stale session.

---

## Bid strategy

- **40 %** of available AP is placed on the crown tile every turn.
- The **remaining 60 %** is spread evenly across the top expansion tiles (up to 2 additional tiles), prioritising unowned tiles close to the crown.
- A maximum of **3 bids** are submitted per turn.
