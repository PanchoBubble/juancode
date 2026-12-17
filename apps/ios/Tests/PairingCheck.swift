import Foundation

// Run with: swiftc ../native/Sources/JuancodeWire/PairLink.swift Juancode/Connection/Pairing.swift Tests/PairingCheck.swift -o /tmp/pairing-check && /tmp/pairing-check
@main
struct PairingCheck {
    static func main() throws {
        let first = Pairing(url: URL(string: "juancode://pair?server=https://first.ts.net&token=one")!)!
        let second = Pairing(url: URL(string: "juancode://pair?server=https://second.ts.net&token=two")!)!
        let legacy = try JSONEncoder().encode(first)
        assert(tryDecode(legacy) == [first], "Preserve legacy credentials")
        let saved = PairingStore.selecting(second, in: [first])
        assert(saved == [second, first], "Adding a Mac preserves the previous Mac")
        assert(PairingStore.selecting(first, in: saved) == [first, second])
        var rotated = first
        rotated.token = "replacement"
        assert(PairingStore.selecting(rotated, in: saved) == [rotated, second])
        let roundTrip = try JSONEncoder().encode(saved)
        assert(tryDecode(roundTrip) == saved)
        do {
            _ = try PairingStore.decode(Data("broken".utf8))
            assertionFailure("Corrupt credentials must not become an empty list")
        } catch {}
        print("Pairing checks passed")
    }

    static func tryDecode(_ data: Data) -> [Pairing]? { try? PairingStore.decode(data) }
}
