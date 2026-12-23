# [Edge Driver] Ergomotion Bed: local control of Keeson-based adjustable bases, with real position feedback

I wanted my Ergomotion adjustable base in SmartThings without depending on a cloud, so I reverse-engineered its Keeson Wi‑Fi controller and wrote an Edge driver for it. Everything runs on the hub and talks directly to the bed on your LAN. It doesn't use a cloud or a linked account, and it keeps working when the internet is down.

The bed reports its status back, so the app shows the bed's **real** state: head and foot positions, massage levels, the timer and the vibration pattern, including changes made with the hand remote.

## Features

* **Motion card** (SmartThings `motionBed`):
  * **Hold-to-move** Head / Foot / Elevation (lumbar): the bed moves while you hold and stops when you let go
  * **Preset, Preset 2, Zero gravity, Flat** buttons
  * **Current mode** shown on the card: the driver learns where each preset puts your bed
* **Head and Foot Position sliders** (0–100 %) based on the bed's real reported position: set 60 % and it goes to 60 %
* **Lumbar slider** (estimated from motor run time, since the bed doesn't report lumbar)
* **Massage card**: on/off, head / foot / whole intensity (Off–High), 10/20/30‑minute timer, and **"Ends at"** for the current massage
* **Vibration pattern** slider (3 pulse speeds + continuous)
* **Online status**: the device goes **offline** in SmartThings if the bed stops responding, and comes back by itself
* Head/foot travel **auto-calibrates** the first time you drive each to 100 %

## Requirements

* Hub that runs Edge drivers
* Ergomotion base with a **Keeson controller + Wi‑Fi module**, already on your Wi‑Fi
* The bed's **IP address** (a DHCP reservation is recommended)

Tested on my own Ergomotion base. Other Keeson-based bases (some Serta, Tempur, GhostBed, Askona) may work too, but they're untested. Please let me know if you try one!

## Install

**Channel:** https://bestow-regional.api.smartthings.com/invite/r3MyN0639J2p

1. Enroll your hub in the channel and install **Ergomotion Bed Driver**.
2. In the app: **+ → Add device → Scan for nearby devices**. An **Ergomotion Bed** device is created (scan once per side for a split base).
3. Open it → **⋮ → Settings** → enter the **Bed IP Address**.
4. **Calibrate:** set Head Position to 100 %, then Foot Position to 100 % (once).
5. **Lumbar:** time your lumbar from fully down to fully up and enter it in *Lumbar full travel (seconds)*.
6. **Presets:** press Preset, Preset 2 and Zero gravity once each and let them finish, so the driver learns them.

## Settings

Bed IP Address · Lumbar full travel (s) · Preset settle time (s) · Head/Foot max travel (0 = auto) · Relearn preset position (for when you reprogram a memory button)

## Known limitations

* The massage controls use SmartThings' new **proposed** massage capabilities, so SmartThings may still change how they look or behave.
* **Lumbar position is estimated**; the bed doesn't report it.
* The bed only reports status when asked, and **asking stops any movement in progress**. If a refresh lands while you're holding a button on the hand remote, the movement stops, so just press it again. A running massage is not affected.
* Hand-remote changes show up on the next refresh or command rather than instantly.
* Changing the timer during a massage briefly restarts the massage, the same way the remote does it.

## Troubleshooting

Run `smartthings edge:drivers:logcat`, pick **Ergomotion Bed Driver**, refresh the device, and post the `[Bed] head=… foot=…` lines along with any errors. Common issues:

* *Switch off / device offline*: wrong IP, the IP changed, or the hub and bed are on different subnets/VLANs
* *Percentages look off*: calibrate by setting Head and Foot to 100 % once
* *Preset not highlighted*: press it once so it's learned, or use *Relearn preset position* if you reprogrammed the button

## Credits

Protocol work built on the Keeson UART breakdown on the Home Assistant community and AlexxIT's Ergomotion integration for Home Assistant. Thanks to both!

This is an unofficial community driver, not affiliated with Ergomotion, Keeson or SmartThings. Feedback, bug reports and feature requests are welcome, especially from anyone with a different Keeson-based base or a split king!
