import QtMultimedia
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import QvrPlay 1.0

ApplicationWindow {
    id: app

    property string buildVersion: ""
    property bool keepStreams: false
    property bool animations: true
    property bool showTimestamp: true
    property bool showBitrate: false
    property bool mcpEnabled: false
    property bool mcpControl: false
    property bool mcpFailed: false
    property bool cameraAudio: false
    property string liveQuality: "auto"
    property string themeName: "dark"
    property string accentName: "green"
    property var previewSettings: null
    readonly property bool light: (previewSettings?.themeChoice || themeName) === "light"
    // The pastel fill is paired with a darker shade for text on light surfaces.
    readonly property var accents: ({
        green:  {name: "Green",  fill: "#56e0c3", text: "#006f60"},
        blue:   {name: "Blue",   fill: "#88c4ff", text: "#165faf"},
        violet: {name: "Violet", fill: "#b7a3ff", text: "#6046b5"},
        pink:   {name: "Pink",   fill: "#ffa9d7", text: "#a53474"},
        red:    {name: "Red",    fill: "#ff9399", text: "#af253d"},
        lemon:  {name: "Lemon",  fill: "#f4e589", text: "#786000"}
    })
    readonly property var scheme: accents[previewSettings?.accentChoice || accentName] || accents.green
    readonly property color accent: scheme.fill
    readonly property color accentInk: light ? scheme.text : accent
    readonly property color accentContrast: "#101e29"
    readonly property color ink: light ? "#17283c" : "#edf2fa"
    readonly property color muted: light ? "#53677c" : "#96a6ba"
    readonly property color panel: light ? "#ffffff" : "#141b25"
    readonly property color surface: light ? "#f0f4f9" : "#1b2532"
    readonly property color field: light ? "#f5f8fc" : "#101620"
    readonly property color line: light ? "#d4dfeb" : "#293443"
    readonly property color buttonFill: light ? "#e9eff6" : "#222d3c"
    readonly property color hoveredFill: light ? "#dfe8f3" : "#314054"
    readonly property color selectedFill: Qt.tint(panel, Qt.alpha(accent, light ? 0.3 : 0.16))
    readonly property color danger: light ? "#b22536" : "#ff9390"
    readonly property color alarm: light ? "#a44a06" : "#ffa95a"
    readonly property color recording: light ? Qt.tint(accent, Qt.alpha(accentInk, 0.36)) : accent
    readonly property color otherRecording: Qt.tint(panel, Qt.alpha(recording, 0.62))
    property bool connected: false
    property bool busy: false
    property int loginSeconds: 0
    Timer {
        interval: 1000
        repeat: true
        running: app.busy
        onTriggered: app.loginSeconds++
    }
    property string failure: ""
    property var cameras: []
    property bool emptyLocal: false
    property var recentRecorders: []
    readonly property bool savedPassword: recentRecorders.some(r => r.host === host.text.trim() &&
        r.user === user.text && !!r.remembered && r.allow === allow.checked)
    function resetLoginOptions() {
        password.clear();
        sessionName.clear();
        savePassword.checked = false;
    }
    property int parallelRequests: 4
    property bool hardwareAcceleration: true
    property bool softwareOnly: false
    property string snapshotDir: ""
    property string yoloModel: ""
    property string yoloClasses: ""
    property int yoloConfidence: 40
    property bool yoloHardware: false
    property bool snapshotBusy: false
    property var snapshotTarget: null

    function saveSettings() {
        send({op: "settings", user: user.text, sessionName: connected ? sessionName.text.trim() : undefined, mcp: mcpEnabled, mcp_control: mcpControl, host: host.text.trim(), hardware: hardwareAcceleration,
              parallel: parallelRequests, language: language, snapshot_dir: snapshotDir,
              yolo_model: yoloModel, yolo_hardware: yoloHardware, yolo_confidence: yoloConfidence, yolo_classes: yoloClasses,
              theme: themeName, accent: accentName, keep_streams: keepStreams,
              animations: animations, show_timestamp: showTimestamp, show_bitrate: showBitrate, audio: cameraAudio, live_quality: liveQuality});
    }

    // Both settings windows share a single download. A completed file only
    // changes the draft while the user is still in the model library.
    QtObject {
        id: modelStore
        property var catalog: []
        property var installed: []
        property bool uv: false
        property string family: "yolo11"
        property string variant: "s"
        property int size: 640
        property int job: 0
        property int percent: 0
        property string phase: ""
        property string error: ""
        readonly property string name: family + variant
        readonly property string file: name + "-" + size + ".onnx"
        readonly property var selected: catalog.find(m => m.name === name)
        readonly property bool cached: installed.includes(file)
        readonly property bool needsUv: size !== 640 && !cached && !uv
        readonly property string megabytes: selected ? ((size === 640 ? selected.onnx : selected.pt) / 1000000).toFixed(1) + " MB" : ""
        onFileChanged: error = ""

        function fetch() {
            if (job || !selected || needsUv)
                return;
            error = "";
            percent = 0;
            phase = cached ? "Verifying model" : "Downloading";
            job = ++app.serial;
            app.send({op: "modelFetch", token: job, name: name, size: size});
        }
        function cancel() {
            phase = "Cancelling";
            app.send({op: "modelCancel", token: job});
        }
        function finish(e) {
            if (e.token !== job)
                return;
            job = 0;
            phase = "";
            error = e.error || "";
            if (error)
                app.notify(error, true, "YOLO");
            if (!e.path)
                return;
            if (!cached)
                installed = installed.concat(file);
            if (app.previewSettings?.libraryOpen) {
                app.previewSettings.modelFile = e.path;
                app.previewSettings.libraryOpen = false;
            }
            if (app.connected && !app.previewSettings)
                app.toast("Model ready in Settings → YOLO", false, "YOLO");
            else
                app.notify("Model ready in Settings → YOLO", false, "YOLO");
        }
    }

    // Keep at most one sample in flight across the wall. A slow model reduces
    // the sampling rate instead of building a queue of old video frames.
    Timer {
        id: detector
        property var feeds: []
        property int cursor: 0
        property int job: 0
        property var target: null
        interval: 80
        repeat: true
        running: app.connected && feeds.length > 0
        property string provider: ""
        property int latency: 0
        readonly property string status: provider === "warming" ? app.t("CPU · Preparing AMD MIGraphX…") :
            provider === "fallback" ? app.t("CPU · GPU unavailable") :
            provider === "MIGraphX" ? "AMD MIGraphX" : "CPU"
        onRunningChanged: if (!running) {
            provider = "";
            backend.releaseDetector();
        }

        function toggle(i) {
            feeds = feeds.includes(i) ? feeds.filter(v => v !== i) : feeds.concat(i);
        }

        function finish(e) {
            if (job !== e.job)
                return;
            const tile = target;
            job = 0;
            target = null;
            if (!tile || tile.sampleJob !== e.job || !tile.canDetect)
                return;
            if (e.error) {
                if (e.frameError)
                    toggle(tile.index);
                else
                    feeds = [];
                app.toast(e.error, true, "YOLO", tile.modelData.name);
                return;
            }
            provider = e.provider;
            latency = e.ms;
            if (tile.fresh(tile.sampleStamp)) {
                tile.boxes = e.boxes;
                tile.boxStamp = tile.sampleStamp;
            }
        }

        onTriggered: {
            for (const i of feeds) {
                const tile = tiles.itemAt(i);
                if (tile?.boxes.length && !tile.fresh(tile.boxStamp))
                    tile.boxes = [];
            }
            if (job)
                return;
            const now = Date.now();
            for (let n = 0; n < feeds.length; ++n) {
                const tile = tiles.itemAt(feeds[cursor++ % feeds.length]);
                if (!tile?.canDetect || now < tile.nextSample)
                    continue;
                const stamp = backend.frameTime(tile.token);
                if (stamp === tile.sampleStamp && (stamp > 0 || app.pausedAt))
                    continue;
                const id = ++app.serial;
                if (backend.detect(tile.token, id, app.yoloModel, app.yoloClasses, app.yoloConfidence, app.yoloHardware)) {
                    target = tile;
                    job = tile.sampleJob = id;
                    tile.nextSample = now + 450;
                    tile.sampleStamp = stamp;
                    return;
                }
            }
        }
    }

    onOrderChanged: {
        if (detector.feeds.length)
            detector.feeds = detector.feeds.filter(i => order.includes(i));
    }

    function snapshot(i, clipboard = false) {
        const tile = tiles.itemAt(i);
        if (snapshotBusy || !tile?.watching)
            return;
        tile.snapshotResult = 0;
        if (!tile.hasFrame || !backend.capture(tile.token, i + 1, tile.marks)) {
            tile.snapshotFeedback(false);
            toast("No frame to save", true, "Snapshot");
            return;
        }
        if (clipboard) {
            const copied = backend.copySnapshot();
            tile.snapshotFeedback(copied);
            toast(copied ? "Snapshot copied to clipboard" : "Cannot copy snapshot to clipboard", !copied, "Snapshot");
            return;
        }
        snapshotTarget = tile;
        snapshotBusy = true;
        if (snapshotDir)
            backend.saveSnapshot(snapshotDir);
        else
            firstSnapshot.open(app, DesktopPicker.Folder, app.t("Choose snapshot folder"));
    }

    DesktopPicker {
        id: firstSnapshot
        onSelected: path => {
            snapshotDir = path;
            saveSettings();
            backend.saveSnapshot(snapshotDir);
        }
        onCanceled: {
            backend.discardSnapshot();
            snapshotTarget = null;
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
        if (app.t(source) !== source)
            return app.t(source);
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
    property bool hideSoloTimeline: false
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
    property var bookmarks: []
    property bool bookmarksReady: false
    readonly property color flagColor: light ? "#3445c8" : "#b9b1ff"

    function editBookmark(mark, remove = false) {
        if (mark.stamp > Date.now()) {
            toast("Choose a time in the past");
            return;
        }
        send({op: "bookmark", id: mark.id, stamp: mark.stamp, remove: remove});
    }

    function playBookmark(mark) {
        const i = cameras.findIndex(cam => cam.id === mark.id);
        if (i < 0)
            return;
        bookmarkPopup.close();
        select(i);
        day = midnight(mark.stamp, 0);
        if (bar.xAt(mark.stamp) < 0 || bar.xAt(mark.stamp) > bar.width)
            bar.resetView();
        seek(mark.stamp);
    }

    property var indexEntries: []
    property var historyRows: []
    readonly property var entries: indexEntries.concat(historyRows)
    property bool onlyGrid: false
    property bool motionOnly: true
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
    // Wall-clock alarms are session state. Browsing another date must not
    // erase them or feed today's log entries into the historical drawer.
    readonly property color liveRed: light ? "#cf1830" : "#ff4056"
    readonly property color replayOrange: "#ff9d32"
    property double signedInAt: 0
    property int livePollToken: 0
    property var lastAlarm: ({})
    property int motionToken: 0
    property var motionWindow: null
    property var returnPoint: null

    function noteLiveMotion(rows, at) {
        const next = Object.assign({}, lastAlarm);
        let changed = false;
        for (const row of rows) {
            if (!row.id || !row.motion || row.start < Math.max(signedInAt, at - 20000) ||
                row.start > at || row.start <= (next[row.id]?.stamp || 0))
                continue;
            next[row.id] = {stamp: row.start, until: at + 6000};
            changed = true;
        }
        if (changed)
            lastAlarm = next;
    }

    function pollLiveMotion() {
        if (!historyError && day === midnight(Date.now(), 0) && !historyToken) {
            getAlerts(false, true);
            return;
        }
        if (livePollToken || !order.length)
            return;
        const end = Date.now();
        livePollToken = ++serial;
        send({op: "motion", token: livePollToken, begin: end - 20000, end: end});
    }

    // Only fetch extra metadata if the paged drawer doesn't cover this
    // part of the day. Share a bounded window across the whole grid.
    readonly property double oldestLog: historyRows.reduce((t, e) => Math.min(t, e.start), historyEnd)
    function loadPlaybackMotion() {
        if (motionToken || historyToken || !historyMore || historyError || !start || !order.length)
            return;
        const tile = tiles.itemAt(active);
        const stamp = pausedAt || (tile?.hasFrame && !tile.liveSession ? tile.frameStamp : 0) || position;
        if (stamp >= oldestLog + 5000)
            return;
        if (motionWindow && stamp >= motionWindow.begin + 5000 && stamp <= motionWindow.end) {
            // Refresh near the boundary, except while paused or at the live edge.
            if (pausedAt || stamp < motionWindow.end - 5000 || motionWindow.end > Date.now() - 10000)
                return;
        }
        motionToken = ++serial;
        send({op: "motion", token: motionToken, begin: stamp - 15000,
              end: Math.min(Date.now(), stamp + 90000)});
    }

    function readMotion(e) {
        if (!connected)
            return;
        if (e.token === livePollToken) {
            livePollToken = 0;
            if (!e.error)
                noteLiveMotion(e.entries, Date.now());
        } else if (e.token === motionToken) {
            motionToken = 0;
            motionDelay.interval = e.error ? 10000 : 1000;
            if (!e.error)
                motionWindow = e;
        }
    }

    Timer {
        id: motionDelay
        interval: 1000
        repeat: true
        running: connected && !!start && historyMore && !historyError && order.length > 0
        onTriggered: loadPlaybackMotion()
    }

    // Merge overlapping log markers and recording ranges once per metadata
    // update. Per-frame checks only search the current camera's intervals.
    function intervals(rows) {
        const byCamera = new Map();
        for (const row of rows) {
            if (!row.event || row.motion === false || !row.id || !(row.end > row.start))
                continue;
            if (!byCamera.has(row.id))
                byCamera.set(row.id, []);
            byCamera.get(row.id).push({start: row.start, end: row.end});
        }
        for (const list of byCamera.values()) {
            list.sort((a, b) => a.start - b.start);
            let prev = null;
            let count = 0;
            for (const row of list) {
                if (prev && prev.end >= row.start)
                    prev.end = Math.max(prev.end, row.end);
                else
                    list[count++] = prev = row;
            }
            list.length = count;
        }
        return byCamera;
    }
    function inInterval(list, stamp) {
        if (!list || !stamp)
            return false;
        let lo = 0, hi = list.length;
        while (lo < hi) {
            const mid = (lo + hi) >> 1;
            if (list[mid].start <= stamp)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo > 0 && stamp < list[lo - 1].end;
    }
    readonly property var playbackAlarms: start ? intervals(timelineRows.concat(motionWindow?.entries || [])) : new Map()
    readonly property var indexedLive: {
        const cutoff = Date.now() - 6000;
        return intervals(indexEntries.filter(e => e.event && e.start >= cutoff).map(e => ({
            event: true, id: e.id, start: e.start, end: e.start + 6000, motion: e.motion
        })));
    }
    // When log access is denied, use the recorder's alarm intervals directly.
    readonly property var recordedAlarms: historyError && currentCoverage?.ranges ?
        currentCoverage.ranges.filter(r => r.event).map(r => Object.assign({}, r, {
            detail: "Alarm recording", key: "alarm:" + r.id + ":" + r.start
        })) : []
    readonly property var alertRows: entries.concat(recordedAlarms).filter((e) => {
        if (motionOnly && e.motion === false)
            return false;
        if (!e.event || e.start < day || e.start >= nextDay)
            return false;
        if (!cameras.length)
            return e.id === null;
        return cameras.some((cam, i) => {
            return cam.id === e.id && (!onlyGrid || order.includes(i));
        });
    }).sort((a, b) => {
        return b.start - a.start;
    })
    readonly property var timelineOrder: solo >= 0 ? [solo] : order
    readonly property var gridIds: timelineOrder.map(i => cameras[i].id).sort()
    readonly property string gridKey: gridIds.join(",")
    property var checkedDays: []
    readonly property var found: checkedDays.filter(e => !!e.id)
    readonly property var currentCoverage: checkedDays.find(e => e.day === day)
    readonly property var timelineRows: entries.concat(currentCoverage?.ranges || [])
    readonly property var visibleRows: solo < 0 ? timelineRows : timelineRows.filter(r => r.id === cameras[solo]?.id)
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
        if (healthToken || !connected || !cameras.length)
            return;
        const end = Date.now();
        const request = {op: "health", initial: initial, token: ++serial};
        healthToken = request.token;
        if (!historyError && !historyToken && end - healthUntil >= 60000) {
            request.begin = Math.max(end - 3600000, healthUntil - 30000);
            request.end = end;
        }
        send(request);
    }

    Timer {
        running: connected && cameras.length > 0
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
        if (motionToken)
            send({op: "stop", token: motionToken});
        motionToken = 0;
        motionWindow = null;
        motionDelay.interval = 1000;
        getAlerts(false);
    }

    function getAlerts(more, refresh = false) {
        if (!connected || historyToken || emptyLocal || (!cameras.length && drawer !== "Alerts"))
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
                toast(e.error, true, "Alerts");
            else {
                historyError = e.error;
                notify(e.error, true, "Alerts");
            }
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
            // Only backfill connection history once the first log request succeeds.
            if (!healthUntil && cameras.length)
                pollHealth(true);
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
        if (e.type === "alerts" && day === midnight(Date.now(), 0))
            noteLiveMotion(fresh, Date.now());
        if (historyRefresh && e.type === "alerts" && fresh.length) {
            // If a whole page arrived between polls, start a new page window
            // so "Load older" can reach the intervening records.
            if (e.more && fresh.length === e.entries.length) {
                getAlerts(false);
                return ;
            }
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

        if (!cameras.length || !alertList.visible || alertList.moving)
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
        toast(e.error || (e.status === "Saved" ? "MP4 saved" : e.status), e.status === "Failed", "Export", d.name);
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

    // All transient messages and inline failures go through one history. Only
    // the local UI gets the camera name, never the persistent journal.
    property var notifications: []
    property string notificationPath: ""
    property bool unread: false
    property bool readingNotifications: false
    property bool noticeError: false

    function remember(row) {
        const rows = notifications.slice();
        const previous = rows.findIndex(r => r.text === row.text && r.area === row.area &&
            (r.camera || "") === (row.camera || "") && r.error === row.error &&
            Math.abs(Date.parse(row.at) - Date.parse(r.at)) < 60000);
        row.count = previous < 0 ? 1 : rows.splice(previous, 1)[0].count + 1;
        rows.unshift(row);
        notifications = rows.slice(0, 200);
    }

    function notify(text, error = false, area = "", camera = "", persist = true) {
        if (!text)
            return;
        const at = new Date().toISOString();
        remember({at, text, error, area, camera});
        if (!readingNotifications)
            unread = true;
        if (persist)
            send({op: "notification", at, text, error, area});
    }

    function toast(text, error = false, area = "", camera = "") {
        notify(text, error, area, camera);
        notice = camera && text === "Camera GUID copied" ? app.t("Copied GUID for %1").arg(camera) : text;
        noticeError = error;
        dismiss.restart();
    }

    function chooseRecorder(row) {
        recentMenu.close();
        failure = "";
        password.clear();
        host.text = row.host;
        user.text = row.user;
        sessionName.text = row.name || "";
        allow.checked = row.allow ?? true;
        savePassword.checked = !!row.remembered;
        parallelRequests = Math.max(1, Math.min(16, row.parallel || 4));
        password.forceActiveFocus();
    }

    function setRecents(rows, forgot, forgotUser) {
        recentRecorders = rows;
        if (forgot && host.text === forgot && (!forgotUser || user.text === forgotUser)) {
            resetLoginOptions();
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
        if (busy || !host.text.trim() || !user.text || (!password.text && !savedPassword))
            return ;

        loginSeconds = 0;
        busy = true;
        failure = "";
        send({
            "op": "login",
            "host": host.text.trim(),
            "user": user.text,
            "password": password.text,
            "remember": savePassword.checked,
            "sessionName": sessionName.text.trim(),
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
        if (solo === i)
            fullscreen(i);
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
            wall.expandingIndex = i;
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
                    toast(e.error || "No adjacent frame available", true, "Playback", tile.modelData.name);
                } else {
                    if (e.error)
                        notify(e.error, true, "Playback", tile.modelData.name);
                    tile.blankReplay(e.error || "No adjacent frame available");
                }
                return;
            }
            tile.replayBlank = false;
            tile.mode = "Paused";
            tile.status = "";
            tile.updateStats();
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

    ApplicationWindow {
        id: stillWindow
        property var sourceTile: null
        transientParent: app
        title: app.t("Snapshot") + " · " + (sourceTile?.modelData.name || "")
        color: app.panel
        font: app.font
        width: 900
        height: 565
        minimumWidth: 620
        minimumHeight: 340

        function present(tile) {
            if (!still.freeze(tile.frameSink))
                return false;
            sourceTile = tile;
            show();
            raise();
            return true;
        }

        onVisibleChanged: if (!visible) {
            sourceTile = null;
            still.freeze(null);
        }
        Shortcut { sequence: "Escape"; onActivated: stillWindow.hide() }
        Shortcut { sequence: "Space"; onActivated: app.pause(); autoRepeat: false }
        Shortcut { sequence: "S"; onActivated: app.snapshot(stillWindow.sourceTile.index); autoRepeat: false }
        Shortcut { sequence: "Ctrl+C"; onActivated: app.snapshot(stillWindow.sourceTile.index, true) }
        Rectangle {
            anchors.fill: parent
            anchors.bottomMargin: 56
            color: "black"
            FrameMarks {
                id: still
                anchors.fill: parent
                marks: stillWindow.sourceTile?.marks ?? []
            }
        }
        RowLayout {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.margins: 11
            spacing: 8
            Txt {
                Layout.fillWidth: true
                elide: Text.ElideRight
                text: stillWindow.sourceTile ? Qt.formatDateTime(new Date(backend.frameTime(stillWindow.sourceTile.token)), "yyyy-MM-dd HH:mm:ss.zzz") : ""
            }
            Action {
                text: app.t("Copy")
                enabled: !app.snapshotBusy
                onClicked: app.snapshot(stillWindow.sourceTile.index, true)
            }
            Action {
                text: app.t("Save snapshot")
                enabled: !app.snapshotBusy
                onClicked: app.snapshot(stillWindow.sourceTile.index)
            }
            Action { text: app.t("Resume all"); primary: true; onClicked: app.pause() }
        }
    }

    property var agentView: null

    function showForAgent(e) {
        agentView = null;
        const camera = cameras.findIndex(c => c.id === e.id);
        const tile = tiles.itemAt(camera);
        if (!tile) {
            if (e.wait)
                send({op: "mcpFrame", request: e.request, result: {code: "CAMERA_UNAVAILABLE", error: "Camera unavailable"}});
            return;
        }
        const expand = e.fullscreen ?? (e.keep && solo >= 0);
        if (solo >= 0 && !expand)
            fullscreen(solo);
        select(camera);
        if (expand && solo < 0)
            fullscreen(camera);
        else if (expand && solo !== camera) {
            wall.expandingIndex = camera;
            solo = camera;
        }
        const resumeStamp = e.keep && e.paused === false && pausedAt ? backend.frameTime(tile.token) : 0;
        if (!e.keep) {
            day = midnight(e.stamp || Date.now(), 0);
            seek(e.stamp);
            if (e.paused && e.stamp)
                holdSeek(e.stamp);
            bar.resetView();
        } else if (e.paused === false && pausedAt) {
            pause(); // Resume from the held frame.
        }
        tile.zoom = e.zoom ?? tile.zoom;
        // The tile clamps the crop once its first frame and layout are ready.
        tile.focusPoint = Qt.point(e.x ?? tile.focusPoint.x, e.y ?? tile.focusPoint.y);
        if (e.window === false)
            stillWindow.hide();
        if (e.wait || (e.paused && !pausedAt) || e.marks || e.window) {
            agentView = {request: e.request, epoch: e.epoch, wait: e.wait, requested: e.stamp || null,
                         marks: e.marks, window: e.window,
                         camera: camera, solo: solo, revision: revision, pause: e.paused ?? !!pausedAt,
                         resumeStamp: resumeStamp, held: pausedAt, until: backend.elapsed() + 14500};
            checkAgentView(false);
        }
    }

    function finishAgentView(result) {
        if (agentView.wait)
            send({op: "mcpFrame", request: agentView.request, result: result});
        agentView = null;
    }

    function frameTimeout(view) {
        if (view.received)
            return {code: "PRESENTATION_TIMEOUT", actual_frame_time: view.received,
                    error: "Frame received but display was not confirmed. Restore the viewer window and retry."};
        return {code: "FRAME_TIMEOUT", error: "No new frame arrived. Check camera health and recording coverage."};
    }

    function checkAgentView(presented) {
        const view = agentView;
        if (!view)
            return;
        if (!connected || !mcpEnabled || !mcpControl || !backend.mcpCurrent(view.epoch)) {
            agentView = null;
            return;
        }
        const tile = tiles.itemAt(view.camera);
        if (!tile?.watching || active !== view.camera || solo !== view.solo ||
                revision !== view.revision || pausedAt !== view.held)
            return finishAgentView({code: "VIEW_CHANGED", error: "Viewer selection or playback changed"});
        if (backend.elapsed() >= view.until)
            return finishAgentView(frameTimeout(view));
        // An earlier stream may still occupy the sink during the restart debounce.
        if (tile.loadingView)
            return;
        if (tile.replayBlank || tile.status)
            return finishAgentView({code: "FRAME_UNAVAILABLE", error: "No frame available for this camera and time"});
        const stamp = tile.hasFrame ? backend.frameTime(tile.token) : 0;
        // Seamless resume keeps the previous picture until the new decoder delivers.
        if (stamp <= 0 || stamp === view.resumeStamp)
            return;
        view.received = stamp;
        if (!view.token) {
            if (view.pause && !pausedAt) {
                pause();
                view.held = pausedAt;
            }
            if (!view.applied) {
                if (view.marks)
                    tile.marks = view.marks;
                if (view.window && !stillWindow.present(tile))
                    return finishAgentView({code: "SNAPSHOT_WINDOW_FAILED", error: "Could not open snapshot window"});
                view.applied = true;
            }
            if (!view.wait)
                return finishAgentView({});
            if (wall.expansion !== (solo >= 0 ? 1 : 0))
                return;
            view.token = tile.token;
            view.frame = stamp;
            backend.confirmView(view.request, view.window ? stillWindow : app);
        } else if (presented) {
            if (view.token !== tile.token || view.pause !== !!pausedAt || (pausedAt && stamp !== view.frame))
                return finishAgentView({code: "VIEW_CHANGED", error: "Playback changed before presentation"});
            finishAgentView({displayed: true, requested_time: view.requested, actual_frame_time: view.frame,
                             paused: !!pausedAt, fullscreen: solo >= 0, zoom: tile.zoom,
                             snapshot_window: stillWindow.sourceTile === tile, annotation_count: tile.marks.length,
                             center_x: tile.centerX, center_y: tile.centerY});
        }
    }

    Timer {
        running: !!agentView
        interval: 30
        repeat: true
        onTriggered: checkAgentView(false)
    }

    function inspectLive(index) {
        if (!start || !order.includes(index))
            return;
        const current = tiles.itemAt(active);
        const shown = current?.hasFrame && !current.liveSession ? backend.frameTime(current.token) : 0;
        const stamp = pausedAt || (shown >= day && shown < nextDay ? shown : Math.min(position, nextDay - 1));
        returnPoint = {stamp: stamp, paused: !!pausedAt, active: active,
                       viewStart: bar.viewStart, span: bar.span, markIn: markIn, markOut: markOut};
        active = index;
        seek(0);
        markIn = markOut = 0;
        bar.resetView();
    }

    function returnToPlayback() {
        const saved = returnPoint;
        if (!saved)
            return;
        returnPoint = null;
        if (solo < 0 && order.includes(saved.active))
            active = saved.active;
        day = midnight(saved.stamp, 0);
        seek(saved.stamp);
        bar.viewStart = saved.viewStart;
        bar.span = saved.span;
        markIn = saved.markIn;
        markOut = saved.markOut;
        bar.requestPaint();
        if (saved.paused)
            holdSeek(saved.stamp);
    }

    // Called immediately after seek(). Detach the old sinks so the revision
    // timer requests a still on every visible camera, without starting playback.
    function holdSeek(stamp) {
        pausedAt = stamp;
        for (const i of order) {
            const tile = tiles.itemAt(i);
            if (tile?.watching) {
                tile.stop();
                tile.liveSession = false;
                tile.mode = "";
                tile.status = "Connecting…";
            }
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
        if (t && !seamless)
            returnPoint = null;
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
    color: light ? "#e1e9f2" : "#0c1016"
    font.family: "Inter"
    font.pixelSize: 14
    onGridKeyChanged: {
        if (!order.length)
            returnPoint = null;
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
        if (drawer === "Alerts" && !cameras.length && !historyEnd)
            getAlerts(false);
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
        running: connected && ((drawer === "Alerts" && solo < 0) || track.settled)
        repeat: true
        onTriggered: loadVisiblePreview()
    }

    Timer {
        interval: 10000
        running: connected && (cameras.length > 0 || drawer === "Alerts") &&
                 (!historyError || (order.length > 0 && historyError !== "Surveillance logs are unavailable for this account.")) &&
                 host.text !== "demo.invalid"
        repeat: true
        onTriggered: pollLiveMotion()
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
        function onViewPresented(request) {
            if (agentView?.request === request)
                checkAgentView(true);
        }
        function onSnapshotSaved(saved) {
            snapshotTarget?.snapshotFeedback(saved);
            snapshotTarget = null;
            snapshotBusy = false;
            toast(saved ? "Snapshot saved" : "Cannot save snapshot. Check the folder in Settings.", !saved, "Snapshot");
        }
        function onEventReady(data) {
            let e = JSON.parse(data);
            switch (e.type) {
            case "mcpFailed":
                mcpFailed = true;
                toast("MCP could not start. Check for another viewer.", true, "Settings");
                break;
            case "mcpShow":
                if (connected && mcpEnabled && mcpControl && backend.mcpCurrent(e.epoch))
                    showForAgent(e);
                break;
            case "resources":
                resourceButton.sample = e;
                break;
            case "settings":
                buildVersion = e.version;
                snapshotDir = e.general.snapshot_dir;
                yoloModel = e.general.yolo_model;
                yoloHardware = Qt.platform.os === "linux" && e.general.yolo_hardware;
                yoloClasses = e.general.yolo_classes;
                yoloConfidence = e.general.yolo_confidence;
                translations = e.translations;
                language = e.general.language;
                hardwareAcceleration = e.general.hardware;
                keepStreams = e.general.keep_streams;
                animations = e.general.animations;
                showTimestamp = e.general.show_timestamp;
                showBitrate = e.general.show_bitrate;
                mcpEnabled = e.general.mcp;
                mcpControl = e.general.mcp_control;
                cameraAudio = e.general.audio;
                liveQuality = e.general.live_quality;
                themeName = e.general.theme;
                accentName = e.general.accent;
                parallelRequests = e.general.parallel;
                softwareOnly = e.softwareOnly;
                break;
            case "notificationHistory":
                notificationPath = e.path;
                for (const row of e.rows)
                    remember(row);
                break;
            case "sessionSaveError":
                notify("Could not save session. Check the name and password store.", true, "Login");
                break;
            case "recentError":
                notify("Could not update recent recorders.", true, "Login");
                break;
            case "notificationLogError":
                notify("Could not save the notification log.", true, "", "", false);
                break;
            case "modelList":
                modelStore.catalog = e.catalog;
                modelStore.installed = e.installed;
                modelStore.uv = e.uv;
                break;
            case "modelProgress":
                if (e.token === modelStore.job && modelStore.phase !== "Cancelling") {
                    modelStore.phase = e.phase;
                    modelStore.percent = e.percent;
                }
                break;
            case "modelDone":
                modelStore.finish(e);
                break;
            case "detections":
                detector.finish(e);
                break;
            case "settingsError":
                if (connected)
                    toast("Settings applied, but could not be saved.", true, "Settings");
                else {
                    failure = "Settings applied, but could not be saved.";
                    notify(failure, true, "Settings");
                }
                break;
            case "recent":
                setRecents(e.rows, e.forgot, e.forgotUser);
                break;
            case "demo":
                host.text = "demo.invalid";
                user.text = "Demo";
                password.text = "demo";
                login();
                break;
            case "bookmarks":
                if (connected) {
                    bookmarks = e.rows;
                    bookmarksReady = true;
                }
                break;
            case "bookmarkError":
                toast("Could not read or save bookmarks", true, "Playback");
                break;
            case "loginCancelled":
                busy = false;
                password.forceActiveFocus();
                break;
            case "connected":
                busy = false;
                cameras = e.cams;
                emptyLocal = e.emptyLocal;
                if (emptyLocal)
                    notify("Check the local camera list and reconnect.", true, "Login");
                signedInAt = Date.now();
                sessionToken = ++serial;
                timelineUnavailable = false;
                retryTimelineAt = 0;
                backend.showGrid(app, loginWindow);
                connected = true;
                healthUntil = 0;
                resetAlerts();
                if (cameras.length)
                    send({op: "index", token: sessionToken});
                if (host.text === "demo.invalid" && cameras.length === 4) {
                    order = [0, 1, 2, 3];
                    active = 0;
                }
                break;
            case "failed":
                busy = false;
                failure = e.error;
                notify(e.error, true, "Login");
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
            case "motion":
                readMotion(e);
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
                    } else {
                        if (e.incomplete && !scanIncomplete)
                            notify("Some data unavailable", true, "Playback");
                        scanIncomplete = e.incomplete;
                    }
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
        running: connected && cameras.length > 0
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
        enabled: solo >= 0 && !feedMenu.visible && !gridSettings.visible && !readingNotifications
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
        height: 576
        minimumWidth: 414
        maximumWidth: 414
        minimumHeight: 576
        maximumHeight: 576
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

            Caption {
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 8
                text: app.buildVersion
                font.pixelSize: 11
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 30
                spacing: 8

                RowLayout {
                    Layout.fillWidth: true
                    Brand {}
                    Item { Layout.fillWidth: true }
                    NotificationBell { id: loginBell; enabled: !busy }
                    SettingsButton {
                        id: loginSettingsButton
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
                    onTextEdited: resetLoginOptions()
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
                            recentList.currentIndex = Math.max(0, recentRecorders.findIndex(r => r.host === host.text && r.user === user.text));
                            recentList.forceActiveFocus();
                        }

                        background: Rectangle {
                            color: surface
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
                                color: pick.containsMouse ? hoveredFill : ListView.isCurrentItem ? selectedFill : "transparent"
                                radius: 6

                                Txt {
                                    x: 10
                                    y: 7
                                    width: parent.width - 58
                                    elide: Text.ElideRight
                                    text: recentRow.modelData.name || recentRow.modelData.host
                                    font.weight: Font.DemiBold
                                }

                                Caption {
                                    x: 10
                                    y: 28
                                    width: parent.width - 58
                                    elide: Text.ElideRight
                                    text: recentRow.modelData.user + (recentRow.modelData.name ? "  ·  " + recentRow.modelData.host : "")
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
                                        send({op: "forget", host: recentRow.modelData.host, user: recentRow.modelData.user});
                                    }
                                }
                            }
                        }
                    }
                }

                Field {
                    id: user

                    enabled: !busy
                    onTextEdited: resetLoginOptions()
                    placeholderText: app.t("Username")
                }

                Field {
                    id: password

                    enabled: !busy
                    placeholderText: savedPassword ? app.t("Saved password · type to replace") : app.t("Password")
                    echoMode: TextInput.Password
                }

                Field {
                    id: sessionName
                    enabled: !busy
                    maximumLength: 128
                    placeholderText: app.t("Session name (optional)")
                }

                RowLayout {
                    Layout.fillWidth: true
                    enabled: !busy
                    Txt { text: app.t("Remember password"); font.pixelSize: 13; Layout.fillWidth: true }
                    SettingSwitch {
                        id: savePassword
                        Accessible.name: app.t("Remember password")
                    }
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
                            color: accentContrast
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
                    text: busy ? app.t("Connecting…") + "  " + loginSeconds + " s" : app.message(failure) || (allow.checked ? app.t("Encrypted, but the recorder’s identity isn’t verified. Use only on a trusted network.") : app.t("The recorder must present a trusted certificate."))
                    color: failure ? alarm : muted
                }

                Action {
                    id: connectAction
                    text: busy ? app.t("Cancel") : app.t("Connect")
                    primary: !busy
                    enabled: busy ? loginSeconds >= 3 : host.text.trim() !== "" && user.text !== "" && (password.text !== "" || savedPassword)
                    Layout.fillWidth: true
                    implicitHeight: 42
                    onClicked: busy ? send({op: "cancelLogin"}) : login()
                }

            }

        }

    }

    SettingsPanel {
        id: gridSettings
        parent: app.contentItem
    }

    component AlarmOutline: Rectangle {
        id: outline
        property int beat: 320
        property bool pulse: true
        anchors.fill: parent
        color: "transparent"
        radius: Math.max(3, 8 - anchors.margins)
        border.width: 3
        SequentialAnimation {
            running: outline.visible && outline.pulse && app.animations
            loops: Animation.Infinite
            onStopped: outline.opacity = 1
            NumberAnimation { target: outline; property: "opacity"; from: 1; to: 0.32; duration: outline.beat }
            NumberAnimation { target: outline; property: "opacity"; to: 1; duration: outline.beat }
        }
    }

    component FeedAction: MenuItem {
        id: entry
        hoverEnabled: true
        property color tint: app.ink
        property bool selected: false
        implicitHeight: 34
        contentItem: Txt {
            text: entry.text
            leftPadding: 8
            color: entry.selected ? app.accentInk : entry.tint
            font.weight: entry.selected ? Font.DemiBold : Font.Normal
            Txt {
                anchors.right: parent.right
                anchors.rightMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                visible: entry.selected
                text: "✓"
                color: app.accentInk
            }
            opacity: entry.enabled ? 1 : 0.45
        }
        background: Rectangle {
            radius: 6
            color: entry.selected ? app.selectedFill : entry.highlighted ? app.hoveredFill : "transparent"
        }
    }

    component QualityChoice: FeedAction {
        required property string preference
        enabled: !!feedMenu.camera?.canChooseQuality
        selected: enabled && feedMenu.camera?.qualityPreference === preference
        Accessible.checkable: true
        Accessible.checked: selected
        onTriggered: feedMenu.camera.qualityPreference = preference
    }

    Menu {
        id: feedMenu
        cascade: true
        delegate: FeedAction {
            enabled: !!feedMenu.camera?.canChooseQuality
            palette.windowText: enabled ? app.ink : app.muted
        }
        parent: app.contentItem
        property var camera: null
        width: 224
        padding: 5
        margins: 6
        background: Rectangle { radius: 10; color: app.panel; border.color: app.line }

        FeedAction {
            text: app.t(feedMenu.camera?.detecting ? "Disable YOLO" : "Enable YOLO")
            tint: app.accentInk
            onTriggered: {
                if (app.yoloModel)
                    detector.toggle(feedMenu.camera.index);
                else
                    gridSettings.openDetection();
            }
        }
        FeedAction {
            text: app.t("YOLO settings…")
            onTriggered: gridSettings.openDetection()
        }
        MenuSeparator { contentItem: Rectangle { implicitHeight: 1; color: app.line } }
        FeedAction {
            text: app.t(app.solo >= 0 ? "Exit full screen" : "Full screen")
            onTriggered: app.fullscreen(feedMenu.camera.index)
        }
        Menu {
            id: qualityMenu
            title: app.t("Quality")
            enabled: !!feedMenu.camera?.canChooseQuality
            width: 238
            padding: 5
            margins: 6
            background: Rectangle { radius: 10; color: app.panel; border.color: app.line }

            QualityChoice { preference: "main"; text: app.t("Prefer main stream") }
            QualityChoice { preference: "sub"; text: app.t("Prefer substream") }
            QualityChoice { preference: "auto"; text: app.t("Auto") }
        }
        FeedAction {
            text: app.t("Save snapshot")
            enabled: !!feedMenu.camera?.hasFrame && !app.snapshotBusy
            onTriggered: app.snapshot(feedMenu.camera.index)
        }
        FeedAction {
            text: app.t(app.pausedAt ? "Resume all" : "Pause all")
            enabled: !!app.pausedAt || !!feedMenu.camera?.hasFrame
            onTriggered: app.pause()
        }
        FeedAction {
            text: app.t("Reset zoom")
            enabled: feedMenu.camera?.zoom > 1
            onTriggered: {
                feedMenu.camera.zoom = 1;
                feedMenu.camera.centerOn(0.5, 0.5);
            }
        }
        MenuSeparator { contentItem: Rectangle { implicitHeight: 1; color: app.line } }
        FeedAction {
            text: app.t("Close camera")
            tint: app.danger
            onTriggered: app.remove(feedMenu.camera.index)
        }
    }

    Item {
        id: scene

        anchors.fill: parent

        Rectangle {
            id: head

            enabled: solo < 0
            visible: connected && wall.expansion < 1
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
                    id: hostCaption
                    text: host.text === "demo.invalid" ? app.t("Offline demo") : host.text
                    height: 30
                    elide: Text.ElideRight
                    width: Math.min(200, Math.max(0, cameraCount.x - 225))
                }

            }

            Caption {
                id: cameraCount
                anchors.verticalCenter: parent.verticalCenter
                x: Math.min((head.width - width) / 2, headerActions.x - width - 18)
                text: (app.mcpEnabled && !app.mcpFailed ? "MCP   ·   " : "") +
                      (head.width < 1130 ? order.length + " / " + cameras.length :
                       app.t("%1 viewing    /    %2 cameras").arg(order.length).arg(cameras.length))
            }

            Row {
                id: headerActions

                anchors.right: parent.right
                anchors.rightMargin: 16
                anchors.verticalCenter: parent.verticalCenter
                spacing: 12

                Action {
                    id: resourceButton
                    property var sample: ({})
                    readonly property var cpu: checked ? sample.cpu : sample.idle
                    readonly property var gpu: checked ? sample.gpu : sample.gpuIdle
                    readonly property bool showGpu: sample.gpuIdle != null
                    readonly property var ram: checked ? sample.resident : sample.available
                    checkable: true
                    implicitWidth: 288 + (showGpu ? 82 : 0) - (resourceLabel.visible ? 0 : 96)
                    implicitHeight: 36
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    text: checked ? "QVR Play" : app.t("Available")
                    Accessible.name: text + "  " + cpuMeter.text + (showGpu ? "  " + gpuMeter.text : "") + "  " + ramMeter.text
                    ToolTip.visible: hovered && !pressed
                    ToolTip.delay: 450
                    ToolTip.text: (checked ? app.t("QVR Play CPU and resident RAM. Click for system availability.")
                                          : app.t("Idle CPU across all cores and available RAM. Click for QVR Play usage."))
                                  + (showGpu ? "\n" + (checked ? app.t("QVR Play’s busiest GPU engine.") : app.t("Idle GPU capacity.")) : "")

                    function memory(bytes) {
                        if (bytes == null)
                            return "—";
                        const mib = bytes / 1048576;
                        return mib < 1024 ? Math.round(mib) + " MiB" : (mib / 1024).toLocaleString(app.calendarLocale, "f", 1) + " GiB";
                    }

                    Timer {
                        interval: 1000
                        triggeredOnStart: true
                        repeat: true
                        running: head.visible && app.visible && app.visibility !== Window.Minimized
                        onTriggered: app.send({op: "resources"})
                    }

                    contentItem: Row {
                        spacing: 12
                        Caption {
                            id: resourceLabel
                            visible: !resourceButton.showGpu || head.width >= 1000
                            width: 84
                            height: 36
                            horizontalAlignment: Text.AlignHCenter
                            color: app.accentInk
                            text: resourceButton.text
                        }
                        Meter {
                            id: cpuMeter
                            width: 70
                            fraction: resourceButton.cpu == null ? -1 : resourceButton.cpu / 100
                            text: "CPU " + (fraction < 0 ? "—" : resourceButton.cpu.toLocaleString(app.calendarLocale, "f", resourceButton.checked ? 1 : 0) + "%")
                        }
                        Meter {
                            id: gpuMeter
                            visible: resourceButton.showGpu
                            width: 70
                            fraction: resourceButton.gpu == null ? -1 : resourceButton.gpu / 100
                            text: "GPU " + (fraction < 0 ? "—" : resourceButton.gpu.toLocaleString(app.calendarLocale, "f", resourceButton.checked ? 1 : 0) + "%")
                        }
                        Meter {
                            id: ramMeter
                            width: 98
                            fraction: resourceButton.ram == null || !resourceButton.sample.total ? -1 : resourceButton.ram / resourceButton.sample.total
                            text: "RAM " + resourceButton.memory(resourceButton.ram)
                        }
                    }
                }

                HeaderButton {
                    id: alertsButton
                    text: app.t("Alerts") + (alertRows.length ? "  " + alertRows.length + (historyMore ? "+" : "") : "")
                    enabled: !emptyLocal
                    primary: drawer === "Alerts"
                    onClicked: drawer = primary ? "" : "Alerts"
                    readonly property bool ringing: tiles.count > 0 && order.some(i => tiles.itemAt(i)?.liveAlarm)
                    iconColor: ringing ? app.liveRed : primary ? app.accentContrast : app.ink
                    drawIcon: c => {
                        c.moveTo(5, 17);
                        c.lineTo(5, 13);
                        c.arc(12, 13, 7, Math.PI, 2 * Math.PI);
                        c.lineTo(19, 17);
                        c.moveTo(3, 21);
                        c.lineTo(3, 17);
                        c.lineTo(21, 17);
                        c.lineTo(21, 21);
                        c.closePath();
                        c.moveTo(9, 13);
                        c.quadraticCurveTo(9, 11, 11, 10);
                        c.moveTo(12, 1);
                        c.lineTo(12, 3);
                        c.moveTo(3, 4);
                        c.lineTo(5, 6);
                        c.moveTo(21, 4);
                        c.lineTo(19, 6);
                    }
                    SequentialAnimation {
                        running: alertsButton.visible && alertsButton.ringing && app.animations
                        loops: Animation.Infinite
                        onStopped: alertsButton.contentItem.opacity = 1
                        NumberAnimation { target: alertsButton.contentItem; property: "opacity"; to: 0.35; duration: 360 }
                        NumberAnimation { target: alertsButton.contentItem; property: "opacity"; to: 1; duration: 360 }
                    }
                }

                HeaderButton {
                    id: downloadsButton
                    text: app.t("Downloads") + (exporting ? "  " + pending.length + " · " + pending[0].percent + "%" : "")
                    primary: drawer === "Downloads"
                    onClicked: drawer = primary ? "" : "Downloads"
                    drawIcon: c => {
                        c.moveTo(12, 3);
                        c.lineTo(12, 16);
                        c.moveTo(6, 10);
                        c.lineTo(12, 16);
                        c.lineTo(18, 10);
                        c.moveTo(4, 20);
                        c.lineTo(20, 20);
                    }
                    Rectangle {
                        visible: app.exporting
                        anchors.bottom: parent.bottom
                        anchors.bottomMargin: 3
                        x: 5
                        height: 3
                        radius: 1.5
                        width: (parent.width - 10) * (app.pending[0]?.percent || 0) / 100
                        color: downloadsButton.primary ? app.accentContrast : app.accentInk
                    }
                }

                HeaderButton {
                    id: fullscreenButton
                    text: app.t("Full screen") + "  (F11)"
                    enabled: active >= 0
                    onClicked: fullscreen(active)
                    drawIcon: c => {
                        c.rect(2, 2, 20, 20);
                        c.translate(12, 12);
                        for (let i = 0; i < 4; ++i) {
                            c.moveTo(2, 2);
                            c.lineTo(6, 6);
                            c.moveTo(2.5, 6);
                            c.lineTo(6, 6);
                            c.lineTo(6, 2.5);
                            c.rotate(Math.PI / 2);
                        }
                    }
                }

                NotificationBell { id: gridBell }

                SettingsButton {
                    id: gridSettingsButton
                    onClicked: gridSettings.open()
                }

                HeaderButton {
                    id: disconnectButton
                    text: app.t("Disconnect")
                    enabled: !exporting
                    drawIcon: c => {
                        c.moveTo(10, 3);
                        c.lineTo(4, 3);
                        c.lineTo(4, 21);
                        c.lineTo(10, 21);
                        c.moveTo(9, 12);
                        c.lineTo(21, 12);
                        c.moveTo(16, 7);
                        c.lineTo(21, 12);
                        c.lineTo(16, 17);
                    }
                    onClicked: {
                        if (solo >= 0)
                            fullscreen(solo);
                        stillWindow.hide();
                        order = [];
                        active = -1;
                        send({
                            "op": "logout"
                        });
                        notifications = notifications.map(r => Object.assign({}, r, {camera: ""}));
                        downloads = [];
                        bookmarkPopup.close();
                        bookmarks = [];
                        bookmarksReady = false;
                        drawer = "";
                        notice = "";
                        healthToken = 0;
                        livePollToken = 0;
                        lastAlarm = ({});
                        returnPoint = null;
                        snapshotTarget = null;
                        cameras = [];
                        emptyLocal = false;
                        backend.hideGrid();
                        connected = false;
                        mcpFailed = false;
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

            enabled: solo < 0
            visible: connected && cameras.length > 0 && wall.expansion < 1
            width: cameras.length ? 206 : 0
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
                        color: active === index ? selectedFill : hover.containsMouse ? buttonFill : "transparent"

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
                                    toast("Camera GUID copied", false, "", modelData.name);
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
                    enabled: cameras.length > 0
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

            // Keep grid coordinates stable while the native window changes
            // size. Only the selected tile moves, using its existing sink.
            property int expandingIndex: -1
            property real expansion: solo >= 0 ? 1 : 0
            Behavior on expansion {
                enabled: app.animations
                NumberAnimation { duration: 240; easing.type: Easing.InOutCubic }
            }
            property int cols: Math.max(1, Math.ceil(Math.sqrt(order.length)))
            property int rows: Math.max(1, Math.ceil(order.length / cols))
            property real cw: width / cols
            property real ch: height / rows

            visible: connected
            z: expansion > 0 ? 1 : 0
            x: rail.width + 8
            y: head.height + 8
            width: parent.width - x - 8 - inspector.width
            height: parent.height - y - footer.height - 8

            Rectangle {
                anchors.fill: parent
                visible: !order.length
                color: app.color
            }

            Column {
                anchors.centerIn: parent
                spacing: 14
                visible: !order.length
                width: Math.max(1, Math.min(parent.width - 32, 460))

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
                            color: index === 0 ? selectedFill : panel
                            border.color: index === 0 ? accent : line
                        }

                    }

                }

                Txt {
                    text: cameras.length ? app.t("Choose your view") : app.t("No accessible QVR Pro cameras")
                    font.pixelSize: 22
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                }

                Caption {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    text: cameras.length ? app.t("Click or drag a camera here to begin.")
                          : emptyLocal ? app.t("Check the local camera list and reconnect.")
                          : app.t("You’re signed in. Check camera access on the recorder or use a local camera list.")
                }

                Action {
                    visible: !cameras.length && !emptyLocal && drawer !== "Alerts"
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: app.t("View alerts")
                    onClicked: drawer = "Alerts"
                }

            }

            Repeater {
                id: tiles

                model: cameras

                delegate: Rectangle {
                    id: tile

                    required property int index
                    required property var modelData
                    property int slot: order.indexOf(index)
                    readonly property real controlsLeft: captureButton.x - (solo === index ? 84 : 0)
                    readonly property real expanded: wall.expandingIndex === index ? wall.expansion : 0
                    readonly property bool backgroundFeed: solo >= 0 && solo !== index
                    property bool watching: connected && order.includes(index) && (!backgroundFeed || app.keepStreams || wall.expansion < 1)
                    property string requestedQuality: "high"
                    property int token: 0
                    property int stepToken: 0
                    readonly property bool loadingView: restart.running || stepToken !== 0 || status === "Connecting…"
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
                    property bool replayBlank: false
                    readonly property bool hasFrame: !replayBlank && video.sourceRect.width > 0
                    readonly property bool detecting: detector.feeds.includes(index)
                    readonly property bool canDetect: detecting && watching && visible && !backgroundFeed &&
                                                      hasFrame && token > 0 && !stepToken && !status
                    property int sampleJob: 0
                    property double nextSample: 0
                    property double sampleStamp: -1
                    property double boxStamp: -1
                    property var boxes: []

                    function fresh(stamp) {
                        const delta = Math.abs(backend.frameTime(token) - stamp);
                        return app.pausedAt ? delta === 0 : delta < 1500;
                    }

                    function clearDetections() {
                        sampleJob = 0;
                        sampleStamp = boxStamp = -1;
                        nextSample = 0;
                        boxes = [];
                    }

                    onCanDetectChanged: if (!canDetect) clearDetections()
                    onTokenChanged: {
                        if (marks.length || stillWindow.sourceTile === tile) resetMarks();
                        resetMonitor();
                        if (sampleJob) clearDetections();
                    }
                    property int snapshotResult: 0
                    function snapshotFeedback(saved) {
                        snapshotResult = saved ? 1 : -1;
                        resetCapture.restart();
                    }
                    Timer {
                        id: resetCapture
                        interval: 2200
                        onTriggered: tile.snapshotResult = 0
                    }

                    readonly property bool monitoring: watching && visible && !backgroundFeed && token > 0 &&
                        !app.pausedAt && !stepToken && !replayBlank && (!status || status === "Connecting…")
                    readonly property int audible: monitoring && app.cameraAudio && app.active === index &&
                        hasFrame && !status && !delayed ? token : 0
                    property int listeningTo: 0
                    onAudibleChanged: {
                        backend.listen(listeningTo, audible);
                        listeningTo = audible;
                    }

                    property double lastFrameAt: 0
                    property double lastStamp: 0
                    property double sampleStart: 0
                    property double sampleBase: 0
                    property bool delayed: false
                    function resetMonitor() {
                        delayed = false;
                        lastFrameAt = backend.elapsed();
                        lastStamp = 0;
                    }
                    onMonitoringChanged: resetMonitor()
                    function observeFrame(at, stamp) {
                        if (!stamp || stamp === lastStamp) {
                            if (at - lastFrameAt >= (lastStamp ? 4000 : 8000))
                                delayed = true;
                            return;
                        }
                        if (!lastStamp || at - lastFrameAt >= 4000) {
                            delayed = false;
                            sampleStart = at;
                            sampleBase = stamp;
                        } else if (at - sampleStart >= 6000) {
                            const progress = stamp - sampleBase;
                            delayed = progress > 0 && progress < (at - sampleStart) * 0.7;
                            sampleStart = at;
                            sampleBase = stamp;
                        }
                        lastStamp = stamp;
                        lastFrameAt = at;
                    }

                    property double frameStamp: 0
                    property double bitsPerSecond: 0
                    property double measuredAt: 0
                    function updateStats() {
                        frameStamp = hasFrame && visible ? backend.frameTime(token) : 0;
                        if (monitoring)
                            observeFrame(backend.elapsed(), frameStamp);
                        if (!frameStamp || !app.showBitrate) {
                            measuredAt = 0;
                            bitsPerSecond = 0;
                        } else if (!bitsPerSecond || Math.abs(frameStamp - measuredAt) >= 1000 || app.pausedAt) {
                            const rate = backend.bitrate(token, frameStamp);
                            if (rate || app.pausedAt) {
                                bitsPerSecond = rate;
                                measuredAt = frameStamp;
                            }
                        }
                    }
                    Timer {
                        interval: 250
                        repeat: true
                        triggeredOnStart: true
                        running: tile.monitoring
                        onTriggered: tile.updateStats()
                    }
                    Connections {
                        target: app
                        function onShowTimestampChanged() { tile.updateStats() }
                        function onShowBitrateChanged() { tile.updateStats() }
                    }
                    onVisibleChanged: updateStats()
                    onHasFrameChanged: updateStats()
                    property string status: ""
                    property real zoom: 1
                    // Store the focus in image coordinates, excluding letterboxing.
                    // Recompute the crop when resizing, switching streams or going fullscreen.
                    property point focusPoint: Qt.point(0.5, 0.5)
                    readonly property var frameSink: video.videoSink
                    property var marks: []
                    property var draft: null
                    property string drawing: ""
                    property string penColor: "yellow"
                    readonly property bool editable: app.pausedAt > 0 && app.solo === index && expanded === 1 &&
                                                     hasFrame && !loadingView && !status
                    function resetMarks() {
                        if (stillWindow.sourceTile === tile)
                            stillWindow.hide();
                        if (marks.length)
                            marks = [];
                        draft = null;
                        drawing = "";
                    }
                    onEditableChanged: if (!editable) {
                        draft = null;
                        drawing = "";
                    }
                    onStepTokenChanged: if (stepToken) resetMarks()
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
                    property string qualityPreference: "auto"
                    readonly property bool canChooseQuality: !app.start && app.liveQuality === "auto" && modelData.streams !== 1
                    readonly property string quality: {
                        if (app.liveQuality !== "auto")
                            return app.liveQuality;
                        if (backgroundFeed)
                            return requestedQuality;
                        const small = width * zoom * Screen.devicePixelRatio < 850 &&
                                      height * zoom * Screen.devicePixelRatio < 600;
                        const preferSub = qualityPreference === "sub" || (qualityPreference === "auto" && small);
                        return modelData.streams !== 1 && preferSub ? "autoSub" : "high";
                    }
                    readonly property bool liveAlarm: slot >= 0 && (now < (lastAlarm[modelData.id]?.until || 0) ||
                        app.inInterval(app.indexedLive.get(modelData.id), now))
                    readonly property bool recordedAlarm: visible && !!app.start && hasFrame &&
                        (!liveSession || !!app.pausedAt) && app.inInterval(app.playbackAlarms.get(modelData.id), frameStamp)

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
                        updateStats();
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

                    function blankReplay(message) {
                        replayBlank = true;
                        backend.clearFrame(token);
                        mode = "";
                        status = message;
                    }

                    function streamEvent(e) {
                        if (e.error && !e.gap && !["No recording", "End of recording", "No recording at this time"].includes(e.error))
                            app.notify(e.error, true, "Playback", modelData.name);
                        if (!liveSession && (e.error || e.gap)) {
                            if (!e.gap)
                                backend.freeze(token);
                            blankReplay(e.error || "No recording");
                            return;
                        }
                        replayBlank = false;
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
                        if (watching && !app.start && quality === "sub" && modelData.streams === 1) {
                            stop();
                            requestedQuality = quality;
                            recovering = false;
                            mode = "";
                            status = "Substream unavailable";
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
                        replayBlank = false;
                        measuredAt = 0;
                        bitsPerSecond = 0;
                        requestedQuality = quality;
                        liveSession = !app.start;
                        if (!liveSession)
                            recovering = false;
                        mode = "";
                        send({
                            "op": "watch",
                            "token": token,
                            "previous": previous,
                            "id": modelData.id,
                            "quality": requestedQuality,
                            "start": start ? Math.floor(position) : 0,
                            "epoch": Math.max(now, epoch),
                            "end": replayEnd,
                            "fps": modelData.fps
                        });
                    }

                    x: (1 - expanded) * (slot % wall.cols) * wall.cw - expanded * wall.x + 3
                    y: (1 - expanded) * Math.floor(slot / wall.cols) * wall.ch - expanded * wall.y + 3
                    width: (1 - expanded) * wall.cw + expanded * scene.width - 6
                    height: (1 - expanded) * wall.ch + expanded * (scene.height - footer.height) - 6
                    z: expanded
                    visible: watching && (!backgroundFeed || wall.expansion < 1)
                    enabled: !backgroundFeed
                    color: replayBlank ? "black" : "#05080b"
                    radius: 8
                    onWatchingChanged: {
                        if (watching)
                            restart.restart();
                        else {
                            recovering = false;
                            stop();
                        }
                    }
                    onQualityChanged: {
                        if (watching && !start)
                            resizeDelay.restart();
                    }
                    // Window state changes can resize the wall several times.
                    // Keep the existing substream until the layout settles.
                    Timer {
                        id: resizeDelay
                        interval: 180
                        onTriggered: {
                            if (tile.watching && !app.start && !app.pausedAt &&
                                !restart.running && tile.requestedQuality !== tile.quality)
                                tile.refresh(app.liveQuality === "auto");
                        }
                    }
                    Component.onDestruction: {
                        if (listeningTo)
                            backend.listen(listeningTo, 0);
                        stop();
                    }

                    Connections {
                        function onPausedAtChanged() { tile.resetMarks() }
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
                        visible: !tile.replayBlank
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

                            Loader {
                                active: tile.marks.length > 0 || !!tile.draft
                                x: tile.picture.x
                                y: tile.picture.y
                                width: tile.picture.width
                                height: tile.picture.height
                                sourceComponent: FrameMarks {
                                    marks: tile.draft ? tile.marks.concat([tile.draft]) : tile.marks
                                }
                            }

                        }

                        // Transform image coordinates through the same letterboxing,
                        // pan and zoom as the video, keeping labels at screen size.
                        Repeater {
                            model: tile.boxes
                            delegate: Rectangle {
                                id: outline
                                required property var modelData
                                x: pictureLayer.x + (tile.picture.x + modelData.x * tile.picture.width) * tile.zoom
                                y: pictureLayer.y + (tile.picture.y + modelData.y * tile.picture.height) * tile.zoom
                                width: modelData.w * tile.picture.width * tile.zoom
                                height: modelData.h * tile.picture.height * tile.zoom
                                color: "transparent"
                                border.color: app.accent
                                border.width: 2
                                visible: x + width > 0 && y + height > 0 && x < viewport.width && y < viewport.height

                                Rectangle {
                                    x: Math.max(-outline.x, Math.min(0, viewport.width - outline.x - width))
                                    y: Math.max(-outline.y, -height + 1)
                                    color: app.accent
                                    width: Math.min(viewport.width, label.implicitWidth + 12)
                                    height: 20
                                    radius: 3
                                    Txt {
                                        id: label
                                        anchors.centerIn: parent
                                        width: Math.max(0, parent.width - 10)
                                        elide: Text.ElideRight
                                        color: app.accentContrast
                                        font.pixelSize: 12
                                        font.weight: Font.DemiBold
                                        text: outline.modelData.label + "  " + Math.round(100 * outline.modelData.score) + "%"
                                    }
                                }
                            }
                        }

                    }

                    Caption {
                        anchors.centerIn: parent
                        color: "#dce6f3"
                        text: tile.delayed ? "" : app.message(tile.status)
                        font.pixelSize: tile.replayBlank ? 15 : 12
                        font.weight: tile.replayBlank ? Font.DemiBold : Font.Medium
                        visible: !!text
                        width: parent.width - 32
                        wrapMode: Text.WordWrap
                        horizontalAlignment: Text.AlignHCenter
                    }

                    AlarmOutline {
                        visible: tile.liveAlarm
                        border.color: app.liveRed
                    }
                    AlarmOutline {
                        visible: tile.recordedAlarm
                        anchors.margins: tile.liveAlarm ? 4 : 0
                        border.color: app.replayOrange
                        beat: 800
                        pulse: !app.pausedAt
                    }
                    Rectangle {
                        anchors.fill: parent
                        anchors.margins: (tile.liveAlarm ? 4 : 0) + (tile.recordedAlarm ? 4 : 0)
                        radius: Math.max(2, 8 - anchors.margins)
                        color: "transparent"
                        visible: active === index || !(tile.liveAlarm || tile.recordedAlarm)
                        border.width: 2
                        border.color: active === index ? accent : line
                    }

                    Rectangle {
                        x: 12
                        y: 12
                        width: Math.max(0, Math.min(titleRow.implicitWidth + 20, tile.controlsLeft - 18))
                        height: 28
                        radius: 6
                        color: light ? "#eaffffff" : "#c7101721"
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
                                visible: tile.detecting
                                color: app.accentInk
                                font.weight: Font.Bold
                                text: tile.boxStamp < 0 ? "YOLO…" : "YOLO " + tile.boxes.length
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
                                color: accentInk
                            }

                        }

                    }

                    Rectangle {
                        id: statistics
                        x: 12
                        y: 44
                        visible: tile.hasFrame && ((app.showTimestamp && tile.frameStamp > 0) || app.showBitrate)
                        color: light ? "#eaffffff" : "#c7101721"
                        radius: 6
                        width: Math.min(Math.max(0, tile.width - 24), statsRow.implicitWidth + 18)
                        height: 23
                        clip: true
                        Row {
                            id: statsRow
                            x: 9
                            spacing: 10
                            Caption {
                                id: stampText
                                height: 23
                                visible: app.showTimestamp && tile.frameStamp > 0
                                font.family: "monospace"
                                color: ink
                                text: visible ? Qt.formatDateTime(new Date(tile.frameStamp),
                                    (tile.width >= 330 ? "yyyy-MM-dd " : "") +
                                    (app.pausedAt ? "HH:mm:ss.zzz" : "HH:mm:ss")) : ""
                            }
                            Caption {
                                id: bitrateText
                                height: 23
                                visible: app.showBitrate
                                font.weight: Font.DemiBold
                                color: accentInk
                                text: !tile.bitsPerSecond ? "— kb/s" : tile.bitsPerSecond < 1000000 ?
                                    Math.round(tile.bitsPerSecond / 1000) + " kb/s" :
                                    (tile.bitsPerSecond / 1000000).toLocaleString(app.calendarLocale, "f", 2) + " Mb/s"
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

                    MouseArea {
                        id: drawingArea
                        anchors.fill: parent
                        enabled: tile.editable && !!tile.drawing
                        cursorShape: Qt.CrossCursor
                        onWheel: w => w.accepted = false

                        function point(m) {
                            const p = mapToItem(pictureLayer, m.x, m.y);
                            return Qt.point((p.x - tile.picture.x) / tile.picture.width,
                                            (p.y - tile.picture.y) / tile.picture.height);
                        }
                        function extend(m) {
                            if (!tile.draft)
                                return;
                            const p = point(m);
                            tile.draft = Object.assign({}, tile.draft, {
                                x2: Math.min(1, Math.max(0, p.x)), y2: Math.min(1, Math.max(0, p.y))
                            });
                        }
                        onPressed: m => {
                            const p = point(m);
                            if (p.x < 0 || p.y < 0 || p.x > 1 || p.y > 1)
                                return;
                            tile.draft = {type: tile.drawing, color: tile.penColor,
                                          x1: p.x, y1: p.y, x2: p.x, y2: p.y};
                        }
                        onPositionChanged: m => extend(m)
                        onReleased: m => {
                            extend(m);
                            const d = tile.draft;
                            if (!d)
                                return;
                            const dx = Math.abs(d.x2 - d.x1) * tile.picture.width * tile.zoom;
                            const dy = Math.abs(d.y2 - d.y1) * tile.picture.height * tile.zoom;
                            if (d.type === "box" ? Math.min(dx, dy) >= 3 : Math.hypot(dx, dy) >= 6)
                                tile.marks = tile.marks.concat([d]);
                            tile.draft = null;
                        }
                        onCanceled: tile.draft = null
                    }

                    MouseArea {
                        anchors.fill: parent
                        acceptedButtons: solo < 0 ? Qt.RightButton | Qt.MiddleButton : Qt.RightButton
                        onWheel: wheel => wheel.accepted = false
                        onClicked: m => {
                            if (m.button === Qt.MiddleButton) {
                                app.remove(tile.index);
                                return;
                            }
                            app.active = tile.index;
                            feedMenu.camera = tile;
                            feedMenu.popup(mapToItem(app.contentItem, m.x, m.y));
                        }
                    }

                    Loader {
                        objectName: "markupTools"
                        active: tile.editable
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.top: parent.top
                        anchors.topMargin: 48
                        sourceComponent: Rectangle {
                            width: tools.implicitWidth + 12
                            height: 46
                            radius: 11
                            color: app.panel
                            border.color: app.line
                            Shortcut {
                                sequence: "Ctrl+Z"
                                enabled: tile.marks.length > 0
                                onActivated: tile.marks = tile.marks.slice(0, -1)
                            }
                            Row {
                                id: tools
                                anchors.centerIn: parent
                                spacing: 4
                                Action {
                                    Accessible.name: app.t("Arrow")
                                    text: "↗  " + Accessible.name
                                    primary: tile.drawing === "arrow"
                                    onClicked: tile.drawing = primary ? "" : "arrow"
                                }
                                Action {
                                    Accessible.name: app.t("Box")
                                    text: "□  " + Accessible.name
                                    primary: tile.drawing === "box"
                                    onClicked: tile.drawing = primary ? "" : "box"
                                }
                                Repeater {
                                    model: ["yellow", "red", "cyan", "green"]
                                    delegate: ToolButton {
                                        required property string modelData
                                        required property int index
                                        width: 28
                                        height: 34
                                        Accessible.name: app.t(["Yellow", "Red", "Cyan", "Green"][index])
                                        onClicked: tile.penColor = modelData
                                        background: Rectangle {
                                            anchors.centerIn: parent
                                            width: 22
                                            height: 22
                                            radius: 11
                                            color: ["#ffda37", "#ff5454", "#41ecff", "#65fa92"][parent.index]
                                            border.color: app.ink
                                            border.width: tile.penColor === parent.modelData ? 3 : 0
                                        }
                                    }
                                }
                                Action {
                                    text: app.t("Undo")
                                    enabled: tile.marks.length > 0
                                    onClicked: tile.marks = tile.marks.slice(0, -1)
                                }
                                Action {
                                    text: app.t("Clear")
                                    enabled: tile.marks.length > 0
                                    onClicked: tile.marks = []
                                }
                                Action {
                                    text: app.t("Pop out")
                                    onClicked: if (!stillWindow.present(tile)) app.toast("No frame to save", true, "Snapshot")
                                }
                            }
                        }
                    }

                    Action {
                        objectName: "liveAlarmBadge"
                        visible: tile.liveAlarm && !!app.start
                        anchors.left: parent.left
                        anchors.bottom: parent.bottom
                        anchors.margins: 12
                        implicitHeight: 30
                        text: app.t("● LIVE")
                        Accessible.name: app.t("Watch live motion on %1").arg(tile.modelData.name)
                        ToolTip.text: Accessible.name
                        ToolTip.visible: hovered
                        contentItem: Txt {
                            text: parent.text
                            font.pixelSize: 13
                            font.weight: Font.Bold
                            color: "white"
                        }
                        background: Rectangle { radius: 7; color: parent.hovered ? "#dd233c" : "#b70f2b" }
                        onClicked: app.inspectLive(tile.index)
                    }

                    Loader {
                        objectName: "overview"
                        active: solo === tile.index && tile.expanded === 1 && tile.watching && tile.zoom > 1 &&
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
                                    color: Qt.alpha(accent, 0.1)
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
                        objectName: "captureButton"
                        anchors.right: exitButton.left
                        anchors.rightMargin: 6
                        anchors.top: exitButton.top
                        implicitWidth: 34
                        implicitHeight: 29
                        padding: 0
                        leftPadding: 0
                        rightPadding: 0
                        enabled: tile.hasFrame && !app.snapshotBusy
                        Accessible.name: app.t("Save snapshot")
                        ToolTip.text: app.t("Save snapshot") + "  (S)\n" + app.t("Ctrl+click to copy to clipboard")
                        ToolTip.visible: hovered
                        ToolTip.delay: 450
                        onClicked: app.snapshot(tile.index)
                        // Leave ordinary clicks and keyboard activation to the button.
                        MouseArea {
                            anchors.fill: parent
                            onPressed: mouse => mouse.accepted = !!(mouse.modifiers & Qt.ControlModifier)
                            onClicked: app.snapshot(tile.index, true)
                        }
                        contentItem: Item {
                            Rectangle {
                                visible: !tile.snapshotResult
                                anchors.centerIn: parent
                                width: 18; height: 13; radius: 3
                                color: "transparent"; border.color: ink
                                Rectangle { anchors.centerIn: parent; width: 7; height: 7; radius: 4; color: "transparent"; border.color: ink }
                                Rectangle { anchors.horizontalCenter: parent.horizontalCenter; y: -2; width: 8; height: 2; radius: 1; color: ink }
                            }
                            Rectangle {
                                anchors.fill: parent
                                visible: !!tile.snapshotResult
                                radius: 7
                                color: tile.snapshotResult > 0 ? "#117555" : "#bb2943"
                                Txt {
                                    anchors.centerIn: parent
                                    text: tile.snapshotResult > 0 ? "✓" : "×"
                                    color: "white"
                                    font.weight: Font.Bold
                                    font.pixelSize: 20
                                }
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

                    Rectangle {
                        anchors.centerIn: parent
                        visible: tile.delayed && tile.monitoring
                        color: "#ec281c12"
                        border.color: "#ffa95a"
                        radius: 8
                        width: Math.min(260, Math.max(0, tile.width - 16))
                        height: messageColumn.implicitHeight + 16
                        Column {
                            id: messageColumn
                            anchors.centerIn: parent
                            width: parent.width - 14
                            spacing: 5
                            Txt {
                                width: parent.width
                                horizontalAlignment: Text.AlignHCenter
                                wrapMode: Text.WordWrap
                                color: "#ffa95a"
                                text: app.t("Video delayed · Check connection")
                            }
                            Action {
                                visible: tile.canChooseQuality && tile.modelData.streams > 1 && tile.requestedQuality === "high"
                                anchors.horizontalCenter: parent.horizontalCenter
                                text: app.t("Prefer substream")
                                onClicked: tile.qualityPreference = "sub"
                            }
                        }
                    }

                    Action {
                        visible: tile.status !== "" && tile.status !== "Connecting…" && tile.status !== "Substream unavailable"
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: parent.height / 2 + 25
                        text: app.t("Retry")
                        onClicked: tile.refresh()
                    }

                }

            }

        }

        Rectangle {
            id: returnPanel
            visible: connected && !!app.returnPoint
            z: 3
            width: returnRow.implicitWidth + 10
            height: 44
            radius: 10
            color: app.panel
            border.color: app.line
            x: (solo >= 0 ? scene.width / 2 : wall.x + wall.width / 2) - width / 2
            y: (solo >= 0 ? footer.y - 12 : wall.y + wall.height - 12) - height
            Row {
                id: returnRow
                anchors.centerIn: parent
                spacing: 4
                Action {
                    id: returnButton
                    text: app.t("Return to playback") + "  " + app.time(app.returnPoint?.stamp || 0)
                    primary: true
                    onClicked: app.returnToPlayback()
                }
                Action {
                    text: "×"
                    Accessible.name: app.t("Dismiss return to playback")
                    flatStyle: true
                    onClicked: app.returnPoint = null
                }
            }
        }

        Rectangle {
            id: inspector

            enabled: solo < 0
            visible: connected && wall.expansion < 1 && drawer !== ""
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
                    visible: drawer === "Alerts" && !historyError
                    text: motionOnly ? app.t("Motion only") : app.t("All events")
                    primary: motionOnly
                    implicitHeight: 29
                    onClicked: motionOnly = !motionOnly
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
                        visible: cameras.length > 0
                        primary: onlyGrid
                        implicitHeight: 29
                        onClicked: onlyGrid = !onlyGrid
                    }

                    Caption {
                        visible: cameras.length > 0
                        Layout.fillWidth: true
                        horizontalAlignment: Text.AlignHCenter
                        text: app.calendarLocale.toString(new Date(day), "ddd, d MMM")
                    }

                    Action {
                        visible: !cameras.length
                        Layout.fillWidth: true
                        implicitHeight: 29
                        text: date(day) + "  ▾"
                        onClicked: dates.open()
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
                    text: !cameras.length ? app.message(historyError) : app.message(historyError) + " " +
                          (currentCoverage?.ranges ? app.t("Showing alarm recordings for cameras in the grid.") : app.t("Select a camera to search its alarm recordings."))
                }

                Action {
                    visible: !!historyError && cameras.length > 0 && !currentCoverage?.ranges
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
                        visible: !alertRows.length && !historyError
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
                        color: cardMouse.containsMouse ? hoveredFill : surface
                        radius: 8

                        Rectangle {
                            id: thumb

                            x: 8
                            y: 12
                            visible: !!alertCard.cam
                            width: visible ? Math.min(116, parent.width * 0.35) : 0
                            height: 72
                            color: field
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
                                color: modelData.level === 2 ? danger : alarm
                                font.family: "monospace"
                            }

                            Txt {
                                width: parent.width
                                elide: Text.ElideRight
                                text: alertCard.cam ? alertCard.cam.name : modelData.source || app.t("Surveillance event")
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
                            enabled: !!alertCard.cam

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
                            visible: !!alertCard.cam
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
                    readonly property color tint: job.status === "Failed" ? alarm : job.status === "Cancelled" ? muted : accentInk

                    width: ListView.view.width - 6
                    height: details.implicitHeight + 24
                    color: surface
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
                            color: line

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

            visible: connected && cameras.length > 0 && (solo < 0 || !app.hideSoloTimeline)
            anchors.left: parent.left
            anchors.leftMargin: rail.width * (1 - wall.expansion)
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: visible ? 172 : 0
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
                        onClicked: save.open(app, DesktopPicker.Video, app.t("Export %1").arg(cameras[active].name),
                                             "", app.t("MP4 video (*.mp4)"))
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
                    c.fillStyle = app.light ? "#e2eaf3" : "#202b39";
                    c.fillRect(0, 30, width, 40);
                    let step = [1000, 5000, 10000, 30000, 60000, 300000, 600000, 1.8e+06, 3.6e+06, 7.2e+06, 1.44e+07].find((n) => {
                        return n * width / span >= 68;
                    }) || 1.44e+07;
                    c.font = "12px monospace";
                    for (let t = day + Math.floor((viewStart - day) / step) * step; t < viewStart + span; t += step / 4) {
                        let x = Math.round(xAt(t)), major = (t - day) % step === 0;
                        c.fillStyle = major ? app.muted : app.line;
                        c.fillRect(x, major ? 23 : 30, 1, major ? 47 : 10);
                        if (major) {
                            c.fillStyle = app.muted;
                            c.fillText(time(t).slice(0, step < 60000 ? 8 : 5), x + 3, 17);
                        }
                    }
                    if (currentCoverage?.id && !currentCoverage.ranges) {
                        let row = timelineOrder.findIndex(i => cameras[i].id === currentCoverage.id);
                        if (row >= 0) {
                            c.fillStyle = recording;
                            c.fillRect(xAt(currentCoverage.stamp), 32 + row * 36 / timelineOrder.length, 3, 36 / timelineOrder.length);
                        }
                    }
                    for (let event of [false, true]) {
                        for (let e of visibleRows) {
                            let slot = timelineOrder.findIndex((i) => {
                                return cameras[i].id === e.id;
                            });
                            if (slot < 0 || !!e.event !== event || e.end < viewStart || e.start > viewStart + span)
                                continue;

                            c.fillStyle = event ? alarm : timelineOrder[slot] === active ? recording : otherRecording;
                            c.fillRect(xAt(e.start), 32 + slot * 36 / timelineOrder.length, Math.max(3, xAt(e.end) - xAt(e.start)), Math.max(1, 36 / timelineOrder.length - 1));
                        }
                    }
                    if (markOut > markIn) {
                        c.fillStyle = app.light ? "#505482cf" : "#608dbbfc";
                        c.fillRect(xAt(markIn), 24, xAt(markOut) - xAt(markIn), 50);
                        c.fillStyle = app.light ? "#305796" : "#b1d6ff";
                        for (let t of [markIn, markOut]) c.fillRect(xAt(t), 24, 2, 50)
                    }
                    if (now < viewStart + span) {
                        c.fillStyle = app.light ? "rgba(176,193,211,.4)" : "rgba(6,13,22,.55)";
                        c.fillRect(Math.max(0, xAt(now)), 30, width, 40);
                    }
                }

                Connections {
                    function onLightChanged() { bar.requestPaint() }
                    function onAccentChanged() { bar.requestPaint() }
                    function onTimelineOrderChanged() {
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
                    model: app.timelineOrder
                    delegate: Rectangle {
                        required property int index
                        required property int modelData
                        readonly property double edge: app.liveEdge(currentCoverage, cameras[modelData]?.id)
                        readonly property var feed: tiles.itemAt(modelData)
                        visible: !app.start && edge > 0 && now >= edge && now - edge < 15000 &&
                                 !!feed?.watching && feed.hasFrame && !!feed.mode && !feed.status
                        x: Math.max(0, bar.xAt(edge))
                        width: Math.max(0, Math.min(bar.width, bar.xAt(now)) - x)
                        y: 32 + index * 36 / timelineOrder.length
                        height: Math.max(1, 36 / timelineOrder.length - 1)
                        color: modelData === active ? recording : otherRecording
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

                Repeater {
                    id: flags
                    model: app.bookmarks.filter(b => b.id === track.camera?.id && b.stamp >= day && b.stamp < nextDay)
                    delegate: Item {
                        required property var modelData
                        readonly property real markerX: bar.xAt(modelData.stamp)
                        visible: markerX >= 0 && markerX <= bar.width
                        x: Math.round(markerX)
                        y: 20
                        z: 2
                        width: 2
                        height: 54
                        Rectangle {
                            anchors.fill: parent
                            color: app.flagColor
                        }
                        Canvas {
                            width: 14
                            height: 12
                            property color tint: app.flagColor
                            onTintChanged: requestPaint()
                            onPaint: {
                                const c = getContext("2d");
                                c.reset();
                                c.fillStyle = tint;
                                c.beginPath();
                                c.moveTo(0, 0);
                                c.lineTo(14, 0);
                                c.lineTo(10, 5);
                                c.lineTo(14, 10);
                                c.lineTo(0, 10);
                                c.fill();
                            }
                        }
                        MouseArea {
                            x: -3
                            y: -2
                            width: 18
                            height: 16
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            acceptedButtons: Qt.LeftButton | Qt.RightButton
                            ToolTip.visible: containsMouse
                            ToolTip.text: time(modelData.stamp) + "  ·  " + app.t("Right-click to remove bookmark")
                            onClicked: m => {
                                if (m.button === Qt.RightButton)
                                    app.editBookmark(modelData, true);
                                else
                                    app.playBookmark(modelData);
                            }
                        }
                    }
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
                    acceptedButtons: Qt.LeftButton | Qt.RightButton
                    onPressed: (m) => {
                        if (m.button !== Qt.LeftButton)
                            return;
                        origin = m.x;
                        markIn = 0;
                        markOut = 0;
                    }
                    onPositionChanged: (m) => {
                        // Motion within a single timestamp must also restart the timer.
                        deferPreview();
                        if (!(pressedButtons & Qt.LeftButton))
                            return ;

                        markIn = bar.at(Math.min(m.x, origin));
                        markOut = Math.min(now, bar.at(Math.max(m.x, origin)));
                    }
                    onReleased: (m) => {
                        if (m.button === Qt.RightButton) {
                            if (camera && bookmarksReady && containsMouse)
                                app.editBookmark({id: camera.id, stamp: Math.min(nextDay - 1, bar.at(m.x))});
                            return;
                        }
                        if (Math.abs(origin - m.x) < 4) {
                            markIn = 0;
                            markOut = 0;
                            seek(bar.at(m.x));
                        }
                    }
                    onWheel: (w) => {
                        deferPreview();
                        const horizontal = Math.abs(w.angleDelta.x) > Math.abs(w.angleDelta.y);
                        if (horizontal || (w.modifiers & Qt.ShiftModifier)) {
                            const delta = horizontal ? w.angleDelta.x : w.angleDelta.y;
                            bar.viewStart = Math.max(day, Math.min(nextDay - bar.span, bar.viewStart - delta * bar.span / 1200));
                            bar.requestPaint();
                            return;
                        }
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
                    color: accentInk
                    visible: !!currentCoverage?.id || visibleRows.some((e) => {
                        return !e.event;
                    })
                }

                Caption {
                    text: app.t("●  Event")
                    color: alarm
                    visible: visibleRows.some((e) => {
                        return e.event;
                    })
                }

                Caption {
                    text: app.t("No interval index")
                    visible: !visibleRows.length && !currentCoverage?.id
                }

                Item {
                    Layout.fillWidth: true
                }

                Caption {
                    text: app.t("Right-click to bookmark   ·   Drag to export   ·   J / L  ±10 s")
                    visible: footer.width > (app.language === "pl" ? 940 : 850)
                }

                Action {
                    id: bookmarkButton
                    text: app.t("Bookmarks")
                    enabled: bookmarksReady
                    flatStyle: true
                    implicitHeight: 26
                    onClicked: bookmarkPopup.open()

                    Popup {
                        id: bookmarkPopup
                        x: parent.width - width
                        y: -height - 6
                        width: 340
                        height: Math.min(360, 80 + Math.max(1, bookmarkList.count) * 55)
                        margins: 10
                        padding: 14
                        focus: true
                        background: Rectangle { radius: 10; color: panel; border.color: line }
                        contentItem: ColumnLayout {
                            Txt { text: app.t("Bookmarks"); font.weight: Font.DemiBold; font.pixelSize: 17 }
                            Caption {
                                Layout.fillWidth: true
                                text: app.t("Right-click the timeline to bookmark a moment.")
                                wrapMode: Text.WordWrap
                            }
                            ListView {
                                id: bookmarkList
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                clip: true
                                model: solo < 0 ? app.bookmarks : app.bookmarks.filter(b => b.id === track.camera?.id)
                                ScrollBar.vertical: ScrollBar {}
                                delegate: RowLayout {
                                    required property var modelData
                                    width: ListView.view.width - 8
                                    height: 55
                                    Action {
                                        Layout.fillWidth: true
                                        implicitHeight: 49
                                        id: bookmarkEntry
                                        readonly property string cameraName: cameras.find(c => c.id === modelData.id)?.name || ""
                                        readonly property string moment: date(modelData.stamp) + "  ·  " + time(modelData.stamp)
                                        Accessible.name: cameraName + " " + moment
                                        contentItem: Column {
                                            Txt { width: parent.width; elide: Text.ElideRight; text: bookmarkEntry.cameraName }
                                            Caption { text: bookmarkEntry.moment }
                                        }
                                        onClicked: app.playBookmark(modelData)
                                    }
                                    Action {
                                        text: "×"
                                        flatStyle: true
                                        Accessible.name: app.t("Remove bookmark")
                                        ToolTip.visible: hovered
                                        ToolTip.text: Accessible.name
                                        onClicked: app.editBookmark(modelData, true)
                                    }
                                }
                            }
                        }
                    }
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
            z: 3

            readonly property bool gap: track.settled && !!track.camera && recordingGap(track.camera.id, track.stamp)
            readonly property var photo: track.camera && track.stamp ? thumbnails[track.camera.id + "@" + track.stamp] : undefined

            visible: footer.visible && track.settled && track.stamp > 0
            x: Math.max(footer.x + 8, Math.min(footer.x + bar.x + track.mouseX - width / 2, app.width - width - 8))
            y: footer.y - height - 8
            width: 226
            height: 158
            color: panel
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
                    color: accentInk
                    font.family: "monospace"
                }

            }

        }

        Popup {
            id: dates

            readonly property bool logsOnly: !cameras.length && drawer === "Alerts"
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
                if (!logsOnly)
                    seek(hit ? hit.stamp : a);
            }

            x: logsOnly ? app.width - width - 10 : rail.width + 16
            y: logsOnly ? head.height + 92 : Math.max(6, app.height - footer.height - height - 4)
            width: 346
            height: logsOnly ? 340 : 378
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
                            enabled: !!info && (dates.logsOnly || gridIds.length > 0)
                            hoverEnabled: true
                            Accessible.name: date(a) + (events ? app.t(", recording and events") : recorded ? app.t(", recording") : "")
                            onClicked: dates.choose(a)
                            background: Item {
                                Rectangle {
                                    anchors.centerIn: parent
                                    width: 36
                                    height: 31
                                    radius: 9
                                    color: cell.hovered ? hoveredFill : cell.recorded ? selectedFill : "transparent"
                                    border.width: cell.events || cell.a === day || cell.visualFocus ? 2 : 0
                                    border.color: cell.events ? alarm : ink
                                }
                            }
                            contentItem: Txt {
                                text: new Date(cell.a).getDate()
                                font.weight: cell.recorded ? Font.DemiBold : Font.Normal
                                horizontalAlignment: Text.AlignHCenter
                                color: cell.recorded ? accentInk : muted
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
                    Caption { visible: !dates.logsOnly; text: app.t("●  Recording"); color: accentInk }
                    Caption { visible: !dates.logsOnly; text: app.t("◯  Events"); color: alarm; Layout.fillWidth: true }
                    Item { visible: dates.logsOnly; Layout.fillWidth: true }
                    Action {
                        text: app.t("Today")
                        implicitHeight: 26
                        onClicked: dates.browse(dates.monthStart(dates.today))
                    }
                }

                RowLayout {
                    visible: !dates.logsOnly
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

        DesktopPicker {
            id: save
            onSelected: path => enqueue(cameras[active], path, markIn, markOut)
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
                color: accentContrast
                text: dragging >= 0 ? cameras[dragging].name : ""
            }

        }

        HeaderButton {
            id: timelineToggle
            visible: soloBell.visible
            z: 4
            x: visible ? (tiles.itemAt(solo)?.controlsLeft || 0) : 0
            y: 10
            implicitHeight: 29
            text: app.hideSoloTimeline ? app.t("Show timeline") : app.t("Hide timeline")
            onClicked: app.hideSoloTimeline = !app.hideSoloTimeline
            drawIcon: c => {
                c.roundedRect(3, 3, 18, 18, 2, 2);
                c.moveTo(3, 16);
                c.lineTo(21, 16);
                const dy = app.hideSoloTimeline ? 2 : -2;
                c.moveTo(8, 10 + dy);
                c.lineTo(12, 10 - dy);
                c.lineTo(16, 10 + dy);
            }
            onTextChanged: contentItem.children[0].requestPaint()
        }

        NotificationBell {
            id: soloBell
            visible: solo >= 0 && wall.expansion === 1
            z: 4
            x: timelineToggle.x + timelineToggle.width + 6
            y: 10
            implicitHeight: 29
        }

        Rectangle {
            visible: !!notice && !app.readingNotifications
            z: 3
            anchors.horizontalCenter: parent.horizontalCenter
            y: peek.visible ? peek.y - height - 8 : returnPanel.visible && solo < 0 ?
                returnPanel.y - height - 8 : app.height - 225
            width: Math.min(scene.width - 48, message.implicitWidth + 28)
            height: Math.max(40, message.contentHeight + 20)
            radius: 8
            color: line
            border.color: noticeError ? app.danger : "transparent"

            Txt {
                id: message

                anchors.centerIn: parent
                width: parent.width - 28
                wrapMode: Text.Wrap
                text: app.message(notice)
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
                        c.fillStyle = accentContrast;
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

    component SettingSwitch: Switch {
        id: toggle
        padding: 0
        implicitWidth: 42
        implicitHeight: 30
        indicator: Rectangle {
            width: 42
            height: 24
            anchors.verticalCenter: parent.verticalCenter
            radius: 12
            color: toggle.checked ? accent : muted
            border.color: toggle.visualFocus ? ink : "transparent"
            Rectangle {
                width: 18
                height: 18
                radius: 9
                x: toggle.checked ? 21 : 3
                y: 3
                color: toggle.checked ? accentContrast : panel
                Behavior on x { NumberAnimation { duration: 100 } }
            }
        }
    }

    component SettingsTab: TabButton {
        id: tab
        contentItem: Txt {
            text: tab.text
            font.pixelSize: 13
            fontSizeMode: Text.HorizontalFit
            minimumPixelSize: 11
            horizontalAlignment: Text.AlignHCenter
            color: tab.checked ? accentInk : muted
            font.weight: Font.DemiBold
        }
        background: Item {
            Rectangle {
                width: parent.width
                height: 2
                anchors.bottom: parent.bottom
                color: tab.checked ? accent : "transparent"
            }
        }
    }

    component ModelChoice: Action {
        Layout.fillWidth: true
        Layout.preferredWidth: 1
        leftPadding: 2
        rightPadding: 2
        enabled: !modelStore.job
        Accessible.checkable: true
        Accessible.checked: primary
    }

    component ModelLibrary: ColumnLayout {
        id: library
        signal back()
        spacing: 8
        Txt {
            text: app.t("Model library")
            font.pixelSize: 21
            font.weight: Font.DemiBold
        }
        RowLayout {
            Layout.fillWidth: true
            Repeater {
                model: ["YOLOv8", "YOLO11", "YOLO26"]
                ModelChoice {
                    required property string modelData
                    text: modelData
                    primary: modelStore.family === text.toLowerCase()
                    onClicked: modelStore.family = text.toLowerCase()
                }
            }
        }
        RowLayout {
            Layout.fillWidth: true
            Repeater {
                model: ["n", "s", "m", "l", "x"]
                ModelChoice {
                    required property string modelData
                    text: modelData.toUpperCase()
                    primary: modelStore.variant === modelData
                    onClicked: modelStore.variant = modelData
                }
            }
        }
        Caption {
            Layout.fillWidth: true
            text: app.t("N is fastest. Larger models use more CPU and memory.")
            wrapMode: Text.WordWrap
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: app.line }
        RowLayout {
            Layout.fillWidth: true
            Txt {
                Layout.fillWidth: true
                text: app.t("Input resolution")
                font.weight: Font.DemiBold
            }
            Action {
                text: "−"
                Accessible.name: app.t("Decrease resolution")
                enabled: !modelStore.job && modelStore.size > 320
                autoRepeat: true
                onClicked: modelStore.size -= 32
            }
            Txt {
                Layout.preferredWidth: 95
                horizontalAlignment: Text.AlignHCenter
                text: modelStore.size + " × " + modelStore.size
                color: app.accentInk
            }
            Action {
                text: "+"
                Accessible.name: app.t("Increase resolution")
                enabled: !modelStore.job && modelStore.size < 2048
                autoRepeat: true
                onClicked: modelStore.size += 32
            }
        }
        RowLayout {
            Layout.fillWidth: true
            Repeater {
                model: [320, 640, 960, 1280, 1920]
                ModelChoice {
                    required property int modelData
                    text: modelData
                    primary: modelStore.size === modelData
                    onClicked: modelStore.size = modelData
                }
            }
        }
        Rectangle {
            Layout.fillWidth: true
            Layout.fillHeight: true
            color: app.surface
            radius: 8
            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 10
                spacing: 4
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        text: modelStore.file
                        font.weight: Font.DemiBold
                    }
                    Caption {
                        color: app.accentInk
                        text: modelStore.cached ? app.t("Installed") : modelStore.megabytes
                    }
                }
                Caption {
                    Layout.fillWidth: true
                    color: modelStore.error || modelStore.needsUv ? app.danger : app.muted
                    wrapMode: Text.WordWrap
                    text: modelStore.job ? app.t(modelStore.phase) +
                              (modelStore.phase === "Downloading" ? "  " + modelStore.percent + "%" : "") :
                          modelStore.error ? app.t(modelStore.error) :
                          modelStore.cached ? app.t("Ready to use offline.") :
                          modelStore.needsUv ? app.t("Custom sizes need uvx. Install uv or choose 640 px.") :
                          modelStore.size === 640 ? app.t("Direct ONNX download from Ultralytics on GitHub. No Python required.") :
                          app.t("Downloads weights and runs uvx locally. The first export downloads several hundred MB of tools.")
                }
                Rectangle {
                    visible: !!modelStore.job
                    Layout.fillWidth: true
                    height: 5
                    radius: 3
                    color: app.line
                    Rectangle {
                        height: parent.height
                        radius: 3
                        color: app.accentInk
                        width: parent.width * modelStore.percent / 100
                    }
                }
            }
        }
        Caption {
            text: app.t("Ultralytics license · AGPL-3.0 or Enterprise") + " ↗"
            color: app.accentInk
            font.underline: licenseLink.containsMouse
            MouseArea {
                id: licenseLink
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                hoverEnabled: true
                onClicked: Qt.openUrlExternally("https://www.ultralytics.com/license")
            }
        }
        RowLayout {
            Layout.fillWidth: true
            Action {
                text: app.t("Back")
                flatStyle: true
                onClicked: library.back()
            }
            Item { Layout.fillWidth: true }
            Action {
                text: modelStore.job ? app.t("Cancel") : modelStore.cached ? app.t("Use model") : app.t("Download")
                primary: !modelStore.job
                enabled: modelStore.phase !== "Cancelling" && !!modelStore.selected && !modelStore.needsUv
                onClicked: modelStore.job ? modelStore.cancel() : modelStore.fetch()
            }
        }
    }

    component SettingsPanel: Popup {
        id: settingsPopup

        property int limit: 4
        property bool hardware: true
        property bool keep: false
        property bool animate: true
        property bool timestamp: true
        property bool bitrate: false
        property bool share: false
        property bool control: false
        property bool audio: false
        property string quality: "auto"
        property string themeChoice: "dark"
        property string accentChoice: "green"
        property string selectedLanguage: "en"
        property string folder: ""
        property string modelFile: ""
        property int confidence: 40
        property bool gpu: false
        property bool libraryOpen: false
        onLibraryOpenChanged: if (libraryOpen) app.send({op: "modelList"})
        readonly property bool dirty: (app.connected && aliasField.text !== sessionName.text) || share !== app.mcpEnabled || control !== app.mcpControl ||
            folder !== app.snapshotDir || selectedLanguage !== app.language ||
            gpu !== app.yoloHardware || modelFile !== app.yoloModel || confidence !== app.yoloConfidence || classes.text.trim() !== app.yoloClasses ||
            limit !== app.parallelRequests || hardware !== app.hardwareAcceleration ||
            quality !== app.liveQuality || audio !== app.cameraAudio || animate !== app.animations || timestamp !== app.showTimestamp || bitrate !== app.showBitrate ||
            keep !== app.keepStreams || themeChoice !== app.themeName || accentChoice !== app.accentName

        property string mcpClient: "Claude Desktop"
        function clientConfig(client, executable) {
            if (client === "Codex")
                return '[mcp_servers.qvrplay]\ncommand = ' + JSON.stringify(executable) + '\nargs = ["--mcp"]\n';
            if (client === "OpenCode")
                return JSON.stringify({mcp: {servers: {qvrplay: {type: "local", command: [executable, "--mcp"]}}}}, null, 2);
            return JSON.stringify({mcpServers: {qvrplay: {command: executable, args: ["--mcp"]}}}, null, 2);
        }

        function openDetection() {
            open();
            settingsTabs.currentIndex = 2;
        }

        function apply() {
            let restart = hardware !== app.hardwareAcceleration;
            app.parallelRequests = limit;
            app.hardwareAcceleration = hardware;
            app.keepStreams = keep;
            app.animations = animate;
            app.showTimestamp = timestamp;
            app.showBitrate = bitrate;
            if (share !== app.mcpEnabled || control !== app.mcpControl)
                app.mcpFailed = false;
            app.mcpEnabled = share;
            app.mcpControl = share && control;
            app.cameraAudio = audio;
            app.liveQuality = quality;
            app.themeName = themeChoice;
            app.accentName = accentChoice;
            app.language = selectedLanguage;
            app.snapshotDir = folder;
            if (gpu !== app.yoloHardware || modelFile !== app.yoloModel || confidence !== app.yoloConfidence || classes.text.trim() !== app.yoloClasses) {
                for (const i of detector.feeds)
                    tiles.itemAt(i)?.clearDetections();
                if (!modelFile)
                    detector.feeds = [];
                if (gpu !== app.yoloHardware || modelFile !== app.yoloModel) {
                    detector.provider = "";
                    backend.releaseDetector();
                }
                app.yoloHardware = gpu;
                app.yoloModel = modelFile;
                app.yoloClasses = classes.text.trim();
                app.yoloConfidence = confidence;
            }
            if (app.connected) sessionName.text = aliasField.text.trim();
            app.saveSettings();
            if (restart && app.connected && !app.pausedAt)
                app.revision++;
            close();
        }

        anchors.centerIn: parent
        width: 388
        height: 474
        padding: 16
        modal: true
        focus: true
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside
        onAboutToShow: {
            folder = app.snapshotDir;
            libraryOpen = false;
            modelFile = app.yoloModel;
            classes.text = app.yoloClasses;
            confidence = app.yoloConfidence;
            gpu = app.yoloHardware;
            selectedLanguage = app.language;
            limit = app.parallelRequests;
            hardware = app.hardwareAcceleration;
            keep = app.keepStreams;
            animate = app.animations;
            timestamp = app.showTimestamp;
            bitrate = app.showBitrate;
            aliasField.text = sessionName.text;
            share = app.mcpEnabled;
            control = app.mcpControl;
            audio = app.cameraAudio;
            quality = app.liveQuality;
            themeChoice = app.themeName;
            accentChoice = app.accentName;
            settingsTabs.currentIndex = 0;
            app.previewSettings = settingsPopup;
        }
        onClosed: app.previewSettings = null
        Overlay.modal: Rectangle { color: "#99060a10" }
        background: Rectangle {
            color: panel
            radius: 14
            border.color: line
        }

        ColumnLayout {
            visible: !settingsPopup.libraryOpen
            anchors.fill: parent
            spacing: 8

            Txt {
                text: app.t("Settings")
                font.pixelSize: 21
                font.weight: Font.DemiBold
            }

            TabBar {
                id: settingsTabs
                Layout.fillWidth: true
                implicitHeight: 34
                background: Rectangle {
                    color: "transparent"
                    Rectangle { width: parent.width; height: 1; anchors.bottom: parent.bottom; color: line }
                }
                SettingsTab { text: app.t("General") }
                SettingsTab { text: app.t("Appearance") }
                SettingsTab { text: "YOLO" }
                SettingsTab { text: "MCP" }
                SettingsTab { text: app.t("About") }
            }

            ColumnLayout {
                visible: settingsTabs.currentIndex === 0
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 2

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
                        text: app.t("Live stream")
                        font.weight: Font.DemiBold
                        Layout.fillWidth: true
                    }
                    Repeater {
                        model: ["Auto", "High", "Sub"]
                        Action {
                            required property string modelData
                            text: app.t(modelData)
                            implicitHeight: 28
                            leftPadding: 9
                            rightPadding: 9
                            primary: settingsPopup.quality === modelData.toLowerCase()
                            Accessible.checkable: true
                            Accessible.checked: primary
                            onClicked: settingsPopup.quality = modelData.toLowerCase()
                        }
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        text: app.t("Hardware acceleration")
                        font.weight: Font.DemiBold
                        Layout.fillWidth: true
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Hardware acceleration")
                        enabled: !app.softwareOnly
                        checked: enabled && settingsPopup.hardware
                        onToggled: settingsPopup.hardware = checked
                    }
                }

                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    text: app.softwareOnly ? app.t("QVRPLAY_SOFTWARE forces CPU decoding for this session.") :
                          app.t("Use %1 for video decoding when available. Changing this restarts the visible streams.").arg(Qt.platform.os === "windows" ? "D3D11VA" : "VA-API / VDPAU")
                }

                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        text: app.t("Active camera audio")
                        font.weight: Font.DemiBold
                        Layout.fillWidth: true
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Active camera audio")
                        checked: settingsPopup.audio
                        onToggled: settingsPopup.audio = checked
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        text: app.t("Keep other feeds in fullscreen")
                        font.weight: Font.DemiBold
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Keep other feeds in fullscreen")
                        checked: settingsPopup.keep
                        onToggled: settingsPopup.keep = checked
                    }
                }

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
                DesktopPicker {
                    id: chooseFolder
                    onSelected: path => settingsPopup.folder = path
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
                        onClicked: chooseFolder.open(app, DesktopPicker.Folder, app.t("Choose snapshot folder"), settingsPopup.folder)
                    }
                    Action {
                        text: "×"
                        visible: !!settingsPopup.folder
                        Accessible.name: app.t("Clear snapshot folder")
                        onClicked: settingsPopup.folder = ""
                    }
                }
            }

            ColumnLayout {
                visible: settingsTabs.currentIndex === 1
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 4
                Txt {
                    text: app.t("Theme")
                    font.weight: Font.DemiBold
                    Layout.topMargin: 0
                }
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 12
                    Repeater {
                        model: ["dark", "light"]
                        delegate: Button {
                            id: themeCard
                            required property string modelData
                            readonly property bool night: modelData === "dark"
                            Layout.fillWidth: true
                            Layout.preferredWidth: 1
                            Layout.preferredHeight: 96
                            text: app.t(night ? "Dark" : "Light")
                            checked: settingsPopup.themeChoice === modelData
                            Accessible.checkable: true
                            Accessible.checked: checked
                            onClicked: settingsPopup.themeChoice = modelData
                            background: Rectangle {
                                radius: 10
                                color: themeCard.hovered ? hoveredFill : surface
                                border.width: themeCard.checked ? 2 : 1
                                border.color: themeCard.checked ? accentInk : line
                            }
                            contentItem: Column {
                                spacing: 4
                                topPadding: 3
                                Rectangle {
                                    width: parent.width - 16
                                    height: 60
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    radius: 5
                                    color: themeCard.night ? "#101620" : "#ffffff"
                                    Rectangle { x: 7; y: 7; width: 18; height: 8; radius: 2; color: accent }
                                    Repeater {
                                        model: 3
                                        Rectangle {
                                            required property int index
                                            x: 7; y: 23 + index * 11
                                            width: 28; height: 5; radius: 2
                                            color: themeCard.night ? "#435165" : "#c2cfdd"
                                        }
                                    }
                                    Grid {
                                        x: 42; y: 7; columns: 2; spacing: 3
                                        Repeater {
                                            model: 4
                                            Rectangle {
                                                required property int index
                                                width: (themeCard.width - 80) / 2
                                                height: 18; radius: 3
                                                color: themeCard.night ? "#2b384b" : "#e2eaf3"
                                                border.color: index === 0 ? accent : "transparent"
                                                border.width: 2
                                            }
                                        }
                                    }
                                    Rectangle { x: 42; y: 50; width: parent.width - 50; height: 4; radius: 2; color: accent }
                                }
                                Txt {
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    text: themeCard.text
                                    color: themeCard.checked ? accentInk : ink
                                    font.weight: Font.DemiBold
                                }
                            }
                        }
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Layout.topMargin: 4
                    Txt { text: app.t("Accent color"); font.weight: Font.DemiBold; Layout.fillWidth: true }
                    Txt { text: app.t(app.scheme.name); color: accentInk }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Repeater {
                        model: Object.keys(app.accents)
                        delegate: Button {
                            id: swatch
                            required property string modelData
                            Layout.fillWidth: true
                            Layout.preferredWidth: 1
                            Layout.preferredHeight: 38
                            padding: 4
                            Accessible.name: app.t(app.accents[modelData].name)
                            ToolTip.visible: hovered
                            ToolTip.text: Accessible.name
                            checked: settingsPopup.accentChoice === modelData
                            Accessible.checkable: true
                            Accessible.checked: checked
                            onClicked: settingsPopup.accentChoice = modelData
                            background: Rectangle {
                                radius: 10
                                color: swatch.hovered ? hoveredFill : "transparent"
                                border.width: 2
                                border.color: swatch.checked || swatch.visualFocus ? ink : "transparent"
                            }
                            contentItem: Rectangle {
                                radius: 7
                                color: app.accents[swatch.modelData].fill
                                Txt {
                                    anchors.centerIn: parent
                                    text: swatch.checked ? "✓" : ""
                                    font.pixelSize: 20
                                    font.bold: true
                                    color: accentContrast
                                }
                            }
                        }
                    }
                }
                Rectangle { Layout.fillWidth: true; height: 1; color: line }
                RowLayout {
                    Layout.fillWidth: true
                    Txt { text: app.t("Animate fullscreen"); Layout.fillWidth: true }
                    SettingSwitch {
                        Accessible.name: app.t("Animate fullscreen")
                        checked: settingsPopup.animate
                        onToggled: settingsPopup.animate = checked
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Txt { text: app.t("Show stream timestamp"); Layout.fillWidth: true }
                    SettingSwitch {
                        Accessible.name: app.t("Show stream timestamp")
                        checked: settingsPopup.timestamp
                        onToggled: settingsPopup.timestamp = checked
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Txt { text: app.t("Show video bitrate"); Layout.fillWidth: true }
                    SettingSwitch {
                        Accessible.name: app.t("Show video bitrate")
                        checked: settingsPopup.bitrate
                        onToggled: settingsPopup.bitrate = checked
                    }
                }
            }

            ColumnLayout {
                visible: settingsTabs.currentIndex === 2
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 7
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        text: app.t("Local object detection")
                        font.weight: Font.DemiBold
                    }
                    Action {
                        text: modelStore.job ? app.t("Downloading") + "…" : app.t("Get models…")
                        primary: !settingsPopup.modelFile
                        onClicked: settingsPopup.libraryOpen = true
                    }
                }
                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    text: app.t("Apply the model, then right-click a feed and choose Enable YOLO.")
                }
                DesktopPicker {
                    id: modelPicker
                    onSelected: path => settingsPopup.modelFile = path
                }
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        elide: Text.ElideMiddle
                        text: settingsPopup.modelFile || app.t("No model selected")
                        ToolTip.visible: modelHover.hovered && truncated
                        ToolTip.text: text.replace(/</g, "&lt;")
                        HoverHandler { id: modelHover }
                    }
                    Action {
                        text: app.t("Choose…")
                        onClicked: modelPicker.open(app, DesktopPicker.Model, app.t("Choose YOLO model"),
                                                    settingsPopup.modelFile, "ONNX (*.onnx)")
                    }
                    Action {
                        visible: !!settingsPopup.modelFile
                        text: "×"
                        Accessible.name: app.t("Clear model")
                        onClicked: settingsPopup.modelFile = ""
                    }
                }
                Rectangle { Layout.fillWidth: true; height: 1; color: line }
                Txt { text: app.t("Object labels (optional)"); font.weight: Font.DemiBold }
                TextField {
                    id: classes
                    Layout.fillWidth: true
                    implicitHeight: 34
                    padding: 8
                    maximumLength: 1024
                    color: app.ink
                    placeholderTextColor: app.muted
                    placeholderText: app.t("All labels, or e.g. person, car, dog")
                    Accessible.name: app.t("Object labels (optional)")
                    background: Rectangle {
                        color: app.field
                        radius: 7
                        border.color: classes.activeFocus ? app.accentInk : app.line
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        text: app.t("Minimum confidence")
                        font.weight: Font.DemiBold
                        Layout.fillWidth: true
                    }
                    Txt { color: accentInk; text: settingsPopup.confidence + "%" }
                }
                Slider {
                    id: threshold
                    Layout.fillWidth: true
                    from: 5
                    to: 95
                    stepSize: 5
                    value: settingsPopup.confidence
                    Accessible.name: app.t("Minimum confidence")
                    onMoved: settingsPopup.confidence = Math.round(value)
                    background: Rectangle {
                        x: threshold.leftPadding
                        y: (threshold.height - height) / 2
                        width: threshold.availableWidth
                        height: 5
                        radius: 3
                        color: app.line
                        Rectangle { width: parent.width * threshold.visualPosition; height: 5; radius: 3; color: app.accentInk }
                    }
                    handle: Rectangle {
                        width: 18
                        height: 18
                        radius: 9
                        color: app.accentInk
                        x: threshold.leftPadding + (threshold.availableWidth - width) * threshold.visualPosition
                        y: (threshold.height - height) / 2
                    }
                }
                RowLayout {
                    visible: Qt.platform.os === "linux"
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        text: app.t("Try GPU inference (experimental)")
                        font.weight: Font.DemiBold
                        wrapMode: Text.WordWrap
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Try GPU inference (experimental)")
                        checked: settingsPopup.gpu
                        onToggled: settingsPopup.gpu = checked
                    }
                }
                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    readonly property bool active: detector.provider !== "" &&
                        settingsPopup.gpu === app.yoloHardware && settingsPopup.modelFile === app.yoloModel
                    color: active ? app.accentInk : app.muted
                    text: active ? detector.status + " · " + detector.latency + " ms" :
                          settingsPopup.gpu ? app.t("AMD MIGraphX on Linux. Detection uses the CPU during setup or if the GPU is unavailable.") :
                          app.t("Local CPU inference with ONNX Runtime 1.20+. Video decoding is independent.")
                }
                Item { Layout.fillHeight: true }
            }

            ColumnLayout {
                visible: settingsTabs.currentIndex === 3
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 6
                Field {
                    id: aliasField
                    visible: app.connected
                    maximumLength: 128
                    placeholderText: app.t("Session name (optional)")
                    onAccepted: if (settingsPopup.dirty) settingsPopup.apply()
                }
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        text: app.t("Local MCP access")
                        font.weight: Font.DemiBold
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Local MCP access")
                        checked: settingsPopup.share
                        onToggled: {
                            settingsPopup.share = checked;
                            if (!checked) settingsPopup.control = false;
                        }
                    }
                }
                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    text: app.t("While signed in, apps running as you can read cameras, events, bookmarks and live or recorded images. An AI client may send them to its provider.")
                }
                RowLayout {
                    Layout.fillWidth: true
                    enabled: settingsPopup.share
                    Txt {
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        text: app.t("Allow viewer control")
                        font.weight: Font.DemiBold
                    }
                    SettingSwitch {
                        Accessible.name: app.t("Allow viewer control")
                        checked: settingsPopup.control
                        onToggled: settingsPopup.control = checked
                    }
                }
                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    text: app.t("Agents can also select cameras, seek, zoom, pan and add local bookmarks.")
                }
                Item { Layout.fillHeight: true }
                Caption {
                    Layout.fillWidth: true
                    wrapMode: Text.WordWrap
                    color: app.mcpFailed ? app.danger : app.accentInk
                    text: app.mcpFailed ? app.t("MCP could not start. Check for another viewer.") :
                          !app.mcpEnabled ? app.t("MCP is off") : !app.connected ? app.t("MCP starts after sign-in") :
                          app.mcpControl ? app.t("MCP active · Viewer control") : app.t("MCP active · Read only")
                }
                RowLayout {
                    Layout.fillWidth: true
                    Repeater {
                        model: ["Claude Desktop", "OpenCode", "Codex"]
                        Action {
                            required property string modelData
                            Layout.fillWidth: true
                            text: modelData
                            primary: settingsPopup.mcpClient === modelData
                            Accessible.checkable: true
                            Accessible.checked: primary
                            onClicked: settingsPopup.mcpClient = modelData
                        }
                    }
                }
                Action {
                    Layout.fillWidth: true
                    text: app.t("Copy MCP client configuration")
                    onClicked: backend.copyText(settingsPopup.clientConfig(settingsPopup.mcpClient, backend.executable()))
                }
            }

            ColumnLayout {
                visible: settingsTabs.currentIndex === 4
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 12
                Item { Layout.fillHeight: true }
                Brand { Layout.alignment: Qt.AlignHCenter }
                Txt {
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: app.buildVersion
                    color: app.accentInk
                    wrapMode: Text.WrapAnywhere
                }
                Caption {
                    id: buildDetailsText
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: backend.buildDetails()
                    wrapMode: Text.WrapAnywhere
                    lineHeight: 1.4
                }
                RowLayout {
                    Layout.alignment: Qt.AlignHCenter
                    Action {
                        text: app.t("Copy build info")
                        onClicked: backend.copyText("QVR Play " + app.buildVersion + "\n" + buildDetailsText.text)
                    }
                    Action {
                        text: "GitHub"
                        onClicked: Qt.openUrlExternally("https://github.com/lsiudut/qvrplay")
                    }
                }
                Item { Layout.fillHeight: true }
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
        ModelLibrary {
            anchors.fill: parent
            visible: settingsPopup.libraryOpen
            onBack: settingsPopup.libraryOpen = false
        }
    }

    component Meter: Caption {
        required property real fraction
        height: 36
        bottomPadding: 5
        color: app.ink
        fontSizeMode: Text.HorizontalFit
        minimumPixelSize: 10
        Rectangle {
            y: 27
            width: parent.width
            height: 3
            radius: 1.5
            color: app.line
            Rectangle {
                width: parent.width * Math.max(0, Math.min(1, fraction))
                height: parent.height
                radius: parent.radius
                color: !resourceButton.checked && fraction < 0.1 ? app.alarm : app.accent
            }
        }
    }

    component HeaderButton: Action {
        id: button
        required property var drawIcon
        property color iconColor: primary ? app.accentContrast : app.ink
        implicitWidth: 36
        implicitHeight: 36
        padding: 0
        leftPadding: 0
        rightPadding: 0
        Accessible.name: text
        ToolTip.visible: hovered && !pressed
        ToolTip.delay: 450
        ToolTip.text: text

        contentItem: Item {
            Canvas {
                anchors.centerIn: parent
                width: 24
                height: 24
                property color stroke: button.iconColor
                onStrokeChanged: requestPaint()
                onPaint: {
                    const c = getContext("2d");
                    c.reset();
                    c.strokeStyle = stroke;
                    c.lineWidth = 1.7;
                    c.lineJoin = "round";
                    c.lineCap = "round";
                    c.beginPath();
                    button.drawIcon(c);
                    c.stroke();
                }
            }
        }
    }

    component SettingsButton: HeaderButton {
        text: app.t("Settings")
        drawIcon: c => {
            c.translate(12, 12);
            for (let i = 0; i < 8; ++i) {
                c.lineTo(7.7, -2.2);
                c.lineTo(10, -1.5);
                c.lineTo(10, 1.5);
                c.lineTo(7.7, 2.2);
                c.rotate(Math.PI / 4);
            }
            c.closePath();
            c.moveTo(3.4, 0);
            c.arc(0, 0, 3.4, 0, 2 * Math.PI);
        }
    }

    component NotificationBell: HeaderButton {
        id: bell
        property alias popup: historyPopup
        primary: historyPopup.visible
        text: app.t("Notifications")
        Accessible.description: app.unread ? app.t("New notifications") : ""
        ToolTip.visible: hovered && !historyPopup.visible
        onClicked: historyPopup.visible ? historyPopup.close() : historyPopup.open()
        onVisibleChanged: if (!visible && historyPopup.visible) historyPopup.close()
        drawIcon: c => {
            c.moveTo(12, 3);
            c.lineTo(12, 4.5);
            c.moveTo(4.5, 17);
            c.bezierCurveTo(8, 13, 4, 4.5, 12, 4.5);
            c.bezierCurveTo(20, 4.5, 16, 13, 19.5, 17);
            c.closePath();
            c.moveTo(10, 19.5);
            c.quadraticCurveTo(12, 22, 14, 19.5);
        }
        Rectangle {
            visible: app.unread
            anchors.right: parent.right
            anchors.rightMargin: 2
            anchors.verticalCenter: parent.verticalCenter
            anchors.verticalCenterOffset: -8
            width: 11
            height: 11
            radius: 6
            color: "#ff485e"
            border.width: 1.5
            border.color: app.panel
        }

        Popup {
            id: historyPopup
            x: bell.width - width
            y: bell.height + 7
            width: app.connected ? 410 : 386
            height: app.connected ? Math.min(app.height - 80, 490) : 400
            margins: 10
            padding: 14
            focus: true
            closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutsideParent
            onAboutToShow: {
                app.readingNotifications = true;
                app.unread = false;
                app.notice = "";
                logRows.positionViewAtBeginning();
            }
            onClosed: app.readingNotifications = false
            background: Rectangle {
                color: app.panel
                border.color: app.line
                radius: 13
            }
            contentItem: ColumnLayout {
                spacing: 10
                RowLayout {
                    Layout.fillWidth: true
                    Txt {
                        Layout.fillWidth: true
                        text: app.t("Notifications")
                        font.pixelSize: 18
                        font.weight: Font.DemiBold
                    }
                    Action {
                        visible: !!app.notificationPath
                        text: app.t("Log folder")
                        implicitHeight: 30
                        onClicked: backend.showFolder(app.notificationPath)
                    }
                    Action {
                        text: "×"
                        Accessible.name: app.t("Close")
                        flatStyle: true
                        onClicked: historyPopup.close()
                    }
                }
                ListView {
                    id: logRows
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 6
                    model: historyPopup.visible ? app.notifications : []
                    ScrollBar.vertical: ScrollBar {}
                    Caption {
                        anchors.centerIn: parent
                        visible: !logRows.count
                        text: app.t("No notifications yet")
                    }
                    delegate: Rectangle {
                        required property var modelData
                        readonly property color tint: modelData.error ? app.danger : app.accentInk
                        width: logRows.width - 9
                        height: details.implicitHeight + 20
                        radius: 9
                        color: app.surface
                        ColumnLayout {
                            id: details
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.top: parent.top
                            anchors.margins: 10
                            spacing: 5
                            RowLayout {
                                Rectangle { width: 7; height: 7; radius: 4; color: tint }
                                Caption {
                                    Layout.fillWidth: true
                                    elide: Text.ElideRight
                                    color: tint
                                    text: [app.t(modelData.error ? "Error" : "Info"), app.t(modelData.area),
                                           modelData.camera].filter(Boolean).join("  ·  ")
                                }
                                Caption {
                                    text: (modelData.count > 1 ? "×" + modelData.count + "   " : "") +
                                          Qt.formatDateTime(new Date(modelData.at), "yyyy-MM-dd  HH:mm:ss")
                                }
                            }
                            TextEdit {
                                Layout.fillWidth: true
                                text: app.message(modelData.text)
                                readOnly: true
                                selectByMouse: true
                                wrapMode: TextEdit.Wrap
                                color: app.ink
                                selectionColor: app.scheme.text
                                selectedTextColor: "white"
                                font.pixelSize: 14
                            }
                        }
                    }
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
            color: ctrl.primary ? accentContrast : ink
            horizontalAlignment: Text.AlignHCenter
        }

        background: Rectangle {
            radius: 7
            color: ctrl.primary ? (ctrl.hovered ? Qt.tint(accent, "#40ffffff") : accent) : ctrl.hovered ? hoveredFill : ctrl.flatStyle ? "transparent" : buttonFill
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
        selectedTextColor: "white"
        selectionColor: scheme.text
        onAccepted: app.login()

        background: Rectangle {
            radius: 7
            color: field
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
                        color: index === 3 ? scheme.text : accentContrast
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
