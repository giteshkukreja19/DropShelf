import Foundation

/// Limited vector tracing for a flat UI control. The native fill is separate
/// from the embedded icon/text raster, so both remain independently editable.
/// Reject photographs and multicolor regions instead of pretending to trace them.
enum ShelfFlatShapeTrace {
    struct Result {let fill:[UInt8];let content:[UInt8];let cornerRatio:Double;let contentCount:Int}
    static func analyze(_ pixels:[UInt8],width w:Int,height h:Int,silhouette:[UInt8]?)->Result? {
        guard w>=8,h>=8,w<=1600,h<=1600,w*h<=1_500_000,pixels.count==w*h*4,silhouette.map({$0.count==w*h}) ?? true else{return nil}
        let count=w*h
        var histogram:[Int:(count:Int,r:Int,g:Int,b:Int)]=[:]
        for i in 0..<count where pixels[i*4+3]>240 && (silhouette?[i] ?? 255)>220 {
            let k=i*4,r=Int(pixels[k]),g=Int(pixels[k+1]),b=Int(pixels[k+2]);let key=(r/16)*256+(g/16)*16+b/16
            let old=histogram[key] ?? (0,0,0,0);histogram[key]=(old.count+1,old.r+r,old.g+g,old.b+b)
        }
        guard let dominant=histogram.values.max(by:{$0.count<$1.count}),dominant.count>0 else{return nil}
        let fill=[dominant.r/dominant.count,dominant.g/dominant.count,dominant.b/dominant.count]
        func difference(_ i:Int)->Int {let k=i*4,r=Int(pixels[k])-fill[0],g=Int(pixels[k+1])-fill[1],b=Int(pixels[k+2])-fill[2];return r*r+g*g+b*b}
        var eligible=0,flat=0
        for i in 0..<count where (silhouette?[i] ?? 255)>200 && pixels[i*4+3]>240 {eligible+=1;if difference(i)<35*35 {flat+=1}}
        guard eligible>count/4,Double(flat)/Double(eligible)>=0.53 else{return nil}
        // Reject background-connected edge pixels. Remaining interior content
        // becomes a transparent PNG with its original native pixel dimensions.
        var content=[UInt8](repeating:0,count:pixels.count),contentCount=0
        for i in 0..<count {
            let x=i%w,y=i/w,alpha=Int(silhouette?[i] ?? 255)
            guard x>0,y>0,x<w-1,y<h-1,alpha>210,pixels[i*4+3]>0 else{continue}
            let d=sqrt(Double(difference(i)))
            if d<26 {continue}
            let a=Int(min(1,max(0,(d-26)/22))*Double(pixels[i*4+3]))
            guard a>0 else{continue}
            contentCount+=1
            for c in 0..<3 {content[i*4+c]=UInt8(Int(pixels[i*4+c])*a/255)}
            content[i*4+3]=UInt8(a)
        }
        // Estimate the top-left/right corner inset from the actual mask. A
        // clipped/rectangular edge yields zero, rather than invented roundness.
        var corner=0.0
        if let silhouette {
            let first=(0..<w).first{silhouette[$0]>200},last=(0..<w).last{silhouette[$0]>200}
            if let first,let last {corner=Double(min(first,w-1-last))/Double(min(w,h))}
        }
        return .init(fill:fill.map{UInt8($0)},content:content,cornerRatio:min(0.48,max(0,corner)),contentCount:contentCount)
    }
}
