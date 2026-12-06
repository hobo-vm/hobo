import Testing
@testable import hobo

@Suite struct CloneTextTests {
    @Test func aCloneSaysHowToBootIt() {
        #expect(Clone.text(source: "dev", clone: "exp", ephemeral: false) == "Cloned dev to exp; hobo start exp boots it")
    }

    @Test func anEphemeralCloneAlsoNamesTheOneStepForm() {
        let text = Clone.text(source: "dev", clone: "tmp", ephemeral: true)
        #expect(text.hasPrefix("Cloned dev to tmp (ephemeral: deleted when it stops); hobo start tmp boots it\n"))
        #expect(text.hasSuffix("(hobo start dev --ephemeral clones and boots in one step)"))
    }

    /// A simulator's clone is a new device, not a copy, which its text says rather than "Cloned".
    @Test func aSimulatorsCloneSaysItIsANewDeviceWithoutTheSourcesApps() {
        #expect(Clone.text(source: "iphone", clone: "run", ephemeral: false, simulator: true)
            == "Made run, a new iphone simulator without its apps or settings; hobo start run boots it")
        let text = Clone.text(source: "iphone", clone: "tmp", ephemeral: true, simulator: true)
        #expect(text.hasPrefix("Made tmp, a new iphone simulator without its apps or settings (ephemeral: deleted when it stops); hobo start tmp boots it\n"))
    }
}
