import Testing
@testable import Sugoroku

@Suite struct GameRuleTests {
    @Test(arguments: [2, 3, 4])
    func startAndTurnOrder(count: Int) throws {
        let engine = try RuleFixtures.engine()
        let ids = (0..<count).map(String.init)
        var rng = SeededDice(seed: 2)
        var state = try engine.start(players: ids, using: &rng)
        let order = state.players.map(\.id)
        #expect(Set(order) == Set(ids))
        #expect(state.players.allSatisfy { $0.node == "p0" && $0.inventory.isEmpty && !$0.slow && !$0.skip })
        state.players[1].skip = true
        state.players[1].slow = true
        state.phase = .endTurn
        try engine.advance(&state, using: &rng)
        #expect(state.active == 1 && !state.current.skip && state.current.slow && state.phase == .endTurn)
        for _ in 1..<count {
            state.phase = .endTurn
            try engine.advance(&state, using: &rng)
        }
        #expect(state.active == 0 && state.turn == count + 1 && state.players.map(\.id) == order)
        #expect(throws: GameError.invalidPlayers) { try engine.start(players: ["x", "x"], using: &rng) }
        let before = state
        #expect(throws: GameError.invalidCommand) {
            try engine.apply(.roll, from: state.players[1].id, to: &state, using: &rng)
        }
        #expect(state == before)
    }

    @Test func selectedRouteDeterminesVictoryAndRanking() throws {
        var game = try Scenario()
        game.state.players[0].node = "p13"
        game.state.players[1].node = "p11"
        game.state.players[2].node = "p11"
        game.give([.selectDice])
        try game.act(.use(item: 1, face: 5))
        #expect(game.state.phase == .branch(remaining: 5))
        let waiting = game.state
        #expect(throws: GameError.invalidCommand) { try game.advance() }
        #expect(throws: GameError.invalidCommand) { try game.act(.chooseBranch("p16")) }
        #expect(game.state == waiting)
        var shortcut = game
        try game.act(.chooseBranch("detour1"))
        #expect(game.state.current.node == "p14" && game.state.result == nil)
        #expect(game.state.path == ["p13","detour1","detour2","detour3","detour4","p14"])
        try shortcut.act(.chooseBranch("p14"))
        #expect(shortcut.state.current.node == "p16" && shortcut.state.phase == .finished)
        guard case let .victory(winner, ranks) = shortcut.state.result else { Issue.record("missing victory"); return }
        #expect(winner == shortcut.state.current.id && ranks.map(\.rank) == [1,2,2,4])
        let result = shortcut.state
        shortcut.engine.cancel(&shortcut.state)
        #expect(shortcut.state == result)
        game.engine.cancel(&game.state)
        #expect(game.state.result == .cancelled)
        #expect(throws: GameError.invalidCommand) { try game.advance() }
    }

    @Test func exactBranchAndMultisegmentMovement() throws {
        var game = try Scenario()
        game.state.players[0].node = "p12"
        game.give([.selectDice])
        try game.act(.use(item: 1, face: 1))
        #expect(game.state.phase == .moving(remaining: 0))
        try game.advance()
        #expect(game.state.phase == .endTurn)
        var train = try Scenario()
        train.state.players[0].node = "p5"
        train.state.players[0].slow = true
        train.give([.train])
        try train.act(.use(item: 1))
        #expect(train.state.phase == .moving(remaining: 2) && train.state.current.slow)
        try train.advance()
        #expect(train.state.phase == .branch(remaining: 2))
        try train.act(.chooseBranch("detour1"))
        #expect(train.state.current.node == "detour2" && train.state.current.slow)
    }

    @Test(arguments: [ItemKind.doubleDice, .tripleDice, .charm, .selectDice])
    func modifiedDiceApplySlowOnce(kind: ItemKind) throws {
        var game = try Scenario()
        game.state.players[0].slow = true
        game.give([kind])
        try game.act(.use(item: 1, face: kind == .selectDice ? 5 : nil))
        if kind != .selectDice { try game.act(.roll) }
        let faces = game.state.adoptedDice
        #expect(faces.count == (kind == .doubleDice ? 2 : kind == .tripleDice ? 3 : 1))
        #expect(faces.allSatisfy { (1...6).contains($0) })
        if kind == .charm { #expect(faces[0] >= 4) }
        if kind == .selectDice { #expect(faces == [5]) }
        #expect(game.state.current.node == "p" + String((faces.reduce(0,+) + 1) / 2))
        #expect(!game.state.current.slow && game.state.voluntaryItemUsed)
    }

    @Test func rerollAndVoluntaryBudget() throws {
        var game = try Scenario()
        game.give([.reroll])
        game.state.players[0].slow = true
        try game.act(.roll)
        guard case let .reroll(first) = game.state.phase else { Issue.record("no choice"); return }
        #expect(game.state.current.slow && game.state.current.node == "p0" && game.state.adoptedDice.isEmpty)
        var keep = game
        try keep.act(.keepRoll)
        #expect(keep.state.adoptedDice == [first] && keep.state.current.inventory.count == 1 && !keep.state.voluntaryItemUsed)
        try game.act(.reroll(item: 1))
        #expect(game.state.current.inventory.isEmpty && game.state.voluntaryItemUsed && !game.state.current.slow)
        #expect(game.state.current.node == "p" + String((game.state.adoptedDice[0] + 1) / 2))
        var slow = try Scenario()
        slow.give([.slow,.reroll])
        slow.give([.pass], to: 1)
        try slow.act(.use(item: 1, target: slow.state.players[1].id))
        #expect(!slow.state.players[1].slow && slow.state.players[1].inventory.isEmpty)
        try slow.act(.roll)
        #expect(slow.state.phase == .moving(remaining: 0))
    }

    @Test func cumulativeFlightAndRefusedItem() throws {
        var game = try Scenario()
        game.state.players[0].node = "p2"
        game.give([.flight])
        try game.act(.use(item: 1))
        while case .moving = game.state.phase { try game.advance() }
        #expect(game.state.current.node == "p6" && game.state.airTravelUsed == 4)
        #expect(game.state.stopEventCount >= 1 && game.state.stopEventCount <= 2)
        try game.advance()
        #expect(game.state.airTravelUsed == 0 && game.state.stopEventCount == 0)
        game.give([.flight], to: game.state.active)
        game.state.players[game.state.active].node = "p8"
        let before = game.state
        #expect(throws: GameError.invalidCommand) { try game.act(.use(item: 2)) }
        #expect(game.state == before)
    }

    @Test func exchangeAndTaxi() throws {
        var game = try Scenario()
        game.give([.swap, .taxi])
        let before = game.state
        #expect(throws: GameError.invalidCommand) { try game.act(.use(item: 2)) }
        #expect(throws: GameError.invalidCommand) { try game.act(.use(item: 1, target: game.state.players[1].id)) }
        #expect(game.state == before)
        game.state.players[1].node = "p4"
        game.state.players[2].node = "p4"
        var blocked = game, taxi = game
        blocked.give([.pass, .pass], to: 1)
        try blocked.act(.use(item: 1, target: blocked.state.players[1].id))
        #expect(blocked.state.players[1].inventory.map(\.id) == [4])
        #expect(blocked.state.current.node == "p0" && blocked.state.phase == .endTurn)
        try game.act(.use(item: 1, target: game.state.players[1].id))
        #expect(game.state.current.node == "p4" && game.state.players[1].node == "p0" && game.state.stopEventCount == 0)
        try taxi.act(.use(item: 2))
        #expect(taxi.state.players.prefix(3).allSatisfy { $0.node == "p4" } && taxi.state.phase == .endTurn)
    }

    @Test func defensesAndRetreat() throws {
        var game = try Scenario(space: .badWeather)
        game.give([.insurance,.insurance])
        try game.land(at: "p15")
        #expect(game.state.current.inventory.map(\.id) == [2] && game.state.stopEventCount == 1)
        try game.land(at: "p15")
        try game.land(at: "p15")
        #expect(game.state.path == ["p15","p14","p13","p12"])
        try game.land(at: "p1")
        #expect(game.state.current.node == "p0")
        try game.advance()
        #expect(game.state.phase == .endTurn && game.state.stopEventCount == 1)
        var skip = try Scenario(space: .skipTurn)
        try skip.land(at: "p1")
        skip.give([.insurance])
        try skip.land(at: "p1")
        #expect(skip.state.current.skip && skip.state.current.inventory.count == 1)
        var loss = try Scenario(space: .loseItem)
        try loss.land(at: "p1")
        #expect(loss.state.stopEventCount == 1)
        loss.give([.pass,.pass])
        try loss.land(at: "p1")
        #expect(loss.state.current.inventory.count == 1)
    }

    @Test func fourthItemIsASeparateDecision() throws {
        var game = try Scenario(space: .treasure)
        game.give([.pass,.pass,.train])
        try game.land(at: "p1")
        let before = game.state
        guard case let .discard(award) = before.phase else { Issue.record("no pending item"); return }
        #expect(before.current.inventory.count == 3)
        #expect(throws: GameError.invalidCommand) { try game.act(.use(item: award.id)) }
        #expect(throws: GameError.invalidCommand) { try game.act(.discard(-1)) }
        #expect(game.state == before)
        var reject = game
        try reject.act(.discard(award.id))
        #expect(reject.state.current.inventory == before.current.inventory)
        try game.act(.discard(2))
        #expect(game.state.current.inventory.map(\.id) == [1,3,award.id])
        #expect(game.state.stopEventCount == 1 && game.state.phase == .endTurn)
    }

    @Test func secondEventStillMovesAndCanWin() throws {
        var game = try Scenario(space: .extraRoll)
        game.state.players[0].slow = true
        try game.land(at: "p1", count: 1)
        #expect(game.state.phase == .roll(.extra))
        try game.act(.roll)
        #expect(!game.state.current.slow)
        try game.advance()
        #expect(game.state.stopEventCount == 2 && game.state.phase == .endTurn)
        var express = try Scenario(space: .express)
        try express.land(at: "p15", count: 1)
        #expect(express.state.phase == .finished && express.state.current.node == "p16")
    }

    @Test(arguments: Array(0..<7))
    func weightedEffectIsSingleEvent(effect: Int) throws {
        var game = try Scenario(space: .happening, selectedEffect: effect)
        try game.land(at: "p5")
        #expect(game.state.stopEventCount == 1)
        switch effect {
        case 0, 3: #expect(game.state.current.inventory.count == 1) // No opponent ahead.
        case 1: #expect(game.state.current.node == "p10")
        case 2: #expect(game.state.phase == .roll(.extra))
        case 4: #expect(game.state.current.node == "p2")
        case 5: #expect(game.state.current.skip)
        default: #expect(game.state.current.inventory.isEmpty)
        }
    }
}

extension GameRuleTests {
    @Test func invalidUseDoesNotConsumeOrAdvanceRandomSource() throws {
        var game = try Scenario()
        game.give([.selectDice,.slow,.insurance])
        game.state.players[1].slow = true
        let before = game.state, seed = game.rng.seed
        let invalid: [PlayerAction] = [.use(item: 1, face: 7), .use(item: 1), .use(item: 3),
            .use(item: 2, target: game.state.current.id), .use(item: 2, target: game.state.players[1].id)]
        for action in invalid {
            #expect(throws: GameError.invalidCommand) { try game.act(action) }
            #expect(game.state == before && game.rng.seed == seed)
        }
        try game.act(.use(item: 2, target: game.state.players[2].id))
        #expect(game.state.players[2].slow && game.state.current.inventory.count == 2)
    }

    @Test func randomGoodBadAndReusableSpaces() throws {
        var good = try Scenario(space: .lucky, selectedEffect: 1)
        try good.land(at: "p5")
        #expect(good.state.current.node == "p10" && good.state.stopEventCount == 1)
        try good.advance()
        #expect(good.state.current.inventory.count == 1 && good.state.stopEventCount == 2)
        try good.land(at: "p10")
        #expect(good.state.current.inventory.count == 2)
        var bad = try Scenario(space: .trouble, selectedEffect: 4)
        bad.give([.insurance])
        try bad.land(at: "p5")
        #expect(bad.state.current.inventory.isEmpty && bad.state.current.node == "p5" && bad.state.stopEventCount == 1)
        var exchange = try Scenario(space: .swap)
        exchange.state.players[1].node = "p8"
        exchange.give([.pass], to: 1)
        try exchange.land(at: "p2")
        #expect(exchange.state.current.node == "p2" && exchange.state.current.inventory.isEmpty)
        #expect(exchange.state.players[1].inventory.isEmpty && exchange.state.phase == .endTurn)
    }
}
