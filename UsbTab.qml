import QtQuick
import Quickshell
import qs.sdk

QuickActionTab {
    id: root

    property real preferredExtraLength: s(220)
    // The panel stays open while this is true.
    readonly property bool hasHoveredPopup: diskBox.isOpen || diskBox.popupHovered
        || fsBox.isOpen || fsBox.popupHovered
    property var disks: []
    property string iso: ""
    property int diskIndex: 0
    property int fsIndex: 0
    property string message: ""
    property var job: ({ state: "idle" })
    property string confirming: ""
    property bool busy: false
    property bool failed: false
    property bool polled: false
    property real jobId: 0

    readonly property bool allowed: plugin ? plugin.permissions.has("exec") : false
    property bool picking: false
    property real pickStamp: 0

    readonly property var disk: disks[diskIndex] || null
    readonly property bool flashing: job.state === "running"
    readonly property bool ready: allowed && polled && disk !== null && !busy && !flashing
    readonly property string script: plugin ? plugin.path + "/usb.py" : ""
    readonly property string statusFile: plugin ? plugin.runDir + "/flash.json" : ""
    readonly property string pickFile: plugin ? plugin.runDir + "/pick.json" : ""

    readonly property string ident: disk ? disk.size + ":" + disk.model : ""

    // Bindings can still run after the plugin object is gone.
    function s(value) {
        return plugin ? plugin.s(value) : value;
    }

    function themed(name) {
        return plugin ? plugin.theme[name] : "transparent";
    }

    function tr(key, fallback) {
        return plugin ? plugin.t(key, fallback) : fallback;
    }

    // Helper messages arrive as {key, text, arg}; anything else is shown as it is.
    function say(raw) {
        try {
            const m = JSON.parse(raw);
            return tr(m.key, m.text).replace("{x}", m.arg);
        } catch (e) {
            return raw || "";
        }
    }

    function show(text, isError) {
        message = text;
        failed = isError === true;
    }

    function call(args, done) {
        return plugin.exec(["python3", script].concat(args), done);
    }

    function refresh() {
        if (!allowed) return;
        call(["list"], (code, out, err) => {
            if (code !== 0) { show(say(err.trim()) || tr("no_python", "python3 not found"), true); return; }
            const data = JSON.parse(out);
            const oldDisk = disk ? disk.path : "";
            if (JSON.stringify(data.disks) !== JSON.stringify(disks)) {
                disks = data.disks;
                diskIndex = Math.max(0, disks.findIndex(d => d.path === oldDisk));
                diskBox.currentIndex = diskIndex;
                confirming = "";
            }
        });
    }

    function poll() {
        if (!allowed) return;
        call(["status", statusFile, pickFile], (code, out) => {
            if (code !== 0) return;
            const data = JSON.parse(out);
            let next = data.job;
            if (jobId > (next.id || next.job || 0)) {
                if (Date.now() - jobId < 30000) // the helper has not written yet
                    next = { state: "running", percent: 0, message: "" };
                else if (root.flashing)
                    next = { state: "error", message: tr("not_started", "The flash did not start.") };
            }
            const finished = root.flashing && next.state !== "running";
            job = next;
            polled = true;
            if (finished) refresh();
            if ((data.pick.stamp || 0) !== pickStamp) {
                pickStamp = data.pick.stamp || 0;
                picking = false;
                if (data.pick.error) show(say(data.pick.error), true);
            }
            if ((data.pick.iso || "") !== iso) {
                iso = data.pick.iso || "";
                confirming = "";
                show("");
            }
        });
    }

    // Ski runs on its own, so the choice survives the panel closing.
    function chooseIso() {
        if (!allowed) return;
        picking = true;
        Quickshell.execDetached(["python3", script, "pick", pickFile]);
    }

    function action(args) {
        confirming = "";
        show(tr("working", "Working..."));
        busy = true;
        const started = call(args, (code, out, err) => {
            busy = false;
            if (code !== 0) show(say(err.trim()), true);
            else show(out.trim() ? say(out.trim()) : tr("done", "Done"));
            refresh();
        });
        if (!started) {
            busy = false;
            show(tr("no_permission", "Turn on the Run programs permission for USB Tool."), true);
        }
    }

    // Destructive actions are armed here and run only from the red button.
    function ask(kind) {
        confirming = kind;
        show("");
        refresh(); // cancels the confirmation if the drives changed
    }

    function erase() {
        const kind = confirming;
        confirming = "";
        if (!ready) return;
        if (kind === "format") {
            action(["format", disk.path, ["vfat", "exfat", "ext4"][fsIndex], label.text, ident]);
        } else if (iso !== "") {
            jobId = Date.now();
            plugin.setSetting("job", jobId);
            job = { state: "running", percent: 0, message: "" };
            Quickshell.execDetached(["python3", script, "flash", disk.path, iso, statusFile, ident, String(jobId)]);
        }
    }

    function load() {
        if (!plugin) return;
        jobId = plugin.setting("job", 0);
        refresh();
        poll();
    }

    onActiveChanged: {
        if (active) load();
        else confirming = "";
    }
    onPluginChanged: if (active) load()
    onConfirmingChanged: if (confirming !== "") Qt.callLater(() => flick.contentY = Math.max(0, flick.contentHeight - flick.height))

    Timer {
        interval: 1500
        repeat: true
        running: root.active && (root.flashing || root.picking)
        onTriggered: root.poll()
    }

    Flickable {
        id: flick
        anchors.fill: parent
        anchors.margins: root.s(12)
        contentHeight: column.implicitHeight
        clip: true

        Column {
            id: column
            width: parent.width
            spacing: root.s(8)

            PluginText {
                width: parent.width
                wrapMode: Text.WordWrap
                color: root.allowed ? root.themed("text") : root.themed("red")
                text: !root.allowed ? root.tr("no_permission", "Turn on the Run programs permission for USB Tool.")
                    : root.disk ? root.tr("drive", "USB drive") : root.tr("no_drive", "No USB drive found")
                font.bold: true
            }

            PluginDropdown {
                id: diskBox
                width: parent.width
                z: 3
                options: root.disks.map(d => d.path + "  " + d.model + "  " + (d.size / 1e9).toFixed(1) + " GB")
                currentIndex: root.diskIndex
                onValueChanged: index => { root.diskIndex = index; root.confirming = ""; }
            }

            Row {
                spacing: root.s(8)
                PluginButton { text: root.tr("mount", "Mount"); enabled: root.ready; onClicked: root.action(["mount", root.disk.path]) }
                PluginButton { text: root.tr("eject", "Eject"); enabled: root.ready; onClicked: root.action(["eject", root.disk.path]) }
                PluginButton { text: root.tr("refresh", "Refresh"); enabled: !root.busy; onClicked: root.refresh() }
            }

            PluginText { text: root.tr("format", "Format"); font.bold: true }

            Flow {
                width: parent.width
                spacing: root.s(8)
                z: 2
                PluginDropdown {
                    id: fsBox
                    width: root.s(100)
                    options: ["FAT32", "exFAT", "ext4"]
                    currentIndex: root.fsIndex
                    onValueChanged: index => { root.fsIndex = index; root.confirming = ""; }
                }
                PluginInput {
                    id: label
                    width: root.s(120)
                    placeholderText: root.tr("label", "Label")
                }
                PluginButton {
                    text: root.tr("format", "Format")
                    enabled: root.ready
                    onClicked: root.ask("format")
                }
            }

            PluginText { text: root.tr("flash_title", "Flash ISO / IMG"); font.bold: true }

            PluginButton {
                width: parent.width
                text: root.iso ? root.iso.split("/").pop() : root.tr("choose", "Choose ISO / IMG...")
                enabled: !root.flashing
                onClicked: root.chooseIso()
            }

            PluginButton {
                text: root.tr("flash", "Flash")
                enabled: root.ready && root.iso !== ""
                onClicked: root.ask("flash")
            }

            PluginText {
                width: parent.width
                wrapMode: Text.WordWrap
                textFormat: Text.PlainText
                color: !root.flashing && root.failed ? root.themed("red") : root.themed("text")
                text: root.flashing ? (root.say(root.job.message) || root.tr("starting", "Starting...")) + " " + root.job.percent + "%" : root.message
            }

            PluginText {
                width: parent.width
                wrapMode: Text.WordWrap
                textFormat: Text.PlainText
                visible: root.job.state === "done" || root.job.state === "error"
                color: root.job.state === "error" ? root.themed("red") : root.themed("text")
                text: root.tr("last_flash", "Last flash:") + " " + root.say(root.job.message)
            }

            Column {
                width: parent.width
                spacing: root.s(8)
                visible: root.confirming !== "" && root.ready

                PluginText {
                    width: parent.width
                    wrapMode: Text.WordWrap
                    textFormat: Text.PlainText
                    color: root.themed("red")
                    font.bold: true
                    text: !root.disk ? "" : root.tr("erase_warning", "All data on {x} will be erased.").replace("{x}",
                        root.disk.model + " " + (root.disk.size / 1e9).toFixed(1) + " GB (" + root.disk.path + ")")
                }

                Row {
                    spacing: root.s(8)
                    PluginButton {
                        text: root.confirming === "format" ? root.tr("erase_format", "Erase and format")
                            : root.tr("erase_flash", "Erase and flash")
                        accentColor: root.themed("red")
                        textColor: root.themed("base")
                        onClicked: root.erase()
                    }
                    PluginButton { text: root.tr("cancel", "Cancel"); onClicked: root.confirming = "" }
                }
            }

        }
    }
}
