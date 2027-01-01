# Approov Package for URLSession

![Swift](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)
![Platforms](https://img.shields.io/badge/iOS-15%2B%20%7C%20watchOS%209%2B-000000?logo=apple&logoColor=white)
![SwiftPM](https://img.shields.io/github/v/tag/approov/approov-service-urlsession?label=SwiftPM&logo=swift&logoColor=white)
![CocoaPods](https://img.shields.io/cocoapods/v/ApproovURLSession?logo=cocoapods&logoColor=white)
![Message Signing](https://img.shields.io/badge/Message%20Signing-RFC%209421-1f6feb)
![Build](https://github.com/approov/approov-service-urlsession/actions/workflows/build_and_test.yml/badge.svg)

This package adds [Approov](https://www.approov.io) to an iOS or watchOS app that uses `URLSession`. After you initialize it, the package adds an Approov token to each request that your app sends to your API domains through a session from `ApproovService.makeSession`. On watchOS, your app asks for the token of [each request](#making-requests). The token, a signed JWT, provides proof of attestation. Your backend checks it to decide whether to accept or reject the request. A valid token shows that the request came from a genuine, unmodified copy of your app on a device that passed Approov's checks.

The package also checks the TLS connection to each of your API domains. The operating system must trust the connection. The certificate chain must also match the pins of the domain, or else the [Managed Trust Roots](https://docs.approov.io/security-configuration/dynamic-pinning/#managed-trust-roots) of your Approov account. In some cases the package relies on the trust of the operating system alone. [Connection validation](ADVANCED.md#connection-validation) lists them.

When a request to one of your API domains gets a token, it carries the token header, the status header and the `install` signature. It also carries the `account` signature if your account has a message signing secret. It goes out on a checked connection. [What each request carries](ADVANCED.md#what-each-request-carries) gives the other cases, such as a failed token fetch or a secrets-only domain.

## BEFORE YOU START

You need:

* an Approov account, trial or paid, and its [Approov config string](#your-approov-config-string)
* your API domains [added to Approov](https://docs.approov.io/getting-started/add-api-domains/). The package adds a token only to requests to these domains.

Then follow the steps below. Each step makes the next one possible:

1. [Add the dependency](#adding-the-dependency). This gives your app `ApproovService`.
2. [Initialize](#initializing) `ApproovService` with your Approov config string. This turns on Approov protection.
3. [Make your requests](#making-requests) through a session from `makeSession`. Your requests to your API domains then carry a token.
4. [Look in the debug log](ADVANCED.md#diagnostics) to see that each request gets a token.
5. [Register your app and check tokens on your backend](#next-steps). Until your backend checks the token, your API is not protected.

The [Approov documentation for this package](https://docs.approov.io/app-integration/packages/ios-swift-urlsession/) has more background. Optional features are in [ADVANCED.md](ADVANCED.md). Every method is in [REFERENCE.md](REFERENCE.md).

## ADDING THE DEPENDENCY

### Swift Package Manager

In Xcode, choose `File > Add Package Dependencies...`, enter `https://github.com/approov/approov-service-urlsession.git`, choose the dependency rule `Up to Next Major Version` from `4.0.0`, and add the `ApproovURLSessionPackage` product to your app target.

In a `Package.swift`, add the package and the product:

```swift
dependencies: [
    .package(url: "https://github.com/approov/approov-service-urlsession.git", from: "4.0.0")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "ApproovURLSessionPackage", package: "approov-service-urlsession")
        ]
    )
]
```

### CocoaPods

The pods come from GitHub, not from the CocoaPods trunk. Add both to your `Podfile` and run `pod install`:

```ruby
pod 'ApproovURLSession', :git => 'https://github.com/approov/approov-service-urlsession.git', :tag => '4.0.0'
pod 'approov-ios-sdk', :git => 'https://github.com/approov/approov-ios-sdk.git', :tag => '4.0.0'
```

Xcode 27 builds only for iOS 15 or later. If Xcode shows a deployment target error for the pods, add this block to the end of your `Podfile` and run `pod install` again:

```ruby
post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      if config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'].to_f < 15.0
        config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
      end
    end
  end
end
```

The package supports iOS 15 or later and watchOS 9 or later. It brings in the Approov SDK 4.0.x.

Next, [initialize the package](#initializing).

## INITIALIZING

Initialize `ApproovService` once, when your app starts, with your Approov config string. Do this before your app sends its first request, for example in `application(_:didFinishLaunchingWithOptions:)`. If your app sends a request through a session from `makeSession` before `initialize`, the request goes out without Approov protection. On watchOS, this order is also necessary for the connection check. See [using the package on watchOS](#using-the-package-on-watchos).

```swift
import ApproovURLSessionPackage

do {
    // your Approov config string, from your onboarding email or "approov sdk -getConfigString"
    try ApproovService.initialize(config: "<your-approov-config-string>")
} catch {
    // requests go out without Approov protection
    print("Approov not initialized: \(error.localizedDescription)")
}
```

`initialize` throws if the Approov config string did not reach the app intact. [Initialization](ADVANCED.md#initialization) shows how to check the result, and how to start without Approov.

Make your configuration calls, such as `setTokenHeader` or `addSubstitutionHeader`, immediately next to `initialize`. `initialize` keeps every setting, so you can also configure first. A setting applies to requests sent after you make it.

### Your Approov config string

Your Approov config string is in your onboarding email. You can also get it at any time from the Approov CLI:

```sh
approov sdk -getConfigString
```

It looks like this made-up example: `#your-account#AbCdEfGh0123456789AbCdEfGh0123456789AbCdEf0=`

The Approov config string is the same for every app in your account, and it is not a secret. You can keep it in your source code or deliver it with your app's configuration. The whole value must reach the app unchanged, including its punctuation.

When the package is initialized, [make your requests](#making-requests) through a session from `makeSession`.

## MAKING REQUESTS

Make your session with `ApproovService.makeSession` wherever you would create a `URLSession`. It returns a `URLSession`, so you use its standard methods:

```swift
let session = ApproovService.makeSession(configuration: .default)
let task = session.dataTask(with: URL(string: "https://api.example.com/shapes")!) { data, response, error in
    // ...
}
task.resume()
```

The `async` methods and the Combine publisher of `URLSession` work too:

```swift
let (data, response) = try await session.data(for: request)
```

Keep one session for the whole life of your app. You can also give the session to a library that accepts a `URLSession`. If a library owns its own `URLSession`, call [signRequest](REFERENCE.md#signrequest) to get a protected copy of a request.

On watchOS, your app also calls `signRequest` for each request. See [using the package on watchOS](#using-the-package-on-watchos).

A background session gets no protection. See [what the package does not support](ADVANCED.md#what-the-package-does-not-support).

## USING THE PACKAGE ON WATCHOS

On watchOS, a session from `makeSession` checks the connections, but it does not add a token to your requests. Your app asks for the token of each request with `signRequest`:

1. Call `initialize` when your app starts, before it sends its first request.
2. Make one session with `makeSession`, and keep it.
3. For each request, call `signRequest` and send the result on that session immediately. The signatures expire after 15 seconds.

```swift
import Foundation
import ApproovURLSessionPackage

final class APIClient {
    private let session = ApproovService.makeSession(configuration: .default)

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        // signRequest can need network access, so do not call it from the main thread
        let signed = try await Task.detached { try ApproovService.signRequest(request) }.value
        return try await session.data(for: signed)
    }
}
```

If you do not call `signRequest`, the request goes out without a token, and your app gets no error.

A connection is checked only when it opens. If your app sends a request before `initialize`, that connection is not checked against your pins, and later requests can use it. So always call `initialize` first. [Connections on watchOS](ADVANCED.md#connections-on-watchos) has the details.

## CUSTOMIZING THE BEHAVIOUR

[ADVANCED.md](ADVANCED.md) explains how the package behaves and how to customize it:

* [What each request carries](ADVANCED.md#what-each-request-carries), and [stopping a request](ADVANCED.md#stopping-a-request). By default, a request goes ahead when the token fetch fails, and your backend decides. A request decider of your app can stop such a request in the app instead.
* [Message signing](ADVANCED.md#message-signing), which is on by default. Your backend can check the install signature only if the Approov token carries the install public key. Turn that on for your account with `approov policy -setInstallPubKey on` (see [installation message signing](https://docs.approov.io/operations/message-signing/installation/)).
* [Header names](ADVANCED.md#header-names), [secure strings](ADVANCED.md#secure-strings), [token binding](ADVANCED.md#token-binding), [excluded URLs](ADVANCED.md#excluding-urls) and [redirects](ADVANCED.md#redirects)
* [Diagnostics](ADVANCED.md#diagnostics), which show the result of each token fetch in the log

Then continue with the [next steps](#next-steps).

## NEXT STEPS

1. [Register your app's signing certificate](https://docs.approov.io/getting-started/add-app-signing-certificates/), so that your release builds pass attestation.
2. [Check tokens on your backend](https://docs.approov.io/getting-started/integrate-backend/), and the message signatures. This is the step that protects your API.
3. [Go live](https://docs.approov.io/getting-started/go-live/). Monitor first, then let your backend reject requests without a valid token.

## UPGRADING FROM 3.7.x

4.0.0 is a major release. The [changelog](CHANGELOG.md) lists each change that needs a code change, with its replacement. Test your app and backend together.
