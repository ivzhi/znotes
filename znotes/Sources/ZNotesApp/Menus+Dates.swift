import AppKit
import ZNotesCore

extension MenuBuilder {
    /// Search › Date Calculator.
    static func dateCalculatorItem() -> NSMenuItem {
        NSMenuItem(title: L("Калькулятор дат…", "Date Calculator…"),
                   action: #selector(MainWindowController.showDateCalculator(_:)), keyEquivalent: "")
    }
}

extension MainWindowController {
    @objc func showDateCalculator(_ sender: Any?) { DateCalcWindowController.show() }
}
