# Claude Glasses for iOS

Claude on Ray-Ban Meta glasses, from an iPhone. An iOS port of
[martucc/rayban-claude](https://github.com/martucc/rayban-claude) (Android), built on Meta's
[Wearables Device Access Toolkit](https://github.com/meta/meta-wearables-dat-ios) 1.1.1.

Not affiliated with Meta or Anthropic. Personal use only.

## What works (v0.2)

- **Hands-free:** say "Claude, …" and the glasses' on-device speech recognition hears it.
  Saying just "Claude" gets a "Yeah?" and the next thing you say is the question.
- **Vision:** Claude takes a photo through the glasses when the question is about something
  you can see.
- **Web search:** run server-side by Anthropic.
- **Follow-ups:** for about 12 seconds after an answer you can keep talking without the wake word.
- Answers are spoken through the glasses speakers (iOS text to speech). Pick any installed
  voice, including Premium/Enhanced voices and your own Personal Voice, in Settings > Voice.
- **Home Assistant:** add your HA URL and a long-lived token in Settings and Claude can check
  and control your house. It asks out loud before unlocking, opening a garage door or gate, or
  disarming an alarm (enforced in code, not just the prompt).
- Saying "Hey Meta" hands the mic to Meta AI; the app restarts its own listening afterwards,
  and a watchdog restarts it after 60 seconds without any words.
- Typed questions, a "What am I looking at?" button, an in-app log with Copy, and a simulated
  glasses mode for testing without hardware.

Not ported (iOS doesn't allow it): reading notifications, silent SMS/WhatsApp, Do Not Disturb.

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

## "Hey Meta, open the Claude app" (On request mode)

Voice launch only works from a release-channel build, not a Developer Mode one. Meta's
maintainers say Developer Mode isn't a supported way to test it (meta-wearables-dat-ios #344).

1. Wearables Developer Center: create a project, add the iOS bundle identifier
   `com.codyfisher.claudeglasses` (or whatever Sideloadly signs it as), set the app name
   (this is the spoken name; avoid "AI" in it), and turn on **Voice Invocation** under
   Experimental capabilities. Save.
2. Create a new version and assign it to a testing release channel with yourself as a tester.
   The organization has to be verified first.
3. In GitHub: Settings > Secrets and variables > Actions. Add variable `META_APP_ID`
   (and `APPLE_TEAM_ID` if Developer Center asks for one) and secret `CLIENT_TOKEN`, then
   re-run the build.
4. Install that build, update Meta AI, and register the app (Connect glasses).
5. In Meta AI > App connections, make sure "Launch with 'Hey Meta'" is on for the app.
6. Say "Hey Meta, open the Claude app". New names can take over an hour to reach the glasses.

## Project layout

- `project.yml`: XcodeGen spec (the `.xcodeproj` is generated, not committed)
- `ClaudeGlasses/Glasses`: Meta toolkit integration (registration, session, speech, photo)
- `ClaudeGlasses/Claude`: Messages API client, tools, and system prompt
- `ClaudeGlasses/Voice`: text to speech and wake word matching
- `ClaudeGlasses/App`: the loop that ties it all together

## Debugging

Open **Log** in the app and tap **Copy all**. Lines starting `glasses:` come from the toolkit.
On a Mac, Console.app shows the same lines under subsystem `com.codyfisher.claudeglasses`.
