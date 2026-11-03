import Foundation
import os

/// Prepaid API accounts whose balance the panel can show. Each is opt-in: it
/// appears once you save a key for it, or for OpenAI, sign in.
enum CreditProvider: String, CaseIterable, Identifiable, Sendable {
    case openAI, kimi, deepSeek, mistral

    var id: String { rawValue }

    var name: String {
        switch self {
        case .openAI: return "OpenAI (Codex)"
        case .kimi: return "Kimi"
        case .deepSeek: return "DeepSeek"
        case .mistral: return "Mistral"
        }
    }

    /// OpenAI and Mistral keys can't read the balance, so these sign in on the web instead.
    @MainActor var webBalance: WebBalance? {
        switch self {
        case .openAI: return .openAI
        case .mistral: return .mistral
        case .kimi, .deepSeek: return nil
        }
    }

    var usesWebSignIn: Bool { self == .openAI || self == .mistral }

    /// Set once a web sign-in has read a balance.
    var signedInDefaultsKey: String { "credits.\(rawValue).signedIn" }

    var keyPlaceholder: String {
        switch self {
        case .openAI, .mistral: return ""
        case .kimi: return "API key (platform.kimi.ai)"
        case .deepSeek: return "API key"
        }
    }

    var keychain: KeychainStore {
        KeychainStore(service: "com.domkits.claude-budget-rings", account: "api.\(rawValue)")
    }
}

/// One provider's latest numbers, already phrased for display.
struct CreditReading: Equatable, Sendable {
    /// The big number: the balance left.
    let headline: String
    let detail: String
    /// Balance gone (or nearly): shown in orange.
    let isLow: Bool
}

enum CreditFetchError: Error, Equatable, CustomStringConvertible {
    case rejectedKey, signedOut, timedOut, http(Int), unexpectedFormat

    var description: String {
        switch self {
        case .rejectedKey: return "Key rejected. Check it's still valid."
        case .signedOut: return "Signed out. Sign in again in Settings."
        case .timedOut: return "The billing page took too long to load. Try again later."
        case .http(let code): return "The service answered \(code). Try again later."
        case .unexpectedFormat: return "The service changed its response format."
        }
    }
}

enum CreditsAPI {
    static func fetch(_ provider: CreditProvider, key: String) async throws -> CreditReading {
        switch provider {
        case .deepSeek: return try await deepSeek(key)
        case .kimi: return try await kimi(key)
        case .openAI: return try openAI(creditGrants: await WebBalance.openAI.fetch())
        case .mistral: return try mistral(credits: await WebBalance.mistral.fetch())
        }
    }

    /// Parses a web balance response; the sign-in window and `--web-balance` use it.
    static func fetchParsed(_ provider: CreditProvider, data: Data) throws -> CreditReading {
        provider == .openAI ? try openAI(creditGrants: data) : try mistral(credits: data)
    }

    // GET https://api.deepseek.com/user/balance
    // {"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"110.00",
    //   "granted_balance":"10.00","topped_up_balance":"100.00"}]}
    private static func deepSeek(_ key: String) async throws -> CreditReading {
        struct Response: Decodable {
            struct Info: Decodable {
                let currency: String
                let total_balance: String
                let granted_balance: String
                let topped_up_balance: String
            }
            let is_available: Bool
            let balance_infos: [Info]
        }
        let r: Response = try await get("https://api.deepseek.com/user/balance", key: key)
        guard let info = r.balance_infos.first(where: { $0.currency == "USD" }) ?? r.balance_infos.first,
              let total = Double(info.total_balance)
        else { throw CreditFetchError.unexpectedFormat }
        let granted = Double(info.granted_balance) ?? 0
        let topped = Double(info.topped_up_balance) ?? 0
        return CreditReading(
            headline: money(total, info.currency),
            detail: "\(money(topped, info.currency)) topped up · \(money(granted, info.currency)) granted",
            isLow: !r.is_available || total < 1)
    }

    // GET https://api.moonshot.ai/v1/users/me/balance
    // {"code":0,"data":{"available_balance":49.58,"voucher_balance":46.58,"cash_balance":3.0},"status":true}
    private static func kimi(_ key: String) async throws -> CreditReading {
        struct Response: Decodable {
            struct Balance: Decodable {
                let available_balance: Double
                let voucher_balance: Double
                let cash_balance: Double
            }
            let code: Int
            let data: Balance?
        }
        let r: Response = try await get("https://api.moonshot.ai/v1/users/me/balance", key: key)
        guard r.code == 0, let b = r.data else { throw CreditFetchError.unexpectedFormat }
        return CreditReading(
            headline: money(b.available_balance, "USD"),
            detail: "\(money(b.cash_balance, "USD")) cash · \(money(b.voucher_balance, "USD")) voucher",
            isLow: b.available_balance < 1)
    }

    // The billing page's own request, read through the web session (see WebBalanceSource.openAI):
    // GET https://api.openai.com/v1/dashboard/billing/credit_grants
    // {"object":"credit_summary","total_granted":50,"total_used":33.77,"total_available":16.23,
    //  "total_paid_available":16.23,"grants":{"object":"list","data":[{"grant_amount":20,
    //  "used_amount":3.77,"effective_at":1791590400,"expires_at":1825027200,…}]}}
    static func openAI(creditGrants data: Data) throws -> CreditReading {
        struct Response: Decodable {
            struct Grants: Decodable {
                struct Grant: Decodable {
                    let grant_amount: Double
                    let used_amount: Double
                    let expires_at: Double?
                }
                let data: [Grant]
            }
            let total_granted: Double
            let total_used: Double
            let total_available: Double
            let grants: Grants?
        }
        let r: Response
        do { r = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw CreditFetchError.unexpectedFormat }
        var detail = "\(money(r.total_used, "USD")) used of \(money(r.total_granted, "USD")) bought or granted"
        // The next grant to expire with money left on it.
        let expiring = r.grants?.data
            .filter { $0.grant_amount - $0.used_amount > 0.005 }
            .compactMap(\.expires_at).min()
        if let expiring {
            let date = Date(timeIntervalSince1970: expiring).formatted(date: .abbreviated, time: .omitted)
            detail += " · next credits expire \(date)"
        }
        return CreditReading(headline: money(r.total_available, "USD"), detail: detail,
                             isLow: r.total_available < 1)
    }

    // The admin console's own request, read through the web session (see WebBalanceSource.mistral):
    // GET https://admin.mistral.ai/api/billing/credits
    // {"wallet_amount":10.0,"credit_notes_amount":0.0,"ongoing_usage_balance":0.0,"currency":"EUR",...}
    // Usage this period isn't taken from the wallet until it's billed, so subtract it.
    static func mistral(credits data: Data) throws -> CreditReading {
        struct Response: Decodable {
            let wallet_amount: Double
            let credit_notes_amount: Double?
            let ongoing_usage_balance: Double?
            let currency: String?
        }
        let r: Response
        do { r = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw CreditFetchError.unexpectedFormat }
        let currency = r.currency ?? "EUR"
        let credit = r.wallet_amount + (r.credit_notes_amount ?? 0)
        let used = r.ongoing_usage_balance ?? 0
        let remaining = credit - used
        return CreditReading(headline: money(remaining, currency),
                             detail: "\(money(used, currency)) used this period of \(money(credit, currency)) in credit",
                             isLow: remaining < 1)
    }

    private static func get<T: Decodable>(_ url: String, key: String) async throws -> T {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw CreditFetchError.rejectedKey }
        guard status == 200 else { throw CreditFetchError.http(status) }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw CreditFetchError.unexpectedFormat }
    }

    static func money(_ value: Double, _ currency: String) -> String {
        value.formatted(.currency(code: currency.uppercased()).precision(.fractionLength(2)))
    }
}

/// Keeps every configured provider's reading fresh: on launch, when the panel
/// opens (at most every 5 min), and every 30 min.
@MainActor
final class CreditsController: ObservableObject {
    enum State: Equatable {
        case loading
        case loaded(CreditReading, Date)
        case failed(String)
    }

    @Published private(set) var configured: [CreditProvider] = []
    @Published private(set) var states: [CreditProvider: State] = [:]

    private var lastRefresh = Date.distantPast
    private var timer: Timer?
    private let log = Logger(subsystem: "com.domkits.claude-budget-rings", category: "credits")

    init() {
        // Earlier versions read OpenAI spend with an admin key; the balance doesn't need it.
        CreditProvider.openAI.keychain.delete()
        configured = CreditProvider.allCases.filter(isConfigured)
    }

    private func isConfigured(_ provider: CreditProvider) -> Bool {
        provider.usesWebSignIn
            ? UserDefaults.standard.bool(forKey: provider.signedInDefaultsKey)
            : provider.keychain.loadString() != nil
    }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func panelOpened() {
        if Date().timeIntervalSince(lastRefresh) > 5 * 60 { refresh() }
    }

    func save(key: String, for provider: CreditProvider) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        do {
            try provider.keychain.saveString(key)
            didConfigure(provider)
            refresh(only: provider)
        } catch {
            states[provider] = .failed("Couldn't save the key: \(error)")
        }
    }

    /// Opens the provider's web sign-in; the row appears once a balance loads.
    func signIn(_ provider: CreditProvider) {
        provider.webBalance?.signIn { [weak self] data in
            guard let self else { return }
            UserDefaults.standard.set(true, forKey: provider.signedInDefaultsKey)
            didConfigure(provider)
            do {
                states[provider] = .loaded(try CreditsAPI.fetchParsed(provider, data: data), Date())
            } catch {
                states[provider] = .failed((error as? CreditFetchError)?.description ?? "Couldn't read the balance.")
            }
        }
    }

    func remove(_ provider: CreditProvider) {
        if provider.usesWebSignIn {
            UserDefaults.standard.removeObject(forKey: provider.signedInDefaultsKey)
            Task { await provider.webBalance?.signOut() }
        } else {
            provider.keychain.delete()
        }
        configured.removeAll { $0 == provider }
        states[provider] = nil
    }

    private func didConfigure(_ provider: CreditProvider) {
        if !configured.contains(provider) {
            configured = CreditProvider.allCases.filter { $0 == provider || configured.contains($0) }
        }
    }

    func refresh(only provider: CreditProvider? = nil) {
        if provider == nil { lastRefresh = Date() }
        for p in configured where provider == nil || p == provider {
            guard let key = p.usesWebSignIn ? "" : p.keychain.loadString() else { continue }
            if case .loaded = states[p] {} else { states[p] = .loading }
            Task {
                do {
                    let reading = try await CreditsAPI.fetch(p, key: key)
                    states[p] = .loaded(reading, Date())
                } catch {
                    log.error("\(p.rawValue, privacy: .public) credits failed: \(String(describing: error), privacy: .public)")
                    let message = (error as? CreditFetchError)?.description ?? "Couldn't reach \(p.name)."
                    // A slow or dropped refresh keeps the last balance; only signing out clears it.
                    if case .loaded = states[p], (error as? CreditFetchError) != .signedOut {
                        log.info("\(p.rawValue, privacy: .public) keeping the last balance")
                    } else {
                        states[p] = .failed(message)
                    }
                }
            }
        }
    }
}
