// Writes the .xctestconfiguration a UI-test runner reads at launch (XCTestConfigurationFilePath),
// as xcodebuild would, but with no IDE on the other end: the runner reports nowhere and runs
// on its own. XCTestConfiguration is private (XCTestCore), so it's built through the ObjC
// runtime from the macOS copy of the framework; the keyed archive decodes in the simulator's.
//
//   swiftc mkconfig.swift -o mkconfig
//   ./mkconfig <test bundle path as the runner sees it> <module name> <out.xctestconfiguration>
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: mkconfig <xctest path> <module> <out>\n".utf8))
    exit(2)
}
let framework = "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore"
guard dlopen(framework, RTLD_NOW) != nil else {
    FileHandle.standardError.write(Data("dlopen: \(String(cString: dlerror()))\n".utf8))
    exit(1)
}
guard let cls = NSClassFromString("XCTestConfiguration") as? NSObject.Type else {
    FileHandle.standardError.write(Data("no XCTestConfiguration\n".utf8))
    exit(1)
}
let config = cls.init()
config.setValue(URL(fileURLWithPath: args[1]), forKey: "testBundleURL")
config.setValue(args[2], forKey: "productModuleName")
config.setValue(UUID(), forKey: "sessionIdentifier")
config.setValue(true, forKey: "initializeForUITesting")
config.setValue(false, forKey: "reportResultsToIDE")
config.setValue(false, forKey: "testsDrivenByIDE")
config.setValue(true, forKey: "testsMustRunOnMainThread")
config.setValue(false, forKey: "testTimeoutsEnabled")
config.setValue(false, forKey: "reportActivities")
config.setValue(true, forKey: "emitOSLogs")
config.setValue(false, forKey: "inProcessParallelizationEnabled")
config.setValue("/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework", forKey: "automationFrameworkPath")

let archiver = NSKeyedArchiver(requiringSecureCoding: false)
archiver.encode(config, forKey: NSKeyedArchiveRootObjectKey)
archiver.finishEncoding()
do {
    try archiver.encodedData.write(to: URL(fileURLWithPath: args[3]))
} catch {
    FileHandle.standardError.write(Data("write: \(error)\n".utf8))
    exit(1)
}
