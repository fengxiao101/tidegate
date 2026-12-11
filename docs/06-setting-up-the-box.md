# Setting up the box on a real router

From "I have a spare router" to "the box enforces my schedule". The facts
behind each step, with sources, are in `docs/01` §12 (read 2026-12-11).
**Nothing here has been run on router hardware yet** — the software is proven
in containers built from the official OpenWrt 25.12.6 image
(`box/ops/verify-install.sh`), not on a device. Read it once through
before starting.

## 1. A router that can run it

You need a router supported by **upstream OpenWrt 25.12.6 or later**, with at
least **128 MiB of flash**: the box needs Python, which takes about 13 MiB
installed. Routers with 16 MiB of flash cannot hold it.

Known to fit, and supported upstream:

| Router | Flash / RAM | Notes |
|---|---|---|
| GL.iNet GL-MT3000 (Beryl AX) | 256 MiB / 512 MiB | One LAN port, one WAN port, USB-C power |
| GL.iNet GL-MT6000 (Flint 2) | 8 GB / 1 GB | Needs 25.12.6 or later (an earlier clock-drift bug). **Only ever flash the sysupgrade image** — the wiki warns a factory image may brick it |

Use **upstream OpenWrt**, not the firmware the router ships with. GL.iNet's
stock firmware is built on OpenWrt 21.02, whose Python is too old, and its
OpenWrt-based "op24"/"op25" builds are betas. OpenWrt 24.10 is also out: it
reached end of life in September 2026.

## 2. Flash OpenWrt

1. Download the **sysupgrade** image for your model from
   <https://firmware-selector.openwrt.org/> (25.12.6 or later).
2. Connect a computer to the router's LAN port **with a cable**, open the
   router's own web page (GL.iNet: `http://192.168.8.1`), find the firmware
   upgrade page, upload the image, and choose **"Do not keep configuration"**.
3. It reboots into OpenWrt at **`http://192.168.1.1`**.

If it goes wrong, GL.iNet routers have a recovery web page in their
bootloader (U-Boot): hold Reset while powering on until the LED has flashed
six times and turns solid, set the computer to the fixed address
`192.168.1.2`, and open `http://192.168.1.1`
([GL.iNet's instructions](https://docs.gl-inet.com/router/en/4/faq/debrick/)).
The same page puts GL.iNet's firmware back. (Not settled: whether the
MT3000's recovery page accepts the upstream image or only GL.iNet's.)

## 3. First login

Still on the cable — **Wi-Fi is off on a fresh OpenWrt**.

1. Open `http://192.168.1.1`. Root has **no password** until you set one;
   LuCI (the web interface) shows a banner with a button. **Set it now.**
   It is also the box's SSH password, and in the hardened setup someone else
   keeps it.
2. Turn on Wi-Fi (Network → Wireless), with a password. Your devices will
   join this network.
3. Check you can log in over SSH: `ssh root@192.168.1.1`.

## 4. Put it between your devices and the internet

The usual way: the box sits behind the router your internet provider gave
you. Plug the box's **WAN** port into one of that router's LAN ports. This is
OpenWrt's "easiest option" (two layers of address translation, which is fine
for browsing).

Then close the ways round it — **the box only blocks what passes through it**:

- **Turn off the provider router's Wi-Fi**, or change its password to one you
  do not know. Otherwise any device can simply join that network instead.
- Don't plug devices into the provider router's LAN ports.
- **Address clash:** a fresh OpenWrt uses `192.168.1.x` for its own network. If
  the provider router does too, change the box's (Network → Interfaces → lan →
  e.g. `192.168.2.1`) and reconnect at the new address. The commands below
  use `192.168.1.1`; use yours.

(The alternative — putting the provider's box into "bridge" or "modem" mode,
often from the provider's own website — gives one layer of translation, but
varies by provider and is not covered here.)

## 5. Install Python and the box

On the router:

```sh
apk update
apk add python3-light python3-logging python3-email python3-urllib \
        zoneinfo-core zoneinfo-<your region>     # e.g. zoneinfo-europe
python3 -V                                        # 3.11 or newer
```

From your computer, in this repository. **`scp -O`**: OpenWrt has no SFTP
server, which current Mac `scp` uses by default; `-O` uses the older protocol
that OpenWrt's SSH server supports.

```sh
cd box && python3 -m tidegate --policy ~/my-policy.json validate && cd ..
scp -O -r box ~/my-policy.json root@192.168.1.1:/root/
```

Then on the router, read the plan before committing — it prints the way back
first, because the box has no self-destructing trial:

```sh
cd /root && sh box/ops/install.sh --policy my-policy.json            # dry run
sh box/ops/install.sh --policy my-policy.json --commit
```

`box/README.md` ("Installing on the box", and "If the box strands you
offline") covers what it does and how to undo it. Then prove it from a device
the policy blocks — the manual test procedure there, with a temporary window.

## 6. Things that are true of the box, and why they matter

- **No battery-backed clock.** Until the router reaches a time server after a
  boot, its clock can be hours or days old, and the schedule with it.
  `tidegate doctor` warns until time has been confirmed (docs/05, D15).
- **Anyone with the router in their hands can undo it**: the reset button and
  the recovery page both erase it. That is deliberate friction, not a lock —
  the point is that undoing it is an act, not an impulse.
- **Keep the root password away from the person being blocked**, or the box is
  one SSH command from off. The status page (`http://<box>:8777`) needs no
  password: it can request an unlock, which only starts the wait.
- **Upgrading OpenWrt** (25.12.7 is expected soon) keeps only what is listed
  for it. The installer lists `/etc/tidegate` (your policy, and the ledger
  that keeps the emergency count honest) in `/lib/upgrade/keep.d/tidegate`,
  so those survive with "keep settings". The Python packages and the box's
  service do not: after an upgrade, nothing is enforced until you run the
  `apk add` line and the installer again.
