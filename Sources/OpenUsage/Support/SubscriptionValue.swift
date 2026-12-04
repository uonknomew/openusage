import Foundation

/// What the user's flat subscriptions are worth at API prices: the Last 30 Days local-log spend per
/// provider (same numbers as the spend tiles) against one month of the plan's price, both in CZK at
/// today's Czech National Bank rates.
struct SubscriptionValue: Equatable {
    struct Row: Equatable, Identifiable {
        let providerID: String
        let company: String
        let plan: String
        let apiCZK: Double
        let paidCZK: Double
        var id: String { providerID }
        var wastedCZK: Double { apiCZK - paidCZK }
    }

    let rows: [Row]
    var apiCZK: Double { rows.reduce(0) { $0 + $1.apiCZK } }
    var paidCZK: Double { rows.reduce(0) { $0 + $1.paidCZK } }
    var wastedCZK: Double { apiCZK - paidCZK }
    var multiple: Double { paidCZK > 0 ? apiCZK / paidCZK : 0 }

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

    static func build(total: TotalSpend, snapshots: [String: ProviderSnapshot], rates: CZKRates) -> SubscriptionValue {
        let rows: [Row] = total.slices.compactMap { slice in
            let id = slice.provider.id
            guard let company = companyNames[id] else { return nil }
            let plan = snapshots[id]?.plan ?? ""
            let priceEUR = SubscriptionPrices.monthlyEUR(providerID: id, plan: plan)
            return Row(providerID: id, company: company, plan: plan,
                       apiCZK: slice.amountUSD * rates.usd, paidCZK: priceEUR * rates.eur)
        }
        return SubscriptionValue(rows: rows.sorted { $0.wastedCZK > $1.wastedCZK })
    }

    private static let companyNames = ["claude": "Anthropic", "codex": "OpenAI"]
}

/// Monthly plan prices in EUR including Czech VAT. Claude Pro is from the user's own receipt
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

/// CZK per 1 USD / 1 EUR from the Czech National Bank's daily fixing, cached for the day.
struct CZKRates: Equatable, Codable {
    var usd: Double
    var eur: Double
    var date: String
    /// CZK per 1 unit of every currency the ČNB fixes (USD, EUR, GBP, PLN, JPY…), for showing amounts in any of them.
    var all: [String: Double]? = nil

    static let fallback = CZKRates(usd: 21.57, eur: 24.31, date: "")
    private static let cacheKey = "openusage.czkRates.v2"
    private static let url = URL(string: "https://www.cnb.cz/cs/financni-trhy/devizovy-trh/kurzy-devizoveho-trhu/kurzy-devizoveho-trhu/denni_kurz.txt")!

    static var cached: CZKRates {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let rates = try? JSONDecoder().decode(CZKRates.self, from: data) else { return fallback }
        return rates
    }

    /// Today's rates, from cache when already fetched in the last 6 hours.
    static func current() async -> CZKRates {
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

    /// Parses lines like `USA|dolar|1|USD|21,570` (amount column handles e.g. 100 JPY).
    static func parse(_ text: String) -> CZKRates? {
        let lines = text.split(separator: "\n")
        func rate(_ code: String) -> Double? {
            for line in lines {
                let cols = line.split(separator: "|")
                guard cols.count == 5, cols[3] == code,
                      let amount = Double(cols[2]),
                      let value = Double(cols[4].replacingOccurrences(of: ",", with: ".")
                          .trimmingCharacters(in: .whitespacesAndNewlines)), amount > 0 else { continue }
                return value / amount
            }
            return nil
        }
        guard let usd = rate("USD"), let eur = rate("EUR") else { return nil }
        let date = lines.first.map { String($0.split(separator: " ").first ?? "") } ?? ""
        var all: [String: Double] = [:]
        for line in lines {
            let cols = line.split(separator: "|")
            if cols.count == 5, cols[3].count == 3, let r = rate(String(cols[3])) { all[String(cols[3])] = r }
        }
        return CZKRates(usd: usd, eur: eur, date: date, all: all)
    }
}


/// Shows a CZK amount in the currency the user picked (Settings → Currency), converted at the ČNB fixing.
enum Money {
    static let key = "wasted.currency"
    /// Suggested from the Mac's own Region setting (no location access): its currency when the ČNB fixes it, else
    /// US dollars.
    static var defaultCode: String {
        let region = Locale.current.region.map { Locale(identifier: "und_" + $0.identifier) }
        let local = region?.currency?.identifier ?? Locale.current.currency?.identifier ?? "USD"
        return local == "CZK" || CZKRates.cached.all?[local] != nil || ["USD", "EUR"].contains(local) ? local : "USD"
    }
    static var code: String { UserDefaults.standard.string(forKey: key) ?? defaultCode }
    /// Every currency on offer: koruna plus everything in today's fixing.
    static var choices: [String] { ([defaultCode, "CZK"] + (CZKRates.cached.all?.keys.sorted() ?? ["EUR", "USD"])).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    static func format(czk amount: Double, rates: CZKRates = .cached, code: String = Money.code) -> String {
        var value = amount
        var shown = code
        if code != "CZK" {
            if let r = rates.all?[code] ?? (code == "USD" ? rates.usd : code == "EUR" ? rates.eur : nil), r > 0 { value = amount / r }
            else { shown = "CZK" }
        }
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = shown
        f.locale = shown == "CZK" ? Locale(identifier: "cs_CZ") : Locale.current
        f.maximumFractionDigits = abs(value) < 100 ? 2 : 0
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: value)) ?? "\(Int(value)) \(shown)"
    }
}
