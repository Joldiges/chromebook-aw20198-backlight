# Investigation Journal: AW20198 Keyboard Backlight on taniks Chromebook

This document records the full debugging process used to identify and fix the
keyboard backlight issue on the Lenovo IdeaPad Gaming Chromebook 16 IAU7.

---

## System

- **Machine:** Lenovo IdeaPad Gaming Chromebook 16 IAU7 ("2.5K Gaming Chromebook")
- **EC codename:** `taniks`
- **EC chip:** NPCX993F
- **EC firmware:** MrChromebox `taniks_v2.0.20911-c91ee7328e`
- **OS:** Fedora 44 (also affects Ubuntu and any other Linux distro)
- **Kernel drivers loaded:** `cros_ec`, `cros_ec_lpcs`, `cros_kbd_led_backlight`
- **Kernel driver absent:** `cros_ec_rgbkbd` (not built/loaded; wouldn't help anyway)

---

## Symptom

Keyboard backlight never lights up under Linux. Writing to
`/sys/class/leds/chromeos::kbd_backlight/brightness` succeeds silently but has
no visible effect. During firmware POST on some cold boots, LEDs briefly flash,
confirming the hardware is functional.

---

## Phase 1: Diagnosing the EC RGBKBD subsystem

**Tool used:** `ectool` (ChromiumOS EC utility, available in most distro repos)

```bash
ectool rgbkbdled       # returns "Error code 3" (EC_RES_INVALID_PARAM)
ectool rgbkbd getcount # returns "led_count = 0"
```

`led_count = 0` is the critical finding. It means the EC firmware was compiled
with `rgbkbd_count = 0` for the taniks board — possibly a build-time configuration
error in the MrChromebox EC firmware. The entire RGBKBD subsystem is effectively
disabled, making every RGBKBD command a no-op.

The `cros_kbd_led_backlight` driver creates a working sysfs interface that goes
through the EC RGBKBD command path — those writes hit the no-op handler and return
success without doing anything.

---

## Phase 2: Finding the LED controller on the I²C bus

The ChromeOS EC exposes an I²C passthrough command (`EC_CMD_I2C_PASSTHRU = 0x009E`)
that allows userspace to send raw I²C transactions via the EC to any device on an
EC-attached I²C bus.

We scanned EC I²C ports 0–5 for responsive devices:

```
Port 0: no responses
Port 1: no responses  
Port 2: no responses
Port 3: addr 0x20 → responds! (reads back 0xFF on reg 0x00)
Port 4: no responses
Port 5: no responses
```

**AW20198 confirmed at EC I²C port=3, address=0x20.**

The chip identity was later confirmed: chip ID = `0x71`, consistent with AW20198.

---

## Phase 3: Wrong register map attempts (dead ends)

### Attempt 1: AW200xx (leds-aw200xx.c) register map

The Linux kernel has a driver `drivers/leds/leds-aw200xx.c` for a family of
Aerowin LED controllers. We fetched this driver and applied its register map to
our I²C writes. **This was wrong.** The AW200xx family (AW20036/54/72/108) is
completely different from the AW20198:

| Feature | AW200xx | AW20198 |
|---|---|---|
| Chip ID | 0x18 | 0x71 |
| Page register | 0xF0 | 0xF0 |
| Page values | 0x00–0x05 | 0xC0–0xC2 |
| Unlock needed | No | No |
| GCR/GCC location | Different | 0x00/0x01 on func page |

### Attempt 2: IS31FL3741 unlock protocol

The IS31FL3741 (Lumissil) LED controller uses a write-lock scheme:
- Write unlock key `0xC5` to register `0xFE`
- Then write desired page to register `0xFD`

We tested this; the page register never changed. AW20198 has no such unlock.
Register `0xFD` is just a normal LED channel register on the PWM page.

### Critical mistake: GCC accidentally set to 0x00

During the AW200xx-protocol tests, we wrote register `0x01 = 0x00` believing
it was a sleep-control register (`SLPCR`). On the AW20198, register `0x01` is
`GCC` (global current control), and `0x00` completely disables LED current output.
This mistake caused all subsequent LED-write attempts to show nothing, compounding
the confusion.

---

## Phase 4: Discovering the correct register map

The actual ChromiumOS EC driver source for AW20198 was found in the `coreboot/chrome-ec`
repository:

- `driver/led/aw20198.c` — https://github.com/coreboot/chrome-ec/blob/main/driver/led/aw20198.c
- `driver/led/aw20198.h` — https://github.com/coreboot/chrome-ec/blob/main/driver/led/aw20198.h

Key constants from `aw20198.h`:

```c
#define AW20198_REG_PAGE      0xF0
#define AW20198_PAGE_FUNC     0xC0
#define AW20198_PAGE_PWM      0xC1
#define AW20198_PAGE_SCALE    0xC2

// Function page registers
#define AW20198_REG_GCR       0x00
#define AW20198_REG_GCC       0x01
#define AW20198_REG_RSTN      0x2F
#define AW20198_RESET_MAGIC   0xAE

// GCR fields
#define AW20198_REG_GCR_SWSEL_SHIFT   4
#define AW20198_REG_GCR_SW1_TO_SW11_ACTIVE  10  // 11 SW lines
```

For the `taniks` board specifically (from `board/taniks/led.c`):
```c
#define AW20198_COL_SIZE  11   // 11 SW scan lines
#define AW20198_ROW_SIZE   6   // 6 CS rows
// SWSEL = col_size - 1 = 10
// GCR = (10 << 4) | 1 = 0xA1
```

### Critical insight: page register read-back quirk

The page register (`0xF0`) stores only the lower byte of the page value:
- Write `0xC0` → reads back as `0x00`
- Write `0xC1` → reads back as `0x01`
- Write `0xC2` → reads back as `0x02`

Writing any invalid value (e.g., `0x00`, `0x01`, `0x04`, `0xFD`) silently
keeps the chip on its current page AND maps the write to a channel register
on that page. This explained why all our previous "page switch" attempts
appeared to succeed (no error) while actually doing nothing.

---

## Phase 5: Correct initialization sequence

Using the ChromiumOS EC register map, the correct sequence is:

```
1. Write 0xF0 = 0xC0          (select function page)
2. Write 0x2F = 0xAE          (soft reset — RSTN magic)
   → wait 10ms
3. Write 0xF0 = 0xC0          (re-select function page after reset)
4. Write 0x00 = 0xA1          (GCR: SWSEL=10, enable=1)
5. Write 0x01 = 0xFF          (GCC: max global current)
6. Write 0xF0 = 0xC2          (select scale page)
7. Write 0x00..0xC5 = 0xFF×198 (max scale for all 198 channels)
8. Write 0xF0 = 0xC1          (select PWM page)
9. Write 0x00..0xC5 = <color>×198 (desired brightness/color)
```

After reset, the chip defaults:
- **GCR = 0xB0** (SWSEL=11=12 SW lines, enable=0)
- **GCC = 0x00** (all current disabled ← root cause of darkness)

---

## Phase 6: Verification and result

Script `ec_aw20198_fix.py` was run on the live system with full register readbacks:

```
Chip ID (RSTN reg 0x2F after reset): 0x71  ✓
GCR after write: 0xA1 (expected 0xA1)      ✓
GCC after write: 0xFF (expected 0xFF)       ✓
PWM[0..7]: FF FF FF FF FF FF FF FF         ✓
Scale[0..7]: FF FF FF FF FF FF FF FF       ✓
```

**Result: Keyboard backlight lit up at full white brightness.** All 66 LEDs active.

---

## Summary: Root cause chain

```
MrChromebox EC firmware (taniks_v2.0.20911-c91ee7328e)
  └─ rgbkbd_count = 0  (should be 66 for taniks)
        │
        ├─ EC never calls aw20198_init() on boot
        │    └─ AW20198 stays at GCC=0x00 (power-on default)
        │         └─ Zero current → all 66 LEDs dark
        │
        └─ EC_CMD_RGBKBD_COUNT returns 0
             ├─ Linux cros_ec_rgbkbd probe: no LED devices created
             └─ Linux cros_kbd_led_backlight: sysfs node exists,
                  writes return success but go to no-op EC handler
```

## Fix

Bypass the EC RGBKBD subsystem entirely. Use `EC_CMD_I2C_PASSTHRU` to directly
program the AW20198 over the EC I²C bus. Wrap this in a systemd service (boot)
and a systemd-sleep hook (resume from suspend).

---

## Long-term recommendations

1. **Report to MrChromebox**: File an issue at https://github.com/MrChromebox/firmware
   noting that `rgbkbd_count=0` in the taniks EC firmware prevents backlight init.

2. **Kernel driver**: A proper kernel fix would be a `cros_ec` platform driver
   that handles the case `led_count=0` by attempting direct AW20198 initialization
   via I²C passthrough. The existing `leds-aw200xx.c` driver is for an incompatible
   chip family and cannot be adapted directly.

3. **EC firmware source fix**: In `board/taniks/led.c`, `AW20198_COL_SIZE` and
   `AW20198_ROW_SIZE` define the matrix; `rgbkbd_count` should be set to
   `AW20198_ROW_SIZE * AW20198_COL_SIZE = 66`.
