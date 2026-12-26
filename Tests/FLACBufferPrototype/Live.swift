import Foundation
import AVFoundation
import CoreAudio
import Darwin

@_silgen_name("tf_create") func tfCreate(_ kind:Int32,_ minutes:Int32)->UnsafeMutableRawPointer?
@_silgen_name("tf_append") func tfAppend(_ p:UnsafeMutableRawPointer,_ l:UnsafePointer<Float>,_ r:UnsafePointer<Float>,_ m:UnsafePointer<Float>,_ n:Int32)->Int32
@_silgen_name("tf_bytes") func tfBytes(_ p:UnsafeMutableRawPointer)->Int64
@_silgen_name("tf_destroy") func tfDestroy(_ p:UnsafeMutableRawPointer)
func cpuSeconds() -> Double {
    var info = rusage()
    getrusage(RUSAGE_SELF, &info)
    return Double(info.ru_utime.tv_sec + info.ru_stime.tv_sec) + Double(info.ru_utime.tv_usec + info.ru_stime.tv_usec) / 1_000_000
}
@main struct Bench {
 static func main() throws {
    setbuf(stdout,nil)
    let mode = ProcessInfo.processInfo.arguments.dropFirst().first ?? "capture"
    guard ["encode","pcm","flac"].contains(mode) else { fatalError("invalid mode") }
    var a = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultInputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
    var id: AudioObjectID=0, n=UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&id)==noErr else { fatalError("default input") }
    let input = try SynchronizedInput(inputDevice:id)
    defer { input.stop() }
    let layout = AVAudioChannelLayout(layoutTag:kAudioChannelLayoutTag_MPEG_3_0_B)!
    let sourceFormat=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:input.sampleRate,interleaved:false,channelLayout:layout)
    let targetFormat=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,interleaved:false,channelLayout:layout)
    let source=AVAudioPCMBuffer(pcmFormat:sourceFormat,frameCapacity:8192)!
    let output=AVAudioPCMBuffer(pcmFormat:targetFormat,frameCapacity:AVAudioFrameCount(ceil(8192*48000/input.sampleRate)+128))!
    let converter = mode == "capture" || input.sampleRate == 48000 ? nil : AVAudioConverter(from:sourceFormat,to:targetFormat)
    let store = mode == "encode" ? try SegmentStore(sampleRate:48000,minutes:1) : nil
    let proto:UnsafeMutableRawPointer? = mode == "encode" ? nil : tfCreate(mode == "flac" ? 1 : 0, 1)
    defer {if let proto {tfDestroy(proto)}}
    try input.start()
    let start=DispatchTime.now().uptimeNanoseconds, startCPU=cpuSeconds()
    var frames=0
    while DispatchTime.now().uptimeNanoseconds-start < 20_000_000_000 {
      usleep(20_000)
      if let issue=input.issue {throw ReplayError.message(issue)}
      while input.pull(into:source)>0 {
        let result: AVAudioPCMBuffer
        if let converter {
          var supplied=false,err:NSError?
          let status=converter.convert(to:output,error:&err){_,p in if supplied {p.pointee = .noDataNow;return nil};supplied=true;p.pointee = .haveData;return source}
          if let err {throw err};guard status != .error else {fatalError("convert")};result=output
        } else {result=source}
        frames += Int(result.frameLength)
        if let c=result.floatChannelData, result.frameLength>0 {
          if let store {try store.append(systemLeft:c[1],systemRight:c[2],microphone:c[0],count:Int(result.frameLength))}
          if let proto {precondition(tfAppend(proto,c[1],c[2],c[0],Int32(result.frameLength))==0)}
        }
      }
    }
    let elapsed=Double(DispatchTime.now().uptimeNanoseconds-start)/1e9
    if let proto {print("payload_bytes=\(tfBytes(proto))")}; print("mode=\(mode) input_rate=\(input.sampleRate) elapsed=\(elapsed) cpu_pct_one_core=\((cpuSeconds()-startCPU)/elapsed*100) frames=\(frames)")
 }
}
