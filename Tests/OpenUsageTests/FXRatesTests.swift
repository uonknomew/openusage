import Testing
@testable import OpenUsage

@Suite("Exchange rates")
struct FXRatesTests {
    @Test func parsesECBFeed() {
        let xml = "<Cube time='2026-12-04'><Cube currency='USD' rate='1.25'/><Cube currency='GBP' rate='0.8'/></Cube>"
        let rates = FXRates.parse(xml)
        #expect(rates?.usd == 0.8)
        #expect(rates?.all?["GBP"] == 1.25)
        #expect(rates?.date == "2026-12-04")
        #expect(FXRates.parse("<html/>") == nil)
    }
}
