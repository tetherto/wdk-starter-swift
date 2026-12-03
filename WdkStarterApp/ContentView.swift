import SwiftUI
import UniformTypeIdentifiers
import WdkWorklet

// MARK: - Navigation

enum Screen {
    case welcome, create, importWallet, home, send, receive, sign
}

enum Network: String {
    case btc, eth
}

// MARK: - Transaction Model

struct PendingTx: Identifiable {
    let id = UUID()
    let network: Network
    let toAddress: String
    let amount: String
    var status: TxStatus = .pending

    enum TxStatus {
        case pending
        case completed(hash: String)
        case failed(error: String)
        /// No answer came, so the transaction may have been sent or not.
        case unconfirmed
    }

    var explorerURL: URL? {
        guard case .completed(let hash) = status else { return nil }
        if network == .eth {
            return URL(string: "https://sepolia.etherscan.io/tx/\(hash)")
        } else {
            return URL(string: "https://blockbook.tbtc-1.zelcore.io/tx/\(hash)")
        }
    }

    var statusLabel: String {
        switch status {
        case .pending: return "Pending..."
        case .completed: return "Confirmed"
        case .failed(let error): return "Failed: \(error)"
        case .unconfirmed: return "Not confirmed: check the account before sending again"
        }
    }
}

// MARK: - View Model

@MainActor
class WalletViewModel: ObservableObject {
    @Published var currentScreen: Screen = .welcome
    @Published var seedPhrase: [String] = []
    @Published var importWords: [String] = Array(repeating: "", count: 12)
    @Published var importError: Bool = false
    @Published var toastMessage: String?
    @Published var toastIsSuccess: Bool = false
    @Published var isLoading: Bool = false
    @Published var statusText: String = ""

    // Wallet state
    @Published var ethAddress: String = ""
    @Published var ethBalance: String = "0"
    @Published var btcAddress: String = ""
    @Published var btcBalance: String = "0"
    @Published var isWdkInitialized: Bool = false

    // Send
    @Published var sendNetwork: Network = .eth
    @Published var sendAddress: String = ""
    @Published var sendAmount: String = ""
    @Published var pendingTransactions: [PendingTx] = []
    @Published var quotedFeeEth: String?
    @Published var quotedFeeBtc: String?

    // Receive
    @Published var receiveNetwork: Network = .eth

    // Sign
    @Published var signNetwork: Network = .eth {
        didSet { if signNetwork != oldValue { clearSignature() } }
    }
    @Published var signMessage: String = "Login to MyDApp\nTimestamp: 1711036800\nNonce: a3f8c2" {
        didSet { if signMessage != oldValue { clearSignature() } }
    }
    @Published var signResult: String?
    @Published var verifyResult: Bool?

    // WDK internals
    private var client: WdkCore?
    /// Identifies the wallet on screen. Delete starts a new session, and a result that arrives
    /// for an older one is dropped, see `isCurrent(_:)`.
    private var session = 0
    /// What `initializeWDK` takes. Kept while the wallet is open, to open it again on a new
    /// worklet, see `onOpenWallet(_:resend:_:)`. A real app keeps them in the Keychain.
    private var encryptionKey: String = ""
    private var encryptedSeed: String = ""

    /// The seconds a read waits for its answer. `WDK_READ_TIMEOUT` in the environment of the
    /// app replaces it, to see a timeout without a slow network.
    private static let readTimeout: TimeInterval =
        ProcessInfo.processInfo.environment["WDK_READ_TIMEOUT"].flatMap(TimeInterval.init)
        ?? WdkCore.defaultReadTimeout
    /// The seconds a send waits for its answer. The core gives a send no deadline, because one
    /// that timed out can still go out: see `mayHaveBeenSent(_:)`.
    private static let sendTimeout: TimeInterval = 120

    private let wdkConfig = """
    {
      "networks": {
        "sepolia": {
            "blockchain": "sepolia",
            "config": {
            "chainId": 11155111,
              "provider": "https://ethereum-sepolia.publicnode.com"
            }
        },
        "bitcoin": {
          "blockchain": "bitcoin",
          "config": {
          "client": {
            "type": "blockbook-http",
            "clientConfig": {
              "url": "https://blockbook.tbtc-1.zelcore.io/api"
            }
          },
          "network": "testnet"
          }
        }
      }
    }
    """

    // MARK: - Navigation

    func navigate(to screen: Screen) {
        withAnimation(.easeInOut(duration: 0.25)) {
            currentScreen = screen
        }
    }

    // MARK: - Create Wallet

    func createWallet() {
        let session = self.session
        Task {
            isLoading = true
            statusText = "Generating seed phrase..."
            do {
                let wdk = getOrCreateClient()
                let entropy = try await wdk.generateEntropyAndEncrypt(wordCount: 12)
                let mnemonic = try await wdk.getMnemonicFromEntropy(
                    encryptedEntropy: entropy.encryptedEntropyBuffer,
                    encryptionKey: entropy.encryptionKey
                )
                guard isCurrent(session) else { return }
                encryptionKey = entropy.encryptionKey
                encryptedSeed = entropy.encryptedSeedBuffer
                seedPhrase = mnemonic.split(separator: " ").map(String.init)
                navigate(to: .create)
                isLoading = false
                statusText = ""
            } catch {
                guard isCurrent(session) else { return }
                isLoading = false
                statusText = ""
                showFailure("Create", error)
            }
        }
    }

    func confirmSeedAndInitialize() {
        let session = self.session
        Task {
            isLoading = true
            statusText = "Initializing wallet..."

            do {
                try await openWallet(with: getOrCreateClient())
            } catch {
                guard isCurrent(session) else { return }
                showFailure("WDK init", error)
            }
            guard isCurrent(session) else { return }
            isLoading = false
            statusText = ""
            await fetchBalance()
            fetchFeeQuotes()
        }
    }

    /// Initializes the wallet from `encryptionKey` and `encryptedSeed` and opens Home. When
    /// anything fails it throws and leaves the current screen in place, so the user can retry.
    private func openWallet(with wdk: WdkCore) async throws {
        let session = self.session
        let eth: String, btc: String
        do {
            // The worklet loads the seed before it registers the networks, and does not unload
            // it when a registration fails, so initialization is covered too.
            try await wdk.initializeWDK(
                encryptionKey: encryptionKey,
                encryptedSeed: encryptedSeed,
                config: wdkConfig
            )
            eth = try await wdk.getAddress(network: "sepolia")
            btc = try await wdk.getAddress(network: "bitcoin")
        } catch {
            // Don't leave the seed loaded in the worklet while the app shows no wallet.
            try? await wdk.dispose()
            throw error
        }
        guard isCurrent(session) else { return }
        ethAddress = eth
        btcAddress = btc
        isWdkInitialized = true
        // The wallet is open: the app no longer needs the seed words. The key and the encrypted
        // seed stay, to open the wallet again if the worklet is replaced.
        seedPhrase = []
        importWords = Array(repeating: "", count: 12)
        navigate(to: .home)
    }

    /// How long a copied seed phrase stays on the clipboard.
    private static let seedClipboardLifetime: TimeInterval = 60

    /// Copies the seed phrase to the clipboard of this device only, and lets it expire.
    func copySeedPhrase() {
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: seedPhrase.joined(separator: " ")]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(Self.seedClipboardLifetime)
            ]
        )
        showToast("Seed phrase copied")
    }

    // MARK: - Import Wallet

    /// Fills the import form from pasted text. Anything but exactly 12 words leaves the form
    /// unchanged and shows the error.
    func pasteImportWords(_ text: String) {
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        importError = words.count != 12
        if !importError { importWords = words }
    }

    func doImport() {
        let words = importWords.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let filled = words.filter { !$0.isEmpty }
        if filled.count < 12 {
            importError = true
            return
        }
        importError = false

        let mnemonic = words.joined(separator: " ")
        let session = self.session
        Task {
            isLoading = true
            statusText = "Importing wallet..."

            do {
                let wdk = getOrCreateClient()
                let result = try await wdk.getSeedAndEntropyFromMnemonic(mnemonic: mnemonic)
                guard isCurrent(session) else { return }
                encryptionKey = result.encryptionKey
                encryptedSeed = result.encryptedSeedBuffer
                try await openWallet(with: wdk)
            } catch {
                guard isCurrent(session) else { return }
                showFailure("Import", error)
            }
            guard isCurrent(session) else { return }
            isLoading = false
            statusText = ""
            await fetchBalance()
            fetchFeeQuotes()
        }
    }

    // MARK: - Balance

    private var isRefreshingBalance = false

    func fetchBalance() async {
        guard isWdkInitialized, let wdk = client, !isRefreshingBalance else { return }
        let session = self.session
        isRefreshingBalance = true
        defer { if isCurrent(session) { isRefreshingBalance = false } }

        do {
            let ethBal = try await onOpenWallet(wdk) {
                try await wdk.getBalance(network: "sepolia", timeout: Self.readTimeout)
            }
            guard isCurrent(session) else { return }
            ethBalance = ethBal
        } catch {
            guard isCurrent(session) else { return }
            reportBalanceFailure("ETH", error)
        }
        do {
            let btcBal = try await onOpenWallet(wdk) {
                try await wdk.getBalance(network: "bitcoin", timeout: Self.readTimeout)
            }
            guard isCurrent(session) else { return }
            btcBalance = btcBal
        } catch {
            guard isCurrent(session) else { return }
            reportBalanceFailure("BTC", error)
        }
    }

    /// A balance that fails stays as it was. Only a timeout is shown: the refresh runs by itself.
    private func reportBalanceFailure(_ token: String, _ error: Error) {
        print("\(token) balance fetch failed: \(error)")
        if case WDKError.timeout = error { showToast("\(token) balance: \(describe(error))") }
    }

    func refreshBalance() {
        Task {
            await fetchBalance()
        }
    }

    // MARK: - Fee Quotes

    /// The quotes in flight. A new request cancels them, and so does closing the wallet.
    private var feeQuoteTasks: [Task<Void, Never>] = []

    func fetchFeeQuotes() {
        guard isWdkInitialized, let wdk = client else { return }
        let session = self.session
        let zeroPadAddress = "0x0000000000000000000000000000000000000000"
        let btcAddr = btcAddress.isEmpty ? "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx" : btcAddress

        feeQuoteTasks.forEach { $0.cancel() }

        let ethQuote = Task {
            do {
                let ethArgs = try JSONArguments.transaction(to: zeroPadAddress, value: "1000")
                let ethResult = try await onOpenWallet(wdk) {
                    try await wdk.callMethod(
                        methodName: "quoteSendTransaction",
                        network: "sepolia",
                        accountIndex: 0,
                        args: ethArgs,
                        options: nil,
                        timeout: Self.readTimeout
                    )
                }
                guard isCurrent(session) else { return }
                if let dict = ethResult as? [String: Any], let fee = dict["fee"] {
                    quotedFeeEth = "\(fee)"
                } else {
                    quotedFeeEth = "\(ethResult)"
                }
            } catch is CancellationError {
                // A newer request replaced this one.
            } catch {
                print("ETH fee quote failed: \(error)")
            }
        }

        let btcQuote = Task {
            do {
                let btcArgs = try JSONArguments.transaction(to: btcAddr, value: "1000", confirmationTarget: 1)
                let btcResult = try await onOpenWallet(wdk) {
                    try await wdk.callMethod(
                        methodName: "quoteSendTransaction",
                        network: "bitcoin",
                        accountIndex: 0,
                        args: btcArgs,
                        options: nil,
                        timeout: Self.readTimeout
                    )
                }
                guard isCurrent(session) else { return }
                if let dict = btcResult as? [String: Any], let fee = dict["fee"] {
                    quotedFeeBtc = "\(fee)"
                } else {
                    quotedFeeBtc = "\(btcResult)"
                }
            } catch is CancellationError {
                // A newer request replaced this one.
            } catch {
                print("BTC fee quote failed: \(error)")
            }
        }
        feeQuoteTasks = [ethQuote, btcQuote]
    }

    // MARK: - Send

    private func toSmallestUnit(_ amount: String, decimals: Int) -> String? {
        guard let decimal = Decimal(string: amount) else { return nil }
        var multiplier = Decimal(1)
        for _ in 0..<decimals { multiplier *= 10 }
        let result = decimal * multiplier
        return NSDecimalNumber(decimal: result).stringValue
    }

    private func extractTxHash(from result: Any) -> String {
        if let dict = result as? [String: Any], let hash = dict["hash"] as? String {
            return hash
        }
        let str = "\(result)"
        if str.hasPrefix("0x") { return str }
        if let data = str.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let hash = json["hash"] as? String {
            return hash
        }
        return str
    }

    func doSend() {
        let address = sendAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let amount = sendAmount.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !amount.isEmpty else {
            showToast("Please fill in address and amount")
            return
        }
        guard RecipientAddress.hasValidFormat(address, on: sendNetwork) else {
            showToast("Not a valid address for \(sendNetworkLabel)")
            return
        }
        guard isWdkInitialized, let wdk = client else {
            showToast("Wallet not initialized")
            return
        }

        let decimals = sendNetwork == .eth ? 18 : 8
        guard let valueInSmallestUnit = toSmallestUnit(amount, decimals: decimals) else {
            showToast("Invalid amount")
            return
        }

        let networkRpc = sendNetwork == .eth ? "sepolia" : "bitcoin"
        let session = self.session
        let tx = PendingTx(network: sendNetwork, toAddress: address, amount: amount)
        let txId = tx.id
        pendingTransactions.append(tx)

        sendAddress = ""
        sendAmount = ""
        showToast("Transaction submitted", success: true)

        Task {
            do {
                let argsJson = try JSONArguments.transaction(to: address, value: valueInSmallestUnit)
                let result = try await onOpenWallet(wdk, resend: false) {
                    try await wdk.callMethod(
                        methodName: "sendTransaction",
                        network: networkRpc,
                        accountIndex: 0,
                        args: argsJson,
                        options: nil,
                        timeout: Self.sendTimeout
                    )
                }
                // The transaction was sent either way: only its result is dropped with the old wallet.
                guard isCurrent(session) else { return }
                let hash = extractTxHash(from: result)
                updateTx(id: txId, status: .completed(hash: hash))
                showToast("Transaction confirmed!", success: true)
                await fetchBalance()
            } catch {
                guard isCurrent(session) else { return }
                print("Send failed: \(error)")
                if Self.mayHaveBeenSent(error) {
                    updateTx(id: txId, status: .unconfirmed)
                    showToast("Send not confirmed, \(describe(error)): check the account before sending again")
                } else {
                    updateTx(id: txId, status: .failed(error: describe(error)))
                    showToast("Send failed: \(describe(error))")
                }
            }
        }
    }

    private func updateTx(id: UUID, status: PendingTx.TxStatus) {
        if let index = pendingTransactions.firstIndex(where: { $0.id == id }) {
            pendingTransactions[index].status = status
        }
    }

    func clearCompletedTransactions() {
        pendingTransactions.removeAll { tx in
            if case .pending = tx.status { return false }
            return true
        }
    }

    // MARK: - Sign

    func doSign() {
        let message = signMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        guard isWdkInitialized, let wdk = client else {
            showToast("Wallet not initialized")
            return
        }
        verifyResult = nil

        let network = signNetwork == .eth ? "sepolia" : "bitcoin"
        let session = self.session
        Task {
            isLoading = true
            statusText = "Signing message..."
            do {
                let args = try JSONArguments.encode(message)
                let result = try await onOpenWallet(wdk) {
                    try await wdk.callMethod(
                        methodName: "sign",
                        network: network,
                        accountIndex: 0,
                        args: args,
                        options: nil,
                        timeout: Self.readTimeout
                    )
                }
                guard isCurrent(session) else { return }
                // The message or network changed while signing, so this signature is for the old ones.
                guard signMessage.trimmingCharacters(in: .whitespacesAndNewlines) == message,
                      (signNetwork == .eth ? "sepolia" : "bitcoin") == network else {
                    isLoading = false
                    statusText = ""
                    return
                }
                signResult = "\(result)"
                navigate(to: .sign)
                isLoading = false
                statusText = ""
                showToast("Message signed successfully", success: true)
            } catch {
                guard isCurrent(session) else { return }
                isLoading = false
                statusText = ""
                showFailure("Sign", error)
            }
        }
    }

    // MARK: - Verify

    func doVerify() {
        guard let signature = signResult else { return }
        let message = signMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        guard isWdkInitialized, let wdk = client else {
            showToast("Wallet not initialized")
            return
        }

        let network = signNetwork == .eth ? "sepolia" : "bitcoin"
        let session = self.session
        Task {
            isLoading = true
            statusText = "Verifying signature..."
            do {
                let argsJson = try JSONArguments.encode([message, signature])
                let result = try await onOpenWallet(wdk) {
                    try await wdk.callMethod(
                        methodName: "verify",
                        network: network,
                        accountIndex: 0,
                        args: argsJson,
                        options: nil,
                        timeout: Self.readTimeout
                    )
                }
                guard isCurrent(session) else { return }
                if let valid = result as? Bool {
                    verifyResult = valid
                } else {
                    verifyResult = "\(result)" == "true" || "\(result)" == "1"
                }
                isLoading = false
                statusText = ""
                showToast(verifyResult == true ? "Signature is valid" : "Signature is invalid",
                          success: verifyResult == true)
            } catch {
                guard isCurrent(session) else { return }
                verifyResult = false
                isLoading = false
                statusText = ""
                showFailure("Verify", error)
            }
        }
    }

    // MARK: - Delete Wallet

    func deleteWallet() {
        let session = self.session
        Task {
            // The client is kept: one WdkCore per process, reused by the next create or import.
            if let wdk = client {
                isLoading = true
                statusText = "Deleting wallet..."
                // From here on no call opens the wallet again, see `onOpenWallet(_:resend:_:)`.
                isWdkInitialized = false
                do {
                    try await wdk.dispose()
                } catch {
                    // A worklet that cannot dispose may still hold the wallet: stop it.
                    await wdk.shutdown()
                }
                guard isCurrent(session) else { return }
                isLoading = false
                statusText = ""
            }
            clearWalletState()
            navigate(to: .welcome)
            showToast("Wallet deleted", success: false)
        }
    }

    // MARK: - Worklet failures

    /// The way out of a call that does not return: stops the worklet, so that every call that
    /// waits for it throws. The client stays, and its next call starts a new worklet.
    func cancelPendingCalls() {
        guard let wdk = client else { return }
        Task { await wdk.shutdown() }
    }

    /// Runs `call` on the open wallet. A worklet that stopped is replaced by the core, and the
    /// new one has no wallet: the wallet is then opened again from the saved encrypted seed and
    /// `call` runs once more, without a restart of the app.
    /// - Parameter resend: False for a call that must not run twice. It is then only repeated
    ///   when the new worklet answered that it has no wallet, which means it did nothing.
    private func onOpenWallet<T>(
        _ wdk: WdkCore,
        resend: Bool = true,
        _ call: () async throws -> T
    ) async throws -> T {
        let session = self.session
        let reopened = reopenCount
        do {
            return try await call()
        } catch let error as WDKError {
            guard isCurrent(session), isWdkInitialized else { throw error }
            switch error {
            case .worklet(let failure) where failure.code == .wdkManagerInit: break
            case .workletStopped where resend: break
            default: throw error
            }
            // Another call may have opened the wallet again while this one was failing.
            if reopened == reopenCount { try await reopenWallet(on: wdk) }
            return try await call()
        }
    }

    /// How many times the wallet was opened again on a new worklet.
    private var reopenCount = 0
    private var reopening: Task<Void, Error>?

    /// Opens the wallet on a new worklet, once for all the calls that found it gone: a second
    /// `initializeWDK` would register the wallets again under the calls that already run.
    private func reopenWallet(on wdk: WdkCore) async throws {
        if let reopening { return try await reopening.value }
        let task = Task { [encryptionKey, encryptedSeed, wdkConfig] in
            try await wdk.initializeWDK(encryptionKey: encryptionKey, encryptedSeed: encryptedSeed, config: wdkConfig)
        }
        reopening = task
        defer { reopening = nil }
        try await task.value
        reopenCount += 1
    }

    /// Whether a send that threw `error` can still have gone out: no answer came, so nobody
    /// knows what the worklet did with it.
    private static func mayHaveBeenSent(_ error: Error) -> Bool {
        switch error {
        case WDKError.timeout, WDKError.workletStopped, WDKError.invalidResponse: return true
        default: return false
        }
    }

    /// What to show for an error: its kind, from the name, the reason and the code that the
    /// core carries, not from its message text. The whole error goes to the console.
    private func describe(_ error: Error) -> String {
        switch error {
        case WDKError.worklet(let failure):
            // The Bitcoin wallet names its reason; the EVM wallet has the one of ethers in `code`.
            var reason = failure.reason
            if reason == nil, case .string(let code)? = failure.details["code"] { reason = code }
            return "\(failure.name): \(reason ?? failure.code.rawValue)"
        case WDKError.timeout:
            return "timed out"
        case WDKError.workletStopped(let stop):
            return "the worklet stopped" + (stop.code.map { " (\($0))" } ?? "")
        case WDKError.invalidResponse:
            return "unreadable answer"
        default:
            return error.localizedDescription
        }
    }

    private func showFailure(_ action: String, _ error: Error) {
        print("\(action) failed: \(error)")
        showToast("\(action) failed: \(describe(error))")
    }

    // MARK: - Helpers

    /// False once a delete has replaced the wallet that was on screen when `session` was read.
    /// Every async call checks this before it writes its result.
    private func isCurrent(_ session: Int) -> Bool {
        session == self.session
    }

    /// A signature and its verification are only valid for the message and network they were made with.
    private func clearSignature() {
        signResult = nil
        verifyResult = nil
    }

    private func clearWalletState() {
        session += 1
        feeQuoteTasks.forEach { $0.cancel() }
        feeQuoteTasks = []
        isRefreshingBalance = false
        isWdkInitialized = false
        encryptionKey = ""
        encryptedSeed = ""
        ethAddress = ""
        ethBalance = "0"
        btcAddress = ""
        btcBalance = "0"
        seedPhrase = []
        importWords = Array(repeating: "", count: 12)
        importError = false
        signResult = nil
        pendingTransactions.removeAll()
        quotedFeeEth = nil
        quotedFeeBtc = nil
    }

    func showToast(_ message: String, success: Bool = false) {
        toastMessage = message
        toastIsSuccess = success
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if self.toastMessage == message {
                self.toastMessage = nil
            }
        }
    }

    private func getOrCreateClient() -> WdkCore {
        if let existing = client { return existing }
        let wdk = WdkCore()
        client = wdk
        return wdk
    }

    var receiveAddress: String {
        receiveNetwork == .eth ? ethAddress : btcAddress
    }

    var receiveLabel: String {
        receiveNetwork == .eth ? "Your Ethereum Sepolia address" : "Your Bitcoin Testnet address"
    }

    var sendFee: String {
        if sendNetwork == .eth {
            guard let feeWei = quotedFeeEth, let wei = Decimal(string: feeWei) else {
                return "Estimating..."
            }
            let eth = wei / 1_000_000_000_000_000_000
            return "~\(NSDecimalNumber(decimal: eth)) ETH"
        } else {
            guard let feeSats = quotedFeeBtc, let sats = Decimal(string: feeSats) else {
                return "Estimating..."
            }
            let btc = sats / 100_000_000
            return "~\(NSDecimalNumber(decimal: btc)) BTC"
        }
    }

    var sendNetworkLabel: String {
        sendNetwork == .eth ? "Ethereum Sepolia" : "Bitcoin Testnet"
    }

    /// Whether the recipient field holds what can be an address of the selected network.
    var sendAddressHasValidFormat: Bool {
        RecipientAddress.hasValidFormat(sendAddress.trimmingCharacters(in: .whitespacesAndNewlines), on: sendNetwork)
    }

    var sendTokenLabel: String {
        sendNetwork == .eth ? "ETH" : "BTC"
    }

    var maxSendAmount: String {
        if sendNetwork == .eth {
            guard let balance = Decimal(string: ethBalance),
                  let feeStr = quotedFeeEth, let fee = Decimal(string: feeStr) else { return "0" }
            let feeWithMargin = fee * Decimal(string: "1.2")!
            let maxWei = balance - feeWithMargin
            if maxWei <= 0 { return "0" }
            let maxEth = maxWei / 1_000_000_000_000_000_000
            return "\(NSDecimalNumber(decimal: maxEth))"
        } else {
            guard let balance = Decimal(string: btcBalance),
                  let feeStr = quotedFeeBtc, let fee = Decimal(string: feeStr) else { return "0" }
            let feeWithMargin = fee * Decimal(string: "1.2")!
            let maxSats = balance - feeWithMargin
            if maxSats <= 0 { return "0" }
            let maxBtc = maxSats / 100_000_000
            return "\(NSDecimalNumber(decimal: maxBtc))"
        }
    }

    var formattedEthBalance: String {
        formatBalance(ethBalance, decimals: 18, symbol: "ETH")
    }

    var formattedBtcBalance: String {
        formatBalance(btcBalance, decimals: 8, symbol: "BTC")
    }

    /// Formats a balance given in the smallest unit with four decimals, rounded down so that it
    /// never shows more than is held.
    private func formatBalance(_ smallestUnit: String, decimals: Int, symbol: String) -> String {
        guard let amount = Decimal(string: smallestUnit) else { return "\(smallestUnit) \(symbol)" }
        let style = Decimal.FormatStyle.number
            .precision(.fractionLength(4))
            .rounded(rule: .towardZero)
            .grouping(.never)
            .locale(Locale(identifier: "en_US_POSIX"))
        return "\((amount / pow(10, decimals)).formatted(style)) \(symbol)"
    }
}

// MARK: - Root View

struct ContentView: View {
    /// A call still pending after this long is treated as stuck, and the overlay offers to cancel it.
    private static let stuckCallDelay: Duration = .seconds(10)

    @StateObject private var vm = WalletViewModel()
    @State private var showCancel = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            Group {
                switch vm.currentScreen {
                case .welcome:      WelcomeScreen(vm: vm)
                case .create:       CreateWalletScreen(vm: vm)
                case .importWallet: ImportWalletScreen(vm: vm)
                case .home:         HomeScreen(vm: vm)
                case .send:         SendScreen(vm: vm)
                case .receive:      ReceiveScreen(vm: vm)
                case .sign:         SignMessageScreen(vm: vm)
                }
            }

            // Loading overlay
            if vm.isLoading {
                Color.black.opacity(0.3).ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView()
                        .scaleEffect(1.5)
                        .tint(.white)
                    if !vm.statusText.isEmpty {
                        Text(vm.statusText)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    if showCancel {
                        Button("Cancel") { vm.cancelPendingCalls() }
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .padding(32)
                .background(.ultraThinMaterial)
                .cornerRadius(16)
                .task {
                    try? await Task.sleep(for: Self.stuckCallDelay)
                    showCancel = !Task.isCancelled
                }
                .onDisappear { showCancel = false }
            }

            // Toast overlay
            if let msg = vm.toastMessage {
                VStack {
                    Text(msg)
                        .font(.subheadline).fontWeight(.bold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(vm.toastIsSuccess ? Color.green : Color.accentColor)
                        )
                        .padding(.horizontal, 20)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    Spacer()
                }
                .padding(.top, 8)
                .animation(.easeOut(duration: 0.3), value: vm.toastMessage != nil)
            }

            // Keeps the seed phrase out of the App Switcher snapshot.
            if scenePhase != .active, vm.currentScreen == .create || vm.currentScreen == .importWallet {
                Color(.systemBackground).ignoresSafeArea()
            }
        }
    }
}

// MARK: - Reusable Components

struct ScreenHeader: View {
    let title: String
    let onBack: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Circle().stroke(Color(.separator), lineWidth: 1))
            }
            Text(title)
                .font(.system(size: 16, weight: .bold))
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}

struct NetworkPill: View {
    let label: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(icon)
                Text(label)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(isSelected ? Color.accentColor : Color(.separator), lineWidth: 1)
            )
            .foregroundColor(isSelected ? .accentColor : .secondary)
        }
    }
}

struct TestnetBadge: View {
    var body: some View {
        Text("Testnet")
            .font(.system(size: 11, weight: .bold))
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.orange.opacity(0.15))
            .foregroundColor(.orange)
            .cornerRadius(6)
    }
}

struct PrimaryButton: View {
    let title: String
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(RoundedRectangle(cornerRadius: 12).fill(disabled ? Color.gray : Color.accentColor))
        }
        .disabled(disabled)
    }
}

struct OutlineButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.accentColor)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.accentColor, lineWidth: 2)
                )
        }
    }
}

struct SeedWordCell: View {
    let index: Int
    let word: String

    var body: some View {
        HStack(spacing: 6) {
            Text("\(index)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(minWidth: 18, alignment: .leading)
            Text(word)
                .font(.system(size: 13, weight: .medium))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(.separator), lineWidth: 1)
        )
    }
}

struct SeedInputCell: View {
    let index: Int
    @Binding var word: String

    var body: some View {
        HStack(spacing: 6) {
            Text("\(index)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(minWidth: 18, alignment: .leading)
            TextField("word", text: $word)
                .font(.system(size: 13))
                .autocapitalization(.none)
                .disableAutocorrection(true)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(.separator), lineWidth: 1)
        )
    }
}

#Preview {
    ContentView()
}
