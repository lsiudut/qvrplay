    // Optional real-model demo test. Exercise the worker, fallback and switching
    // providers while the same video stream keeps playing.
    Timer {
        interval: 200
        repeat: true
        running: true
        property int token: 0
        property bool returning: false
        onTriggered: {
            const tile = tiles.itemAt(0);
            if (!token) {
                if (!tile?.hasFrame || !tile.token)
                    return;
                token = tile.token;
                app.yoloModel = MODEL_PATH;
                app.yoloHardware = true;
                detector.toggle(0);
                return;
            }
            if (!tile.detecting || tile.token !== token) {
                Qt.exit(2);
                return;
            }
            if (!detector.provider || detector.provider === "warming")
                return;
            if (returning) {
                Qt.exit(detector.provider === "CPU" ? 0 : 3);
            } else if (detector.provider !== EXPECTED_PROVIDER) {
                Qt.exit(4);
            } else {
                returning = true;
                gridSettings.openDetection();
                gridSettings.gpu = false;
                gridSettings.apply();
            }
        }
    }
}
