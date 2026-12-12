# Claude Glasses for iOS

Claude on Ray-Ban Meta glasses, from an iPhone. An iOS port of
[martucc/rayban-claude](https://github.com/martucc/rayban-claude) (Android), built on Meta's
[Wearables Device Access Toolkit](https://github.com/meta/meta-wearables-dat-ios) 1.1.1.

Not affiliated with Meta or Anthropic. Personal use only.

## What works

- **Hands-free:** say "Claude, …" (or "…, Claude?") and the glasses' on-device speech
  recognition hears it. Saying just "Claude" gets a "Yeah?" and the next thing you say is the
  question. Follow-ups for ~12 seconds need no wake word.
- **Meta AI handoff:** while Claude listens it holds the glasses mic, so the first "Hey Meta"
  hands the glasses to Meta AI (two falling notes), you say "Hey Meta…" again, and Claude takes
  them back after 60 seconds (two rising notes). The phone shows who has the glasses and a
  countdown, with buttons to hand off or take back early.
- **Vision, web search, Home Assistant:** Claude takes a photo when the question is about what
  you see, searches the web for current facts, and can check and control your house. It asks
  out loud before unlocking, opening a garage door or gate, or disarming an alarm (enforced in
  code).
- **Your instructions:** paste your claude.ai instructions; the app's rules win where they clash.
- Pick any installed voice, including Premium/Enhanced and your Personal Voice.
- Log with share-as-.txt export, and simulated glasses for testing without hardware.

Tried and dropped (the glasses don't deliver them reliably to third-party apps): temple tap and
swipe triggers, and "Hey Meta, open <app>" voice launch (needs a release-channel build).
Not portable to iOS at all: reading notifications, silent SMS/WhatsApp, Do Not Disturb.

## Requirements

- iPhone on iOS 17.2+ with the Meta AI app, and Ray-Ban Meta Gen 1 or Gen 2 glasses.
- A Meta Wearables Developer Center account that has passed identity verification, with
  Developer Mode turned on in the Meta AI app (Settings > App Info, tap the version 5 times).
- An Anthropic API key.
- **A paid Apple Developer Program membership** for the camera. Glasses photos travel over
  the glasses' Wi-Fi, which needs the Hotspot Configuration entitlement, and free Apple IDs
  can't sign that. Speech and voice work without it.

## Build and install (no Mac needed)

1. Every push to `main` builds an unsigned IPA in GitHub Actions (Xcode 26.4+). Download
   `ClaudeGlasses-ipa` from the run's Artifacts and unzip it.
2. Install with [Sideloadly](https://sideloadly.io) (Windows or Mac), signing in with your Apple ID.
3. On the iPhone: Settings > General > VPN & Device Management > trust your developer profile.
4. Open the app, add your API key in Settings, tap **Connect glasses**, approve in Meta AI,
   then turn on **Hands-free**.

## Project layout

- `project.yml`: XcodeGen spec (the `.xcodeproj` is generated, not committed)
- `ClaudeGlasses/Glasses`: Meta toolkit integration (registration, session, speech, photo)
- `ClaudeGlasses/Claude`: Messages API client, tools, and system prompt
- `ClaudeGlasses/Voice`: text to speech and wake word matching
- `ClaudeGlasses/App`: the loop that ties it all together

## Debugging

Open **Log** in the app and tap **Copy all**. Lines starting `glasses:` come from the toolkit.
On a Mac, Console.app shows the same lines under subsystem `com.codyfisher.claudeglasses`.
