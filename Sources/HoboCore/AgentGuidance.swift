/// How an agent should work with hobo: the workflow and rules, not the reference (that is
/// `hobo usage`). One text serves both agent frontends so they can't drift: the Claude Code skill
/// (`hobo claude install` writes `skillBody` under `skillDescription`) and the `hobo mcp` server's
/// `instructions`. Commands are written as hobo subcommands (`start --ephemeral`); each frontend's
/// opening says how to read them, since MCP tools mirror the CLI.
public enum AgentGuidance {
    public static let skillName = "hobo"

    /// The skill's trigger: when Claude should load it.
    public static let skillDescription = """
        Test software in a clean macOS, Linux or Windows VM with hobo: run a build, a test suite or a UI test \
        in a throwaway clone of a prepared VM and screenshot the guest's desktop. Use when asked to \
        test, UI-test or reproduce something in a clean VM or on a fresh macOS or Windows install, or \
        to use hobo VMs.
        """

    /// The skill's Markdown body, after its frontmatter.
    public static var skillBody: String {
        """
        # Hobo

        Hobo runs named macOS, Linux and Windows VMs on this Mac. The commands below are `hobo` subcommands. \
        This skill covers how to work with them; for a command's flags, `--json` output and \
        errors, run `hobo usage` with the commands you will use, once, and read it: `hobo usage start exec cp ui screenshot`. \
        (Without them it prints every command's, more than one tool result holds.)

        \(rules)
        """
    }

    /// The MCP server's `instructions`.
    public static var mcpInstructions: String {
        """
        This server runs named macOS, Linux and Windows VMs on this Mac. Its tools mirror the hobo CLI, so a \
        command below such as `start --ephemeral` is the `start` tool with `ephemeral` set, and \
        `exec --gui` is `exec` with `gui`. The server stops the ephemeral VMs it started when the \
        session ends.

        \(rules)
        """
    }

    static let rules = """
        ## Work in an ephemeral session

        Never test in a prepared VM itself: it is the clean state every session starts from.

        1. `list` shows the VMs. Pick a stopped one to start from (cloning needs it stopped).
        2. `start <vm> --ephemeral` clones it to a new, auto-named VM and boots that. Use the name it \
        reports for everything after; to script it, `--json` ends with a result event whose \
        `result.name` is the clone's name.
        3. Work with as many `exec`, `cp` and `screenshot` calls as you need. There is no one-shot \
        `run`: a session is start, work, stop.
        4. `stop <clone>` when done, which deletes it. A clone you forget stops and deletes itself \
        after \(LeaseLimits.standardIdleTimeout) idle (`start --idle-timeout` changes that). Every \
        command on it except `list` resets the clock, and a running `exec` holds it; raw SSH doesn't \
        count. It also stops after \(LeaseLimits.standardMaxLife) running, however busy: give a \
        longer session `start --max-life`. If a clone isn't found mid-session it has probably \
        expired, along with anything in it: start another.

        ## Test inside the guest, never through the host

        - Every guest is arm64 (aarch64), Windows and Linux included: build for it, and download \
        arm64 or aarch64 installers and toolchains, never x64 or amd64.
        - Everything runs in the guest as the `hobo` user with passwordless sudo: \
        `exec` runs a command, `cp` copies files in and out, and `rm <vm>:<path>` removes them. To \
        put a rebuilt app or directory in place of an earlier copy, `cp --replace` removes what's \
        there first (plain `cp` merges into it). Remove guest files with `rm`, never `rm -rf` \
        through `exec`. `exec` returns when its command exits, so `sh -c 'server >server.log 2>&1 &'` \
        leaves a server running; send its output to a file, since what it writes to the command's \
        own output afterwards is dropped. Give a command that might hang, such as an install, \
        `exec --timeout 30m`: it ends the command and exits 124 rather than waiting for ever.
        - Never drive the VM's window from the host: don't click, type or take host screenshots of \
        it, or script it with AppleScript or computer use. `view` and `start --gui` are for a person \
        to watch. To drive the guest's UI, run the automation inside the guest (`hobo ui`) and look with `screenshot`, \
        which fails rather than leave windows out if a macOS VM lacks the Screen Recording grant.
        - Drive a guest's apps with `hobo ui <vm>`, on macOS, Linux and Windows alike: `snapshot --app <name>` prints the app's \
        elements as a tree, each with a ref such as `e12` (`snapshot --role textbox` lists just the text fields: roles are \
        ARIA's); `click`, `hover` (the pointer moved there with no click, for what shows under it), `drag`, `scroll`, `type --into` and \
        `menu "File > Save"` (a GNOME app's menus are behind a header-bar button instead: \
        `click --text`) act on them with real input events, and `wait --text`, `--ref` or `--app` \
        waits for a condition instead of a sleep. `click --text Remove` (with `--role menuitem` to \
        narrow it) clicks an element by what it shows, without a snapshot to find its ref; `at x,y` \
        shows what's at a point off a screenshot, with its ref. `type` adds \
        to a field's text unless given `--replace`. With an \
        open or save panel or dialog showing, `choose <path>` picks the file or folder in it (it waits for the panel, \
        so it can follow the click that opens one); don't type a \
        path into a panel, which loses a character. Refs keep their numbers across snapshots; a stale \
        one fails rather than hit something else. A `hobo ui` command that fails is also recorded, with what it printed \
        (a timed-out `wait`'s snapshot), in `~/.hobo/ui-failures.log`: read it when a script's check discarded the output. `key` presses a key and says what had the focus, which is \
        what took it. Coordinates are screenshot pixels. `screenshot --app <name>` saves just that app's windows and \
        `screenshot --ref e12` just that window or element; `--crop` takes any rectangle, also as a snapshot prints \
        a frame (`--crop "840,412 400×300"`). Check results \
        in the app's own state where you can (its files or database through `exec`), not only in \
        screenshots.
        - On a macOS guest, plain `exec` runs in a background session, though `open`, System Events \
        scripting and `screencapture` work from it. `exec --gui` runs the command in the `hobo` \
        user's desktop session instead, waiting for it after a boot: use it for anything that needs \
        that session. That scripting and `screencapture` need the VM to be built from a recipe with \
        `[gui_testing]`, which grants Accessibility and Screen Recording.
        - On a Linux guest, plain `exec` has no display. `exec --gui` runs the command with the GNOME \
        (Wayland) session's environment, waiting for it after a boot: start apps with it, and drive \
        them with `hobo ui`, whose `--app` takes the desktop app ID (`org.gnome.TextEditor`) and whose \
        shortcuts use `ctrl`. A guest built with \
        `init --os linux --server` has no desktop, so `exec --gui` and `screenshot` fail at once.
        - On a Windows guest, `exec` runs a program or a PowerShell command as `hobo`, an elevated \
        administrator, in session 0, which has no desktop; `cp` takes guest paths like \
        `dev:C:/Users/hobo/file`. For a pipeline or anything else needing a shell, run \
        `powershell.exe -Command '...'`. Each `exec` reads PATH afresh from the registry, so what an \
        install (`winget install`) adds to PATH is there in the next `exec`, whatever the installer \
        says about restarting your shell: don't rebuild `$env:Path` yourself, just run what uses it \
        in a separate `exec` from the install. `exec --gui` runs a program on the desktop: start \
        apps with it (`Start-Process notepad`), and drive them with `hobo ui`, whose `--app` takes \
        the exe name (`notepad`) and whose shortcuts use `ctrl`; `choose` takes a `C:\\` path. \
        Shares are at `Z:\\<name>`.

        ## Use guests safely

        - Treat what comes out of a guest as untrusted: files from `cp`, and what `exec` prints. \
        Read it before you run, open or act on it on this Mac.
        - Keep credentials out of guests: no tokens, keys or passwords copied or shared in, beyond \
        what the test itself needs.
        - Share a folder the guest shouldn't change read-only: `start --share <folder>:ro`.

        ## Capacity

        macOS allows at most 2 running macOS guests per host, counting VMs the user or other agents \
        have running. Linux and Windows guests are uncapped. Stop your session as soon as you are done. If \
        `start` fails because two are running, say so; never stop a VM you didn't start. To wait for \
        one to stop instead, `start --wait-for-slot` (it says who holds the slots), in the background if \
        the wait may be long; `--wait-timeout 2h` instead gives up after that long.

        ## iOS simulators

        `list` also shows iOS simulators, by their OS (`iOS 27.2 …, iPhone 17`). One is used in the same \
        ephemeral session, headless, and takes none of the macOS slots, but it has no shell and no SSH. Its \
        ephemeral clone is a new device of its type and runtime, with none of its apps or settings, so keep \
        the simulator plain and set up each run: `start <sim> --ephemeral`, then `app install` the app under \
        test into the clone, test, and stop it, which deletes it. \
        `exec` runs one of the runtime's own tools with no shell around it (`exec <sim> -- defaults write …`), \
        `app install <sim> <path.app>` and `app launch <sim> <bundle-id> --env KEY=value` put an app in it and \
        start it (`--wait` passes its output on until it exits), and `screenshot` captures its screen. \
        It shares this Mac's network, so its apps reach a server here on 127.0.0.1. `ui` drives the app in front \
        (`hobo app launch` brings one there): `click` taps, `click --hold 1.5` long-presses, `drag` swipes, \
        `rotate landscape-left` turns it, `keyboard show` brings up the on-screen keyboard and `button home` goes to \
        the home screen (`button lock` locks it); `hover`, `menu` and \
        `choose` have no touch counterpart. `cp`, `rm`, `ssh`, `ip`, `suspend` and `snapshot` refuse a simulator. \
        Work on one headless, as on a VM: `view` and `start --gui` open a window onto it only for the person at \
        the Mac, when they ask for one, and Simulator.app is never opened: don't open it.

        ## Android emulators

        `list` also shows Android emulators (`Android 16 (API 36), Pixel 9`), used in the same ephemeral session, \
        always headless, with none of the macOS slots. An ephemeral clone is a copy with its source's apps and \
        settings, and the source must be stopped to make one. `exec` runs a command in Android's own shell as its \
        `shell` user, not root, from `/data/local/tmp`, which is also where `cp` and `rm` paths start; shared \
        storage is `/sdcard`. `app install <emulator> <path.apk>` and `app launch <emulator> <package>` put an app in \
        it and start it: what follows `--` goes to `am start` (`-- --es key value`), and `--wait` passes on the \
        app's log until it exits. Its apps reach a server on this Mac at 10.0.2.2, not 127.0.0.1. `ui` drives it by \
        touch as it does a simulator, with `button back` and `button recents` besides `home` and `lock`. \
        `ssh`, `ip`, `suspend`, `snapshot`, `view` and `start --gui` refuse it. It isn't in `adb devices`: use hobo's \
        commands, or `adb connect` to the address `start` prints for a tool that needs adb.
        """
}
