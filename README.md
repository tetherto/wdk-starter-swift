# WDK Starter Swift

An iOS example for WDK (Wallet Development Kit) by Tether. It shows how an app uses [WDK Swift Core](https://github.com/tetherto/wdk-core-swift) (`WdkCore`): create or import a wallet, read addresses and balances, sign and verify a message, and send a transaction, on Ethereum Sepolia and Bitcoin testnet.

For the broader WDK ecosystem, see the [WDK documentation](https://docs.wdk.tether.io/).

This is the starter for the `1.0.0-beta` line of wdk-core-swift. The starter for the 0.9 line is the tag [`v0.9.0`](https://github.com/tetherto/wdk-starter-swift/tree/v0.9.0).

## Requirements

- A Mac with Apple silicon. Intel simulators are not supported yet, see [Known limitations](#known-limitations).
- **Xcode** 16.3 or newer. Developed and tested on Xcode 27.1.
- **XcodeGen** on your `PATH`: `brew install xcodegen`
- **Node.js** 22.21+ or 24.9+ with npm, and **git**
- The app runs on iOS 16 or newer. `WdkCore` itself needs iOS 15.
- To run on a device: a paid Apple Developer team and one manual step in Xcode for V8, or the JavaScriptCore engine with any team. See [Running on a device](#running-on-a-device). Simulators need neither.

## Quick Start

```bash
xcodegen generate
open wdk-starter-swift.xcodeproj
```

Select a simulator, press `Cmd+R`, tap "Create new wallet".

The project can also be built without the Xcode IDE, with `xcodebuild` for a simulator destination.

## What `xcodegen generate` does

The JavaScript side of the WDK runs in a worklet, which the app gets as a Swift package: `wdk-worklet`. That package is not in this repository. `xcodegen generate` generates it from `wdk.config.js` before it writes the Xcode project:

| Step | Result |
| --- | --- |
| Clones wdk-core-swift at the ref named in `project.yml` | `.wdk-core-swift/` |
| Installs the JavaScript toolchain of that ref (about 240 MB) | `.wdk/` |
| Generates the Swift package: the worklet bundle, the code that starts it, and the native addons as XCFrameworks (about 20 MB) | `wdk-worklet/` |
| Writes the Xcode project, which links the product `WdkWorklet` | `wdk-starter-swift.xcodeproj` |

All four are git-ignored. `WdkWorklet` brings `WdkCore` and BareKit with it: there is nothing to download or embed by hand.

The first run needs a network connection and takes about half a minute. Later runs take a tenth of a second and work offline, because nothing is generated again while `wdk.config.js` and the wdk-core-swift ref are unchanged.

Good to know:

- `WDK_REFRESH=1 xcodegen generate` generates everything again. While `project.yml` names a branch, it also moves the clone to the newest commit of that branch.
- `git clean -fdx` is the full reset. It removes every generated file, so the next `xcodegen generate` starts from scratch.
- The wallet packages (`@tetherto/wdk`, `@tetherto/wdk-wallet-evm`, `@tetherto/wdk-wallet-btc`) are installed at their latest version when `.wdk/` is created. The worklet, the bundler and the runtime are pinned by wdk-core-swift.

### The versions

`project.yml` fixes two versions:

- **wdk-core-swift.** Until `1.0.0-beta.1` is tagged it is the branch `feat/bare-stow-core`, named three times: in the `WdkCore` entry under `packages` and twice in the `preGenCommand`. With the tag, the `WdkCore` entry goes and the `preGenCommand` names the tag.
- **bare-kit-swift** 2.5.0, the release the app is tested with.

## Networks

`wdk.config.js` lists the wallet packages that go into the worklet. Its network names are the names the app passes to `WdkCore`, see `wdkConfig` in `WdkStarterApp/ContentView.swift`: `sepolia` (Ethereum Sepolia) and `bitcoin` (Bitcoin testnet4). To add or change a network, edit both places and run `xcodegen generate` again.

## How the app uses WdkCore

All of it is in `WalletViewModel`, in `WdkStarterApp/ContentView.swift`.

- **One client.** The app keeps one `WdkCore` for the whole process. The worklet starts with the first call. "Delete wallet" calls `dispose()`, which unloads the wallet and keeps the worklet for the next create or import.
- **Deadlines.** Reads wait 30 seconds for their answer: addresses, balances, fee quotes, sign and verify. A read that times out shows "timed out" and leaves the worklet and the wallet as they are. To see one without a slow network, launch the app with `WDK_READ_TIMEOUT=0` in its environment.
- **Sending.** A send waits 120 seconds. When no answer comes, because of that deadline or because the worklet stopped, the transaction can still have gone out. The app then shows "Not confirmed: check the account before sending again" and does not send it a second time.
- **A call that does not return.** `initializeWDK` and `dispose()` have no deadline. After ten seconds the loading overlay offers "Cancel", which calls `shutdown()`: the worklet stops and every call that waits for it throws.
- **After a worklet failure.** When the worklet stops, `WdkCore` starts a new one with the next call, and a new worklet has no wallet. The app then calls `initializeWDK` again with the encrypted seed it kept, and repeats the call: see `onOpenWallet`. The user stays on the same screen and the app is not restarted. To watch it, long-press the "Testnet" badge on the Home screen of a debug build: it stops the worklet. The app keeps the encryption key and the encrypted seed in memory for this; a real app keeps them in the Keychain.
- **Cancellation.** Opening the Send screen asks for fee quotes. A new request cancels the ones still in flight, and so does deleting the wallet.
- **Errors.** The app shows what kind of error it got, from the `name`, the `reason` and the `code` that `WDKError` carries, for example "TransactionError: INSUFFICIENT_BALANCE". It does not read the message text. The whole error is printed to the console.
- **Recipient.** The Send form accepts only what has the form of an address of the selected network, see `RecipientAddress.swift`. The wallets in the worklet check the checksum when they build the transaction. The form is checked first because on Sepolia any other text is taken for an ENS name.

## JavaScript engine

The engine is `options.engine` in `wdk.config.js`. Change it and run `xcodegen generate` again.

- `'v8'` is the default. On a device it needs the Extended Virtual Addressing capability, which only a paid Apple Developer team can enable.
- `'javascriptcore'` is the JavaScript engine of the system. It needs no capability, so it is the recommended engine when your team is a free personal team.

What you trade:

| | `'v8'` | `'javascriptcore'` |
| --- | --- | --- |
| On a device | needs Extended Virtual Addressing, so a paid team | any team |
| App size, debug build | 65 MB for a simulator, 38 MB for a device | 19 MB for a simulator, 13 MB for a device |
| First call, with the start of the worklet | 0.9 to 1.1 s | 0.3 to 0.7 s in a simulator; 1.9 to 2.1 s with the JIT off |
| Creating one more wallet | 0.7 s | 0.05 to 0.07 s in a simulator; 1.7 to 1.8 s with the JIT off |
| iOS 26.3.1 simulator | runs | can crash at launch, see below |

**Speed depends on where the app runs.** The times above are from the iOS 26.5 simulator. In a simulator JavaScriptCore compiles JavaScript to machine code (its JIT) and is the faster engine. On a device iOS does not give that to the JavaScriptCore of an app. We have no timing from a device for either engine. The closest we can measure is a simulator run with the JIT switched off (`SIMCTL_CHILD_JSC_useJIT=false`): there JavaScriptCore takes about twice as long as V8 for the work the worklet does itself. A call that waits for the network takes the same time with both.

**What was run.** With JavaScriptCore, signed with a free team, the flows of this app passed by hand on an iPhone 15 Pro with iOS 27.2.1. On the iOS 26.5 simulator, 25 of 25 scripted runs of the wallet flow completed.

**JavaScriptCore crashes on the iOS 26.3.1 simulator runtime** (23D8133). In 3 of 6 launches the app ended within a second, inside the system's JavaScriptCore, two of them in `JSC::JSRopeString::resolveToBuffer`. Safari crashed in the same function on that runtime, which points at that runtime's JavaScriptCore and not at the app. Use a simulator on iOS 26.5 or newer with this engine. A device on iOS 26.3 has not been tried.

## Running on a device

The project has no signing settings. In Xcode, select the target, open Signing & Capabilities and choose your team.

With V8 the app needs one more thing there: **+ Capability > Extended Virtual Addressing**. This is the entitlement `com.apple.developer.kernel.extended-virtual-addressing`. Without it the app ends at the first WDK call on a device, with this message in the console:

```
Fatal process out of memory: Failed to reserve virtual memory for process-wide V8 pointer compression cage
```

V8 reserves more address space when it starts than iOS gives an app by default, see the README of [chromium-prebuilds](https://github.com/holepunchto/chromium-prebuilds), which the V8 of Bare Kit comes from. A simulator is not affected.

Good to know:

- Xcode offers this capability only for a paid Apple Developer team. With a free personal team it is not in the list, and V8 cannot run on a device.
- It is not in `project.yml` for that reason: with the entitlement there, the default setup could not be signed with a free team.
- `xcodegen generate` writes the project and the entitlements file again, so the team and the capability have to be set again after it.
- With a free team, set `engine: 'javascriptcore'`: it does not use V8 and needs no capability, see [JavaScript engine](#javascript-engine).

## Known limitations

- **JavaScriptCore crashes on the iOS 26.3.1 simulator runtime**, see [JavaScript engine](#javascript-engine).
- **On a device, V8 needs a capability that a free team cannot use**, see [Running on a device](#running-on-a-device). JavaScriptCore does not.
- **Apple silicon only.** `wdk.config.js` asks for the `ios-x64-simulator` slices and the addons have them, but an x86_64 simulator build does not link on bare-kit-swift 2.5.0.
- **A stopped worklet leaves one parked thread behind**, and about 0.2 to 0.3 MB of memory. This matters only for an app that stops and starts worklets many times; this app keeps one.
- **`initializeWDK` can succeed on a worklet that is about to stop.** If a `shutdown()` or a worklet failure overlaps it, the call can still return without an error. The next call then finds no wallet, and the app opens it again as described above.
- More in the [known limitations of wdk-core-swift](https://github.com/tetherto/wdk-core-swift#known-limitations).

## Coming from 0.9.0

A checkout that was built on the 0.9 line holds generated files of the old setup, and its `.wdk-core-swift/` clone makes `xcodegen generate` stop with `--platform must be ios or macos`. Remove them once:

```bash
rm -rf .wdk-core-swift addons frameworks wdk-worklet.mobile.bundle
```

## Using a local wdk-core-swift checkout

To work on the app and on wdk-core-swift together, point `project.yml` at your checkout:

```yaml
packages:
  WdkCore:
    path: ../wdk-core-swift

options:
  preGenCommand: ../wdk-core-swift/js/scripts/bootstrap-app.sh --app-root .
```

`xcodegen generate` then uses that checkout as it is, for the Swift package and for the scripts, and does not create `.wdk-core-swift/`.

## License

Apache-2.0
