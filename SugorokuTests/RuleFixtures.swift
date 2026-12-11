import Foundation
import Testing
@testable import Sugoroku

nonisolated struct SeededDice: RandomNumberGenerator {
    var seed: UInt64
    mutating func next() -> UInt64 {
        seed &+= 0x9e3779b97f4a7c15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }
}

private final class FixtureBundle {}

nonisolated struct RuleFixtures {
    static func mapData() throws -> Data {
        let url = try #require(Bundle(for: FixtureBundle.self).url(forResource: "phase1-map", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func map() throws -> MapDefinition {
        try JSONDecoder().decode(MapDefinition.self, from: mapData())
    }

    static func balance() throws -> Balance {
        let url = try #require(Bundle.main.url(forResource: "balance", withExtension: "json"))
        return try Balance.load(from: url)
    }

    static func engine(space: Space = .normal, prizeTier: Int? = nil,
                       selectedEffect: Int? = nil) throws -> GameEngine {
        let base = try balance()
        let weights = Space.randomKinds.map { $0 == space ? 10000 : 0 }
        let effects = (0..<7).map { $0 == selectedEffect ? 10000 : 0 }
        let rules = Balance(schemaVersion: 1, placement: weights, itemTiers: base.itemTiers,
                            rarity: prizeTier.map { tier in (0..<3).map { $0 == tier ? 10000 : 0 } } ?? base.rarity,
                            lucky: space == .lucky && selectedEffect != nil ? effects : base.lucky,
                            trouble: space == .trouble && selectedEffect != nil ? effects : base.trouble,
                            happening: space == .happening && selectedEffect != nil ? effects : base.happening,
                            trainSteps: base.trainSteps, expressSteps: base.expressSteps,
                            retreatSteps: base.retreatSteps, flightRatio: base.flightRatio)
        return try GameEngine(map: map(), balance: rules)
    }
}

nonisolated struct Scenario {
    let engine: GameEngine
    var state: GameState
    var rng: SeededDice

    init(space: Space = .normal, selectedEffect: Int? = nil, seed: UInt64 = 1) throws {
        engine = try RuleFixtures.engine(space: space, selectedEffect: selectedEffect)
        var random = SeededDice(seed: seed)
        state = try engine.start(players: ["A", "B", "C", "D"], using: &random)
        rng = random
    }

    mutating func give(_ items: [ItemKind], to index: Int = 0) {
        for kind in items {
            state.players[index].inventory.append(HeldItem(id: state.nextItemID, kind: kind))
            state.nextItemID += 1
        }
    }

    mutating func act(_ action: PlayerAction) throws {
        try engine.apply(action, from: state.current.id, to: &state, using: &rng)
    }

    mutating func advance() throws { try engine.advance(&state, using: &rng) }

    mutating func land(at node: String, count: Int = 0) throws {
        state.players[state.active].node = node
        state.stopEventCount = count
        state.phase = .moving(remaining: 0)
        try advance()
    }
}
