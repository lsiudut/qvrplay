    // Opt-in check against a real two-camera recorder. No images are saved.
    property int framesA: 0
    property int framesB: 0
    Connections {
        target: tiles.count >= 2 ? tiles.itemAt(0).sinkForTest : null
        function onVideoFrameChanged() { framesA++ }
    }
    Connections {
        target: tiles.count >= 2 ? tiles.itemAt(1).sinkForTest : null
        function onVideoFrameChanged() { framesB++ }
    }
    Connections {
        target: backend
        function onEventReady(data) {
            let msg=JSON.parse(data)
            if(msg.type==="probe"){
                host.text=msg.host
                user.text=msg.user
                password.text=msg.password
                login()
            }
            if(msg.type==="failed"){ console.error("Login failed"); Qt.exit(1) }
            if(msg.type==="connected") Qt.callLater(()=>{select(0); select(1);drawer="Alerts"})
        }
    }
    Timer {
        interval: 500;repeat:true;running:true
        property int ticks: 0
        property int stage: 0
        onTriggered: {
            if (++ticks>(stage===2?100:36)){console.error("timeout",stage,framesA,framesB);Qt.exit(2);return}
            if(tiles.count<2)return
            let a=tiles.itemAt(0),b=tiles.itemAt(1)
            if(stage===2&&ticks<=64){
                if(ticks===64){console.log("Before boundary check",framesA,framesB);framesA=0;framesB=0}
                return
            }
            if(framesA<20||framesB<20||!a.hasFrame||!b.hasFrame||!a.mode||!b.mode)return
            console.log("Video sinks",stage,a.mode,framesA,b.mode,framesB)
            framesA=0;framesB=0;ticks=0
            if(stage===0){b.zoom=2}
            if(stage===1)seek(now-600000)
            if(stage===2){seek(0)}
            if(stage===3){console.log("Alerts",alertRows.length,"Previews",Object.values(thumbnails).filter(Boolean).length);order=[];Qt.quit()}
            stage++
        }
    }
}
