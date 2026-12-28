import QtQuick
import Quickshell
import qs.sdk

QuickActionTab {
    id: root

    property real preferredExtraLength: plugin ? plugin.s(220) : 220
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
    property bool picking: false
    property real pickStamp: 0

    readonly property var disk: disks[diskIndex] || null
    readonly property bool flashing: job.state === "running"
    readonly property bool ready: disk !== null && !busy && !flashing
    readonly property string script: plugin ? plugin.path + "/usb.py" : ""
    readonly property string statusFile: plugin ? plugin.runDir + "/flash.json" : ""
    readonly property string pickFile: plugin ? plugin.runDir + "/pick.json" : ""

    readonly property string ident: disk ? disk.size + ":" + disk.model : ""

    function tr(key, fallback) {
        return plugin ? plugin.t(key, fallback) : fallback;
    }

    function call(args, done) {
        return plugin.exec(["python3", script].concat(args), done);
    }

    function refresh() {
        if (!plugin) return;
        call(["list"], (code, out, err) => {
            if (code !== 0) { message = err || "python3 not found"; return; }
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
        if (!plugin) return;
        call(["status", statusFile, pickFile], (code, out) => {
            if (code !== 0) return;
            const data = JSON.parse(out);
            const finished = root.flashing && data.job.state !== "running";
            job = data.job;
            if (finished) refresh();
            if ((data.pick.stamp || 0) !== pickStamp) {
                pickStamp = data.pick.stamp || 0;
                picking = false;
            }
            if (data.pick.error) message = data.pick.error;
            if ((data.pick.iso || "") !== iso) {
                iso = data.pick.iso || "";
                confirming = "";
                message = "";
            }
        });
    }

    // Ski runs on its own, so the choice survives the panel closing.
    function chooseIso() {
        if (!plugin.permissions.has("exec")) return;
        picking = true;
        Quickshell.execDetached(["python3", script, "pick", pickFile]);
    }

    function action(args) {
        confirming = "";
        message = tr("working", "Working...");
        busy = call(args, (code, out, err) => {
            busy = false;
            message = code === 0 ? tr("done", "Done") : err.trim();
            refresh();
        });
    }

    // Destructive actions need a second click.
    function confirm(kind) {
        if (confirming !== kind) {
            confirming = kind;
            message = tr("erase_warning", "All data on {disk} will be erased. Click again.").replace("{disk}", disk.path);
            refresh(); // clears the confirmation if the drives changed
            return;
        }
        confirming = "";
        message = "";
        if (kind === "format") {
            action(["format", disk.path, ["vfat", "exfat", "ext4"][fsIndex], label.text, ident]);
        } else if (plugin.permissions.has("exec")) {
            job = { state: "running", percent: 0, message: tr("starting", "Starting...") };
            Quickshell.execDetached(["python3", script, "flash", disk.path, iso, statusFile, ident]);
        }
    }

    onActiveChanged: if (active) { refresh(); poll(); }
    onPluginChanged: if (active) { refresh(); poll(); }

    Timer {
        interval: 1500
        repeat: true
        running: root.active && (root.flashing || root.picking)
        onTriggered: root.poll()
    }

    Flickable {
        anchors.fill: parent
        anchors.margins: plugin.s(12)
        contentHeight: column.implicitHeight
        clip: true

        Column {
            id: column
            width: parent.width
            spacing: plugin.s(8)

            PluginText {
                text: root.disk ? root.tr("drive", "USB drive") : root.tr("no_drive", "No USB drive found")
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
                spacing: plugin.s(8)
                PluginButton { text: root.tr("mount", "Mount"); enabled: root.ready; onClicked: root.action(["mount", root.disk.path]) }
                PluginButton { text: root.tr("eject", "Eject"); enabled: root.ready; onClicked: root.action(["eject", root.disk.path]) }
                PluginButton { text: root.tr("refresh", "Refresh"); enabled: !root.busy; onClicked: root.refresh() }
            }

            PluginText { text: root.tr("format", "Format"); font.bold: true }

            Flow {
                width: parent.width
                spacing: plugin.s(8)
                z: 2
                PluginDropdown {
                    id: fsBox
                    width: plugin.s(100)
                    options: ["FAT32", "exFAT", "ext4"]
                    currentIndex: root.fsIndex
                    onValueChanged: index => { root.fsIndex = index; root.confirming = ""; }
                }
                PluginInput {
                    id: label
                    width: plugin.s(120)
                    placeholderText: root.tr("label", "Label")
                }
                PluginButton {
                    text: root.confirming === "format" ? root.tr("confirm", "Confirm") : root.tr("format", "Format")
                    enabled: root.ready
                    onClicked: root.confirm("format")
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
                text: root.confirming === "flash" ? root.tr("confirm_flash", "Confirm flash") : root.tr("flash", "Flash")
                enabled: root.ready && root.iso !== ""
                onClicked: root.confirm("flash")
            }

            PluginText {
                width: parent.width
                wrapMode: Text.WordWrap
                textFormat: Text.PlainText
                text: root.flashing ? root.job.message + " " + root.job.percent + "%" : root.message
            }

            PluginText {
                width: parent.width
                wrapMode: Text.WordWrap
                textFormat: Text.PlainText
                visible: root.job.state === "done" || root.job.state === "error"
                text: root.tr("last_flash", "Last flash:") + " " + (root.job.message || "")
            }
        }
    }
}
