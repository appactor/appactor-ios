<h1 align="center" style="border-bottom: none">
<b>
    <a href="https://appactor.com">
        AppActor
    </a>
</b>
<br>In-App Purchase Infrastructure
<br>for iOS
</h1>

<p align="center">
<a href="https://github.com/appactor/appactor-ios/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
<img src="https://img.shields.io/badge/iOS-16%2B-blue.svg">
<img src="https://img.shields.io/badge/Swift-5.9%2B-orange.svg">
<img src="https://img.shields.io/badge/SwiftPM-compatible-orange.svg">
</p>

AppActor handles in-app purchases, subscriptions, and entitlements so you can focus on building your app.

## Installation

### Swift Package Manager

```swift
dependencies: [
    .package(url: "https://github.com/appactor/appactor-ios.git", from: "0.3.10")
]
```

### CocoaPods

```ruby
pod 'AppActor', :git => 'https://github.com/appactor/appactor-ios.git', :tag => '0.3.10'
```

## Migrating to 0.3.2

Call `try await AppActor.configure(...)` to handle invalid local configuration. Network and StoreKit startup run in the background. Read `AppActor.shared.cachedOfferings` synchronously from any actor. A successful `logOut()` returns Void. Customer, subscription and non-subscription timestamps are now optional `Date` values.

## Quick Start

```swift
// Configure once (non-blocking: returns once local identity & disk cache are ready)
try await AppActor.configure(apiKey: "pk_YOUR_API_KEY")

// Fetch offerings (automatically applies offering-targeted A/B experiments)
let offerings = try await AppActor.shared.offerings()

// Make a purchase
if let package = offerings.current?.monthly {
    let result = try await AppActor.shared.purchase(package: package)
    _ = result
}

// Check entitlements
let isPremium = AppActor.shared.customerInfo.hasActiveEntitlement("premium")
```

## Offerings & Experiments

```swift
// All offerings, or one by its offering key (the dashboard "lookup key")
let offerings = try await AppActor.shared.offerings()
offerings.current                         // the current offering (or experiment target offering)
offerings.allOfferings                    // [AppActorOffering], current first
offerings["onboarding"]                   // by offeringKey
offerings.all["onboarding"]               // keyed by offeringKey (matches subscript)
let onboarding = try await AppActor.shared.offering("onboarding")   // fetch + lookup in one call

// Experiments — 5-minute cached batch evaluated via POST /v1/experiments/evaluate, never optional
let paywall = try await AppActor.shared.experiment("paywall_test")
if paywall.isVariant("annual_first") { showAnnualFirst() }
paywall.variantKey                        // "control", "annual_first", … or nil when not enrolled

let showOnboarding = try await AppActor.shared.experiment("has_onboard").boolValue(default: true)
let title = try await AppActor.shared.experiment("onboarding_flow")["title"]?.stringValue ?? "Welcome"
```

## Customer Attributes & Profile Context

`setAttributes(_:)` is for developer-defined custom attributes only. Custom keys
must not start with `$`; AppActor automatically collects privacy-safe system
profile keys during configure so the API can route them into the server
profile-current store instead of the custom attributes table.

```swift
try await AppActor.shared.setAttributes([
    "plan": "pro",
    "favorite_category": "watch_faces"
])
```

`configure()` sends supported system context such as `$appVersion`,
`$appBuild`, `$sdkVersion`, `$platform`, `$osVersion`, `$deviceModel`,
`$bundleId`, `$locale`, `$timezone`, `$localeCountry`, `$storefrontCountry`, and
`$attConsentStatus` when available. `$ipCountry` is server/proxy-derived; the iOS
SDK does not perform IP geolocation.

Use `try await AppActor.shared.collectIabTcfConsent()` after the consent manager saves
`IABTCF_TCString` in standard user defaults. It reads once per call and ignores
missing or invalid strings. Use `setAdConsent` to pass individual consent values.

Call `try await AppActor.shared.collectDeviceIdentifiers()` to opt in to device IDs.
It can send `$idfv`. For automatic IDFA collection the host must load
AppTrackingTransparency and AdSupport and already have ATT authorization.
The SDK links neither framework and never requests permission. Manual
`idfa` writes also require existing ATT authorization and a nonzero UUID.
IDFA values stay in memory for a single send attempt. The SDK ignores IDFA
aliases in custom attributes and attribution metadata. Call the collection
or integration method again after a failed attempt or a consent change.
With denied or restricted status, the
next flush for that user queues deletions for IDFA fields previously sent
by this SDK. The host app controls consent and privacy disclosures.
`$idfa` and `$fcmToken` are reserved keys.

Integration identifiers (`AppActor.shared.setIntegrationIdentifier(...)`) and
attribution updates (`AppActor.shared.updateAttribution(...)`) stay on their
dedicated integration/attribution endpoints; they are not written through
`setAttributes(_:)`.

### Campaign links and integration IDs

Pass a trusted incoming link to `try await AppActor.shared.collectAttributionFromUrl(url)` after consent.
The helper reads only the query. It saves `ttclid`, `gclid`, `gbraid` and
`wbraid` as integration IDs. The first available ID in that order, then
`fbclid`, becomes `click_id`. The raw `fbclid` is kept in attribution
metadata separately from `fbc`.

`utm_source`, `utm_medium`, `utm_campaign`, `utm_term`, `utm_content` and
`utm_id` map to source, medium, campaign, keyword, creative and campaign ID.
The provider is `deep_link`. The first valid `utm_source` sets `source`,
`network` and `provider_name`, with `deep_link` as the fallback. The first
valid value wins per key. Empty values, control characters, zero-width spaces,
byte order marks and oversized values are skipped. Limits in UTF-16 units
are 8192 per link, 64 for source, 120 for campaign ID and 255 for other
values. No full URL or IP is sent.

`AppActorIntegrationIdentifier` supports 42 keys, including separate
`onesignal_id` and `onesignal_external_id` values. The string API remains available.

## Payment Restore & Retry Policy

`configure()` starts the SDK, identifies the local AppActor user, fetches offerings,
starts the StoreKit watcher, drains any locally queued receipts, and refreshes
customer info. It does **not** call `AppStore.sync()`, auto-restore the full
StoreKit history, or quietly scan all historical purchases during startup.

For anonymous users, an app reinstall creates a new local AppActor user unless
your app passes a stable `appUserId`. To recover previous App Store purchases
after reinstall, call `syncPurchases()` from your own account recovery flow or
show a user-triggered restore button that calls `restorePurchases()`.

Apps with their own account system should configure AppActor with the same stable
`appUserId` for that account on every install. That keeps entitlements attached to
the account and avoids relying on restore as the primary identity mechanism.

Consumable, token, and credit products should be granted only after your backend
accepts the receipt and AppActor returns an `ok` receipt result/customer update.
Retryable receipt failures remain queued for later delivery and should not be
treated as final backend credit grants.

## Documentation

Visit [appactor.com/docs](https://appactor.com/docs) for full documentation.

## Contributing

- Open an issue for bug reports or feature requests
- Email us at [sdk@appactor.com](mailto:sdk@appactor.com)

## License

MIT License. See [LICENSE](LICENSE) for details.
