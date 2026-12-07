import Foundation

/// Connected flat-colour regions in screenshot pixel coordinates. Reject the
/// enclosing canvas, not every region touching its edge (cropped UI is common).
enum ShelfFlatRegionDetector {
    struct Region: Equatable {let rect:ShelfEditRect;let pixels:Int}
    static func detect(_ bytes:[UInt8],width w:Int,height h:Int)->[Region] {
        guard w>=8,h>=6,w<=600,h<=600,bytes.count==w*h*4 else{return []}
        var visited=[Bool](repeating:false,count:w*h),regions:[Region]=[]
        for seed in visited.indices where !visited[seed] {
            visited[seed]=true;let k=seed*4;guard bytes[k+3]>240 else{continue}
            let r=Int(bytes[k]),g=Int(bytes[k+1]),b=Int(bytes[k+2])
            var queue=[seed],head=0,l=seed%w,right=l,t=seed/w,bottom=t
            while head<queue.count {
                let i=queue[head];head+=1;let x=i%w,y=i/w
                l=min(l,x);right=max(right,x);t=min(t,y);bottom=max(bottom,y)
                for j in [x>0 ? i-1:-1,x+1<w ? i+1:-1,y>0 ? i-w:-1,y+1<h ? i+w:-1] where j>=0 && !visited[j] {
                    let k=j*4
                    if bytes[k+3]>240 && abs(Int(bytes[k])-r)<=12 && abs(Int(bytes[k+1])-g)<=12 && abs(Int(bytes[k+2])-b)<=12 {visited[j]=true;queue.append(j)}
                }
            }
            let bw=right-l+1,bh=bottom-t+1,area=bw*bh
            guard bw>=8,bh>=6,Double(area)>=Double(w*h)*0.002,Double(area)<=Double(w*h)*0.82,
                  Double(queue.count)/Double(area)>0.42,Double(bw)/Double(bh)<18,Double(bh)/Double(bw)<18 else{continue}
            // Exclude a surrounding background or edge strip, but keep large
            // horizontal buttons (including cropped tops/edges).
            if bw>=Int(Double(w)*0.96) && bh>=Int(Double(h)*0.90){continue}
            if bw>=Int(Double(w)*0.98) && bh<=max(6,h/15){continue}
            if bh>=Int(Double(h)*0.98) && bw<=max(6,w/15){continue}
            let rect=ShelfEditRect(x:Double(l)/Double(w),y:Double(t)/Double(h),width:Double(bw)/Double(w),height:Double(bh)/Double(h))
            regions.append(.init(rect:rect,pixels:queue.count))
        }
        return Array(regions.sorted{$0.pixels>$1.pixels}.prefix(32))
    }
}
