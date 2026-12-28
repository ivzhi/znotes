import XCTest
@testable import ZNotesApp

@MainActor
final class MainLatencyTests: XCTestCase {
    /// The longest turn while this runs on the main thread, in milliseconds.
    private func longestTurn(_ work: @escaping () -> Void) throws -> Double {
        let done = expectation(description: "the work is done")
        MainLatency.start()
        DispatchQueue.main.async {
            work()
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        // The turn ends after the work.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        MainLatency.stop()
        var json: [String: Any] = [:]
        MainLatency.write(to: &json)
        return try XCTUnwrap(json["mainLatencyLongestTurnMs"] as? Double)
    }

    /// Waiting counts as much as work: the window stands still in both cases. Only what the test itself does is left out.
    func testOnlyTheWorkOfTheTestIsNotCounted() throws {
        let aSecond = { Thread.sleep(forTimeInterval: 1) }
        XCTAssertGreaterThan(try longestTurn(aSecond), 990)
        XCTAssertLessThan(try longestTurn { MainLatency.withoutCounting(aSecond) }, 500)
        let both = try longestTurn {
            MainLatency.withoutCounting(aSecond)
            aSecond()
        }
        XCTAssertGreaterThan(both, 990)
        XCTAssertLessThan(both, 1_500)
    }

    /// A turn counts for the step it began in, and for the next one if that began meanwhile.
    func testEveryStepHasItsLongestTurn() throws {
        let done = expectation(description: "the work is done")
        func turn(_ work: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work) }
        MainLatency.start()
        turn {
            MainLatency.step = "short"
            turn {
                Thread.sleep(forTimeInterval: 1)
                MainLatency.step = "long"
                turn {
                    MainLatency.step = "short"
                    turn { done.fulfill() }
                }
            }
        }
        wait(for: [done], timeout: 10)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        MainLatency.stop()
        var json: [String: Any] = [:]
        MainLatency.write(to: &json)
        let turns = try XCTUnwrap(json["mainLatencyLongestTurnsOfStepsMs"] as? [Double])
        XCTAssertEqual(turns.map { $0 > 990 }, [false, true, true, false], "\(turns)")
    }
}
