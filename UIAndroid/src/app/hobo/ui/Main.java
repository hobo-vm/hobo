package app.hobo.ui;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.app.UiAutomation;
import android.content.ClipData;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Point;
import android.graphics.Rect;
import android.graphics.Region;
import android.hardware.display.DisplayManager;
import android.os.Build;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.SystemClock;
import android.view.Display;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeoutException;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/**
 * hobo ui's backend in an Android emulator: run by app_process as the shell user, as Android's own
 * uiautomator is, with nothing installed. It answers the requests hobo's RemoteBackend sends, a line
 * of JSON each way on stdin and stdout: {"op": …} in, {"ok": …} or {"error": …} out.
 *
 * It lives for one hobo ui command, which costs little (it answers within 0.2 s of its start) and
 * lets go of Android's accessibility in between: one UiAutomation can be connected at a time, and an
 * instrumented test (Gradle's connectedAndroidTest) needs it.
 */
public final class Main {
    /** How long the screen must be quiet to count as settled, and how long to wait for that. */
    private static final long QUIET_MS = 100, SETTLE_MS = 2000;
    /** How long a launch may leave no window with the focus. */
    private static final long FOCUS_MS = 3000;
    /** A drag moves at the screen's own rate, and holds still before it lifts so nothing flings. */
    private static final long FRAME_MS = 16, DRAG_REST_MS = 200;
    private static final int LINE_DP = 48;

    private final Context context;
    private final Looper looper;
    private UiAutomation automation;
    private final Map<Object, Integer> ids = new HashMap<>();
    private final List<Object> elements = new ArrayList<>();
    private final Map<String, Integer> pids = new LinkedHashMap<>();

    private Main(Context context, Looper looper) {
        this.context = context;
        this.looper = looper;
    }

    public static void main(String[] arguments) throws Exception {
        // Only answers go to stdout: anything the framework prints would be taken for one.
        PrintStream answers = System.out;
        System.setOut(System.err);
        Looper.prepareMainLooper();
        HandlerThread thread = new HandlerThread("hobo-ui");
        thread.start();
        Main main = new Main(systemContext(), thread.getLooper());
        BufferedReader requests = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        String line;
        while ((line = requests.readLine()) != null) {
            JSONObject answer = new JSONObject();
            try {
                Object ok = main.answer(new JSONObject(line));
                answer.put("ok", ok == null ? JSONObject.NULL : ok);
            } catch (Throwable error) {
                Throwable cause = error instanceof InvocationTargetException && error.getCause() != null ? error.getCause() : error;
                String message = cause instanceof Failure ? cause.getMessage() : cause.toString();
                answer = new JSONObject().put("error", message);
            }
            answers.write((answer + "\n").getBytes(StandardCharsets.UTF_8));
            answers.flush();
        }
        main.disconnect();
        System.exit(0);
    }

    private static final class Failure extends Exception {
        Failure(String message) { super(message); }
    }

    // MARK: The system

    private static Context systemContext() throws Exception {
        Class<?> activityThread = Class.forName("android.app.ActivityThread");
        Object thread = activityThread.getMethod("systemMain").invoke(null);
        return (Context) activityThread.getMethod("getSystemContext").invoke(thread);
    }

    private void connect() throws Exception {
        Class<?> connection = Class.forName("android.app.UiAutomationConnection");
        Class<?> connectionType = Class.forName("android.app.IUiAutomationConnection");
        UiAutomation made = UiAutomation.class.getDeclaredConstructor(Looper.class, connectionType)
            .newInstance(looper, connection.getDeclaredConstructor().newInstance());
        try {
            // Leaves the accessibility services someone turned on running beside it.
            UiAutomation.class.getMethod("connect", int.class).invoke(made, UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES);
        } catch (InvocationTargetException error) {
            throw new Failure("Android wouldn't give hobo ui its accessibility; is an instrumented test or uiautomator running? (" + error.getCause() + ")");
        }
        automation = made;
        AccessibilityServiceInfo info = made.getServiceInfo();
        info.flags |= AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS | AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
            | AccessibilityServiceInfo.FLAG_INCLUDE_NOT_IMPORTANT_VIEWS;
        made.setServiceInfo(info);
        // The system sends the windows a moment after it is asked for them.
        long deadline = SystemClock.uptimeMillis() + SETTLE_MS;
        while (made.getWindows().isEmpty() && SystemClock.uptimeMillis() < deadline) SystemClock.sleep(10);
    }

    private void disconnect() {
        if (automation == null) return;
        try {
            UiAutomation.class.getMethod("disconnect").invoke(automation);
        } catch (ReflectiveOperationException error) {
            System.err.println("disconnect: " + error);
        }
        automation = null;
    }

    private Point screen() {
        Point size = new Point();
        context.getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(size);
        return size;
    }

    private void settle() {
        try {
            automation.waitForIdle(QUIET_MS, SETTLE_MS);
        } catch (TimeoutException busy) {
            // An app that never rests, a spinner say, is read as it is.
        }
    }

    // MARK: Requests

    private Object answer(JSONObject request) throws Exception {
        String op = request.getString("op");
        if (op.equals("hello")) {
            connect();
            Point size = screen();
            return new JSONObject().put("platform", "android").put("scale", 1.0).put("screen", array(0, 0, size.x, size.y));
        }
        if (automation == null) throw new Failure("no hello before " + op);
        switch (op) {
            case "apps": return apps();
            case "tree": return tree(request.getInt("pid"));
            case "children": return children(element(request));
            case "node": return node(current(element(request)), false);
            case "parent": return node(parent(element(request)), false);
            case "app_of": return app(packageOf(element(request)));
            case "at": return node(at(request.getDouble("x"), request.getDouble("y")), false);
            case "raise": return null;
            case "windows": settle(); return windows();
            case "open_menu": return null;
            case "press": press(element(request)); return null;
            case "scroll_to": return scrollTo(element(request));
            case "click":
                for (int i = 0; i < Math.max(1, request.optInt("count", 1)); i++) touch(request.getDouble("x"), request.getDouble("y"), 50);
                return null;
            case "touch": touch(request.getDouble("x"), request.getDouble("y"), (long) (request.getDouble("seconds") * 1000)); return null;
            case "drag": {
                JSONArray from = request.getJSONArray("from"), to = request.getJSONArray("to");
                drag(from.getDouble(0), from.getDouble(1), to.getDouble(0), to.getDouble(1));
                return null;
            }
            case "scroll": scroll(request); return null;
            case "key": key(request.getString("key"), request.getJSONArray("mods")); return null;
            case "can_type": return strokes(request.getString("text")) != null;
            case "type": type(request.getString("text")); return null;
            case "paste": paste(request.getString("text")); return null;
            case "button": button(request.getString("button"), (long) (request.getDouble("seconds") * 1000), request.getInt("count")); return null;
            default: throw new Failure("no such request: " + op);
        }
    }

    // MARK: Apps and windows

    /** The windows on the screen, the topmost first. */
    private List<AccessibilityWindowInfo> onScreen() {
        return automation.getWindows();
    }

    private static String packageOf(Object element) {
        AccessibilityNodeInfo node = element instanceof AccessibilityWindowInfo ? ((AccessibilityWindowInfo) element).getRoot() : (AccessibilityNodeInfo) element;
        return node == null || node.getPackageName() == null ? null : node.getPackageName().toString();
    }

    private JSONObject apps() throws JSONException {
        List<AccessibilityWindowInfo> windows = onScreen();
        // While one app gives way to another, as just after a launch, no window has the focus.
        long deadline = SystemClock.uptimeMillis() + FOCUS_MS;
        while (!hasFocus(windows) && SystemClock.uptimeMillis() < deadline) {
            SystemClock.sleep(50);
            windows = onScreen();
        }
        JSONArray apps = new JSONArray();
        Map<String, Boolean> seen = new LinkedHashMap<>();
        String front = null, active = null;
        for (AccessibilityWindowInfo window : windows) {
            String name = packageOf(window);
            if (name == null) continue;
            if (seen.put(name, true) == null) apps.put(app(name));
            if (window.isFocused() && front == null) front = name;
            if (window.isActive() && active == null) active = name;
        }
        if (front == null) front = active;
        return new JSONObject().put("apps", apps).put("focused", front == null ? JSONObject.NULL : (Object) pid(front));
    }

    private static boolean hasFocus(List<AccessibilityWindowInfo> windows) {
        for (AccessibilityWindowInfo window : windows) {
            if (window.isFocused()) return true;
        }
        return false;
    }

    private JSONObject app(String name) throws JSONException {
        if (name == null) return null;
        String label = name;
        try {
            PackageManager packages = context.getPackageManager();
            ApplicationInfo info = packages.getApplicationInfo(name, 0);
            label = packages.getApplicationLabel(info).toString();
        } catch (PackageManager.NameNotFoundException none) {
            // Its package name will do.
        }
        return new JSONObject().put("name", label).put("id", name).put("pid", pid(name));
    }

    /**
     * The app's process: the one named as its package is, else one named after it (pkg:service), else
     * a number below zero standing for the package, since hobo tells apps apart by theirs.
     */
    private int pid(String name) {
        Integer known = pids.get(name);
        if (known != null) return known;
        int found = -1000 - pids.size();
        String[] processes = new File("/proc").list((directory, entry) -> Character.isDigit(entry.charAt(0)));
        for (String process : processes == null ? new String[0] : processes) {
            String command = commandOf(process);
            if (command.equals(name)) {
                found = Integer.parseInt(process);
                break;
            }
            if (found < 0 && command.startsWith(name + ":")) found = Integer.parseInt(process);
        }
        pids.put(name, found);
        return found;
    }

    private static String commandOf(String process) {
        byte[] bytes = new byte[256];
        try (FileInputStream in = new FileInputStream("/proc/" + process + "/cmdline")) {
            int count = in.read(bytes), end = 0;
            while (end < count && bytes[end] != 0) end++;
            return new String(bytes, 0, end, StandardCharsets.UTF_8);
        } catch (java.io.IOException gone) {
            return "";
        }
    }

    private JSONArray windows() throws JSONException {
        JSONArray windows = new JSONArray();
        for (AccessibilityWindowInfo window : onScreen()) {
            Rect bounds = new Rect();
            window.getBoundsInScreen(bounds);
            windows.put(new JSONObject().put("id", window.getId()).put("bounds", array(bounds)));
        }
        return windows;
    }

    // MARK: Elements

    private int id(Object element) {
        Integer known = ids.get(element);
        if (known != null) return known;
        elements.add(element);
        ids.put(element, elements.size());
        return elements.size();
    }

    private Object element(JSONObject request) throws Exception {
        int id = request.getInt("id");
        if (id < 1 || id > elements.size()) throw new Failure("no element " + id);
        Object element = elements.get(id - 1);
        // An app's own element is its package's name.
        return element;
    }

    /** The element as it is now; null once it has gone. */
    private Object current(Object element) {
        if (element instanceof AccessibilityNodeInfo) return ((AccessibilityNodeInfo) element).refresh() ? element : null;
        if (element instanceof AccessibilityWindowInfo) {
            for (AccessibilityWindowInfo window : onScreen()) if (window.equals(element)) return window;
            return null;
        }
        return element;
    }

    private JSONObject tree(int pid) throws Exception {
        for (Map.Entry<String, Integer> app : pids.entrySet()) {
            if (app.getValue() == pid) return node(app.getKey(), true);
        }
        throw new Failure("no app " + pid + " on the screen");
    }

    private List<Object> childrenOf(Object element) {
        List<Object> children = new ArrayList<>();
        if (element instanceof String) {
            for (AccessibilityWindowInfo window : onScreen()) if (element.equals(packageOf(window))) children.add(window);
        } else if (element instanceof AccessibilityWindowInfo) {
            AccessibilityNodeInfo root = ((AccessibilityWindowInfo) element).getRoot();
            if (root != null) children.add(root);
        } else {
            AccessibilityNodeInfo node = (AccessibilityNodeInfo) element;
            for (int i = 0; i < node.getChildCount(); i++) {
                AccessibilityNodeInfo child = node.getChild(i);
                // What no one can see isn't there for a person: a page behind the one showing.
                if (child != null && child.isVisibleToUser()) children.add(child);
            }
        }
        return children;
    }

    private JSONArray children(Object element) throws JSONException {
        JSONArray children = new JSONArray();
        for (Object child : childrenOf(element)) children.put(node(child, true));
        return children;
    }

    private Object parent(Object element) {
        if (element instanceof String) return null;
        if (element instanceof AccessibilityWindowInfo) return packageOf(element);
        AccessibilityNodeInfo node = (AccessibilityNodeInfo) element;
        AccessibilityNodeInfo parent = node.getParent();
        return parent != null ? parent : node.getWindow();
    }

    private JSONObject node(Object element, boolean deep) throws JSONException {
        if (element == null) return null;
        JSONObject json = new JSONObject().put("id", id(element));
        if (element instanceof String) {
            json.put("role", "application").put("title", app((String) element).getString("name"));
        } else if (element instanceof AccessibilityWindowInfo) {
            AccessibilityWindowInfo window = (AccessibilityWindowInfo) element;
            Rect bounds = new Rect();
            window.getBoundsInScreen(bounds);
            json.put("role", "window").put("frame", array(bounds)).put("title", text(window.getTitle()));
        } else {
            describe((AccessibilityNodeInfo) element, json);
        }
        if (deep) json.put("children", children(element));
        return json;
    }

    private static void describe(AccessibilityNodeInfo node, JSONObject json) throws JSONException {
        Rect bounds = new Rect();
        node.getBoundsInScreen(bounds);
        String type = text(node.getClassName());
        json.put("role", type == null ? "android.view.View" : type).put("frame", array(bounds));
        if (node.isPassword()) json.put("subrole", "password");
        else if (node.isScrollable()) json.put("subrole", "scrollable");
        else if (Build.VERSION.SDK_INT >= 28 && node.isHeading()) json.put("subrole", "heading");
        String name = node.getViewIdResourceName();
        // com.example:id/save is the app's own "save". A layout's name says how the screen was built
        // and nothing of what's on it, so one that does nothing itself goes without, and a snapshot
        // folds it away. A Compose test tag, with no package before it, was put there to be found.
        boolean layout = node.getChildCount() > 0 && !node.isClickable() && !node.isLongClickable() && !node.isScrollable()
            && text(node.getText()) == null && text(node.getContentDescription()) == null;
        if (name != null && !(layout && name.contains(":id/"))) json.put("identifier", name.substring(name.indexOf('/') + 1));
        boolean hint = node.isShowingHintText();
        String text = hint ? null : text(node.getText());
        String label = text(node.getContentDescription());
        if (label == null) label = text(node.getHintText());
        // A field's text is its value, which changes as it's typed in; any other element's names it.
        json.put(node.isEditable() ? "value" : "title", text).put("label", label);
        if (!node.isEditable() && Build.VERSION.SDK_INT >= 30) json.put("value", text(node.getStateDescription()));
        json.put("enabled", node.isEnabled()).put("focused", node.isFocused()).put("selected", node.isSelected());
        if (node.isCheckable()) json.put("checked", node.isChecked());
    }

    private static String text(CharSequence text) { return text == null ? null : text.toString(); }

    private static JSONArray array(Rect rect) throws JSONException {
        return array(rect.left, rect.top, Math.max(0, rect.width()), Math.max(0, rect.height()));
    }

    private static JSONArray array(double x, double y, double width, double height) throws JSONException {
        return new JSONArray().put(x).put(y).put(width).put(height);
    }

    /** The element a touch at the point reaches: the deepest in the topmost window that takes touches there. */
    private Object at(double x, double y) {
        for (AccessibilityWindowInfo window : onScreen()) {
            Rect bounds = new Rect();
            window.getBoundsInScreen(bounds);
            boolean inside = bounds.contains((int) x, (int) y);
            if (inside && Build.VERSION.SDK_INT >= 33) {
                Region region = new Region();
                window.getRegionInScreen(region);
                inside = region.contains((int) x, (int) y);
            }
            AccessibilityNodeInfo root = inside ? window.getRoot() : null;
            if (root != null) return deepest(root, (int) x, (int) y);
        }
        return null;
    }

    private Object deepest(AccessibilityNodeInfo node, int x, int y) {
        AccessibilityNodeInfo over = null;
        for (Object element : childrenOf(node)) {
            AccessibilityNodeInfo child = (AccessibilityNodeInfo) element;
            Rect bounds = new Rect();
            child.getBoundsInScreen(bounds);
            // The last drawn is on top.
            if (bounds.contains(x, y) && (over == null || child.getDrawingOrder() >= over.getDrawingOrder())) over = child;
        }
        return over == null ? node : deepest(over, x, y);
    }

    private void press(Object element) throws Failure {
        AccessibilityNodeInfo node = element instanceof AccessibilityNodeInfo ? (AccessibilityNodeInfo) element : null;
        // A row's text is pressed through the row.
        while (node != null && !node.isClickable()) node = node.getParent();
        if (node == null || !node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) throw new Failure("it took no press");
    }

    private boolean scrollTo(Object element) {
        return element instanceof AccessibilityNodeInfo
            && ((AccessibilityNodeInfo) element).performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SHOW_ON_SCREEN.getId());
    }

    // MARK: Touch

    private void inject(InputEvent event) throws Failure {
        if (!automation.injectInputEvent(event, true)) throw new Failure("Android didn't take the input");
    }

    private void finger(long down, int action, double x, double y) throws Failure {
        MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, (float) x, (float) y, 0);
        event.setSource(InputDevice.SOURCE_TOUCHSCREEN);
        inject(event);
        event.recycle();
    }

    private void touch(double x, double y, long hold) throws Failure {
        long down = SystemClock.uptimeMillis();
        finger(down, MotionEvent.ACTION_DOWN, x, y);
        SystemClock.sleep(hold);
        finger(down, MotionEvent.ACTION_UP, x, y);
    }

    private void drag(double fromX, double fromY, double toX, double toY) throws Failure {
        double density = context.getResources().getDisplayMetrics().density;
        double distance = Math.hypot(toX - fromX, toY - fromY) / density;
        long duration = (long) Math.min(Math.max(distance / 400, 0.3), 1) * 1000;
        if (duration == 0) duration = 300;
        long down = SystemClock.uptimeMillis();
        finger(down, MotionEvent.ACTION_DOWN, fromX, fromY);
        for (long now = 0; now < duration; now = SystemClock.uptimeMillis() - down) {
            // Fast at first, slowing to a stop where it ends.
            double part = 1 - Math.pow(1 - (double) now / duration, 3);
            finger(down, MotionEvent.ACTION_MOVE, fromX + (toX - fromX) * part, fromY + (toY - fromY) * part);
            SystemClock.sleep(FRAME_MS);
        }
        for (long rest = 0; rest < DRAG_REST_MS; rest += FRAME_MS) {
            finger(down, MotionEvent.ACTION_MOVE, toX, toY);
            SystemClock.sleep(FRAME_MS);
        }
        finger(down, MotionEvent.ACTION_UP, toX, toY);
    }

    /** A swipe the other way, as content follows the finger, kept inside the screen. */
    private void scroll(JSONObject request) throws Exception {
        double x = request.getDouble("x"), y = request.getDouble("y");
        double density = context.getResources().getDisplayMetrics().density;
        double distance = request.has("distance") ? request.getDouble("distance") : request.getInt("lines") * LINE_DP * density;
        String direction = request.getString("direction");
        double dx = direction.equals("left") ? distance : direction.equals("right") ? -distance : 0;
        double dy = direction.equals("up") ? distance : direction.equals("down") ? -distance : 0;
        Point size = screen();
        double inset = 8 * density;
        drag(x, y, Math.min(Math.max(x + dx, inset), size.x - inset), Math.min(Math.max(y + dy, inset), size.y - inset));
    }

    // MARK: Keys

    private static final Map<String, Integer> KEYS = new HashMap<>();

    static {
        for (char letter = 'a'; letter <= 'z'; letter++) KEYS.put(String.valueOf(letter), KeyEvent.KEYCODE_A + letter - 'a');
        for (char digit = '0'; digit <= '9'; digit++) KEYS.put(String.valueOf(digit), KeyEvent.KEYCODE_0 + digit - '0');
        for (int number = 1; number <= 12; number++) KEYS.put("f" + number, KeyEvent.KEYCODE_F1 + number - 1);
        Object[] rest = {
            "return", KeyEvent.KEYCODE_ENTER, "escape", KeyEvent.KEYCODE_ESCAPE, "delete", KeyEvent.KEYCODE_DEL,
            "forwarddelete", KeyEvent.KEYCODE_FORWARD_DEL, "tab", KeyEvent.KEYCODE_TAB, "space", KeyEvent.KEYCODE_SPACE,
            "-", KeyEvent.KEYCODE_MINUS, "=", KeyEvent.KEYCODE_EQUALS, "[", KeyEvent.KEYCODE_LEFT_BRACKET, "]", KeyEvent.KEYCODE_RIGHT_BRACKET,
            "\\", KeyEvent.KEYCODE_BACKSLASH, ";", KeyEvent.KEYCODE_SEMICOLON, "'", KeyEvent.KEYCODE_APOSTROPHE, "`", KeyEvent.KEYCODE_GRAVE,
            ",", KeyEvent.KEYCODE_COMMA, ".", KeyEvent.KEYCODE_PERIOD, "/", KeyEvent.KEYCODE_SLASH,
            "home", KeyEvent.KEYCODE_MOVE_HOME, "end", KeyEvent.KEYCODE_MOVE_END, "pageup", KeyEvent.KEYCODE_PAGE_UP, "pagedown", KeyEvent.KEYCODE_PAGE_DOWN,
            "left", KeyEvent.KEYCODE_DPAD_LEFT, "right", KeyEvent.KEYCODE_DPAD_RIGHT, "up", KeyEvent.KEYCODE_DPAD_UP, "down", KeyEvent.KEYCODE_DPAD_DOWN,
        };
        for (int i = 0; i < rest.length; i += 2) KEYS.put((String) rest[i], (Integer) rest[i + 1]);
    }

    private void press(long down, int action, int code, int meta, int repeat) throws Failure {
        inject(new KeyEvent(
            down, SystemClock.uptimeMillis(), action, code, repeat, meta, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD
        ));
    }

    private void key(String name, JSONArray modifiers) throws Exception {
        Integer code = KEYS.get(name);
        if (code == null) throw new Failure("no key " + name);
        int meta = 0;
        List<Integer> held = new ArrayList<>();
        for (int i = 0; i < modifiers.length(); i++) {
            switch (modifiers.getString(i)) {
                case "shift": held.add(KeyEvent.KEYCODE_SHIFT_LEFT); meta |= KeyEvent.META_SHIFT_ON | KeyEvent.META_SHIFT_LEFT_ON; break;
                case "control": held.add(KeyEvent.KEYCODE_CTRL_LEFT); meta |= KeyEvent.META_CTRL_ON | KeyEvent.META_CTRL_LEFT_ON; break;
                case "option": held.add(KeyEvent.KEYCODE_ALT_LEFT); meta |= KeyEvent.META_ALT_ON | KeyEvent.META_ALT_LEFT_ON; break;
                case "command": held.add(KeyEvent.KEYCODE_META_LEFT); meta |= KeyEvent.META_META_ON | KeyEvent.META_META_LEFT_ON; break;
                default: throw new Failure("no modifier " + modifiers.getString(i));
            }
        }
        long down = SystemClock.uptimeMillis();
        for (int modifier : held) press(down, KeyEvent.ACTION_DOWN, modifier, meta, 0);
        press(down, KeyEvent.ACTION_DOWN, code, meta, 0);
        press(down, KeyEvent.ACTION_UP, code, meta, 0);
        for (int i = held.size() - 1; i >= 0; i--) press(down, KeyEvent.ACTION_UP, held.get(i), 0, 0);
    }

    /** The key presses Android's own virtual keyboard types the text with; null if it has no keys for some of it. */
    private static KeyEvent[] strokes(String text) {
        return KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD).getEvents(text.toCharArray());
    }

    private void type(String text) throws Failure {
        KeyEvent[] strokes = strokes(text);
        if (strokes == null) throw new Failure("the keyboard has no keys for some of " + text);
        // Stamped as it's sent: the system drops events that look old.
        for (KeyEvent stroke : strokes) inject(KeyEvent.changeTimeRepeat(stroke, SystemClock.uptimeMillis(), 0));
    }

    private void button(String name, long hold, int count) throws Failure {
        int code;
        switch (name) {
            case "home": code = KeyEvent.KEYCODE_HOME; break;
            case "back": code = KeyEvent.KEYCODE_BACK; break;
            case "recents": code = KeyEvent.KEYCODE_APP_SWITCH; break;
            case "lock": code = KeyEvent.KEYCODE_POWER; break;
            default: throw new Failure("no button " + name);
        }
        for (int i = 0; i < count; i++) {
            if (i > 0) SystemClock.sleep(100);
            long down = SystemClock.uptimeMillis();
            press(down, KeyEvent.ACTION_DOWN, code, 0, 0);
            if (hold > 500) {
                // A key held down repeats, and the first repeat, marked so, is what makes a long press.
                SystemClock.sleep(500);
                inject(new KeyEvent(down, SystemClock.uptimeMillis(), KeyEvent.ACTION_DOWN, code, 1, 0, KeyCharacterMap.VIRTUAL_KEYBOARD, 0,
                    KeyEvent.FLAG_LONG_PRESS, InputDevice.SOURCE_KEYBOARD));
                SystemClock.sleep(hold - 500);
            } else {
                SystemClock.sleep(hold);
            }
            press(down, KeyEvent.ACTION_UP, code, 0, 0);
        }
    }

    // MARK: Clipboard

    private static Object clipboard() throws Exception {
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager").getMethod("getService", String.class).invoke(null, "clipboard");
        return Class.forName("android.content.IClipboard$Stub").getMethod("asInterface", IBinder.class).invoke(null, binder);
    }

    /**
     * Calls a clipboard method, whose parameters have grown from release to release: the clip where
     * one is wanted, the shell's package, then no attribution tag, user 0 and the default device.
     */
    private static Object callClipboard(Object clipboard, String name, ClipData clip) throws Exception {
        for (Method method : clipboard.getClass().getMethods()) {
            if (!method.getName().equals(name)) continue;
            Class<?>[] types = method.getParameterTypes();
            Object[] values = new Object[types.length];
            boolean named = false;
            for (int i = 0; i < types.length; i++) {
                if (types[i] == ClipData.class) {
                    values[i] = clip;
                } else if (types[i] == String.class) {
                    values[i] = named ? null : "com.android.shell";
                    named = true;
                } else if (types[i] == int.class) {
                    values[i] = 0;
                } else {
                    throw new Failure("this Android's clipboard isn't one hobo ui knows (" + method + ")");
                }
            }
            return method.invoke(clipboard, values);
        }
        throw new Failure("this Android's clipboard has no " + name);
    }

    /** Ctrl-V with the text on the clipboard, then what the clipboard had put back. */
    private void paste(String text) throws Exception {
        Object clipboard = clipboard();
        ClipData before = (ClipData) callClipboard(clipboard, "getPrimaryClip", null);
        ClipData clip = ClipData.newPlainText("hobo", text);
        // Keeps Android from showing what was copied over the app.
        PersistableBundle extras = new PersistableBundle();
        extras.putBoolean("com.android.systemui.SUPPRESS_CLIPBOARD_OVERLAY", true);
        clip.getDescription().setExtras(extras);
        callClipboard(clipboard, "setPrimaryClip", clip);
        try {
            press(SystemClock.uptimeMillis(), KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_PASTE, 0, 0);
            press(SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, KeyEvent.KEYCODE_PASTE, 0, 0);
            // The app reads the clipboard once the key reaches it.
            SystemClock.sleep(300);
        } finally {
            if (before != null) callClipboard(clipboard, "setPrimaryClip", before);
            else callClipboard(clipboard, "clearPrimaryClip", null);
        }
    }
}
