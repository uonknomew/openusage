import Foundation

/// What the user's flat subscriptions are worth at API prices: the Last 30 Days local-log spend per
/// provider (same numbers as the spend tiles) against one month of the plan's price, both in EUR at
/// today's European Central Bank rates.
struct SubscriptionValue: Equatable {
    struct Row: Equatable, Identifiable {
        let providerID: String
        let company: String
        let plan: String
        let apiEUR: Double
        let paidEUR: Double
        var id: String { providerID }
        var wastedEUR: Double { apiEUR - paidEUR }
    }

    let rows: [Row]
    var apiEUR: Double { rows.reduce(0) { $0 + $1.apiEUR } }
    var paidEUR: Double { rows.reduce(0) { $0 + $1.paidEUR } }
    var wastedEUR: Double { apiEUR - paidEUR }
    var multiple: Double { paidEUR > 0 ? apiEUR / paidEUR : 0 }

    /// One deadpan line picked by how lopsided the deal is.
    var quip: String {
        switch multiple {
        case ..<1: return "Honestly, they're the ones winning here."
        case ..<3: return "A fair trade. Mostly."
        case ..<10: return "Somewhere, a finance team is sweating."
        case ..<30: return "You are their least profitable customer."
        default: return "Investors are funding your hobby."
        }
    }

    static func build(total: TotalSpend, snapshots: [String: ProviderSnapshot], rates: FXRates) -> SubscriptionValue {
        let rows: [Row] = total.slices.compactMap { slice in
            let id = slice.provider.id
            guard let company = companyNames[id] else { return nil }
            let plan = snapshots[id]?.plan ?? ""
            let priceEUR = SubscriptionPrices.monthlyEUR(providerID: id, plan: plan)
            return Row(providerID: id, company: company, plan: plan,
                       apiEUR: slice.amountUSD * rates.usd, paidEUR: priceEUR * rates.eur)
        }
        return SubscriptionValue(rows: rows.sorted { $0.wastedEUR > $1.wastedEUR })
    }

    private static let companyNames = ["claude": "Anthropic", "codex": "OpenAI"]
}

/// Monthly plan prices in EUR including VAT. Claude Pro is from a billing receipt
/// (€18 + 21 % VAT); the rest are list prices. Override any of them with
/// `defaults write com.robinebers.openusage subscriptionEUR.<provider> <price>`.
enum SubscriptionPrices {
    static func monthlyEUR(providerID: String, plan: String) -> Double {
        if let custom = UserDefaults.standard.object(forKey: "subscriptionEUR.\(providerID)") as? Double { return custom }
        let p = plan.lowercased()
        switch providerID {
        case "claude":
            if p.contains("20x") { return 217.80 }
            if p.contains("max") { return 108.90 }
            return 21.78
        case "codex":
            if p.contains("pro") { return 229 }
            if p.contains("business") || p.contains("team") { return 30.25 }
            return 23
        default:
            return 0
        }
    }
}

/// EUR per 1 unit of each currency, from the European Central Bank's daily reference rates, cached for the day.
struct FXRates: Equatable, Codable {
    var usd: Double
    var eur: Double = 1
    var date: String
    /// EUR per 1 unit of every currency the ECB lists, for showing amounts in any of them.
    var all: [String: Double]? = nil

    static let fallback = FXRates(usd: 0.887, date: "")
    private static let cacheKey = "openusage.fxRates.v1"
    private static let url = URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml")!

    static var cached: FXRates {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let rates = try? JSONDecoder().decode(FXRates.self, from: data) else { return fallback }
        return rates
    }

    /// Today's rates, from cache when already fetched in the last 6 hours.
    static func current() async -> FXRates {
        let old = cached
        let fetchedAt = UserDefaults.standard.double(forKey: cacheKey + ".at")
        if !old.date.isEmpty, Date().timeIntervalSince1970 - fetchedAt < 6 * 3600 { return old }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8),
              let fresh = parse(text) else { return old }
        if let blob = try? JSONEncoder().encode(fresh) {
            UserDefaults.standard.set(blob, forKey: cacheKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: cacheKey + ".at")
        }
        return fresh
    }

    /// Parses `<Cube currency='USD' rate='1.1'/>` entries (units per 1 EUR).
    static func parse(_ text: String) -> FXRates? {
        var all: [String: Double] = ["EUR": 1]
        for match in text.matches(of: /currency=['"]([A-Z]{3})['"] rate=['"]([0-9.]+)['"]/) {
            if let perEUR = Double(match.2), perEUR > 0 { all[String(match.1)] = 1 / perEUR }
        }
        guard let usd = all["USD"] else { return nil }
        let date = text.firstMatch(of: /time=['"]([0-9-]+)['"]/).map { String($0.1) } ?? ""
        return FXRates(usd: usd, date: date, all: all)
    }
}


/// Shows a euro amount in the currency the user picked (Settings → Currency), converted at the ECB rate.
enum Money {
    static let key = "wasted.currency"
    /// Suggested from the Mac's own Region setting (no location access): its currency when the ECB lists it, else
    /// US dollars.
    static var defaultCode: String {
        let region = Locale.current.region.map { Locale(identifier: "und_" + $0.identifier) }
        let local = region?.currency?.identifier ?? Locale.current.currency?.identifier ?? "USD"
        return FXRates.cached.all?[local] != nil || ["USD", "EUR"].contains(local) ? local : "USD"
    }
    static var code: String { UserDefaults.standard.string(forKey: key) ?? defaultCode }
    /// Every currency on offer: everything in today's rates.
    static var choices: [String] { ([defaultCode] + (FXRates.cached.all?.keys.sorted() ?? ["EUR", "USD"])).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    static func format(eur amount: Double, rates: FXRates = .cached, code: String = Money.code) -> String {
        var value = amount
        var shown = code
        if code != "EUR" {
            if let r = rates.all?[code] ?? (code == "USD" ? rates.usd : nil), r > 0 { value = amount / r }
            else { shown = "EUR" }
        }
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = shown
        // Write a currency the way its home country does (the code's first two letters), else as the Mac does.
        let home = Locale.Language(identifier: "und-" + shown.prefix(2)).maximalIdentifier
        f.locale = shown == "EUR" || home.hasPrefix("und") ? Locale.current : Locale(identifier: home)
        f.maximumFractionDigits = abs(value) < 100 ? 2 : 0
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: value)) ?? "\(Int(value)) \(shown)"
    }
}
