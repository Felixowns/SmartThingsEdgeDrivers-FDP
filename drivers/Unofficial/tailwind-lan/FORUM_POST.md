# [Edge Driver] Tailwind LAN – 100% local control of Tailwind iQ3 garage door controllers

I wanted my garage door in SmartThings without relying on any cloud, so I wrote an Edge driver for the **Tailwind iQ3** using Tailwind's official **Local Control API**. Everything runs on the hub and talks directly to the iQ3 on your LAN: no Tailwind cloud, no linked service, and it keeps working when the internet is down.

## Features

* **Auto-discovery** (mDNS), with a manual IP fallback
* **One device per door** (up to 3 per iQ3), created automatically
* **Instant status**: the iQ3 pushes changes to the hub over UDP, so the door updates within about a second even when it's opened by a remote, the wall button or the Tailwind app
* Backup polling (default 60 s) in case a push is missed
* **Opening / Closing** state while the door travels
* **Partial open** button with an adjustable run time
* **Door lockup** shown as a tamper alert
* Controller extras: **Wi-Fi signal**, **status LED brightness** (turn that green light off at night), **Identify** (blink), **Reboot**
* Toggle for the iQ3's **cloud watchdog**, so it doesn't reboot itself when your internet is down (fw 10.61+)
* Re-finds the controller automatically if its IP changes
* Works in both **dry contact** and **digital control** modes
* Tailwind Light controller support (untested, I don't own one)

## Requirements

* Hub that runs Edge drivers
* Tailwind iQ3 on **firmware 9.96+** (Identify/Reboot need 10.10+, the watchdog toggle needs 10.61+)
* Your **Local Control Key**: log in at web.gotailwind.com → **Local Control Key** → create one if none is shown (the controller must be online)

## Install

**Channel:** https://bestow-regional.api.smartthings.com/invite/r3MyN0639J2p

1. Enroll your hub in the channel and install **Tailwind LAN**.
2. In the app: **+ → Add device → Scan for nearby devices**. A **Tailwind iQ3** device is created. (It shows with a hub icon; that's just the controller.)
3. Open it → **⋮ → Settings** → enter your **Local Control Key** (and the IP if it wasn't discovered).
4. Pull down to refresh. **Tailwind iQ3 Door 1** appears in a few seconds.

## Devices

**Tailwind iQ3 (controller):** Signal Strength · Refresh · Status LED (level 0-100) · Identify · Reboot

**Tailwind iQ3 Door N:** Door Control (open/close) · Contact Sensor (open/closed, good for routine conditions) · Tamper (door lockup) · Partial open button

**Settings:** Local Control Key · IP address · Instant status (UDP push) on/off · Backup poll interval · Cloud connection monitoring · per door: Travel time and Partial open time

## Known limitations

* **No opener light or lock control.** Tailwind's local API only exposes open/close/partial open, even in digital mode. If Tailwind adds a light command, I'll add it.
* Doors report only open or closed, so Opening/Closing is time-based (set *Door travel time* to match your door).
* The API is plain HTTP on your LAN, secured by the 6-digit key.
* Commands sent through the local API still trigger the Tailwind app's "Local Network Control opened…" phone notification. You can turn those off in the Tailwind app.

## Troubleshooting

If something doesn't work, run `smartthings edge:drivers:logcat`, pick **Tailwind LAN**, refresh the controller, and post the lines starting with `tailwind:`. Each refresh logs the controller's full status, which makes problems easy to track down. Common ones:

* *No door device*: the key isn't set yet, so enter it and refresh
* `status failed … device:`: wrong or regenerated key
* `timeout`: wrong IP, or the hub and the iQ3 are on different VLANs/subnets

## Credits

Built on Tailwind's published Local Control API: https://github.com/Scott--R/Tailwind_Local_Control_API. Thanks to Tailwind for publishing it.

This is an unofficial community driver, not affiliated with Tailwind or SmartThings. Feedback, bug reports and feature requests are welcome, especially if you have a multi-door setup or a Tailwind Light!
