# Lumen: plan to make light control reliable

*Revised 7 December 2026 after ChatGPT's and Gemini's reviews. Nothing here has been built yet.*

**Short version (revised).** First, Lumen will stop pretending: every tap shows whether each light really confirmed it, and a built-in "Check my lights" run proves what is actually wrong with each device, signing included, without you testing anything by hand. Then the proven fixes follow. Persistent connections and lights-report-themselves come later, only if the check shows they're needed.

**Original short version.** The most likely reason your lights ignore taps is not Wi-Fi or distance. Newer WiZ firmware only obeys commands that carry a security signature, and Lumen doesn't sign. It does still **read** the lights, so they show up and then ignore you. On top of that, Lumen gives up too quickly when a light is slow, and it treats a light's "no" as a "yes". The plan fixes all three, using the methods that Home Assistant's WiZ support uses (it is open source and widely used). Apple Home stays for automations and as a backup, not as the main way to control lights.

---

## 1. What I found

### 1.1 Newer WiZ firmware rejects unsigned commands (the likely main cause, to be proven)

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
- With a home hub, Apple sends an app's command phone → Apple TV → light: two network hops instead of one ([Apple developer forums](https://developer.apple.com/forums/thread/788785)).
- Matter over Wi-Fi also depends on router features (IPv6, multicast) that apartment and internet-provider routers often get wrong ([connectivity guide](https://riddix.github.io/home-assistant-matter-hub/guides/connectivity-issues)).

### 1.5 How others do it

- **WiZ's own app:** each light keeps a connection to WiZ's cloud. On the same Wi-Fi the app also talks to lights directly, and it has the signing key automatically ([discussion](https://github.com/sbidy/wiz_light/discussions/85)).
- **Philips Hue:** its bulbs don't use your Wi-Fi at all. They form their own low-power radio mesh (Zigbee) to a wired Bridge, and apps talk to the Bridge. That's why Hue is so dependable, and why no app can make Wi-Fi bulbs work quite the same way.
- **Home Assistant / pywizlight:** direct local control with signing, patient resends, one connection per light, and lights reporting their own changes. This is the best-documented reliable method for WiZ, so it's the model for Lumen.

---

### 1.6 What the review added

- **A second false-success bug.** Lumen changes the screen straight away and never puts it back if the light refused. Siri can say "All lights off" after failures. Fixing the network code alone isn't enough.
- **Signing isn't proven yet.** The error code alone doesn't prove it. WiZ has two security settings ("Only verified controls" and "Allow all controls"), and one report shows a 1.38 bulb accepting on and brightness but refusing off. So the app must test, not assume.
- **An old command can undo a new tap.** Lumen's read-back check can resend an older command after a newer tap, and the slider uses a separate path. Longer retries would make "off then quickly on" more likely to end off.
- **Keep checking, even with push.** Home Assistant still checks lights regularly, and iPhones pause apps. Push alone isn't safe.
- **"Replaced by a newer tap" also counts as success today** (Gemini, confirmed in the code). Lumen needs a proper result, not a yes/no.
- **Widgets, Control Centre and Siri** run the same code in small, short-lived helpers. They need the signing key too, and they can't wait 13 seconds.
- **Error codes mean different things.** "Invalid params" (-32602) usually means unsigned; "Security error" (-32605) means a wrong key or a clock that's off (e.g. a light that just got power back). They need different fixes.
- **Wrong-light risk.** Lumen trusts a saved address without checking the light's hardware ID. If the router hands that address to another WiZ light, Lumen could control the wrong lamp. On big networks it also scans only part of the range.

---

## 2. What I recommend

Keep direct control on your Wi-Fi and Apple Home for automations, but change the order: **make Lumen honest and self-diagnosing first**, let the evidence decide the fix, then add the fixes. Nothing for you to test by hand.

---

## 3. What changes in the app, in build order

### 3.1 Honest results everywhere

- Each light keeps two states: what you **asked** for and what the light last **confirmed**.
- A tap changes the screen at once with a small "sending" mark. If the light refuses, the screen goes back and says why. If there's no answer, it says "Couldn't confirm".
- Rooms, widgets and Siri report real results, e.g. "8 of 9 lights off. Hallway didn't respond."
- Every send ends in exactly one of: **succeeded**, **refused** (with the error code), **replaced by a newer tap**, or **no answer**. Only "succeeded" counts as done.
- After a tap's retries fail, the light shows the problem straight away. The longer grace period is only for background checks, never for something you just tapped.

**What you notice:** the app never claims a light switched when it didn't.

### 3.2 "Check my lights" (automatic diagnosis)

One button in Settings (and offered automatically the first time a light refuses). It takes about a minute and, for every device:

- reads its type, model, firmware and current state;
- sends a harmless test (for example a 1% brightness nudge and back), first unsigned, then signed if a key is set up, and reads back each time;
- times each answer and records the exact error.

Lumen also spots lights that need signing as soon as it finds them (newer firmware marks its replies with `"env":"pro"`), so it can warn you before a tap fails. Each refusal's exact error code is kept, so "missing key" and "wrong key or clock" get different advice.

It ends with one plain result per light ("Works", "Needs WiZ permission", "Slow but works", "Not reachable") and a single **Share** button. No passwords or keys are ever included in what's shared.

**"Needs WiZ permission"** only shows when the test proves signing makes the difference. Then Lumen offers the fix:

- **Easiest:** turn on **Allow all controls** in the WiZ app (exact steps shown, button opens the WiZ app).
- **Most secure:** export from the WiZ app (**Home settings → Integrations → Local integrations → Export**) and pick the file in Lumen, or paste the 32-character key. Lumen keeps only the key, in the iPhone's keychain shared with Lumen's widgets (stays on this phone; works on the Lock Screen after the first unlock). The export also gives Lumen the full list of your WiZ devices (see 3.5).

### 3.3 The newest tap always wins

- Every action on a light gets a running number. Before any resend, correction or screen update, Lumen checks it's still the newest one; if not, it's dropped.
- The slider, the final slider value, taps, widgets and Siri all go through this one path.
- The read-back check covers everything you asked for (power, brightness, warmth, colour, scene), and waits for fades to finish.
- Room and All off commands go to each light 20 ms apart instead of all at once, which apartment routers handle better.
- Widgets, Control Centre and Siri use a quick mode: signed, about 2–3 seconds of retries, then an honest answer.
- Resends become more patient (Home Assistant's pattern: about 0.75, 2.25, 5 and 8 seconds), which is only safe because of the running number.

**What you notice:** "off, then quickly on" ends on. Dozing lights catch up instead of being written off.

### 3.4 Steady checking with clear reasons

- Lumen keeps checking lights regularly, but each light gets a grace period before "Not responding".
- When you unlock the phone, open the app or Wi-Fi changes, it re-reads every light straight away.
- It tells apart: **your phone isn't on home Wi-Fi**, **Lumen isn't allowed on the local network** (with the button to fix it), and **one light is unreachable**.

### 3.5 Each light identified by its hardware ID

- The hardware ID is the light's identity; its address is just where it was last seen. Every answer is checked against the ID, so Lumen can't control the wrong lamp.
- Searching covers your whole network, not just part of it.
- With the WiZ export, Lumen knows every device you own, so a missing one shows as "Known to WiZ, not reached yet" (your 9th device) instead of silently missing.

### 3.6 Apple Home (kept)

Automations (wake-up fade, timers, arrive/leave) stay in Apple Home so your Apple TV runs them while your phone is away. A fallback to Apple Home for direct taps is **not** planned unless the check shows a light only works that way.

### 3.7 Deferred until the check shows a need

- One open connection per light, kept open.
- Lights reporting their own changes (push on port 38900).
- Requesting Apple's broadcast permission for faster finding.

---

## 4. Testing before you get it

- The pretend lights in the build checks act like new firmware: refuse unsigned commands, check signatures and timestamps, doze, drop messages, and in one case **carry out a command but lose the reply**. Another pretend light swaps addresses with a neighbour.
- Signing is checked against pywizlight's known-answer example and a multi-setting command, on the exact bytes sent.
- Pass bar, all automatic: zero false "done" messages, zero commands to the wrong light, zero old commands overriding a newer tap, and time-to-confirmed recorded for every test.
- On your phone, the "Check my lights" result is the real-world test. You just tap it once and share the result.

## 5. Technical summary (for reviewers)

- **App:** native SwiftUI, iOS 26, https://github.com/its2107org/Lumen. Network: `Shared/Core/WizLink.swift`; changes and re-finding: `Shared/Core/LightControl.swift`; app state and polling: `App/Model/LightsModel.swift`.
- **Phase 1:** requested vs confirmed state; replace `Outcome.heard` (which treats `.superseded` and error replies as success) with `succeeded / rejected(code,message) / superseded / timedOut`; per-light results returned to UI, widgets and App Intents.
- **Phase 2:** in-app diagnostic: `getSystemConfig`/`getModelConfig`, unsigned vs signed nudge-and-readback, timings, errors; shareable report with key, export link and raw file excluded. Key from the WiZ export file via Files import, stored as a device-only shared Keychain item. Signing: compact `params` JSON incl. `sigTs`, base64 HMAC-SHA256 keyed by hex-decoded `udp_signing_key`, `env:"pro"`; `params` serialized once to compact bytes and spliced verbatim into the envelope, so the signed bytes are exactly the sent bytes; signed once per logical request and re-signed if older than 30 s (the bulb rejects ~60 s); `env:"pro"` in getPilot replies flags signing-required at discovery; -32602 and -32605 recorded separately; `registration` signed when a key exists.
- **Phase 3:** per-bulb monotonic sequence numbers gating retries, corrective writes and UI updates; slider previews on the same path; full-field readback with fade allowance; pywizlight backoff in the app; one-shot extension mode (≤3 s, no listeners) for widgets and intents; 20 ms stagger for group commands; active-tap failure surfaced immediately, passive availability on a grace period.
- **Phase 4:** polling fallback with grace period; re-read on unlock, resume and Wi-Fi change; distinguish off-network, Local Network denied, and single bulb unreachable.
- **Phase 5:** MAC as identity, IP as cached location, validate MAC on every reply; full-subnet sweep, known addresses probed first; WiZ export as expected inventory.
- **Deferred:** persistent per-bulb sockets, push on 38900, multicast entitlement, Apple Home fallback. If push is built later: close on background, rebind/re-register/refresh on active and on NWPathMonitor changes, SO_REUSEADDR, polling fallback if bind fails, never in extensions; prefer NWConnection for long-lived sockets; relocate must tear down and reopen the per-bulb socket.
