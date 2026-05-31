# chromebook-aw20198-backlight

**Fix for keyboard backlight on the Lenovo IdeaPad Gaming Chromebook 16 IAU7 running Linux.**

If you're running Fedora, Ubuntu, Arch, or any other Linux distribution on this machine and the keyboard backlight **never turns on** — even though `sysfs` writes appear to succeed — this tool fixes it permanently.

--- 

## **Dislaimer**:  This was entirely debugged and written by AI.
GitHub Copilot CLI was used with Sonnet 4.6. 
Honestly... I'm astounded it barely consumed my tokens/requests - given it was running for a couple hours to figure out.  Scary or exciting, I'm not sure which.

---

## The problem

The Lenovo IdeaPad Gaming Chromebook 16 (model 16IAU7, ChromeOS EC codename **taniks**) has a 66-key RGB keyboard backlight driven by an **Aerowin AW20198** LED controller chip. The chip is wired to the Embedded Controller (EC, an NPCX993F) via I²C.

**The bug:** MrChromebox UEFI firmware for this board ships with the EC's `rgbkbd_count` set to `0`. This single zero means:

- The Linux kernel's `cros_ec_rgbkbd` driver detects zero LEDs and does nothing.
- The `cros_kbd_led_backlight` driver creates a working `brightness` sysfs node, but writes to it hit a no-op code path in the EC.
- The AW20198 chip never receives an initialization sequence; its **global current control (GCC) register defaults to 0x00 after power-on**, which means zero current through all LEDs — total darkness.

The hardware is fully functional. The keyboard lights up briefly during firmware POST on some cold boots. The chip is physically present and responds to I²C. It just never gets configured.

---

## The fix

This tool speaks directly to the AW20198 over the EC's I²C passthrough command (`EC_CMD_I2C_PASSTHRU`), completely bypassing the broken RGBKBD subsystem. It sends the same initialization sequence the ChromeOS EC firmware is supposed to send:

1. Soft-reset the chip.
2. Set `GCR = 0xA1`: configure 11 SW scan lines (matching the taniks keyboard matrix) and enable the chip.
3. Set `GCC = 0xFF`: enable maximum global LED current.
4. Write `0xFF` to all 198 scale-page channels (max per-channel current).
5. Write the desired brightness/color to all 198 PWM-page channels.

A **systemd service** runs this at boot; a **systemd-sleep hook** re-runs it after every resume from suspend (the chip loses state when the EC powers down during sleep).

---

## Quick install

```bash
git clone https://github.com/Joldiges/chromebook-aw20198-backlight.git
cd chromebook-aw20198-backlight
sudo bash install.sh
```

That's it. The backlight will turn on immediately and automatically on every boot and resume.

---

## Requirements

| Requirement | Notes |
|---|---|
| **Hardware** | Lenovo IdeaPad Gaming Chromebook 16 IAU7 (taniks) |
| **Firmware** | MrChromebox UEFI (tested with `taniks_v2.0.20911-c91ee7328e`) |
| **Kernel** | Any Linux kernel with `cros_ec` driver loaded (`/dev/cros_ec` must exist) |
| **Python** | Python 3.6+ (uses only stdlib) |
| **Privileges** | `root` to open `/dev/cros_ec` |

> **Other Chromebooks with AW20198?**  
> This tool may work on other Chromebook models with an AW20198 controller and MrChromebox firmware. The I²C port, address, and matrix dimensions may differ. See [Porting](#porting) below.

---

## Manual usage

```bash
# Full brightness white (default)
sudo aw20198-backlight

# 60% brightness white
sudo aw20198-backlight --brightness 60

# Custom color (orange)
sudo aw20198-backlight --brightness 80 --rgb 255 64 0

# Blue
sudo aw20198-backlight --rgb 0 128 255

# Off
sudo aw20198-backlight --off
```

### Full options

```
usage: aw20198-backlight [-h] [--brightness PCT] [--rgb R G B] [--off] [--device PATH]

  --brightness PCT    Brightness 0–100% (default: 100)
  --rgb R G B         Color as R G B, 0–255 each (default: 255 255 255)
  --off               Turn off the keyboard backlight
  --device PATH       EC device node (default: /dev/cros_ec)
```

---

## What gets installed

| File | Description |
|---|---|
| `/usr/local/bin/aw20198-backlight` | Python control script |
| `/etc/systemd/system/aw20198-backlight.service` | Runs at boot (`After=multi-user.target`) |
| `/usr/lib/systemd/system-sleep/aw20198-backlight` | Sleep hook; re-runs on `post` (after resume) |

### Manage the service

```bash
systemctl status aw20198-backlight.service   # check status
systemctl disable aw20198-backlight.service  # stop auto-start
journalctl -u aw20198-backlight.service      # view logs
```

### Uninstall

```bash
systemctl disable --now aw20198-backlight.service
rm /usr/local/bin/aw20198-backlight \
   /etc/systemd/system/aw20198-backlight.service \
   /usr/lib/systemd/system-sleep/aw20198-backlight
systemctl daemon-reload
```

---

## Technical deep-dive

### Hardware

- **LED controller:** AW20198 (Aerowin), 6×33 channel matrix = 198 channels
- **Configuration for taniks:** 6 CS rows × 11 SW columns = 66 RGB LEDs
- **EC I²C bus:** port 3, address `0x20`
- **Chip ID:** `0x71`

### AW20198 register map

The AW20198 uses a **paged register space**. The page is selected by writing to register `0xF0` (accessible regardless of current page).

| Page write value | Page name | Contents |
|---|---|---|
| `0xC0` | Function | Config registers (GCR, GCC, RSTN, …) |
| `0xC1` | PWM | 198 bytes: brightness per channel (0x00–0xC5) |
| `0xC2` | Scale | 198 bytes: current scale per channel (0x00–0xC5) |

> ⚠️ **Important gotcha:** The page register (`0xF0`) reads back the lower byte only  
> (`0xC0` writes → reads as `0x00`, `0xC1` → `0x01`, `0xC2` → `0x02`).  
> Writing any value that isn't `0xC0`/`0xC1`/`0xC2` silently stays on the current page.

**Function page key registers:**

| Register | Name | Description |
|---|---|---|
| `0x00` | GCR | bits[7:4] = SWSEL (SW lines−1); bit0 = chip enable |
| `0x01` | GCC | Global current: `0x00`=off, `0xFF`=max |
| `0x2F` | RSTN | Write `0xAE` to soft-reset; reads chip ID (`0x71`) after reset |

**taniks GCR value:** `0xA1` = SWSEL=10 (11 SW lines), enable=1

### EC I²C passthrough protocol

The EC exposes `EC_CMD_I2C_PASSTHRU` (`0x009E`) via ioctl on `/dev/cros_ec`. This forwards I²C transactions directly to the specified port/address, bypassing any EC firmware logic.

```
ioctl IOCXCMD = 0xC014EC00
Header: [version(4B), cmd(4B), outsize(4B), insize(4B), result(4B)]

Write transaction params:
  port(1B) + num_msgs(1B) + [addr_flags(2B), len(2B)] + data

Read transaction params (two messages: write addr, then read):
  port(1B) + 2 + [addr(2B), 1] + [addr|0x8000(2B), read_len] + [reg_byte]
```

### Why GCC=0x00 causes total darkness

The AW20198's `GCC` (global current control) register defaults to `0x00` after a power-on reset. On ChromeOS, the EC firmware initializes the chip during boot. With MrChromebox firmware, the RGBKBD subsystem is disabled (`rgbkbd_count=0`), so the EC never runs that init code. The chip sits at GCC=0 indefinitely.

The Linux kernel's `cros_ec_rgbkbd` driver reads `led_count` from the EC at probe time; getting `0` back, it creates no LED devices and doesn't touch the hardware. Userspace writes to the `cros_kbd_led_backlight` brightness node go through the EC RGBKBD command path — also a no-op when `rgbkbd_count=0`.

### Root cause summary

```
EC firmware (MrChromebox)
  └─ rgbkbd_count = 0   ← root cause
        │
        ├─ EC never initializes AW20198 on boot
        │    └─ GCC stays 0x00 → LEDs off
        │
        └─ EC_CMD_RGBKBD returns "no LEDs"
             ├─ Linux cros_ec_rgbkbd driver: no LED devices created
             └─ cros_kbd_led_backlight: sysfs works, but writes are no-ops
```

### Correct long-term fixes (not yet done)

1. **Fix MrChromebox EC firmware** — set `rgbkbd_count` correctly for taniks boards.  
   Report: https://github.com/MrChromebox/firmware/issues

2. **Linux kernel driver** — a `platform_driver` or `cros_ec_i2c_passthru` helper that initializes AW20198 directly when `cros_ec_rgbkbd` reports zero LEDs.  
   The kernel already has `drivers/leds/leds-aw200xx.c` but that's for a different (incompatible) chip family.

---

## Porting to other Chromebook models

If you have a different Chromebook with an AW20198 and the same symptom, change these constants in `aw20198-backlight`:

```python
I2C_PORT = 3          # EC I²C bus number (try 0–5)
I2C_ADDR = 0x20       # AW20198 I²C address (usually 0x20)
NUM_LEDS     = 66     # number of RGB LEDs (= keyboard key count)
NUM_CHANNELS = 198    # NUM_LEDS × 3
SWSEL        = 10     # number of SW scan lines − 1
```

To find the correct I²C port and address, scan the EC buses:

```bash
# Requires ectool:
ectool i2cxfer <port> 0x20 1 0  # try ports 0-5 until you get a non-error response
```

Or use the `ec_i2c_scan.py` script in the `tools/` directory of this repo.

---

## Files in this repository

```
chromebook-aw20198-backlight/
├── aw20198-backlight          # main Python script (install → /usr/local/bin/)
├── install.sh                 # installer (run with sudo)
├── systemd/
│   └── aw20198-backlight.service  # boot service
├── sleep-hook/
│   └── aw20198-backlight      # systemd-sleep hook (resume fix)
├── docs/
│   └── investigation.md       # full debugging journal / discovery notes
├── LICENSE                    # MIT
└── README.md
```

---

## Contributing

Issues and PRs welcome, especially:

- Reports of this working (or not) on other Chromebook models
- Support for per-key RGB control
- A proper udev rule instead of a systemd service
- An EC firmware patch for MrChromebox

---

## License

MIT — see [LICENSE](LICENSE).
