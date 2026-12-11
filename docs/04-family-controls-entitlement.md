# Family Controls entitlement — the application pack

Everything needed to submit the request for Layer 2 (the iPhone app), drafted
so the submission is a copy-and-paste job rather than a writing job.

**Only the account's owner can submit it.** The form sits behind an Apple ID,
and the request has to come from the **Account Holder** role. What follows is
the part that takes thought; the clicking is five minutes.

Researched 8 December 2026 against Apple's current documentation — sources at
the bottom of this file and in `docs/01-research-findings.md`.

---

## 1. Why this is time-sensitive

The entitlement is *managed*: Apple assigns it to your developer account after
a review. Nothing about Layer 2 can ship without it, and development builds
that work on your own device prove nothing about whether distribution will be
approved. Forum reports from March–June 2026 describe requests sitting at
"Submitted" for weeks, some with no reply after one to two months. There is no
published SLA. So the only sensible order is: apply now, build while waiting.

---

## 2. Prerequisites, in order

The request lives on an **App ID**, so these come first:

1. **A paid Apple Developer Program membership** ($99/year). Certificates,
   Identifiers & Profiles — where the request form lives — is not available on
   a free account.
2. **You signed in as the Account Holder.** For an organisation account a
   team member cannot submit this; for an individual account you are the
   Account Holder by definition.
3. **Registered App IDs** — one for the app, and **one for each Screen Time
   extension**, because Apple's documentation says to "submit the same request
   for the extension". Pick a reverse-DNS prefix you control:

   | Target | Suggested Bundle ID | Why it exists |
   |---|---|---|
   | The app | `com.<yourdomain>.tidegate` | Settings, the schedule, the unlock flow |
   | Device Activity Monitor | `com.<yourdomain>.tidegate.monitor` | Applies and removes shields on schedule **without launching the app** — this is what makes the block survive the app never being opened |
   | Shield Configuration | `com.<yourdomain>.tidegate.shield` | What the blocking screen says |
   | Shield Action | `com.<yourdomain>.tidegate.shieldaction` | Handles the buttons on that screen, including starting an unlock request |

   A Device Activity **Report** extension is not in this list: it exists to
   show usage, and Layer 2 does not need to read usage to block. One fewer
   entitlement request, and one fewer thing holding your data.

---

## 3. Where to click

Apple documents two routes to the same place. Prefer the second — it is
per-App-ID and it gives you a status to check afterwards.

- The standalone form: **<https://developer.apple.com/contact/request/family-controls-distribution>**
- **Certificates, Identifiers & Profiles → Identifiers → *(your App ID)* →
  Capability Requests tab → Family Controls → Request.** Repeat for each
  extension's App ID.

**Checking status:** the same Capability Requests tab → Status button. When
approved it reads **Assigned**.

**A gotcha worth knowing in advance:** developers have reported getting the
approval email while the portal still showed "Submitted" and no Distribution
option appeared. Apple's own instructions say to click the info button next to
the capability and confirm that **Provisioning Support lists every
distribution method you need** — so check that rather than trusting the email.

---

## 4. What to paste

Apple asks you to confirm your app meets the criteria for the capability, so
answer plainly and do not oversell. Adjust the wording, but keep three things:
that authorization is *individual*, that selections stay opaque, and that no
data leaves the device.

### What the app does

> Tidegate is a self-restriction tool for a single adult owner. The owner
> chooses, in advance, periods during which selected apps and web domains are
> shielded on their own device — for example work hours, or the hour before
> sleep. It is one layer of a larger personal project whose other layers are a
> firewall on the owner's Mac and a network-level block on their own router.
>
> The app's distinguishing feature is a commitment layer rather than a
> blocking feature: lifting a restriction early requires a request, a waiting
> period that cannot be shortened by changing the device clock or rebooting,
> and then a second deliberate confirmation inside a short window. A finite
> lifetime allowance of immediate "emergency" unlocks is recorded in an
> append-only log. The purpose is that the decision is made by the owner when
> calm and cannot be revised in a moment of weakness.

### How it uses Family Controls

> - `AuthorizationCenter.requestAuthorization(for: .individual)` — the owner
>   authorizes parental controls on their own device, which Apple's
>   documentation supports explicitly ("Authorizing parental controls for an
>   individual requires approval from the owner of the device"). There is no
>   child, no Family Sharing group, and no second party.
> - `FamilyActivityPicker` / `FamilyActivitySelection` — the owner selects what
>   to restrict. The app stores the opaque tokens and never learns which apps
>   or domains were chosen.
> - `ManagedSettings` — applies the shields for the selected activity.
> - `DeviceActivity` schedules, monitored by a Device Activity Monitor
>   extension, so restrictions begin and end on time whether or not the app is
>   ever opened.

### Why the entitlement is necessary

> Without the Family Controls entitlement the app cannot call
> `requestAuthorization`, so no restriction can be applied at all; and the
> distribution entitlement is required before the app can be submitted to the
> App Store.

### Privacy

> No usage data, activity selection, or schedule leaves the device. The app
> has no server, no account system, and no analytics. Activity selections are
> held only as the opaque tokens the framework provides. The append-only
> unlock log is local to the device.

---

## 5. After approval

Add the capability in Xcode (automatic signing updates the provisioning
profile for you), or enable it manually under the App ID's Capabilities tab.
The entitlement key is `com.apple.developer.family-controls`.

---

## Sources

- [Family Controls — framework overview](https://developer.apple.com/documentation/familycontrols)
  (iOS 15+, iPadOS 15+, Mac Catalyst 15+; individual authorization)
- [Requesting the Family Controls entitlement](https://developer.apple.com/documentation/familycontrols/requesting-the-family-controls-entitlement)
  (Account Holder requirement; same request for each extension)
- [Capability Requests — Apple Developer Account help](https://developer.apple.com/help/account/capabilities/capability-requests/)
  (where to request, how to check status, how to enable)
- [Screen Time Technology Frameworks](https://developer.apple.com/documentation/ScreenTimeAPIDocumentation)
- [Family Controls distribution request form](https://developer.apple.com/contact/request/family-controls-distribution)
  (sign-in required)
