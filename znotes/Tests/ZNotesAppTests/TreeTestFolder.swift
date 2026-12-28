import Foundation

/// The folder of a test whose tree goes there from `/`. The tree shows a hundred folders of each on a page, and other
/// programs make folders in the temporary folder all the time. So all these tests share one folder in it, the name of
/// which sorts before theirs; scripts/clean_test_temp.py clears out what killed runs left there.
func treeTestFolder(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("!!znotes-tests/\(prefix)-\(UUID().uuidString.prefix(8))")
}
