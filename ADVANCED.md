# Advanced Options

The `approov-service-urlsession` package works through a session from `ApproovService.makeSession`. After you call `initialize` with your Approov config string, the package adds an Approov token to each request to your API domains. The token is a signed JWT that provides proof of attestation, which your backend can check.

A standard integration of the Approov Package for URLSession needs nothing from this document. You add the dependency, initialize, and make your session with `makeSession`, as the [README](README.md) shows. The options below change the defaults. You can find every method used in this document in [REFERENCE.md](REFERENCE.md).

| What you need | Read |
| :--- | :--- |
| Understand what reaches your backend | [What each request carries](#what-each-request-carries) |
| Stop requests in the app for a fetch status | [Stopping a request](#stopping-a-request) |
| Check the signatures, or turn them off | [Message signing](#message-signing) |
| Replace an embedded API secret | [Secure strings](#secure-strings) |
| Catch an initialization error, or start without Approov | [Initialization](#initialization) |
| Know what the package does not protect | [What the package does not support](#what-the-package-does-not-support) |
| Investigate an unexpected result | [Diagnostics](#diagnostics) |

## What each request carries

What the package adds to a request depends on two things:

* the kind of host: a token-protected API domain, a secrets-only API domain, or a host not protected by Approov (one you have not added)
* the status of the token fetch for the request

| Request goes to | Status | What the package adds |
| :--- | :--- | :--- |
| a token-protected domain: an API domain you added to Approov | `SUCCESS` | the token header, the status header, and the trace header when the SDK gives a trace ID. Your [secure strings](#secure-strings). The [signatures](#message-signing). A checked connection. |
| a secrets-only domain: an API domain you added with `approov api -add <domain> -noApproovToken` | `UNPROTECTED_URL` | your secure strings. A checked connection. No token, status or trace header, and no signatures. |
| a host not protected by Approov | `UNKNOWN_URL` | nothing. |
| an API domain you added to Approov | a failure status | unless your app [stops the request](#stopping-a-request): the status header, and the trace header when the SDK gives a trace ID. No token header, no signatures and no secure strings. A checked connection. |
| a host not protected by Approov | a failure status | nothing. |

A failure status means the app could not complete the attestation, for example because there was no network. If the app fails attestation, the token fetch returns `SUCCESS` with a token that your backend rejects.

The headers your backend may receive:

* `Approov-Token` carries the Approov token. A request without a token has no token header. Only your backend can tell from the token whether the app passed. See [Approov tokens](https://docs.approov.io/core-concepts/approov-tokens/architecture-and-security/).
* `Approov-Status` carries the status of the token fetch, such as `SUCCESS`, `NO_NETWORK` or `INTERNAL_ERROR`. It tells your backend why a request has no token. The status is information and not proof. Anyone can send or change it, so your backend must not trust a request more because of its status.
* `Signature` and `Signature-Input` carry the [signatures](#message-signing). `Content-Digest` carries a digest of the body when the request has the body as data.
* `Approov-TraceID` is an optional debug header. Your backend passes it through unchanged.

The package sets these headers itself. Where the table gives a request one of these headers, the package replaces a value that your app put on it. A token header that your app set on a request without a token stays as it is.

The package processes a task when your app first resumes it. It does not process a request before `initialize`, in [bypass mode](#initialization), or to an [excluded URL](#excluding-urls). A request that is not `https` goes out as your app wrote it. [What the package does not support](#what-the-package-does-not-support) lists the other cases.

## Stopping a request

By default, no fetch status fails a request. After a failed token fetch, a request to one of your API domains goes ahead with the status header, and your backend decides.

To stop a request in the app, set a request decider, an `ApproovRequestDecider`. This is a function that gets the outcome of the fetches for one request. It returns `.proceed` or `.fail`. The outcome has the host, the token fetch status and the ARC. It also has the name and the status of each secure string that the package looked up. It never has the request, the URL, the token, a placeholder value or a secure string.

Stop a request on `POOR_NETWORK`:

```swift
ApproovService.setRequestDecider { outcome in
    outcome.tokenFetchStatus == .poorNetwork ? .fail : .proceed
}
```

Stop a request on `POOR_NETWORK` or `UNTRUSTED_NETWORK`, to one host only:

```swift
ApproovService.setRequestDecider { outcome in
    guard outcome.host == "payments.example.com" else {
        return .proceed
    }
    switch outcome.tokenFetchStatus {
    case .poorNetwork, .untrustedNetwork:
        return .fail
    default:
        return .proceed
    }
}
```

The package does not send a request that the function stops. Your app receives a `URLError`. Its code is `.networkConnectionLost` for a network status, and `.unknown` for every other status. `userInfo["status"]` is the name of the token fetch status, also when that status is `SUCCESS`:

```swift
do {
    let (data, response) = try await session.data(for: request)
    // ...
} catch let error as URLError where error.userInfo["status"] as? String == "POOR_NETWORK" {
    // offer the user a retry
}
```

Read the status from the error, not from its message.

The package calls the function once for each request that it processes, after the token fetch and the secure string fetches, and before the signatures. A redirect gets its own call, and so does `signRequest`. It calls the function only for an `https` request whose token fetch returned `SUCCESS` or `UNPROTECTED_URL`, or a failure status for one of your API domains. It never calls it:

* for `NO_APPROOV_SERVICE`. That request always goes ahead, so that an outage of the Approov service cannot stop your app.
* for `BAD_URL`, `UNKNOWN_URL`, or a failure status for a host that is not one of your API domains. Your API domains are the hosts that the SDK has pins for.
* for a request that is not `https`. Such a request goes out as your app wrote it, for every status.
* for an excluded request, before `initialize`, or in bypass mode.

Write the function with care:

* It must be fast and safe for threads. It runs on the thread that processes the request, and can run on several threads at the same time. It must not send a request or call a method that fetches.
* `UNKNOWN_KEY` is common, because substitution headers often carry ordinary values. A function that stops a request for every secure string status other than `SUCCESS` also stops ordinary requests.
* A failed attestation gives the token fetch status `SUCCESS`. The function can see the failure only as `REJECTED` for a secure string, or in the ARC if ARC is enabled on your account. Your backend must always check the token.

The package reads the request decider and all other settings each time it processes a request. A change applies from the next request, and also to a redirect of a request in progress. `setRequestDecider(nil)` removes the function.

The direct methods, such as `fetchToken`, do not use the request decider. They throw for every status other than `SUCCESS`, except that `fetchSecureString` returns `nil` for `UNKNOWN_KEY`.

## Message signing

Message signing is on by default. The package adds [RFC 9421](https://www.rfc-editor.org/rfc/rfc9421) message signatures to every request that carries its token, as the last change it makes to the request. A request that goes ahead after a failed token fetch has no token and is not signed. Your backend needs the claims of a token to check a signature.

The signatures are members of one `Signature` and one `Signature-Input` header:

* `install`, with the algorithm `ecdsa-p256-sha256`. It uses a key unique to the app installation. The private key is held in the Secure Enclave and never leaves the device.
* `account`, with the algorithm `hmac-sha256`, only if your account has a message signing secret. It uses a key specific to the account and the device. The app gets this key when it passes attestation.

Both signatures cover the same components:

* `@method` and `@target-uri`
* the token header, and the trace header and the status header when the package set them
* `Authorization`, `Content-Length` and `Content-Type`, when the request carries them
* `Content-Digest`, a SHA-256 digest of the body, when the body is in `httpBody`

Some bodies get no `Content-Digest`, so the signatures do not cover them:

* The body of an upload task. The package would have to read the whole file or data before it sends the request.
* A body in `httpBodyStream`. `URLSession` can read a stream only once.

To cover a body, put it in the `httpBody` of the request and use a data task.

Each signature has `created` and an `expires` 15 seconds later, from the server adjusted time (see [getServerAdjustedCurrentTimeMS](REFERENCE.md#getserveradjustedcurrenttimems)).

**Do not write a default port in a request URL**, such as `https://api.example.com:443/`. `URLSession` sends the port, and it is part of the signed target URI. A backend or proxy that drops the default port then cannot rebuild the signed value. Another port, such as `:8443`, is not affected.

If one signature cannot be produced, the request goes ahead with the other one. If neither can, the request goes ahead unsigned. Signing never fails a request. The package logs a missing signature as a warning, and a request sent unsigned as an error. It logs each one at that level once per process, and later ones at debug level. If the token has no `mskid` claim, the account has no message signing secret, so a missing account signature is logged at debug level only.

When the package signs a request, it replaces the `Signature` and `Signature-Input` headers that your app set. It also replaces a `Content-Digest` header if it calculates a digest itself.

To turn signing off:

```swift
ApproovService.setMessageSigningEnabled(false)
```

The package then adds no `Signature`, `Signature-Input` or `Content-Digest` header.

Your backend can check the install signature only if the Approov token carries the install public key. Turn that on for your account with `approov policy -setInstallPubKey on`. Your backend verifies the signatures as [Installation Message Signing](https://docs.approov.io/operations/message-signing/installation/) and [Account Message Signing](https://docs.approov.io/operations/message-signing/account/) describe.

## Header names

You can change the names of the token, trace and status headers, and the prefix in front of the token. By default, the token goes in `Approov-Token` with no prefix, the trace ID in `Approov-TraceID` and the status in `Approov-Status`. `nil` turns the trace header or the status header off.

```swift
ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")  // default "Approov-Token", no prefix
ApproovService.setTraceIDHeader(header: nil)                               // default "Approov-TraceID", nil disables
ApproovService.setStatusHeader(header: "X-Approov-Status")                 // default "Approov-Status", nil disables
```

## Initialization

`initialize` is synchronous and does not wait for the network. It throws the error of the Approov SDK if the Approov config string did not reach the app intact. It also throws if the SDK is already initialized with a different Approov config string or comment. To run without Approov when that happens, catch the error and initialize with an empty string, which starts **bypass mode**:

```swift
import ApproovURLSessionPackage
import os.log

do {
    try ApproovService.initialize(config: "<your-approov-config-string>")
    // optional: log the device ID next to your own user or session ID
    let deviceID = try ApproovService.getDeviceID() ?? ""
    os_log("Approov protection on, device ID %{public}@", deviceID)
} catch {
    os_log("Approov not initialized, bypass mode: %{public}@", error.localizedDescription)
    try? ApproovService.initialize(config: "")
}
```

* `isApproovServiceEnabled()` is `true` once any `initialize` succeeded, bypass mode included.
* `isApproovProtectionEnabled()` is `true` once the SDK is initialized. It is `false` before `initialize` and in bypass mode.

In bypass mode, and before any `initialize`, requests go out with no Approov processing. There is no token, signature, secure string or Approov connection check. The methods that call the SDK throw `ApproovError.permanentError` without calling it. This can happen when another SDK, an app extension or a background task sends a request before your app calls `initialize`.

You can also use bypass mode as a feature flag, or while your app fetches the Approov config string remotely. A later `initialize` with the Approov config string turns Approov on. On iOS, a session that you already made protects its requests from then on, and sends them on new connections. On watchOS, make a new session after you turn Approov on. See [connections on watchOS](#connections-on-watchos). Once protection is on, the package ignores an `initialize` with an empty string.

`initialize` never resets your configuration. This covers the header names and the prefix, the binding header, the substitutions and the exclusions. It also covers the request decider, the signing switch and the logging level. Configure immediately next to `initialize`. You can also configure before it. A setting applies to requests that the package processes after you make it.

When the SDK initializes, `initialize` logs `ApproovService: initialize: Approov SDK initialized` at `.info`. In bypass mode it logs `ApproovService: initialize: bypass mode, Approov protection is off` at `.info`.

## Token binding

[Token binding](https://docs.approov.io/backend-integration/token-binding/) ties the Approov token to the value of a header on the request, typically an OAuth `Authorization` header. A token then cannot be replayed with different credentials.

```swift
ApproovService.setBindingHeader(header: "Authorization")
```

The package reads the value from the request, or else from the `httpAdditionalHeaders` of the session configuration. Each request's token is bound to that request's own header value, also when requests with different values are in progress at once. Each new value makes the package fetch a new token. Do not call `setDataHashInToken` or `fetchToken` while requests that carry the binding header are in progress, as that can bind a token to the wrong value.

Bind the token to a header that each API request has. Otherwise a token keeps the last bound value.

## Secure strings

[Secure strings](https://docs.approov.io/backend-integration/secure-strings/) let you remove API keys and other secrets from your app. You put a placeholder in a request header or query parameter, and the package replaces it with the secret before the request is sent.

```swift
ApproovService.addSubstitutionHeader(header: "X-Api-Key", prefix: nil)            // whole value is the key
ApproovService.addSubstitutionHeader(header: "Authorization", prefix: "Bearer ")  // value after the prefix is the key
ApproovService.addSubstitutionQueryParam(key: "api_key")
```

A request can carry several API keys, each under its own header or query parameter name. The package looks up only the first occurrence of a query parameter, and leaves any other occurrence as your app wrote it.

A secure string key has 1 to 64 characters, all from `A-Z`, `a-z`, `0-9`, `.`, `_`, `~` and `-`. The package looks up only a value that can be a key. That is the header value after its prefix, or the percent-decoded query value. The package leaves any other value as your app wrote it, for example an app token in `Authorization`. It logs a `.debug` line that names the header or the query parameter.

The package substitutes a secure string only for a request with the status `SUCCESS` or `UNPROTECTED_URL`, over `https`. Only a secure string fetch that returns `SUCCESS` changes a placeholder. With any other status, the placeholder stays as your app wrote it and the request goes ahead. To get the reason, your app calls `fetchSecureString`. Call `fetchSecureString` first if the app must know about a rejection. Header names are matched without regard to case, and a header of the request counts before one of the session configuration. A header cannot be both a binding header and a substitution header. Do not give a substitution header the name of the token header, the status header or the trace header. The secure string then replaces the value that the package set.

If your app sends a protected request again, the package first puts its placeholders back, also if your app changed the URL. It then looks them up again.

On a redirect, the package substitutes query parameters only if the URL is equal to the URL that your app wrote. It never looks up a value in any other URL, because the server wrote it.

The package puts a secure string into a query exactly as the Approov cloud gives it. A `+` in a query value can reach your backend as a space. A secure string can be any UTF-8 string. One that a header or a query cannot carry is not substituted. A header carries only tab and printable ASCII. Your app can get such a value with `fetchSecureString` and send it in a form that your backend accepts.

When your backend does not receive the secret, a log line that contains `not substituted` or `substitution:` gives the reason. Most of these log lines are at `.debug` (see [Diagnostics](#diagnostics)).

## Excluding URLs

A request whose URL contains a match for an exclusion regular expression is sent untouched. The package fetches no token, adds no header, substitutes no secure string and adds no signature. If your app sends a request again that the package protected before, the package first removes what it added. The expression is not anchored, and the package compares it with the full URL, query included. The URL of a redirect target comes from the server, so its query can also match. Start each expression with `^`, the scheme and the host, as in the example below, so that it matches only the URLs that you mean.

```swift
ApproovService.addExclusionURLRegex(urlRegex: "^https://api\\.example\\.com/health")
```

`URLSession` decides once for each connection if it trusts the server, and requests to any path can share that connection. For the connection check, the package thus compares each expression with the scheme, host and port alone, such as `https://api.example.com:443`:

* An expression for only some paths, as above, does not match that text. The connection is still checked against the Approov pins.
* An expression for a whole host does match it, for example `"^https://api\\.example\\.com[:/]"`. **Excluding a whole API domain also removes its Approov connection check.**

An excluded request makes no token fetch, so it does not bring new pins to the app. If your app sends only excluded requests to an API domain, call [fetchToken](REFERENCE.md#fetchtoken) from time to time, so that a pin change reaches the app.

`addExclusionURLRegex` logs the expression at `.debug`. An invalid regular expression is logged as an error and nothing is added.

## Connection validation

A session from `makeSession` checks the TLS connection to each domain you added to Approov. It checks against the certificate public keys configured for the domain. For a domain with none defined, it uses the Managed Trust Roots. The OS first evaluates the certificate chain. The package then compares the public key of each certificate in that chain with the keys for the domain.

The Approov token is a bearer token: whoever copies it can use it until it expires. The connection check stops an intercepting party from reading the token and the secure strings. An app that does not pin a domain can use [message signing](#message-signing) instead, if its backend checks the signatures. Signing does not hide the secure strings, the credentials of the user or the response. It does not stop an exact copy of a request in the 15 seconds before the signature expires. It does not cover a body without a `Content-Digest`.

A request whose connection fails the check fails with `NSURLErrorServerCertificateUntrusted`. A failure logs an error that names the host, such as `ApproovService: pin verification failed for api.example.com with no match for 2 pins`.

The package reads the pins after every token fetch. On iOS, when they change, later tasks of the session use new connections, which the package checks against the new pins. Requests that are already sent complete on their connections. On iOS, the request whose own token fetch brings the new pins uses a new connection. The package also reads the pins after each new initialization, and on iOS, later tasks then use new connections. Once protection is on, an `initialize` with the same values changes nothing. On watchOS, a connection that is open stays in use. See [connections on watchOS](#connections-on-watchos).

In these cases the connection relies on the trust of the operating system alone:

* The SDK cannot give the pins, or one of the pins is not valid. A valid pin is the base64 form of a SHA-256 hash. No host then counts as pinned. The package logs an error that names the host, and reads the pins again before the next connection that it checks.
* The host is not one of your API domains.
* An [exclusion](#excluding-urls) matches the whole host.
* The domain has no pins, and your account has no Managed Trust Roots. The package logs a warning.
* The connection is made before `initialize`, or in [bypass mode](#initialization).

### Connections on watchOS

On watchOS, your app holds the session that sends its requests, so the package cannot move it to new connections. The package checks a connection when it opens, against the pins that it has at that time. The connection then stays in use until it closes. This has two effects:

* **A request before `initialize`.** Its connection is not checked against your pins, and later requests can use it, with their tokens. Call `initialize` before your app sends its first request. If your app turns Approov on later, make a new session at that time.
* **The pins change while a connection is in use.** The connection stays in use until it closes. It passed the check against the earlier pins, so this matters only if you removed a pin because its key is not safe anymore. An app that sends requests all the time, such as during a long workout, can keep a connection for the longest time.

`signRequest` fetches a token, and the package then reads the pins. So each connection that opens after that is checked against the current pins, also in a session that your app made a long time ago.

To make sure that later requests use new connections, make a new session. Call `finishTasksAndInvalidate` on the earlier session, and do not use it again. Your app stops with an exception if it creates a task on a session that is invalid.

### Custom authentication challenges

The package answers server trust challenges. Every other challenge, such as a client certificate or HTTP authentication, goes to your delegates, as with any `URLSession`:

* A challenge for one request, such as HTTP Basic, goes to `urlSession(_:task:didReceive:completionHandler:)`. The delegate of the task gets it first, and then the delegate of the session.
* A challenge for the connection, such as a client certificate, goes to `urlSession(_:didReceive:completionHandler:)`. If neither delegate has this method, it goes to the method for a task.

The delegate of a task never gets a server trust challenge. In [bypass mode](#initialization), the delegate of the session gets it.

Some tasks do not go through the protection of the package. These are a WebSocket task, a task of a background session, and each task on watchOS. For such a task, `URLSession` asks the delegate of the task before the package. So while Approov protection is on, the package cancels the task before it connects, and logs an error that names the host. It does this in two cases:

* The delegate of the task implements `urlSession(_:didReceive:completionHandler:)`, so it would decide server trust.
* On watchOS and in a background session, the request is from [signRequest](REFERENCE.md#signrequest) and the delegate of the task implements `urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:)`.

Give that delegate to `makeSession` instead.

## Redirects

The package processes each redirect as a new request for its target, also if it changed nothing in the first request. It builds that request from the request as your app wrote it, with the URL, method and body of the redirect. It leaves out each header that `URLSession` does not send to the target, such as `Authorization`. The token, the signatures and the secure strings of the first request never reach the target.

Your redirect delegate gets this request first, without the changes of the package. This is the delegate of the task, or else the delegate of the session. The package then processes the request that your delegate returns, with its own token fetch and signatures. It never changes the URL of the target.

On watchOS, the package removes from a redirect what `signRequest` added, and adds nothing to it.

After a 307 or 308, the target receives the complete body. It gets a `Content-Digest` if the first request had one.

If the request decider stops a redirect, your app gets that error, not the redirect response.

## What the package does not support

| What you use | What the server receives | What you can use instead |
| :--- | :--- | :--- |
| A session on watchOS | The request as your app wrote it. The connection is checked. A redirect gets nothing from the package. | [signRequest](REFERENCE.md#signrequest) immediately before each request. See [using the package on watchOS](README.md#using-the-package-on-watchos). |
| A background session, from `URLSessionConfiguration.background(withIdentifier:)` | The request as your app wrote it. `makeSession` logs an error. The connection is checked only while your app runs. | A session with a `.default` or `.ephemeral` configuration |
| `URLSession.shared`, or a session that your app creates without `makeSession` | The request as your app wrote it. The connection is not checked. | A session from `makeSession` |
| An upload task from resume data, or a stream task | Nothing from the package | A new upload task |
| A WebSocket task | The upgrade request as your app wrote it, with no token and no secure string. The connection is still checked. | [fetchToken](REFERENCE.md#fetchtoken), and send the token in a header of the upgrade request or in your first message |
| A download from resume data | A new token and new signatures. On each redirect, the package removes the token, trace, status and signature headers, `Content-Digest` and each substitution header. It adds no protection to the redirected request. | A new download, if the server redirects it |
| A retry that `URLSession` makes for HTTP authentication | The token and the signatures of the first attempt. The package does not sign the retry again. | An `Authorization` header that your app sets on the request |
| A request that waits before it is sent, for example with `waitsForConnectivity` | The token and the signatures from before the wait, which can be expired | A new request, when your backend rejects the token |
| [signRequest](REFERENCE.md#signrequest) with a `URLSession` of another library | The token, the secure strings and the signatures. The package cannot check the connection, or protect a redirect of that request. | A session from `makeSession`, if the library lets you give it a session |

### Differences from a plain session

A session from `makeSession` is a `URLSession`, but the package sends each request with a second session that your app does not see. On iOS, this causes these differences:

* `task.currentRequest` shows the first URL after a redirect. It never shows the token or the signatures.
* `task.countOfBytesSent` stays 0. The upload progress that your delegate gets is correct.
* `session.configuration` shows a protocol class of the package, and no cache. The cache of your configuration works. To clear it, use your own reference to the `URLCache` object. `session.reset` does not clear it.
* `session.delegate` is an object of the package. It calls your delegate.
* A delegate of a task gets metrics without the transfer to the server. The delegate of the session gets the complete metrics.
* A delegate of a task that implements `urlSession(_:dataTask:willCacheResponse:completionHandler:)` can get this call before the response. The package does not ask for `bytes(for:)`.

When the connection check refuses a WebSocket task, or a task on watchOS or in a background session, the delegate of the session gets `.serverCertificateUntrusted`. A completion handler, an `async` method, the delegate of the task and the `receive` method of a WebSocket task get `.cancelled`. The package logs an error that names the host. If your app itself cancels such a task before it sends its request, the delegate can also get `.serverCertificateUntrusted`. This occurs only if a connection of the session to the same host and port failed the check before.

## Diagnostics

The package writes a diagnostic line for each token fetch, and for each secure string it looks up. These lines are at debug level, which is off by default (see [setLoggingLevel](REFERENCE.md#setlogginglevel)).

```swift
ApproovService.setLoggingLevel(.debug)
```

The package writes through `os_log`, so the lines appear in the Xcode console. `.off` silences the package completely.

The package never logs a token. For each request it processes, it logs the [loggable form](https://docs.approov.io/core-concepts/approov-tokens/architecture-and-security/#loggable-tokens) of the result. Its `arc` claim, the [Attestation Response Code](https://docs.approov.io/app-integration/frontend/attestation/#attestation-response-code), tells why attestation gave that result. For example:

```
ApproovService: updateRequest api.example.com: {"did":"...","exp":1757400000,"arc":"IXPSB7TRK26LXE3M", ...,"sip":"a1b2c3"}
```

The line names only the host of the request.

To find the reasons behind an `arc`, see [decoding an Attestation Response Code](https://docs.approov.io/app-integration/frontend/attestation/#decoding-an-attestation-response-code). A [development signing certificate](https://docs.approov.io/operations/app-signing-certificates/development-and-testing/#development-app-signing-certificates) lets debug builds pass attestation.
