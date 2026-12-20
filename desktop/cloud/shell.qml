// Planner — Облако: small file manager for the laptop. Talks to the local plannerd panel API.
// Run: quickshell -p desktop/cloud/shell.qml   (or server/planner-cloud)
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import Quickshell

ShellRoot {
    id: shellRoot

    FloatingWindow {
        id: win
        title: "Planner — Облако"
        implicitWidth: 1000
        implicitHeight: 680
        minimumSize: Qt.size(680, 420)
        color: pal.base

        // ---- palette (copied from the panel's live theme) and font ----
        QtObject {
            id: pal
            readonly property color base: "#140c0a"
            readonly property color mantle: "#231917"
            readonly property color crust: "#1a110f"
            readonly property color text: "#f1dfda"
            readonly property color sub: "#d8c2bc"
            readonly property color dim: "#a08c87"
            readonly property color surface0: "#271d1b"
            readonly property color surface1: "#322825"
            readonly property color surface2: "#3d3230"
            readonly property color accent: "#ffb5a0"
            readonly property color accent2: "#d9c58d"
            readonly property color red: "#ffb4ab"
            readonly property string font: "Adwaita Mono"
            readonly property string icons: "Iosevka Nerd Font"
        }

        readonly property string apiUrl: "http://127.0.0.1:47211/api"

        // ---- state ----
        property string parentId: ""          // "" = root
        property var history: []
        property var crumbs: []               // [{id,title}]
        property var itemMap: ({})            // id -> raw item (+name,size)
        property string lastRaw: ""
        property var lastTree: null
        property string selId: ""
        property string renamingId: ""
        property string pendingRename: ""
        property string searchText: ""
        property string statusText: ""
        property bool statusError: false
        property bool syncingSel: false
        property bool busyPick: false
        property bool editing: false
        property string editId: ""
        property string editBaseTitle: ""
        property string editBaseBody: ""
        property var trashItems: null
        property string trashRaw: ""
        property var ctxItem: null
        readonly property var sel: itemMap[selId] || null
        property bool escArmed: false
        property int pdfPages: 0
        readonly property string previewKind: {
            let s = sel;
            if (!s || s.kind !== "file") return "";
            let e = extOf(s.name);
            if (e === "pdf") return "pdf";
            return /^(png|jpe?g|gif|webp|bmp)$/.test(e) ? "image" : "";
        }
        readonly property bool editDirty: editing && (titleField.text !== editBaseTitle || bodyArea.text !== editBaseBody)

        ListModel { id: rows }

        // ---- helpers ----
        function setStatus(text, isErr) {
            statusText = text;
            statusError = !!isErr;
            statusTimer.restart();
        }

        function call(method, path, body, ok, fail, quiet) {
            let xhr = new XMLHttpRequest();
            xhr.onreadystatechange = function() {
                if (xhr.readyState !== XMLHttpRequest.DONE) return;
                let data = null, parsed = false;
                try { data = JSON.parse(xhr.responseText); parsed = true; } catch (e) {}
                if (xhr.status === 200 && parsed) {
                    if (ok) ok(data, xhr.responseText);
                    return;
                }
                let msg;
                if (xhr.status === 0) msg = "plannerd не отвечает";
                else if (data && data.error) msg = String(data.error);
                else msg = "Ошибка " + xhr.status;
                if (!quiet) setStatus(msg, true);
                if (fail) fail(xhr.status, msg);
            };
            xhr.open(method, apiUrl + path);
            if (body !== null) xhr.setRequestHeader("Content-Type", "application/json");
            xhr.send(body !== null ? JSON.stringify(body) : (method === "POST" ? "{}" : null));
        }

        function fmtSize(n) {
            if (!n || n <= 0) return "";
            if (n < 1024) return n + " Б";
            if (n < 1048576) return Math.round(n / 1024) + " КБ";
            return (n / 1048576).toFixed(1) + " МБ";
        }
        function fmtDate(ms) { return ms ? Qt.formatDateTime(new Date(ms), "dd.MM.yyyy HH:mm") : ""; }
        function extOf(name) { let m = /\.([^.]+)$/.exec(name || ""); return m ? m[1].toLowerCase() : ""; }
        // anything but a PDF can be sent to the hub for conversion (binaries come back with an error)
        function isDoc(name) { return extOf(name) !== "pdf"; }
        function fileSize(f) {
            let m = f.meta;
            if (typeof m === "string") { try { m = JSON.parse(m); } catch (e) { m = null; } }
            return m && m.size ? m.size : 0;
        }
        function fileMime(f) {
            let m = f.meta;
            if (typeof m === "string") { try { m = JSON.parse(m); } catch (e) { m = null; } }
            return m && m.mime ? m.mime : "";
        }
        function iconFor(kind, name) {
            if (kind === "folder") return { g: "\u{F024B}", c: pal.accent2 };
            if (kind === "note") return { g: "\u{F0354}", c: pal.accent };
            if (kind === "event") return { g: "\u{F00ED}", c: pal.accent };
            if (kind === "task") return { g: "\u{F0132}", c: pal.accent };
            let e = extOf(name);
            if (e === "pdf") return { g: "\u{F0226}", c: pal.red };
            if (/^(png|jpe?g|gif|webp|bmp|svg)$/.test(e)) return { g: "\u{F021F}", c: pal.accent2 };
            if (/^(doc|docx|odt|rtf|txt)$/.test(e)) return { g: "\u{F0219}", c: pal.sub };
            return { g: "\u{F0214}", c: pal.sub };
        }
        function cleanItem(raw, patch) {
            let it = Object.assign({}, raw, patch);
            delete it.name;
            delete it.size;
            return it;
        }
        function parentOrNull() { return parentId !== "" ? parentId : null; }

        // ---- list building ----
        function buildRows() {
            let t = lastTree;
            if (!t) return;
            let map = {};
            let folders = (t.folders || []).map(function(f) {
                let it = Object.assign({}, f, { name: f.title || "" });
                map[f.id] = it;
                return { rid: f.id, kind: "folder", name: it.name, size: 0, mtime: f.updated_at || 0 };
            });
            let rest = [];
            (t.files || []).forEach(function(f) {
                let it = Object.assign({}, f, { name: f.name || f.title || "", size: fileSize(f) });
                map[f.id] = it;
                rest.push({ rid: f.id, kind: "file", name: it.name, size: it.size, mtime: f.updated_at || 0 });
            });
            (t.notes || []).forEach(function(n) {
                let name = n.name || (((n.title || "") !== "" ? n.title : "Без названия") + ".md");
                let it = Object.assign({}, n, { name: name, size: n.size !== undefined ? n.size : 0 });
                map[n.id] = it;
                rest.push({ rid: n.id, kind: "note", name: name, size: it.size, mtime: n.updated_at || 0 });
            });
            rest.sort(function(a, b) { return a.name.toLowerCase().localeCompare(b.name.toLowerCase()); });
            let all = folders.concat(rest);
            let q = searchText.trim().toLowerCase();
            if (q !== "") all = all.filter(function(r) { return r.name.toLowerCase().indexOf(q) >= 0; });

            itemMap = map;
            crumbs = t.path || [];

            let same = rows.count === all.length;
            for (let i = 0; same && i < all.length; i++) if (rows.get(i).rid !== all[i].rid) same = false;
            syncingSel = true;
            if (same) {
                for (let j = 0; j < all.length; j++) rows.set(j, all[j]);
            } else {
                let y = list.contentY;
                rows.clear();
                for (let k = 0; k < all.length; k++) rows.append(all[k]);
                list.contentY = y;
            }
            let idx = -1;
            for (let m = 0; m < rows.count; m++) if (rows.get(m).rid === selId) { idx = m; break; }
            list.currentIndex = idx;
            syncingSel = false;
            if (idx < 0 && selId !== "" && !editing) selId = "";
            if (pendingRename !== "" && map[pendingRename]) {
                selId = pendingRename;
                for (let n = 0; n < rows.count; n++) if (rows.get(n).rid === pendingRename) list.currentIndex = n;
                renamingId = pendingRename;
                pendingRename = "";
            }
        }

        function refresh(force) {
            let p = parentId;
            call("GET", "/tree" + (p !== "" ? "?parent=" + encodeURIComponent(p) : ""), null, function(d, raw) {
                if (p !== parentId) return;
                if (!force && raw === lastRaw) return;
                lastRaw = raw;
                lastTree = d;
                buildRows();
            }, function(status) {
                if (status === 404 || status === 409) {
                    if (p !== "") navigate("", false);
                }
            }, true);
        }

        function navigate(id, push) {
            if (editing) leaveEditor(true);
            if (push !== false && id !== parentId) history = history.concat([parentId]);
            parentId = id;
            selId = "";
            renamingId = "";
            lastRaw = "";
            searchField.text = "";
            searchText = "";
            rows.clear();
            refresh(true);
            list.forceActiveFocus();
        }
        function goBack() {
            if (history.length === 0) return;
            let h = history.slice();
            let id = h.pop();
            history = h;
            navigate(id, false);
        }
        function goUp() {
            if (parentId === "") return;
            let p = crumbs.length >= 2 ? crumbs[crumbs.length - 2].id : "";
            navigate(p, true);
        }

        // ---- actions ----
        function activate(it) {
            if (!it) return;
            if (it.kind === "folder") navigate(it.id, true);
            else if (it.kind === "note") startEdit();
            else openFile(it);
        }
        function openFile(it) {
            call("POST", "/files/" + encodeURIComponent(it.id) + "/open", {}, function() { setStatus("Открываю: " + it.name, false); });
        }
        function saveDownload(it) {
            let path = (it.kind === "note" ? "/notes/" : "/files/") + encodeURIComponent(it.id) + "/save";
            call("POST", path, {}, function(d) { setStatus(d && d.path ? "Сохранено: " + d.path : "Сохранено в Загрузки", false); });
        }
        function makePdf(it) {
            setStatus("Конвертирую в PDF…", false);
            call("POST", "/files/" + encodeURIComponent(it.id) + "/pdf", {}, function() {
                setStatus("PDF создан", false);
                refresh(true);
            });
        }
        function newFolder() {
            call("POST", "/folders", { title: "Новая папка", parent: parentOrNull() }, function(d) {
                pendingRename = d.id;
                refresh(true);
            });
        }
        function newNote() {
            call("POST", "/items", { kind: "note", title: "Новая заметка", body: "", parent: parentOrNull() }, function(d) {
                pendingRename = d.id;
                refresh(true);
            });
        }
        function pickFile() {
            if (busyPick) return;
            busyPick = true;
            setStatus("Выберите файл в открывшемся окне…", false);
            call("POST", "/pick", { parent: parentOrNull() }, function(d) {
                busyPick = false;
                setStatus(d.cancelled ? "Отменено" : "Загружено: " + (d.title || ""), false);
                refresh(true);
            }, function() { busyPick = false; });
        }
        function pickPdf() {
            if (busyPick) return;
            busyPick = true;
            setStatus("Выберите файл; после выбора он переводится в PDF на хабе…", false);
            call("POST", "/pick-pdf", { parent: parentOrNull() }, function(d) {
                busyPick = false;
                setStatus(d.cancelled ? "Отменено" : "PDF создан: " + (d.title || ""), false);
                refresh(true);
            }, function() { busyPick = false; });
        }
        function importUrls(urls) {
            let paths = [];
            for (let i = 0; i < urls.length; i++) paths.push(String(urls[i]));
            if (paths.length === 0) return;
            setStatus("Загружаю: " + paths.length + "…", false);
            call("POST", "/import", { paths: paths, parent: parentOrNull() }, function(d) {
                let res = d.results || [], okN = 0, errs = [];
                for (let i = 0; i < res.length; i++) {
                    if (res[i].ok) okN++;
                    else errs.push((res[i].status === 413 ? "слишком большой: " : "ошибка: ") + res[i].path.split("/").pop() + (res[i].status === 413 ? "" : " (" + res[i].error + ")"));
                }
                if (errs.length) setStatus("Загружено " + okN + ", " + errs.join("; "), true);
                else setStatus("Загружено файлов: " + okN, false);
                refresh(true);
            });
        }
        function commitRename(id, text) {
            let it = itemMap[id];
            renamingId = "";
            list.forceActiveFocus();
            let t = text.trim();
            if (!it || t === "") return;
            if (it.kind === "note") t = t.replace(/\.md$/i, "");
            if (t === (it.kind === "note" ? it.title : it.name)) return;
            call("POST", "/items", cleanItem(it, { title: t }), function() { refresh(true); });
        }
        function canModify(it) { return it && it.id !== "inbox"; }
        function startRename(it) { if (canModify(it)) renamingId = it.id; }
        function askDelete(it) {
            if (!canModify(it)) return;
            confirmDelete("Переместить «" + it.name + "» в корзину?"
                + (it.kind === "folder" ? "\nСодержимое папки переместится вместе с ней." : ""),
                "Удалить", function() {
                    if (editing && editId === it.id) editing = false;
                    call("POST", "/trash/" + encodeURIComponent(it.id) + "/move", {}, function() {
                        setStatus("Перемещено в корзину", false);
                        if (selId === it.id) selId = "";
                        refresh(true);
                    });
                });
        }
        function confirmDelete(message, label, action) {
            confirmPop.message = message;
            confirmPop.label = label;
            confirmPop.action = action;
            confirmPop.open();
        }
        function trashName(it) {
            let name = it.title || (it.body || "").split("\n")[0] || "Без названия";
            if (it.kind === "note") return name + ".md";
            if ((it.kind === "event" || it.kind === "task") && it.date)
                return name + " · " + Qt.formatDate(new Date(it.date + "T00:00:00"), "dd.MM.yyyy")
                    + (it.start_time ? " " + it.start_time : "");
            return name;
        }
        function refreshTrash(quiet) {
            call("GET", "/trash", null, function(d, raw) {
                if (!trashPop.opened || raw === trashRaw) return;
                trashRaw = raw;
                trashItems = d.items;
            }, function(status, msg) {
                if (!quiet) trashPop.errorText = msg;
            }, quiet);
        }
        function trashAction(it, action) {
            let path = "/trash/" + (it ? encodeURIComponent(it.id) + "/" + action : "empty");
            let run = function() {
                call("POST", path, {}, function() {
                    refreshTrash(false);
                    refresh(true);
                }, function(status, msg) {
                    trashPop.errorText = msg;
                });
            };
            trashPop.errorText = "";
            if (action === "restore") run();
            else confirmDelete(it ? "Удалить «" + trashName(it) + "» навсегда?" : "Очистить корзину?",
                               it ? "Удалить навсегда" : "Очистить корзину", run);
        }

        // ---- note editor ----
        function startEdit() {
            let it = sel;
            if (!it || it.kind !== "note") return;
            editId = it.id;
            titleField.text = it.title || "";
            bodyArea.text = it.body || "";
            editBaseTitle = titleField.text;
            editBaseBody = bodyArea.text;
            escArmed = false;
            editing = true;
            bodyArea.forceActiveFocus();
        }
        function saveEdit(then) {
            let raw = itemMap[editId];
            if (!raw) return;
            let title = titleField.text.trim().replace(/\.md$/i, ""), body = bodyArea.text;
            call("POST", "/items", cleanItem(raw, { title: title, body: body }), function() {
                editBaseTitle = titleField.text;
                editBaseBody = bodyArea.text;
                setStatus("Сохранено", false);
                refresh(true);
                if (then) then();
            });
        }
        function leaveEditor(saveFirst) {
            if (!editing) return;
            if (saveFirst && editDirty) {
                let raw = itemMap[editId];
                if (raw) call("POST", "/items", cleanItem(raw, { title: titleField.text.trim().replace(/\.md$/i, ""), body: bodyArea.text }), function() { refresh(true); });
            }
            editing = false;
            list.forceActiveFocus();
        }

        // Esc inside the editor: leave it (unsaved changes need a second Esc)
        function escEditor() {
            if (editDirty && !escArmed) {
                escArmed = true;
                setStatus("Есть несохранённые изменения: Ctrl+S, либо Esc ещё раз", true);
            } else {
                escArmed = false;
                leaveEditor(false);
            }
        }

        function loadPreview() {
            pdfPages = 0;
            if (previewKind !== "pdf") return;
            let id = selId;
            call("GET", "/files/" + encodeURIComponent(id) + "/pdfinfo", null, function(d) {
                if (id === selId) pdfPages = d.pages || 0;
            });
        }

        onSelIdChanged: {
            if (editing && selId !== editId) leaveEditor(true);
            loadPreview();
        }

        Timer { id: statusTimer; interval: 7000; onTriggered: { win.statusText = ""; win.statusError = false; } }
        Timer {
            interval: 3000
            repeat: true
            running: win.visible && Qt.application.state === Qt.ApplicationActive
            onTriggered: {
                win.refresh(false);
                if (trashPop.opened) win.refreshTrash(true);
            }
        }
        Connections {
            target: Qt.application
            function onStateChanged() { if (Qt.application.state === Qt.ApplicationActive) win.refresh(false); }
        }
        Component.onCompleted: { refresh(true); list.forceActiveFocus(); }

        Shortcut { sequence: "Ctrl+F"; enabled: !trashPop.opened; onActivated: { searchField.forceActiveFocus(); searchField.selectAll(); } }
        Shortcut { sequence: "Ctrl+S"; enabled: win.editing && !trashPop.opened; onActivated: win.saveEdit(null) }
        Shortcut { sequence: "Alt+Left"; enabled: !trashPop.opened; onActivated: win.goBack() }
        Shortcut { sequence: "Alt+Up"; enabled: !trashPop.opened; onActivated: win.goUp() }

        // ---- small inline components ----
        component Btn: Rectangle {
            id: btn
            property string label: ""
            property bool primary: false
            property bool danger: false
            signal clicked()
            implicitWidth: btnText.implicitWidth + 24
            implicitHeight: 30
            radius: 8
            opacity: enabled ? 1 : 0.4
            color: btnMa.pressed ? pal.surface2 : (btnMa.containsMouse ? pal.surface1 : (primary ? pal.surface1 : pal.surface0))
            border.width: primary ? 1 : 0
            border.color: pal.accent
            Text {
                id: btnText
                anchors.centerIn: parent
                text: btn.label
                color: btn.danger ? pal.red : (btn.primary ? pal.accent : pal.text)
                font.family: pal.font
                font.pixelSize: 13
            }
            MouseArea { id: btnMa; anchors.fill: parent; hoverEnabled: true; onClicked: btn.clicked() }
        }
        component MI: MenuItem {
            id: mi
            property bool shown: true
            visible: shown
            height: shown ? 32 : 0
            implicitWidth: 230
            contentItem: Text {
                text: mi.text
                color: mi.text.indexOf("Удалить") === 0 ? pal.red : pal.text
                font.family: pal.font
                font.pixelSize: 13
                verticalAlignment: Text.AlignVCenter
                leftPadding: 10
            }
            background: Rectangle { color: mi.highlighted ? pal.surface1 : "transparent"; radius: 6 }
        }

        Rectangle {
            anchors.fill: parent
            color: pal.base

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 10
                spacing: 8

                // toolbar
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6
                    Btn { label: "←"; enabled: win.history.length > 0; onClicked: win.goBack() }
                    Btn { label: "↑"; enabled: win.parentId !== ""; onClicked: win.goUp() }
                    Rectangle {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 30
                        radius: 8
                        color: pal.mantle
                        clip: true
                        Row {
                            anchors.verticalCenter: parent.verticalCenter
                            anchors.left: parent.left
                            anchors.leftMargin: 10
                            spacing: 6
                            Text {
                                text: "Облако"
                                color: win.parentId === "" ? pal.accent : pal.sub
                                font.family: pal.font; font.pixelSize: 13; font.bold: true
                                MouseArea { anchors.fill: parent; onClicked: win.navigate("", true) }
                            }
                            Repeater {
                                model: win.crumbs
                                Row {
                                    id: crumb
                                    required property var modelData
                                    required property int index
                                    spacing: 6
                                    Text { text: "›"; color: pal.dim; font.family: pal.font; font.pixelSize: 13 }
                                    Text {
                                        text: crumb.modelData.title
                                        color: crumb.index === win.crumbs.length - 1 ? pal.accent : pal.sub
                                        font.family: pal.font; font.pixelSize: 13; font.bold: true
                                        MouseArea { anchors.fill: parent; onClicked: win.navigate(crumb.modelData.id, true) }
                                    }
                                }
                            }
                        }
                    }
                    Btn { label: "+ Папка"; onClicked: win.newFolder() }
                    Btn { label: "+ .md"; onClicked: win.newNote() }
                    Btn { label: win.busyPick ? "Выбор…" : "Загрузить"; enabled: !win.busyPick; onClicked: win.pickFile() }
                    Btn { label: "В PDF…"; enabled: !win.busyPick; onClicked: win.pickPdf() }
                    TextField {
                        id: searchField
                        Layout.preferredWidth: 190
                        Layout.preferredHeight: 30
                        placeholderText: "Поиск (Ctrl+F)"
                        placeholderTextColor: pal.dim
                        color: pal.text
                        font.family: pal.font
                        font.pixelSize: 13
                        selectByMouse: true
                        leftPadding: 10
                        background: Rectangle { radius: 8; color: pal.mantle; border.width: searchField.activeFocus ? 1 : 0; border.color: pal.accent }
                        onTextChanged: { win.searchText = text; win.buildRows(); }
                        onAccepted: list.forceActiveFocus()
                        Keys.onEscapePressed: { text = ""; list.forceActiveFocus(); }
                    }
                }

                // main area
                RowLayout {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    spacing: 10

                    // list
                    Rectangle {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        Layout.preferredWidth: 600
                        radius: 10
                        color: pal.mantle
                        clip: true

                        ColumnLayout {
                            anchors.fill: parent
                            spacing: 0
                            Rectangle {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 28
                                color: pal.crust
                                RowLayout {
                                    anchors.fill: parent
                                    anchors.leftMargin: 12
                                    anchors.rightMargin: 12
                                    spacing: 8
                                    Item { Layout.preferredWidth: 26 }
                                    Text { Layout.fillWidth: true; text: "Имя"; color: pal.dim; font.family: pal.font; font.pixelSize: 12 }
                                    Text { Layout.preferredWidth: 80; horizontalAlignment: Text.AlignRight; text: "Размер"; color: pal.dim; font.family: pal.font; font.pixelSize: 12 }
                                    Text { Layout.preferredWidth: 130; horizontalAlignment: Text.AlignRight; text: "Изменён"; color: pal.dim; font.family: pal.font; font.pixelSize: 12 }
                                }
                            }

                            ListView {
                                id: list
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                model: rows
                                clip: true
                                focus: true
                                currentIndex: -1
                                boundsBehavior: Flickable.StopAtBounds
                                ScrollBar.vertical: ScrollBar { }
                                onCurrentIndexChanged: {
                                    if (win.syncingSel) return;
                                    win.selId = currentIndex >= 0 && currentIndex < rows.count ? rows.get(currentIndex).rid : "";
                                }
                                Keys.onPressed: function(ev) {
                                    if (win.renamingId !== "") return;
                                    if (ev.key === Qt.Key_Return || ev.key === Qt.Key_Enter) { win.activate(win.sel); ev.accepted = true; }
                                    else if (ev.key === Qt.Key_Backspace) { win.goUp(); ev.accepted = true; }
                                    else if (ev.key === Qt.Key_Delete) { win.askDelete(win.sel); ev.accepted = true; }
                                    else if (ev.key === Qt.Key_Escape) { Qt.quit(); ev.accepted = true; }
                                    else if (ev.key === Qt.Key_F2) { win.startRename(win.sel); ev.accepted = true; }
                                }

                                MouseArea {
                                    // empty-space clicks (below the rows)
                                    anchors.fill: parent
                                    z: -1
                                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                                    onClicked: function(m) {
                                        list.currentIndex = -1;
                                        list.forceActiveFocus();
                                        if (m.button === Qt.RightButton) { win.ctxItem = null; ctxMenu.popup(); }
                                    }
                                }

                                Text {
                                    anchors.centerIn: parent
                                    visible: rows.count === 0
                                    text: win.searchText !== "" ? "Ничего не найдено" : "Папка пуста.\nПеретащите сюда файлы"
                                    horizontalAlignment: Text.AlignHCenter
                                    color: pal.dim
                                    font.family: pal.font
                                    font.pixelSize: 14
                                }

                                delegate: Rectangle {
                                    id: row
                                    required property int index
                                    required property string rid
                                    required property string kind
                                    required property string name
                                    required property real size
                                    required property real mtime
                                    readonly property bool current: ListView.isCurrentItem
                                    readonly property var ic: win.iconFor(kind, name)
                                    width: ListView.view.width
                                    height: 34
                                    color: current ? pal.surface1 : (rowMa.containsMouse ? pal.surface0 : "transparent")

                                    MouseArea {
                                        id: rowMa
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                                        onPressed: function(m) { list.currentIndex = row.index; list.forceActiveFocus(); }
                                        onClicked: function(m) {
                                            if (m.button === Qt.RightButton) { win.ctxItem = win.itemMap[row.rid]; ctxMenu.popup(); }
                                        }
                                        onDoubleClicked: function(m) { if (m.button === Qt.LeftButton) win.activate(win.itemMap[row.rid]); }
                                    }
                                    RowLayout {
                                        anchors.fill: parent
                                        anchors.leftMargin: 12
                                        anchors.rightMargin: 12
                                        spacing: 8
                                        Text {
                                            Layout.preferredWidth: 26
                                            horizontalAlignment: Text.AlignHCenter
                                            text: row.ic.g
                                            color: row.ic.c
                                            font.family: pal.icons
                                            font.pixelSize: 18
                                        }
                                        Text {
                                            Layout.fillWidth: true
                                            visible: win.renamingId !== row.rid
                                            text: row.name
                                            elide: Text.ElideRight
                                            color: row.kind === "folder" ? pal.accent2 : pal.text
                                            font.family: pal.font
                                            font.pixelSize: 13
                                            font.bold: row.kind === "folder"
                                        }
                                        TextField {
                                            id: renameField
                                            Layout.fillWidth: true
                                            Layout.preferredHeight: 26
                                            visible: win.renamingId === row.rid
                                            color: pal.text
                                            font.family: pal.font
                                            font.pixelSize: 13
                                            selectByMouse: true
                                            leftPadding: 6
                                            topPadding: 2
                                            bottomPadding: 2
                                            background: Rectangle { radius: 6; color: pal.base; border.width: 1; border.color: pal.accent }
                                            onVisibleChanged: if (visible) {
                                                text = row.kind === "note" ? (win.itemMap[row.rid] ? win.itemMap[row.rid].title : "") : row.name;
                                                forceActiveFocus();
                                                selectAll();
                                            }
                                            onAccepted: win.commitRename(row.rid, text)
                                            Keys.onEscapePressed: { win.renamingId = ""; list.forceActiveFocus(); }
                                            onActiveFocusChanged: if (!activeFocus && win.renamingId === row.rid) win.commitRename(row.rid, text)
                                        }
                                        Text {
                                            Layout.preferredWidth: 80
                                            horizontalAlignment: Text.AlignRight
                                            text: row.kind === "folder" ? "" : win.fmtSize(row.size)
                                            color: pal.sub
                                            font.family: pal.font
                                            font.pixelSize: 12
                                        }
                                        Text {
                                            Layout.preferredWidth: 130
                                            horizontalAlignment: Text.AlignRight
                                            text: win.fmtDate(row.mtime)
                                            color: pal.sub
                                            font.family: pal.font
                                            font.pixelSize: 12
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // preview pane
                    Rectangle {
                        Layout.preferredWidth: 360
                        Layout.minimumWidth: 260
                        Layout.fillHeight: true
                        radius: 10
                        color: pal.mantle
                        clip: true

                        Text {
                            anchors.centerIn: parent
                            visible: win.sel === null
                            text: "Выберите файл"
                            color: pal.dim
                            font.family: pal.font
                            font.pixelSize: 14
                        }

                        // note: preview / editor
                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: 12
                            spacing: 8
                            visible: win.sel !== null && win.sel.kind === "note"

                            // header
                            Text {
                                Layout.fillWidth: true
                                visible: !win.editing
                                text: win.sel ? win.sel.name : ""
                                elide: Text.ElideRight
                                color: pal.accent
                                font.family: pal.font
                                font.pixelSize: 16
                                font.bold: true
                            }
                            RowLayout {
                                Layout.fillWidth: true
                                visible: win.editing
                                TextField {
                                    id: titleField
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: 30
                                    color: pal.text
                                    font.family: pal.font
                                    font.pixelSize: 14
                                    selectByMouse: true
                                    leftPadding: 8
                                    placeholderText: "Название"
                                    placeholderTextColor: pal.dim
                                    background: Rectangle { radius: 6; color: pal.base; border.width: titleField.activeFocus ? 1 : 0; border.color: pal.accent }
                                    Keys.onEscapePressed: win.escEditor()
                                    onAccepted: bodyArea.forceActiveFocus()
                                }
                                Text { text: ".md"; color: pal.dim; font.family: pal.font; font.pixelSize: 14 }
                            }

                            // view
                            ScrollView {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                visible: !win.editing
                                clip: true
                                contentWidth: availableWidth
                                Text {
                                    width: parent.width
                                    wrapMode: Text.Wrap
                                    textFormat: Text.MarkdownText
                                    text: win.sel && win.sel.kind === "note" ? ((win.sel.body || "") !== "" ? win.sel.body : "_Пусто_") : ""
                                    color: pal.text
                                    linkColor: pal.accent
                                    font.family: pal.font
                                    font.pixelSize: 13
                                    onLinkActivated: function(link) { Qt.openUrlExternally(link); }
                                }
                            }
                            // edit
                            ScrollView {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                visible: win.editing
                                clip: true
                                TextArea {
                                    id: bodyArea
                                    wrapMode: TextEdit.Wrap
                                    color: pal.text
                                    font.family: pal.font
                                    font.pixelSize: 13
                                    selectByMouse: true
                                    selectionColor: Qt.alpha(pal.accent, 0.4)
                                    selectedTextColor: pal.text
                                    padding: 8
                                    background: Rectangle { radius: 6; color: pal.base; border.width: bodyArea.activeFocus ? 1 : 0; border.color: pal.accent }
                                    Keys.onEscapePressed: win.escEditor()
                                    onTextChanged: win.escArmed = false
                                }
                            }
                            Flow {
                                Layout.fillWidth: true
                                spacing: 6
                                Btn { visible: !win.editing; label: "Изменить"; primary: true; onClicked: win.startEdit() }
                                Btn { visible: !win.editing; label: "Сохранить в Загрузки"; onClicked: win.saveDownload(win.sel) }
                                Btn { visible: !win.editing; label: "Удалить"; danger: true; onClicked: win.askDelete(win.sel) }
                                Btn { visible: win.editing; label: "Сохранить (Ctrl+S)"; primary: true; onClicked: win.saveEdit(null) }
                                Btn { visible: win.editing; label: "Готово (Esc)"; onClicked: win.leaveEditor(false) }
                            }
                        }

                        // file / folder info
                        ColumnLayout {
                            anchors.fill: parent
                            anchors.margins: 14
                            spacing: 8
                            visible: win.sel !== null && win.sel.kind !== "note"
                            readonly property var ic: win.sel ? win.iconFor(win.sel.kind, win.sel.name) : ({ g: "", c: "white" })

                            Text {
                                Layout.alignment: Qt.AlignHCenter
                                visible: win.previewKind === ""
                                text: parent.ic.g
                                color: parent.ic.c
                                font.family: pal.icons
                                font.pixelSize: 56
                            }
                            Text {
                                Layout.fillWidth: true
                                horizontalAlignment: Text.AlignHCenter
                                text: win.sel ? win.sel.name : ""
                                wrapMode: Text.WrapAnywhere
                                color: pal.accent
                                font.family: pal.font
                                font.pixelSize: 15
                                font.bold: true
                            }
                            Text {
                                Layout.fillWidth: true
                                horizontalAlignment: Text.AlignHCenter
                                color: pal.sub
                                font.family: pal.font
                                font.pixelSize: 12
                                wrapMode: Text.Wrap
                                text: {
                                    let s = win.sel;
                                    if (!s) return "";
                                    if (s.kind === "folder") return "Папка\nИзменена " + win.fmtDate(s.updated_at);
                                    let mime = win.fileMime(s);
                                    return win.fmtSize(s.size) + (mime !== "" ? "  ·  " + mime : "") + "\nИзменён " + win.fmtDate(s.updated_at);
                                }
                            }
                            Flow {
                                Layout.fillWidth: true
                                Layout.alignment: Qt.AlignHCenter
                                spacing: 6
                                Btn { visible: win.sel !== null && win.sel.kind === "folder"; label: "Открыть"; primary: true; onClicked: win.activate(win.sel) }
                                Btn { visible: win.sel !== null && win.sel.kind === "file"; label: "Открыть"; primary: true; onClicked: win.openFile(win.sel) }
                                Btn { visible: win.sel !== null && win.sel.kind === "file"; label: "Сохранить в Загрузки"; onClicked: win.saveDownload(win.sel) }
                                Btn { visible: win.sel !== null && win.sel.kind === "file" && win.isDoc(win.sel.name); label: "PDF"; onClicked: win.makePdf(win.sel) }
                                Btn { visible: win.sel !== null && win.canModify(win.sel); label: "Переименовать"; onClicked: win.startRename(win.sel) }
                                Btn { visible: win.sel !== null && win.canModify(win.sel); label: "Удалить"; danger: true; onClicked: win.askDelete(win.sel) }
                            }
                            Item { Layout.fillHeight: true; visible: win.previewKind === "" }

                            // PDF pages / image preview
                            Text {
                                Layout.alignment: Qt.AlignHCenter
                                visible: win.previewKind === "pdf" && win.pdfPages > 0
                                color: pal.dim
                                font.family: pal.font
                                font.pixelSize: 12
                                text: "стр. " + (Math.max(0, pdfList.indexAt(pdfList.width / 2, pdfList.contentY + 20)) + 1) + " / " + win.pdfPages
                            }
                            ListView {
                                id: pdfList
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                visible: win.previewKind === "pdf"
                                model: win.pdfPages
                                spacing: 8
                                clip: true
                                cacheBuffer: 1500
                                boundsBehavior: Flickable.StopAtBounds
                                ScrollBar.vertical: ScrollBar { }
                                delegate: Image {
                                    id: page
                                    required property int index
                                    readonly property int px: Math.min(2000, Math.max(200, Math.ceil(ListView.view.width / 100) * 100))
                                    width: ListView.view.width
                                    height: status === Image.Ready ? width * implicitHeight / implicitWidth : width * 1.3
                                    asynchronous: true
                                    fillMode: Image.PreserveAspectFit
                                    source: win.selId === "" ? "" : win.apiUrl + "/files/" + encodeURIComponent(win.selId) + "/page?n=" + (index + 1) + "&w=" + px
                                    Rectangle { anchors.fill: parent; z: -1; color: pal.surface0 }
                                }
                            }
                            Image {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                visible: win.previewKind === "image"
                                asynchronous: true
                                fillMode: Image.PreserveAspectFit
                                source: win.previewKind === "image" ? win.apiUrl + "/files/" + encodeURIComponent(win.selId) + "/raw" : ""
                            }
                        }
                    }
                }

                // status line
                RowLayout {
                    Layout.fillWidth: true
                    Text {
                        Layout.fillWidth: true
                        text: win.statusText !== "" ? win.statusText : (rows.count + " элем.")
                        elide: Text.ElideRight
                        color: win.statusError ? pal.red : pal.dim
                        font.family: pal.font
                        font.pixelSize: 12
                    }
                    Btn { label: "Корзина"; onClicked: trashPop.open() }
                }
            }

            // drag & drop of files from outside = upload into the current folder
            DropArea {
                id: drop
                anchors.fill: parent
                onEntered: function(d) { d.accepted = d.hasUrls; }
                onDropped: function(d) { if (d.hasUrls) win.importUrls(d.urls); }
            }
            Rectangle {
                anchors.fill: parent
                visible: drop.containsDrag
                color: Qt.alpha(pal.base, 0.75)
                border.width: 2
                border.color: pal.accent
                radius: 10
                Text {
                    anchors.centerIn: parent
                    text: "Отпустите, чтобы загрузить в эту папку"
                    color: pal.accent
                    font.family: pal.font
                    font.pixelSize: 18
                    font.bold: true
                }
            }
        }

        // ---- context menu ----
        Menu {
            id: ctxMenu
            padding: 4
            background: Rectangle { color: pal.surface0; radius: 8; border.width: 1; border.color: pal.surface2 }
            MI { shown: win.ctxItem !== null; text: win.ctxItem && win.ctxItem.kind === "file" ? "Открыть" : (win.ctxItem && win.ctxItem.kind === "folder" ? "Открыть папку" : "Изменить"); onTriggered: win.activate(win.ctxItem) }
            MI { shown: win.ctxItem !== null && win.ctxItem.kind !== "folder"; text: "Сохранить в Загрузки"; onTriggered: win.saveDownload(win.ctxItem) }
            MI { shown: win.ctxItem !== null && win.ctxItem.kind === "file" && win.isDoc(win.ctxItem.name); text: "Сохранить как PDF"; onTriggered: win.makePdf(win.ctxItem) }
            MI { shown: win.ctxItem !== null && win.canModify(win.ctxItem); text: "Переименовать (F2)"; onTriggered: win.startRename(win.ctxItem) }
            MI { shown: win.ctxItem !== null && win.canModify(win.ctxItem); text: "Удалить (Delete)"; onTriggered: win.askDelete(win.ctxItem) }
            MI { shown: win.ctxItem === null; text: "+ Папка"; onTriggered: win.newFolder() }
            MI { shown: win.ctxItem === null; text: "+ .md"; onTriggered: win.newNote() }
            MI { shown: win.ctxItem === null; text: "Загрузить файл…"; onTriggered: win.pickFile() }
            onClosed: list.forceActiveFocus()
        }

        Popup {
            id: trashPop
            parent: Overlay.overlay
            anchors.centerIn: parent
            modal: true
            focus: true
            padding: 14
            width: Math.min(740, win.width - 36)
            height: Math.min(520, win.height - 36)
            property string errorText: ""
            background: Rectangle { color: pal.surface0; radius: 12; border.width: 1; border.color: pal.accent }
            onOpened: {
                errorText = "";
                win.refreshTrash(false);
            }
            onClosed: list.forceActiveFocus()
            contentItem: ColumnLayout {
                RowLayout {
                    Layout.fillWidth: true
                    Text {
                        Layout.fillWidth: true
                        text: "Корзина"
                        color: pal.text
                        font.family: pal.font
                        font.pixelSize: 16
                        font.bold: true
                    }
                    Btn {
                        label: "Очистить корзину"
                        danger: true
                        enabled: trashList.count > 0
                        onClicked: win.trashAction(null, "empty")
                    }
                    Btn { label: "Закрыть"; onClicked: trashPop.close() }
                }
                Text {
                    Layout.fillWidth: true
                    visible: text !== ""
                    text: trashPop.errorText || (win.trashItems === null ? "Загрузка…" : (trashList.count ? "" : "Корзина пуста"))
                    color: trashPop.errorText ? pal.red : pal.dim
                    font.family: pal.font
                    font.pixelSize: 13
                }
                ListView {
                    id: trashList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    model: win.trashItems || []
                    spacing: 4
                    ScrollBar.vertical: ScrollBar {}
                    delegate: RowLayout {
                        id: trashRow
                        required property var modelData
                        readonly property var icon: win.iconFor(modelData.kind, win.trashName(modelData))
                        width: trashList.width - 12
                        spacing: 8
                        Item { Layout.preferredWidth: Math.min(trashRow.modelData.depth, 6) * 14 }
                        Text { text: trashRow.icon.g; color: trashRow.icon.c; font.family: pal.icons; font.pixelSize: 17 }
                        Text {
                            Layout.fillWidth: true
                            text: win.trashName(trashRow.modelData)
                            color: pal.text
                            font.family: pal.font
                            font.pixelSize: 13
                            elide: Text.ElideRight
                        }
                        Text {
                            visible: trashRow.modelData.trashed > 0
                            text: win.fmtDate(trashRow.modelData.trashed)
                            color: pal.dim
                            font.family: pal.font
                            font.pixelSize: 11
                        }
                        Btn {
                            visible: trashRow.modelData.trashed > 0
                            label: "Восстановить"
                            onClicked: win.trashAction(trashRow.modelData, "restore")
                        }
                        Btn {
                            visible: trashRow.modelData.trashed > 0
                            label: "Удалить навсегда"
                            danger: true
                            onClicked: win.trashAction(trashRow.modelData, "purge")
                        }
                    }
                }
            }
        }

        // ---- delete confirmation ----
        Popup {
            id: confirmPop
            parent: Overlay.overlay
            anchors.centerIn: parent
            modal: true
            padding: 18
            width: 380
            property string message: ""
            property string label: ""
            property var action: null
            background: Rectangle { color: pal.surface0; radius: 12; border.width: 1; border.color: pal.accent }
            onClosed: {
                if (trashPop.opened) trashList.forceActiveFocus();
                else list.forceActiveFocus();
            }
            contentItem: ColumnLayout {
                spacing: 14
                Text {
                    Layout.fillWidth: true
                    wrapMode: Text.Wrap
                    color: pal.text
                    font.family: pal.font
                    font.pixelSize: 14
                    text: confirmPop.message
                }
                RowLayout {
                    Layout.alignment: Qt.AlignRight
                    spacing: 8
                    Btn { id: cancelBtn; label: "Отмена"; onClicked: confirmPop.close() }
                    Btn {
                        label: confirmPop.label
                        danger: true
                        primary: true
                        onClicked: {
                            confirmPop.close();
                            confirmPop.action();
                        }
                    }
                }
            }
            onOpened: cancelBtn.forceActiveFocus()
        }
    }
}
