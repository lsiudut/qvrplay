    // Offline integration test. Start without access, then grant read-only
    // and finally allow control. A successful grid seek signs the viewer out.
    property bool checkedSnapshot: false
    onAgentViewChanged: {
        if (!agentView && stillWindow.visible && !checkedSnapshot) {
            checkedSnapshot = true;
            const tile = stillWindow.sourceTile;
            snapshot(tile.index, true);
            if (tile.snapshotResult !== 1 || backend.clipboardMatchesFrame(tile.token))
                Qt.exit(3);
            snapshotDir = OUTPUT_DIR;
            snapshot(tile.index);
        }
        if (agentView?.camera === 3)
            Qt.callLater(() => app.select(0));
    }
    Timer {
        repeat: true
        interval: 200
        running: true
        property int stage: 0
        onTriggered: {
            if (!app.connected) return;
            if (++stage === 1 && (app.mcpEnabled || app.mcpControl)) Qt.exit(2);
            if (stage === 4 || stage === 29) {
                gridSettings.open();
                gridSettings.share = true;
                gridSettings.control = stage === 29;
                gridSettings.apply();
            }
            if (app.active === 1 && app.start > 0 && app.bookmarks.length === 1 &&
                solo === 1 && pausedAt > 0 && tiles.itemAt(1).zoom === 3.5 &&
                Math.abs(tiles.itemAt(1).focusPoint.x - 0.7) < 0.001 &&
                Math.abs(tiles.itemAt(1).focusPoint.y - 0.4) < 0.001) {
                disconnectButton.clicked();
                Qt.exit(0);
            }
        }
    }
}
