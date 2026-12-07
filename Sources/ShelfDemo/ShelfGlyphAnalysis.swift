import Foundation

/// Small, bounded, platform-independent glyph analysis. The same algorithm is
/// used for detection, original glyph masks, and full-resolution export repair.
enum ShelfGlyphAnalysis {
    struct RGB: Equatable {
        let r:Double,g:Double,b:Double
        init(_ r:Double,_ g:Double,_ b:Double){self.r=r;self.g=g;self.b=b}
        static func +(a:Self,b:Self)->Self{.init(a.r+b.r,a.g+b.g,a.b+b.b)}
        static func -(a:Self,b:Self)->Self{.init(a.r-b.r,a.g-b.g,a.b-b.b)}
        static func *(a:Self,b:Double)->Self{.init(a.r*b,a.g*b,a.b*b)}
        func dot(_ other:Self)->Double{r*other.r+g*other.g+b*other.b}
        var norm:Double{dot(self)}
    }
    struct InkBounds:Equatable {let x:Int,y:Int,width:Int,height:Int}
    struct Mask {let coverage:[UInt8];let bounds:InkBounds;let density:Double}
    static func pixel(_ data:[UInt8],_ offset:Int)->RGB {
        .init(Double(data[offset]),Double(data[offset+1]),Double(data[offset+2]))
    }
    static func median(_ values:[RGB])->RGB? {
        guard !values.isEmpty else{return nil}
        let m=values.count/2
        return .init(values.map(\.r).sorted()[m],values.map(\.g).sorted()[m],values.map(\.b).sorted()[m])
    }
    /// Estimate a local background per column/row, using strips immediately
    /// outside the ink. This removes the flat-rectangle artifact on gradients.
    /// The fallback is used when edges contain other foreground content.
    static func backgroundLine(_ bytes:[UInt8],width:Int,height:Int,alongColumns:Bool,fallback:RGB)->([RGB],[RGB])? {
        guard width>0,height>0,width<=2048,height<=2048,bytes.count==width*height*4 else{return nil}
        let n=alongColumns ? width:height,m=alongColumns ? height:width
        let depth=max(1,min(3,m/6))
        func edge(_ i:Int,_ last:Bool)->RGB {
            var candidates:[RGB]=[]
            for j in 0..<depth {
                let k=last ? m-1-j:j
                let x=alongColumns ? i:k,y=alongColumns ? k:i
                let p=pixel(bytes,(y*width+x)*4)
                if (p-fallback).norm<3600 {candidates.append(p)}
            }
            return median(candidates) ?? fallback
        }
        return ((0..<n).map{edge($0,false)},(0..<n).map{edge($0,true)})
    }
    static func mask(_ bytes:[UInt8],width:Int,height:Int,foreground:RGB,background:RGB,repair:Bool)->Mask? {
        guard width>0,height>0,width<=2048,height<=2048,bytes.count==width*height*4,(foreground-background).norm>625 else{return nil}
        let vertical=width>=height
        guard let (first,last)=backgroundLine(bytes,width:width,height:height,alongColumns:vertical,fallback:background) else{return nil}
        let depth=vertical ? height:width
        var coverage=[UInt8](repeating:0,count:width*height)
        var left=width,top=height,right=0,bottom=0,inkCount=0
        for y in 0..<height {for x in 0..<width {
            let i=y*width+x,axis=vertical ? x:y,other=vertical ? y:x
            let t=Double(other)/Double(max(1,depth-1))
            let local=first[axis]*(1-t)+last[axis]*t
            let bg=local,delta=foreground-bg,norm=delta.norm
            guard norm>625 else{continue}
            let p=pixel(bytes,i*4),difference=p-bg
            let amount=max(0,min(1,difference.dot(delta)/norm))
            let residual=difference-delta*amount
            // Reject nearby unrelated colors even when their luminance is similar.
            guard residual.norm < max(400,norm*0.16),amount >= 0.045 else{continue}
            coverage[i]=UInt8((amount*255).rounded())
            if amount>0.12 {left=min(left,x);top=min(top,y);right=max(right,x+1);bottom=max(bottom,y+1);inkCount+=1}
        }}
        let density=Double(inkCount)/Double(width*height)
        guard right>left,bottom>top,density>0.003,density<0.87 else{return nil}
        if repair {
            // Compressed screenshots often have a dark/bright ringing fringe
            // beyond the nominal antialiased glyph. Dilate locally in O(pixels)
            // rather than painting the entire OCR box or using a radius-squared loop.
            let radius=min(6,max(1,Int(ceil(Double(bottom-top)*0.12))))
            var horizontal=[UInt8](repeating:0,count:width*height)
            for y in 0..<height {
                var distance=radius+1
                for x in 0..<width {let i=y*width+x;distance=coverage[i]>12 ? 0:min(radius+1,distance+1);if distance<=radius {horizontal[i]=255}}
                distance=radius+1
                for x in stride(from:width-1,through:0,by:-1){let i=y*width+x;distance=coverage[i]>12 ? 0:min(radius+1,distance+1);if distance<=radius{horizontal[i]=255}}
            }
            coverage=horizontal
            for x in 0..<width {
                var distance=radius+1
                for y in 0..<height{let i=y*width+x;distance=horizontal[i]>0 ? 0:min(radius+1,distance+1);if distance<=radius{coverage[i]=255}}
                distance=radius+1
                for y in stride(from:height-1,through:0,by:-1){let i=y*width+x;distance=horizontal[i]>0 ? 0:min(radius+1,distance+1);if distance<=radius{coverage[i]=255}}
            }
        }
        return .init(coverage:coverage,bounds:.init(x:left,y:top,width:right-left,height:bottom-top),density:density)
    }
    /// Fill only the expanded glyph footprint using nearest unaffected pixels.
    /// Four linear sweeps recover local color variation, and two bounded
    /// smoothing passes suppress seams. The source outside the mask is copied
    /// byte-for-byte. This is deliberately a lightweight local approximation,
    /// not a claim of generative photographic reconstruction.
    static func repairedRGBA(_ bytes:[UInt8],width:Int,height:Int,mask:[UInt8],fallback:RGB)->[UInt8]? {
        guard width>0,height>0,width<=2048,height<=2048,width*height<=1_200_000,bytes.count==width*height*4,mask.count==width*height else{return nil}
        let count=width*height
        var left=[Int32](repeating:-1,count:count),right=left,up=left,down=left
        for y in 0..<height {
            var known:Int32 = -1
            for x in 0..<width {let i=y*width+x;if mask[i]==0{known=Int32(i)} else{left[i]=known}}
            known = -1
            for x in stride(from:width-1,through:0,by:-1){let i=y*width+x;if mask[i]==0{known=Int32(i)}else{right[i]=known}}
        }
        for x in 0..<width {
            var known:Int32 = -1
            for y in 0..<height {let i=y*width+x;if mask[i]==0{known=Int32(i)}else{up[i]=known}}
            known = -1
            for y in stride(from:height-1,through:0,by:-1){let i=y*width+x;if mask[i]==0{known=Int32(i)}else{down[i]=known}}
        }
        var output=bytes
        func channel(_ value:Double)->UInt8{UInt8(max(0,min(255,value)).rounded())}
        for i in 0..<count where mask[i]>0 {
            var total=0.0,sum=RGB(0,0,0)
            for value in [left[i],right[i],up[i],down[i]] where value>=0 {
                let index=Int(value),distance=Double(abs(index%width-i%width)+abs(index/width-i/width))
                let weight=1/max(1,distance);sum=sum+pixel(bytes,index*4)*weight;total+=weight
            }
            let fill=total>0 ? sum*(1/total):fallback
            output[i*4]=channel(fill.r);output[i*4+1]=channel(fill.g);output[i*4+2]=channel(fill.b)
        }
        // Relax only the filled pixels, anchoring every known neighbor to the
        // untouched source. Keep the original alpha (screen captures are opaque).
        for _ in 0..<2 {
            var next=output
            for i in 0..<count where mask[i]>0 {
                let x=i%width,y=i/width
                let neighbors=[x>0 ? i-1:-1,x+1<width ? i+1:-1,y>0 ? i-width:-1,y+1<height ? i+width:-1].filter{$0>=0}
                guard !neighbors.isEmpty else{continue}
                let sum=neighbors.reduce(RGB(0,0,0)){$0+pixel(output,$1*4)}
                let value=pixel(output,i*4)*0.45+sum*(0.55/Double(neighbors.count))
                next[i*4]=channel(value.r);next[i*4+1]=channel(value.g);next[i*4+2]=channel(value.b)
            }
            output=next
        }
        return output
    }

}
