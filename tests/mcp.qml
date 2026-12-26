    // Offline integration test. Start without access, then grant read-only
    // and finally allow control. A successful grid seek signs the viewer out.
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
            if (app.active === 1 && app.start > 0 && app.bookmarks.length === 1) {
                disconnectButton.clicked();
                Qt.exit(0);
            }
        }
    }
}
