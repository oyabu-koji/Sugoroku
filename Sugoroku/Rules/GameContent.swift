import Foundation

nonisolated enum ItemKind: String, Codable, CaseIterable {
    case doubleDice = "double_dice", tripleDice = "triple_dice", selectDice = "select_dice"
    case train = "train_ticket", flight = "flight_ticket", swap = "swap_ticket", taxi = "catchup_taxi"
    case reroll = "reroll_ticket", slow = "slow_ticket", insurance = "travel_insurance"
    case pass = "security_pass", charm = "lucky_charm"
}

nonisolated enum Space: String, Codable, CaseIterable {
    case normal, treasure, express, airport, extraRoll = "extra_roll", landmark
    case badWeather = "bad_weather", skipTurn = "skip_turn", loseItem = "lose_item"
    case lucky, trouble, happening, swap

    static let randomKinds: [Self] = [.normal, .treasure, .express, .extraRoll, .lucky, .swap,
                                      .badWeather, .skipTurn, .loseItem, .trouble, .happening]
}

nonisolated enum GameError: Error, Equatable {
    case invalidContent(String)
    case noPlacement
    case invalidPlayers
    case invalidCommand
}

nonisolated struct Balance: Codable {
    let schemaVersion: Int
    let placement: [Int] // Space.randomKinds order
    let itemTiers: [[ItemKind]]
    let rarity: [Int] // common, rare, ultra rare
    // Award, express, extra roll, swap, retreat, skip, loss. All weights are basis points.
    let lucky: [Int]
    let trouble: [Int]
    let happening: [Int]
    let trainSteps: Int
    let expressSteps: Int
    let retreatSteps: Int
    let flightRatio: Double

    func validate() throws {
        let tables = [(placement, 11), (rarity, 3), (lucky, 7), (trouble, 7), (happening, 7)]
        guard schemaVersion == 1, itemTiers.count == 3, itemTiers.allSatisfy({ !$0.isEmpty }),
              itemTiers.flatMap({ $0 }).count == ItemKind.allCases.count,
              Set(itemTiers.flatMap { $0 }) == Set(ItemKind.allCases), tables.allSatisfy({ weights, count in
            weights.count == count && weights.allSatisfy { (0...10000).contains($0) }
                && weights.reduce(0, +) == 10000
        }), lucky.suffix(3).allSatisfy({ $0 == 0 }), trouble.prefix(4).allSatisfy({ $0 == 0 }),
            trainSteps > 0, expressSteps > 0, retreatSteps > 0,
            flightRatio > 0, flightRatio <= 0.25 else { throw GameError.invalidContent("balance") }
    }

    static func load(from url: URL) throws -> Self {
        let balance = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try balance.validate()
        return balance
    }

    func draw(_ weights: [Int], using rng: inout some RandomNumberGenerator) -> Int {
        let ticket = Int.random(in: 0..<10000, using: &rng)
        return index(for: ticket, in: weights)
    }

    // Validated distributions partition the 10,000 possible tickets into half-open intervals.
    func index(for ticket: Int, in weights: [Int]) -> Int {
        var ticket = ticket
        for (index, weight) in weights.enumerated() {
            if ticket < weight { return index }
            ticket -= weight
        }
        preconditionFailure("Validated distribution")
    }
}

nonisolated struct MapDefinition: Codable {
    enum Region: String, Codable { case japan, southeastAsia = "southeast_asia", europe }
    enum Mode: String, Codable { case short, standard, long }
    enum Role: String, Codable { case start, goal, branch, merge, airport, landmark, random }
    struct Node: Codable {
        let id: String
        let x: Double
        let y: Double
        let role: Role
        let next: [String]
        let previous: String?
        let allowed: [Space]?
        let landmarkID: String?
        let cityID: String?
    }

    struct TreasureZone: Codable {
        let nodes: [String]
        let minimum: Int
    }

    let schemaVersion: Int
    let mapID: String
    let regionID: Region
    let mode: Mode
    let targetLength: Int?
    let referenceLength: Int? // Optional stored d(start), checked against the graph.
    let backgroundID: String?
    let nodes: [Node]
    let treasureZones: [TreasureZone]
    let fallback: [String: Space]?

    static func load(from url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

// Construct once per match. Only validated boards reach the engine.
nonisolated struct GameBoard {
    let definition: MapDefinition
    let nodes: [String: MapDefinition.Node]
    let start: String
    let goal: String
    let distance: [String: Int]
    let airports: [String]
    let airLimit: Int
    private let placementWeights: [Int]

    init(_ map: MapDefinition, balance: Balance) throws {
        try balance.validate()
        guard map.schemaVersion == 1, !map.mapID.isEmpty,
              map.targetLength.map({ $0 > 0 }) ?? true, map.backgroundID?.isEmpty != true,
              Set(map.nodes.map(\.id)).count == map.nodes.count,
              map.nodes.filter({ $0.role == .start }).count == 1,
              map.nodes.filter({ $0.role == .goal }).count == 1,
              let start = map.nodes.first(where: { $0.role == .start })?.id,
              let goal = map.nodes.first(where: { $0.role == .goal })?.id else {
            throw GameError.invalidContent("map header or node IDs")
        }
        let nodes = Dictionary(uniqueKeysWithValues: map.nodes.map { ($0.id, $0) })
        var predecessors = [String: [String]]()
        for node in map.nodes {
            guard !node.id.isEmpty, node.x.isFinite, node.y.isFinite, node.cityID?.isEmpty != true,
                  Set(node.next).count == node.next.count, node.next.allSatisfy({ nodes[$0] != nil }),
                  (node.id == goal) == node.next.isEmpty,
                  (node.role == .branch) == (node.next.count > 1),
                  (node.role == .landmark) == (node.landmarkID?.isEmpty == false),
                  node.allowed.map({ node.role == .random && $0.allSatisfy(Space.randomKinds.contains) }) ?? true
            else { throw GameError.invalidContent(node.id) }
            for child in node.next { predecessors[child, default: []].append(node.id) }
        }
        for node in map.nodes {
            let incoming = predecessors[node.id] ?? []
            guard (node.id == start) == incoming.isEmpty,
                  (node.role == .merge || node.role == .goal) || incoming.count <= 1,
                  node.role != .merge || incoming.count > 1,
                  (node.id == start ? node.previous == nil : incoming.contains(node.previous ?? ""))
            else { throw GameError.invalidContent("reverse edge at " + node.id) }
        }
        // Reverse topological order validates every forward path and yields shortest distances.
        var queue = [goal], index = 0
        var distances = [goal: 0]
        var remaining = nodes.mapValues { $0.next.count }
        while index < queue.count {
            let id = queue[index]
            index += 1
            for parent in predecessors[id] ?? [] {
                distances[parent] = min(distances[parent] ?? .max, distances[id]! + 1)
                remaining[parent]! -= 1
                if remaining[parent] == 0 { queue.append(parent) }
            }
        }
        guard queue.count == nodes.count, let length = distances[start], length > 0,
              map.referenceLength == nil || map.referenceLength == length else {
            throw GameError.invalidContent("unreachable goal, cycle or incorrect reference length")
        }
        let airports = map.nodes.filter { $0.role == .airport }.map(\.id)
        let limit = Int(floor(Double(length) * balance.flightRatio))
        guard airports.count >= 2, let nearest = airports.map({ distances[$0]! }).min(),
              airports.allSatisfy({ id in
                  distances[id] == nearest || airports.contains { (0 < distances[id]! - distances[$0]!) &&
                      (distances[id]! - distances[$0]! <= limit) }
              }), Set(airports.map { distances[$0]! }).count >= 2
        else { throw GameError.invalidContent("airport layout") }
        for zone in map.treasureZones {
            guard (0...zone.nodes.count).contains(zone.minimum), Set(zone.nodes).count == zone.nodes.count,
                  zone.nodes.allSatisfy({ nodes[$0]?.role == .random }) else {
                throw GameError.invalidContent("treasure zone")
            }
        }
        self.definition = map
        self.nodes = nodes
        self.start = start
        self.goal = goal
        distance = distances
        self.airports = airports
        airLimit = limit
        placementWeights = balance.placement
    }

    func makePlacement(using rng: inout some RandomNumberGenerator) throws -> [String: Space] {
        let slots = definition.nodes.filter { $0.role == .random }
        var placement = try Self.place(slots, map: definition, weights: placementWeights, using: &rng)
        for node in definition.nodes {
            if node.role == .landmark { placement[node.id] = .landmark }
            if node.role == .airport { placement[node.id] = .airport }
        }
        return placement
    }

    private static func place(_ slots: [MapDefinition.Node], map: MapDefinition, weights: [Int],
                              using rng: inout some RandomNumberGenerator) throws -> [String: Space] {
        let totals = weights.map { $0 * slots.count }
        var counts = totals.map { $0 / 10000 }
        let order = totals.indices.shuffled(using: &rng).sorted { totals[$0] % 10000 > totals[$1] % 10000 }
        for index in order.prefix(slots.count - counts.reduce(0, +)) { counts[index] += 1 }
        let bag = zip(Space.randomKinds, counts).flatMap { Array(repeating: $0.0, count: $0.1) }
        func valid(_ result: [String: Space]) -> Bool {
            guard result.count == slots.count, slots.allSatisfy({ node in
                guard let kind = result[node.id] else { return false }
                return (node.allowed ?? Space.randomKinds).contains(kind)
            }) else { return false }
            let histogram = Dictionary(grouping: result.values, by: { $0 }).mapValues(\.count)
            return zip(Space.randomKinds, counts).allSatisfy { histogram[$0.0, default: 0] == $0.1 }
                && map.treasureZones.allSatisfy { zone in
                    zone.nodes.filter { result[$0] == .treasure }.count >= zone.minimum
                }
        }
        for _ in 0..<128 {
            let result = Dictionary(uniqueKeysWithValues: zip(slots.map(\.id), bag.shuffled(using: &rng)))
            if valid(result) { return result }
        }
        if let fallback = map.fallback, valid(fallback) { return fallback }
        throw GameError.noPlacement
    }
}
