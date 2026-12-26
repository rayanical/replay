import Foundation
@main struct DurationSettingsCheck {
 static func main() {
    UserDefaults.standard.removeObject(forKey: "bufferMode")
    let model = ReplayModel.shared
    precondition(model.bufferMode == .aac)
    model.setBufferMode(.flac)
    precondition(ReplayModel().bufferMode == .flac)
    for seconds in [30, 120, 300, 600] { model.quickSeconds = seconds; precondition(model.quickSeconds == seconds) }
    model.quickSeconds = 0; precondition(model.quickSeconds == 1)
    model.quickSeconds = 3601; precondition(model.quickSeconds == 3600)
    for minutes in [1, 15, 60] { model.minutes = minutes; precondition(model.minutes == minutes) }
    model.minutes = 0; precondition(model.minutes == 1)
    model.minutes = 61; precondition(model.minutes == 60)
    model.minutes = 15; model.quickSeconds = 30
    model.automaticallyTranscribe = false; model.setBufferMode(.pcm); model.setScreenEnabled(true)
    model.screenFormat = .hevc
    model.failScreenReplayTest()
    precondition(model.error == nil)
    precondition(model.screenEnabled && !model.screenIsRecording && model.screenStatus?.contains("unavailable") == true)
    let relaunched = ReplayModel()
    precondition(relaunched.screenEnabled && relaunched.minutes == 15 && relaunched.quickSeconds == 30)
    precondition(!relaunched.automaticallyTranscribe && relaunched.bufferMode == .pcm)
    precondition(relaunched.screenFormat == .hevc)
    relaunched.screenFormat = .h264
    relaunched.setScreenEnabled(false)
    precondition(!ReplayModel().screenEnabled)
    print("Preferences survive restart and screen failure; explicit disable persists")
 }
}
