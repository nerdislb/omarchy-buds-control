pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Bluetooth
import qs.Commons
import Quickshell.Hyprland

// One engine-wide controller, including replacement bars whose scoped shell API
// deliberately cannot retrieve a plugin's service. Lifetime follows widget users.
Item {
    id: root
    property int users: 0
    property var views: []
    property int openPanels: 0
    property var devices: []
    property string selectedPath: ""
    property string backend: ""
    property string version: ""
    property bool backendAvailable: false
    property string message: ""
    property string errorText: ""
    property string actionText: ""
    property bool actionFailed: false
    property bool refreshQueued: false
    property string operation: ""
    property var reply: null
    property bool inFlight: false
    property string watchPath: ""
    property double retryWatchAfter: 0
    readonly property bool displaysOn: typeof Compositor === "undefined" || Compositor.displaysOn !== false
    onDisplaysOnChanged: {
        if (!displaysOn) stopWatch();
        else if (users > 0) debounce.restart();
    }
    readonly property bool busy: inFlight
    readonly property var device: devices.find(d => d.path === selectedPath) || devices[0] || null
    readonly property bool connected: device !== null
    readonly property bool controlsAvailable: connected && device.state.toggle1Visible === true && device.modes.length > 0
    readonly property int currentMode: controlsAvailable ? Number(device.state.toggle1State || 0) : 0
    readonly property string helper: Qt.resolvedUrl("../budsctl.py").toString().replace(/^file:\/\//, "")

    function attach(view) {
        if (views.indexOf(view) >= 0) return;
        views = views.concat([view]);
        users = views.length;
        if (users === 1) refresh();
    }
    function detach(view) {
        views = views.filter(v => v !== view);
        users = views.length;
        if (users === 0) { stopWatch(); refreshQueued = false; worker.running = false; inFlight = false; debounce.stop(); }
    }
    function panelOpened() { openPanels++; if (!watchPath) refresh(); }
    function panelClosed() { openPanels = Math.max(0, openPanels - 1); }
    function focusedView() {
        const name = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name : "";
        return views.find(v => v && v.screenName === name) || views[0] || null;
    }
    function showView(toggle) {
        const view = focusedView();
        if (!view) return;
        for (const other of views) if (other && other !== view) other.close();
        if (toggle) view.toggle(); else view.open();
    }
    IpcHandler {
        target: "io.github.nerdislb.buds-control"
        enabled: root.users > 0
        function open(): void { root.showView(false); }
        function show(): void { root.showView(false); }
        function toggle(): void { root.showView(true); }
        function close(): void { for (const view of root.views) if (view) view.close(); }
        function hide(): void { for (const view of root.views) if (view) view.close(); }
        function refresh(): void { root.refresh(); }
        function status(): string {
            return JSON.stringify({instances: root.users, openPanels: root.openPanels,
                busy: root.busy, connected: root.connected, backend: root.backend, mode: root.currentMode});
        }
    }
    function modeLabel(value) {
        const option = device ? device.modes.find(m => Number(m.value) === Number(value)) : null;
        return option ? String(option.label) : (connected ? "Unknown mode" : "Disconnected");
    }
    function selectNext() {
        if (!busy && devices.length > 1) {
            selectedPath = devices[(devices.indexOf(device) + 1) % devices.length].path;
            actionText = "";
        }
    }
    function start(args, kind) {
        stopWatch();
        inFlight = true;
        operation = kind;
        reply = null;
        worker.command = ["python3", decodeURIComponent(helper)].concat(args);
        worker.running = true;
    }
    function refresh() {
        if (users < 1) return;
        if (inFlight) { refreshQueued = true; return; }
        refreshQueued = false;
        start(["status"], "status");
    }
    function stopWatch() {
        watchPath = "";
        firstReport.stop();
        reader.running = false;
    }
    function startWatch(path) {
        if (!displaysOn || users < 1 || refreshQueued || Date.now() < retryWatchAfter || device?.path !== path) return;
        watchPath = path;
        reader.command = ["python3", decodeURIComponent(helper), "watch", path];
        reader.running = true;
        firstReport.restart();
    }
    function runtimeReport(line) {
        if (!watchPath || device?.path !== watchPath) return;
        let frame;
        try { frame = JSON.parse(line); } catch (e) { return; }
        if (!frame || typeof frame !== "object") return;
        const state = Object.assign({}, device.state);
        const batteries = Array.isArray(frame.batteries) && frame.batteries.length === 3;
        const placement = Array.isArray(frame.inCase) && frame.inCase.length === 2
            && frame.inCase.every(value => typeof value === "boolean");
        if (batteries) {
            let levels = [];
            for (let i = 0; i < 3; i++) {
                const item = frame.batteries[i];
                const known = Array.isArray(item) && Number.isInteger(item[0]) && item[0] >= 0 && item[0] <= 100
                    && ["charging", "discharging", "unknown"].includes(item[1]);
                const key = "battery" + (i + 1);
                state[key + "Level"] = known ? item[0] : 0;
                state[key + "Status"] = known ? item[1] : "not-reported";
                if (known && i < 2) levels.push(item[0]);
            }
            state.computedBatteryLevel = levels.length ? Math.min(...levels) : null;
        }
        if (placement) {
            state.battery1InCase = frame.inCase[0];
            state.battery2InCase = frame.inCase[1];
        }
        const mode = ["", "off", "aware", "active", "adaptive"].indexOf(frame.anc);
        if (mode > 0) state.toggle1State = mode;
        if (!batteries && !placement && mode < 1) return;
        devices = devices.map(d => d.path === watchPath ? Object.assign({}, d, {state: state}) : d);
        if (batteries || placement) firstReport.stop();
        if (placement && frame.inCase.every(value => value)) stopWatch();
    }
    function setMode(value) {
        if (inFlight || !controlsAvailable || !device.modes.some(m => Number(m.value) === Number(value)) || Number(value) === currentMode) return;
        actionFailed = false;
        actionText = "Applying " + modeLabel(value) + "…";
        actionClear.stop();
        start(["mode", String(device.path), String(value)], "mode");
    }
    function parseReply(text) {
        try { reply = JSON.parse(text); }
        catch (e) { reply = {ok: false, error: "The headset backend returned unreadable data."}; }
    }
    function finish(code) {
        inFlight = false;
        const result = reply || {ok: false, error: "The headset backend stopped without a response."};
        const ok = code === 0 && result.ok === true;
        if (operation === "status") {
            devices = ok && Array.isArray(result.devices) ? result.devices.filter(d => d && typeof d.path === "string" && d.state && Array.isArray(d.modes)) : [];
            backendAvailable = result.available === true;
            backend = String(result.backend || "");
            version = String(result.version || "");
            message = String(result.message || "");
            errorText = ok ? "" : String(result.error || "Unable to read headset status.");
            if (ok && backend === "pbpctrl" && result.watchPath) startWatch(result.watchPath);
        } else {
            actionFailed = !ok;
            actionText = ok ? (result.confirmed === true ? "Noise control confirmed." : "Request sent; waiting for the headset to report its mode.") : String(result.error || "The mode could not be changed.");
            actionClear.restart();
            refreshQueued = true;
        }
        if (refreshQueued && users > 0) Qt.callLater(refresh);
    }
    Process {
        id: reader
        stdout: SplitParser { onRead: line => root.runtimeReport(line) }
        onExited: {
            if (!root.watchPath) return;
            root.stopWatch();
            root.retryWatchAfter = Date.now() + 60000;
        }
    }
    Timer {
        id: firstReport
        interval: 12000
        onTriggered: {
            root.stopWatch();
            root.retryWatchAfter = Date.now() + 60000;
        }
    }
    Process {
        // Hand Maestro to BudsLink if it takes ownership during a quiet stream.
        running: root.watchPath !== ""
        command: ["dbus-monitor", "--session", "--profile",
            "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='io.github.maniacx.BudsLink'"]
        stdout: SplitParser { onRead: line => { if (line.includes("NameOwnerChanged")) debounce.restart(); } }
    }
    Process {
        id: worker
        stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.parseReply(text) }
        onExited: code => root.finish(code)
    }
    Timer {
        interval: 45000
        running: root.inFlight
        onTriggered: {
            root.reply = {ok: false, error: "The headset operation timed out. Refresh to retry."};
            worker.running = false;
        }
    }
    // BlueZ signals (below) still refresh on (dis)connects; the periodic poll
    // rests while every screen is dark (Compositor.displaysOn; a shell
    // without it counts as always awake).
    Timer {
        interval: root.openPanels > 0 || !root.connected ? 15000 : 60000
        running: root.users > 0 && root.displaysOn && !root.watchPath
        repeat: true
        onTriggered: root.refresh()
    }
    Timer { id: actionClear; interval: 8000; onTriggered: root.actionText = "" }
    Timer { id: debounce; interval: 500; onTriggered: root.refresh() }
    // Connects and disconnects come from Quickshell's own BlueZ client. A
    // dbus-monitor on org.bluez forwarded every RSSI update while any program
    // kept a Bluetooth scan open: hundreds of lines a second into a parser
    // that only wanted "Connected".
    Instantiator {
        active: root.users > 0
        model: Bluetooth.devices
        delegate: Connections {
            target: modelData
            function onConnectedChanged() { debounce.restart() }
        }
    }
    Process {
        running: root.users > 0 && root.backend === "budslink"
        command: ["dbus-monitor", "--session", "type='signal',path_namespace='/io/github/maniacx/BudsLink'"]
        stdout: SplitParser { onRead: debounce.restart() }
    }
}
