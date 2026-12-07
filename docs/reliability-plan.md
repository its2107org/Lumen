# Lumen: plan to make light control reliable

*Draft for review, 7 December 2026. Nothing here has been built yet.*

**Short version.** The most likely reason your lights ignore taps is not Wi-Fi or distance. Newer WiZ firmware only obeys commands that carry a security signature, and Lumen doesn't sign. It does still **read** the lights, so they show up and then ignore you. On top of that, Lumen gives up too quickly when a light is slow, and it treats a light's "no" as a "yes". The plan fixes all three, using the methods that Home Assistant's WiZ support uses (it is open source and widely used). Apple Home stays for automations and as a backup, not as the main way to control lights.

---

## 1. What I found

### 1.1 Newer WiZ firmware rejects unsigned commands (the main cause)

- From around firmware 1.34 (and confirmed on 1.38 and 1.39), WiZ lights require a **signature** on every command that changes them (`setPilot`). Reading a light (`getPilot`) still works without one.
- A command without a signature gets the reply `error -32602 "Invalid params"`. A wrong signature gets `-32605 "Security error"`.
- The signature is an HMAC-SHA256 of the command's settings, using a secret key that belongs to your WiZ "home". The command also carries a timestamp (`sigTs`, seconds); one about 60 seconds old is refused.
- The key can be exported from the WiZ app: **Home settings → Integrations → Local integrations**. The export contains a `udp_signing_key` of 32 hex characters.
- WiZ also has a switch, **Settings → Security → Allow all controls**. Users report that turning it on lets unsigned commands work again.
- Lumen sends unsigned commands. Worse, today's code counts **any** reply as success, including that error. So the app shows the light as switched while the light did nothing. That matches "I turn the lights off and nothing happens". It also explains why control was always patchy: lights on older firmware obey, newer ones don't.

Sources: [pywizlight issue 213](https://github.com/sbidy/pywizlight/issues/213), [pywizlight pull request 216 (adds signing)](https://github.com/sbidy/pywizlight/pull/216), [Home Assistant issue 183004](https://github.com/home-assistant/core/issues/183004), [WiZ FAQ: local communication](https://faq.wizconnected.com/hc/en/7-wiz-v2/faq/548-disabling-local-network-communication), [Home Assistant WiZ docs ("Allow local" and "Allow all controls")](https://www.home-assistant.io/integrations/wiz).

### 1.2 Lumen gives up far too quickly on slow lights

- WiZ lights save power by dozing on Wi-Fi between messages, so some answer only after a second or more.
- **pywizlight**, the library behind Home Assistant's WiZ support, resends at 0, 0.75, 2.25, 5.25, 8.25 and 11.25 seconds and waits up to 13 seconds in total. It keeps **one open connection per light**, and sends **one message at a time per light**.
- Lumen resends for only about 2.5 seconds on a change and about 1.1 seconds on a status check. It also opens a new connection for every message and checks every light every 4 seconds.
- Result: slow lights are marked "Not responding" when they are fine, and a search can miss a light (your 9th device).

Source: [pywizlight bulb.py](https://raw.githubusercontent.com/sbidy/pywizlight/master/pywizlight/bulb.py).

### 1.3 Lumen asks constantly instead of being told

- Home Assistant doesn't keep asking each light how it looks. It sends a `registration` message, and the light then **reports to the phone by itself** (`syncPilot`) whenever it changes, plus a regular heartbeat. It re-registers every 20 seconds.
- Lumen asks every light every 4 seconds. That adds traffic, and one missed answer makes a light flicker to "Not responding".

### 1.4 Apple Home / Matter is not the fix

- WiZ lights made since 2021 can join Apple Home through Matter (WiZ app → Integrations → Matter, firmware 1.29 or newer).
- But through Matter you get only on/off, brightness and colour: no WiZ scenes.
- User reports for WiZ over Matter are poor: frequent "No response" ([Home Assistant community](https://community.home-assistant.io/t/feedback-wiz-bulbs-a-product-to-avoid-to-use-with-matter/774987), [Homey community](https://community.homey.app/t/wiz-matter-local-or-cloud/139601), [MacRumors](https://forums.macrumors.com/threads/help-matter-devices-have-no-response-in-apple-home.2433800)).
- One Home Assistant report says switching off also fails over Matter on firmware 1.38 ([issue 177463](https://github.com/home-assistant/core/issues/177463)).
- With a home hub, Apple sends an app's command phone → Apple TV → light: two network hops instead of one ([Apple developer forums](https://developer.apple.com/forums/thread/788785)).
- Matter over Wi-Fi also depends on router features (IPv6, multicast) that apartment and internet-provider routers often get wrong ([connectivity guide](https://riddix.github.io/home-assistant-matter-hub/guides/connectivity-issues)).

### 1.5 How others do it

- **WiZ's own app:** each light keeps a connection to WiZ's cloud. On the same Wi-Fi the app also talks to lights directly, and it has the signing key automatically ([discussion](https://github.com/sbidy/wiz_light/discussions/85)).
- **Philips Hue:** its bulbs don't use your Wi-Fi at all. They form their own low-power radio mesh (Zigbee) to a wired Bridge, and apps talk to the Bridge. That's why Hue is so dependable, and why no app can make Wi-Fi bulbs work quite the same way.
- **Home Assistant / pywizlight:** direct local control with signing, patient resends, one connection per light, and lights reporting their own changes. This is the best-documented reliable method for WiZ, so it's the model for Lumen.

---

## 2. What I recommend

Keep talking to the lights directly on your Wi-Fi (fastest, all features), but do it the way Home Assistant does, and add signing. Apple Home stays for automations, and later as a backup for any light that stops answering.

---

## 3. What changes in the app

### 3.1 One-time "Connect to WiZ" step (new)

The first time a light refuses a command, Lumen shows a short card with two ways to fix it:

- **Easiest:** turn on **Allow all controls** in the WiZ app. The card has exact steps and a button that opens the WiZ app.
- **Most secure:** let Lumen sign its commands like the WiZ app does. In the WiZ app go to **Home settings → Integrations → Local integrations → Export** and share it to Lumen. Lumen reads the key and stores it in the iPhone's keychain (encrypted, never leaves the phone, never in the code or online).

After that, every command is signed with a fresh timestamp, including each resend.

**What you notice:** taps actually work. If a light still refuses, Lumen says why in plain words ("This light needs permission from the WiZ app") instead of pretending it worked.

### 3.2 Patient, orderly sending (rebuilt)

- One open connection per light, kept for the life of the app session.
- One message at a time per light; a newer tap replaces an older one that hasn't gone yet, so the light always ends up where you left it.
- Resends follow Home Assistant's pattern: right away, then at about 0.75, 2.25, 5 and 8 seconds.
- Only a reply that says **success** counts. An error is shown as an error.
- After a change, Lumen reads the light back once to confirm it took.

**What you notice:** a tap goes out instantly (the screen changes at once). A dozing light catches up within a second or two instead of being written off.

### 3.3 Lights report their own changes (new)

- Lumen registers with each light, and lights tell the phone when they change (including if you use a wall switch or the WiZ app). It re-registers every 20 seconds while the app is open.
- The 4-second polling stops.

**What you notice:** the app shows the real state of each light, updating by itself, with far less Wi-Fi chatter.

### 3.4 Honest status (changed)

- "Not responding" appears only after about a minute with no heartbeat and no reply, not after one missed answer.
- Three clear states per light:
  - **Ready.**
  - **Needs WiZ permission:** it answered but refused. Tapping it opens the fix from 3.1.
  - **Not responding:** off at the wall or off the Wi-Fi.

**What you notice:** no more flickering "disconnected" messages.

### 3.5 Better finding (changed)

- The search lasts about 10 seconds, asking each address several times with growing gaps, so dozing lights answer.
- The Find lights list shows each device's **type** (colour bulb, white bulb, filament, plug), its **model** and whether it **accepts commands** yet. You can see your 9th device even before you control it.
- **Flash** to identify still works, and so do Add and Add all.

### 3.6 One-screenshot connection report (new)

Settings → Connection shows, for every light: its address, last reply, last error and signing status, plus a summary of the last search. If anything is still wrong, one screenshot gives everything needed, with no back-and-forth.

### 3.7 Apple Home (kept, narrowed)

- Automations (wake-up fade, timers, arriving and leaving) stay in Apple Home, because your Apple TV runs them while your phone is away.
- **Later, optional:** for lights you've also added to Apple Home, Lumen could fall back to Apple Home if direct control fails. This would only come after 3.1–3.5 are proven on your lights.

---

## 4. Testing before you get it

- The pretend lights used in the build checks will act like new firmware: they refuse unsigned commands, check signatures and timestamps, doze, and drop messages.
- A known-answer test checks Lumen's signatures against the example in pywizlight's own tests.
- Pass bar: every pretend light found, and every switch landing, with signing both on and off.

## 5. Open questions for review

1. Is the signature exactly HMAC-SHA256 over the compact `params` JSON including `sigTs`, in the order sent? This will be checked against pywizlight's known-answer test before shipping.
2. iOS can't send broadcast messages without a special Apple permission (`com.apple.developer.networking.multicast`). Is it worth requesting it, so finding becomes a single broadcast like Home Assistant's?
3. Push updates need the phone to listen on UDP port 38900 while the app is open. Any iOS limits to watch for?
4. Is there a better way than "Allow all controls" or exporting a key that keeps setup to one step?

## 6. Technical summary (for reviewers)

- **App:** native SwiftUI iPhone app, iOS 26, open source at https://github.com/its2107org/Lumen. Main network code: `Shared/Core/WizLink.swift` (UDP messages), `Shared/Core/LightControl.swift` (changes, re-finding moved lights), `App/Model/LightsModel.swift` (app state, polling).
- **Current protocol use:** JSON over UDP to port 38899 (`getPilot`, `setPilot`, `getSystemConfig`, `getModelConfig`). Discovery is a unicast sweep of every address on the subnet, because broadcast is blocked without the multicast entitlement.
- **Planned changes:**
  - signed `setPilot` (`env:"pro"`, `params.sigTs`, base64 HMAC-SHA256 keyed by the hex-decoded `udp_signing_key`), with the key in the Keychain;
  - persistent per-bulb sockets and a per-bulb serial send queue;
  - pywizlight backoff (0 / 0.75 / 2.25 / 5.25 / 8.25 s);
  - success-only acknowledgement;
  - `registration` push on port 38900, re-registered every 20 s, instead of 4-second polling;
  - availability based on a ~60 s heartbeat;
  - device type and model shown in discovery;
  - an in-app diagnostics page.
