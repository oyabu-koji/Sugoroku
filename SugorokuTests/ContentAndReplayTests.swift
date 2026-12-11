import Foundation
import Testing
@testable import Sugoroku

@Suite struct ContentAndReplayTests {
    typealias Object = [String: Any]

    private func modifiedMap(_ edit: (inout Object, inout [Object]) -> Void) throws -> MapDefinition {
        var map = try #require(JSONSerialization.jsonObject(with: RuleFixtures.mapData()) as? Object)
        var nodes = try #require(map["nodes"] as? [Object])
        edit(&map, &nodes)
        map["nodes"] = nodes
        return try JSONDecoder().decode(MapDefinition.self, from: JSONSerialization.data(withJSONObject: map))
    }

    @Test func distancesAndLargestRemainders() throws {
        var rng = SeededDice(seed: 9)
        let balance = try RuleFixtures.balance()
        let map = try RuleFixtures.map()
        let board = try GameBoard(map, balance: balance)
        let placement = try board.makePlacement(using: &rng)
        #expect(board.distance["p0"] == 16 && board.distance["p13"] == 3 && board.distance["detour1"] == 6)
        #expect(board.airLimit == 4 && placement["p10"] == .landmark && placement["p4"] == .airport)
        #expect(placement["p13"] == nil && placement["p16"] == nil)
        let slots = map.nodes.filter { $0.role == .random }
        #expect(slots.allSatisfy { placement[$0.id] != nil })
        for (kind, weight) in zip(Space.randomKinds, balance.placement) {
            let ideal = Double(slots.count * weight) / 10000
            let actual = slots.filter { placement[$0.id] == kind }.count
            #expect(actual == Int(floor(ideal)) || actual == Int(ceil(ideal)))
        }
        #expect(balance.rarity == [7000, 2500, 500])
        #expect(balance.itemTiers.map(Set.init) == [
            Set([.doubleDice, .reroll, .insurance, .charm]),
            Set([.tripleDice, .selectDice, .train, .slow, .pass]), Set([.flight, .swap, .taxi])
        ])
        #expect(balance.happening == [2000,1500,1000,500,2500,1250,1250])
    }

    @Test(arguments: Array(0..<10))
    func rejectInvalidGraph(problem: Int) throws {
        let map = try modifiedMap { map, nodes in
            switch problem {
            case 0: map["schemaVersion"] = 99
            case 1: nodes[2]["id"] = "p1"
            case 2: nodes[2]["next"] = ["missing"]
            case 3: nodes[4]["previous"] = "p1"
            case 4: nodes[4]["next"] = ["p2"]
            case 5: nodes[2]["next"] = []
            case 6: nodes[13]["role"] = "airport"
            case 7: nodes[8]["role"] = "random"; nodes[6]["role"] = "random"
            case 8: nodes[10]["landmarkID"] = ""
            default: map["treasureZones"] = [["nodes": ["p4"], "minimum": 1]]
            }
        }
        var rng = SeededDice(seed: 1)
        #expect(throws: GameError.self) { try GameBoard(map, balance: RuleFixtures.balance()).makePlacement(using: &rng) }
    }

    @Test func unsupportedModeAndRegionAreRejected() {
        for field in ["mode", "regionID"] {
            #expect(throws: DecodingError.self) {
                try modifiedMap { map, _ in map[field] = "unknown" }
            }
        }
    }

    @Test func incompatibleFallbackAndImpossiblePlacement() throws {
        let map = try modifiedMap { map, nodes in
            for i in nodes.indices where nodes[i]["role"] as? String == "random" {
                nodes[i]["allowed"] = ["treasure"]
            }
            map["fallback"] = ["p1": "treasure", "p4": "treasure"]
        }
        var rng = SeededDice(seed: 5)
        #expect(throws: GameError.noPlacement) { try GameBoard(map, balance: RuleFixtures.balance()).makePlacement(using: &rng) }
    }

    @Test func validConstraintsAndZone() throws {
        let map = try modifiedMap { map, nodes in
            nodes[1]["allowed"] = ["normal","treasure"]
            map["treasureZones"] = [["nodes": ["detour1","detour2","detour3","detour4"], "minimum": 1]]
        }
        for seed in 1...32 {
            var rng = SeededDice(seed: UInt64(seed))
            let placement = try GameBoard(map, balance: RuleFixtures.balance()).makePlacement(using: &rng)
            #expect([Space.normal,.treasure].contains(placement["p1"]!))
            #expect((1...4).contains { placement["detour" + String($0)] == .treasure })
        }
    }

    @Test(arguments: Array(0..<6))
    func invalidBalance(problem: Int) throws {
        let base = try RuleFixtures.balance()
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? Object)
        switch problem {
        case 0: json["flightRatio"] = 0
        case 1: json["flightRatio"] = 0.26
        case 2: json["placement"] = [10000]
        case 3: json["rarity"] = [10001,-1,0]
        case 4: json["trainSteps"] = 0
        default: json["itemTiers"] = [["flight_ticket"], [], []]
        }
        let balance = try JSONDecoder().decode(Balance.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(throws: GameError.self) { try balance.validate() }
    }

    // Same engine and command boundary used by future host sessions. No product CPU.
    private func replay(seed: UInt64, count: Int) throws -> [GameState] {
        var rng = SeededDice(seed: seed)
        let engine = try GameEngine(map: RuleFixtures.map(), balance: RuleFixtures.balance())
        var state = try engine.start(players: (0..<count).map(String.init), using: &rng)
        var states = [state]
        while state.result == nil && states.count < 4000 {
            let action: PlayerAction
            switch state.phase {
            case .choosing, .roll: action = .roll
            case .branch: action = .chooseBranch(engine.board.nodes[state.current.node]!.next.randomElement(using: &rng)!)
            case .reroll: action = .keepRoll
            case .discard(let award): action = .discard(award.id)
            case .moving, .endTurn:
                try engine.advance(&state, using: &rng)
                states.append(state)
                continue
            case .finished: throw GameError.invalidCommand
            }
            try engine.apply(action, from: state.current.id, to: &state, using: &rng)
            states.append(state)
        }
        #expect(state.phase == .finished && state.result != nil)
        #expect(states.allSatisfy { snapshot in
            snapshot.stopEventCount <= 2 && snapshot.airTravelUsed <= engine.board.airLimit &&
                snapshot.players.allSatisfy { $0.inventory.count <= 3 }
        })
        return states
    }

    @Test(arguments: [2,3,4])
    func deterministicCompleteMatch(count: Int) throws {
        for seed in UInt64(0)..<32 {
            let a = try replay(seed: seed, count: count)
            let b = try replay(seed: seed, count: count)
            #expect(a == b)
        }
    }
}

extension ContentAndReplayTests {
    @Test func newMatchRebuildsDynamicStateAndPlacement() throws {
        let engine = try GameEngine(map: RuleFixtures.map(), balance: RuleFixtures.balance())
        var rng = SeededDice(seed: 15)
        var previous = try engine.start(players: ["a","b"], using: &rng)
        let original = previous.placement
        engine.cancel(&previous)
        let next = try engine.start(players: ["a","b"], using: &rng)
        #expect(next.placement != original && previous.placement == original)
        #expect(next.result == nil && next.phase == .choosing && next.turn == 1)
        #expect(next.stopEventCount == 0 && next.airTravelUsed == 0 && next.players.allSatisfy { $0.inventory.isEmpty })
    }

    @Test(arguments: [30,60,120])
    func flightBoundaryUsesGraphLength(length: Int) throws {
        // Six fixed nodes (start/goal and four airports), all other nodes are random slots.
        let map = try modifiedMap { map, nodes in
            let airportNodes: Set<Int> = length == 60 ? [10, 15, 16, 20] : [1,2,3,4]
            nodes = (0...length).map { index in
                var node: Object = ["id": String(index), "x": index, "y": 0,
                                    "next": index == length ? [] : [String(index + 1)],
                                    "role": index == 0 ? "start" : index == length ? "goal" :
                                        airportNodes.contains(index) ? "airport" : "random"]
                if index > 0 { node["previous"] = String(index - 1) }
                return node
            }
            map["referenceLength"] = length
        }
        let engine = try GameEngine(map: map, balance: RuleFixtures.balance())
        #expect(engine.board.airLimit == [30:7, 60:15, 120:30][length])
        guard length == 60 else { return }
        for seed in UInt64(0)..<24 {
            var rng = SeededDice(seed: seed)
            var state = try engine.start(players: ["a","b"], using: &rng)
            state.players[0].node = "10"
            state.airTravelUsed = 10
            state.phase = .moving(remaining: 0)
            try engine.advance(&state, using: &rng)
            #expect(state.current.node == "15" && state.airTravelUsed == 15)
            try engine.advance(&state, using: &rng)
            #expect(state.phase == .endTurn && state.stopEventCount == 2)
        }
    }

    @Test func exactPercentAllocationAndFallbackValidation() throws {
        let map = try modifiedMap { _, nodes in
            nodes = (0...103).map { i in
                var node: Object = ["id": String(i), "x": i, "y": 0,
                                    "next": i == 103 ? [] : [String(i + 1)],
                                    "role": i == 0 ? "start" : i == 103 ? "goal" :
                                        (i == 1 || i == 2) ? "airport" : "random"]
                if i > 0 { node["previous"] = String(i - 1) }
                return node
            }
        }
        let balance = try RuleFixtures.balance()
        var rng = SeededDice(seed: 6)
        let board = try GameBoard(map, balance: balance)
        let allocation = try board.makePlacement(using: &rng)
        for (kind, weight) in zip(Space.randomKinds, balance.placement) {
            #expect(allocation.values.filter { $0 == kind }.count == weight / 100)
        }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(map)) as? Object)
        var nodes = try #require(json["nodes"] as? [Object])
        let fixed = allocation.filter { $0.value != .airport }
        for i in nodes.indices where fixed[String(i)] != nil {
            nodes[i]["allowed"] = [fixed[String(i)]!.rawValue]
        }
        json["nodes"] = nodes
        json["fallback"] = fixed.mapValues(\.rawValue)
        let constrained = try JSONDecoder().decode(MapDefinition.self, from: JSONSerialization.data(withJSONObject: json))
        let constrainedBoard = try GameBoard(constrained, balance: balance)
        #expect(try constrainedBoard.makePlacement(using: &rng) == allocation)
    }

    @Test func rewardSamplingIndependentOfRankAndIncludesAllTiers() throws {
        let engine = try RuleFixtures.engine(space: .treasure)
        var observed = Set<ItemKind>()
        for seed in UInt64(0)..<256 {
            var rng = SeededDice(seed: seed)
            var leading = try engine.start(players: ["a","b"], using: &rng)
            leading.players[0].node = "p1"
            leading.phase = .moving(remaining: 0)
            var trailing = leading, otherRNG = rng
            trailing.players[1].node = "p5"
            try engine.advance(&leading, using: &rng)
            try engine.advance(&trailing, using: &otherRNG)
            #expect(leading.current.inventory == trailing.current.inventory)
            observed.insert(try #require(leading.current.inventory.first?.kind))
        }
        #expect(observed == Set(ItemKind.allCases))
    }
}

extension ContentAndReplayTests {
    @Test func weightedIntervalsMatchAllTenThousandTickets() throws {
        let balance = try RuleFixtures.balance()
        for weights in [balance.rarity, balance.lucky, balance.trouble, balance.happening] {
            var frequencies = Array(repeating: 0, count: weights.count)
            for ticket in 0..<10000 { frequencies[balance.index(for: ticket, in: weights)] += 1 }
            #expect(frequencies == weights)
        }
    }
}
