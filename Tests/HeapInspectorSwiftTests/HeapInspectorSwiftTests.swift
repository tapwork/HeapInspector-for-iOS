//
//  HeapInspectorSwiftTests.swift
//
//  The package as a Swift app sees it: one module, imported by name.
//

import HeapInspector
import XCTest

final class SwiftProbe: NSObject {}

final class HeapInspectorSwiftTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HINSPDebug.start()
    }

    override func tearDown() {
        HINSPDebug.stop()
        super.tearDown()
    }

    func testClassOfASwiftModuleIsRecorded() {
        HINSPDebug.addSwiftModules(toRecord: ["HeapInspectorSwiftTests"])
        HINSPDebug.recordBacktraces(true)
        NSObject.beginSnapshot()
        let probe = SwiftProbe()
        let history = NSObject.referenceHistory(for: probe) as? [[String: Any]]
        NSObject.endSnapshot()

        XCTAssertEqual(history?.first?["type"] as? String, "alloc")
    }

    func testClassOfAnotherModuleIsNotRecorded() {
        HINSPDebug.addSwiftModules(toRecord: ["SomeOtherModule"])
        HINSPDebug.recordBacktraces(true)
        NSObject.beginSnapshot()
        let probe = SwiftProbe()
        let history = NSObject.referenceHistory(for: probe)
        NSObject.endSnapshot()

        XCTAssertNil(history)
    }
}
