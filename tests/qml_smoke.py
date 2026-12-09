#!/usr/bin/env python3
"""Test real QML singleton attach/detach with a mocked helper, without device I/O."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
omarchy = Path(os.environ.get('OMARCHY_PATH', '/usr/share/omarchy'))
with tempfile.TemporaryDirectory(prefix='buds-qml-test-') as directory:
    root = Path(directory)
    for name in ('Commons', 'Ui'):
        (root/name).symlink_to(omarchy/'shell'/name)
    plugin = root/'Plugin'
    plugin.mkdir()
    shutil.copy2(repo/'BarWidget.qml', plugin/'BarWidget.qml')
    shutil.copytree(repo/'backend', plugin/'backend')
    (plugin/'budsctl.py').write_text('''import json, sys, time
from pathlib import Path
log = Path(__file__).with_suffix(".calls")
with log.open("a") as out:
    print(sys.argv[1], file=out)
time.sleep(0.1)
path = "pixel:00:11:22:33:44:55"
if sys.argv[1] == "watch":
    for docked, case in (([False, True], [45, "unknown"]), ([False, False], None), ([True, True], [45, "unknown"])):
        print(json.dumps({"batteries": [[0, "discharging"], [85, "charging"], case], "inCase": docked}), flush=True)
        time.sleep(1)
    time.sleep(10)
elif "watch" in log.read_text().splitlines():
    print(json.dumps({"ok":True, "backend":"mock", "devices":[]}))
else:
    print(json.dumps({"ok":True, "backend":"pbpctrl", "watchPath":path,
          "devices":[{"path":path, "alias":"Buds", "state":{}, "modes":[]}]}))
''')
    # Use the preview's complete bar facade, but no windows or synthetic service.
    preview = (repo/'tests/Preview.qml').read_text()
    facade = preview[preview.index('    QtObject {\n        id: fakeBar'):preview.index('    PanelWindow {')]
    qml = '''import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import "Plugin" as Plugin
import "Plugin/backend" as Backend
ShellRoot {
    id: test
    property int phase: 0
    function check(condition, message) {
        if (!condition) { console.error("BUDS_SMOKE_FAIL", message); Qt.quit(); }
    }
''' + facade + '''
    Loader { id: first; sourceComponent: Component { Plugin.BarWidget { bar: fakeBar } } }
    Loader { id: second; sourceComponent: Component { Plugin.BarWidget { bar: fakeBar } } }
    Timer {
        running: true; repeat: true; interval: 200
        onTriggered: {
            const service = Backend.BudsService;
            if (test.phase === 0) {
                if (service.device?.state.battery2InCase !== true) return;
                test.check(service.users === 2 && service.watchPath !== "", "shared reader did not start");
                test.check(service.device.state.computedBatteryLevel === 0, "zero charge lost");
                service.panelOpened();
                test.check(!service.busy && service.watchPath !== "", "opening a panel restarted reader");
                service.panelClosed();
                first.active = false;
            } else if (test.phase === 1) {
                if (service.device?.state.battery2InCase !== false) return;
                test.check(service.users === 1 && service.watchPath !== "", "first detach stopped reader");
                test.check(service.device.state.battery3Status === "not-reported", "stale case reading");
            } else if (test.phase === 2) {
                if (service.watchPath !== "") return;
                test.check(service.device?.state.battery1InCase === true, "docked report lost");
                service.refresh(); service.refresh();
                test.check(service.busy && service.refreshQueued, "refresh not serialized");
            } else if (test.phase === 3) {
                if (service.busy || service.refreshQueued) return;
                test.check(service.backend === "mock" && !service.watchPath, "legacy polling fallback failed");
                service.refresh();
                second.active = false;
            } else {
                test.check(service.users === 0 && !service.busy, "last detach did not stop worker");
                console.log("BUDS_SMOKE_OK: shared stream, dock release, polling fallback, last-user shutdown");
                Qt.quit();
            }
            test.phase++;
        }
    }
}
'''
    (root/'shell.qml').write_text(qml)
    result = subprocess.run(['quickshell', '-p', str(root), '--no-color'], capture_output=True, text=True, timeout=12)
    output = result.stdout + result.stderr
    print(output)
    if result.returncode or 'BUDS_SMOKE_OK' not in output or 'BUDS_SMOKE_FAIL' in output or 'TypeError' in output or 'ReferenceError' in output:
        raise SystemExit(1)
    assert (plugin/"budsctl.calls").read_text().splitlines().count("watch") == 1
