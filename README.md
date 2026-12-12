# Forvalte (Swift)

Swift client for the Forvalte billing API: purchase flow, offline license verification and the API client (iOS 16+, macOS 13+).

## Install

```swift
.package(url: "https://github.com/ingreio/forvalte-swift", from: "1.1.0")
```

Swift Package Manager is git-native; no registry is involved.

## Identify

Call `identify` at signup, login, or during a server backfill to record a customer's stable external ID and optional `name` and `email`. Omitted (`nil`) fields preserve stored values; empty strings (`""`) clear them.

```swift
let customer = try await client.identify(
    customerId: userId,
    name: displayName,
    email: email
)
```
