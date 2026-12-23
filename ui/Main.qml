import QtMultimedia
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Dialogs
import QtQuick.Layouts
import QvrPlay 1.0

ApplicationWindow {
    id: app

    readonly property color ink: "#edf2fa"
    readonly property color muted: "#96a6ba"
    readonly property color panel: "#141b25"
    readonly property color accent: "#56e0c3"
    readonly property color line: "#293443"
    readonly property color danger: "#ff9390"
    readonly property color alarm: "#ffa95a"
    property bool connected: false
    property bool busy: false
    property string failure: ""
    property var cameras: []
    property var recentRecorders: []
    property int parallelRequests: 4
    property bool hardwareAcceleration: true
    property bool softwareOnly: false
    property string snapshotDir: ""
    property bool snapshotBusy: false

    function saveSettings() {
        send({op: "settings", host: host.text.trim(), hardware: hardwareAcceleration,
              parallel: parallelRequests, language: language, snapshot_dir: snapshotDir});
    }

    function snapshot(i) {
        const tile = tiles.itemAt(i);
        if (snapshotBusy || !tile?.watching)
            return;
        if (!backend.capture(tile.token, i + 1)) {
            toast("No frame to save");
            return;
        }
        snapshotBusy = true;
        if (snapshotDir)
            backend.saveSnapshot(snapshotDir);
        else
            firstSnapshot.open();
    }

    FolderDialog {
        id: firstSnapshot
        title: app.t("Choose snapshot folder")
        onAccepted: {
            snapshotDir = backend.localPath(selectedFolder);
            saveSettings();
            backend.saveSnapshot(snapshotDir);
        }
        onRejected: {
            backend.discardSnapshot();
            snapshotBusy = false;
        }
    }
    property string language: "en"
    property var translations: ({})
    readonly property var calendarLocale: Qt.locale(language === "pl" ? "pl_PL" : "en_GB")

    // Keep service responses and control state independent of the UI language.
    function t(source) {
        const catalog = translations[language];
        return catalog && Object.prototype.hasOwnProperty.call(catalog, source) ? catalog[source] : source;
    }

    function message(source) {
        if (!source || language === "en")
            return source || "";
        return source.split(" · ").map(part => {
            const prefix = part.startsWith("HLS: ") ? "HLS: " : "";
            const value = part.slice(prefix.length);
            const http = value.match(/^(.+) returned HTTP (\d+)$/);
            if (http)
                return prefix + t("%1 returned HTTP %2").arg(t(http[1])).arg(http[2]);
            const denied = value.match(/^(.+) denied by QVR \(403\)\. Check account permissions\.$/);
            if (denied)
                return prefix + t("%1 denied by QVR (403). Check account permissions.").arg(t(denied[1]));
            const code = value.match(/ (\(0x[0-9A-F]+\))$/);
            return prefix + (code ? t(value.slice(0, code.index)) + code[0] : t(value));
        }).join(" · ");
    }
    property var order: []
    property int active: -1
    property int solo: -1
    property int gridVisibility: Window.Windowed
    property int serial: 0
    property int sessionToken: 0
    property int revision: 0
    property double now: Date.now()
    property double day: midnight(now, 0)
    property double nextDay: midnight(day, 1)
    property double start: 0
    property double epoch: 0
    // At the live edge another tiny replay session every few frames would
    // overload the recorder. Play out this short interval, then rejoin live.
    readonly property double replayEnd: start && epoch - start < 3000 ? Math.min(epoch, nextDay) : nextDay
    property double pausedAt: 0
    property int stepJob: 0
    property int pendingSteps: 0
    property double position: pausedAt || (start ? start + Math.max(0, now - epoch) : now)
    property double markIn: 0
    property double markOut: 0
    property var indexEntries: []
    property var historyRows: []
    readonly property var entries: indexEntries.concat(historyRows)
    property bool onlyGrid: false
    property int historyToken: 0
    property double historyEnd: 0
    property int historyOffset: 0
    property bool historyMore: false
    property bool historyRefresh: false
    property string historyError: ""
    property var thumbnails: ({
    })
    property string previewKey: ""
    property int previewToken: 0
    property bool hoverRequest: false
    property double nextPreviewAt: 0
    property var alarmCursor: ({
    })
    property var lastAlarm: ({
    })
    // When log access is denied, use the recorder's alarm intervals directly.
    readonly property var recordedAlarms: historyError && currentCoverage?.ranges ?
        currentCoverage.ranges.filter(r => r.event).map(r => Object.assign({}, r, {
            detail: "Alarm recording", key: "alarm:" + r.id + ":" + r.start
        })) : []
    readonly property var alertRows: entries.concat(recordedAlarms).filter((e) => {
        return e.event && e.start >= day && e.start < nextDay && cameras.some((cam, i) => {
            return cam.id === e.id && (!onlyGrid || order.includes(i));
        });
    }).sort((a, b) => {
        return b.start - a.start;
    })
    readonly property var gridIds: order.map(i => cameras[i].id).sort()
    readonly property string gridKey: gridIds.join(",")
    property var checkedDays: []
    readonly property var found: checkedDays.filter(e => !!e.id)
    readonly property var currentCoverage: checkedDays.find(e => e.day === day)
    readonly property var timelineRows: entries.concat(currentCoverage?.ranges || [])
    property bool timelineOnly: false
    property bool timelineUnavailable: false
    property double retryTimelineAt: 0
    property int scanDone: 0
    property int scanTotal: 0
    property bool scanIncomplete: false
    property int scanToken: 0
    property bool scanning: false
    property string drawer: ""
    property var downloads: []
    readonly property var pending: downloads.filter((d) => {
        return !d.done;
    })
    readonly property bool exporting: pending.length > 0
    property bool closingAfterCancel: false
    property string notice: ""
    property int dragging: -1
    property point pointer

    property int healthToken: 0
    property double healthUntil: 0

    function pollHealth(initial = false) {
        if (healthToken || !connected)
            return;
        const end = Date.now();
        const request = {op: "health", initial: initial, token: ++serial};
        healthToken = request.token;
        if (!historyError && end - healthUntil >= 60000) {
            request.begin = Math.max(end - 3600000, healthUntil - 30000);
            request.end = end;
        }
        send(request);
    }

    Timer {
        running: connected
        interval: 15000
        repeat: true
        onTriggered: pollHealth()
    }

    function updateHealth(e) {
        if (!connected || e.token !== healthToken)
            return;
        healthToken = 0;
        if (e.until)
            healthUntil = e.until;
        const events = new Map();
        for (const row of e.events || []) {
            if (!events.has(row.id))
                events.set(row.id, []);
            events.get(row.id).push(row);
        }
        for (let i = 0; i < tiles.count; ++i) {
            const tile = tiles.itemAt(i);
            const id = tile.modelData.id;
            tile.health.update(e.states ? (e.states[id] || "Unknown") : tile.health.stateName,
                               events.get(id) || [], Date.now());
        }
    }

    function resetAlerts() {
        historyRows = [];
        historyOffset = 0;
        historyEnd = 0;
        historyError = "";
        historyMore = false;
        historyToken = 0;
        for (let token of Object.values(thumbnails))
            if (token) backend.releasePreview(token);
        thumbnails = ({});
        cancelPreview();
        alarmCursor = ({
        });
        lastAlarm = ({
        });
        getAlerts(false);
    }

    function getAlerts(more, refresh = false) {
        if (!connected || historyToken)
            return ;

        historyToken = ++serial;
        historyRefresh = refresh;
        if (!more && !refresh) {
            historyEnd = Math.min(nextDay - 1, Date.now());
            historyOffset = 0;
        }
        send({
            "op": "alerts",
            "token": historyToken,
            "begin": day,
            "end": refresh ? Date.now() : historyEnd,
            "offset": more ? historyOffset : 0
        });
    }

    function readAlerts(e) {
        if (e.token !== historyToken)
            return ;

        historyToken = 0;
        if (e.error) {
            if (e.type === "alarm")
                toast(app.message(e.error));
            else
                historyError = e.error;
            return ;
        }
        if (e.type === "alarm") {
            if (!e.entries.length) {
                toast("No further alarm recording found");
                return ;
            }
            let hit = e.entries[0];
            alarmCursor[hit.id] = hit.start + 60000;
        } else {
            historyError = "";
            if (!historyRefresh) {
                if (!historyOffset)
                    historyRows = [];

                historyOffset = e.next;
                historyMore = e.more;
            }
        }
        let known = new Set(historyRows.map((row) => {
            return row.key;
        }));
        let fresh = e.entries.filter((row) => {
            return !known.has(row.key);
        });
        if (historyRefresh && e.type === "alerts" && fresh.length) {
            // If a whole page arrived between polls, start a new page window
            // so "Load older" can reach the intervening records.
            if (e.more && fresh.length === e.entries.length) {
                getAlerts(false);
                return ;
            }
            let seen = Object.assign({
            }, lastAlarm);
            for (let row of fresh) if (row.start >= Date.now() - 20000) {
                seen[row.id] = Date.now();
            }
            lastAlarm = seen;
        }
        if (fresh.length)
            historyRows = historyRows.concat(fresh);

    }

    function findAlarm() {
        if (active < 0 || historyToken)
            return ;

        let id = cameras[active].id;
        historyToken = ++serial;
        send({
            "op": "alarm",
            "token": historyToken,
            "id": id,
            "begin": alarmCursor[id] || day,
            "end": Math.min(nextDay - 1, Date.now())
        });
    }

    function playAlert(e) {
        let i = cameras.findIndex((cam) => {
            return cam.id === e.id;
        });
        if (i < 0)
            return ;

        select(i);
        seek(e.start);
        if (bar.xAt(e.start) < 0 || bar.xAt(e.start) > bar.width)
            bar.resetView();

    }

    function markAlert(e) {
        playAlert(e);
        markIn = Math.max(day, e.start - 10000);
        markOut = Math.min(nextDay, Date.now(), e.start + 20000);
        bar.span = 120000;
        bar.viewStart = Math.max(day, Math.min(e.start - 60000, nextDay - bar.span));
        bar.requestPaint();
        toast("Clip selected · Choose Export MP4 to save");
    }

    function jump(seconds) {
        let t = Math.min(now, Math.max(day, position + seconds * 1000));
        seek(t >= now ? 0 : t);
        if (bar.xAt(t) < 0 || bar.xAt(t) > bar.width) {
            bar.viewStart = Math.max(day, Math.min(t - bar.span / 2, nextDay - bar.span));
            bar.requestPaint();
        }
    }

    function imageKey(e) {
        return e.id + "@" + e.start;
    }

    function cancelPreview() {
        // Keep the worker slot until its reply, including session cleanup.
        if (previewToken && previewKey) {
            send({op: "stop", token: previewToken});
            previewKey = "";
        }
    }

    function requestPreview(id, stamp, hover = false) {
        let key = id + "@" + stamp;
        if (thumbnails[key] !== undefined)
            return false;

        previewKey = key;
        hoverRequest = hover;
        nextPreviewAt = Date.now() + 1000;
        previewToken = ++serial;
        send({
            "op": "thumbnail",
            "token": previewToken,
            "id": id,
            "stamp": stamp
        });
        return true;
    }

    function recordingGap(id, stamp) {
        let coverage = currentCoverage;
        if (!coverage?.ranges || stamp < day || stamp >= coverage.until)
            return false;
        return !coverage.ranges.some(r => r.id === id && r.start <= stamp && stamp < r.end)
            && !indexEntries.some(r => r.id === id && !r.event && r.start <= stamp && stamp < r.end);
    }

    function loadVisiblePreview() {
        if (previewToken || Date.now() < nextPreviewAt || (scanning && !timelineOnly) || (track.containsMouse && !track.settled))
            return ;
        // The settled pointer gets priority over the next alert card.
        if (track.settled && track.camera && track.stamp > 0 && track.stamp <= now && !peek.gap && requestPreview(track.camera.id, track.stamp, true))
            return ;

        if (!alertList.visible || alertList.moving)
            return ;

        let first = Math.max(0, Math.floor((alertList.contentY - alertList.originY) / 102));
        let end = Math.min(alertRows.length, first + Math.ceil(alertList.height / 102) + 1);
        for (let i = first; i < end; i++) {
            let e = alertRows[i];
            if (requestPreview(e.id, e.start))
                return ;

        }
    }

    function enqueue(cam, path, a, b) {
        if (pending.some((d) => {
            return d.path === path;
        })) {
            toast("That file is already queued");
            return ;
        }
        let job = {
            "token": ++serial,
            "op": "export",
            "id": cam.id,
            "name": cam.name,
            "fps": cam.fps,
            "path": path,
            "start": a,
            "end": b,
            "status": "Queued",
            "percent": 0,
            "bytes": 0,
            "done": false,
            "error": ""
        };
        downloads = downloads.concat([job]);
        drawer = "Downloads";
        runNext();
    }

    // Replace the changed row so its bindings update without rebuilding
    // the whole list under a pressed Cancel button.
    function patchDownload(token, changes) {
        downloads = downloads.map((job) => {
            return job.token === token ? Object.assign({
            }, job, changes) : job;
        });
    }

    function runNext() {
        let d = pending[0];
        if (d && d.status === "Queued") {
            patchDownload(d.token, {
                "status": "Connecting"
            });
            send(d);
        }
    }

    function cancelDownload(job) {
        if (job.done || job.status === "Cancelling")
            return ;

        if (job.status === "Queued") {
            patchDownload(job.token, {
                "done": true,
                "status": "Cancelled"
            });
        } else {
            patchDownload(job.token, {
                "status": "Cancelling"
            });
            send({
                "op": "stop",
                "token": job.token
            });
        }
    }

    function updateDownload(e) {
        let d = downloads.find((j) => {
            return j.token === e.token;
        });
        if (!d || d.done)
            return ;

        if (e.type === "progress") {
            let status = d.status === "Cancelling" ? d.status : (e.finishing ? "Finalizing" : "Downloading");
            patchDownload(e.token, {
                "bytes": e.bytes,
                "percent": e.percent,
                "status": status
            });
            return ;
        }
        patchDownload(e.token, {
            "status": e.status,
            "error": e.error,
            "done": true,
            "percent": e.status === "Saved" ? 100 : d.percent
        });
        toast(e.status === "Saved" ? "MP4 saved" : d.name + " · " + app.t(e.status));
        runNext();
        if (closingAfterCancel && !exporting)
            Qt.quit();

    }

    function send(data) {
        backend.send(JSON.stringify(data));
    }

    function midnight(t, n) {
        let d = new Date(t);
        return new Date(d.getFullYear(), d.getMonth(), d.getDate() + n).getTime();
    }

    function time(t) {
        return Qt.formatDateTime(new Date(t), "HH:mm:ss");
    }

    function date(t) {
        return calendarLocale.toString(new Date(t), "ddd, d MMM yyyy");
    }

    function toast(s) {
        notice = s;
        dismiss.restart();
    }

    function chooseRecorder(row) {
        recentMenu.close();
        failure = "";
        password.clear();
        host.text = row.host;
        user.text = row.user;
        parallelRequests = Math.max(1, Math.min(16, row.parallel || 4));
        password.forceActiveFocus();
    }

    function setRecents(rows, forgot) {
        recentRecorders = rows;
        if (forgot && host.text === forgot) {
            host.clear();
            parallelRequests = 4;
            user.clear();
            password.clear();
            host.forceActiveFocus();
        } else if (!forgot && rows.length && !busy && !connected && !host.text && !user.text) {
            chooseRecorder(rows[0]);
        }
    }

    function login() {
        if (busy || !host.text.trim() || !user.text || !password.text)
            return ;

        busy = true;
        failure = "";
        send({
            "op": "login",
            "host": host.text.trim(),
            "user": user.text,
            "password": password.text,
            "parallel": parallelRequests,
            "allow": allow.checked
        });
        password.clear();
    }

    function select(i, slot = -1) {
        let a = order.slice(), old = a.indexOf(i);
        if (old < 0) {
            a.splice(slot < 0 ? a.length : slot, 0, i);
        } else if (slot >= 0 && slot < a.length) {
            a[old] = a[slot];
            a[slot] = i;
        }
        order = a;
        active = i;
    }

    function remove(i) {
        order = order.filter((v) => {
            return v !== i;
        });
        if (active === i)
            active = order.length ? order[0] : -1;

    }

    function dropCamera() {
        let p = wall.mapFromItem(app.contentItem, pointer.x, pointer.y);
        if (p.x >= 0 && p.y >= 0 && p.x < wall.width && p.y < wall.height)
            select(dragging, Math.floor(p.x / wall.cw) + wall.cols * Math.floor(p.y / wall.ch));

        dragging = -1;
    }

    function fullscreen(i) {
        if (solo >= 0) {
            solo = -1;
            if (app.visibility !== gridVisibility)
                app.visibility = gridVisibility;
        } else {
            gridVisibility = app.visibility;
            active = i;
            solo = i;
            if (gridVisibility !== Window.FullScreen)
                backend.enterCameraFullscreen(app);
        }
    }

    function pause() {
        if (pausedAt) {
            seek(pausedAt, true);
            return;
        }
        const selected = tiles.itemAt(active);
        if (!selected?.hasFrame)
            return;
        const stamp = backend.freeze(selected.token);
        pausedAt = stamp > 0 ? Math.min(stamp, Date.now()) : position;
        start = pausedAt;
        if (pausedAt < day || pausedAt >= nextDay)
            day = midnight(pausedAt, 0);
        for (let i of order) {
            const tile = tiles.itemAt(i);
            if (tile.watching)
                tile.freeze();
        }
    }

    function stepFrame(direction) {
        if (!pausedAt)
            pause();
        if (!pausedAt || active < 0)
            return;
        if (stepJob) {
            pendingSteps = Math.max(-8, Math.min(8, pendingSteps + direction));
            return;
        }
        const tile = tiles.itemAt(active);
        if (tile?.watching)
            stepJob = tile.requestFrame(backend.freeze(tile.token) || pausedAt, direction);
    }

    function stepped(e) {
        for (let i of order) {
            const tile = tiles.itemAt(i);
            if (!tile || tile.stepToken !== e.token)
                continue;
            tile.stepToken = 0;
            const primary = e.token === stepJob;
            const ok = backend.finishStep(e.token, e.stamp && pausedAt ? tile.token : 0);
            if (primary)
                stepJob = 0;
            if (!pausedAt)
                return;
            if (!ok) {
                if (primary) {
                    pendingSteps = 0;
                    toast(app.message(e.error || "No adjacent frame available"));
                } else {
                    tile.status = e.error || "No adjacent frame available";
                }
                return;
            }
            tile.mode = "Paused";
            tile.status = "";
            if (!primary)
                return;
            pausedAt = e.stamp;
            start = pausedAt;
            if (pausedAt < day || pausedAt >= nextDay)
                day = midnight(pausedAt, 0);
            if (pendingSteps) {
                const delta = Math.sign(pendingSteps);
                pendingSteps -= delta;
                stepFrame(delta);
                return;
            }
            for (let other of order) {
                const peer = tiles.itemAt(other);
                if (other !== i && peer?.watching)
                    peer.requestFrame(pausedAt, 0);
            }
            return;
        }
    }

    function seek(t, seamless = false) {
        if (t > Date.now()) {
            toast("Choose a time in the past");
            return ;
        }
        if (pausedAt) {
            for (let i of order)
                tiles.itemAt(i)?.cancelStep();
        }
        pausedAt = 0;
        pendingSteps = 0;
        start = Math.floor(t);
        epoch = Date.now();
        if (!t)
            day = midnight(Date.now(), 0);
        if (seamless) {
            for (let i of order) {
                const tile = tiles.itemAt(i);
                if (tile?.watching)
                    tile.refresh(true);
            }
        } else {
            revision++;
        }
    }

    function stopScan() {
        scanDelay.stop();
        if (scanning)
            send({
            "op": "stop",
            "token": scanToken
        });

        scanning = false;
        scanToken = 0;
    }

    // Grid changes fetch metadata only. Older firmware needs explicit
    // calendar browsing before we spend a playback session checking dates.
    function loadTimeline() {
        if (!connected || !gridIds.length || dates.visible || scanning || host.text === "demo.invalid" || timelineUnavailable)
            return;
        const end = Date.now();
        if (end < retryTimelineAt)
            return;
        let begin = day;
        if (currentCoverage?.ranges) {
            if (currentCoverage.until >= nextDay || end - currentCoverage.until < 9000)
                return;
            // Recheck the overlap for late recordings and alarm intervals.
            // Occasionally reload the day to pick up older corrections.
            if (end - currentCoverage.fullCheck < 600000)
                begin = Math.max(day, currentCoverage.until - 120000);
        }
        beginScan([{begin: begin, end: Math.min(nextDay, end)}], true);
    }

    function mergeTimeline(previous, update) {
        const cutoff = update.day;
        const boundary = new Map();
        const key = r => r.id + (r.event ? ":alarm" : ":normal");
        for (const r of update.ranges) {
            if (r.start === cutoff)
                boundary.set(key(r), r);
        }
        for (const r of previous.ranges) {
            if (r.start >= cutoff)
                continue;
            const next = r.end >= cutoff && boundary.get(key(r));
            if (next)
                next.start = Math.min(next.start, r.start);
            else
                update.ranges.push(r.end <= cutoff ? r : Object.assign({}, r, {end: cutoff}));
        }
        if (previous.id && previous.stamp < cutoff) {
            update.id = previous.id;
            update.stamp = previous.stamp;
        }
        update.event = previous.event || update.event;
        update.day = previous.day;
        update.fullCheck = previous.fullCheck;
    }

    // This is a visual hint only. Previews and the calendar always use
    // confirmed footage, even when the most recent request is still in flight.
    function liveEdge(coverage, id) {
        return coverage?.ranges?.find(r => !r.event && r.id === id &&
            r.end === coverage.until)?.end || 0;
    }

    Timer {
        id: timelineDelay
        interval: 450
        onTriggered: loadTimeline()
    }

    Timer {
        running: connected && gridIds.length > 0 && !timelineUnavailable && day === midnight(now, 0)
        repeat: true
        interval: 10000
        onTriggered: loadTimeline()
    }

    function scan(refresh = false) {
        stopScan();
        if (!dates.visible || !gridIds.length)
            return;
        let days = [];
        let known = dates.summarize(false);
        let end = Date.now();
        for (let a = Math.min(dates.today, midnight(dates.following, -1)); a >= dates.month; a = midnight(a, -1)) {
            if (!refresh && checkedDays.some(e => e.day === a && end - e.checked < (a === dates.today ? 60000 : 600000)))
                continue;
            let info = known[a];
            days.push({begin: a, end: Math.min(midnight(a, 1), end),
                       recording: info.recording, event: info.event});
        }
        if (!days.length)
            return;
        beginScan(days, false);
    }

    function beginScan(days, onlyTimeline) {
        timelineOnly = onlyTimeline;
        scanDone = 0;
        scanTotal = days.length;
        scanIncomplete = false;
        scanning = true;
        scanToken = ++serial;
        send({op: "scan", token: scanToken, days: days, ids: gridIds, logs: !historyError, timelineOnly: onlyTimeline});
    }

    Timer {
        id: scanDelay
        interval: 320
        onTriggered: scan()
    }

    onEntriesChanged: {
        if (bar)
            bar.requestPaint();

    }
    onClosing: (event) => {
        if (exporting) {
            event.accepted = false;
            quitDialog.open();
        }
    }
    minimumWidth: 900
    minimumHeight: 560
    title: "QVR Play"
    color: "#0c1016"
    font.family: "Inter"
    font.pixelSize: 14
    onGridKeyChanged: {
        stopScan();
        checkedDays = [];
        if (dates.visible)
            dates.browse(dates.month);
        else if (connected && gridIds.length)
            timelineDelay.restart();
    }
    onDrawerChanged: {
        if (drawer !== "Alerts" && !hoverRequest)
            cancelPreview();
    }
    onDayChanged: {
        if (connected && gridIds.length) {
            if (timelineOnly)
                stopScan();
            timelineDelay.restart();
        }
        markIn = 0;
        markOut = 0;
        bar.resetView();
        resetAlerts();
    }

    Timer {
        interval: 180
        running: connected && (drawer === "Alerts" || track.settled) && solo < 0
        repeat: true
        onTriggered: loadVisiblePreview()
    }

    Timer {
        interval: 10000
        running: connected && !historyError && day === midnight(now, 0) && host.text !== "demo.invalid"
        repeat: true
        onTriggered: getAlerts(false, true)
    }

    Dialog {
        id: quitDialog

        anchors.centerIn: parent
        modal: true
        title: app.t("Cancel unfinished downloads and quit?")
        footer: DialogButtonBox {
            Action { text: app.t("Yes"); DialogButtonBox.buttonRole: DialogButtonBox.YesRole }
            Action { text: app.t("No"); DialogButtonBox.buttonRole: DialogButtonBox.NoRole }
        }
        onAccepted: {
            closingAfterCancel = true;
            for (let d of pending.slice().reverse()) cancelDownload(d)
            if (!exporting)
                Qt.quit();

        }
    }

    Connections {
        function onSnapshotSaved(saved) {
            snapshotBusy = false;
            toast(saved ? "Snapshot saved" : "Cannot save snapshot. Check the folder in Settings.");
        }
        function onEventReady(data) {
            let e = JSON.parse(data);
            switch (e.type) {
            case "settings":
                snapshotDir = e.general.snapshot_dir;
                translations = e.translations;
                language = e.general.language;
                hardwareAcceleration = e.general.hardware;
                parallelRequests = e.general.parallel;
                softwareOnly = e.softwareOnly;
                break;
            case "settingsError":
                if (connected)
                    toast("Settings applied, but could not be saved.");
                else
                    failure = "Settings applied, but could not be saved.";
                break;
            case "recent":
                setRecents(e.rows, e.forgot);
                break;
            case "demo":
                host.text = "demo.invalid";
                user.text = "Demo";
                password.text = "demo";
                login();
                break;
            case "connected":
                busy = false;
                cameras = e.cams;
                sessionToken = ++serial;
                timelineUnavailable = false;
                retryTimelineAt = 0;
                backend.showGrid(app, loginWindow);
                connected = true;
                resetAlerts();
                healthUntil = 0;
                pollHealth(true);
                send({
                    "op": "index",
                    "token": sessionToken
                });
                if (host.text === "demo.invalid" && cameras.length === 4) {
                    order = [0, 1, 2, 3];
                    active = 0;
                }
                break;
            case "failed":
                busy = false;
                failure = e.error;
                break;
            case "health":
                updateHealth(e);
                break;
            case "tile":
                if (pausedAt)
                    break;
                for (let i = 0; i < tiles.count; i++) {
                    let item = tiles.itemAt(i);
                    if (item && item.token === e.token) {
                        item.streamEvent(e);
                    }
                }
                break;
            case "stepped":
                stepped(e);
                break;
            case "index":
                if (connected && e.token === sessionToken)
                    indexEntries = e.entries;

                break;
            case "alarm":
            case "alerts":
                readAlerts(e);
                break;
            case "thumbnail":
                if (e.token !== previewToken || !previewKey) {
                    if (e.token === previewToken)
                        previewToken = 0;
                    if (e.ready)
                        backend.releasePreview(e.token);
                    break;
                }
                previewToken = 0;
                if (e.retryMs > 0) {
                    nextPreviewAt = Date.now() + Math.max(1000, e.retryMs);
                    break;
                }
                let cache = Object.assign({}, thumbnails);
                let keys = Object.keys(cache);
                if (keys.length >= 80) {
                    if (cache[keys[0]]) backend.releasePreview(cache[keys[0]]);
                    delete cache[keys[0]];
                }
                cache[previewKey] = e.ready ? e.token : 0;
                thumbnails = cache;
                break;
            case "found":
                if (e.token === scanToken) {
                    if (e.eventDays) {
                        let days = new Set(e.eventDays);
                        checkedDays = checkedDays.map(v => days.has(v.day) ? Object.assign({}, v, {event: true}) : v);
                        break;
                    }
                    if (e.ranges) {
                        timelineUnavailable = false;
                        if (timelineOnly && e.day > day && currentCoverage?.ranges)
                            mergeTimeline(currentCoverage, e);
                        else
                            e.fullCheck = e.until;
                    }
                    e.checked = Date.now();
                    checkedDays = checkedDays.filter(v => v.day !== e.day).slice(-365).concat([e]);
                    scanDone++;
                    bar.requestPaint();
                }
                break;
            case "scanned":
                if (e.token === scanToken) {
                    scanning = false;
                    if (timelineOnly) {
                        // Back off after transient errors on a supported NAS.
                        timelineUnavailable = e.incomplete && !currentCoverage?.ranges;
                        retryTimelineAt = e.incomplete ? Date.now() + 60000 : 0;
                    } else
                        scanIncomplete = e.incomplete;
                }

                break;
            case "progress":
            case "export":
                updateDownload(e);
                break;
            }
        }

        target: backend
    }

    Timer {
        id: dismiss

        interval: 4800
        onTriggered: notice = ""
    }

    Timer {
        running: connected
        repeat: true
        interval: 250
        onTriggered: {
            let was = now;
            now = Date.now();
            if (!app.start && day === midnight(was, 0) && now >= nextDay)
                day = midnight(now, 0);

            if (app.start && !pausedAt && position >= Math.min(replayEnd, now))
                seek(0, true);

        }
    }

    Timer {
        running: connected
        repeat: true
        interval: 2500
        onTriggered: send({
            "op": "index",
            "token": sessionToken
        })
    }

    Shortcut {
        sequence: "J"
        enabled: !gridSettings.visible && connected && order.length > 0 && (start > 0 || day === midnight(now, 0))
        onActivated: jump(-10)
    }

    Shortcut {
        sequence: "L"
        enabled: !gridSettings.visible && connected && start > 0
        onActivated: jump(10)
    }

    Shortcut {
        sequence: "S"
        enabled: connected && !gridSettings.visible && active >= 0 && !snapshotBusy
        onActivated: snapshot(active)
        autoRepeat: false
    }

    Shortcut {
        sequence: "Space"
        enabled: !gridSettings.visible && connected && active >= 0
        onActivated: pause()
        autoRepeat: false
    }

    Shortcut {
        sequence: ","
        enabled: !gridSettings.visible && connected && active >= 0
        onActivated: stepFrame(-1)
    }
    Shortcut {
        sequence: "."
        enabled: !gridSettings.visible && connected && active >= 0
        onActivated: stepFrame(1)
    }

    Shortcut {
        sequence: "Escape"
        enabled: solo >= 0
        onActivated: fullscreen(solo)
    }

    Shortcut {
        sequence: "F11"
        enabled: !gridSettings.visible && active >= 0
        onActivated: fullscreen(active)
    }

    ApplicationWindow {
        id: loginWindow

        transientParent: null
        visible: !app.connected
        title: app.title
        font: app.font
        color: panel
        flags: Qt.Window | Qt.CustomizeWindowHint | Qt.WindowTitleHint | Qt.WindowSystemMenuHint
               | Qt.WindowMinimizeButtonHint | Qt.WindowCloseButtonHint
        width: 414
        height: 496
        minimumWidth: 414
        maximumWidth: 414
        minimumHeight: 496
        maximumHeight: 496
        onVisibilityChanged: (state) => {
            if (state === Window.Maximized || state === Window.FullScreen)
                showNormal();
        }

        SettingsPanel {
            id: loginSettings
            parent: loginWindow.contentItem
        }

        Rectangle {
            id: loginScene
            anchors.fill: parent
            color: panel

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 30
                spacing: 8

                RowLayout {
                    Layout.fillWidth: true
                    Brand {}
                    Item { Layout.fillWidth: true }
                    Action {
                        id: loginSettingsButton
                        text: app.t("Settings")
                        enabled: !busy
                        onClicked: loginSettings.open()
                    }
                }

                Item { Layout.preferredHeight: 5 }
                Txt {
                    text: app.t("Connect to a recorder")
                    font.pixelSize: 23
                    font.weight: Font.DemiBold
                }
                Caption {
                    text: "QVR Pro   /   HTTPS"
                    Layout.bottomMargin: 2
                }

                Field {
                    id: host

                    enabled: !busy
                    placeholderText: app.t("IP or hostname[:port]")
                    focus: true
                    rightPadding: recentButton.visible ? recentButton.width + 10 : 11
                    onTextEdited: password.clear()
                    Keys.onDownPressed: if (recentRecorders.length) recentMenu.open()

                    Action {
                        id: recentButton

                        visible: recentRecorders.length > 0
                        anchors.right: parent.right
                        anchors.rightMargin: 5
                        anchors.verticalCenter: parent.verticalCenter
                        implicitHeight: 30
                        text: app.t("Recent  ▾")
                        Accessible.name: app.t("Recent recorders")
                        onClicked: recentMenu.open()
                    }

                    Popup {
                        id: recentMenu

                        y: host.height + 4
                        width: host.width
                        height: Math.min(232, recentRecorders.length * 52 + 12)
                        padding: 6
                        focus: true
                        onOpened: {
                            recentList.currentIndex = Math.max(0, recentRecorders.findIndex(r => r.host === host.text));
                            recentList.forceActiveFocus();
                        }

                        background: Rectangle {
                            color: "#192330"
                            radius: 9
                            border.color: line
                        }

                        contentItem: ListView {
                            id: recentList

                            clip: true
                            model: recentRecorders
                            boundsBehavior: Flickable.StopAtBounds
                            Keys.onReturnPressed: if (currentIndex >= 0) chooseRecorder(recentRecorders[currentIndex])
                            Keys.onEnterPressed: if (currentIndex >= 0) chooseRecorder(recentRecorders[currentIndex])
                            ScrollBar.vertical: ScrollBar {}

                            delegate: Rectangle {
                                id: recentRow

                                required property int index
                                required property var modelData
                                width: ListView.view.width - 6
                                height: 52
                                color: pick.containsMouse ? "#28394b" : ListView.isCurrentItem ? "#193738" : "transparent"
                                radius: 6

                                Txt {
                                    x: 10
                                    y: 7
                                    width: parent.width - 58
                                    elide: Text.ElideRight
                                    text: recentRow.modelData.host
                                    font.weight: Font.DemiBold
                                }

                                Caption {
                                    x: 10
                                    y: 28
                                    width: parent.width - 58
                                    elide: Text.ElideRight
                                    text: recentRow.modelData.user
                                }

                                MouseArea {
                                    id: pick

                                    anchors.fill: parent
                                    anchors.rightMargin: 40
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: chooseRecorder(recentRow.modelData)
                                }

                                Action {
                                    anchors.verticalCenter: parent.verticalCenter
                                    anchors.right: parent.right
                                    text: "×"
                                    flatStyle: true
                                    Accessible.name: app.t("Forget %1").arg(recentRow.modelData.host)
                                    ToolTip.visible: hovered
                                    ToolTip.text: app.t("Forget this recorder")
                                    onClicked: {
                                        recentMenu.close();
                                        send({op: "forget", host: recentRow.modelData.host});
                                    }
                                }
                            }
                        }
                    }
                }

                Field {
                    id: user

                    enabled: !busy
                    placeholderText: app.t("Username")
                }

                Field {
                    id: password

                    enabled: !busy
                    placeholderText: app.t("Password")
                    echoMode: TextInput.Password
                }

                CheckBox {
                    id: allow

                    enabled: !busy
                    checked: true
                    leftPadding: 0
                    spacing: 8

                    indicator: Rectangle {
                        width: 17
                        height: 17
                        radius: 4
                        anchors.verticalCenter: parent.verticalCenter
                        color: allow.checked ? accent : line

                        Txt {
                            anchors.centerIn: parent
                            text: allow.checked ? "✓" : ""
                            color: panel
                            font.bold: true
                        }

                    }

                    contentItem: Txt {
                        leftPadding: 25
                        text: app.t("Allow untrusted certificates")
                        font.pixelSize: 13
                    }

                }

                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    Layout.preferredHeight: 36
                    text: app.message(failure) || (allow.checked ? app.t("Encrypted, but the recorder’s identity isn’t verified. Use only on a trusted network.") : app.t("The recorder must present a trusted certificate."))
                    color: failure ? alarm : muted
                }

                Action {
                    text: busy ? app.t("Connecting…") : app.t("Connect")
                    primary: true
                    enabled: !busy && host.text.trim() !== "" && user.text !== "" && password.text !== ""
                    Layout.fillWidth: true
                    implicitHeight: 42
                    onClicked: login()
                }

            }

        }

    }

    SettingsPanel {
        id: gridSettings
        parent: app.contentItem
    }

    Item {
        id: scene

        anchors.fill: parent

        Rectangle {
            id: head

            visible: connected && solo < 0
            width: parent.width
            height: 56
            color: panel

            Row {
                anchors.left: parent.left
                anchors.leftMargin: 18
                anchors.verticalCenter: parent.verticalCenter
                spacing: 24

                Brand {
                }

                Rectangle {
                    width: 1
                    height: 24
                    y: 3
                    color: line
                }

                Caption {
                    text: host.text === "demo.invalid" ? app.t("Offline demo") : host.text
                    height: 30
                    elide: Text.ElideRight
                    width: Math.min(200, Math.max(0, headerActions.x - 245))
                }

            }

            Row {
                id: headerActions

                anchors.right: parent.right
                anchors.rightMargin: 16
                anchors.verticalCenter: parent.verticalCenter
                spacing: 12

                Caption {
                    height: 34
                    visible: app.width >= 1210
                    text: app.t("%1 viewing    /    %2 cameras").arg(order.length).arg(cameras.length)
                }

                Action {
                    text: app.t("Alerts") + (alertRows.length ? "  " + alertRows.length + (historyMore ? "+" : "") : "")
                    primary: drawer === "Alerts"
                    onClicked: drawer = primary ? "" : "Alerts"
                }

                Action {
                    text: "↓  " + app.t("Downloads") + (exporting ? "  " + pending.length + " · " + pending[0].percent + "%" : "")
                    primary: drawer === "Downloads"
                    onClicked: drawer = primary ? "" : "Downloads"
                }

                Action {
                    text: app.t("Full screen")
                    enabled: active >= 0
                    onClicked: fullscreen(active)
                }

                Action {
                    id: gridSettingsButton
                    text: app.t("Settings")
                    onClicked: gridSettings.open()
                }

                Action {
                    id: disconnectButton
                    text: app.t("Disconnect")
                    enabled: !exporting
                    flatStyle: true
                    onClicked: {
                        order = [];
                        active = -1;
                        send({
                            "op": "logout"
                        });
                        downloads = [];
                        drawer = "";
                        healthToken = 0;
                        cameras = [];
                        backend.hideGrid();
                        connected = false;
                        indexEntries = [];
                        resetAlerts();
                        onlyGrid = false;
                        checkedDays = [];
                        seek(0);
                        password.forceActiveFocus();
                    }
                }

            }

        }

        Rectangle {
            id: rail

            visible: connected && solo < 0
            width: 206
            anchors.top: head.bottom
            anchors.bottom: parent.bottom
            color: panel

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 12
                spacing: 12

                Caption {
                    text: app.t("CAMERAS")
                    font.letterSpacing: 1.6
                    Layout.leftMargin: 6
                    Layout.topMargin: 8
                }

                ListView {
                    id: cameraList
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 5
                    model: cameras

                    delegate: Rectangle {
                        required property int index
                        required property var modelData
                        property bool selected: order.includes(index)
                        readonly property var health: tiles.count > index ? tiles.itemAt(index)?.health : null
                        readonly property string info: modelData.resolution || app.t("Channel %1").arg(index + 1)

                        width: ListView.view.width
                        height: 57
                        radius: 8
                        color: active === index ? "#193738" : hover.containsMouse ? "#202c3b" : "transparent"

                        Rectangle {
                            x: 9
                            y: 24
                            width: 8
                            height: 8
                            radius: 4
                            color: health?.warning ? health.tint : health?.stateName === "Connected" ? accent : muted
                            opacity: health?.stateName === "Unknown" ? 0.55 : 1
                        }

                        Txt {
                            x: 26
                            y: 9
                            width: parent.width - 53
                            elide: Text.ElideRight
                            text: modelData.name
                            font.weight: Font.Medium
                        }

                        Caption {
                            x: 26
                            y: 31
                            width: parent.width - 53
                            elide: Text.ElideRight
                            text: health?.warning ? health.label : info
                            color: health?.warning ? health.tint : muted
                        }

                        Txt {
                            anchors.right: parent.right
                            anchors.rightMargin: 10
                            anchors.verticalCenter: parent.verticalCenter
                            text: selected ? "−" : "+"
                            color: muted
                            font.pixelSize: 18
                        }

                        MouseArea {
                            id: hover

                            property point origin

                            anchors.fill: parent
                            hoverEnabled: true
                            preventStealing: true
                            acceptedButtons: Qt.LeftButton | Qt.RightButton
                            ToolTip.visible: containsMouse && !pressed
                            ToolTip.delay: 800
                            ToolTip.text: (health ? app.t(health.stateName) + "  ·  " + app.t("%1 reconnects in the last hour").arg(health.count) + "\n" : "") +
                                          app.t("Right-click to copy camera GUID")
                            onPressed: (m) => {
                                origin = Qt.point(m.x, m.y);
                            }
                            onPositionChanged: (m) => {
                                if (pressed && (pressedButtons & Qt.LeftButton) && Math.abs(m.x - origin.x) > 7)
                                    dragging = index;

                                if (pressed)
                                    pointer = mapToItem(app.contentItem, m.x, m.y);

                            }
                            onReleased: (m) => {
                                if (m.button === Qt.RightButton) {
                                    copyField.text = modelData.id;
                                    copyField.selectAll();
                                    copyField.copy();
                                    toast(app.t("Copied GUID for %1").arg(modelData.name));
                                } else if (dragging >= 0)
                                    dropCamera();
                                else if (selected && m.x > width - 36)
                                    remove(index);
                                else
                                    select(index);
                            }
                            onCanceled: dragging = -1
                        }

                    }

                    ScrollBar.vertical: ScrollBar {
                    }

                }

                Action {
                    text: order.length ? app.t("Clear grid") : app.t("View all")
                    Layout.fillWidth: true
                    onClicked: {
                        if (order.length) {
                            order = [];
                            active = -1;
                        } else {
                            order = cameras.map((c, i) => {
                                return i;
                            });
                            active = 0;
                        }
                    }
                }

                Caption {
                    text: app.t("Drag to arrange\nDouble-click to expand\nScroll to zoom")
                    lineHeight: 1.45
                    Layout.leftMargin: 6
                    Layout.bottomMargin: 8
                }

            }

        }

        Item {
            id: wall

            property int cols: solo >= 0 ? 1 : Math.max(1, Math.ceil(Math.sqrt(order.length)))
            property int rows: solo >= 0 ? 1 : Math.max(1, Math.ceil(order.length / cols))
            property real cw: width / cols
            property real ch: height / rows

            visible: connected
            x: solo < 0 ? rail.width + 8 : 0
            y: solo < 0 ? head.height + 8 : 0
            width: parent.width - x - (solo < 0 ? 8 + inspector.width : 0)
            height: parent.height - y - (solo < 0 ? footer.height + 8 : 0)

            Column {
                anchors.centerIn: parent
                spacing: 14
                visible: !order.length

                Grid {
                    anchors.horizontalCenter: parent.horizontalCenter
                    columns: 2
                    spacing: 5

                    Repeater {
                        model: 4

                        Rectangle {
                            width: 38
                            height: 24
                            radius: 4
                            color: index === 0 ? "#1a4744" : panel
                            border.color: index === 0 ? accent : line
                        }

                    }

                }

                Txt {
                    text: app.t("Choose your view")
                    font.pixelSize: 22
                    anchors.horizontalCenter: parent.horizontalCenter
                }

                Caption {
                    text: app.t("Click or drag a camera here to begin.")
                }

            }

            Repeater {
                id: tiles

                model: cameras

                delegate: Rectangle {
                    id: tile

                    required property int index
                    required property var modelData
                    property int slot: solo >= 0 ? 0 : order.indexOf(index)
                    property bool watching: connected && order.includes(index) && (solo < 0 || solo === index)
                    property int token: 0
                    property int stepToken: 0
                    readonly property CameraHealth health: CameraHealth {
                        stateName: tile.modelData.connection || "Unknown"
                        onRestored: {
                            if (tile.watching && !app.start && tile.status && tile.status !== "Connecting…")
                                tile.refresh();
                        }
                    }
                    property bool liveSession: false
                    property bool recovering: false
                    property string mode: ""
                    readonly property bool hasFrame: video.sourceRect.width > 0
                    property string status: ""
                    property real zoom: 1
                    // Store the focus in image coordinates, excluding letterboxing.
                    // Recompute the crop when resizing, switching streams or going fullscreen.
                    property point focusPoint: Qt.point(0.5, 0.5)
                    readonly property rect picture: video.contentRect
                    readonly property real fractionX: Math.min(1, viewport.width / Math.max(1, picture.width * zoom))
                    readonly property real fractionY: Math.min(1, viewport.height / Math.max(1, picture.height * zoom))
                    readonly property real centerX: bound(focusPoint.x, fractionX)
                    readonly property real centerY: bound(focusPoint.y, fractionY)

                    function bound(value, fraction) {
                        return Math.max(fraction / 2, Math.min(1 - fraction / 2, value));
                    }

                    function centerOn(x, y) {
                        focusPoint = Qt.point(bound(x, fractionX), bound(y, fractionY));
                    }

                    function zoomAt(delta, x, y) {
                        if (!hasFrame || picture.width <= 0 || picture.height <= 0)
                            return;
                        const next = Math.max(1, Math.min(8, zoom * Math.pow(1.2, delta / 120)));
                        const shift = 1 / zoom - 1 / next;
                        const cx = centerX + (x - width / 2) * shift / picture.width;
                        const cy = centerY + (y - height / 2) * shift / picture.height;
                        zoom = next;
                        centerOn(cx, cy);
                    }
                    property bool sub: modelData.streams !== 1 && width * zoom * Screen.devicePixelRatio < 850 && height * zoom * Screen.devicePixelRatio < 600
                    property bool alert: !start && (now - (lastAlarm[modelData.id] || 0) < 6000 || indexEntries.some((e) => {
                        return e.id === modelData.id && e.event && e.start <= now && now - e.start < 6000;
                    }))

                    function freeze() {
                        restart.stop();
                        if (token) {
                            backend.freeze(token);
                            // Let the existing stream fill a small forward buffer.
                            endPrefetch.restart();
                        }
                        if (!token || !hasFrame) {
                            requestFrame(pausedAt, 0);
                            return;
                        }
                        mode = "Paused";
                        status = "";
                    }

                    Timer {
                        id: endPrefetch
                        interval: 1700
                        onTriggered: if (tile.token && app.pausedAt) app.send({op: "freeze", token: tile.token})
                    }

                    function cancelStep() {
                        if (stepToken) {
                            backend.detach(stepToken);
                            send({op: "stop", token: stepToken});
                            if (stepJob === stepToken) {
                                stepJob = 0;
                                pendingSteps = 0;
                            }
                            stepToken = 0;
                        }
                    }

                    function requestFrame(at, direction) {
                        cancelStep();
                        restart.stop();
                        if (!token) {
                            token = ++serial;
                            backend.attach(token, video.videoSink);
                            backend.freeze(token);
                        }
                        stepToken = ++serial;
                        backend.prepareStep(stepToken);
                        send({op: "step", token: stepToken, source: token, id: modelData.id, at: at, direction: direction});
                        return stepToken;
                    }

                    function streamEvent(e) {
                        if (liveSession && !app.start) {
                            if (e.error && (mode || recovering)) {
                                recovering = true;
                                retry.restart();
                            } else if (e.label && recovering) {
                                retry.stop();
                                health.streamRecovered(Date.now());
                                recovering = false;
                                retry.interval = 3000;
                            }
                        }
                        status = e.error || "";
                        mode = e.label || "";
                    }

                    Timer {
                        id: retry
                        interval: 3000
                        onTriggered: {
                            if (tile.watching && !app.start && tile.recovering) {
                                interval = Math.min(60000, interval * 2);
                                tile.refresh();
                            }
                        }
                    }

                    function stop() {
                        retry.stop();
                        endPrefetch.stop();
                        cancelStep();
                        if (token) {
                            backend.detach(token);
                            send({
                                "op": "stop",
                                "token": token
                            });
                            token = 0;
                        }
                    }

                    function refresh(seamless = false) {
                        restart.stop();
                        retry.stop();
                        if (pausedAt && watching) {
                            if (!stepToken)
                                requestFrame(pausedAt, 0);
                            return;
                        }
                        const previous = seamless && watching && hasFrame ? token : 0;
                        if (previous) {
                            endPrefetch.stop();
                            token = ++serial;
                            backend.replaceStream(previous, token);
                            status = "";
                        } else {
                            stop();
                            if (!watching)
                                return;
                            token = ++serial;
                            backend.attach(token, video.videoSink);
                            status = "Connecting…";
                        }
                        liveSession = !app.start;
                        if (!liveSession)
                            recovering = false;
                        mode = "";
                        send({
                            "op": "watch",
                            "token": token,
                            "previous": previous,
                            "id": modelData.id,
                            "sub": sub,
                            "start": start ? Math.floor(position) : 0,
                            "epoch": Math.max(now, epoch),
                            "end": replayEnd,
                            "fps": modelData.fps
                        });
                    }

                    x: (slot % wall.cols) * wall.cw + 3
                    y: Math.floor(slot / wall.cols) * wall.ch + 3
                    width: wall.cw - 6
                    height: wall.ch - 6
                    visible: watching
                    color: "#05080b"
                    radius: 8
                    onWatchingChanged: {
                        if (watching)
                            restart.restart();
                        else {
                            recovering = false;
                            stop();
                        }
                    }
                    onSubChanged: {
                        if (watching && !start)
                            restart.restart();

                    }
                    Component.onDestruction: stop()

                    Connections {
                        function onRevisionChanged() {
                            if (tile.watching)
                                restart.restart();

                        }

                        target: app
                    }

                    Timer {
                        id: restart

                        interval: 180
                        onTriggered: tile.refresh()
                    }

                    Item {
                        id: viewport
                        anchors.fill: parent
                        anchors.margins: 3
                        clip: true

                        Item {
                            id: pictureLayer
                            width: viewport.width
                            height: viewport.height
                            transformOrigin: Item.TopLeft
                            scale: tile.zoom
                            x: width / 2 - (tile.picture.x + tile.centerX * tile.picture.width) * scale
                            y: height / 2 - (tile.picture.y + tile.centerY * tile.picture.height) * scale

                            VideoOutput {
                                id: video

                                anchors.fill: parent
                                visible: GraphicsInfo.api !== GraphicsInfo.Software
                            }

                            SoftwareVideo {
                                anchors.fill: parent
                                visible: GraphicsInfo.api === GraphicsInfo.Software
                                source: visible ? video.videoSink : null
                            }

                        }

                    }

                    Caption {
                        anchors.centerIn: parent
                        text: app.message(tile.status)
                        visible: !!text
                        width: parent.width - 32
                        wrapMode: Text.WordWrap
                        horizontalAlignment: Text.AlignHCenter
                    }

                    Rectangle {
                        anchors.fill: parent
                        radius: 8
                        color: "transparent"
                        border.width: 2
                        border.color: tile.alert ? alarm : active === index ? accent : line

                        SequentialAnimation on opacity {
                            running: tile.alert
                            loops: Animation.Infinite
                            onStopped: parent.opacity = 1

                            NumberAnimation {
                                to: 0.22
                                duration: 320
                            }

                            NumberAnimation {
                                to: 1
                                duration: 320
                            }

                        }

                    }

                    Rectangle {
                        x: 12
                        y: 12
                        width: Math.max(0, Math.min(titleRow.implicitWidth + 20, captureButton.x - 18))
                        height: 28
                        radius: 6
                        color: "#c7101721"
                        clip: true

                        Row {
                            id: titleRow

                            x: 10
                            spacing: 8

                            Txt {
                                height: 28
                                text: tile.modelData.name
                                font.pixelSize: 13
                                font.weight: Font.DemiBold
                            }

                            Caption {
                                height: 28
                                visible: !app.start && tile.health.warning
                                text: tile.health.label
                                color: tile.health.tint
                            }

                            Caption {
                                height: 28
                                text: tile.mode.split("  ·  ").map(part => app.t(part)).join("  ·  ")
                                color: accent
                            }

                        }

                    }

                    MouseArea {
                        property point down
                        property point origin

                        anchors.fill: parent
                        onPressed: (m) => {
                            active = index;
                            down = Qt.point(m.x, m.y);
                            origin = Qt.point(tile.centerX, tile.centerY);
                        }
                        onDoubleClicked: fullscreen(index)
                        onPositionChanged: (m) => {
                            if (!pressed)
                                return ;

                            if (tile.zoom > 1) {
                                tile.centerOn(origin.x + (down.x - m.x) / Math.max(1, tile.picture.width * tile.zoom),
                                              origin.y + (down.y - m.y) / Math.max(1, tile.picture.height * tile.zoom));
                            } else if (solo < 0 && Math.hypot(m.x - down.x, m.y - down.y) > 8) {
                                dragging = index;
                                pointer = mapToItem(app.contentItem, m.x, m.y);
                            }
                        }
                        onReleased: {
                            if (dragging >= 0)
                                dropCamera();

                        }
                        onCanceled: dragging = -1
                        onWheel: w => tile.zoomAt(w.angleDelta.y, w.x, w.y)
                    }

                    Loader {
                        objectName: "overview"
                        active: solo === tile.index && tile.watching && tile.zoom > 1 &&
                                tile.hasFrame && tile.picture.width > 0 && tile.picture.height > 0
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        anchors.margins: 20
                        sourceComponent: Rectangle {
                            id: overview
                            readonly property real ratio: Math.min(288 / tile.picture.width, 180 / tile.picture.height, 0.22)
                            width: Math.round(tile.picture.width * ratio) + 10
                            height: Math.round(tile.picture.height * ratio) + 10
                            color: "#e6101721"
                            radius: 8
                            border.color: "#8096a6ba"

                            // Sample the existing frame at thumbnail size, before
                            // its pan/zoom transform. No second decoder or stream.
                            ShaderEffectSource {
                                id: miniature
                                anchors.fill: parent
                                anchors.margins: 5
                                sourceItem: pictureLayer
                                sourceRect: tile.picture
                                textureSize: Qt.size(width * Screen.devicePixelRatio, height * Screen.devicePixelRatio)
                                smooth: true

                                Rectangle {
                                    id: selection
                                    width: parent.width * tile.fractionX
                                    height: parent.height * tile.fractionY
                                    x: parent.width * tile.centerX - width / 2
                                    y: parent.height * tile.centerY - height / 2
                                    color: "#1856e0c3"
                                    border.color: accent
                                    border.width: 2
                                    Rectangle {
                                        anchors.fill: parent
                                        anchors.margins: 2
                                        color: "transparent"
                                        border.color: "#a0060a10"
                                    }
                                }
                                // Dim the four regions outside the current view.
                                Rectangle { width: parent.width; height: selection.y; color: "#70060a10" }
                                Rectangle { width: parent.width; anchors.top: selection.bottom; anchors.bottom: parent.bottom; color: "#70060a10" }
                                Rectangle { width: selection.x; y: selection.y; height: selection.height; color: "#70060a10" }
                                Rectangle { anchors.left: selection.right; anchors.right: parent.right; y: selection.y; height: selection.height; color: "#70060a10" }

                                MouseArea {
                                    anchors.fill: parent
                                    property point offset
                                    cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
                                    Accessible.name: app.t("Drag to pan or click to center the view")
                                    onPressed: m => {
                                        const dx = m.x / width - tile.centerX;
                                        const dy = m.y / height - tile.centerY;
                                        const inside = Math.abs(dx) <= tile.fractionX / 2 && Math.abs(dy) <= tile.fractionY / 2;
                                        offset = inside ? Qt.point(dx, dy) : Qt.point(0, 0);
                                        tile.centerOn(m.x / width - offset.x, m.y / height - offset.y);
                                    }
                                    onPositionChanged: m => {
                                        if (pressed)
                                            tile.centerOn(m.x / width - offset.x, m.y / height - offset.y);
                                    }
                                    onWheel: w => tile.zoomAt(w.angleDelta.y, tile.width / 2, tile.height / 2)
                                }
                            }
                        }
                    }

                    Action {
                        id: captureButton
                        anchors.right: exitButton.left
                        anchors.rightMargin: 6
                        anchors.top: exitButton.top
                        implicitWidth: 34
                        implicitHeight: 29
                        padding: 0
                        enabled: tile.hasFrame && !app.snapshotBusy
                        Accessible.name: app.t("Save snapshot")
                        ToolTip.text: app.t("Save snapshot") + "  (S)"
                        ToolTip.visible: hovered
                        ToolTip.delay: 450
                        onClicked: app.snapshot(tile.index)
                        contentItem: Item {
                            Rectangle {
                                anchors.centerIn: parent
                                width: 18; height: 13; radius: 3
                                color: "transparent"; border.color: ink
                                Rectangle { anchors.centerIn: parent; width: 7; height: 7; radius: 4; color: "transparent"; border.color: ink }
                                Rectangle { anchors.horizontalCenter: parent.horizontalCenter; y: -2; width: 8; height: 2; radius: 1; color: ink }
                            }
                        }
                    }

                    Action {
                        id: exitButton
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 10
                        text: solo < 0 ? "×" : app.t("Exit")
                        leftPadding: 9
                        rightPadding: 9
                        implicitHeight: 29
                        onClicked: solo < 0 ? remove(index) : fullscreen(index)
                    }

                    Action {
                        visible: tile.status !== "" && tile.status !== "Connecting…"
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: parent.height / 2 + 25
                        text: app.t("Retry")
                        onClicked: tile.refresh()
                    }

                }

            }

        }

        Rectangle {
            visible: connected && solo >= 0
            anchors.bottom: parent.bottom
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottomMargin: 20
            radius: 9
            color: "#cc101721"
            width: fullReview.width + (app.start ? 252 : 16)
            height: 50
            ReviewControls {
                id: fullReview
                anchors.centerIn: parent
            }
            Txt {
                visible: !!app.start
                anchors.centerIn: parent
                anchors.horizontalCenterOffset: -(fullReview.width / 2 + 63)
                font.family: "monospace"
                text: pausedAt ? Qt.formatDateTime(new Date(pausedAt), "HH:mm:ss.zzz") : time(position)
            }
            Action {
                visible: !!app.start
                anchors.centerIn: parent
                anchors.horizontalCenterOffset: fullReview.width / 2 + 63
                text: app.t("●  Live")
                onClicked: app.seek(0)
            }
        }

        Rectangle {
            id: inspector

            visible: connected && solo < 0 && drawer !== ""
            width: visible ? Math.min(364, Math.floor(app.width * 0.36)) : 0
            anchors.right: parent.right
            anchors.top: head.bottom
            anchors.bottom: footer.top
            color: panel
            clip: true

            RowLayout {
                id: inspectorHead

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 12
                height: 48

                Txt {
                    text: app.t(drawer)
                    font.pixelSize: 17
                    font.weight: Font.DemiBold
                    Layout.fillWidth: true
                }

                Action {
                    visible: drawer === "Downloads" && downloads.length > pending.length
                    flatStyle: true
                    text: app.t("Clear finished")
                    onClicked: downloads = pending.slice()
                }

                Action {
                    text: "×"
                    flatStyle: true
                    onClicked: drawer = ""
                }

            }

            ColumnLayout {
                visible: drawer === "Alerts"
                anchors.top: inspectorHead.bottom
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 10
                spacing: 8

                RowLayout {
                    Layout.fillWidth: true

                    Action {
                        text: onlyGrid ? app.t("In grid") : app.t("All cameras")
                        primary: onlyGrid
                        implicitHeight: 29
                        onClicked: onlyGrid = !onlyGrid
                    }

                    Caption {
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        text: app.calendarLocale.toString(new Date(day), "ddd, d MMM")
                    }

                    Action {
                        text: historyToken ? "…" : "↻"
                        implicitHeight: 29
                        enabled: !historyToken
                        onClicked: resetAlerts()
                        ToolTip.visible: hovered
                        ToolTip.text: app.t("Refresh this day")
                    }

                }

                Caption {
                    visible: !!historyError
                    Layout.fillWidth: true
                    color: alarm
                    wrapMode: Text.Wrap
                    text: app.message(historyError) + " " + (currentCoverage?.ranges ? app.t("Showing alarm recordings for cameras in the grid.") : app.t("Select a camera to search its alarm recordings."))
                }

                Action {
                    visible: !!historyError && !currentCoverage?.ranges
                    Layout.fillWidth: true
                    enabled: active >= 0 && !historyToken
                    text: app.t("Find next alarm recording")
                    onClicked: findAlarm()
                }

                ListView {
                    id: alertList

                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 6
                    model: alertRows

                    Caption {
                        anchors.centerIn: parent
                        visible: !alertRows.length
                        text: historyToken ? app.t("Checking recordings…") : onlyGrid ? app.t("No alerts for this view") : app.t("No alerts for this day")
                    }

                    ScrollBar.vertical: ScrollBar {
                    }

                    delegate: Rectangle {
                        id: alertCard

                        required property var modelData
                        readonly property var cam: cameras.find((c) => {
                            return c.id === modelData.id;
                        })
                        readonly property var photo: thumbnails[imageKey(modelData)]
                        readonly property bool previewLoaded: alertImage.status === Image.Ready
                        readonly property string description: ["Alarm recording", "Surveillance event"].includes(modelData.detail)
                                                              ? app.t(modelData.detail) : modelData.detail || ""

                        width: ListView.view.width - 6
                        height: 96
                        color: cardMouse.containsMouse ? "#273344" : "#1b2532"
                        radius: 8

                        Rectangle {
                            id: thumb

                            x: 8
                            y: 12
                            width: Math.min(116, parent.width * 0.35)
                            height: 72
                            color: "#0b1119"
                            radius: 5
                            clip: true

                            Image {
                                id: alertImage
                                anchors.fill: parent
                                fillMode: Image.PreserveAspectFit
                                cache: false
                                source: alertCard.photo ? "image://previews/" + alertCard.photo : ""
                            }

                            Caption {
                                anchors.centerIn: parent
                                text: alertCard.photo === undefined ? "…" : alertCard.photo ? "" : app.t("No preview")
                            }

                        }

                        Column {
                            x: thumb.width + 18
                            y: 9
                            width: parent.width - x - 9
                            spacing: 4

                            Caption {
                                text: time(modelData.start)
                                color: modelData.level === 2 ? "#ff8b89" : alarm
                                font.family: "monospace"
                            }

                            Txt {
                                width: parent.width
                                elide: Text.ElideRight
                                text: alertCard.cam ? alertCard.cam.name : ""
                                font.weight: Font.DemiBold
                            }

                            Caption {
                                width: parent.width
                                text: alertCard.description || app.t("Camera alarm")
                                wrapMode: Text.Wrap
                                maximumLineCount: 2
                                elide: Text.ElideRight
                            }

                        }

                        MouseArea {
                            id: cardMouse

                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: playAlert(modelData)
                            ToolTip.visible: containsMouse
                            ToolTip.delay: 800
                            ToolTip.text: (alertCard.description || app.t("Play camera alarm")).replace(/</g, "&lt;")
                        }

                        Action {
                            anchors.right: parent.right
                            anchors.rightMargin: 7
                            y: 4
                            implicitHeight: 24
                            leftPadding: 8
                            rightPadding: 8
                            text: app.t("Clip")
                            flatStyle: true
                            onClicked: markAlert(modelData)
                            ToolTip.visible: hovered
                            ToolTip.text: app.t("Select 10 seconds before and 20 seconds after this alert")
                        }

                    }

                }

                Action {
                    visible: historyMore && !historyError
                    Layout.fillWidth: true
                    enabled: !historyToken
                    text: historyToken ? app.t("Loading…") : app.t("Load older alerts")
                    onClicked: getAlerts(true)
                }

            }

            ListView {
                id: transfers

                anchors.top: inspectorHead.bottom
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 10
                clip: true
                spacing: 8
                visible: drawer === "Downloads"
                model: downloads.length

                Caption {
                    anchors.centerIn: parent
                    visible: !downloads.length
                    text: app.t("Drag a range on the timeline,\nthen choose Export MP4.")
                    horizontalAlignment: Text.AlignHCenter
                    lineHeight: 1.5
                }

                ScrollBar.vertical: ScrollBar {
                }

                delegate: Rectangle {
                    id: transfer

                    required property int index
                    readonly property var job: downloads[index] || {
                        "path": "",
                        "name": "",
                        "start": 0,
                        "end": 0,
                        "percent": 0,
                        "status": "",
                        "error": ""
                    }
                    readonly property string displayedStatus: statusLine.text
                    readonly property color tint: job.status === "Failed" ? alarm : job.status === "Cancelled" ? muted : accent

                    width: ListView.view.width - 6
                    height: details.implicitHeight + 24
                    color: "#1b2532"
                    radius: 9

                    ColumnLayout {
                        id: details

                        x: 12
                        y: 12
                        width: parent.width - 24
                        spacing: 6

                        Txt {
                            text: job.path.split("/").pop()
                            elide: Text.ElideMiddle
                            Layout.fillWidth: true
                            font.weight: Font.DemiBold
                            ToolTip.visible: fileHover.hovered
                            ToolTip.text: job.path.replace(/</g, "&lt;")

                            HoverHandler {
                                id: fileHover
                            }

                        }

                        Caption {
                            text: job.name + "  ·  " + app.calendarLocale.toString(new Date(job.start), "d MMM") + "  " + time(job.start) + " – " + time(job.end)
                            elide: Text.ElideRight
                            Layout.fillWidth: true
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 4
                            radius: 2
                            color: "#354558"

                            Rectangle {
                                color: tint
                                radius: 2
                                height: 4
                                width: parent.width * job.percent / 100
                            }

                        }

                        RowLayout {
                            Caption {
                                id: statusLine

                                Layout.fillWidth: true
                                color: tint
                                elide: Text.ElideRight
                                text: app.t(job.status) + (!job.done ? "  " + job.percent + "%" : "") + (job.bytes ? "  ·  " + (job.bytes / 1.04858e+06).toLocaleString(app.calendarLocale, "f", 1) + " MiB" : "")
                            }

                            Action {
                                implicitHeight: 28
                                enabled: job.status !== "Cancelling"
                                text: !job.done ? app.t("Cancel") : job.status === "Saved" ? app.t("Folder") : app.t("Retry")
                                onClicked: {
                                    if (!job.done)
                                        cancelDownload(job);
                                    else if (job.status === "Saved")
                                        backend.showFolder(job.path);
                                    else
                                        enqueue(job, job.path, job.start, job.end);
                                }
                            }

                        }

                        Caption {
                            visible: !!job.error
                            text: app.message(job.error)
                            color: alarm
                            wrapMode: Text.Wrap
                            Layout.fillWidth: true
                        }

                    }

                }

            }

        }

        Rectangle {
            id: footer

            visible: connected && solo < 0
            anchors.left: rail.right
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 172
            color: panel

            RowLayout {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 17
                y: 12
                spacing: 10

                RowLayout {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 0
                    spacing: 10
                    Action {
                        text: date(day) + "  ▴"
                        onClicked: dates.open()
                    }
                    Action {
                        text: app.t("●  Live")
                        primary: !start && day === midnight(now, 0)
                        onClicked: {
                            seek(0);
                            bar.resetView();
                        }
                    }
                    Caption {
                        text: markOut > markIn ? time(markIn) + " – " + time(markOut) : active >= 0 ? cameras[active].name : ""
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                    }
                }

                ReviewControls { id: review }

                RowLayout {
                    Layout.fillWidth: true
                    Layout.preferredWidth: 0
                    spacing: 10
                    Txt {
                        text: pausedAt ? Qt.formatDateTime(new Date(pausedAt), "HH:mm:ss.zzz") : time(position)
                        font.family: "monospace"
                        font.pixelSize: 17
                        Layout.fillWidth: true
                    }
                    Action {
                        text: app.t("Export MP4")
                        enabled: active >= 0 && markOut > markIn
                        onClicked: save.open()
                    }
                }
            }

            Canvas {
                id: bar

                property double viewStart: day
                property double span: nextDay - day

                function resetView() {
                    viewStart = day;
                    span = midnight(day, 1) - day;
                    requestPaint();
                }

                function xAt(t) {
                    return (t - viewStart) * width / span;
                }

                function at(x) {
                    return Math.floor(viewStart + span * Math.min(1, Math.max(0, x / width)));
                }

                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 20
                y: 54
                height: 83
                onPaint: {
                    let c = getContext("2d");
                    c.reset();
                    c.fillStyle = "#202b39";
                    c.fillRect(0, 30, width, 40);
                    let step = [1000, 5000, 10000, 30000, 60000, 300000, 600000, 1.8e+06, 3.6e+06, 7.2e+06, 1.44e+07].find((n) => {
                        return n * width / span >= 68;
                    }) || 1.44e+07;
                    c.font = "12px monospace";
                    for (let t = day + Math.floor((viewStart - day) / step) * step; t < viewStart + span; t += step / 4) {
                        let x = Math.round(xAt(t)), major = (t - day) % step === 0;
                        c.fillStyle = major ? "#415064" : "#2d3948";
                        c.fillRect(x, major ? 23 : 30, 1, major ? 47 : 10);
                        if (major) {
                            c.fillStyle = "#a5b6cb";
                            c.fillText(time(t).slice(0, step < 60000 ? 8 : 5), x + 3, 17);
                        }
                    }
                    if (currentCoverage?.id && !currentCoverage.ranges) {
                        let row = order.findIndex(i => cameras[i].id === currentCoverage.id);
                        if (row >= 0) {
                            c.fillStyle = accent;
                            c.fillRect(xAt(currentCoverage.stamp), 32 + row * 36 / order.length, 3, 36 / order.length);
                        }
                    }
                    for (let event of [false, true]) {
                        for (let e of timelineRows) {
                            let slot = order.findIndex((i) => {
                                return cameras[i].id === e.id;
                            });
                            if (slot < 0 || !!e.event !== event || e.end < viewStart || e.start > viewStart + span)
                                continue;

                            c.fillStyle = event ? alarm : order[slot] === active ? accent : "#348f86";
                            c.fillRect(xAt(e.start), 32 + slot * 36 / order.length, Math.max(3, xAt(e.end) - xAt(e.start)), Math.max(1, 36 / order.length - 1));
                        }
                    }
                    if (markOut > markIn) {
                        c.fillStyle = "#608dbbfc";
                        c.fillRect(xAt(markIn), 24, xAt(markOut) - xAt(markIn), 50);
                        c.fillStyle = "#b1d6ff";
                        for (let t of [markIn, markOut]) c.fillRect(xAt(t), 24, 2, 50)
                    }
                    if (now < viewStart + span) {
                        c.fillStyle = "rgba(6,13,22,.55)";
                        c.fillRect(Math.max(0, xAt(now)), 30, width, 40);
                    }
                }

                Connections {
                    function onOrderChanged() {
                        bar.requestPaint();
                    }

                    function onActiveChanged() {
                        bar.requestPaint();
                    }

                    function onMarkOutChanged() {
                        bar.requestPaint();
                    }

                    function onMarkInChanged() {
                        bar.requestPaint();
                    }

                    target: app
                }

                Repeater {
                    id: liveEdges
                    model: app.order
                    delegate: Rectangle {
                        required property int index
                        required property int modelData
                        readonly property double edge: app.liveEdge(currentCoverage, cameras[modelData]?.id)
                        readonly property var feed: tiles.itemAt(modelData)
                        visible: !app.start && edge > 0 && now >= edge && now - edge < 15000 &&
                                 !!feed?.watching && feed.hasFrame && !!feed.mode && !feed.status
                        x: Math.max(0, bar.xAt(edge))
                        width: Math.max(0, Math.min(bar.width, bar.xAt(now)) - x)
                        y: 32 + index * 36 / order.length
                        height: Math.max(1, 36 / order.length - 1)
                        color: modelData === active ? accent : "#348f86"
                        opacity: 0.55
                    }
                }

                Rectangle {
                    x: bar.xAt(position)
                    y: 22
                    width: 2
                    height: 55
                    color: ink
                    visible: x >= 0 && x <= bar.width
                }

                MouseArea {
                    id: track

                    property double origin
                    readonly property var camera: active >= 0 ? cameras[active] : null
                    readonly property double stamp: containsMouse && !pressed && camera ? Math.floor(bar.at(mouseX) / 1000) * 1000 : 0
                    property bool settled: false

                    function deferPreview() {
                        settled = false;
                        if (hoverRequest)
                            cancelPreview();
                        delay.stop();
                        if (stamp > 0 && stamp <= now && visible)
                            delay.restart();
                    }

                    onStampChanged: deferPreview()
                    onCameraChanged: deferPreview()
                    onExited: deferPreview()
                    onVisibleChanged: deferPreview()
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.CrossCursor
                    onPressed: (m) => {
                        origin = m.x;
                        markIn = 0;
                        markOut = 0;
                    }
                    onPositionChanged: (m) => {
                        // Motion within a single timestamp must also restart the timer.
                        deferPreview();
                        if (!pressed)
                            return ;

                        markIn = bar.at(Math.min(m.x, origin));
                        markOut = Math.min(now, bar.at(Math.max(m.x, origin)));
                    }
                    onReleased: (m) => {
                        if (Math.abs(origin - m.x) < 4) {
                            markIn = 0;
                            markOut = 0;
                            seek(bar.at(m.x));
                        }
                    }
                    onWheel: (w) => {
                        deferPreview();
                        let t = bar.at(w.x);
                        bar.span = Math.max(30000, Math.min(nextDay - day, bar.span * Math.pow(1.4, -w.angleDelta.y / 120)));
                        bar.viewStart = Math.max(day, Math.min(nextDay - bar.span, t - bar.span * w.x / width));
                        bar.requestPaint();
                    }
                    ToolTip.visible: containsMouse && !settled
                    ToolTip.text: time(bar.at(mouseX))

                    Timer {
                        id: delay

                        interval: 500
                        onTriggered: {
                            if (!track.visible || !track.containsMouse || track.pressed || !track.camera || track.stamp > now)
                                return;
                            track.settled = true;
                            loadVisiblePreview();
                        }
                    }

                }

            }

            RowLayout {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.margins: 20
                y: 136

                Caption {
                    text: app.t("●  Recording")
                    color: accent
                    visible: !!currentCoverage?.id || timelineRows.some((e) => {
                        return !e.event;
                    })
                }

                Caption {
                    text: app.t("●  Event")
                    color: alarm
                    visible: timelineRows.some((e) => {
                        return e.event;
                    })
                }

                Caption {
                    text: app.t("No interval index")
                    visible: !timelineRows.length && !currentCoverage?.id
                }

                Item {
                    Layout.fillWidth: true
                }

                Caption {
                    text: app.t("Hover to preview   ·   Drag to export   ·   J / L  ±10 s")
                    visible: footer.width > (app.language === "pl" ? 765 : 690)
                }

                Action {
                    text: app.t("Fit day")
                    flatStyle: true
                    implicitHeight: 26
                    onClicked: bar.resetView()
                }

            }

        }

        Rectangle {
            id: peek

            readonly property bool gap: track.settled && !!track.camera && recordingGap(track.camera.id, track.stamp)
            readonly property var photo: track.camera && track.stamp ? thumbnails[track.camera.id + "@" + track.stamp] : undefined

            visible: footer.visible && track.settled && track.stamp > 0
            x: Math.max(footer.x + 8, Math.min(footer.x + bar.x + track.mouseX - width / 2, app.width - width - 8))
            y: footer.y - height - 8
            width: 226
            height: 158
            color: "#101923"
            border.color: accent
            radius: 9

            Image {
                x: 6
                y: 6
                width: 214
                height: 120
                fillMode: Image.PreserveAspectFit
                cache: false
                id: timelineImage
                source: peek.photo ? "image://previews/" + peek.photo : ""
            }

            Caption {
                anchors.horizontalCenter: parent.horizontalCenter
                y: 56
                text: peek.photo ? "" : peek.gap ? app.t("No recording") : peek.photo === undefined ? app.t("Loading preview…") : app.t("No preview")
            }

            RowLayout {
                x: 10
                y: 130
                width: parent.width - 20

                Caption {
                    text: track.camera ? track.camera.name : ""
                    Layout.fillWidth: true
                    elide: Text.ElideRight
                }

                Caption {
                    text: time(track.stamp)
                    color: accent
                    font.family: "monospace"
                }

            }

        }

        Popup {
            id: dates

            property double month: monthStart(day)
            readonly property double today: midnight(now, 0)
            readonly property int firstColumn: (new Date(month).getDay() + 6) % 7
            readonly property double following: monthStart(month, 1)
            readonly property var summary: visible ? summarize() : ({})

            function monthStart(stamp, offset = 0) {
                let d = new Date(stamp);
                return new Date(d.getFullYear(), d.getMonth() + offset, 1).getTime();
            }

            // Join local recording intervals, alert history and QPlay results
            // once per update, rather than filtering all entries in every cell.
            function summarize(withCache = true) {
                let result = {};
                let ids = new Set(gridIds);
                for (let a = month; a < following && a <= today; a = midnight(a, 1))
                    result[a] = {recording: null, event: false};
                for (let e of withCache ? found : []) {
                    if (result[e.day]) {
                        result[e.day].recording = {id: e.id, stamp: e.stamp};
                        result[e.day].event = e.event;
                    }
                }
                for (let e of entries) {
                    if (!ids.has(e.id) || e.start >= following || e.end <= month)
                        continue;
                    if (e.event) {
                        let stamp = midnight(e.start, 0);
                        if (result[stamp])
                            result[stamp].event = true;
                        continue;
                    }
                    for (let a = Math.max(month, midnight(e.start, 0)); result[a] && a < e.end; a = midnight(a, 1)) {
                        let stamp = Math.max(a, e.start);
                        if (!result[a].recording || stamp < result[a].recording.stamp)
                            result[a].recording = {id: e.id, stamp: stamp};
                    }
                }
                return result;
            }

            function browse(target) {
                stopScan();
                month = target;
                scanIncomplete = false;
                if (gridIds.length)
                    scanDelay.restart();
            }

            function choose(a) {
                let hit = summary[a].recording;
                dates.close();
                day = a;
                seek(hit ? hit.stamp : a);
            }

            x: rail.width + 16
            y: Math.max(6, app.height - footer.height - height - 4)
            width: 346
            height: 378
            padding: 16
            focus: true
            onOpened: browse(monthStart(day))
            onAboutToHide: stopScan()

            Column {
                id: calendarBody
                anchors.fill: parent
                spacing: 8

                RowLayout {
                    width: parent.width
                    Action {
                        text: "‹"
                        Accessible.name: app.t("Previous month")
                        onClicked: dates.browse(dates.monthStart(dates.month, -1))
                    }
                    Txt {
                        text: app.calendarLocale.standaloneMonthName(new Date(dates.month).getMonth()) + " " + new Date(dates.month).getFullYear()
                        font.pixelSize: 16
                        font.weight: Font.DemiBold
                        horizontalAlignment: Text.AlignHCenter
                        Layout.fillWidth: true
                    }
                    Action {
                        text: "›"
                        Accessible.name: app.t("Next month")
                        enabled: dates.following <= dates.today
                        onClicked: dates.browse(dates.following)
                    }
                }

                Row {
                    width: parent.width
                    Repeater {
                        model: app.language === "pl" ? ["Pn", "Wt", "Śr", "Cz", "Pt", "So", "Nd"] : ["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"]
                        delegate: Caption {
                            required property string modelData
                            width: parent.width / 7
                            horizontalAlignment: Text.AlignHCenter
                            text: modelData
                        }
                    }
                }

                Grid {
                    columns: 7
                    width: parent.width
                    Repeater {
                        id: calendarCells
                        model: 42
                        delegate: Button {
                            id: cell
                            required property int index
                            readonly property double a: midnight(dates.month, index - dates.firstColumn)
                            readonly property var info: dates.summary[a]
                            readonly property bool recorded: !!info?.recording
                            readonly property bool events: recorded && info.event
                            width: parent.width / 7
                            height: 35
                            opacity: a < dates.month || a >= dates.following ? 0 : enabled ? 1 : 0.3
                            enabled: !!info && gridIds.length > 0
                            hoverEnabled: true
                            Accessible.name: date(a) + (events ? app.t(", recording and events") : recorded ? app.t(", recording") : "")
                            onClicked: dates.choose(a)
                            background: Item {
                                Rectangle {
                                    anchors.centerIn: parent
                                    width: 36
                                    height: 31
                                    radius: 9
                                    color: cell.hovered ? "#37495e" : cell.recorded ? "#19433f" : "transparent"
                                    border.width: cell.events || cell.a === day || cell.visualFocus ? 2 : 0
                                    border.color: cell.events ? alarm : ink
                                }
                            }
                            contentItem: Txt {
                                text: new Date(cell.a).getDate()
                                font.weight: cell.recorded ? Font.DemiBold : Font.Normal
                                horizontalAlignment: Text.AlignHCenter
                                color: cell.recorded ? accent : muted
                                Rectangle {
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    anchors.bottom: parent.bottom
                                    anchors.bottomMargin: -1
                                    width: 12
                                    height: 2
                                    radius: 1
                                    visible: cell.a === day
                                    color: ink
                                }
                            }
                        }
                    }
                }

                RowLayout {
                    width: parent.width
                    Caption { text: app.t("●  Recording"); color: accent }
                    Caption { text: app.t("◯  Events"); color: alarm; Layout.fillWidth: true }
                    Action {
                        text: app.t("Today")
                        implicitHeight: 26
                        onClicked: dates.browse(dates.monthStart(dates.today))
                    }
                }

                RowLayout {
                    width: parent.width
                    Caption {
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: !gridIds.length ? app.t("Add a camera to the grid") :
                              scanning ? app.t("Checking days…") + "  " + scanDone + " / " + scanTotal :
                              scanIncomplete || historyError ? app.t("Some data unavailable") : app.t("Cameras in grid") + "  ·  " + gridIds.length
                    }
                    Action {
                        implicitHeight: 27
                        text: scanning ? app.t("Stop") : app.t("Refresh")
                        enabled: gridIds.length > 0
                        onClicked: scanning ? stopScan() : scan(true)
                    }
                }
            }

            background: Rectangle {
                color: panel
                radius: 12
                border.color: line
            }
        }

        TextEdit {
            id: copyField

            visible: false
        }

        FileDialog {
            id: save

            title: active >= 0 ? app.t("Export %1").arg(cameras[active].name) : app.t("Export")
            fileMode: FileDialog.SaveFile
            nameFilters: [app.t("MP4 video (*.mp4)")]
            defaultSuffix: "mp4"
            onAccepted: {
                enqueue(cameras[active], backend.localPath(selectedFile), markIn, markOut);
            }
        }

        Rectangle {
            visible: dragging >= 0
            x: pointer.x + 10
            y: pointer.y + 10
            width: label.implicitWidth + 26
            height: 34
            radius: 6
            color: accent

            Txt {
                id: label

                anchors.centerIn: parent
                color: panel
                text: dragging >= 0 ? cameras[dragging].name : ""
            }

        }

        Rectangle {
            visible: !!notice
            anchors.horizontalCenter: parent.horizontalCenter
            y: peek.visible ? peek.y - height - 8 : app.height - 225
            width: message.implicitWidth + 28
            height: 40
            radius: 8
            color: line

            Txt {
                id: message

                anchors.centerIn: parent
                text: app.t(notice)
            }

        }

    }

    component CameraHealth: QtObject {
        property string stateName: "Unknown"
        property double connectingSince: 0
        property bool hadConnection: false
        property bool interrupted: false
        property var reported: []
        property var sampled: []
        property var player: []
        // These observations often describe the same outage. Never add
        // recorder events, polling transitions and client retries together.
        readonly property int count: Math.max(reported.length, sampled.length, player.length)
        readonly property bool unstable: count > 3
        readonly property bool inactive: stateName === "Inactive" || stateName === "Disabled" ||
            (stateName === "Connecting" && connectingSince > 0 && app.now - connectingSince >= 30000)
        readonly property bool warning: inactive || unstable || stateName === "Connecting"
        readonly property string label: inactive ? app.t(stateName === "Disabled" ? "Disabled" : "Inactive") :
            unstable ? app.t("Unstable · %1/h").arg(count) : app.t("Connecting…")
        readonly property color tint: inactive ? danger : alarm
        signal restored()
        Component.onCompleted: {
            hadConnection = stateName === "Connected";
            interrupted = stateName === "Inactive" || stateName === "Connecting" || stateName === "Disabled";
            if (stateName === "Connecting")
                connectingSince = Date.now();
        }

        function streamRecovered(t) {
            player = player.filter(v => v > t - 3600000).concat(t);
        }

        function update(next, events, t) {
            const cutoff = t - 3600000;
            const logs = new Map();
            for (const row of reported.concat(events)) {
                if (row.stamp > cutoff && row.stamp <= t)
                    logs.set(row.key, row);
            }
            reported = Array.from(logs.values());
            sampled = sampled.filter(v => v > cutoff);
            player = player.filter(v => v > cutoff);
            if (next === "Connecting" && !connectingSince)
                connectingSince = t;
            if (next !== "Connecting")
                connectingSince = 0;
            stateName = next;
            if (next === "Connected") {
                if (interrupted) {
                    if (hadConnection)
                        sampled = sampled.concat(t);
                    restored();
                }
                hadConnection = true;
                interrupted = false;
            } else if (next === "Inactive" || next === "Connecting") {
                interrupted = true;
            } else if (next === "Disabled") {
                hadConnection = false;
                interrupted = true;
            }
        }
    }

    component FrameButton: Action {
        required property int direction
        implicitWidth: 34
        padding: 0
        Accessible.name: direction < 0 ? app.t("Previous frame") : app.t("Next frame")
        ToolTip.visible: hovered
        ToolTip.text: Accessible.name + (direction < 0 ? "  (,)" : "  (.)")
        contentItem: Txt {
            text: parent.direction < 0 ? "‹" : "›"
            horizontalAlignment: Text.AlignHCenter
            font.pixelSize: 24
        }
        onClicked: app.stepFrame(direction)
    }

    component ReviewControls: Row {
        spacing: 4
        enabled: app.active >= 0
        FrameButton { direction: -1 }
        Action {
            implicitWidth: 44
            padding: 0
            primary: !!app.pausedAt
            Accessible.name: primary ? app.t("Resume") : app.t("Pause")
            ToolTip.visible: hovered
            ToolTip.text: Accessible.name
            onClicked: app.pause()
            contentItem: Canvas {
                property bool play: !!app.pausedAt
                onPlayChanged: requestPaint()
                onPaint: {
                    const c = getContext("2d");
                    c.reset();
                    c.translate(width / 2, height / 2);
                    if (play) {
                        c.fillStyle = "#072b28";
                        c.beginPath();
                        c.moveTo(-5, -8);
                        c.lineTo(8, 0);
                        c.lineTo(-5, 8);
                        c.closePath();
                        c.fill();
                    } else {
                        c.fillStyle = app.ink;
                        c.fillRect(-6, -7, 4, 14);
                        c.fillRect(2, -7, 4, 14);
                    }
                }
            }
        }
        FrameButton { direction: 1 }
    }

    component SettingsPanel: Popup {
        id: settingsPopup

        property int limit: 4
        property bool hardware: true
        property string selectedLanguage: "en"
        property string folder: ""
        readonly property bool dirty: folder !== app.snapshotDir || selectedLanguage !== app.language || limit !== app.parallelRequests || hardware !== app.hardwareAcceleration

        function apply() {
            let restart = hardware !== app.hardwareAcceleration;
            app.parallelRequests = limit;
            app.hardwareAcceleration = hardware;
            app.language = selectedLanguage;
            app.snapshotDir = folder;
            app.saveSettings();
            if (restart && app.connected && !app.pausedAt)
                app.revision++;
            close();
        }

        anchors.centerIn: parent
        width: 376
        height: 470
        padding: 18
        modal: true
        focus: true
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        onAboutToShow: {
            folder = app.snapshotDir;
            selectedLanguage = app.language;
            limit = app.parallelRequests;
            hardware = app.hardwareAcceleration;
        }
        Overlay.modal: Rectangle { color: "#99060a10" }
        background: Rectangle {
            color: panel
            radius: 14
            border.color: "#354052"
        }

        ColumnLayout {
            anchors.fill: parent
            spacing: 8

            Txt {
                text: app.t("Settings")
                font.pixelSize: 21
                font.weight: Font.DemiBold
            }

            TabBar {
                Layout.fillWidth: true
                implicitHeight: 34
                background: Rectangle {
                    color: "transparent"
                    Rectangle { width: parent.width; height: 1; anchors.bottom: parent.bottom; color: line }
                }
                TabButton {
                    width: 74
                    text: app.t("General")
                    contentItem: Txt {
                        text: app.t("General")
                        horizontalAlignment: Text.AlignHCenter
                        color: accent
                        font.weight: Font.DemiBold
                    }
                    background: Item {
                        Rectangle { width: parent.width; height: 2; anchors.bottom: parent.bottom; color: accent }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                Txt {
                    text: app.t("Language")
                    font.weight: Font.DemiBold
                    Layout.fillWidth: true
                }
                Action {
                    text: "English"
                    primary: settingsPopup.selectedLanguage === "en"
                    Accessible.checkable: true
                    Accessible.checked: primary
                    onClicked: settingsPopup.selectedLanguage = "en"
                }
                Action {
                    text: "Polski"
                    primary: settingsPopup.selectedLanguage === "pl"
                    Accessible.checkable: true
                    Accessible.checked: primary
                    onClicked: settingsPopup.selectedLanguage = "pl"
                }
            }

            RowLayout {
                Layout.fillWidth: true
                Txt {
                    text: app.t("Hardware acceleration")
                    font.weight: Font.DemiBold
                    Layout.fillWidth: true
                }
                Switch {
                    id: acceleration
                    Accessible.name: app.t("Hardware acceleration")
                    enabled: !app.softwareOnly
                    checked: enabled && settingsPopup.hardware
                    onToggled: settingsPopup.hardware = checked
                    padding: 0
                    implicitWidth: 42
                    implicitHeight: 30
                    indicator: Rectangle {
                        width: 42
                        height: 24
                        anchors.verticalCenter: parent.verticalCenter
                        radius: 12
                        color: acceleration.checked ? accent : "#45536a"
                        border.color: acceleration.visualFocus ? ink : "transparent"
                        Rectangle {
                            width: 18
                            height: 18
                            radius: 9
                            x: acceleration.checked ? 21 : 3
                            y: 3
                            color: acceleration.checked ? "#0c2725" : ink
                            Behavior on x { NumberAnimation { duration: 100 } }
                        }
                    }
                }
            }

            Caption {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: app.softwareOnly ? app.t("QVRPLAY_SOFTWARE forces CPU decoding for this session.") :
                      app.t("Use %1 for video decoding when available. Changing this restarts the visible streams.").arg(Qt.platform.os === "windows" ? "D3D11VA" : "VA-API")
            }

            Rectangle { Layout.fillWidth: true; height: 1; color: line }

            RowLayout {
                Layout.fillWidth: true
                Txt {
                    text: app.t("Parallel requests")
                    font.weight: Font.DemiBold
                    Layout.fillWidth: true
                }
                Action {
                    text: "−"
                    implicitWidth: 32
                    implicitHeight: 30
                    leftPadding: 0
                    rightPadding: 0
                    Accessible.name: app.t("Decrease parallel requests")
                    enabled: settingsPopup.limit > 1
                    onClicked: settingsPopup.limit--
                }
                Txt {
                    Layout.preferredWidth: 28
                    horizontalAlignment: Text.AlignHCenter
                    text: settingsPopup.limit
                }
                Action {
                    text: "+"
                    implicitWidth: 32
                    implicitHeight: 30
                    leftPadding: 0
                    rightPadding: 0
                    Accessible.name: app.t("Increase parallel requests")
                    enabled: settingsPopup.limit < 16
                    onClicked: settingsPopup.limit++
                }
            }
            Caption {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: app.t("Allow 1–16 simultaneous requests to the recorder. Default is 4. Try 2 if the recorder reports HTTP 503.")
            }
            FolderDialog {
                id: chooseFolder
                title: app.t("Choose snapshot folder")
                onAccepted: settingsPopup.folder = backend.localPath(selectedFolder)
            }
            RowLayout {
                Layout.fillWidth: true
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 2
                    Txt { text: app.t("Snapshot folder"); font.weight: Font.DemiBold }
                    Caption {
                        Layout.fillWidth: true
                        elide: Text.ElideMiddle
                        text: settingsPopup.folder || app.t("Ask on first snapshot")
                        ToolTip.visible: folderHover.hovered && truncated
                        ToolTip.text: text.replace(/</g, "&lt;")
                        HoverHandler { id: folderHover }
                    }
                }
                Action {
                    text: app.t("Choose…")
                    onClicked: {
                        if (settingsPopup.folder)
                            chooseFolder.currentFolder = backend.folderUrl(settingsPopup.folder);
                        chooseFolder.open();
                    }
                }
                Action {
                    text: "×"
                    visible: !!settingsPopup.folder
                    Accessible.name: app.t("Clear snapshot folder")
                    onClicked: settingsPopup.folder = ""
                }
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 4
                Item { Layout.fillWidth: true }
                Action {
                    text: app.t("Cancel")
                    flatStyle: true
                    onClicked: settingsPopup.close()
                }
                Action {
                    text: app.t("Apply")
                    primary: true
                    enabled: settingsPopup.dirty
                    onClicked: settingsPopup.apply()
                }
            }
        }
    }

    component Txt: Text {
        color: ink
        font.pixelSize: 14
        textFormat: Text.PlainText
        verticalAlignment: Text.AlignVCenter
    }

    component Caption: Txt {
        color: muted
        font.pixelSize: 12
        font.weight: Font.Medium
    }

    component Action: Button {
        id: ctrl

        property bool primary: false
        property bool flatStyle: false

        hoverEnabled: true
        implicitHeight: 34
        leftPadding: 13
        rightPadding: 13
        opacity: enabled ? 1 : 0.42

        contentItem: Txt {
            text: ctrl.text
            font.pixelSize: 13
            font.weight: Font.DemiBold
            color: ctrl.primary ? "#072b28" : ink
            horizontalAlignment: Text.AlignHCenter
        }

        background: Rectangle {
            radius: 7
            color: ctrl.primary ? (ctrl.hovered ? "#8af5d9" : accent) : ctrl.hovered ? "#314054" : ctrl.flatStyle ? "transparent" : "#222d3c"
            border.width: ctrl.activeFocus ? 1 : 0
            border.color: accent
        }

    }

    component Field: TextField {
        Layout.fillWidth: true
        implicitHeight: 40
        padding: 11
        color: ink
        placeholderTextColor: muted
        selectionColor: "#23796e"
        onAccepted: app.login()

        background: Rectangle {
            radius: 7
            color: "#101620"
            border.color: parent.activeFocus ? accent : line
        }

    }

    component Brand: Row {
        spacing: 10

        Rectangle {
            width: 30
            height: 30
            radius: 8
            color: accent

            Grid {
                anchors.centerIn: parent
                columns: 2
                spacing: 2

                Repeater {
                    model: 4

                    Rectangle {
                        width: 7
                        height: 7
                        radius: 1.5
                        color: index === 3 ? "#278e80" : "#0b292a"
                    }

                }

            }

        }

        Txt {
            text: "QVR Play"
            font.pixelSize: 19
            font.weight: Font.DemiBold
            height: 30
        }

    }

}
