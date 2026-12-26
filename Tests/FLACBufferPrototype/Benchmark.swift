// Throwaway performance prototype. Run through run.sh; this is not app code.
import Foundation
import AVFoundation
import Darwin
@_silgen_name("tf_create") func create(_ kind:Int32,_ minutes:Int32)->UnsafeMutableRawPointer?
@_silgen_name("tf_append") func append(_ p:UnsafeMutableRawPointer,_ l:UnsafePointer<Float>,_ r:UnsafePointer<Float>,_ m:UnsafePointer<Float>,_ n:Int32)->Int32
@_silgen_name("tf_bytes") func bytes(_ p:UnsafeMutableRawPointer)->Int64
@_silgen_name("tf_framecount") func framecount(_ p:UnsafeMutableRawPointer)->Int64
@_silgen_name("tf_begin") func begin(_ p:UnsafeMutableRawPointer)->Int32
@_silgen_name("tf_read") func read(_ p:UnsafeMutableRawPointer,_ l:UnsafeMutablePointer<UnsafePointer<Float>?>,_ r:UnsafeMutablePointer<UnsafePointer<Float>?>,_ m:UnsafeMutablePointer<UnsafePointer<Float>?>)->Int32
@_silgen_name("tf_destroy") func destroy(_ p:UnsafeMutableRawPointer)
func cpu()->Double {var x=rusage();getrusage(RUSAGE_SELF,&x);return Double(x.ru_utime.tv_sec+x.ru_stime.tv_sec)+Double(x.ru_utime.tv_usec+x.ru_stime.tv_usec)/1e6}
func peak()->Double {var x=rusage();getrusage(RUSAGE_SELF,&x);return Double(x.ru_maxrss)/1e6}
func now()->Double {Double(DispatchTime.now().uptimeNanoseconds)/1e9}
@main struct Benchmark {static func main() throws {
 setbuf(stdout,nil)
 let args=CommandLine.arguments;let mode=args[1];let minutes=Int(args[2])!;let fixture=args[3]
 let input=try AVAudioFile(forReading:URL(fileURLWithPath:fixture));precondition(input.processingFormat.channelCount==3 && input.processingFormat.sampleRate==48000)
 let buf=AVAudioPCMBuffer(pcmFormat:input.processingFormat,frameCapacity:AVAudioFrameCount(input.length))!;try input.read(into:buf);let channels=buf.floatChannelData!;let fixtureFrames=Int(buf.frameLength);precondition(fixtureFrames%960==0)
 let store:SegmentStore?=mode=="aac" ? try SegmentStore(sampleRate:48000,minutes:minutes) : nil
 let proto:UnsafeMutableRawPointer?=mode=="pcm" ? create(0,Int32(minutes)) : mode=="flac" ? create(1,Int32(minutes)) : nil
 if mode != "aac" {precondition(proto != nil)};defer{if let proto {destroy(proto)}}
 let extraSeconds=args.count>4 ? Int(args[4])! : 0
 let totalFrames=(minutes*60+extraSeconds)*48000;let keptFrames=minutes*60*48000;let firstFrame=max(0,totalFrames-keptFrames);let start=now(),startCPU=cpu()
 for i in stride(from:0,to:totalFrames,by:960) {let pos=i%fixtureFrames;let l=channels[0].advanced(by:pos),r=channels[1].advanced(by:pos),m=channels[2].advanced(by:pos);if let store {try store.append(systemLeft:l,systemRight:r,microphone:m,count:960)} else {precondition(append(proto!,l,r,m,960)==0)}}
 let processCPU=cpu()-startCPU,processWall=now()-start
 let retained = try store.map { try $0.snapshot(minutes:minutes).packets.reduce(Int64(0)) { $0 + Int64($1.count) } } ?? proto.map { bytes($0) } ?? 0
 let peakBuffer=peak()
 print("BUFFER mode=\(mode) minutes=\(minutes) frames=\(totalFrames) cpu_seconds=\(processCPU) wall_seconds=\(processWall) realtime_cpu_pct=\(processCPU/Double(minutes*60+extraSeconds)*100) payload_MB=\(Double(retained)/1e6) peak_rss_MB=\(peakBuffer)")
 let url=URL(fileURLWithPath:"/private/tmp/tf-prototype-\(mode)-\(minutes).m4a");try? FileManager.default.removeItem(at:url)
 let saveStart=now(),saveCPU=cpu();var outputFrames=0
 if let store {let snapshot=try store.snapshot(minutes:minutes);outputFrames=Int(snapshot.validFrames);try SegmentStore.export(snapshot:snapshot,to:url)} else {
   precondition(begin(proto!)==0);let encoder=try SegmentStore(sampleRate:48000,minutes:minutes)
   var l:UnsafePointer<Float>?,r:UnsafePointer<Float>?,m:UnsafePointer<Float>?
   while true {let n=Int(read(proto!,&l,&r,&m));if n<0 {fatalError("decode failure")};if n==0 {break};try encoder.append(systemLeft:l!,systemRight:r!,microphone:m!,count:n);outputFrames+=n}
   precondition(outputFrames==keptFrames,"missing decoded frames")
   let snapshot=try encoder.snapshot(minutes:minutes);try SegmentStore.export(snapshot:snapshot,to:url)
 }
 let saveElapsed=now()-saveStart,saveUsed=cpu()-saveCPU
 let fileSize=(try FileManager.default.attributesOfItem(atPath:url.path)[.size] as! NSNumber).int64Value
 print("SAVE mode=\(mode) minutes=\(minutes) seconds=\(saveElapsed) cpu_seconds=\(saveUsed) peak_rss_MB=\(peak()) input_frames=\(outputFrames) file_MB=\(Double(fileSize)/1e6)")
 if let proto {precondition(begin(proto)==0);var l:UnsafePointer<Float>?,r:UnsafePointer<Float>?,m:UnsafePointer<Float>?;var pos=0,checks=0;while true {let n=Int(read(proto,&l,&r,&m));if n<0 {fatalError("decode failure")};if n==0 {break};for j in stride(from:0,to:n,by:128){let i=(firstFrame+pos+j)%fixtureFrames;precondition(abs(l![j]-channels[0][i])<=1.0/32768 && abs(r![j]-channels[1][i])<=1.0/32768 && abs(m![j]-channels[2][i])<=1.0/32768,"sample mismatch at \(pos+j)");checks+=1};pos+=n};precondition(pos==keptFrames);print("VERIFY mode=\(mode) checked_frames=\(checks) decoded_frames=\(pos)")}
 try? FileManager.default.removeItem(at:url)
}}
