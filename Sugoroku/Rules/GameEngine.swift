import Foundation

nonisolated struct HeldItem: Equatable, Codable {
    let id: Int
    let kind: ItemKind
}

nonisolated struct Traveler: Equatable, Codable {
    let id: String
    var node: String
    var inventory: [HeldItem] = [] // Oldest acquisition first.
    var slow = false
    var skip = false
}

nonisolated enum Dice: Equatable, Codable { case ordinary, double, triple, lucky, extra }

nonisolated enum TurnPhase: Equatable, Codable {
    case choosing
    case roll(Dice)
    case reroll(Int)
    case moving(remaining: Int)
    case branch(remaining: Int)
    case discard(HeldItem)
    case endTurn
    case finished
}

nonisolated struct Standing: Equatable, Codable {
    let player: String
    let distance: Int
    let rank: Int
}

nonisolated enum MatchResult: Equatable, Codable {
    case victory(winner: String, standings: [Standing])
    case cancelled
}

nonisolated struct GameState: Equatable {
    let placement: [String: Space]
    var players: [Traveler] // Shuffled once, then fixed.
    var active = 0
    var turn = 1
    var phase = TurnPhase.choosing
    var voluntaryItemUsed = false
    var stopEventCount = 0
    var airTravelUsed = 0
    var nextItemID = 1
    var adoptedDice: [Int] = []
    var path: [String] = [] // Origin and visited nodes of the last committed movement.
    var result: MatchResult?

    var current: Traveler { players[active] }
}

nonisolated enum PlayerAction {
    case roll
    case keepRoll
    case reroll(item: Int)
    case use(item: Int, target: String? = nil, face: Int? = nil)
    case chooseBranch(String)
    case discard(Int)
}

nonisolated struct GameEngine {
    let board: GameBoard
    let balance: Balance

    init(map: MapDefinition, balance: Balance) throws {
        board = try GameBoard(map, balance: balance)
        self.balance = balance
    }

    func start(players: [String], using rng: inout some RandomNumberGenerator) throws -> GameState {
        guard (2...4).contains(players.count), Set(players).count == players.count,
              players.allSatisfy({ !$0.isEmpty }) else { throw GameError.invalidPlayers }
        return try GameState(placement: board.makePlacement(using: &rng), players: players.shuffled(using: &rng).map { Traveler(id: $0, node: board.start) })
    }

    func standings(_ state: GameState) -> [Standing] {
        let ordered = state.players.enumerated().sorted { lhs, rhs in
            let a = board.distance[lhs.element.node]!, b = board.distance[rhs.element.node]!
            return a == b ? lhs.offset < rhs.offset : a < b
        }
        var rank = 0, previous: Int?
        return ordered.enumerated().map { index, entry in
            let distance = board.distance[entry.element.node]!
            if distance != previous { rank = index + 1 }
            previous = distance
            return Standing(player: entry.element.id, distance: distance, rank: rank)
        }
    }

    // The session serializes commands and validates room/match/revision before calling this boundary.
    func apply(_ action: PlayerAction, from player: String, to state: inout GameState,
               using rng: inout some RandomNumberGenerator) throws {
        guard state.result == nil, state.current.id == player else { throw GameError.invalidCommand }
        switch (state.phase, action) {
        case (.choosing, .roll): roll(.ordinary, state: &state, using: &rng)
        case (.roll(let dice), .roll): roll(dice, state: &state, using: &rng)
        case (.reroll(let first), .keepRoll): commitDice([first], state: &state)
        case (.reroll, .reroll(let id)):
            guard !state.voluntaryItemUsed, state.current.inventory.contains(HeldItem(id: id, kind: .reroll))
            else { throw GameError.invalidCommand }
            consume(id, state: &state)
            commitDice([Int.random(in: 1...6, using: &rng)], state: &state)
        case (.choosing, .use(let id, let target, let face)):
            try use(id, target: target, face: face, state: &state, using: &rng)
        case (.branch(let steps), .chooseBranch(let next)):
            guard board.nodes[state.current.node]!.next.contains(next) else { throw GameError.invalidCommand }
            walk(steps, first: next, state: &state)
        case (.discard(let award), .discard(let id)):
            if id != award.id {
                guard let index = state.current.inventory.firstIndex(where: { $0.id == id })
                else { throw GameError.invalidCommand }
                state.players[state.active].inventory.remove(at: index)
                state.players[state.active].inventory.append(award)
            }
            state.phase = .endTurn
        default: throw GameError.invalidCommand
        }
    }

    // Called only by the host after the current presentation interval. Cannot answer a player's choice.
    func advance(_ state: inout GameState, using rng: inout some RandomNumberGenerator) throws {
        switch state.phase {
        case .moving(let remaining):
            if remaining > 0 { state.phase = .branch(remaining: remaining) }
            else { land(&state, using: &rng) }
        case .endTurn:
            state.active = (state.active + 1) % state.players.count
            state.turn += 1
            state.voluntaryItemUsed = false
            state.stopEventCount = 0
            state.airTravelUsed = 0
            state.adoptedDice = []
            state.path = []
            state.phase = state.current.skip ? .endTurn : .choosing
            state.players[state.active].skip = false
        default: throw GameError.invalidCommand
        }
    }

    func cancel(_ state: inout GameState) {
        guard state.result == nil else { return }
        state.result = .cancelled
        state.phase = .finished
    }

    private func roll(_ dice: Dice, state: inout GameState, using rng: inout some RandomNumberGenerator) {
        let count = dice == .double ? 2 : (dice == .triple ? 3 : 1)
        let faces = (0..<count).map { _ in Int.random(in: (dice == .lucky ? 4 : 1)...6, using: &rng) }
        if dice == .ordinary, !state.voluntaryItemUsed, state.current.inventory.contains(where: { $0.kind == .reroll }) {
            state.phase = .reroll(faces[0])
        } else { commitDice(faces, state: &state) }
    }

    private func commitDice(_ faces: [Int], state: inout GameState) {
        state.adoptedDice = faces
        let total = faces.reduce(0, +)
        let steps = state.current.slow ? (total + 1) / 2 : total
        state.players[state.active].slow = false
        walk(steps, state: &state)
    }

    private func walk(_ steps: Int, first: String? = nil, state: inout GameState) {
        var remaining = steps
        var chosen = first
        var path = [state.current.node]
        while remaining > 0 {
            let choices = board.nodes[path.last!]!.next
            if chosen == nil, choices.count > 1 { break }
            let next = chosen ?? choices[0]
            chosen = nil
            path.append(next)
            remaining -= 1
            if next == board.goal { break }
        }
        state.path = path
        state.players[state.active].node = path.last!
        if state.current.node == board.goal {
            state.result = .victory(winner: state.current.id, standings: standings(state))
            state.phase = .finished
        } else if path.count == 1 {
            state.phase = .branch(remaining: remaining)
        } else {
            state.phase = .moving(remaining: remaining)
        }
    }

    private func retreat(_ state: inout GameState) {
        var path = [state.current.node]
        for _ in 0..<balance.retreatSteps {
            guard let previous = board.nodes[path.last!]!.previous else { break }
            path.append(previous)
        }
        state.path = path
        state.players[state.active].node = path.last!
        state.phase = path.count > 1 ? .moving(remaining: 0) : .endTurn
    }

    private func forwardPlayers(_ state: GameState) -> [Int] {
        let distance = board.distance[state.current.node]!
        return state.players.indices.filter { board.distance[state.players[$0].node]! < distance }
    }

    private func flightOptions(_ state: GameState) -> [String] {
        let distance = board.distance[state.current.node]!
        return board.airports.filter {
            let delta = distance - board.distance[$0]!
            return delta > 0 && delta <= board.airLimit - state.airTravelUsed
        }
    }

    private func fly(to node: String, state: inout GameState) {
        state.airTravelUsed += board.distance[state.current.node]! - board.distance[node]!
        state.path = [state.current.node, node]
        state.players[state.active].node = node
        state.phase = .moving(remaining: 0)
    }

    private func consume(_ id: Int, state: inout GameState) {
        state.players[state.active].inventory.removeAll { $0.id == id }
        state.voluntaryItemUsed = true
    }

    private func defend(_ kind: ItemKind, player: Int, state: inout GameState) -> Bool {
        guard let index = state.players[player].inventory.firstIndex(where: { $0.kind == kind })
        else { return false }
        state.players[player].inventory.remove(at: index)
        return true
    }

    private func swap(with other: Int, state: inout GameState) {
        state.phase = .endTurn
        if defend(.pass, player: other, state: &state) { return }
        let origin = state.current.node
        state.path = [origin, state.players[other].node]
        state.players[state.active].node = state.players[other].node
        state.players[other].node = origin
    }

    private func use(_ id: Int, target: String?, face: Int?, state: inout GameState,
                     using rng: inout some RandomNumberGenerator) throws {
        guard !state.voluntaryItemUsed, let item = state.current.inventory.first(where: { $0.id == id }),
              (target != nil) == (item.kind == .slow || item.kind == .swap),
              (face != nil) == (item.kind == .selectDice)
        else { throw GameError.invalidCommand }
        // Validate before consuming an instance, drawing randomness or applying defense.
        switch item.kind {
        case .insurance, .pass, .reroll: throw GameError.invalidCommand
        case .selectDice:
            guard let face, (1...6).contains(face) else { throw GameError.invalidCommand }
            consume(id, state: &state)
            commitDice([face], state: &state)
        case .swap, .slow:
            guard let other = state.players.firstIndex(where: { $0.id == target }), other != state.active
            else { throw GameError.invalidCommand }
            if item.kind == .swap {
                guard forwardPlayers(state).contains(other) else { throw GameError.invalidCommand }
                consume(id, state: &state)
                swap(with: other, state: &state)
            } else {
                guard !state.players[other].slow else { throw GameError.invalidCommand }
                consume(id, state: &state)
                if !defend(.pass, player: other, state: &state) { state.players[other].slow = true }
                state.phase = .roll(.ordinary)
            }
        case .flight:
            guard let node = flightOptions(state).randomElement(using: &rng) else { throw GameError.invalidCommand }
            consume(id, state: &state)
            fly(to: node, state: &state)
        case .taxi:
            let ahead = forwardPlayers(state)
            guard let best = ahead.map({ board.distance[state.players[$0].node]! }).min(),
                  let other = ahead.filter({ board.distance[state.players[$0].node] == best }).randomElement(using: &rng)
            else { throw GameError.invalidCommand }
            consume(id, state: &state)
            state.path = [state.current.node, state.players[other].node]
            state.players[state.active].node = state.players[other].node
            state.phase = .endTurn
        case .train:
            consume(id, state: &state)
            walk(balance.trainSteps, state: &state)
        case .doubleDice, .tripleDice, .charm:
            consume(id, state: &state)
            state.phase = .roll(item.kind == .charm ? .lucky : (item.kind == .doubleDice ? .double : .triple))
        }
    }

    private func award(_ state: inout GameState, using rng: inout some RandomNumberGenerator) {
        let tier = balance.draw(balance.rarity, using: &rng)
        let item = HeldItem(id: state.nextItemID, kind: balance.itemTiers[tier].randomElement(using: &rng)!)
        state.nextItemID += 1
        if state.current.inventory.count == 3 { state.phase = .discard(item) }
        else {
            state.players[state.active].inventory.append(item)
            state.phase = .endTurn
        }
    }

    private func land(_ state: inout GameState, using rng: inout some RandomNumberGenerator) {
        state.phase = .endTurn
        guard state.stopEventCount < 2, var space = state.placement[state.current.node], space != .normal else { return }
        state.stopEventCount += 1
        let effects: [Space] = [.treasure, .express, .extraRoll, .swap, .badWeather, .skipTurn, .loseItem]
        switch space {
        case .lucky: space = effects[balance.draw(balance.lucky, using: &rng)]
        case .trouble: space = effects[balance.draw(balance.trouble, using: &rng)]
        case .happening: space = effects[balance.draw(balance.happening, using: &rng)]
        default: break
        }
        switch space {
        case .treasure, .landmark: award(&state, using: &rng)
        case .express: walk(balance.expressSteps, state: &state)
        case .extraRoll: state.phase = .roll(.extra)
        case .airport:
            if let dest = flightOptions(state).randomElement(using: &rng) { fly(to: dest, state: &state) }
        case .swap:
            if let other = forwardPlayers(state).randomElement(using: &rng) { swap(with: other, state: &state) }
            else { award(&state, using: &rng) }
        case .badWeather:
            if state.current.node != board.start && !defend(.insurance, player: state.active, state: &state) {
                retreat(&state)
            }
        case .skipTurn:
            if !state.current.skip && !defend(.insurance, player: state.active, state: &state) {
                state.players[state.active].skip = true
            }
        case .loseItem:
            if !state.current.inventory.isEmpty && !defend(.insurance, player: state.active, state: &state) {
                let index = Int.random(in: state.current.inventory.indices, using: &rng)
                state.players[state.active].inventory.remove(at: index)
            }
        default: break // No nested random effects.
        }
    }
}
