    Test.TestEvent {
        id: pointerEvents
    }

    // Keep moving vertically within a single timestamp for longer than the
    // debounce period. No timeline request should start until we stop.
    property int hoverStarts: 0
    onPreviewTokenChanged: {
        if (previewToken && hoverRequest) {
            hoverStarts++;
            if (motion.running) {
                console.error("Preview while pointer was moving");
                Qt.exit(2);
            }
        }
    }
    Timer {
        id: motion
        property int step: 0
        interval: 110
        repeat: true
        onTriggered: {
            pointerEvents.mouseMove(track, track.width * 0.42, 40 + (++step), 1, Qt.NoButton, Qt.NoModifier);
            if (step === 6) stop();
        }
    }

    // Sample the actual video sink through the handoff, including the
    // interval where replay is decoding the preceding keyframe.
    Timer {
        id: continuity
        property double last: 0
        interval: 16
        repeat: true
        onTriggered: {
            const stamp = backend.frameTime(tiles.itemAt(1).token);
            if (stamp < last) {
                console.error("FAIL blank or backwards frame on resume");
                Qt.exit(2);
            }
            last = stamp;
        }
    }

    property bool sawExpansion: false
    property bool sawRetraction: false
    Connections {
        target: wall
        function onExpansionChanged() {
            if (wall.expansion > 0 && wall.expansion < 1) {
                if (solo >= 0)
                    sawExpansion = true;
                else
                    sawRetraction = true;
            }
        }
    }

    property bool sawProgress: false
    Connections {
        function onEventReady(data) {
            let e = JSON.parse(data);
            if (e.type === "progress" && downloads[2] && e.token === downloads[2].token && e.bytes > 0 && !e.finishing)
                sawProgress = true;
        }

        target: backend
    }

    Timer {
        property int stage: -3
        property int qualityStep: 0
        property int alarmStep: 0
        property int drawingStep: 0
        property double alarmStamp: 0
        property int zoomToken: 0
        property int peerToken: 0
        property double peerStamp: 0
        property double beforeStep: 0
        property string dir: OUTPUT_DIR

        function clickReview(i) {
            const button = review.children[i];
            check(button.visible && button.enabled, "Playback button always available");
            pointerEvents.mouseClick(button, button.width / 2, button.height / 2, Qt.LeftButton, Qt.NoModifier, 1);
        }

        function checkHeaderButtons() {
            for (const button of [loginBell, loginSettingsButton, alertsButton, downloadsButton,
                                  fullscreenButton, gridBell, gridSettingsButton, disconnectButton]) {
                check(button.width === 36 && button.height === 36, "Fixed toolbar size: " + button.text);
                check(button.Accessible.name && button.ToolTip.text === button.Accessible.name,
                      "Named toolbar icon: " + button.text);
            }
        }

        function checkHealth() {
            const h = tiles.itemAt(0).health;
            check(cameraList.itemAtIndex(0).health === h && h.stateName === "Connected", "Initial camera status");
            const t = Date.now();
            h.update("Unknown", [], t);
            h.update("Connected", [], t);
            check(!h.count && !h.warning, "Missing status isn't a dropout");
            for (let i = 0; i < 3; i++) {
                h.update("Inactive", [], t);
                check(h.inactive, "Inactive camera");
                h.update("Connecting", [], t);
                h.update("Connected", [], t);
            }
            check(h.count === 3 && !h.unstable, "No warning at three reconnects");
            const events = [1,2,3,4].map(k => ({key:k, stamp:t-k}));
            h.update("Connected", events, t);
            h.update("Connected", events, t);
            check(h.unstable && h.count === 4, "Overlapping log pages and polls count once");
            h.update("Connected", [], t + 3600000);
            check(!h.count && !h.warning, "Expire old recoveries");
            const tile = tiles.itemAt(0);
            check(!tile.audible, "Audio off by default");
            app.cameraAudio = true;
            check(tile.audible === tile.token && !tiles.itemAt(1).audible, "Only active camera audible");
            tile.resetMonitor();
            tile.observeFrame(1000, 100);
            tile.observeFrame(5000, 100);
            check(tile.delayed && !tile.audible, "Frozen feed warns and mutes");
            tile.observeFrame(5100, 200);
            check(!tile.delayed && tile.audible, "Feed recovered");
            for (let i = 1; i <= 6; i++)
                tile.observeFrame(5100 + i * 1000, 200 + i * 500);
            check(tile.delayed, "Slow delivery warns even with moving video");
            tile.resetMonitor();
            app.cameraAudio = false;
            const label = tile.mode;
            for (let i = 0; i < 4; i++) {
                tile.streamEvent({error: "Disconnected"});
                tile.streamEvent({error: "Retry failed"});
                tile.streamEvent({label: label});
            }
            check(h.count === 4 && h.unstable, "Count recovered live feeds, not retry attempts");
            h.update("Connected", [], t + 3601000);
        }

        function checkTimelineTail() {
            const demoIndex = indexEntries;
            indexEntries = []; // Isolate recorder metadata from the synthetic daily index.
            const a = cameras[1].id, b = cameras[2].id;
            const cutoff = now - 120000;
            const previous = {day: day, stamp: cutoff - 10000, id: a, event: true, ranges: [
                {id: a, start: cutoff - 10000, end: now - 10000},
                {id: b, start: cutoff - 8000, end: cutoff + 9000},
                {id: b, start: cutoff - 7000, end: cutoff - 1000, event: true}
            ]};
            const update = {day: cutoff, stamp: cutoff, id: b, until: now - 4000, ranges: [
                {id: a, start: cutoff, end: now - 4000},
                {id: b, start: cutoff + 2000, end: now - 9000},
                {id: b, start: now - 6000, end: now - 4000, event: true}
            ]};
            mergeTimeline(previous, update);
            checkedDays = [update];
            check(currentCoverage.stamp === previous.stamp && currentCoverage.event &&
                  currentCoverage.ranges.length === 5 && !recordingGap(a, cutoff - 1) &&
                  recordingGap(b, cutoff + 1), "Merge overlap, preserve early footage and new gaps");
            check(liveEdges.itemAt(0).visible && liveEdges.itemAt(0).width > 0 &&
                  !liveEdges.itemAt(1).visible, "Extend only a current, continuous live interval");
            indexEntries = demoIndex;
            checkedDays = [];
        }

        function check(ok, label) {
            if (!ok) {
                console.error("FAIL", label, failure, notice);
                Qt.exit(2);
            }
        }

        function findControl(panel, name) {
            name = app.t(name);
            function find(item) {
                for (let child of item.children) {
                    if (child.checked !== undefined && (child.text === name || child.Accessible.name === name))
                        return child;
                    let hit = find(child);
                    if (hit)
                        return hit;
                }
                return null;
            }
            let button = find(panel.contentItem);
            if (!button) {
                check(false, "Missing control " + name);
                return;
            }
            return button;
        }

        function clickControl(panel, name) {
            const button = findControl(panel, name);
            pointerEvents.mouseClick(button, button.width / 2, button.height / 2, Qt.LeftButton, Qt.NoModifier, 1);
        }

        function checkThemeCards() {
            const dark = findControl(gridSettings, "Dark");
            const light = findControl(gridSettings, "Light");
            check(dark.visible && light.visible && dark.width > 140 &&
                  Math.abs(dark.width - light.width) <= 1 &&
                  Math.abs(dark.contentItem.width - light.contentItem.width) <= 1,
                  "Equal theme preview sizes");
        }

        function tryAccount(name) {
            disconnectButton.clicked();
            host.text = name + ".invalid";
            user.text = name;
            password.text = "demo";
            login();
        }

        interval: 1700
        repeat: true
        running: true
        onTriggered: {
            if (stage >= 36) {
                if (stage === 36) {
                    check(connected && cameras.length === 1 && cameras[0].name === "Entrance" &&
                          historyError === "Surveillance logs are unavailable for this account.",
                          "Streaming channels available without management or logs");
                    check(bookmarksReady && !bookmarks.length, "No cross-account bookmarks");
                    select(0);
                } else if (stage === 37) {
                    check(tiles.itemAt(0).hasFrame, "Restricted viewer can watch live");
                    seek(Date.now() - 60000);
                } else if (stage === 38) {
                    check(tiles.itemAt(0).hasFrame && tiles.itemAt(0).mode.startsWith("Replay"),
                          "Restricted viewer can play recordings");
                    tryAccount("logs");
                } else if (stage === 39 || stage === 43) {
                    check(connected && !cameras.length && !tiles.count && active === -1 &&
                          !historyEnd && !healthToken && !rail.visible, "Signed in without discovery");
                    drawer = "Alerts";
                } else if (stage === 40) {
                    check(alertRows.length === 1 && alertRows[0].source === "Gate" &&
                          alertRows[0].id === null && !previewToken, "Read-only logs without cameras");
                    scene.grabToImage(image => check(image.saveToFile(dir + "/logs-only.png"), "Read-only alerts screenshot"));
                } else if (stage === 41) {
                    check(!footer.visible && !notice, "No playback controls or previous session notice");
                    dates.open();
                    const yesterday = midnight(now, -1);
                    dates.browse(dates.monthStart(yesterday));
                    const cell = calendarCells.itemAt(dates.firstColumn + new Date(yesterday).getDate() - 1);
                    check(cell.enabled, "Log date picker needs no active camera");
                    cell.clicked();
                } else if (stage === 42) {
                    check(!dates.visible && !app.start && !scanning && alertRows.length === 1 &&
                          alertRows[0].start === midnight(now, -1), "Read older alerts without playback");
                    tryAccount("empty");
                } else if (stage === 44) {
                    check(connected && !alertRows.length && historyError === "Surveillance logs are unavailable for this account.",
                          "Camera list empty and logs denied");
                    tryAccount("slow");
                } else if (stage < 49) {
                    check(busy && !connectAction.enabled, "Block accidental cancellation");
                } else if (stage === 49) {
                    check(busy && connectAction.enabled && loginSeconds >= 3, "Allow cancellation after 3s");
                    connectAction.clicked();
                } else if (stage === 50) {
                    check(!connected && !busy && !failure, "Cancelled sign-in returns to form");
                    host.text = "rejected.invalid";
                    password.text = "demo";
                    login();
                } else {
                    check(!connected && !busy && !!failure && loginWindow.visible, "Invalid login still rejected");
                    check(unread && notifications[0].text === failure, "Login failure recorded");
                    loginBell.clicked();
                    check(loginBell.popup.visible && !unread, "History available on login");
                    Qt.callLater(() => loginBell.popup.contentItem.parent.grabToImage(image => {
                        check(image.saveToFile(dir + "/login-notifications.png"), "Login history screenshot");
                        Qt.quit();
                    }));
                }
                stage++;
                return;
            }
            if (stage === -3) {
                check(!unread && notifications.some(r => r.text === "Snapshot saved"), "Restored history starts read");
                loginWindow.showFullScreen();
                stage++;
                return;
            }
            if (stage === -2) {
                check(!app.visible && loginWindow.visibility === Window.Windowed &&
                      loginWindow.width === 414 && loginWindow.height === 576 &&
                      loginWindow.minimumWidth === loginWindow.maximumWidth &&
                      loginWindow.minimumHeight === loginWindow.maximumHeight &&
                      !(loginWindow.flags & Qt.WindowMaximizeButtonHint), "Fixed login window");
                setRecents([{host: "alpha.invalid", user: "viewer"}, {host: "beta.invalid:8443", user: "operator", parallel: 2}]);
                check(parallelRequests === 4 && host.text === "alpha.invalid" && user.text === "viewer" && !password.text, "Recent prefill");
                password.text = "discard";
                Qt.callLater(() => pointerEvents.mouseClick(recentButton, 25, 16, Qt.LeftButton, Qt.NoModifier, 1));
                stage++;
                return;
            }
            if (stage === -1) {
                check(recentMenu.opened, "Recorder dropdown");
                recentList.grabToImage((image) => {
                    check(image.saveToFile(dir + "/recent.png"), "Recorder menu screenshot");
                    pointerEvents.mouseClick(recentList, 56, 76, Qt.LeftButton, Qt.NoModifier, 1);
                    check(parallelRequests === 2 && host.text === "beta.invalid:8443" && user.text === "operator" && !password.text, "Choose recorder");
                    setRecents([], "beta.invalid:8443");
                    check(!user.text && !host.text && !password.text, "Forget recorder");
                    loginScene.grabToImage((r) => {
                        check(r.saveToFile(dir + "/login.png"), "Login screenshot");
                        host.text = "demo.invalid";
                        user.text = "Demo";
                        password.text = "demo";
                        loginSettingsButton.clicked();
                        loginSettings.contentChildren[0].grabToImage(image => {
                            check(image.saveToFile(dir + "/settings.png"), "Settings screenshot");
                            check(loginSettings.opened && loginSettings.limit === 4, "Login settings");
                            clickControl(loginSettings, "High");
                            check(loginSettings.quality === "high" && app.liveQuality === "auto", "Quality waits for Apply");
                            clickControl(loginSettings, "Sub");
                            check(loginSettings.quality === "sub", "Select substream");
                            clickControl(loginSettings, "Auto");
                            if (!softwareOnly)
                                clickControl(loginSettings, "Hardware acceleration");
                            for (let n = 0; n < 3; n++)
                                clickControl(loginSettings, "Decrease parallel requests");
                            clickControl(loginSettings, "Polski");
                            loginSettings.folder = dir;
                            check(app.language === "en", "Language waits for Apply");
                            clickControl(loginSettings, "Apply");
                            check(loginSettingsButton.text === "Ustawienia" && password.placeholderText === "Hasło" &&
                                  app.message("Replay open returned HTTP 503").includes("błąd HTTP 503") &&
                                  app.date(new Date(2026, 0, 3).getTime()).includes("sty"), "Polish login, errors and dates");
                            check(!loginSettings.visible && parallelRequests === 1 && (softwareOnly || !hardwareAcceleration), "Apply login settings");
                            loginScene.grabToImage(image => {
                                check(image.saveToFile(dir + "/login-pl.png"), "Polish login screenshot");
                                login();
                            });
                        });
                    });
                });
                stage++;
                return ;
            }
            if (stage === 12) {
                check(!connected && !app.visible && loginWindow.visibility === Window.Windowed &&
                      loginWindow.width === 414 && loginWindow.height === 576, "Disconnect to fixed login");
                password.text = "demo";
                login();
                stage++;
                return;
            }
            check(connected && tiles.count === 4 && !loginWindow.visible, "Login");
            if (stage === 0 && qualityStep < 4) {
                const tile = tiles.itemAt(0);
                if (qualityStep === 0) {
                    pointerEvents.mouseClick(tile, tile.width / 2, tile.height / 2, Qt.RightButton, Qt.NoModifier, 1);
                    interval = 250;
                } else if (qualityStep === 1) {
                    const entry = findControl(feedMenu, "Quality");
                    check(entry.enabled, "Quality submenu enabled");
                    check(pointerEvents.mouseMove(entry, 50, 16, 1, Qt.NoButton, Qt.NoModifier), "Hover quality entry");
                    interval = 700;
                } else if (qualityStep === 2) {
                    check(qualityMenu.opened && findControl(qualityMenu, "Auto").selected, "Hover shows current quality");
                    clickControl(qualityMenu, "Prefer main stream");
                    check(tile.quality === "high" && tiles.itemAt(1).quality === "autoSub", "Only one camera prefers main");
                    interval = 1000;
                } else {
                    check(tile.mode.startsWith("Main"), "Main stream in a small tile");
                    tile.qualityPreference = "sub";
                    check(tile.quality === "autoSub", "Prefer substream");
                    app.liveQuality = "high";
                    check(!findControl(feedMenu, "Quality").enabled && !qualityMenu.enabled, "High disables submenu");
                    app.liveQuality = "sub";
                    check(!findControl(feedMenu, "Quality").enabled && !qualityMenu.enabled, "Sub disables submenu");
                    app.liveQuality = "auto";
                    check(tile.qualityPreference === "sub", "Restored camera preference");
                    tile.qualityPreference = "auto";
                    interval = 1700;
                }
                qualityStep++;
                return;
            }
            if (stage === 0 || stage === 2) {
                for (let i = 0; i < tiles.count; i++) {
                    let tile = tiles.itemAt(i);
                    check(tile.hasFrame && tile.mode.startsWith(stage === 0 ? "Sub" : "Replay"), "Tile " + i + " " + tile.mode + " " + tile.status);
                }
                let path = dir + (stage === 0 ? "/live.png" : "/replay.png");
                scene.grabToImage((r) => {
                    return check(r.saveToFile(path), "Screenshot");
                });
            }
            if (stage === 0) {
                checkHeaderButtons();
                const stats = resourceButton.sample;
                check(stats.idle != null && stats.idle >= 0 && stats.idle <= 100 &&
                      stats.cpu != null && stats.cpu >= 0 && stats.cpu <= 100 &&
                      stats.resident > 0 && stats.available > 0 && stats.available <= stats.total,
                      "Desktop CPU and memory samples");
                check(!resourceButton.checked && resourceButton.cpu === stats.idle &&
                      resourceButton.gpu === stats.gpuIdle && gpuMeter.visible === (stats.gpuIdle != null) &&
                      resourceButton.ram === stats.available, "Default to available resources");
                checkHealth();
                check(app.animations && app.showTimestamp && !app.showBitrate &&
                      tiles.itemAt(0).frameStamp > 0, "Default video overlays");
                check(snapshotDir === dir, "Snapshot directory setting");
                pointerEvents.keyClick(Qt.Key_S, Qt.NoModifier, 1);
                check(snapshotBusy, "Capture live frame");
                check(app.visibility === Window.Maximized, "Restore saved maximized grid");
                check(tiles.itemAt(0).mode.endsWith("CPU"), "Forced CPU");
                app.showNormal();
                alertsButton.clicked();
                check(drawer === "Alerts", "Beacon opens alerts");
                app.liveQuality = "sub";
                check(tiles.itemAt(0).quality === "sub", "Force substream");
                app.liveQuality = "high";
            }

            if (stage === 1) {
                check(!snapshotBusy && notice === "Snapshot saved" && tiles.itemAt(0).snapshotResult === 1,
                      "Green check for a successful live snapshot");
                for (let i = 0; i < tiles.count; i++)
                    check(tiles.itemAt(i).mode.startsWith("Main"), "High quality across grid");
                app.liveQuality = "auto";
                snapshotDir = dir + "/missing-folder";
                snapshot(1);
                snapshotDir = dir;
                check(app.visibility === Window.Windowed && app.width === 1200 && app.height === 730, "Restore normal grid size");
                check(alertRows.length && alertList.itemAtIndex(0).previewLoaded, "Alarm thumbnail");
                scene.grabToImage((r) => {
                    return check(r.saveToFile(dir + "/alerts.png"), "Alerts screenshot");
                });
                select(0, 2);
                playAlert(alertRows[0]);
                check(app.start === alertRows[0].start, "Alarm seek");
                if (now - day < 120000)
                    day = midnight(now, -1);

                let eventTime = Math.min(now - 65000, nextDay - 120000);
                markAlert({
                    "id": cameras[0].id,
                    "start": eventTime
                });
                check(active === 0 && markIn === Math.max(day, eventTime - 10000) && markOut === eventTime + 20000, "Clip selection");
                jump(-10);
                check(app.start === Math.max(day, eventTime - 10000), "Skip back");
                jump(10);
                check(app.start === eventTime, "Skip forward");
                const clip = [markIn, markOut];
                pointerEvents.mouseClick(track, track.width * 0.3, 45, Qt.RightButton, Qt.NoModifier, 1);
                check(app.start === eventTime && markIn === clip[0] && markOut === clip[1], "Bookmark preserves seek and export range");
                motion.start();
                check(pointerEvents.mouseMove(track, track.width * 0.42, 40, 1, Qt.NoButton, Qt.NoModifier), "Hover");
            }
            if (stage === 2) {
                check(order[2] === 0, "Reorder");
                check(bookmarks.length === 1 && bookmarks[0].id === cameras[0].id && flags.count === 1 &&
                      Math.abs(flags.itemAt(0).x - track.width * 0.3) < 3, "Flag on the active camera timeline");
                check(!snapshotBusy && tiles.itemAt(1).snapshotResult === -1 &&
                      !tiles.itemAt(0).snapshotResult, "Failed save marks the source camera only");
                const interrupted = tiles.itemAt(2);
                interrupted.streamEvent({gap:true});
                check(interrupted.replayBlank && !interrupted.hasFrame &&
                      interrupted.status === "No recording", "Black tile during an interruption");
                interrupted.streamEvent({label:"Replay"});
                const ended = tiles.itemAt(3);
                ended.streamEvent({error: "End of recording"});
                check(ended.replayBlank && !ended.hasFrame && !backend.frameTime(ended.token),
                      "Clear old replay image and timestamp at end of recording");
                check(hoverStarts === 1 && peek.visible && timelineImage.status === Image.Ready && app.start === markIn + 10000, "Preview without seeking");
                pointerEvents.mouseMove(head, 100, 25, 1, Qt.NoButton, Qt.NoModifier);
                active = 1;
                check(!flags.count, "Flags are camera-specific");
                active = 0;
                enqueue(cameras[1], dir + "/running.mp4", now - 180000, now);
                enqueue(cameras[2], dir + "/queued.mp4", now - 10000, now);
                // A local export can finish before the next UI tick.
                // Cancel both jobs now and check progress on the saved clip.
                check(downloads[0].status === "Connecting" && downloads[1].status === "Queued", "Active and queued jobs");
                checkHeaderButtons();
                downloadsButton.clicked();
                check(!drawer, "Download arrow closes transfers");
                downloadsButton.clicked();
                check(drawer === "Downloads", "Download arrow opens transfers");
                cancelDownload(downloads[1]);
                cancelDownload(downloads[0]);
                enqueue(cameras[0], dir + "/clip.mp4", Math.floor(now - 5000), Math.floor(now));
            }
            if (stage === 3) {
                check(sawProgress, "Export progress");
                check(tiles.itemAt(2).hasFrame && !tiles.itemAt(2).replayBlank,
                      "Restore the image when the same replay continues");
                check(tiles.itemAt(3).replayBlank && !backend.frameTime(tiles.itemAt(3).token) &&
                      !tiles.itemAt(1).snapshotResult, "No late frames after recording ends and reset snapshot feedback");
                check(downloads[0].status === "Cancelled" && downloads[1].status === "Cancelled" && downloads[2].status === "Saved", "Queue");
                check(transfers.itemAtIndex(0).displayedStatus.startsWith("Anulowano") && transfers.itemAtIndex(2).displayedStatus.startsWith("Zapisano"), "Visible download state");
                scene.grabToImage((r) => {
                    check(r.saveToFile(dir + "/downloads.png"), "Downloads screenshot");
                    seek(0);
                    fullscreen(0);
                });
                check(notice === "MP4 saved", "Export");
                app.pause();
                check(pausedAt > 0, "Pause");
            }
            if (stage === 4) {
                check(!keepStreams && solo === 0 && !tiles.itemAt(1).watching && tiles.itemAt(0).mode.startsWith("Main"), "Full screen");
                check(footer.visible && track.enabled && timelineOrder.length === 1 && timelineOrder[0] === 0 &&
                      track.camera.id === cameras[0].id && footer.x === 0, "Fullscreen timeline follows the expanded camera");
                // Give the compositor time to confirm each window state. On
                // Wayland the requested state can change after the next frame.
                interval = 400;
                let tile = tiles.itemAt(0);
                let loader = tile.children.find(item => item.objectName === "overview");
                if (!zoomToken) {
                    zoomToken = tile.token;
                    check(!loader.item, "Hide overview at fit");
                    pointerEvents.mouseWheel(tile, tile.width / 2, tile.height / 2, Qt.NoButton, Qt.NoModifier, 0, 720, 1);
                    return;
                }
                let map = loader.item;
                check(!!map && tile.token === zoomToken && tile.zoom > 2.9, "Zoom without a second stream");
                check(Math.abs((map.width - 10) / (map.height - 10) - 16/9) < 0.02, "Exclude letterboxing");
                pointerEvents.mouseClick(map, map.width - 7, 7, Qt.LeftButton, Qt.NoModifier, 1);
                check(Math.abs(tile.centerX + tile.fractionX / 2 - 1) < 0.001 &&
                      Math.abs(tile.centerY - tile.fractionY / 2) < 0.001, "Click overview near top right edge");
                pointerEvents.mousePress(map, map.width - 9, 9, Qt.LeftButton, Qt.NoModifier, 1);
                pointerEvents.mouseMove(map, map.width * 0.65, map.height * 0.54, 1, Qt.LeftButton, Qt.NoModifier);
                pointerEvents.mouseRelease(map, map.width * 0.65, map.height * 0.54, Qt.LeftButton, Qt.NoModifier, 1);
                check(tile.centerX < 0.6 && tile.centerY > 0.6, "Drag viewport with grab offset");
                scene.grabToImage(r => {
                    check(r.saveToFile(dir + "/overview.png"), "Overview screenshot");
                    pointerEvents.mouseWheel(tile, tile.width / 2, tile.height / 2, Qt.NoButton, Qt.NoModifier, 0, -1800, 1);
                    check(!loader.item && tile.zoom === 1 && tile.centerX === 0.5, "Zoom out to fit");
                    const before = bar.span;
                    pointerEvents.mouseWheel(track, track.width / 2, 35, Qt.NoButton, Qt.NoModifier, 0, 120, 1);
                    check(bar.span < before && liveEdges.count === 1, "Zoom single-camera timeline");
                    const left = bar.viewStart;
                    pointerEvents.mouseWheel(track, track.width / 2, 35, Qt.NoButton, Qt.ShiftModifier, 0, 120, 1);
                    check(bar.viewStart < left, "Pan fullscreen timeline");
                    fullscreen(0);
                });
            }
            if (stage === 5) {
                check(solo === -1 && app.visibility === Window.Windowed, "Restore windowed grid");
                check(sawExpansion && sawRetraction && wall.expansion === 0 &&
                      tiles.itemAt(0).x === 3 && tiles.itemAt(0).y === wall.ch + 3,
                      "Animate both ways and restore the reordered grid slot");
                if (app.width !== app.minimumWidth) {
                    app.width = app.minimumWidth;
                    pointerEvents.mouseClick(resourceButton, 15, 15, Qt.LeftButton, Qt.NoModifier, 1);
                    return;
                }
                check(resourceButton.checked && resourceButton.cpu === resourceButton.sample.cpu &&
                      resourceButton.gpu === resourceButton.sample.gpu &&
                      resourceButton.ram === resourceButton.sample.resident, "Application resource usage");
                check(cameraCount.visible && hostCaption.mapToItem(head, hostCaption.width, 0).x < cameraCount.x &&
                      cameraCount.x + cameraCount.width < headerActions.x, "Compact header fits");
                pointerEvents.mouseClick(resourceButton, 15, 15, Qt.LeftButton, Qt.NoModifier, 1);
                check(!resourceButton.checked, "Restore system resources");
                app.width = 1160;
                app.height = 700;
            }
            if (stage === 6) {
                app.showMaximized();
                gridSettings.open();
            }
            if (stage === 7) {
                check(app.visibility === Window.Maximized, "Maximize grid");
                clickControl(gridSettings, "Keep other feeds in fullscreen");
                clickControl(gridSettings, "Apply");
                check(keepStreams, "Keep other cameras connected");
                peerToken = tiles.itemAt(2).token;
                peerStamp = backend.frameTime(peerToken);
                fullscreen(1);
            }
            if (stage === 8) {
                check(solo === 1 && app.visibility === Window.FullScreen, "Expand from maximized grid");
                check(soloBell.visible && soloBell.x > 0, "Fullscreen notifications");
                const tile = tiles.itemAt(1);
                const h = tile.height;
                pointerEvents.mouseClick(tile, tile.width / 2, tile.height / 2, Qt.MiddleButton, Qt.NoModifier, 1);
                check(solo === 1 && order.includes(1), "Middle click only closes grid tiles");
                pointerEvents.mouseClick(timelineToggle, 16, 14, Qt.LeftButton, Qt.NoModifier, 1);
                check(!footer.visible && tile.height > h && timelineToggle.visible, "Hide timeline and expand video");
                soloBell.clicked();
                check(soloBell.popup.visible && !unread, "Read in fullscreen");
                pointerEvents.keyClick(Qt.Key_Escape, Qt.NoModifier, 1);
                check(!soloBell.popup.visible && solo === 1, "Escape closes history first");
                const peer = tiles.itemAt(2);
                check(peer.token === peerToken && peer.watching && !peer.visible && peer.mode.startsWith("Sub"),
                      "Hidden camera stays on its substream");
                pointerEvents.keyClick(Qt.Key_Escape, Qt.NoModifier, 1);
            }
            if (stage === 9) {
                check(solo === -1 && app.visibility === Window.Maximized, "Escape restores maximized grid");
                check(tiles.itemAt(2).token === peerToken && tiles.itemAt(2).visible &&
                      backend.frameTime(peerToken) > peerStamp, "Hidden stream advances without reconnecting");
                check(footer.visible && !timelineToggle.visible, "Grid always shows timeline");
                fullscreen(0);
            }
            if (stage === 10) {
                check(!footer.visible, "Remember fullscreen timeline choice");
                pointerEvents.mouseClick(timelineToggle, 16, 14, Qt.LeftButton, Qt.NoModifier, 1);
                check(footer.visible && footer.height > 0, "Restore fullscreen timeline");
                let exitButton = tiles.itemAt(0).children.find(item => item.text === app.t("Exit"));
                pointerEvents.mouseClick(exitButton, exitButton.width / 2, exitButton.height / 2, Qt.LeftButton, Qt.NoModifier, 1);
            }
            if (stage === 11) {
                check(solo === -1 && app.visibility === Window.Maximized, "Exit restores maximized grid");
                disconnectButton.clicked();
            }
            if (stage === 13) {
                check(app.visibility === Window.Maximized, "Restore maximized grid after reconnect");
                app.showFullScreen();
            }
            if (stage === 14) {
                fullscreen(1);
                pointerEvents.keyClick(Qt.Key_Escape, Qt.NoModifier, 1);
                check(solo === -1 && app.visibility === Window.FullScreen, "Escape keeps grid full screen");
                interval = 1700;
                dates.open();
            }
            if (stage === 15) {
                check(found.length > 0 && !scanning, "Automatic recording scan");
                let today = calendarCells.itemAt(dates.firstColumn + new Date(dates.today).getDate() - 1);
                check(today.recorded && today.events, "Recorded day with event");
                check(dates.monthStart(new Date(2024, 0, 1).getTime(), -1) === new Date(2023, 11, 1).getTime(), "Year rollover");
                dates.browse(dates.monthStart(dates.month, -1));
                interval = 900;
            }
            if (stage === 16) {
                check(!scanning && scanDone === new Date(dates.following - 1).getDate(), "Complete previous month");
                let cells = Array.from({length: 42}, (_, i) => calendarCells.itemAt(i));
                check(cells.some(c => c.events) && cells.some(c => c.recorded && !c.events), "Calendar colors");
                calendarBody.grabToImage(r => {
                    check(r.saveToFile(dir + "/calendar.png"), "Calendar screenshot");
                    order = [1];
                    active = 1;
                    check(!found.length, "Invalidate other cameras' days");
                });
            }
            if (stage === 17) {
                let chosen = calendarCells.itemAt(dates.firstColumn + 5);
                check(chosen.recorded && !chosen.events, "Only events in grid");
                let dateToPlay = chosen.a;
                chosen.clicked();
                check(!dates.visible && !scanning && app.start === dateToPlay && day === dateToPlay, "Seek selected day");
                gridSettingsButton.clicked();
            }
            if (stage === 18) {
                check(gridSettings.opened && gridSettings.limit === 1, "Main window settings");
                gridSettings.contentItem.parent.grabToImage(image => {
                    check(image.saveToFile(dir + "/settings-pl.png"), "Polish settings screenshot");
                    clickControl(gridSettings, "Increase parallel requests");
                    clickControl(gridSettings, "English");
                    clickControl(gridSettings, "Appearance");
                    gridSettings.contentItem.parent.grabToImage(dark => {
                        check(dark.saveToFile(dir + "/appearance-dark.png"), "Dark appearance screenshot");
                        checkThemeCards();
                        clickControl(gridSettings, "Light");
                        clickControl(gridSettings, "Blue");
                        clickControl(gridSettings, "Show stream timestamp");
                        check(!gridSettings.timestamp, "Disable timestamp in settings");
                        check(app.light && app.scheme.name === "Blue", "Live theme preview");
                        clickControl(gridSettings, "Cancel");
                        check(!app.light && app.accentName === "green" && app.showTimestamp,
                              "Revert colors and timestamp on Cancel");
                        check(app.language === "pl", "Cancel language");
                        check(!gridSettings.visible && parallelRequests === 1, "Cancel settings");
                        gridSettingsButton.clicked();
                    });
                });
            }
            if (stage === 19) {
                check(gridSettings.limit === 1, "Reload saved values");
                clickControl(gridSettings, "Increase parallel requests");
                if (!softwareOnly)
                    clickControl(gridSettings, "Hardware acceleration");
                clickControl(gridSettings, "English");
                clickControl(gridSettings, "Appearance");
                clickControl(gridSettings, "Light");
                clickControl(gridSettings, "Violet");
                clickControl(gridSettings, "Show video bitrate");
                clickControl(gridSettings, "Animate fullscreen");
                gridSettings.contentItem.parent.grabToImage(image => {
                    checkThemeCards();
                    check(image.saveToFile(dir + "/appearance.png"), "Appearance screenshot");
                    clickControl(gridSettings, "Apply");
                    check(app.light && app.accentName === "violet" && !app.animations && app.showBitrate,
                          "Apply appearance preferences");
                    check(gridSettingsButton.text === "Settings", "Apply language from grid");
                    check(parallelRequests === 2 && hardwareAcceleration, "Apply settings in main window");
                });
            }
            if (stage === 20) {
                checkHeaderButtons();
                check(tiles.itemAt(1).mode.startsWith("Replay") && app.start > 0, "Replay after settings change");
                let id = cameras[1].id;
                checkedDays = [{day: day, id: id, stamp: day, until: nextDay, ranges: [
                    {id: id, start: day, end: day + 5000, event: true}
                ]}];
                check(!recordingGap(id, day + 1000) && recordingGap(id, day + 7000) &&
                      !recordingGap(id, nextDay), "Only skip known gaps");
                historyError = "Logs unavailable";
                check(alertRows.some(r => r.id === id && r.detail === "Alarm recording"), "Alarm interval fallback");
                pointerEvents.keyClick(Qt.Key_Space, Qt.NoModifier, 1);
                beforeStep = pausedAt;
                check(beforeStep > 0, "Pause on displayed frame");
                historyRows = [{id: id, start: pausedAt, end: pausedAt + 100, event: true, motion: true}];
                checkedDays = [];
                check(tiles.itemAt(1).recordedAlarm, "Paused at recorded motion");
                snapshotDir = "";
                const tile = tiles.itemAt(1);
                const button = tile.children.find(c => c.objectName === "captureButton");
                pointerEvents.mouseClick(button, 15, 15, Qt.LeftButton, Qt.ControlModifier, 1);
                check(!snapshotBusy && !snapshotDir && tile.snapshotResult === 1 &&
                      notice === "Snapshot copied to clipboard" && backend.clipboardMatchesFrame(tile.token),
                      "Ctrl+click copies the displayed frame without opening a folder picker");
                pointerEvents.mouseClick(button, 15, 15, Qt.LeftButton, Qt.NoModifier, 1);
                order = [1, 2]; // cold camera needs a recording lookup while paused
                interval = 450;
            }
            if (stage === 21) {
                check(beforeStep === backend.freeze(tiles.itemAt(1).token), "No queued frame after pause");
                check(snapshotBusy, "Ask on first snapshot");
                stepFrame(-1);
            }
            if (stage === 22) {
                check(!stepJob && pausedAt === beforeStep - 100, "Previous presentation frame");
                check(!tiles.itemAt(1).recordedAlarm, "Previous frame clears recorded motion");
                check(firstSnapshot.enterPath(dir), "Type a hidden snapshot folder");
                check(snapshotDir === dir, "Remember first folder");
                app.requestActivate(); // No window manager in the offscreen test.
                Qt.callLater(() => pointerEvents.keyClick(Qt.Key_Period, Qt.NoModifier, 1));
            }
            if (stage === 23) {
                check(!stepJob && pausedAt === beforeStep, "Next presentation frame");
                check(tiles.itemAt(1).recordedAlarm, "Step forward restores recorded motion");
                snapshot(1);
                for (let i = 0; i < 9; i++) stepFrame(-1);
                interval = 1100;
            }
            if (stage === 24) {
                check(!stepJob && pausedAt === beforeStep - 900, "Repeated frame steps");
                check(tiles.itemAt(1).frameStamp === pausedAt, "Overlay follows the stepped frame");
                check(backend.freeze(tiles.itemAt(2).token) === pausedAt, "Synchronize cold camera");
                scene.grabToImage(r => {
                    check(r.saveToFile(dir + "/stepping.png"), "Stepping screenshot");
                    continuity.last = pausedAt;
                    clickReview(1);
                    check(!pausedAt && backend.frameTime(tiles.itemAt(1).token) === continuity.last,
                          "Resume retains paused picture");
                    continuity.start();
                });
            }
            if (stage === 25) {
                continuity.stop();
                check(continuity.last > beforeStep && tiles.itemAt(1).mode.startsWith("Replay"),
                      "Replay advances beyond buffered frames");
                check(tiles.itemAt(1).bitsPerSecond > 0, "Measure replay video bitrate");
                check(Math.abs(review.x + review.width / 2 - review.parent.width / 2) < 2, "Centered controls");
                clickReview(2);
                beforeStep = pausedAt;
                check(beforeStep > 0, "Next pauses playing recording");
            }
            if (stage === 26) {
                const peer = tiles.itemAt(2);
                if (alarmStep === 0) {
                    check(pausedAt === beforeStep + 100 && !stepJob, "Next from playing recording");
                    check(!tiles.itemAt(1).recordedAlarm, "Alarm interval excludes its end");
                    alarmStamp = pausedAt;
                    const id = peer.modelData.id;
                    const hit = {id: id, motion: true, start: Date.now()};
                    const count = notifications.length;
                    const rows = historyRows;
                    historyRows = [{id: id, start: pausedAt, end: pausedAt + 5000, motion: false, event: true}];
                    check(!peer.recordedAlarm, "Motion stop does not highlight replay");
                    motionToken = ++serial;
                    readMotion({token: motionToken, begin: pausedAt - 10000, end: pausedAt + 10000,
                        entries: [{id: id, start: pausedAt - 100, end: pausedAt + 5000, motion: true, event: true}]});
                    check(peer.recordedAlarm && notifications.length === count, "Replay motion without a notification");
                    livePollToken = ++serial;
                    readMotion({token: livePollToken, entries: [hit]});
                    const until = lastAlarm[id].until;
                    noteLiveMotion([hit, {id: id, motion: false, start: hit.start + 1}], hit.start + 3000);
                    check(lastAlarm[id].until === until, "Duplicate events and stops cannot renew a live alarm");
                    check(peer.liveAlarm && peer.recordedAlarm && alertsButton.ringing && historyRows.length === 1,
                          "Live alarm during older replay leaves drawer untouched");
                    historyRows = rows;
                    markIn = pausedAt;
                    markOut = pausedAt + 5000;
                    bar.span = 120000;
                    scene.grabToImage(image => {
                        check(image.saveToFile(dir + "/both-alarms.png"), "Concurrent alarms screenshot");
                        const badge = peer.children.find(c => c.objectName === "liveAlarmBadge");
                        check(badge.visible, "Clickable live badge on replay");
                        pointerEvents.mouseClick(badge, 15, 15, Qt.LeftButton, Qt.NoModifier, 1);
                    });
                    alarmStep++;
                    return;
                }
                if (alarmStep === 1) {
                    check(!app.start && !pausedAt && active === 2 && returnPanel.visible && peer.liveAlarm &&
                          !peer.recordedAlarm && peer.hasFrame && peer.liveSession, "Inspect live while preserving the previous position");
                    returnButton.clicked();
                    check(pausedAt === alarmStamp && active === 1 && day === midnight(alarmStamp, 0) &&
                          bar.span === 120000 && markIn === alarmStamp && !returnPoint, "Restore paused review context");
                    alarmStep++;
                    return;
                }
                if (alarmStep === 2) {
                    check(backend.frameTime(peer.token) === alarmStamp && backend.frameTime(tiles.itemAt(1).token) === alarmStamp,
                          "Restore synchronized paused frames");
                    pause();
                    alarmStep++;
                    return;
                }
                if (alarmStep === 3) {
                    alarmStamp = backend.frameTime(tiles.itemAt(1).token);
                    inspectLive(2);
                    check(!returnPoint.paused && returnPoint.stamp === alarmStamp, "Remember the displayed replay frame");
                    alarmStep++;
                    return;
                }
                if (alarmStep === 4) {
                    returnButton.clicked();
                    check(!pausedAt && app.start === alarmStamp, "Return to running replay");
                    alarmStep++;
                    return;
                }
                check(backend.frameTime(peer.token) > alarmStamp && !peer.liveSession, "Replay advances after returning");
                seek(0);
            }
            if (stage === 27) {
                check(!app.start && tiles.itemAt(1).hasFrame, "Back to live");
                checkTimelineTail();
                const current = tiles.itemAt(1);
                current.updateStats();
                check(current.bitsPerSecond > 0, "Measure live HLS video bitrate");
                fullscreen(1);
                check(wall.expansion === 1, "Instant fullscreen when animations disabled");
                fullscreen(1);
                check(wall.expansion === 0, "Instant restore when animations disabled");
                clickReview(0);
                beforeStep = pausedAt;
                check(beforeStep > 0, "Previous pauses live");
            }
            if (stage === 28) {
                check(pausedAt < beforeStep && !stepJob, "Live previous frame");
                const tile = tiles.itemAt(1);
                if (drawingStep === 0) {
                    fullscreen(1);
                    drawingStep++;
                    interval = 150;
                    return;
                }
                if (drawingStep === 1) {
                    const toolbar = tile.children.find(c => c.objectName === "markupTools").item;
                    check(!!toolbar, "Fullscreen paused drawing controls");
                    const panel = {contentItem: toolbar};
                    function draw(tool, x, y, endX, endY) {
                        clickControl(panel, tool);
                        pointerEvents.mousePress(tile, x, y, Qt.LeftButton, Qt.NoModifier, 1);
                        pointerEvents.mouseMove(tile, endX, endY, 1, Qt.LeftButton, Qt.NoModifier);
                        pointerEvents.mouseRelease(tile, endX, endY, Qt.LeftButton, Qt.NoModifier, 1);
                    }
                    const w = tile.width, h = tile.height;
                    draw("Box", w*.35, h*.35, w*.55, h*.62);
                    check(tile.marks.length === 1 && tile.marks[0].type === "box", "Draw box");
                    clickControl(panel, "Undo");
                    check(!tile.marks.length, "Undo box");
                    clickControl(panel, "Red");
                    draw("Arrow", w*.7, h*.65, w*.58, h*.52);
                    check(tile.marks.length === 1 && tile.marks[0].color === "red", "Draw arrow");
                    clickControl(panel, "Yellow");
                    draw("Box", w*.35, h*.35, w*.55, h*.62);
                    snapshot(1, true);
                    check(tile.snapshotResult === 1 && !backend.clipboardMatchesFrame(tile.token), "Copy drawings");
                    drawingStep++;
                    return;
                }
                if (drawingStep === 2) {
                    drawingStep++;
                    scene.grabToImage(r => check(r.saveToFile(dir + "/drawing.png"), "Drawing screenshot"));
                    return;
                }
                fullscreen(1);
                interval = 1100; // Original delay for the live handoff before the next test.
                const held = pausedAt;
                pause();
                check(!tile.marks.length, "Resume clears drawings");
                check(!pausedAt && app.start === held && backend.frameTime(tiles.itemAt(1).token) === held,
                      "Resume at paused time");
            }
            if (stage === 29) {
                check(backend.frameTime(tiles.itemAt(1).token) > beforeStep, "Live resume advances");
                const tile = tiles.itemAt(2);
                check(!detector.feeds.length && !detector.job, "No detection by default");
                pointerEvents.mouseClick(tile, tile.width / 2, tile.height / 2, Qt.RightButton, Qt.NoModifier, 1);
                interval = 350;
            }
            if (stage === 30) {
                check(feedMenu.opened && active === 2, "Right-click targets camera");
                clickControl(feedMenu, "YOLO settings…");
            }
            if (stage === 31) {
                check(gridSettings.opened && findControl(gridSettings, "YOLO").checked, "Detection tab");
                clickControl(gridSettings, "About");
                check(app.buildVersion.length > 0 && findControl(gridSettings, "Copy build info").visible, "About displays build information");
                gridSettings.contentItem.parent.grabToImage(image => {
                    check(image.saveToFile(dir + "/about.png"), "About screenshot");
                    clickControl(gridSettings, "YOLO");
                    if (Qt.platform.os === "linux") {
                        check(!gridSettings.gpu, "GPU inference defaults off");
                        clickControl(gridSettings, "Try GPU inference (experimental)");
                        check(gridSettings.gpu && gridSettings.dirty, "Hardware inference opt in");
                    }
                    gridSettings.contentItem.parent.grabToImage(r => {
                        check(r.saveToFile(dir + "/gpu.png"), "GPU settings screenshot");
                        clickControl(gridSettings, "Get models…");
                    });
                });
            }
            if (stage === 32) {
                check(gridSettings.libraryOpen && modelStore.catalog.length === 15, "Built-in model library");
                clickControl(gridSettings, "YOLO26");
                clickControl(gridSettings, "M");
                clickControl(gridSettings, "1280");
                check(modelStore.file === "yolo26m-1280.onnx", "Model and input resolution");
                clickControl(gridSettings, "Increase resolution");
                check(modelStore.size === 1312, "Custom input step");
                clickControl(gridSettings, "640");
                check(findControl(gridSettings, "Download").enabled && !modelStore.job, "No automatic downloads");
                gridSettings.contentItem.parent.grabToImage(r => {
                    check(r.saveToFile(dir + "/models.png"), "Model library screenshot");
                    clickControl(gridSettings, "Back");
                });
            }
            if (stage === 33) {
                check(!gridSettings.libraryOpen && !gridSettings.modelFile, "Browsing keeps model unchanged");
                gridSettings.modelFile = dir + "/missing.onnx";
                gridSettings.confidence = 65;
                clickControl(gridSettings, "Apply");
                check(yoloConfidence === 65 && !detector.job, "Selecting a model stays idle");
                const tile = tiles.itemAt(2);
                zoomToken = tile.token;
                pointerEvents.mouseClick(tile, tile.width / 2, tile.height / 2, Qt.RightButton, Qt.NoModifier, 1);
            }
            if (stage === 34) {
                clickControl(feedMenu, "Enable YOLO");
                check(tiles.itemAt(2).detecting && !tiles.itemAt(1).detecting, "Per-camera opt in");
                bookmarkButton.clicked();
                Qt.callLater(() => bookmarkPopup.contentItem.parent.grabToImage(image => {
                    check(image.saveToFile(dir + "/bookmarks.png"), "Bookmark list screenshot");
                }));
                interval = 650;
            }
            if (stage === 35) {
                check(!detector.feeds.length && !detector.job && notice.startsWith("Cannot open the YOLO model"),
                      "Bad model stops detection");
                check(tiles.itemAt(2).token === zoomToken && tiles.itemAt(2).hasFrame, "Stream uninterrupted");
                check(unread && notifications[0].error && notifications[0].text === notice, "Error remains in history");
                check(notifications.some(r => r.text === "Snapshot saved" && r.count >= 2), "Group repeated notifications");
                check(bookmarkPopup.opened && bookmarkList.count === 1, "Saved bookmarks popup");
                const savedStamp = bookmarks[0].stamp;
                const row = bookmarkList.itemAtIndex(0);
                pointerEvents.mouseClick(row, 34, 20, Qt.LeftButton, Qt.NoModifier, 1);
                check(active === 0 && app.start === savedStamp && !bookmarkPopup.visible, "Bookmark restores camera and time");
                const tile = tiles.itemAt(2);
                const count = order.length;
                pointerEvents.mouseClick(tile, tile.width / 2, tile.height / 2, Qt.MiddleButton, Qt.NoModifier, 1);
                check(order.length === count - 1 && !order.includes(2) && active === 0, "Middle click closes just the targeted tile");
                pointerEvents.mouseClick(gridBell, 15, 15, Qt.LeftButton, Qt.NoModifier, 1);
                check(gridBell.popup.visible && !unread && !notice, "Opening notifications clears unread dot");
                Qt.callLater(() => gridBell.popup.contentItem.parent.grabToImage(image => {
                    check(image.saveToFile(dir + "/notifications.png"), "Notification history screenshot");
                    gridBell.popup.close();
                    tryAccount("viewer");
                }));
            }
            stage++;
        }
    }

}
