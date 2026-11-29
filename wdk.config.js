// Worklet configuration of the starter app.
//
// `xcodegen generate` hands this file to the JavaScript workspace of wdk-core-swift, which
// generates the Swift package wdk-worklet from it (see README.md). There is no `output`
// section on purpose: the package is written next to this file.
//
// The keys under `networks` are the network names the app passes to WdkCore
// (see `wdkConfig` in WdkStarterApp/ContentView.swift). Keep the two in sync.
module.exports = {
  transport: 'bare-rpc',
  language: 'swift',
  networks: {
    sepolia: { package: '@tetherto/wdk-wallet-evm' },
    bitcoin: { package: '@tetherto/wdk-wallet-btc' }
  },
  options: {
    engine: 'v8',
    targets: ['ios-arm64', 'ios-arm64-simulator', 'ios-x64-simulator']
  }
}
