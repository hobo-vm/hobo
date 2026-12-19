import Foundation
import Testing
@testable import HoboCore

@Suite struct RecipeTests {
    let directory = URL(filePath: "/recipes", directoryHint: .isDirectory)
    let sha = String(repeating: "ab", count: 32)

    @Test func parsesFullRecipe() throws {
        let recipe = try Recipe.parse("""
        cpus = 6
        memory = "16GB"
        disk = "100GB"

        [source]
        ipsw = "https://updates.cdn-apple.com/x/UniversalMac_27.1_Restore.ipsw"
        sha256 = "\(sha.uppercased())"

        [[provision]]
        type = "shell"
        inline = "echo hi"
        privileged = false
        env = { A = "1" }

        [[provision]]
        type = "file"
        source = "files/profile"
        destination = "/Users/hobo/.profile"
        """, directory: directory)
        #expect(recipe.cpus == 6)
        #expect(recipe.memory == ByteSize(bytes: 16 << 30))
        #expect(recipe.disk == ByteSize(bytes: 100 << 30))
        #expect(recipe.source == .remote(URL(string: "https://updates.cdn-apple.com/x/UniversalMac_27.1_Restore.ipsw")!, sha256: sha))
        #expect(recipe.provisioners.map(\.type) == [.shell, .file])
        #expect(recipe.provisioners[0].env == ["A": "1"])
        #expect(recipe.resolve("files/profile").path == "/recipes/files/profile")
    }

    @Test func missingFileIsNotFoundWithTheGivenPath() {
        #expect(throws: RecipeError.notFound("no/such.toml")) { try Recipe.load(from: URL(filePath: "no/such.toml")) }
        #expect(RecipeError.notFound("x.toml").description == "no recipe at x.toml")
        #expect(RecipeError.notFound(Recipe.fileName).description.hasSuffix("(run hobo init, or pass a recipe path)"))
    }

    @Test func summaryReportsSourceAndBytes() throws {
        let latest = RecipeSummary(try Recipe.parse(minimal(source: #"ipsw = "latest""#), directory: directory), path: "Hobo.toml")
        #expect(latest.source == "latest" && !latest.pinned)
        #expect(latest.memory == Recipe.defaultMemory(for: .macOS).bytes && latest.provisionSteps == 0)
        #expect(latest.os == .macOS)
        let local = try Recipe.parse(minimal(source: "ipsw = \"macOS.ipsw\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(RecipeSummary(local, path: "x").source == "/recipes/macOS.ipsw")
        #expect(RecipeSummary(local, path: "x").pinned)
        let remote = try Recipe.parse(minimal(source: "ipsw = \"https://example.com/mac.ipsw\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(RecipeSummary(remote, path: "x").source == "https://example.com/mac.ipsw")
    }

    @Test func latestNeedsNoHashAndAppliesDefaults() throws {
        let recipe = try Recipe.parse(minimal(source: #"ipsw = "latest""#), directory: directory)
        #expect(recipe.source == .latest)
        #expect(!recipe.source.isPinned)
        #expect(recipe.os == .macOS)
        #expect(recipe.cpus == Recipe.defaultCPUs)
        #expect(recipe.memory == ByteSize(bytes: 8 << 30))
        #expect(recipe.disk == ByteSize(bytes: 80 << 30))
    }

    @Test func imageSourceIsALinuxGuestWithLinuxDefaults() throws {
        let url = "https://cloud-images.ubuntu.com/server/releases/resolute/release-20261016/ubuntu-26.04-server-cloudimg-arm64.img"
        let recipe = try Recipe.parse(minimal(source: "image = \"\(url)\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(recipe.os == .linux)
        #expect(recipe.source == .remote(URL(string: url)!, sha256: sha))
        #expect(recipe.cpus == Recipe.defaultCPUs)
        #expect(recipe.memory == ByteSize(bytes: 4 << 30))
        #expect(recipe.disk == ByteSize(bytes: 32 << 30))
        #expect(RecipeSummary(recipe, path: "x").os == .linux)

        let local = try Recipe.parse(minimal(source: "image = \"img/ubuntu.img\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(local.source == .local(URL(filePath: "/recipes/img/ubuntu.img"), sha256: sha))
    }

    @Test func imageSourceMustBePinned() {
        #expect(throws: RecipeError.missingSHA256("latest")) {
            try Recipe.parse(minimal(source: #"image = "latest""#), directory: directory)
        }
    }

    @Test func sourceNeedsExactlyOneKind() {
        #expect(throws: RecipeError.sourceKind) {
            try Recipe.parse(minimal(source: "ipsw = \"latest\"\nimage = \"x.img\"\nsha256 = \"\(sha)\""), directory: directory)
        }
        #expect(throws: RecipeError.sourceKind) {
            try Recipe.parse(minimal(source: "sha256 = \"\(sha)\""), directory: directory)
        }
    }

    @Test(arguments: ["[security]\nsip = false", "[gui_testing]\nenabled = true"])
    func macOSOnlyTablesAreRejectedForLinux(_ table: String) {
        let recipe = minimal(source: "image = \"x.img\"\nsha256 = \"\(sha)\"") + "\n" + table
        let name = String(table.prefix { $0 != "\n" })
        #expect(throws: RecipeError.macOSOnly(name)) { try Recipe.parse(recipe, directory: directory) }
    }

    @Test(arguments: ["[security]\nsip = false", "[gui_testing]\nenabled = true"])
    func macOSOnlyTablesAreRejectedForWindows(_ table: String) {
        let recipe = minimal(source: "iso = \"x.iso\"\nsha256 = \"\(sha)\"") + "\n" + table
        let name = String(table.prefix { $0 != "\n" })
        #expect(throws: RecipeError.macOSOnly(name)) { try Recipe.parse(recipe, directory: directory) }
    }

    @Test func windowsTableIsRejectedForOtherGuests() {
        for source in ["ipsw = \"latest\"", "image = \"x.img\"\nsha256 = \"\(sha)\""] {
            let recipe = minimal(source: source) + "\n[windows]\nresizable_display = true"
            #expect(throws: RecipeError.windowsOnly("[windows]")) { try Recipe.parse(recipe, directory: directory) }
        }
    }

    @Test func windowsDisplayIsFixedUnlessTheRecipeAsks() throws {
        let source = "iso = \"x.iso\"\nsha256 = \"\(sha)\""
        #expect(try Recipe.parse(minimal(source: source), directory: directory).windows.resizableDisplay == false)
        let resizable = try Recipe.parse(minimal(source: source) + "\n[windows]\nresizable_display = true", directory: directory)
        #expect(resizable.windows.resizableDisplay)
    }

    @Test func anISOMakesAWindowsGuest() throws {
        let recipe = try Recipe.parse("[source]\niso = \"win.iso\"\nsha256 = \"\(sha)\"", directory: directory)
        #expect(recipe.os == .windows)
        #expect(recipe.source == .local(URL(filePath: "/recipes/win.iso"), sha256: sha))
        #expect(recipe.memory.bytes == 8 << 30)
        #expect(recipe.disk.bytes == 64 << 30)
    }

    @Test func anISOCantJoinAnotherSource() {
        #expect(throws: RecipeError.sourceKind) {
            try Recipe.parse(minimal(source: "iso = \"x.iso\"\nimage = \"x.img\"\nsha256 = \"\(sha)\""), directory: directory)
        }
    }

    @Test func windowsHasNoLatest() {
        #expect(throws: RecipeError.self) { try Recipe.parse("[source]\niso = \"latest\"", directory: directory) }
    }

    @Test func aWindowsStepCantDropPrivileges() {
        let recipe = minimal(source: "iso = \"x.iso\"\nsha256 = \"\(sha)\"")
            + "\n[[provision]]\ntype = \"shell\"\ninline = \"exit 0\"\nprivileged = false"
        #expect(throws: RecipeError.self) { try Recipe.parse(recipe, directory: directory) }
    }

    @Test func theWindowsTemplateParses() throws {
        let recipe = try Recipe.parse(Recipe.template(windowsISO: "/isos/win.iso", sha256: sha), directory: directory)
        #expect(recipe.os == .windows)
        #expect(recipe.source == .local(URL(filePath: "/isos/win.iso"), sha256: sha))
    }

    @Test func localPathResolvesAgainstRecipeDirectory() throws {
        let recipe = try Recipe.parse(minimal(source: "ipsw = \"../ipsw/mac.ipsw\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(recipe.source == .local(URL(filePath: "/ipsw/mac.ipsw"), sha256: sha))
    }

    @Test func pinnedSourcesNeedAHash() {
        #expect(throws: RecipeError.missingSHA256("mac.ipsw")) {
            try Recipe.parse(minimal(source: #"ipsw = "mac.ipsw""#), directory: directory)
        }
        #expect(throws: RecipeError.invalidSHA256("nope")) {
            try Recipe.parse(minimal(source: "ipsw = \"mac.ipsw\"\nsha256 = \"nope\""), directory: directory)
        }
    }

    @Test func guiTestingIsOptInWithExtraClients() throws {
        let latest = minimal(source: #"ipsw = "latest""#)
        #expect(try Recipe.parse(latest, directory: directory).guiTesting == nil)
        #expect(try Recipe.parse(latest + "\n[gui_testing]\nallow = [\"com.x\"]", directory: directory).guiTesting == nil)
        let enabled = try Recipe.parse(latest + "\n[gui_testing]\nenabled = true", directory: directory)
        #expect(enabled.guiTesting == Recipe.GUITesting(allow: []))
        #expect(RecipeSummary(enabled, path: "x").guiTesting)
        let allowed = try Recipe.parse(
            latest + "\n[gui_testing]\nenabled = true\nallow = [\"com.example.AppUITests.xctrunner\", \"/usr/local/bin/tool\"]",
            directory: directory
        )
        #expect(allowed.guiTesting?.allow == ["com.example.AppUITests.xctrunner", "/usr/local/bin/tool"])
    }

    @Test func securityDefaultsOnAndCanBeTurnedOff() throws {
        let latest = minimal(source: #"ipsw = "latest""#)
        #expect(try Recipe.parse(latest, directory: directory).security == Recipe.Security())
        let sipOff = try Recipe.parse(latest + "\n[security]\nsip = false", directory: directory)
        #expect(sipOff.security == Recipe.Security(sip: false, amfi: true))
        let bothOff = try Recipe.parse(latest + "\n[security]\nsip = false\namfi = false", directory: directory)
        #expect(bothOff.security == Recipe.Security(sip: false, amfi: false))
        let summary = RecipeSummary(bothOff, path: "x")
        #expect(!summary.sip && !summary.amfi)
    }

    @Test func amfiOffNeedsSIPOff() {
        #expect(throws: RecipeError.amfiNeedsSIPOff) {
            try Recipe.parse(minimal(source: #"ipsw = "latest""#) + "\n[security]\namfi = false", directory: directory)
        }
    }

    @Test(arguments: ["", "bin/tool", "com.example app"])
    func guiTestingClientsAreAbsolutePathsOrBundleIDs(_ client: String) {
        #expect(throws: RecipeError.invalidGUITestingClient(client)) {
            try Recipe.parse(minimal(source: #"ipsw = "latest""#) + "\n[gui_testing]\nenabled = true\nallow = [\"\(client)\"]", directory: directory)
        }
    }

    @Test(arguments: [
        ("cpus = 0", "cpus must be at least 1"),
        ("memory = \"0GB\"", "memory must be more than 0"),
        ("disk = \"0B\"", "disk must be more than 0"),
    ])
    func emptyHardwareIsRejected(line: String, reason: String) {
        let toml = minimal(source: #"ipsw = "latest""#).replacingOccurrences(of: "[source]", with: "\(line)\n[source]")
        #expect(throws: RecipeError.invalidHardware(reason)) {
            try Recipe.parse(toml, directory: directory)
        }
    }

    @Test func malformedStepsAreRejected() {
        #expect(throws: RecipeError.invalidProvisioner(0, "shell needs exactly one of inline or path")) {
            try Recipe.parse(minimal(source: #"ipsw = "latest""#) + "\n[[provision]]\ntype = \"shell\"", directory: directory)
        }
        #expect(throws: RecipeError.invalidProvisioner(0, "file needs source and destination")) {
            try Recipe.parse(minimal(source: #"ipsw = "latest""#) + "\n[[provision]]\ntype = \"file\"\nsource = \"x\"", directory: directory)
        }
    }

    @Test func missingFilesAreReported() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "hobo-recipe-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appending(path: "present.sh"))

        let recipe = try Recipe.parse(minimal(source: "ipsw = \"mac.ipsw\"\nsha256 = \"\(sha)\"") + """

        [[provision]]
        type = "shell"
        path = "setup.sh"

        [[provision]]
        type = "shell"
        path = "present.sh"

        [[provision]]
        type = "shell"
        inline = "true"

        [[provision]]
        type = "file"
        source = "files/profile"
        destination = "/Users/hobo/.profile"
        """, directory: dir)
        #expect(recipe.missingFiles() == ["setup.sh", "files/profile", dir.appending(path: "mac.ipsw").standardizedFileURL.path])
        #expect(throws: RecipeError.missingFiles(recipe.missingFiles())) { try recipe.checkFilesExist() }
    }

    /// A step's file must resolve inside the recipe's folder, `~`, `..` and symlinks included,
    /// unless the person passes --allow-host-paths.
    @Test func stepFilesOutsideTheRecipesFolderNeedAllowHostPaths() throws {
        // Under the temporary directory, which is itself behind /var -> /private/var.
        let root = FileManager.default.temporaryDirectory.appending(path: "hobo-recipe-\(UUID().uuidString)", directoryHint: .isDirectory)
        let dir = root.appending(path: "recipe", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: dir.appending(path: "inside.sh"))
        try Data().write(to: root.appending(path: "secret"))
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "link"), withDestinationURL: root.appending(path: "secret"))
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "near"), withDestinationURL: dir.appending(path: "inside.sh"))

        func recipe(_ files: [String]) throws -> Recipe {
            let steps = files.map { "\n[[provision]]\ntype = \"file\"\nsource = \"\($0)\"\ndestination = \"/tmp/x\"\n" }
            return try Recipe.parse(minimal(source: #"ipsw = "latest""#) + steps.joined(), directory: dir)
        }

        let inside = try recipe(["inside.sh", "sub/../inside.sh", "./sub", "near", dir.appending(path: "inside.sh").path])
        #expect(inside.hostPathsOutsideDirectory().isEmpty)
        try inside.checkFiles(allowHostPaths: false)

        let absolute = root.appending(path: "secret").path
        let outside = try recipe([absolute, "../secret", "sub/../../secret", "link"])
        #expect(outside.hostPathsOutsideDirectory() == [absolute, "../secret", "sub/../../secret", "link"])
        #expect(throws: RecipeError.hostPathsOutside([absolute, "../secret", "sub/../../secret", "link"])) {
            try outside.checkFiles(allowHostPaths: false)
        }
        #expect(RecipeError.hostPathsOutside(["link"]).description.contains("--allow-host-paths"))
        try outside.checkFiles(allowHostPaths: true)

        // A folder next to the recipe's whose name starts with it isn't inside it.
        try FileManager.default.createDirectory(at: root.appending(path: "recipe-other"), withIntermediateDirectories: true)
        try Data().write(to: root.appending(path: "recipe-other/x"))
        #expect(try recipe(["../recipe-other/x"]).hostPathsOutsideDirectory() == ["../recipe-other/x"])

        // A folder's symlinks count, since scp -r follows them: one to outside is reported by its
        // path in the folder, and a loop back into the folder ends.
        try FileManager.default.createDirectory(at: dir.appending(path: "assets/deep"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "assets/deep/up"), withDestinationURL: dir.appending(path: "assets"))
        #expect(try recipe(["assets"]).hostPathsOutsideDirectory().isEmpty)
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "assets/deep/key"), withDestinationURL: root.appending(path: "secret"))
        #expect(try recipe(["assets", "assets/"]).hostPathsOutsideDirectory() == ["assets/deep/key", "assets/deep/key"])

        // Checked whether or not the file exists, so `~` needs no particular home.
        #expect(try recipe(["~/.ssh/id_ed25519"]).hostPathsOutsideDirectory() == ["~/.ssh/id_ed25519"])
        // A missing file is reported as missing first, as before.
        #expect(throws: RecipeError.missingFiles(["../nowhere"])) { try recipe(["../nowhere"]).checkFiles(allowHostPaths: false) }
    }

    /// The [source] installer image is hash-checked and never copied into the guest, so it may be anywhere.
    @Test func aLocalSourceOutsideTheFolderIsAllowed() throws {
        let recipe = try Recipe.parse(minimal(source: "ipsw = \"/isos/mac.ipsw\"\nsha256 = \"\(sha)\""), directory: directory)
        #expect(recipe.hostPathsOutsideDirectory().isEmpty)
    }

    @Test func initTemplateParsesAndUsesLatest() throws {
        let recipe = try Recipe.parse(Recipe.template, directory: directory)
        #expect(recipe.source == .latest)
        #expect(recipe.missingFiles().isEmpty)
        #expect(recipe.provisioners.isEmpty)
    }

    /// A macOS file name can hold either character TOML gives a meaning to.
    @Test func windowsTemplateQuotesTheISOPath() throws {
        let path = #"/isos/my "win" \ 11.iso"#
        let recipe = try Recipe.parse(Recipe.template(windowsISO: path, sha256: sha), directory: directory)
        #expect(recipe.source == .local(URL(filePath: path), sha256: sha))
    }

    @Test func windowsTemplateExampleStepsParse() throws {
        let uncommented = Recipe.template(windowsISO: "/isos/win.iso", sha256: sha)
            .replacingOccurrences(of: "# [[provision]]", with: "[[provision]]")
            .replacingOccurrences(of: "# [windows]", with: "[windows]")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("# ") && $0.contains("=") ? $0.dropFirst(2) : $0 }
            .joined(separator: "\n")
        let recipe = try Recipe.parse(uncommented, directory: directory)
        #expect(recipe.windows.resizableDisplay)
        #expect(recipe.provisioners.map(\.type) == [.shell, .file])
        #expect(recipe.provisioners[0].env == ["GREETING": "hello"])
    }

    /// The template's commented-out steps and `[gui_testing]` are well formed once uncommented.
    @Test func initTemplateExampleStepsParse() throws {
        let uncommented = Recipe.template.replacingOccurrences(of: "# [[provision]]", with: "[[provision]]")
            .replacingOccurrences(of: "# [gui_testing]", with: "[gui_testing]")
            .replacingOccurrences(of: "# [security]", with: "[security]")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                line.hasPrefix("# ") && line.contains("=") && !line.contains("ipsw") ? line.dropFirst(2) : line
            }
            .joined(separator: "\n")
        let recipe = try Recipe.parse(uncommented, directory: directory)
        #expect(recipe.provisioners.map(\.type) == [.shell, .shell, .file])
        #expect(recipe.provisioners[1].privileged == false)
        #expect(recipe.guiTesting?.allow == ["com.example.AppUITests.xctrunner"])
        #expect(recipe.security == Recipe.Security(sip: false, amfi: false))
    }

    @Test func linuxInitTemplateParsesPinned() throws {
        let image = ubuntuImage
        let template = Recipe.template(pinnedTo: image, desktop: false)
        let recipe = try Recipe.parse(template, directory: directory)
        #expect(recipe.os == .linux)
        #expect(recipe.source == .remote(image.url, sha256: sha))
        #expect(recipe.memory == Recipe.defaultMemory(for: .linux) && recipe.disk == Recipe.defaultDisk(for: .linux))

        let uncommented = template.replacingOccurrences(of: "# [[provision]]", with: "[[provision]]")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.hasPrefix("# ") && line.contains(" = ") ? line.dropFirst(2) : line }
            .joined(separator: "\n")
        let steps = try Recipe.parse(uncommented, directory: directory).provisioners
        #expect(steps.map(\.type) == [.shell, .file])
        #expect(steps[1].destination == "/home/hobo/.bashrc")
    }

    @Test func linuxDesktopTemplateStartsWithTheDesktopStep() throws {
        let image = ubuntuImage
        let recipe = try Recipe.parse(Recipe.template(pinnedTo: image, desktop: true), directory: directory)
        let step = try #require(recipe.provisioners.first)
        #expect(recipe.provisioners.count == 1)
        #expect(step.type == .shell && step.privileged != false)
        #expect(step.inline == Recipe.desktopScript)
        #expect(step.inline?.contains("AutomaticLogin=hobo") == true)
        #expect(!Recipe.template(pinnedTo: image, desktop: false).contains("ubuntu-desktop-minimal"))
    }

    /// The kept Linux VM is built with the steps a user's recipe gets.
    @Test func theKeptLinuxVMHasTheDesktopStep() throws {
        let recipes = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "HoboVMTests/recipes")
        let recipe = try Recipe.parse(
            String(contentsOf: recipes.appending(path: "linux.toml"), encoding: .utf8), directory: recipes
        )
        #expect(recipe.provisioners.map(\.inline) == [Recipe.desktopScript])
    }

    private var ubuntuImage: UbuntuCatalog.Image {
        UbuntuCatalog.Image(
            name: "Ubuntu 26.04 LTS", version: "26.04", codename: "Resolute Raccoon", lts: true, serial: "20261016",
            url: URL(string: "https://cloud-images.ubuntu.com/x/ubuntu-26.04-server-cloudimg-arm64.img")!, sha256: sha,
            size: 1, supported: true, supportEnds: nil
        )
    }

    private func minimal(source: String) -> String {
        """
        [source]
        \(source)
        """
    }
}
