import Foundation

/// Streaming RMS envelope. Each track is analyzed separately; any active
/// track protects the video at that instant. Memory scales with duration, not PCM.
struct ShelfSilenceAnalysis {
    let step:Double
    private(set) var power:[Double]
    private(set) var counts:[Int]
    init(duration:Double,step:Double=0.05) {
        self.step=step
        let n=max(1,Int(ceil(duration/step)))
        power=Array(repeating:0,count:n);counts=Array(repeating:0,count:n)
    }
    mutating func ingest(_ samples:[Float],channels:Int,sampleRate:Double,start:Double) {
        guard channels>0,sampleRate.isFinite,sampleRate>0,start.isFinite,abs(start)<1_000_000 else{return}
        let frames=samples.count/channels
        guard frames>0 else{return}
        var frame=0
        // Accumulate at bucket boundaries rather than computing a division for each channel.
        while frame<frames {
            let t=start+Double(frame)/sampleRate
            let bucket=Int(floor(t/step))
            let boundary=(Double(bucket+1)*step-start)*sampleRate
            let stop=min(frames,max(frame+1,Int(ceil(boundary))))
            if power.indices.contains(bucket) {
                var sum=0.0
                for i in frame..<stop {
                    var peak=0.0
                    for c in 0..<channels {
                        let value=Double(samples[i*channels+c]);if value.isFinite {peak=max(peak,abs(value))}
                    }
                    sum+=peak*peak
                }
                power[bucket]+=sum;counts[bucket]+=stop-frame
            }
            frame=stop
        }
    }
    func activity(threshold:Double)->[Bool] {
        let limit=pow(10,threshold/10)
        return power.indices.map{counts[$0]>0 && power[$0]/Double(counts[$0])>=limit}
    }
    static func speechRanges(active:[Bool],step:Double,duration:Double,minimum:Double,padding:Double=0.12)->[ShelfCorePolicy.VideoInterval] {
        var ranges:[ShelfCorePolicy.VideoInterval]=[],cursor=0.0,i=0
        while i<active.count {
            if active[i]{i+=1;continue}
            let first=i;while i<active.count && !active[i]{i+=1}
            let a=Double(first)*step,b=min(duration,Double(i)*step)
            guard b-a+1e-8>=minimum else{continue}
            let pad=min(padding,(b-a)*0.20),lo=a==0 ? 0:a+pad,hi=b>=duration ? duration:b-pad
            if lo>cursor {ranges.append(.init(start:cursor,end:lo))}
            cursor=max(cursor,hi)
        }
        if duration>cursor {ranges.append(.init(start:cursor,end:duration))}
        return ranges
    }
}
