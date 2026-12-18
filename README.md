[![bugsplat-github-banner-basic-outline](https://user-images.githubusercontent.com/20464226/149019306-3186103c-5315-4dad-a499-4fd1df408475.png)](https://bugsplat.com)
<br/>

# <div align="center">BugSplat</div>

### **<div align="center">Crash and error reporting built for busy developers.</div>**

<div align="center">
    <a href="https://bsky.app/profile/bugsplatco.bsky.social"><img alt="Follow @bugsplatco on Bluesky" src="https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fpublic.api.bsky.app%2Fxrpc%2Fapp.bsky.actor.getProfile%2F%3Factor%3Dbugsplatco.bsky.social&query=%24.followersCount&style=social&logo=bluesky&label=Follow%20%40bugsplatco.bsky.social"></a>
    <a href="https://discord.gg/bugsplat"><img alt="Join BugSplat on Discord" src="https://img.shields.io/discord/664965194799251487?label=Join%20Discord&logo=Discord&style=social"></a>
</div>

<br/>

## Introduction 👋

BugSplat 10 for Apple platforms is a Swift API over [bugsplat-native](https://github.com/BugSplat-Git/bugsplat-native), BugSplat's cross-platform crash reporter built on Crashpad. It reports crashes, hangs, caught errors and user feedback from macOS, iOS and tvOS apps to [BugSplat](https://www.bugsplat.com).

On macOS everything that matters happens **out of process**: `BugSplatMonitor` captures the crash and writes the dump, `BugSplatReporter.app` shows the dialog and uploads the report, and the support-response page opens for the user. Your app only describes the report. On iOS and tvOS capture is in process and reports are sent at the next launch.

Version 10 is a new SDK, not an update: the API is Swift-first, the reporter is the same themeable one used on Windows and Linux, and the previous in-process crash reporter is gone. See [Migrating from 4.x and earlier](#migrating-from-4x-and-earlier) if you are upgrading.

## Requirements 📋

- macOS 13 or later, iOS 15 or later, tvOS 15 or later (beta)
- Xcode 15.3 or later (Swift 5.10)
- Mac Catalyst is not supported

## Integration 🏗️

### Swift Package Manager

Add `https://github.com/BugSplat-Git/bugsplat-apple` to your project's package dependencies and add the `BugSplat` product to your **application target**. The package brings `BugSplatNative.xcframework` with it; Xcode embeds it in your app and signs it with your identity. On macOS the framework carries `BugSplatMonitor` and `BugSplatReporter.app` in its `Helpers` directory, so nothing else needs to ship.

```swift
dependencies: [
    .package(url: "https://github.com/BugSplat-Git/bugsplat-apple.git", from: "10.0.0")
]
```

> [!IMPORTANT]
> If only an intermediate framework target depends on the package, also add the `BugSplat` product to the app target so the native framework gets embedded and re-signed. A missing framework surfaces as `BugSplatError.monitorNotFound` / `.reporterNotFound` from `BugSplat.start`; there is no silent in-process fallback on macOS.

### CocoaPods

```ruby
pod 'BugSplat', '~> 10.0'
```

### Manual

Download `BugSplatNative.xcframework.zip` from the [Releases](https://github.com/BugSplat-Git/bugsplat-apple/releases) page, add it to *Frameworks, Libraries, and Embedded Content* (Embed & Sign), and add `Sources/BugSplat` to your project.

## Usage 🧑‍💻

### Configuration

Add your database to `Info.plist` (or pass it to `start`):

```xml
<key>BugSplatDatabase</key>
<string>DATABASE_NAME</string>
```

> [!NOTE]
> Sandboxed macOS apps need *Outgoing Connections (Client)*. App Sandbox / Mac App Store apps: the out-of-process handshake is being validated; until then use the SDK in non-sandboxed builds.

### Start

```swift
import BugSplat

var options = BugSplat.Options()
options.uploadPolicy = .dialog                       // .quiet, or .manual to drain reports yourself
options.hangDetection = .init(timeout: 5, policy: .report)
options.attributes = ["build": "nightly"]

do {
    try BugSplat.start(options: options)             // database, application and version from Info.plist
} catch {
    print("BugSplat could not start: \(error)")      // a packaging error, see BugSplatError
}
```

SwiftUI:

```swift
@main
struct MyApp: App {
    init() { try? BugSplat.start() }
    var body: some Scene { WindowGroup { ContentView() } }
}
```

Objective-C:

```objc
@import BugSplat;

BugSplatConfiguration *config = [BugSplatConfiguration new];
config.uploadPolicy = BugSplatUploadPolicyDialog;
NSError *error = nil;
[BugSplat startWithDatabase:nil application:nil version:nil configuration:config error:&error];
```

### Describe the report

Every one of these can change at any time after `start`, from any thread. What is set at the instant of the crash is what the report carries.

```swift
BugSplat.user = "ada@example.com"
BugSplat.email = "ada@example.com"
BugSplat.key = "level-3"                              // selects the localized support response
BugSplat.userDescription = "what the user was doing"
BugSplat.notes = "feature flags: a,b"
try BugSplat.setAttribute("branch", value: "main")    // up to 64, searchable in the dashboard
try BugSplat.addAttachment(logFileURL)                // up to 24 files, copied at crash time
print(BugSplat.environment!)                          // "macOS 15.2 (24C101) arm64", overridable
```

`environment` is a first-class report property, like `user` and `email`: the SDK fills it with the OS, build and hardware it runs on and sends it with every report.

### Reports that are not crashes

```swift
try BugSplat.captureReport()                          // a dump of the live process; the app keeps running

let result = try await BugSplat.postFeedback(group: "Bug",
                                             description: "The login button does nothing on the first tap",
                                             attachments: [screenshotURL])
print(result.crashId, result.infoURL ?? "")
```

`group` is the category the feedback is filed under, such as `Bug`, `Friction`, `Configuration`, `Idea` or `UX (Menus)`; feedback with the same group is listed together. Put the specifics of one report in the description. In Objective-C: `[BugSplat postFeedback:@"Bug" description:... attachments:@[] completion:...]`.

### Non-fatal errors

`postError` and `postException` send the stack of something your app caught and recovered from, while it keeps running. Each is a structured report (type 21) with the calling thread's stack, or the stack an `NSException` was raised on, and it goes through the upload policy like any other report.

```swift
do { try riskyOperation() } catch {
    try await BugSplat.postError(error, attributes: ["screen": "Checkout"])
}

try await BugSplat.postException(exception)                       // a caught NSException
try await BugSplat.postException(name: "ImageDecodeFailure",      // neither an Error nor an NSException
                                 reason: "unsupported pixel format \(format)",
                                 attributes: ["asset": assetID],
                                 attachments: [sidecarURL])
```

```objc
@try {
    [self riskyOperation];
} @catch (NSException *exception) {
    [BugSplat postException:exception attributes:@{@"screen": @"Checkout"} attachments:nil
                 completion:^(BugSplatUploadResult *result, NSError *error) { /* main queue */ }];
}
```

`attributes` are sent with that report only, over the session's attributes of the same name. Every report sent this way also carries `bugsplat-nonfatal` (`true`), `bugsplat-nonfatal-name` and `bugsplat-nonfatal-captured-at`, and `postError` adds `bugsplat-nonfatal-error-domain` and `bugsplat-nonfatal-error-code`; these are set last, so your attributes cannot change them. Keep `name` stable and low-cardinality and put what varies in `reason` or the attributes.

`BugSplat.Report` builds structured reports by hand (threads, frames, modules, registers) for engines and script runtimes.

### Breadcrumbs (experimental)

Breadcrumbs are off by default. When you turn them on, every report carries a `breadcrumbs.bsb` file with the latest breadcrumbs: one timeline of what happened before the crash, from the steps your code records to your app's log warnings and errors (added with category `log`). Breadcrumbs are stored exactly as you pass them in, so they can contain personal data: filter log messages before you add them.

```swift
options.breadcrumbs = .init()                         // the latest 256; set slots to change
try BugSplat.start(options: options)

try BugSplat.addBreadcrumb("purchase started", category: "store", level: .info, data: ["sku": "gems_100"])
try BugSplat.addBreadcrumb(line, category: "log", level: .warning, data: ["channel": "network"])
```

`addBreadcrumb` works from any thread, and also before `start`; breadcrumbs added before `start` are kept when `start` turns them on. With breadcrumbs off it throws `BugSplatError` `.unsupported`. In Objective-C, set `config.breadcrumbs = YES` (and `config.breadcrumbSlots` to change the count) and call `[BugSplat addBreadcrumb:category:level:data:error:]`.

### Replay (experimental)

Replay is off until you begin a recording. The SDK keeps the latest JPEG frames your app supplies and attaches them to every report as `replay.bsr`. The SDK does not capture the screen, so a frame shows whatever your app captured, including any personal data on screen.

```swift
try BugSplat.beginReplay()                            // 20 frames of up to 96 KiB, one a second
let time = BugSplat.sessionClockMicroseconds          // read when you capture the frame
try BugSplat.addReplayFrame(jpegData, width: 640, height: 360, captureTime: time)
BugSplat.endReplay()
```

A frame larger than `frameCapacity` throws `.limitExceeded`; re-encode it smaller or skip it. Pass the capture time so the frames line up with breadcrumbs. `beginReplay(frameCount:frameCapacity:interval:maxWidth:maxHeight:)` changes the defaults.

### Hang detection

With `options.hangDetection` set, the watchdog pings the main dispatch queue. Once it stops answering for `timeout`, a report of the whole process is captured out of process (`reportKind = hang`); with `.report` the app continues, with `.reportAndTerminate` the macOS dialog offers Wait / Close and terminates the app on Close. Processes without a main run loop call `BugSplat.heartbeat()`; extra threads register with `BugSplat.watchThread(name:)`.

### The macOS dialog

`BugSplatReporter.app` shows the BugSplat dialog after the crash: description, name and email, the report files, "always send", then the support-response page. Its look and strings come from `theme/theme.json` and `theme/strings.<locale>.json` inside the framework's `Helpers`; point `options.themeDirectory` at your own copy to brand it. See bugsplat-native's [THEME.md](https://github.com/BugSplat-Git/bugsplat-native/blob/main/reporter/docs/THEME.md).

### iOS and tvOS

Crash capture is in process. At the next launch, reports from the previous session are handled according to the upload policy: uploaded silently (`.quiet`, or once the user chose "Always Send"), left for you (`.manual`), or offered through an in-app prompt with Send / Don't Send / Always Send and name, email and description fields (`.dialog`). `BugSplatDelegate` hears about the prompt and every upload:

```swift
BugSplat.delegate = self

func bugSplatDidSendReport(crashId: Int64, infoURL: URL?, folder: URL) {
    if let infoURL { show(infoURL) }                  // the support response for this crash
}
```

### Deciding whether to send a crash report

Implement `bugSplatShouldSendCrashReport(_:)` to look at a crash or hang report from an earlier session before it is sent. Return `false` and the report is deleted: nothing is uploaded and no prompt shows it.

```swift
func bugSplatShouldSendCrashReport(_ crashInfo: BugSplatCrashInfo) -> Bool {
    analytics.recordCrashOnce(id: crashInfo.reportID, at: crashInfo.crashDate)
    return settings.crashReportingEnabled
}
```

`BugSplatCrashInfo` has `type` (`.crash` or `.hang`), `reportID`, `crashDate`, `applicationName`, `applicationVersion`, `signalOrExceptionCode`, `attributes`, `retryCount` and, in Swift, the whole `PendingReport`. The hook runs on a background thread, at the next launch on iOS and tvOS (set the delegate before `start`) and on every platform for the reports `BugSplat.postPendingReports()` sends. It is asked again before each retry of a failed upload, so count crashes by `reportID`. It is not asked for feedback, `postError`, `postException` or `BugSplat.send(_:)`, which your app sends itself. On macOS under `.dialog` and `.quiet`, `BugSplatReporter.app` sends a crash right after the app has died, before the app could be asked; to decide on macOS, use `.manual` and call `BugSplat.postPendingReports()` at launch.

### Pending reports

Under `.manual` (any platform) the app owns the reports:

```swift
for report in BugSplat.pendingReports() {             // kind, crashTime, attributes, attachments, ...
    let result = try await BugSplat.send(report, description: "sent from settings")
    // or: try BugSplat.discard(report)
}
try BugSplat.postPendingReports()                     // everything, silently, in the background
```

### Symbols

Upload your app's dSYMs after every archive with the [BugSplat CLI](https://github.com/BugSplat-Git/bugsplat-cli); `--dump-syms` converts them to the Breakpad `.sym` files the server symbolicates Crashpad reports with:

```sh
curl -sL "https://github.com/BugSplat-Git/bugsplat-cli/releases/download/v0.5.0/bugsplat-cli-aarch64-apple-darwin.tar.gz" | tar xz --strip-components 1 bugsplat-cli-aarch64-apple-darwin/bugsplat
./bugsplat symbols upload -b DATABASE -a "My App" -v "1.2.3 (456)" -d "$ARCHIVE_DSYMS_PATH" -f "**/*.dSYM" --dump-syms
```

Use `bugsplat-cli-x86_64-apple-darwin` on an Intel Mac. An app that also still ships a 4.x build should upload that build's dSYMs without `--dump-syms` as well, since 4.x reports are symbolicated from the dSYMs themselves. In build scripts and CI, set `BUGSPLAT_CLIENT_ID` and `BUGSPLAT_CLIENT_SECRET` to OAuth client credentials from your database's [Integrations](https://app.bugsplat.com/v2/database/integrations#oauth) page; by hand, sign in once with `./bugsplat login`.

`Symbol_Upload_Examples/Build-Phase-symbol-upload.sh` shows a build-phase script that uploads with `--dump-syms`. Keep bitcode off.

### Diagnostics

`BugSplat.logFileURL` is `BugSplat.log` inside the store; it is the first place to look. `options.logHandler` receives the same lines. Each app has its own store, `~/Library/Application Support/BugSplat/<bundle identifier>/` (inside the container when sandboxed), so apps never see each other's reports; a process outside an `.app` or `.appex`, such as a command-line tool or an app run by `dotnet`, uses `<application>-<version>/`. Set `options.storeDirectory` to put it elsewhere.

### Signal handlers

On macOS the monitor only takes the process's `EXC_CRASH`, so a fault that a runtime such as Mono recovers from in its own signal handler (a `NullReferenceException`) is never reported. For such hosts set `options.useBSDSignalHandlers = true` (`config.useBSDSignalHandlers = YES`) before `start`: BugSplat then installs signal handlers for SIGSEGV, SIGBUS, SIGILL and SIGFPE, and a fault the runtime declines is dumped on the thread where it happened rather than when the process dies. A runtime whose handlers are installed after `start` has to pass on the faults that are not its own (for Mono, turn signal chaining on). tvOS always captures with signal handlers, so the option changes nothing there. iOS does not have it: the in-process handler takes hardware faults on a Mach exception port before they become signals, so every fault a runtime recovers from would be reported.

## Migrating from 4.x and earlier

Concepts carry over; most names do not. There are no compatibility shims: old-style calls do not compile, and reports left behind by 4.x and earlier are not imported.

| 4.x and earlier | 10.0 |
|---|---|
| `BugSplat.shared().start()` with properties set before it | `try BugSplat.start(database:application:version:options:)` |
| `bugSplatDatabase`, `applicationName`, `applicationVersion` | parameters of `start` (Info.plist defaults unchanged) |
| `userName`, `userEmail`, `appKey`, `notes` | `BugSplat.user`, `.email`, `.key`, `.notes`; plus `.userDescription`, `.environment` |
| `setValue(_:forAttribute:)` | `try BugSplat.setAttribute(_:value:)` |
| `BugSplatDelegate.attachments(for:sessionID:)`, `BugSplatAttachment` | `try BugSplat.addAttachment(url)` / `removeAttachment`, at any time; files are copied at crash time, so per-session files and `sessionID` are no longer needed |
| `autoSubmitCrashReport` | `options.uploadPolicy` (`.dialog` / `.quiet` / `.manual`) and `BugSplat.isQuietMode` |
| `enableHangDetection`, `hangDetectionThreshold`, `autoSubmitFatalHangReport` | `options.hangDetection = .init(timeout:policy:)`; non-fatal hangs are reported too |
| `postFeedback(group:description:userName:userEmail:appKey:attributes:attachments:completion:)` (`postFeedback(title:...)` before 4.0) | `try await BugSplat.postFeedback(group:description:attachments:)`; Objective-C `[BugSplat postFeedback:description:attachments:completion:]` (user, email, key and attributes come from the session) |
| `postError(_:attributes:attachments:completion:)`, `postException(_:attributes:attachments:completion:)`, `postException(name:reason:attributes:attachments:completion:)` | the same names, as `async` calls in Swift and with completion handlers in Objective-C; attachments are file URLs. Reports are structured reports (type 21) with the `bugsplat-nonfatal` attributes, and they follow the upload policy |
| `BugSplatReportResult`, `BugSplatFeedbackResult` | `UploadResult` (`BugSplatUploadResult` in Objective-C): `crashId`, `infoURL`, `stackKeyId`, `httpStatus` |
| delegate `bugSplat(_:shouldSendCrashReport:)` with `BugSplatCrashInfo` | delegate `bugSplatShouldSendCrashReport(_:)` with `BugSplatCrashInfo`; `sessionID` becomes `reportID`, and macOS crashes reach it only under `.manual` (see [Deciding whether to send a crash report](#deciding-whether-to-send-a-crash-report)) |
| `useBSDSignalHandlers` | `options.useBSDSignalHandlers` on macOS (no effect on tvOS); not available on iOS (see [Signal handlers](#signal-handlers)) |
| `Application Support/BugSplat/<bundle id>/Crashes` | `Application Support/BugSplat/<bundle identifier>/`, still one store per app |
| `bannerImage`, `askUserDetails`, `persistUserDetails`, `presentModally`, `expirationTimeInterval` | the reporter theme (`theme.json`) and `preferences.json` in the store |
| delegate `willSend` / `didFinishSending` / `didFail` (macOS) | none: the dialog and upload run after the app has died; on iOS/tvOS see `BugSplatDelegate` |
| PLCrashReporter `.crashlog` reports (type 13) | Crashpad minidumps (type 5); symbolication from `.sym` files produced from your dSYMs (`bugsplat symbols upload --dump-syms`) |

## Examples 🧑‍🏫

- `Examples/macOS-HelloCrash`: a command-line app (`swift run HelloCrash [crash|capture|feedback|error|hang] [quiet|manual]`).
- `Examples/iOS-SwiftUI`: a SwiftUI app with crash, capture, feedback and hang buttons and the in-app prompt.

## Contributing 🤝

```sh
git clone https://github.com/BugSplat-Git/bugsplat-apple && cd bugsplat-apple
scripts/build-native.sh      # clones bugsplat-native, builds Crashpad + the native library, assembles Frameworks/BugSplatNative.xcframework
swift build && swift test    # see Tests/README.md for the runtime test
open Package.swift           # or use it from Xcode
```

The native side (C ABI, monitor, reporter, uploader) lives in [bugsplat-native](https://github.com/BugSplat-Git/bugsplat-native); this repository is the Swift layer, the iOS/tvOS prompt and the packaging. `bindings/swift/make-xcframework.sh` over there defines the framework layout.

### Releasing

Run the `release` workflow with the bugsplat-native ref to build. It publishes `BugSplatNative.xcframework.zip`, rewrites `Package.swift` to the release URL and checksum, bumps the podspec, commits and tags the version from bugsplat-native's `VERSION` file.
