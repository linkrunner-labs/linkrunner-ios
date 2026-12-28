# Changelog

All notable changes to the LinkRunner iOS SDK will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [5.5.0] - 2026-12-28

### Added

- Every request that sends `device_data` now carries build facts, so the server can tell test installs from live ones. They are read once per process from local files only. The SDK never calls StoreKit for them and never waits, so init and other calls are not delayed.

| key | iOS value |
|---|---|
| `build_facts_version` | `2` |
| `is_debuggable` | `true` when `get-task-allow` is true in the app's `embedded.mobileprovision` (Xcode development build). `false` when there is no profile or it cannot be read. |
| `is_emulator` | `true` on the iOS Simulator |
| `app_store_environment` | `"production"` for an App Store install (no profile, receipt file `receipt`), `"sandbox"` for TestFlight, Xcode or ad hoc builds (receipt file `sandboxReceipt` or a profile present), `""` when unknown or on the Simulator |
| `installer_package` | `""` (Android only) |
| `initiating_package` | `""` (Android only) |
| `package_source` | `-1` (Android only) |

## [5.4.0] - 2026-12-23

### Added

- `device_data.started_in_background` on init: `true` when a push or background task started the app before the user opened it. It is not sent with the first init after an install.
- Every request now also sends the project token and install id as headers, `X-LR-Project-Token` and `X-LR-Install-Id`. Request bodies and signatures are unchanged. A value with characters a header cannot carry is left out, and the request is still sent.
- Events and payments carry `event_timestamp`, the time the app tracked them, and `sent_at`, the time of this try. An event sent late, for example after being offline, can then be dated correctly once the server reads them.

### Changed

- Events that are already waiting are sent together, up to 50 in one request, for example after being offline or when an app tracks several at once. An event that is waiting alone is sent right away as before, so nothing is delayed to fill a request. `init`, `signup`, user data, `capturePayment` and push tokens are still sent on their own and in order.
- If the server does not take events together, they are sent one by one as before.
- Every event gets an `event_id` when you don't pass one, so an event that is sent twice is counted once.
- A 401 or 403 response is tried 5 times before the request is dropped. The count is kept when the app restarts. Failures while offline or with a server error do not count towards the 5.
- Init is sent once per app open. When `initialize` runs in the background (a push, a background task), its init waits in memory and is sent when the app is opened, and `initialize` returns at once. The first init after an install is always sent right away. App opens, active users and retention will be lower for apps that receive many pushes, because pushes were counted as app opens before.
- Calling `initialize` again in the same app open does not send another init unless `token`, `disableIdfa` or `privacyMode` is different.
- `setUserData` and `setAdditionalData` skip data the server already has, or that is already waiting to be sent. They are sent again when the data, project token or install id changes, after `signup`, a new customer user id or a deep link (`setAdditionalData`: only after a deep link), and once 24 hours have passed. In the first 24 hours after install every call is sent, since attribution can still change.
- `setPushToken` skips a push token the server already has, or that is already waiting to be sent. It is sent again when the push token, project token or install id changes, and once 7 days have passed since it was last sent.
- A failed request is tried again after a random wait of up to 30 seconds, and that limit doubles each time up to 5 minutes. Before, every device waited 1 second and then the same steps, so they all came back together. The first init after an install still starts with up to 2 seconds.
- `Retry-After` from the server is followed, up to 6 hours, also after a restart and when the app is opened.
- When a push or background task starts the app, waiting requests keep their retry time. They are still sent right away when the user opens the app.
- `handleDeeplink` spreads its retries, and follows `Retry-After` up to 16 seconds. A longer one ends the call.
- `getAttributionData` returns the answer saved on the device when the app is in the background, and once an answer was received 24 hours or more after install. In that second case the saved answer is refreshed once per app open, 5 to 30 seconds later. With nothing saved it asks the server, as before.

### Fixed

- `trackEvent`, `signup`, `setUserData`, `setCustomerUserId`, `setAdditionalData`, `setPushToken`, `capturePayment` and `removePayment` called before `initialize` are kept in memory and sent after it. Before, they were dropped.
- Events, payments and user data tracked while the App Tracking Transparency prompt is open are saved right away instead of after the user answers.
- Calls made at the same time on a new install always get the same install id. Before, two of them could each create one.
- Requests queued before a relaunch are no longer sent unsigned. `initialize` set the token before request signing, so a request sent in between had no signature headers. Signing is now set first.
- Queued requests are sent right away after the device clock is moved back, instead of waiting for the old time to come round again.
- The saved queue is no longer deleted when its file cannot be opened, for example before the first unlock after a restart. New requests stay in memory and are saved once the file opens. Only a corrupt file is recreated.
- A request that was sent but could not be removed from the queue is no longer sent again in the same session.
- When the queue is full, a plain event no longer pushes out a payment or user data, and an init is dropped last.
- A request that passes 7 days while it is being retried is dropped instead of sent.
- Requests saved for one project are never sent to another. After `initialize` with a different token they wait on the device until that project is used again, for up to 7 days.

## [5.3.2] - 2026-12-10

### Fixed

- App Store Connect rejected apps on 5.3.1 with ITMS-91064 ("NSPrivacyTracking must be true if NSPrivacyTrackingDomains isn't empty"). Apple needs at least one tracking domain when `NSPrivacyTracking` is `true`, and listing the Linkrunner API would block it when the user declines ATT. The manifest now sets `NSPrivacyTracking` to `false` with no tracking domains. Collected data types are unchanged, and the SDK still reads the IDFA only after ATT is authorised.

### Changed

- 5.3.2 is not on CocoaPods trunk, which became read-only on 2 December 2026. Install it with Swift Package Manager, or from CocoaPods with `pod 'LinkrunnerKit', :git => 'https://github.com/linkrunner-labs/linkrunner-ios.git', :tag => '5.3.2'`.

## [5.3.1] - 2026-11-24

### Added

- The SDK now ships a privacy manifest (`PrivacyInfo.xcprivacy`) in the Swift package and the CocoaPods pod. Xcode's privacy report for the host app now lists Linkrunner's collected data types and its `UserDefaults` use (reason `CA92.1`), so apps no longer need to declare them by hand.
- `NSPrivacyTracking` is `true` and `NSPrivacyTrackingDomains` is empty, so requests to the Linkrunner API are never blocked when the user declines ATT. App Store Connect rejects this combination; fixed in 5.3.2.

## [5.3.0] - 2026-11-16

### Changed

- `initialize` (the init call), `signup`, `setUserData`, `setCustomerUserId`, `setAdditionalData`, `trackEvent`, `capturePayment`, `removePayment` and `setPushToken` now save the request to an on-device queue and return once it is saved. A single sender delivers the queue in order while the app is running, so events are no longer lost when the app is offline or is closed right after the call.
- The sender sends at most 10 requests a second, so a burst of events stays inside the backend's per-device limit.
- Failed sends are retried with backoff (1 second up to 5 minutes) on network errors, 408, 429 and 5xx, for up to 7 days. Other 4xx responses are not retried, as before.
- Init is always sent first on a new install. `getAttributionData` and `handleDeeplink` wait up to 5 seconds for it, and `initialize` waits up to 30 seconds, as before.
- Device details read from UIKit are read once per launch instead of on every call, so a burst of events no longer queues work on the main thread.
- The queue is stored in Application Support, excluded from backup, and never holds the project token, which is added when each request is sent. It keeps at most 5,000 requests or 5 MB, dropping the oldest plain events first. If the queue cannot be written, requests are kept in memory for the session, up to 500 requests or 1 MB. A single request larger than 256 KB is not queued.
- The SDK never wakes the app in the background. When the app moves to the background it uses the normal background time to finish sending.

### Fixed

- Two log lines printed in release builds. Every SDK log is now debug-only, and a test fails the build on any new release log.

## [5.2.0] - 2026-11-14

### Added

- The SDK now reads the Meta (Facebook) SDK's anonymous ID when the host app bundles the Meta SDK, and sends it as `meta_anonymous_id` on `init`, `signup`, `trackEvent` and `capturePayment`. The backend forwards it to Meta as `anon_id`, giving Meta the same match key it already has from the Meta SDK on the device. No app code changes and no new dependency: the lookup resolves at runtime and sends nothing when the Meta SDK is absent.
- The lookup is read only and works in any start-up order. It never calls `AppEvents` or `anonymousID`, so it creates no ID of its own, runs none of Meta's class set-up, and cannot crash a debug build where the Meta SDK has not started. A Meta SDK that starts late is picked up by the next request.
- Opt out at build time with a `LinkrunnerMetaAnonymousIdCollectionEnabled` Boolean set to `NO` in `Info.plist`. When off, no lookup is made and no `meta_anonymous_id` is sent.
- Not sent when `privacyMode` is on: no lookup is made, so the install instance ID stays the only identifier.

## [5.1.0] - 2026-11-13

### Added

- `privacyMode` parameter on `initialize` for apps directed at children. When on, the SDK does not collect IDFA or request the ATT prompt (including through `requestTrackingAuthorization`), does not send IDFV, Google ODM info or the user-assigned device name, and skips SKAdNetwork conversion value updates. The SDK-generated install instance ID is the only identifier left. Device metadata (model, OS, locale) and the AdServices attribution token are still sent, and payloads carry `privacy_mode: true`.
- The value is persisted, so it applies from launch even before `initialize` runs. `true` stays on until `initialize` is called with `false`; leaving it out (`nil`) keeps the stored value. Off by default.
- `isPrivacyModeEnabled()`.

## [5.0.0] - 2026-11-03

### Changed

- `trackEvent(eventName:eventData:eventId:)` now also records payments. Put `amount`, `paymentId` and `currency` (3-letter ISO 4217 code, new and required) in `eventData` and the event is sent as a payment named `eventName`. A payment also needs `userId` in `eventData`; an empty value falls back to the user saved by `signup` or `setUserData`. `status` is optional, takes a `PaymentStatus` or its raw value such as `"PAYMENT_CANCELLED"`, and defaults to `.completed`. The payment keys are sent as payment fields and every other key stays in the event data.
- `eventData` without `paymentId` is a custom event, sent exactly as in 4.x, including any `amount` or `currency` keys.
- `paymentId` without `amount` or `currency`, or an invalid payment field, is not sent, and the reason is printed in debug builds.

### Deprecated

- `capturePayment`, `removePayment`, `PaymentType` and `CapturePaymentResponse`. They still work as in 4.x on the old endpoints and will be removed in a future major version. Send new payments with `trackEvent`. For a refund, send the same `paymentId` with `.cancelled` instead of `removePayment`.

### Migration

Rename `capturePayment` to `trackEvent`, pass the old type as the event name with the exact same spelling, and move the fields into `eventData` with a new `currency`.

```swift
// 4.x (deprecated in 5.0.0)
await LinkrunnerSDK.shared.capturePayment(amount: 499, userId: "user_1", paymentId: "ord_1", type: .firstPayment)

// 5.0.0
await LinkrunnerSDK.shared.trackEvent(
    eventName: "FIRST_PAYMENT",
    eventData: [
        "amount": 499,
        "paymentId": "ord_1",
        "currency": "INR",
        "userId": "user_1",
        "status": PaymentStatus.completed
    ]
)
```

### Payment names and dashboard mappings

The event name you pass becomes the payment type in reports and in your dashboard event mappings, and it is stored exactly as you send it. If you used one of the old payment types, pass it in uppercase exactly as before (for example `FIRST_PAYMENT` or `DEFAULT`), so your existing mappings, reports and partner templates keep working with no change. A different spelling such as `first_payment` is a new payment type. If you pick a new name such as `purchase`, add a mapping for it in the dashboard before you release, or those payments are not sent to ad networks. `capturePayment` without a type was stored as `DEFAULT`.
## [4.3.2] - 2026-11-02

### Fixed

- Fixed SKAdNetwork postbacks arriving with no conversion value on iOS 17.4 and above. Since 4.1.0 the SDK called only `AdAttributionKit.Postback.updateConversionValue` on those versions and returned. Apple bridges SKAdNetwork into AdAttributionKit but never the reverse, so ads signed by SKAdNetwork networks such as Meta and Google produced postbacks with the conversion value missing, and campaigns optimising on those events received nothing. The SDK now calls both `Postback.updateConversionValue` and `SKAdNetwork.updatePostbackConversionValue` on iOS 17.4 and above. Apps below 17.4 are unchanged, and there are no API changes.

## [4.3.1] - 2026-10-25

### Fixed

- Fixed a launch-time `EXC_BAD_ACCESS` crash when `initialize`, `setUserData`, `trackEvent` or other calls run at the same time. Since 4.1.0 the AdServices attribution token was cached in a shared property without a lock, so one call could free the token while another was still reading it. Every piece of state the SDK shares across calls (token cache, `odm_info`, consent, project token, signing keys, PII hashing, IDFA and debug flags, install time, connection type and the request signer) is now read and written under a lock, and the AdServices token is fetched once even when several calls need it at launch. No API changes.
- Fixed the 5 compiler warnings `pod lib lint` reported, so the pod passes validation without `--allow-warnings`. No behavior changes.

## [4.3.0] - 2026-10-12

### Changed

- `setUserData` no longer needs a customer user id, so it can be called right after `initialize`. `UserData.id` is now `String?` and the initializer's `id` defaults to nil: pass only the analytics ids you have (for example `mixPanelDistinctId`, `amplitudeDeviceId`, `posthogDistinctId`) and add `id` later, once your app knows the user. Linkrunner sets its attribution properties (`lr_campaign`, `lr_ad_network`) on the profiles of the analytics tools you identified, when that integration is configured for your project. Existing `UserData(id: ...)` calls compile unchanged; code that reads `userData.id` now gets an optional. `signup` still requires `id` and does nothing when it is missing or empty.
- An id-less (or empty-id) `setUserData` call no longer clears the stored customer user id, so custom events and payments keep their `user_id`.

### Added

- `UserData.moengageUserId`, sent as `moengage_user_id`, so MoEngage profiles receive Linkrunner attribution.

## [4.2.0] - 2026-10-08

### Added

- `LRAttributionDataResponse` now has `gaid` and `idfa`, the advertising identifiers Linkrunner recorded the install with, returned by `getAttributionData()`. Use them to join Linkrunner attribution with your own data instead of reading the IDFA again on the device. Both are optional: `idfa` is nil when the user has not authorized App Tracking Transparency or the identifier is zeroed, and `gaid` is always nil on iOS. Older API responses without these keys still parse, with both fields nil. The public initializer takes `gaid` and `idfa` as optional arguments defaulting to nil, so existing callers compile unchanged.

## [4.1.0] - 2026-07-27

### Added

- **Google Integrated Conversion Measurement (ICM)**: the SDK now forwards Google's On-Device Measurement `odm_info` value to Linkrunner, enabling Google App Campaign attribution when no click identifier or advertising ID is available. Applies to the EEA, UK and Switzerland.
  - **LinkrunnerKit remains dependency-free.** Google's SDK is detected at runtime, so apps that do not use ICM are entirely unaffected — no new dependency, no change to linkage, no size increase.
  - To opt in, add `GoogleAdsOnDeviceConversion` to your app (via CocoaPods, SPM, or the Firebase iOS SDK 11.14.0+, which already includes it) and add `-ObjC -lc++` to Other Linker Flags. See the README.
  - No API change is required: the fetch runs automatically during `initialize`, bounded by a 5 second timeout, and is skipped silently when Google's SDK is absent.
- **Consent model** for Google Ads: `LinkrunnerConsent` carries `isEEA`, `hasConsentForDataUsage` and `hasConsentForAdsPersonalization` as `granted` / `denied` / `unknown`. Call `setConsent(_:)` before `initialize`, and call it again whenever your CMP state changes — the new values replace the old ones. Unknown is never reported as granted.
  - Consent is persisted, so a returning user keeps their state without the app re-supplying it every launch. Because it persists, **you must call `setConsent(_:)` again whenever the user changes their choice** — otherwise the previous value keeps being sent after they have withdrawn it.
- **Automatic consent collection from an IAB TCF CMP.** Call `enableTCFConsentCollection(true)` and the SDK derives consent from the CMP's standard `IABTCF_*` keys, using Google's published TCF mapping — `ad_user_data` from purposes 1 and 7, `ad_personalization` from purposes 3 and 4, both gated on vendor consent for Google (TCF vendor 755). Anything set explicitly via `setConsent` still wins, per signal.
  - Opt-in rather than automatic, because interpreting a TC string on your behalf is a legal judgement. Only enable it if you use a TCF v2.2/2.3-compliant CMP — custom consent screens and Firebase Consent Mode do not write these keys.
  - Consent is re-read on every payload, so a CMP that resolves after launch is picked up rather than being pinned to `unknown` for the process. Note that `initialize` is the call that becomes `first_open`, so call it once your CMP has resolved if you want consent on that request.
  - Unlike `setConsent(_:)`, this setting is **not** persisted — it is a per-launch configuration flag, so call it on every launch before `initialize`.
- Device payloads now include `att_status`, `device_model` (the hardware identifier, e.g. `iPhone17,3`) and, on install, `first_open_timestamp`.

### Changed

- The AdServices attribution token is now fetched once and cached for the install, rather than on every network request.

## [4.0.1] - 2026-07-09

### Added

- Exposed ad-network attribution fields on the attribution response: `adNetworkCampaignId`, `adSetId`, `adSetName`, `adCreativeId`, `adCreativeName` (all optional).

## [4.0.0] - 2026-06-30

### Changed

- **Breaking:** `paymentId` is now required in `capturePayment`; the event is not dispatched when it is missing

## [3.10.0] - 2026-04-03

### Added

- **Deeplink Handling for Re-engagement**: Added `handleDeeplink(url:)` method
  - Enables re-engagement attribution tracking when app is opened via deeplink

## [3.9.0] - 2026-03-21

### Added

- **Netcore Device GUID Support**: Added `netcoreDeviceGuid` field to `UserData` model
  - Allows tracking Netcore device GUID for integration with Netcore services
  - Available in `signup` and `setUserData` functions

## [3.8.0] - 2026-02-24

### Added

- Enhanced payment capture with support for optional event data attributes.
- Added support for Meta Commerce Event Manager.

## [3.7.1] - 2025-01-XX

### Added

- **GA Session ID Support**: Added `gaSessionId` field to `UserData` model
  - Allows tracking Google Analytics session ID alongside `gaAppInstanceId`

## [3.7.0] - 2025-12-16

### Added

- **AdServices Attribution Token**: Added support for Apple's AdServices attribution token
  - Automatically retrieves attribution token using `AAAttribution.attributionToken()` during SDK initialization
  - Attribution token is included in init requests for improved ad attribution tracking
  - Gracefully handles cases where AdServices framework is unavailable
  - Available on iOS 14.3+

## [3.3.0] - 2025-09-26

### Added

- **Retry Mechanism**: Implemented exponential backoff retry mechanism for API calls
  - Retries up to 4 times for HTTP server errors and network failures
  - Exponential backoff delays: 2s, 4s, 8s, 16s between retry attempts

### Changed

- **Enhanced Error Handling**: Non-blocking error handling for all public methods
  - All public methods now log errors instead of throwing them
  - Prevents SDK errors from crashing the application

- **Backward Compatibility**:
  - Returns empty `LRAttributionDataResponse` object instead of `nil` on errors to maintain backward compatibility

### Removed

- **Trigger Deeplink**: Removed the deprecated trigger deeplink method

---

_This changelog follows the [Keep a Changelog](https://keepachangelog.com/) format._
