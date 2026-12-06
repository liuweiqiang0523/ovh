import Foundation

func testStockFixtures() throws {
    let json = #"{"servers":[{"planCode":"fixture-a","name":"Éco 1","cpu":"Fixture CPU","datacenters":[{"datacenter":"gra","dcName":"Gravelines","availability":"1H-high"},{"datacenter":"rbx","availability":"comingSoon"},{"datacenter":"sbg","availability":"24H-low"},{"datacenter":"bhs","availability":"unknown"},{"datacenter":"lon","availability":"unavailable"},{"datacenter":"fra","availability":"future"}]},{"planCode":"fixture-b","name":"","datacenters":[],"stockStale":true}]}"#
    let catalog = try JSONDecoder().decode(Catalog.self, from: Data(json.utf8))
    expect(catalog.filtered(by: "  eco gra ").map(\.id) == ["fixture-a"], "stock search ignores accents, case and surround whitespace across fields")
    expect(catalog.filtered(by: "fixture cpu").count == 1, "stock search covers hardware")
    expect(catalog.filtered(by: "FIXTURE-B").first?.title == "fixture-b", "plan code search and title fallback")
    expect(catalog.filtered(by: "no match").isEmpty && catalog.filtered(by: " ").count == 2, "no matches and blank query")
    expect(catalog.servers.first?.availableSiteCount == 2, "only the documented delivery windows count as available")
    expect(catalog.servers.last?.availableSiteCount == 0, "missing site evidence is never available")
    print("Stock search and availability fixtures passed")
}
