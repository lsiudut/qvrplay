    // Synthetic camera wall, built only with the smoke feature.
    property int delivered: 0
    Repeater {
        model: tiles.count
        delegate: Item {
            required property int index
            Connections {
                target: tiles.itemAt(index).sinkForTest
                function onVideoFrameChanged() { delivered++ }
            }
        }
    }
    Timer {
        running: true
        interval: 3000
        onTriggered: {
            if(tiles.count!==4||!delivered){Qt.exit(2);return}
            for(let i=0;i<4;i++)console.log("Tile", i, tiles.itemAt(i).mode, tiles.itemAt(i).status)
            scene.grabToImage(r=>r.saveToFile("target/benchmark/grid.png"))
            settle.start()
        }
    }
    Timer {
        id: settle
        interval: 500
        onTriggered: { delivered=0;console.log("BENCH START");finish.start() }
    }
    Timer {
        id: finish
        interval: 8000
        onTriggered: {
            console.log("BENCH END", delivered)
            order=[]
            Qt.exit(delivered>0?0:3)
        }
    }
}
