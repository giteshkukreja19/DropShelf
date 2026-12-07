import Foundation

/// Extract a flat UI element from a local background. Only background connected
/// to the crop border is removed; text and enclosed holes inside buttons survive.
/// Complex photographs should use Vision or manual selection instead.
enum ShelfRegionMatte {
    static func alpha(_ pixels:[UInt8],width:Int,height:Int,background:ShelfGlyphAnalysis.RGB)->[UInt8]? {
        guard width>=4,height>=4,width<=1600,height<=1600,pixels.count==width*height*4 else{return nil}
        let count=width*height
        var removed=[Bool](repeating:false,count:count),queue:[Int]=[]
        queue.reserveCapacity(min(count,4096))
        func matches(_ i:Int)->Bool {
            let d=ShelfGlyphAnalysis.pixel(pixels,i*4)-background
            return d.norm<400 || pixels[i*4+3]<32
        }
        func push(_ i:Int){if !removed[i] && matches(i){removed[i]=true;queue.append(i)}}
        for x in 0..<width{push(x);push((height-1)*width+x)}
        for y in 0..<height{push(y*width);push(y*width+width-1)}
        var head=0
        while head<queue.count {
            let i=queue[head];head+=1;let x=i%width,y=i/width
            if x>0{push(i-1)};if x+1<width{push(i+1)};if y>0{push(i-width)};if y+1<height{push(i+width)}
        }
        let fraction=Double(queue.count)/Double(count)
        // Don't turn an arbitrary crop into a noisy silhouette. Rectangular
        // fully opaque layers remain valid and don't need a stored matte.
        guard fraction>0.005,fraction<0.94 else{return nil}
        var alpha=[UInt8](repeating:255,count:count)
        for i in alpha.indices {
            if removed[i]{alpha[i]=0;continue}
            let x=i%width,y=i/width
            let near=(x>0 && removed[i-1]) || (x+1<width && removed[i+1]) || (y>0 && removed[i-width]) || (y+1<height && removed[i+width])
            if near {
                let distance=sqrt((ShelfGlyphAnalysis.pixel(pixels,i*4)-background).norm)
                alpha[i]=UInt8(max(0,min(255,(distance-10)/45*255)).rounded())
            }
        }
        return alpha
    }
}
