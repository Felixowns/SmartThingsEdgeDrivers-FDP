**Bond-Raw-Signal** is a SmartThings Edge driver that controls your **Bond Bridge / Bond Bridge Pro** entirely over your local network. No Bond cloud, no linked service: the SmartThings hub talks straight to the Bridge using the Bond Local API.

It picks up everything you've set up in the Bond app and creates a SmartThings device for each one. Every device can run in two modes:

* **Bond configuration**: works the way the Bond app does (Bridge actions, state read from the Bridge).
* **Custom (raw signals)**: the driver sends the RF codes the Bridge learned from your remote itself. This allows things Bond can't do, like **position control for hold-to-run motors** (pergola louvers, awnings), fan speed remapping, one-button momentary triggers, and multi-press remotes.

You can switch each device between the two modes in its settings.

### Channel invite
**https://callaway.smartthings.com/channels/2a034761-9a9f-456c-bb58-f65efb66c12a**

Accept the invite → **Available Drivers** → install **Bond-Raw-Signal**.

---

### Features
* Finds Bond Bridges automatically (mDNS), with manual IP as a fallback
* Reads the local token automatically after a Bridge power cycle, or you can enter it yourself
* **Ceiling fans**: on/off, 4 speed steps mapped to your fan's real speeds, light on/off, light dimmer, **Winter mode (reverse direction) on the fan device itself**, Breeze button
* **Separate "Fan Light" device** for every fan with a light, so it gets its own tile and shows up as its own light in Alexa/Google
* **Shades / pergolas**: open, close, pause, position slider. Custom mode positions hold-to-run motors by counting RF bursts
* **Lights / single buttons**: normal light switch, or a momentary trigger whose switch resets itself (handy for "Alexa, turn on the gate")
* **Shark misting fan** layout: power, speed 1–5, Boost, Mist, Swing, Breeze
* **Fix-state settings** to resync SmartThings with the real device without sending anything
* Runs 100% locally on the hub

### Supported Bond devices

| Bond type | SmartThings device |
|---|---|
| Ceiling fan | Fan + "Fan Light" (if it has a light) |
| Motorized shade | Shade / blind with position slider |
| Light | Light, or momentary trigger in Custom mode |
| Fireplace / Generic / other | On/off switch |

### Requirements
* SmartThings hub that runs Edge drivers
* Bond Bridge or Bridge Pro on firmware v2+, on the **same network** as the hub
* Devices already set up in the Bond app
* For Custom mode, the remote's buttons must be **learned** in the Bond app (Bond template devices have no raw signals)

---

### Setup
1. Install the driver from the channel above.
2. SmartThings app → **+** → **Add device** → **Scan for nearby devices**. A **Bond Bridge** device is created. (If it isn't found automatically, a blank "Bond Bridge" device is created. Enter the IP in its settings.)
3. **Token**, pick one:
   * **Automatic:** unplug the Bridge, plug it back in, and **within 10 minutes** press **Refresh** on the Bond Bridge device.
   * **Manual:** copy the Local Token from the Bond app (Bridge settings → Advanced) into the Bond Bridge device's settings.
4. Your Bond devices appear automatically.

Added a device or learned new buttons in the Bond app later? Just press **Refresh** on the Bond Bridge device. Existing devices keep their names, rooms and routines.

---

[details="Ceiling fan details & settings"]

Controls depend on what your Bond fan supports:

| Bond fan has | You get |
|---|---|
| always | Fan on/off + speed, Light on/off, Light dimmer button |
| Direction | **Winter mode (reverse)** switch |
| Breeze | **Breeze / random** button |

| Setting | Default | What it does |
|---|---|---|
| Device behavior | Bond | Bond / Custom (raw signals) / Shark misting fan |
| Fan speed for step 1–4 | 0 = auto | Real fan speed for each SmartThings step (e.g. 6-speed fan: 1, 3, 5, 6) |
| Fix light state | No change | Mark light on/off without sending anything |
| Fix winter mode state | No change | Same for direction |
| Dimmer press length (ms) | 3000 | How long the dimmer is held per press |

With toggle-only remotes, the driver only presses the toggle when the state actually needs to change, so "turn light on" never turns it off.
[/details]

[details="Shades, pergolas & awnings (burst positioning)"]

**Bond mode:** Open / Close / Hold, plus SetPosition when the Bridge supports it.

**Custom mode** is built for hold-to-run motors that can't report position (e.g. pergola louvers). Each RF burst moves the motor a little, and the driver counts bursts to know where it is:

* Moving 20% → 70% sends 50% of the "full open" bursts.
* Going to 0% or 100% adds a few extra bursts so the motor runs into its end stop, which also re-zeroes the position.
* Pause stops mid-move and keeps an accurate position.

| Setting | Default |
|---|---|
| Bursts for full OPEN | 45 |
| Bursts for full CLOSE | 45 |
| Extra bursts at 0% / 100% | 5 |
| Burst interval (ms) | 620 |

**Calibrate:** close fully, count the bursts it takes to open fully, and enter that number. Do the same for close.
[/details]

[details="Lights & single-button devices"]

* **Bond mode:** normal light on/off.
* **Custom mode:** momentary trigger for one-button devices (gates, doors that close themselves, scenes). You get a button plus a switch that turns itself off after a few seconds (default 3), so voice commands work every time.
[/details]

[details="Shark misting fan"]

Set a fan's **Device behavior** to **Shark misting fan (custom)**. Every Shark button is a toggle or a cycle, so the driver tracks each feature and presses the button the right number of times:

| Control | Behavior |
|---|---|
| Power | On/off (off resets everything, like the fan does) |
| Speed 1–5 | Steps up/down |
| Boost | On/off |
| Mist | Off → High → Medium → Low |
| Swing | Off → Narrow → Medium → Wide |
| Breeze | Off → Breeze 1 → Breeze 2 |

Settings: speed step mapping, speed after power on, time between presses, and Fix settings for every feature.
[/details]

[details="Troubleshooting"]

| Problem | Fix |
|---|---|
| Scan finds nothing | Same network/VLAN? Enter the IP in the blank Bond Bridge device |
| "no token" in logs | Power-cycle the Bridge, press Refresh within 10 min, or enter it manually |
| "could not read devices" | IP changed (set a DHCP reservation) or wrong token |
| Custom mode does nothing, "no raw signal" | Device came from a Bond template. Learn the buttons in the Bond app, then Refresh the Bridge |
| Light/fan state backwards | Use the Fix settings (RF remotes are one-way) |
| Shade stops short / overshoots | Recalibrate burst counts, then adjust Extra bursts |

Please include logs (`smartthings edge:drivers:logcat`), your Bridge model/firmware and the Bond device type when reporting issues.
[/details]

---

### Known limitations
* Changes made from the Bond app or a physical remote show up on the next refresh or command (no push updates yet)
* Bond groups and scenes aren't imported
* No fan timers, up/down lights, shade tilt or fireplace flame level yet
* Custom mode needs learned raw signals

Feedback, bug reports and device requests are welcome below!

*Community driver, not affiliated with Bond/Olibra or SmartThings.*
