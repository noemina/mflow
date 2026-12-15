import XCTest
@testable import MFlow

final class MFlowLaunchTests: XCTestCase {
    func testTranslocatedBundle() {
        for root in ["/private/var", "/var"] {
            let path = "\(root)/folders/xy/example/T/AppTranslocation/\(UUID().uuidString)/d/MFlow.app"
            XCTAssertTrue(MFlowLaunch.isTranslocated(URL(filePath: path)))
        }
    }

    func testOrdinaryLaunchLocations() {
        for path in [
            "/Applications/MFlow.app",
            "/Users/me/Downloads/MFlow.app",
            "/Users/me/Library/Developer/Xcode/DerivedData/MFlow/Build/Products/Debug/MFlow.app",
            "/private/var/folders/xy/example/T/Release/MFlow.app",
            "/tmp/AppTranslocation/Build/d/MFlow.app",
        ] {
            XCTAssertFalse(MFlowLaunch.isTranslocated(URL(filePath: path)), path)
        }
    }
}
