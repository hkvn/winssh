# winssh

Temporary SSH access to any Windows PC with one command. No port forwarding, no Cloudflare account, no SSH key.

## On the Windows PC

Paste into PowerShell, Command Prompt, or Windows Terminal, then click **Yes** on the Windows prompt:

```
powershell -c "irm https://raw.githubusercontent.com/hkvn/winssh/main/setup.ps1 | iex"
```

In under a minute it prints an `ssh` command and a password. **Keep that window open**: access lasts until you close it.

## On your computer

Install cloudflared once (`brew install cloudflared` or `winget install Cloudflare.cloudflared`), then run the printed command:

```
ssh -o StrictHostKeyChecking=accept-new -o ProxyCommand="cloudflared access ssh --hostname %h" winssh-temp@<random-words>.trycloudflare.com
```

To type only `ssh winssh-temp@<random-words>.trycloudflare.com`, add this to `~/.ssh/config`:

```
Host *.trycloudflare.com
  ProxyCommand cloudflared access ssh --hostname %h
  StrictHostKeyChecking accept-new
```

## End access

Close the window. Windows then removes everything on its own, including the temporary account and any files in `C:\Users\winssh-temp`.

To end access from inside the SSH session, or from another window:

```
powershell -c "irm https://raw.githubusercontent.com/hkvn/winssh/main/stop.ps1 | iex"
```

Signing out, restarting, or shutting down ends access too. If the cleanup is interrupted, it finishes at the next power-on. Sleep and hibernate only pause access.

## How it works

- Downloads OpenSSH and cloudflared from their GitHub releases into `C:\Program Files\winssh`.
- Creates a local administrator, `winssh-temp`, with a random password. Only this account can log in.
- Runs its own SSH server on `127.0.0.1`, reachable only through the tunnel. An existing OpenSSH server is not touched.
- Opens a Cloudflare quick tunnel to it. The address is random. Running setup again ends the previous access and gives a new address and password.

Anyone with both the address and the password has full control of the PC, so share them carefully.

## Requirements

Windows 10 / Server 2016 or newer (x64, ARM64, or 32-bit), and administrator rights. cloudflared no longer runs on older Windows. The PC must stay awake.
