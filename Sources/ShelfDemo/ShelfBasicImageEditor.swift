import AppKit
import SwiftUI
import CoreImage
import CoreText
import ImageIO
import UniformTypeIdentifiers
import Vision
import CompositorSelection

// Typography matching is deterministic and local. Inputs are normalized ink coverage.
private enum ShelfTypographyScore {
    static func structuralLoss(_ a:[Double],_ b:[Double],width:Int,height:Int)->Double {
        guard width>0,height>0,a.count==width*height,b.count==a.count else{return 1}
        var total=0.0,weight=0.0
        for y in stride(from:0,to:height,by:8) {for x in stride(from:0,to:width,by:8) {
            var sa=0.0,sb=0.0,aa=0.0,bb=0.0,ab=0.0,n=0.0
            for yy in y..<min(y+8,height) {for xx in x..<min(x+8,width) {
                let i=yy*width+xx,u=a[i],v=b[i]
                sa+=u;sb+=v;aa+=u*u;bb+=v*v;ab+=u*v;n+=1
            }}
            let ma=sa/n,mb=sb/n,va=max(0,aa/n-ma*ma),vb=max(0,bb/n-mb*mb),cov=ab/n-ma*mb
            let similarity=((2*ma*mb+0.0001)*(2*cov+0.0009))/((ma*ma+mb*mb+0.0001)*(va+vb+0.0009))
            // Ignore empty background blocks; evaluate the lettering itself.
            let mass=sa+sb
            total+=mass*(1-max(0,min(1,similarity)));weight+=mass
        }}
        return total/max(1e-9,weight)
    }
    static func strokeWidth(_ a:[Double],width:Int,height:Int)->Double {
        // Ink area / perimeter estimates stroke width without an expensive skeleton.
        var area=0.0,perimeter=0.0
        for y in 0..<height {for x in 0..<width {
            let i=y*width+x,v=a[i]
            area+=v
            perimeter+=abs(v-(x>0 ? a[i-1]:0))+abs(v-(y>0 ? a[i-width]:0))
            if x==width-1{perimeter+=v};if y==height-1{perimeter+=v}
        }}
        return 2*area/max(1e-9,perimeter)
    }
    static func combined(glyph:Double,structure:Double,stroke:Double,proportion:Double,spacing:Double)->Double {
        0.35*glyph+0.25*structure+0.15*stroke+0.15*proportion+0.10*spacing
    }
}

// A stylized opening double quote can be read by OCR as two sixes. Verify
// two similarly shaped, bottom-heavy glyphs WITHOUT enclosed counters first.
// Never rewrite genuine numeric text based on the recognized string alone.
private enum ShelfQuoteGeometry {
    static func openingPair(_ mask:[Bool],width w:Int,height h:Int)->Bool {
        guard w>=8,h>=8,w<=128,h<=128,mask.count==w*h else{return false}
        var seen=Set<Int>(),parts=[[Int]]()
        for start in mask.indices where mask[start] && !seen.contains(start) {
            var q=[start],head=0;seen.insert(start)
            while head<q.count {let i=q[head];head+=1;let x=i%w,y=i/w
                for yy in max(0,y-1)...min(h-1,y+1) {for xx in max(0,x-1)...min(w-1,x+1) {
                    let j=yy*w+xx;if mask[j] && seen.insert(j).inserted{q.append(j)}
                }}
            }
            if q.count>=max(5,w*h/120){parts.append(q)}
        }
        guard parts.count==2 else{return false}
        parts.sort{($0.map{$0%w}.min() ?? 0)<($1.map{$0%w}.min() ?? 0)}
        var stats=[(Int,Int,Int,Int,Int)]()
        for part in parts {
            let xs=part.map{$0%w},ys=part.map{$0/w}
            guard let l=xs.min(),let r=xs.max(),let t=ys.min(),let b=ys.max() else{return false}
            let bw=r-l+1,bh=b-t+1
            guard bh>=6,bw>=3,Double(bw)/Double(bh)>=0.28,Double(bw)/Double(bh)<=1.15 else{return false}
            let top=part.filter{$0/w<t+bh/2}.count
            guard Double(top)/Double(part.count)<0.46 else{return false}
            // Flood exterior background with four-neighbor connectivity; a real
            // numeral six normally contains an enclosed counter in its bowl.
            let ww=bw+2,hh=bh+2;var ink=[Bool](repeating:false,count:ww*hh)
            for i in part {ink[(i/w-t+1)*ww+i%w-l+1]=true}
            var reachable=[Bool](repeating:false,count:ink.count),q=[0],head=0;reachable[0]=true
            while head<q.count {let i=q[head];head+=1;let x=i%ww,y=i/ww
                for (xx,yy) in [(x-1,y),(x+1,y),(x,y-1),(x,y+1)] where xx>=0 && yy>=0 && xx<ww && yy<hh {
                    let j=yy*ww+xx;if !ink[j] && !reachable[j]{reachable[j]=true;q.append(j)}
                }
            }
            let holes=ink.indices.filter{!ink[$0] && !reachable[$0]}.count
            guard holes<=max(1,bw*bh/80) else{return false}
            stats.append((l,r,t,b,part.count))
        }
        let a=stats[0],b=stats[1],ah=a.3-a.2+1,bh=b.3-b.2+1,aw=a.1-a.0+1,bw=b.1-b.0+1
        let gap=b.0-a.1-1
        return Double(min(ah,bh))/Double(max(ah,bh))>=0.72 && Double(min(aw,bw))/Double(max(aw,bw))>=0.65 && Double(min(a.4,b.4))/Double(max(a.4,b.4))>=0.55 && abs(a.2-b.2)<=max(2,max(ah,bh)/4) && gap>=0 && gap<=max(aw,bw)
    }
}

// Bounded, color-agnostic scene analysis. Components represent observed flat
// color regions, not a recovered vector document. Text holes remain untouched.
enum ShelfSceneRegions {
    struct Region {
        let x:Int;let y:Int;let width:Int;let height:Int;let count:Int
        let rgb:[Double]
        var area:Int {width*height}
    }
    static func analyze(_ px:[UInt8],width w:Int,height h:Int)->[Region] {
        guard w>0,h>0,w<=640,h<=640,px.count==w*h*4 else{return []}
        var seen=[Bool](repeating:false,count:w*h),queue=[Int](),out=[Region]()
        queue.reserveCapacity(min(w*h,65536))
        for start in 0..<(w*h) where !seen[start] {
            seen[start]=true;let j=start*4
            guard px[j+3]>=250 else{continue}
            let rgb=(Int(px[j]),Int(px[j+1]),Int(px[j+2]))
            queue.removeAll(keepingCapacity:true);queue.append(start)
            var head=0,x0=start%w,x1=x0,y0=start/w,y1=y0
            var sr=0,sg=0,sb=0
            while head<queue.count {
                let k=queue[head];head+=1;let x=k%w,y=k/w,i=k*4
                x0=min(x0,x);x1=max(x1,x);y0=min(y0,y);y1=max(y1,y)
                sr+=Int(px[i]);sg+=Int(px[i+1]);sb+=Int(px[i+2])
                for (xx,yy) in [(x-1,y),(x+1,y),(x,y-1),(x,y+1)] where xx>=0 && xx<w && yy>=0 && yy<h {
                    let n=yy*w+xx,t=n*4
                    if !seen[n],px[t+3]>=250,abs(Int(px[t])-rgb.0)<=9,abs(Int(px[t+1])-rgb.1)<=9,abs(Int(px[t+2])-rgb.2)<=9 {
                        seen[n]=true;queue.append(n)
                    }
                }
            }
            let n=queue.count,bw=x1-x0+1,bh=y1-y0+1
            guard n>=max(8,w*h/30000),max(bw,bh)>=max(5,min(w,h)/80) else{continue}
            out.append(Region(x:x0,y:y0,width:bw,height:bh,count:n,rgb:[Double(sr)/Double(n),Double(sg)/Double(n),Double(sb)/Double(n)]))
        }
        return Array(out.sorted{$0.count>$1.count}.prefix(160))
    }
    static func isOuter(_ r:Region,width w:Int,height h:Int)->Bool {
        let edges=[r.x<=2,r.y<=2,r.x+r.width>=w-2,r.y+r.height>=h-2].filter{$0}.count
        return edges>=3 && r.width>=Int(Double(w)*0.90) && r.height>=Int(Double(h)*0.90)
    }
    static func surfaces(_ regions:[Region],width w:Int,height h:Int)->[Region] {
        guard w>0,h>0 else{return []}
        let n=w*h
        return Array(regions.filter{r in
            let outer=isOuter(r,width:w,height:h)
            if outer {return r.count>=n/4}
            return r.area>=n/35 && r.count>=Int(Double(r.area)*0.58) && r.width>=w/10 && r.height>=h/14
        }.prefix(12))
    }
    // The selection core is Compositor's actual non-contiguous Color Range
    // implementation (WandPixels.c, MIT, Wonder Assembly LLC). Limit it to the
    // proposed crop, sample the antialias colour ramp, and protect foreign ink.
    // Thin diagonal ink occupies very little of its axis-aligned bounding box.
    // Require a genuinely long, straight, connected component rather than
    // relaxing the minimum density for arbitrary scattered color matches.
    static func isLongStroke(_ points:[Int],width:Int,height:Int)->Bool {
        guard width>0,height>0,points.count>=12 else{return false}
        var sx=0.0,sy=0.0,sxx=0.0,syy=0.0,sxy=0.0
        var x0=width,x1=0,y0=height,y1=0
        for i in points {
            let ix=i%width,iy=i/width,x=Double(ix),y=Double(iy)
            sx+=x;sy+=y;sxx+=x*x;syy+=y*y;sxy+=x*y
            x0=min(x0,ix);x1=max(x1,ix);y0=min(y0,iy);y1=max(y1,iy)
        }
        let span=max(x1-x0+1,y1-y0+1)
        guard span>=max(12,min(width,height)/12),points.count>=span/2 else{return false}
        let n=Double(points.count),vx=max(0,sxx/n-(sx/n)*(sx/n)),vy=max(0,syy/n-(sy/n)*(sy/n)),cov=sxy/n-(sx/n)*(sy/n)
        let spread=sqrt(max(0,(vx-vy)*(vx-vy)+4*cov*cov))
        let major=(vx+vy+spread)/2,minor=max(0,(vx+vy-spread)/2)
        return major>=12 && minor<=max(1.5,major*0.012)
    }
    static func containsLongStroke(_ mask:[UInt8],width:Int,height:Int)->Bool {
        guard width>0,height>0,mask.count==width*height else{return false}
        var seen=[Bool](repeating:false,count:mask.count),queue=[Int]()
        for start in mask.indices where mask[start]>0 && !seen[start] {
            queue.removeAll(keepingCapacity:true);queue.append(start);seen[start]=true
            var head=0
            while head<queue.count {
                let i=queue[head];head+=1;let x=i%width,y=i/width
                for yy in max(0,y-1)...min(height-1,y+1) {for xx in max(0,x-1)...min(width-1,x+1) {
                    let j=yy*width+xx
                    if !seen[j] && mask[j]>0 {seen[j]=true;queue.append(j)}
                }}
            }
            if isLongStroke(queue,width:width,height:height){return true}
        }
        return false
    }
    static func segmentMask(_ bytes:[UInt8],width w:Int,height h:Int,foreground:[Double],background:[Double],openLeft:Bool=true,openRight:Bool=true,openTop:Bool=true,openBottom:Bool=true)->[UInt8]? {
        guard w>0,h>0,w<=1600,h<=1600,w*h<=1_200_000,bytes.count==w*h*4,foreground.count==3,background.count==3 else{return nil}
        let delta=(0..<3).map{foreground[$0]-background[$0]},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>=256 else{return nil}
        var eligible=[Bool](repeating:false,count:w*h),fringe=[Bool](repeating:false,count:w*h),plain=0
        for i in 0..<(w*h) {
            let j=i*4;guard bytes[j+3]>=250 else{return nil}
            let d=(0..<3).map{Double(bytes[j+$0])-background[$0]}
            if d.allSatisfy({abs($0)<=12}){plain+=1}
            let a=(0..<3).reduce(0.0){$0+d[$1]*delta[$1]}/norm
            let error=(0..<3).map{abs(d[$0]-a*delta[$0])}.max() ?? 255
            eligible[i]=a>=0.12 && a<=1.30 && error<=min(20,max(5,sqrt(norm)*0.16))
            fringe[i]=a>=0.018 && a<=1.35 && error<=min(15,max(4,sqrt(norm)*0.12))
        }
        guard plain>=max(4,w*h/25) else{return nil}
        var palette=[UInt8]()
        // Include the palette along the original background/ink blend ramp,
        // including modest JPEG colour shifts, not every colour in the crop.
        for step in 3...32 {
            let fraction=Double(step)/25
            for c in 0..<3 {
                let value=background[c]+fraction*delta[c]
                palette.append(UInt8(max(0,min(255,Int(value.rounded())))))
            }
        }
        var mask=[UInt8](repeating:0,count:w*h)
        let count=bytes.withUnsafeBufferPointer { input in
            palette.withUnsafeBufferPointer { colors in
                mask.withUnsafeMutableBufferPointer { output in
                    color_range_mask(input.baseAddress,w,h,w*4,colors.baseAddress,Int32(colors.count/3),nil,0,10,0,output.baseAddress)
                }
            }
        }
        guard count>0 else{return nil}
        // Unlike the previous largest-component fallback, retain disconnected
        // matches inside this local crop. The caller checks other layer masks.
        var core=[Int]();core.reserveCapacity(min(mask.count,Int(count)))
        for i in mask.indices {
            if mask[i]>0 && eligible[i] {core.append(i)} else {mask[i]=0}
        }
        guard core.count>=max(8,w*h/20) || containsLongStroke(mask,width:w,height:h) else{return nil}
        var frontier=core
        for _ in 0..<2 {
            var next=[Int]()
            for i in frontier {let x=i%w,y=i/w
                for yy in max(0,y-1)...min(h-1,y+1) {for xx in max(0,x-1)...min(w-1,x+1) {
                    let j=yy*w+xx
                    if mask[j]==0 && fringe[j] {mask[j]=255;next.append(j)}
                }}
            }
            if next.isEmpty{break};frontier=next
        }
        // A matching core cut off by a non-canvas boundary is not a complete
        // object. Do not publish a destructive partial mask in that case.
        for i in core {let x=i%w,y=i/w
            if (x==0 && !openLeft)||(x==w-1 && !openRight)||(y==0 && !openTop)||(y==h-1 && !openBottom){return nil}
        }
        return mask
    }
    static func segmentRGBA(_ bytes:[UInt8],mask:[UInt8],foreground:[Double],background:[Double])->[UInt8] {
        guard bytes.count==mask.count*4,foreground.count==3,background.count==3 else{return []}
        return ShelfFlatGraphicMatte.rgba(bytes,coverage:mask,background:background,foreground:foreground)
    }

    static func recolor(_ bytes:inout [UInt8],from:[Double],to:[Double]) {
        guard from.count==3,to.count==3,bytes.count%4==0 else{return}
        for i in stride(from:0,to:bytes.count,by:4) where bytes[i+3]>=250 {
            let d=max(abs(Double(bytes[i])-from[0]),max(abs(Double(bytes[i+1])-from[1]),abs(Double(bytes[i+2])-from[2])))
            let a=max(0,min(1,(12-d)/5));if a<=0{continue}
            for c in 0..<3 {bytes[i+c]=UInt8(max(0,min(255,Int((Double(bytes[i+c])+a*(to[c]-from[c])).rounded()))))}
        }
    }
}

// Pixel ownership is independent of OCR strings, image colors and layout templates.
// Assign each near-flat pixel to its closest measured surface before any recoloring.
enum ShelfSceneOwnership {
    struct Surface {
        let x:Int;let y:Int;let width:Int;let height:Int
        let source:[Int];let target:[Int]
    }
    static func recolor(_ bytes:inout [UInt8],width w:Int,height h:Int,surfaces:[Surface])->Bool {
        guard w>0,h>0,w<=20000,h<=20000,w*h<=4_000_000,bytes.count==w*h*4,surfaces.count<=120 else{return false}
        guard surfaces.allSatisfy({$0.x>=0 && $0.y>=0 && $0.width>0 && $0.height>0 && $0.x<=w-$0.width && $0.y<=h-$0.height && $0.source.count==3 && $0.target.count==3 && ($0.source+$0.target).allSatisfy{(0...255).contains($0)}}) else{return false}
        // Large surfaces first; a smaller nested surface wins an equal-color tie.
        let ordered=surfaces.enumerated().sorted{a,b in
            let aa=a.element.width*a.element.height,bb=b.element.width*b.element.height
            return aa==bb ? a.offset<b.offset:aa>bb
        }.map{$0.element}
        var owner=[UInt8](repeating:255,count:w*h),distance=[UInt8](repeating:255,count:w*h)
        for (index,surface) in ordered.enumerated() {
            let r=surface.source[0],g=surface.source[1],b=surface.source[2]
            for y in surface.y..<(surface.y+surface.height) {
                for x in surface.x..<(surface.x+surface.width) {
                    let i=y*w+x,j=i*4
                    guard bytes[j+3]>=250 else{continue}
                    let d=max(abs(Int(bytes[j])-r),max(abs(Int(bytes[j+1])-g),abs(Int(bytes[j+2])-b)))
                    if d<=12,d<=Int(distance[i]){owner[i]=UInt8(index);distance[i]=UInt8(d)}
                }
            }
        }
        for i in owner.indices where owner[i] != 255 {
            let surface=ordered[Int(owner[i])]
            if surface.source==surface.target{continue}
            let weight=min(5,max(0,12-Int(distance[i])))
            if weight==0{continue}
            for c in 0..<3 {
                let j=i*4+c,delta=surface.target[c]-surface.source[c]
                let value=Int(bytes[j])+Int((Double(delta*weight)/5).rounded())
                bytes[j]=UInt8(max(0,min(255,value)))
            }
        }
        return true
    }
    // Recompose mixed boundary pixels of a nested flat panel against its parent.
    // Only the narrow edge band and plausible two-color mixtures qualify.
    static func rematteBoundary(_ output:inout [UInt8],original:[UInt8],width w:Int,height h:Int,panel:Surface,parent:Surface) {
        guard w>0,h>0,w*h<=4_000_000,original.count==w*h*4,output.count==original.count,panel.source.count==3,parent.source.count==3,panel.target.count==3,parent.target.count==3,panel.source != panel.target || parent.source != parent.target else{return}
        let delta=(0..<3).map{Double(panel.source[$0]-parent.source[$0])},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>=64 else{return}
        let band=max(2,min(80,min(panel.width,panel.height)/10))
        let x0=max(0,panel.x-2),y0=max(0,panel.y-2),x1=min(w,panel.x+panel.width+2),y1=min(h,panel.y+panel.height+2)
        guard x0<x1,y0<y1 else{return}
        for y in y0..<y1 {for x in x0..<x1 {
            guard x<panel.x+band || x>=panel.x+panel.width-band || y<panel.y+band || y>=panel.y+panel.height-band else{continue}
            let j=(y*w+x)*4;guard original[j+3]>=250 else{continue}
            let d=(0..<3).map{Double(Int(original[j+$0])-parent.source[$0])}
            let a=(0..<3).reduce(0.0){$0+d[$1]*delta[$1]}/norm
            let residual=(0..<3).map{abs(d[$0]-a*delta[$0])}.max() ?? 255
            guard a>=0.02,a<=0.98,residual<=4 else{continue}
            for c in 0..<3 {
                let v=Double(original[j+c])+a*Double(panel.target[c]-panel.source[c])+(1-a)*Double(parent.target[c]-parent.source[c])
                output[j+c]=UInt8(max(0,min(255,Int(v.rounded()))))
            }
        }}
    }
    // Re-matte antialiased pixels against a new surface, using the measured original ink.
    // Keep foreign colors and fully opaque ink unchanged. Work only on the source footprint.
    static func rematteInk(_ output:inout [UInt8],original:[UInt8],width w:Int,height h:Int,surface:Surface,ink:[Int],x:Int,y:Int,boxWidth:Int,boxHeight:Int) {
        guard w>0,h>0,w*h<=4_000_000,original.count==w*h*4,output.count==original.count,ink.count==3,surface.source.count==3,surface.target.count==3,surface.source != surface.target else{return}
        let l=max(0,max(x,surface.x)),t=max(0,max(y,surface.y)),r=min(w,min(x+boxWidth,surface.x+surface.width)),b=min(h,min(y+boxHeight,surface.y+surface.height))
        guard l<r,t<b else{return}
        let delta=(0..<3).map{Double(ink[$0]-surface.source[$0])},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>=2500 else{return}
        for yy in t..<b {for xx in l..<r {
            let j=(yy*w+xx)*4;guard original[j+3]>=250 else{continue}
            let d=(0..<3).map{Double(Int(original[j+$0])-surface.source[$0])}
            let a=(0..<3).reduce(0.0){$0+d[$1]*delta[$1]}/norm
            let residual=(0..<3).map{abs(d[$0]-a*delta[$0])}.max() ?? 255
            guard a>=0,a<=1.02,residual<=10 else{continue}
            let coverage=min(1,max(0,a))
            for c in 0..<3 {let v=Double(original[j+c])+(1-coverage)*Double(surface.target[c]-surface.source[c]);output[j+c]=UInt8(max(0,min(255,Int(v.rounded()))))}
        }}
    }
    // Row runs form a small, reusable hit-test silhouette for raster cutouts.
    struct Run {let x:Int;let y:Int;let width:Int}
    static func runs(_ rgba:[UInt8],width w:Int,height h:Int)->[Run] {
        guard w>0,h>0,w<=128,h<=128,rgba.count==w*h*4 else{return []}
        var output=[Run]()
        for y in 0..<h {
            var start:Int?=nil
            for x in 0...w {
                let occupied=x<w && rgba[(y*w+x)*4+3]>=32
                if occupied {if start==nil{start=x}}
                else if let first=start {output.append(Run(x:first,y:y,width:x-first));start=nil}
            }
        }
        return output
    }
    // Link nearby compatible lines by mutual nearest neighbors, not global OCR
    // reading order. Independent columns cannot interrupt a coherent style group.
    static func chains(count:Int,edge:(Int,Int)->Double?)->[[Int]] {
        guard count>0,count<=120 else{return []}
        var next=[Int?](repeating:nil,count:count),prev=next
        var forward=[Double](repeating:.infinity,count:count),backward=forward
        for i in 0..<count {for j in 0..<count where i != j {
            guard let cost=edge(i,j),cost.isFinite,cost>=0 else{continue}
            if cost<forward[i]{forward[i]=cost;next[i]=j}
            if cost<backward[j]{backward[j]=cost;prev[j]=i}
        }}
        for i in 0..<count {if let j=next[i],prev[j] != i{next[i]=nil}}
        var used=Set<Int>(),groups=[[Int]]()
        let starts=(0..<count).filter{i in !(prev[i].map{next[$0]==i} ?? false)}
        for i in starts+Array(0..<count) where !used.contains(i) {
            var chain=[Int](),current:Int?=i
            while let j=current,used.insert(j).inserted {chain.append(j);current=next[j]}
            if !chain.isEmpty{groups.append(chain)}
        }
        return groups
    }
}

// Infer paragraph alignment from geometry, not the wording or image category.
// All coordinates are normalized to the page. The renderer retains individual
// line layers and its existing original-prefix preservation route.
enum ShelfParagraphGeometry {
    enum Alignment: String { case leading, center, trailing }
    struct Line {
        let x:Double;let y:Double;let width:Double;let height:Double
        var right:Double {x+width}
        var center:Double {x+width/2}
        var valid:Bool {x.isFinite && y.isFinite && width.isFinite && height.isFinite && width>0 && height>0}
    }
    static func alignment(_ line:Line,peers:[Line],left:Double,right:Double,pageWidth:Double,pageHeight:Double,hasPanel:Bool)->Alignment {
        guard line.valid,pageWidth.isFinite,pageHeight.isFinite,pageWidth>0,pageHeight>0,right>left else{return .leading}
        let tolerance=max(2/pageWidth,line.height*pageHeight/pageWidth*0.28)
        let relevant=peers.filter { p in
            guard p.valid,abs(p.width-line.width)>2*tolerance else{return false}
            let gap=max(p.y-line.y-line.height,line.y-p.y-p.height)
            let overlap=max(0,min(line.right,p.right)-max(line.x,p.x))
            return gap >= -0.25*min(p.height,line.height) && gap<=1.15*max(p.height,line.height) && overlap>=0.55*min(p.width,line.width) && min(p.height,line.height)>=0.72*max(p.height,line.height)
        }
        var votes=[Double](repeating:0,count:3)
        for p in relevant {
            let differences=[abs(p.x-line.x),abs(p.center-line.center),abs(p.right-line.right)]
            guard let best=differences.indices.min(by:{differences[$0]<differences[$1]}),differences[best]<=tolerance else{continue}
            let other=differences.indices.filter{$0 != best}.map{differences[$0]}.min() ?? 0
            // Equal-width / ambiguous lines must not invent an alignment.
            guard other-differences[best]>=0.6*tolerance else{continue}
            votes[best]+=1-differences[best]/(2*tolerance)
        }
        let order=votes.indices.sorted{votes[$0]>votes[$1]}
        if votes[order[0]]>0 && votes[order[0]]-votes[order[1]]>=0.35 {return [.leading,.center,.trailing][order[0]]}
        // A single centered line in a detected panel is reasonable evidence;
        // never assume an isolated line on the full page is centered.
        if votes.allSatisfy({$0==0}),hasPanel,abs(line.center-(left+right)/2)<=max(tolerance,0.025*(right-left)){return .center}
        return .leading
    }
    static func fit(_ line:Line,requiredWidth:Double,requiredHeight:Double,left:Double,right:Double,bottom:Double,alignment:Alignment,preservePrefix:Bool,obstacles:[Line])->Line? {
        guard line.valid,requiredWidth.isFinite,requiredHeight.isFinite,left.isFinite,right.isFinite,bottom.isFinite,requiredWidth>0,requiredHeight>0,right>left else{return nil}
        let mode:Alignment=preservePrefix ? .leading:alignment
        let width=mode == .leading ? max(line.width,requiredWidth):requiredWidth
        let x:Double
        switch mode {case .leading:x=line.x;case .center:x=min(max(left,line.center-width/2),right-width);case .trailing:x=min(max(left,line.right-width),right-width)}
        let height=max(line.height,requiredHeight),epsilon=0.000001
        guard x>=left-epsilon,x+width<=right+epsilon,line.y+height<=bottom+epsilon,line.y>=0 else{return nil}
        let result=Line(x:max(left,x),y:line.y,width:width,height:height)
        func overlap(_ a:Line,_ b:Line)->Double {max(0,min(a.right,b.right)-max(a.x,b.x))*max(0,min(a.y+a.height,b.y+b.height)-max(a.y,b.y))}
        for p in obstacles where p.valid {if overlap(result,p)>overlap(line,p)+epsilon{return nil}}
        return result
    }
}

// A bounded memo for immutable source-derived rendering results. A changed
// dependency key invalidates the whole set before any value can be reused.
private struct ShelfRenderMemo<Key: Equatable, Item: Hashable, Value> {
    private var key:Key?
    private var values:[Item:Value]=[:]
    private var used=0
    let budget:Int
    let limit:Int
    init(budget:Int,limit:Int){self.budget=budget;self.limit=limit}
    mutating func prepare(_ next:Key) {
        if key != next { clear();key=next }
    }
    mutating func clear(){key=nil;values.removeAll(keepingCapacity:false);used=0}
    func value(for item:Item)->Value?{values[item]}
    mutating func store(_ value:Value,for item:Item,cost:Int) {
        guard cost>=0,cost<=budget,values[item]==nil else{return}
        if used>budget-cost || values.count>=limit {values.removeAll(keepingCapacity:true);used=0}
        guard limit>0 else{return}
        values[item]=value;used+=cost
    }
}

// Shared flat-graphic matte: every extracted pixel has the same erase coverage.
// Only use completeCrop for an independently isolated, flat-background candidate.
enum ShelfFlatGraphicMatte {
    static func completeCrop(_ bytes:[UInt8],width:Int,height:Int,background:[Double],openLeft:Bool,openRight:Bool,openTop:Bool,openBottom:Bool)->[UInt8]? {
        guard width>0,height>0,width<=1600,height<=1600,width*height<=1_200_000,bytes.count==width*height*4,background.count==3 else{return nil}
        var coverage=[UInt8](repeating:0,count:width*height)
        var strong=0,plain=0
        var strongPixels=[Bool](repeating:false,count:coverage.count)
        for i in coverage.indices {
            let j=i*4
            guard bytes[j+3]>=250 else{return nil}
            let distance=max(abs(Double(bytes[j])-background[0]),max(abs(Double(bytes[j+1])-background[1]),abs(Double(bytes[j+2])-background[2])))
            if distance<=3 {plain+=1;continue}
            let x=i%width,y=i/width
            // A strong pixel at an interior crop boundary means the object may be truncated.
            if distance>16 && ((x==0 && !openLeft)||(x==width-1 && !openRight)||(y==0 && !openTop)||(y==height-1 && !openBottom)){return nil}
            if distance>22{strong+=1;strongPixels[i]=true}
            coverage[i]=255
        }
        guard strong>=8,plain>=max(4,width*height/25) else{return nil}
        // Independent colors inside an overlapping bounding box must not be
        // merged into one object. One connected multicolor graphic is allowed.
        var visited=[Bool](repeating:false,count:coverage.count)
        var components=[(count:Int,ink:[Double])](),queue=[Int]()
        for start in strongPixels.indices where strongPixels[start] && !visited[start] {
            queue.removeAll(keepingCapacity:true);queue.append(start);visited[start]=true
            var head=0,best=0.0,ink=[Double](repeating:0,count:3)
            while head<queue.count {
                let i=queue[head];head+=1;let x=i%width,y=i/width,j=i*4
                let d=(0..<3).map{Double(bytes[j+$0])-background[$0]}
                let energy=d.reduce(0.0){$0+$1*$1}
                if energy>best{best=energy;ink=d}
                for yy in max(0,y-1)...min(height-1,y+1) {
                    for xx in max(0,x-1)...min(width-1,x+1) {
                        let k=yy*width+xx
                        if strongPixels[k] && !visited[k]{visited[k]=true;queue.append(k)}
                    }
                }
            }
            if queue.count>=8{components.append((queue.count,ink))}
        }
        if let main=components.max(by:{$0.count<$1.count}) {
            let n=main.ink.reduce(0.0){$0+$1*$1}
            for part in components where part.count>=max(8,strong/100) {
                let m=part.ink.reduce(0.0){$0+$1*$1}
                let dot=zip(main.ink,part.ink).reduce(0.0){$0+$1.0*$1.1}
                guard n>0,m>0,dot/sqrt(n*m)>=0.94 else{return nil}
            }
        }
        return coverage
    }
    static func rgba(_ bytes:[UInt8],coverage:[UInt8],background:[Double],foreground:[Double]?=nil)->[UInt8] {
        guard bytes.count==coverage.count*4,background.count==3 else{return []}
        var result=[UInt8](repeating:0,count:bytes.count)
        let delta=foreground.flatMap{ $0.count==3 ? zip($0,background).map{$0.0-$0.1}:nil }
        let norm=delta?.reduce(0.0){$0+$1*$1} ?? 0
        for i in coverage.indices where coverage[i]>0 {
            let j=i*4
            var a=0.0
            if let delta,norm>0 {
                for c in 0..<3 {a += (Double(bytes[j+c])-background[c])*delta[c]/norm}
            }
            // The lower bound makes the premultiplied RGB physically representable.
            // A palette estimate alone can clip channels and create white gaps.
            for c in 0..<3 {
                let b=background[c],v=Double(bytes[j+c])
                let minimum=v>=b ? (v-b)/max(1,255-b):(b-v)/max(1,b)
                a=max(a,minimum)
            }
            let alpha=min(255,max(1,Int(ceil(a*255))))
            let t=Double(alpha)/255
            result[j+3]=UInt8(alpha)
            for c in 0..<3 {
                let value=Double(bytes[j+c])-(1-t)*background[c]
                result[j+c]=UInt8(min(alpha,max(0,Int(value.rounded()))))
            }
        }
        return result
    }
}

enum ShelfEditRenderer {
    static func color(_ name: String) -> CGColor {
        let rgb: UInt32
        switch name {
        case "Black": rgb=0x000000
        case "Red": rgb=0xFF4545
        case "Blue": rgb=0x168BFF
        case "Yellow": rgb=0xFFE34A
        case "Green": rgb=0x2DCB70
        default: rgb=UInt32(name.trimmingCharacters(in: CharacterSet(charactersIn:"#")),radix:16) ?? 0xFFFFFF
        }
        let components:[CGFloat]=[CGFloat((rgb >> 16) & 255)/255,CGFloat((rgb >> 8) & 255)/255,CGFloat(rgb & 255)/255,1]
        if let space=CGColorSpace(name:CGColorSpace.sRGB),let result=CGColor(colorSpace:space,components:components){return result}
        return CGColor(red:components[0],green:components[1],blue:components[2],alpha:1)
    }
    static func base(_ image: CIImage, context: CIContext, maxDimension: CGFloat? = nil) -> CGImage? {
        let b=image.extent
        guard !b.isEmpty,b.width.isFinite,b.height.isFinite,b.width>0,b.height>0 else { return nil }
        let factor=maxDimension.map { min(1,min($0/max(b.width,b.height),sqrt(4_000_000/(b.width*b.height)))) } ?? 1
        let adjusted=image.transformed(by:CGAffineTransform(translationX:-b.minX,y:-b.minY)).transformed(by:CGAffineTransform(scaleX:factor,y:factor))
        let e=adjusted.extent.integral
        guard e.width<=20000,e.height<=20000,e.width*e.height<=40_000_000 else { return nil }
        let space=image.colorSpace.flatMap{$0.model == .rgb ? $0:nil} ?? CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return context.createCGImage(adjusted,from:e,format:.RGBA8,colorSpace:space)
    }
    // Native, bounded color sampling. No external model or persistent cache.
    static func sample(_ image: CGImage, _ rect: CGRect, width: Int = 1, height: Int = 1) -> [UInt8]? {
        let clipped = rect.integral.intersection(CGRect(x:0,y:0,width:image.width,height:image.height))
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1,
              let crop = image.cropping(to:clipped) else { return nil }
        var pixels = [UInt8](repeating:0,count:width*height*4)
        let success = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let c = CGContext(data:bytes.baseAddress,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            c.interpolationQuality = .high
            c.draw(crop,in:CGRect(x:0,y:0,width:width,height:height)); return true
        }
        return success ? pixels : nil
    }
    static func sampledInk(_ image: CGImage, _ box: ShelfEditRect, background: String) -> String {
        let r = CGRect(x:box.x*Double(image.width),y:box.y*Double(image.height),width:box.width*Double(image.width),height:box.height*Double(image.height))
        guard let px = sample(image,r,width:96,height:40),let components = color(background).components,components.count >= 3 else { return "Black" }
        let bg = components.prefix(3).map { Double($0)*255 }
        var candidates: [(distance:Double, rgb:[Int])] = []
        for i in stride(from:0,to:px.count,by:4) where px[i+3] > 240 {
            let rgb = [Int(px[i]),Int(px[i+1]),Int(px[i+2])]
            let d = (0..<3).reduce(0.0) { acc,j in acc + abs(Double(rgb[j])-bg[j]) }
            candidates.append((d,rgb))
        }
        candidates.sort { $0.distance > $1.distance }
        let strong = candidates.prefix(max(1,candidates.count/24)).filter { $0.distance > 45 }
        guard !strong.isEmpty else { return bg.reduce(0,+) > 382 ? "Black":"White" }
        let rgb = (0..<3).map { j -> Int in let a = strong.map { $0.rgb[j] }.sorted(); return a[a.count/2] }
        return String(format:"#%02X%02X%02X",rgb[0],rgb[1],rgb[2])
    }
    // Use bounded native font candidates. Vision recognizes characters, not font names.
    static let fontChoices = ["System","System Medium","System Semibold","System Light","System Thin","Helvetica Neue","Serif","Mono","Rounded","Condensed","Arial","Avenir Next","Avenir Condensed","Futura","Gill Sans","Georgia","Helvetica Light","Helvetica Italic","Arial Italic","Times Italic","Impact","Arial Black","PS:ArialNarrow-Bold","PS:ArialNarrow","PS:HelveticaNeue-CondensedBold","PS:DINCondensed-Bold","PS:AvenirNextCondensed-DemiBold","PS:Futura-CondensedMedium"]
    static func fontName(_ family:String, bold:Bool) -> String {
        switch family {
        case "Helvetica Neue": return bold ? "HelveticaNeue-Bold":"HelveticaNeue"
        case "Serif": return bold ? "TimesNewRomanPS-BoldMT":"TimesNewRomanPSMT"
        case "Mono": return bold ? "Menlo-Bold":"Menlo-Regular"
        case "Rounded": return bold ? "ArialRoundedMTBold":"ArialMT"
        case "Condensed": return bold ? "HelveticaNeue-CondensedBold":"AvenirNextCondensed-Regular"
        case "Arial": return bold ? "Arial-BoldMT":"ArialMT"
        case "Avenir Next": return bold ? "AvenirNext-Bold":"AvenirNext-Regular"
        case "Avenir Condensed": return bold ? "AvenirNextCondensed-Bold":"AvenirNextCondensed-Regular"
        case "Futura": return bold ? "Futura-Bold":"Futura-Medium"
        case "Gill Sans": return bold ? "GillSans-Bold":"GillSans"
        case "Georgia": return bold ? "Georgia-Bold":"Georgia"
        case "Helvetica Light": return bold ? "HelveticaNeue-Medium":"HelveticaNeue-Light"
        case "Helvetica Italic": return bold ? "HelveticaNeue-BoldItalic":"HelveticaNeue-Italic"
        case "Arial Italic": return bold ? "Arial-BoldItalicMT":"Arial-ItalicMT"
        case "Times Italic": return bold ? "TimesNewRomanPS-BoldItalicMT":"TimesNewRomanPS-ItalicMT"
        case "Impact": return "Impact"
        case "Arial Black": return "Arial-Black"
        default: return bold ? "HelveticaNeue-Bold":"HelveticaNeue"
        }
    }
    static func nativeFont(_ family:String,bold:Bool,size:CGFloat) -> CTFont {
        if family.hasPrefix("PS:") {
            let font=CTFontCreateWithName(String(family.dropFirst(3)) as CFString,size,nil)
            return font
        }
        if family == "System" {
            if let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system,size,nil) {return font}
        }
        if ["System Medium","System Semibold","System Light","System Thin"].contains(family) {
            let weight:NSFont.Weight = bold ? .bold : (family == "System Medium" ? .medium : (family == "System Semibold" ? .semibold : (family == "System Thin" ? .thin : .light)))
            let font=NSFont.systemFont(ofSize:size,weight:weight)
            return CTFontCreateWithName(font.fontName as CFString,size,nil)
        }
        return CTFontCreateWithName(fontName(family,bold:bold) as CFString,size,nil)
    }
    // Crop normalized coverage to visible ink, avoiding OCR padding bias.
    static func tightCoverage(_ input:[Double],width:Int,height:Int) -> ([Double],Double)? {
        var l=width,t=height,r=0,b=0
        for y in 0..<height {for x in 0..<width where input[y*width+x]>0.20 {l=min(l,x);t=min(t,y);r=max(r,x+1);b=max(b,y+1)}}
        guard r>l,b>t else{return nil}
        let result=(0..<(width*height)).map { i -> Double in
            let x=min(r-1,l+Int((Double(i%width)+0.5)*Double(r-l)/Double(width)))
            let y=min(b-1,t+Int((Double(i/width)+0.5)*Double(b-t)/Double(height)))
            return input[y*width+x]
        }
        return (result,(Double(r-l)/Double(width))/(Double(b-t)/Double(height)))
    }
    // Tolerant bidirectional distance-to-ink score. Unlike raw whole-line IoU,
    // this does not favor a wrong face simply because JPEG blur or OCR padding
    // moves a glyph a pixel. Compare edge/stroke geometry and actual ink mass.
    static func inkDistance(_ a:[Double],width:Int,height:Int)->[Double] {
        var d=a.map{$0>=0.35 ? 0.0:Double(width+height)}
        for y in 0..<height {for x in 0..<width {
            let i=y*width+x
            if x>0{d[i]=min(d[i],d[i-1]+1)};if y>0{d[i]=min(d[i],d[i-width]+1)}
            if x>0 && y>0{d[i]=min(d[i],d[i-width-1]+1.414)}
            if x+1<width && y>0{d[i]=min(d[i],d[i-width+1]+1.414)}
        }}
        for y in stride(from:height-1,through:0,by:-1){for x in stride(from:width-1,through:0,by:-1){
            let i=y*width+x
            if x+1<width{d[i]=min(d[i],d[i+1]+1)};if y+1<height{d[i]=min(d[i],d[i+width]+1)}
            if x+1<width && y+1<height{d[i]=min(d[i],d[i+width+1]+1.414)}
            if x>0 && y+1<height{d[i]=min(d[i],d[i+width-1]+1.414)}
        }}
        return d
    }
    static func glyphDistance(_ reference:[Double],_ distance:[Double],_ candidate:[Double],width:Int,height:Int)->Double {
        let reverse=inkDistance(candidate,width:width,height:height)
        var cost=0.0,mass=0.0
        for i in reference.indices {
            cost += reference[i]*min(6,reverse[i])+candidate[i]*min(6,distance[i])
            mass += reference[i]+candidate[i]
        }
        return cost/max(1,mass)/6
    }
    // Compare the shape of the original foreground against candidate glyphs, not just aspect ratio.
    // Analysis uses only a tiny temporary bitmap per candidate, never a full-image model.
    static func installedFontCatalog()->[(String,CTFont)] {
        let names=((CTFontManagerCopyAvailablePostScriptNames() as? [String]) ?? []).filter{!$0.hasPrefix(".") && $0.count<96 && !$0.lowercased().contains("emoji")}
        return names.sorted().map{($0,CTFontCreateWithName($0 as CFString,32,nil))}
    }
    struct FontCandidate {
        let family:String
        let bold:Bool
        let loss:Double
    }
    static func fontCandidates(_ text:String, ratio:Double, image:CGImage, box:ShelfEditRect, ink:String, background:String, catalog:[(String,CTFont)]?=nil) -> [FontCandidate] {
        let mw=128,mh=40
        let r=CGRect(x:box.x*Double(image.width),y:box.y*Double(image.height),width:box.width*Double(image.width),height:box.height*Double(image.height))
        var reference:[Double]? = nil; var inkRatio=ratio
        if text.count <= 100, let px=sample(image,r,width:mw,height:mh),
           let fg=color(ink).components,let bg=color(background).components,fg.count>=3,bg.count>=3 {
            if let mask=ShelfGlyphAnalysis.mask(px,width:mw,height:mh,foreground:.init(Double(fg[0])*255,Double(fg[1])*255,Double(fg[2])*255),background:.init(Double(bg[0])*255,Double(bg[1])*255,Double(bg[2])*255),repair:false) {
                let coverage=mask.coverage.map{Double($0)/255}
                if let tight=tightCoverage(coverage,width:mw,height:mh){reference=tight.0;inkRatio=ratio*tight.1}
            }
        }
        var best=("System",false), score=Double.infinity
        var finalists=[(family:String,bold:Bool,score:Double,coverage:[Double],proportion:Double,spacing:Double,prior:Double)]()
        var visited=Set<String>()
        let installed = catalog ?? installedFontCatalog()
        let targetDensity=reference.map{$0.reduce(0,+)/Double($0.count)} ?? 0
        let distance=reference.map{inkDistance($0,width:mw,height:mh)}
        let targetStroke=reference.map{ShelfTypographyScore.strokeWidth($0,width:mw,height:mh)} ?? 0
        let ranked = installed.compactMap { entry -> (String,Double)? in
            let (name,font)=entry
            let attr=NSAttributedString(string:text,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font])
            let b=CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(attr as CFAttributedString),[.useGlyphPathBounds])
            guard b.width>0,b.height>0 else{return nil}
            return ("PS:"+name,abs(log(Double(b.width/b.height)/max(0.01,inkRatio))))
        }.sorted{$0.1<$1.1}.prefix(80).map{$0.0}
        let condensedFaces=installed.filter{entry in
            let n=entry.0.lowercased()
            return (n.contains("condensed") || n.contains("narrow") || n.contains("din")) && !n.contains("italic")
        }.prefix(24).map{"PS:"+$0.0}
        let italicFaces=installed.filter{CTFontGetSymbolicTraits($0.1).contains(.italicTrait)}.prefix(36).map{"PS:"+$0.0}
        for family in fontChoices+ranked+condensedFaces+italicFaces {
            let weights = family.hasPrefix("PS:") ? [false] : (["Rounded","Impact","Arial Black"].contains(family) ? [true] : [false,true])
            for bold in weights {
                let font=nativeFont(family,bold:bold,size:32)
                let name=CTFontCopyPostScriptName(font) as String
                if family.hasPrefix("PS:"),name.caseInsensitiveCompare(String(family.dropFirst(3))) != .orderedSame{continue}
                if !family.hasPrefix("System"),!family.hasPrefix("PS:"),name.caseInsensitiveCompare(fontName(family,bold:bold)) != .orderedSame {continue}
                guard visited.insert(name).inserted else {continue}
                let exactFamily=name.hasPrefix(".") ? family : "PS:"+name
                let exactBold=CTFontGetSymbolicTraits(font).contains(.boldTrait)
                let attr=NSAttributedString(string:text,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor(gray:1,alpha:1)])
                let line=CTLineCreateWithAttributedString(attr as CFAttributedString)
                let bounds=CTLineGetBoundsWithOptions(line,[.useGlyphPathBounds])
                guard bounds.width>0,bounds.height>0 else {continue}
                var error=abs(log(Double(bounds.width/bounds.height)/max(0.01,inkRatio)))
                // Prefer standard upright faces when the image does not provide strong contrary evidence.
                let face=name.lowercased()
                let decorative=["chalkboard","comic","papyrus","handwriting","script","brush","curlz","marker","blackletter"].contains{face.contains($0)}
                let prior=decorative ? 0.12:0.0 // Let measured glyph slant determine italic suitability.
                if let reference {
                    var bitmap=[UInt8](repeating:0,count:mw*mh)
                    let rendered=bitmap.withUnsafeMutableBytes{ bytes -> Bool in
                        guard let ctx=CGContext(data:bytes.baseAddress,width:mw,height:mh,bitsPerComponent:8,bytesPerRow:mw,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{return false}
                        ctx.setFillColor(gray:0,alpha:1);ctx.fill(CGRect(x:0,y:0,width:mw,height:mh))
                        ctx.setShouldSmoothFonts(false);ctx.setShouldAntialias(true)
                        ctx.scaleBy(x:CGFloat(mw)/bounds.width,y:CGFloat(mh)/bounds.height)
                        ctx.translateBy(x:-bounds.minX,y:-bounds.minY)
                        ctx.textMatrix = .identity;ctx.textPosition = .zero;CTLineDraw(line,ctx)
                        return true
                    }
                    if rendered {
                        // Soft overlap penalizes mismatched weight, spacing and glyph silhouette.
                        var overlap=0.0,total=0.0
                        for i in bitmap.indices {let a=reference[i],b=Double(bitmap[i])/255;overlap += min(a,b);total += a+b}
                        if total>0 {
                            let candidateDensity=bitmap.reduce(0.0){$0+Double($1)/255}/Double(bitmap.count)
                            // Compare column/row ink distribution too; a single aspect ratio cannot identify a font.
                            var columnError=0.0,rowError=0.0
                            for x in 0..<mw {
                                var a=0.0,b=0.0
                                for y in 0..<mh {a+=reference[y*mw+x];b+=Double(bitmap[y*mw+x])/255}
                                columnError+=abs(a-b)
                            }
                            for y in 0..<mh {
                                var a=0.0,b=0.0
                                for x in 0..<mw {a+=reference[y*mw+x];b+=Double(bitmap[y*mw+x])/255}
                                rowError+=abs(a-b)
                            }
                            let coverage=bitmap.map{Double($0)/255}
                            error=1.1*error+1.2*(1-2*overlap/total)+3.0*abs(targetDensity-candidateDensity)+0.55*(columnError+rowError)/total
                            let proportion=min(1,abs(log(Double(bounds.width/bounds.height)/max(0.01,inkRatio))))
                            let spacing=min(1,(columnError+rowError)/total)
                            finalists.append((exactFamily,exactBold,error+prior,coverage,proportion,spacing,prior))
                            finalists.sort{$0.score<$1.score};if finalists.count>18{finalists.removeLast()}
                        }
                    }
                }
                error += prior
                if error<score {score=error;best=(exactFamily,exactBold)}
            }
        }
        if let reference,let distance,!finalists.isEmpty {
            return finalists.map { candidate in
                let glyph=glyphDistance(reference,distance,candidate.coverage,width:mw,height:mh)
                let structure=ShelfTypographyScore.structuralLoss(reference,candidate.coverage,width:mw,height:mh)
                let stroke=ShelfTypographyScore.strokeWidth(candidate.coverage,width:mw,height:mh)
                let strokeLoss=min(1,abs(log(max(0.001,stroke)/max(0.001,targetStroke))))
                let loss=ShelfTypographyScore.combined(glyph:glyph,structure:structure,stroke:strokeLoss,proportion:candidate.proportion,spacing:candidate.spacing)
                return FontCandidate(family:candidate.family,bold:candidate.bold,loss:loss+candidate.prior*0.30)
            }.sorted{$0.loss<$1.loss}
        }
        return [FontCandidate(family:best.0,bold:best.1,loss:1)]
    }
    struct TypographyObservation {
        let text:String
        let rect:ShelfEditRect
        let background:String
        let foreground:String
        let candidates:[FontCandidate]
    }
    static func sharedTypography(_ rows:[TypographyObservation],image:CGImage)->[ShelfDetectedText] {
        // Keep individual editable lines. Share a face only when both independent
        // visual rankings support it; do not merge the text boxes or mixed styles.
        var choices=rows.map{$0.candidates.first ?? FontCandidate(family:"System",bold:false,loss:1)}
        func edge(_ i:Int,_ j:Int)->Double? {
            let a=rows[i],b=rows[j],h=max(a.rect.height,b.rect.height)
            let width=Double(image.width),height=Double(image.height),pixelHeight=h*height
            let ax=a.rect.x,bx=b.rect.x,ar=ax+a.rect.width,br=bx+b.rect.width
            let overlap=max(0,min(ar,br)-max(ax,bx))
            let alignment=min(abs(ax-bx),min(abs(ar-br),abs((ax+ar-bx-br)/2)))*width
            let gap=b.rect.y-a.rect.y-a.rect.height
            guard a.text.count>=4,b.text.count>=4,h>0,min(a.rect.height,b.rect.height)/h>=0.78,
                  overlap>=0.45*min(a.rect.width,b.rect.width),alignment<=max(4,pixelHeight*0.40),
                  b.rect.y>=a.rect.y+a.rect.height*0.72,gap<=h*0.9,
                  let ac=color(a.foreground).components,let bc=color(b.foreground).components,ac.count>=3,bc.count>=3,
                  let ab=color(a.background).components,let bb=color(b.background).components,ab.count>=3,bb.count>=3,
                  (0..<3).allSatisfy({abs(ac[$0]-bc[$0])<0.10 && abs(ab[$0]-bb[$0])<0.08}) else{return nil}
            return max(0,gap/h)+alignment/max(1,pixelHeight)+abs(a.rect.height-b.rect.height)/h
        }
        func resolve(_ ids:[Int]) {
            guard ids.count>1,let first=ids.first,(rows[first].candidates.first?.loss ?? 1) < 0.55 else{return}
            var winner:FontCandidate?,winnerLoss=Double.infinity
            for candidate in rows[first].candidates.prefix(10) {
                var total=0.0,weight=0.0,accepted=true
                for i in ids {
                    guard let best=rows[i].candidates.first,best.loss<0.55,
                          let match=rows[i].candidates.first(where:{$0.family==candidate.family && $0.bold==candidate.bold}),
                          match.loss<=best.loss+0.045 else{accepted=false;break}
                    let w=Double(min(40,rows[i].text.count));total+=w*match.loss;weight+=w
                }
                if accepted,weight>0,total/weight<winnerLoss{winner=candidate;winnerLoss=total/weight}
            }
            if let winner {for i in ids {choices[i]=winner}}
        }
        for group in ShelfSceneOwnership.chains(count:rows.count,edge:edge){resolve(group)}
        return rows.indices.map { i in
            let row=rows[i],face=choices[i]
            return ShelfDetectedText(text:row.text,rect:row.rect,background:row.background,foreground:row.foreground,suggestedFont:face.family,suggestedBold:face.bold)
        }
    }
    static func measuredInkBox(_ image:CGImage,_ box:ShelfEditRect,foreground:String,background:String)->ShelfEditRect {
        let r=CGRect(x:box.x*Double(image.width),y:box.y*Double(image.height),width:box.width*Double(image.width),height:box.height*Double(image.height))
        let scale=min(1,1024/max(1,max(r.width,r.height)))
        let w=max(1,Int(r.width*scale)),h=max(1,Int(r.height*scale))
        guard let bytes=sample(image,r,width:w,height:h),let fg=color(foreground).components,let bg=color(background).components,fg.count>=3,bg.count>=3 else{return box}
        guard let mask=ShelfGlyphAnalysis.mask(bytes,width:w,height:h,foreground:.init(Double(fg[0])*255,Double(fg[1])*255,Double(fg[2])*255),background:.init(Double(bg[0])*255,Double(bg[1])*255,Double(bg[2])*255),repair:false) else{return box}
        let b=mask.bounds
        // Avoid tightening heavily contaminated or implausibly small OCR regions.
        guard Double(b.width)/Double(w)>0.5,Double(b.height)/Double(h)>0.45 else{return box}
        let result=ShelfEditRect(x:box.x+box.width*Double(b.x)/Double(w),y:box.y+box.height*Double(b.y)/Double(h),width:box.width*Double(b.width)/Double(w),height:box.height*Double(b.height)/Double(h))
        return result.isValid ? result:box
    }
    // Check the actual locked-face advance and ink extents before committing a
    // changed detected line. Do not silently shrink or clip long replacements.
    static func paragraphGeometry(_ layer:ShelfEditorLayer)->ShelfParagraphGeometry.Line {
        .init(x:layer.rect.x,y:layer.rect.y,width:layer.rect.width,height:layer.rect.height)
    }
    static func containingPanel(_ layer:ShelfEditorLayer,in layers:[ShelfEditorLayer])->ShelfEditorLayer? {
        layers.filter{$0.visible && $0.layerName=="Background · Panel" && sourceOverlap($0.rect,layer.rect)>0.95*layer.rect.width*layer.rect.height}.min{$0.rect.width*$0.rect.height<$1.rect.width*$1.rect.height}
    }
    static func paragraphAlignment(_ layer:ShelfEditorLayer,base:CGImage,containers:[ShelfEditorLayer])->ShelfParagraphGeometry.Alignment {
        let panel=containingPanel(layer,in:containers)
        let peers=containers.filter { p in
            guard p.id != layer.id,p.visible,p.kind == .text,p.originalTextStyle != nil,p.font==layer.font,p.bold==layer.bold,p.color==layer.color,p.coverColor==layer.coverColor,
                  abs(p.fontSize-layer.fontSize)<=0.15*max(p.fontSize,layer.fontSize) else{return false}
            return containingPanel(p,in:containers)?.id==panel?.id
        }.map{paragraphGeometry($0)}
        return ShelfParagraphGeometry.alignment(paragraphGeometry(layer),peers:peers,left:panel?.rect.x ?? 0,right:panel.map{$0.rect.x+$0.rect.width} ?? 1,pageWidth:Double(base.width),pageHeight:Double(base.height),hasPanel:panel != nil)
    }
    static func fittedSingleLine(_ layer:ShelfEditorLayer,base:CGImage,containers:[ShelfEditorLayer]=[])->ShelfEditRect? {
        if layer.text.trimmingCharacters(in:.whitespaces).isEmpty{return layer.rect}
        guard !layer.text.contains("\n"),!layer.text.contains("\r") else{return nil}
        let w=Double(base.width),h=Double(base.height)
        let required=ShelfNativeTextLayout.requiredInk(layer,width:CGFloat(w),height:CGFloat(h))
        guard let required else{return nil}
        let width=Double(required.width),height=Double(required.height)
        guard width.isFinite,width>0,height.isFinite,height>0 else{return nil}
        let panel=containingPanel(layer,in:containers)
        // Respect the existing line even if it is close to a panel edge.
        let left=panel.map{min(layer.rect.x,$0.rect.x+0.015*$0.rect.width)} ?? 0
        let right=panel.map{max(layer.rect.x+layer.rect.width,$0.rect.x+$0.rect.width-0.015*$0.rect.width)} ?? 1
        let bottom=panel.map{$0.rect.y+$0.rect.height} ?? 1
        let alignment=paragraphAlignment(layer,base:base,containers:containers)
        let prefix=layer.originalTextStyle.map { original in
            !original.text.isEmpty && layer.text.hasPrefix(original.text) && layer.font==original.font && layer.bold==original.bold && layer.fontSize==original.fontSize && layer.tracking==original.tracking && layer.color==original.color
        } ?? false
        let obstacles=containers.filter{$0.id != layer.id && $0.visible && $0.kind == .text}.map{paragraphGeometry($0)}
        guard let fitted=ShelfParagraphGeometry.fit(paragraphGeometry(layer),requiredWidth:width/w,requiredHeight:height/h,left:max(0,left),right:min(1,right),bottom:min(1,bottom),alignment:alignment,preservePrefix:prefix,obstacles:obstacles) else{return nil}
        let result=ShelfEditRect(x:fitted.x,y:fitted.y,width:fitted.width,height:fitted.height)
        return result.isValid ? result:nil
    }
    /// A retained textbox can reflow without shrinking the selected font or
    /// changing the other layers. Overlap is allowed as in a design editor;
    /// the canvas boundary is still enforced and source repair is validated.
    static func flowedText(_ incoming: ShelfEditorLayer, base: CGImage, containers: [ShelfEditorLayer]) -> ShelfEditorLayer? {
        let w = CGFloat(base.width), h = CGFloat(base.height)
        var layer = incoming
        let alignment = layer.flowAlignment.flatMap(ShelfParagraphGeometry.Alignment.init(rawValue:)) ?? paragraphAlignment(layer,base:base,containers:containers)
        layer.flowAlignment = alignment.rawValue
        layer.fitText = false
        let anchor = paragraphGeometry(layer)
        let panel = containingPanel(layer,in:containers)
        let left = panel.map { min(anchor.x, $0.rect.x + 0.015*$0.rect.width) } ?? 0
        let right = panel.map { max(anchor.right, $0.rect.x+$0.rect.width-0.015*$0.rect.width) } ?? 1
        // First use the panel, then the full image if the edit needs more space.
        // This is intentional free-layout behavior, not a forced font change.
        for bounds in [(left,right),(0.0,1.0)] {
            let preferred: Double?
            if !layer.text.contains("\n"), !layer.text.contains("\r") {
                let size=ShelfNativeTextLayout.calibratedSize(layer,width:w,height:h)
                let run=ShelfNativeTextLayout.run(layer.text,layer:layer,pointSize:size)
                preferred=Double(max(run.ink.width,run.advance)+3)/Double(w)
            } else { preferred=nil }
            let widths=ShelfRetainedTextGeometry.widths(layer.rect,alignment:alignment.rawValue,left:bounds.0,right:bounds.1,preferred:preferred)
            for width in widths {
                guard let plan=ShelfNativeTextLayout.flow(layer,width:w,height:h,boxWidth:CGFloat(width)*w),
                      let rect=ShelfRetainedTextGeometry.box(layer.rect,width:width,height:Double(ceil(plan.height)/h),alignment:alignment.rawValue) else{continue}
                layer.rect=rect
                if layer.valid { return layer }
            }
        }
        return nil
    }
    /// Resolve a draft once using the same layout policy for input geometry
    /// and commit. Ordinary typing never silently reduces the font size.
    static func resolvedTextEdit(_ previous: ShelfEditorLayer, text: String, base: CGImage,
                                 containers: [ShelfEditorLayer], allowShrink: Bool = false) -> ShelfEditorLayer? {
        guard previous.kind == .text else { return nil }
        if previous.text == text { return previous }
        var changed = previous
        changed.text = text
        changed.fitText = false
        // Clearing an existing textbox is a valid edit; keep its geometry.
        if text.isEmpty { return changed.valid ? changed : nil }
        let attempts = allowShrink ? 12 : 0
        for step in 0...attempts {
            changed.fontSize = max(0.002, previous.fontSize * (1 - Double(step) * 0.025))
            if previous.originalTextStyle != nil, previous.flowAlignment == nil,
               let rect = fittedSingleLine(changed, base: base, containers: containers) {
                changed.rect = rect
                return changed.valid ? changed : nil
            }
            if let flow = flowedText(changed, base: base, containers: containers) { return flow }
        }
        return nil
    }
    // Estimate original point size and inter-character tracking from the actual ink bounds.
    static func textMetrics(_ text:String, family:String,bold:Bool, box:ShelfEditRect,image:CGImage) -> (Double,Double) {
        let font=nativeFont(family,bold:bold,size:32)
        let attr=NSAttributedString(string:text,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):font])
        let bounds=CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(attr as CFAttributedString),[.useGlyphPathBounds])
        let h=box.height*Double(image.height),w=box.width*Double(image.width)
        guard bounds.height>0,bounds.width>0,h>0 else{return (min(0.5,max(0.002,h/Double(min(image.width,image.height)))),0)}
        let pointSize=32*h/Double(bounds.height)
        let gaps=max(1,text.count-1)
        let desiredWidth=w*Double(bounds.height)/h
        let tracking=text.count>1 ? max(-0.025,min(0.08,(desiredWidth-Double(bounds.width))/(32*Double(gaps)))) : 0
        return (min(0.5,max(0.002,pointSize/Double(min(image.width,image.height)))),tracking)
    }
    // Interpolate narrow strips along the shorter axis, avoiding a full-image
    // pixel buffer or expensive inference. Complex texture remains approximate.
    static func repair(_ base:CGImage, in r:CGRect, context:CGContext, fallback:CGColor) {
        let w=CGFloat(base.width),h=CGFloat(base.height)
        let vertical = r.height <= r.width
        let bands = max(1,min(24,Int(vertical ? r.width:r.height)))
        let span = max(1,min(4,min(w,h)*0.002))
        context.saveGState();context.clip(to:r)
        defer {context.restoreGState()}
        for i in 0..<bands {
            let t=CGFloat(i)/CGFloat(bands), next=CGFloat(i+1)/CGFloat(bands)
            let part = vertical ? CGRect(x:r.minX+r.width*t,y:r.minY,width:r.width*(next-t),height:r.height) : CGRect(x:r.minX,y:r.minY+r.height*t,width:r.width,height:r.height*(next-t))
            let a = vertical ? CGRect(x:part.minX,y:h-r.maxY-span,width:part.width,height:span) : CGRect(x:r.minX-span,y:h-part.maxY,width:span,height:part.height)
            let b = vertical ? CGRect(x:part.minX,y:h-r.minY,width:part.width,height:span) : CGRect(x:r.maxX,y:h-part.maxY,width:span,height:part.height)
            func edge(_ box:CGRect)->CGColor? {
                guard let p=sample(base,box),p[3]>240 else{return nil}
                return CGColor(red:CGFloat(p[0])/255,green:CGFloat(p[1])/255,blue:CGFloat(p[2])/255,alpha:1)
            }
            let first=edge(a),second=edge(b)
            let colors=[first ?? second ?? fallback,second ?? first ?? fallback] as CFArray
            context.saveGState();context.clip(to:part.insetBy(dx:-0.25,dy:-0.25))
            if let g=CGGradient(colorsSpace:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),colors:colors,locations:[0,1]) {
                let p0=vertical ? CGPoint(x:part.midX,y:part.maxY):CGPoint(x:part.minX,y:part.midY)
                let p1=vertical ? CGPoint(x:part.midX,y:part.minY):CGPoint(x:part.maxX,y:part.midY)
                context.drawLinearGradient(g,start:p0,end:p1,options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
            } else {context.setFillColor(fallback);context.fill(part)}
            context.restoreGState()
        }
    }
    // Repair the original glyph footprint rather than painting the whole OCR rectangle.
    // Bounded grayscale mask; low-contrast or very textured regions fall back to the old repair.
    static func flatTextBackground(_ base:CGImage,box:ShelfEditRect)->CGColor? {
        let w=Double(base.width),h=Double(base.height),x=box.x*w,y=box.y*h,a=box.width*w,b=box.height*h
        let strips=[CGRect(x:x,y:y-2,width:a,height:2),CGRect(x:x,y:y+b,width:a,height:2),CGRect(x:x-2,y:y,width:2,height:b),CGRect(x:x+a,y:y,width:2,height:b)]
        var colors:[[UInt8]]=[]
        for strip in strips {if let p=sample(base,strip,width:8,height:2){for i in stride(from:0,to:p.count,by:4) where p[i+3]>245{colors.append(Array(p[i..<i+3]))}}}
        guard colors.count>=32 else{return nil}
        let med=(0..<3).map{c in colors.map{Int($0[c])}.sorted()[colors.count/2]}
        guard colors.allSatisfy({p in (0..<3).allSatisfy{abs(Int(p[$0])-med[$0])<=8}}) else{return nil}
        return CGColor(red:CGFloat(med[0])/255,green:CGFloat(med[1])/255,blue:CGFloat(med[2])/255,alpha:1)
    }
    // Validate an isolated source footprint using native pixels (not 1-pixel averaged OCR strips).
    // All RGB values below are sRGB, matching sample(). A dominant color alone is not sufficient.
    static func dominantBackground(_ bytes:[UInt8])->[Double]? {
        var bins=[Int:Int]();var opaque=0
        for i in stride(from:0,to:bytes.count,by:4) where bytes[i+3]>=250 {
            let key=(Int(bytes[i])/16)*256+(Int(bytes[i+1])/16)*16+Int(bytes[i+2])/16
            bins[key,default:0]+=1;opaque+=1
        }
        guard opaque>0,let winner=bins.max(by:{ $0.value == $1.value ? $0.key>$1.key : $0.value<$1.value }),winner.value>=opaque/4 else{return nil}
        var sums=[Double](repeating:0,count:3);var n=0.0
        for i in stride(from:0,to:bytes.count,by:4) where bytes[i+3]>=250 {
            let key=(Int(bytes[i])/16)*256+(Int(bytes[i+1])/16)*16+Int(bytes[i+2])/16
            if key==winner.key {for c in 0..<3{sums[c]+=Double(bytes[i+c])};n+=1}
        }
        return sums.map{$0/n}
    }
    static func nearBackground(_ bytes:[UInt8],_ i:Int,_ bg:[Double],tolerance:Double=18)->Bool {
        bytes[i+3]>=250 && (0..<3).allSatisfy{abs(Double(bytes[i+$0])-bg[$0])<=tolerance}
    }
    static func sourceOverlap(_ a:ShelfEditRect,_ b:ShelfEditRect)->Double {
        max(0,min(a.x+a.width,b.x+b.width)-max(a.x,b.x))*max(0,min(a.y+a.height,b.y+b.height)-max(a.y,b.y))
    }
    static func isolatedSource(_ layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->Bool {
        guard let box=layer.cover else{return false}
        for other in layers where other.id != layer.id && other.cover != nil {
            guard let r=other.originalTextStyle?.rect ?? other.imageSource ?? other.cover else{continue}
            if sourceOverlap(box,r)>0.00000001{return false}
        }
        return true
    }
    static func pixelBox(_ base:CGImage,_ box:ShelfEditRect)->CGRect {
        // Snap floating-point noise at normalized integer boundaries before integral expansion.
        func snap(_ v:Double)->Double {abs(v-v.rounded())<0.000001 ? v.rounded():v}
        let l=snap(box.x*Double(base.width)),t=snap(box.y*Double(base.height))
        let r=snap((box.x+box.width)*Double(base.width)),b=snap((box.y+box.height)*Double(base.height))
        return CGRect(x:l,y:t,width:r-l,height:b-t).integral.intersection(CGRect(x:0,y:0,width:base.width,height:base.height))
    }
    static func backgroundEdges(_ base:CGImage,_ r:CGRect,_ bg:[Double],minimum:Double,allowOneWeak:Bool=false)->Bool {
        guard !r.isNull,!r.isEmpty else{return false}
        let full=CGRect(x:0,y:0,width:base.width,height:base.height)
        let strips=[CGRect(x:r.minX,y:r.minY-3,width:r.width,height:3),CGRect(x:r.minX,y:r.maxY,width:r.width,height:3),CGRect(x:r.minX-3,y:r.minY,width:3,height:r.height),CGRect(x:r.maxX,y:r.minY,width:3,height:r.height)]
        var checked=0;var supported=0
        for raw in strips {
            let strip=raw.intersection(full)
            if strip.isNull || strip.width<1 || strip.height<1{continue}
            let sw=max(1,min(256,Int(strip.width))),sh=max(1,min(256,Int(strip.height)))
            guard let bytes=sample(base,strip,width:sw,height:sh) else{return false}
            checked+=1
            let good=stride(from:0,to:bytes.count,by:4).filter{nearBackground(bytes,$0,bg,tolerance:22)}.count
            if Double(good)/Double(sw*sh)>=minimum {supported+=1}
        }
        return checked>=2 && (supported==checked || (allowOneWeak && checked==4 && supported==3))
    }
    struct SourcePatch {
        let rect:CGRect
        let width:Int
        let height:Int
        let coverage:[UInt8]
        let background:CGColor
        func image()->CGImage? {
            guard let provider=CGDataProvider(data:Data(coverage) as CFData) else{return nil}
            return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:width,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
        }
        func intersects(_ other:CGRect)->Bool {
            let r=rect.intersection(other).integral.intersection(rect)
            guard !r.isNull,!r.isEmpty else{return false}
            let l=max(0,Int(r.minX-rect.minX)),t=max(0,Int(r.minY-rect.minY))
            let right=min(width,Int(r.maxX-rect.minX)),bottom=min(height,Int(r.maxY-rect.minY))
            guard l<right,t<bottom else{return false}
            for y in t..<bottom {for x in l..<right where coverage[y*width+x] != 0{return true}}
            return false
        }
    }
    // Only replace observed ink pixels in the source footprint. Nearby decorations and
    // other lines are not erased merely because their bounding rectangles intersect.
    static func localTextPatch(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->SourcePatch? {
        guard layer.kind == .text,let box=layer.cover,let original=layer.originalTextStyle else{return nil}
        let r=pixelBox(base,box);guard !r.isNull,!r.isEmpty else{return nil}
        let w=Int(r.width),h=Int(r.height)
        guard w>=3,h>=3,w<=2048,h<=2048,w*h<=1_200_000,
              let bytes=sample(base,r,width:w,height:h),let bg=dominantBackground(bytes),let ink=color(original.color).components,ink.count>=3 else{return nil}
        let fg=ink.prefix(3).map{Double($0)*255},delta=(0..<3).map{fg[$0]-bg[$0]},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>=2500 else{return nil}
        let core=pixelBox(base,original.rect).insetBy(dx:-1,dy:-1).intersection(r)
        guard !core.isNull,!core.isEmpty else{return nil}
        let neighbors=layers.compactMap{other -> CGRect? in
            guard other.id != layer.id,other.kind == .text,let style=other.originalTextStyle else{return nil}
            let b=pixelBox(base,style.rect);return b.intersects(r) ? b:nil
        }
        var mask=[UInt8](repeating:0,count:w*h),fringe=[Bool](repeating:false,count:w*h),plain=0,strong=0,foreign=0,inside=0
        for y in 0..<h {for x in 0..<w {
            let i=(y*w+x)*4
            guard bytes[i+3]>=250 else{return nil}
            let near=nearBackground(bytes,i,bg,tolerance:14);if near{plain+=1}
            let point=CGPoint(x:r.minX+CGFloat(x)+0.5,y:r.minY+CGFloat(y)+0.5)
            guard core.contains(point),!neighbors.contains(where:{$0.contains(point)}) else{continue}
            inside+=1
            let d=(0..<3).map{Double(bytes[i+$0])-bg[$0]}
            let a=(0..<3).reduce(0.0){$0+d[$1]*delta[$1]}/norm
            let residual=(0..<3).map{abs(d[$0]-a*delta[$0])}.max() ?? 255
            // JPEG fringing is tolerated, but differently colored content remains untouched.
            if a>0.012,a<1.35,residual<=22{fringe[y*w+x]=true}
            if near{continue}
            if a>0.035,a<1.35,residual<=38 {mask[y*w+x]=255;if a>0.22{strong+=1}}
            else {foreign+=1}
        }}
        guard plain>=w*h/5,strong>=max(4,w*h/100),inside>0,foreign<=max(3,inside/8) else{return nil}
        let seed=mask
        for i in seed.indices where seed[i]>0 {let x=i%w,y=i/w
            for yy in max(0,y-1)...min(h-1,y+1) {for xx in max(0,x-1)...min(w-1,x+1) {let j=yy*w+xx;if fringe[j]{mask[j]=255}}}
        }
        // Require independent background evidence, even if one or two edges contain neighbors.
        guard backgroundEdges(base,r,bg,minimum:0.55,allowOneWeak:true) || plain>=w*h/2 else{return nil}
        let fill=CGColor(red:CGFloat(bg[0]/255),green:CGFloat(bg[1]/255),blue:CGFloat(bg[2]/255),alpha:1)
        let patch=SourcePatch(rect:r,width:w,height:h,coverage:mask,background:fill)
        // Never erase a separately owned graphic. For corner graphics the bounding
        // rectangle is not ownership; compare the two actual source masks.
        for other in layers where other.id != layer.id && other.kind != .text && other.cover != nil {
            guard let bounds=other.imageSource ?? other.cover else{continue}
            let target=pixelBox(base,bounds)
            if !patch.intersects(target){continue}
            if let graphic=graphicSourcePatch(base,layer:other) {
                let intersection=patch.rect.intersection(graphic.rect)
                guard !intersection.isNull,!intersection.isEmpty else{continue}
                for y in Int(intersection.minY)..<Int(intersection.maxY) {for x in Int(intersection.minX)..<Int(intersection.maxX) {
                    let a=(y-Int(patch.rect.minY))*patch.width+x-Int(patch.rect.minX)
                    let b=(y-Int(graphic.rect.minY))*graphic.width+x-Int(graphic.rect.minX)
                    if patch.coverage[a]>0 && graphic.coverage[b]>0{return nil}
                }}
            }else{return nil}
        }
        return patch
    }
    static func validatedTextBackground(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->CGColor? {
        guard layer.kind == .text,let box=layer.cover,let original=layer.originalTextStyle,isolatedSource(layer,layers:layers) else{return nil}
        let r=pixelBox(base,box);guard !r.isNull,!r.isEmpty else{return nil}
        let w=Int(r.width),h=Int(r.height)
        guard w>=3,h>=3,w<=2048,h<=2048,w*h<=1_200_000,let bytes=sample(base,r,width:w,height:h),let bg=dominantBackground(bytes),let ink=color(original.color).components,ink.count>=3 else{return nil}
        guard backgroundEdges(base,r,bg,minimum:0.76,allowOneWeak:true) else{return nil}
        guard flatTextPixelsAgree(bytes,background:bg,ink:ink.prefix(3).map{Double($0)*255}) else{return nil}
        return CGColor(red:CGFloat(bg[0]/255),green:CGFloat(bg[1]/255),blue:CGFloat(bg[2]/255),alpha:1)
    }
    static func flatTextPixelsAgree(_ bytes:[UInt8],background bg:[Double],ink:[Double])->Bool {
        guard !bytes.isEmpty,bytes.count%4==0,bg.count==3,ink.count==3 else{return false}
        let delta=(0..<3).map{ink[$0]-bg[$0]},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>=2500 else{return false}
        var plain=0;var inconsistent=0
        for i in stride(from:0,to:bytes.count,by:4) {
            guard bytes[i+3]>=250 else{return false}
            if nearBackground(bytes,i,bg,tolerance:22){plain+=1;continue}
            let dr=Double(bytes[i])-bg[0],dg=Double(bytes[i+1])-bg[1],db=Double(bytes[i+2])-bg[2]
            let a=max(0,(dr*delta[0]+dg*delta[1]+db*delta[2])/norm)
            // JPEG chroma noise is allowed; a separate colored border or photo is not.
            if abs(dr-a*delta[0])>33 || abs(dg-a*delta[1])>33 || abs(db-a*delta[2])>33 {inconsistent+=1}
        }
        guard plain>=bytes.count/16,inconsistent<=max(1,bytes.count/800) else{return false}
        return true
    }
    // This flag combination is reserved for automatically isolated raster graphics.
    static func isolatedGraphic(_ layer:ShelfEditorLayer)->Bool {
        layer.kind == .image && layer.cover != nil && layer.cover == layer.imageSource && layer.useCutoutPixels == true && layer.cutoutPNG != nil
    }
    static func validatedGraphicBackground(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->CGColor? {
        if isCornerGraphic(layer) || isSegmentGraphic(layer) {
            guard let patch=graphicSourcePatch(base,layer:layer),!layers.contains(where:{$0.id != layer.id && $0.cover != nil && sourceConflict(base,layer,$0)}) else{return nil}
            return patch.background
        }
        guard isolatedGraphic(layer),let box=layer.cover,!layers.contains(where:{$0.id != layer.id && $0.cover != nil && sourceConflict(base,layer,$0)}),let c=color(layer.coverColor).components,c.count>=3 else{return nil}
        let bg=c.prefix(3).map{Double($0)*255}
        guard backgroundEdges(base,pixelBox(base,box),bg,minimum:0.88) else{return nil}
        return color(layer.coverColor)
    }
    static func safeSourceBackground(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->CGColor? {
        if isolatedGraphic(layer){return validatedGraphicBackground(base,layer:layer,layers:layers)}
        guard let box=layer.cover else{return nil}
        if layer.kind == .text,layer.originalTextStyle != nil {
            // Never bypass the interior/overlap checks just because the outer strips look flat.
            return localTextPatch(base,layer:layer,layers:layers)?.background ?? validatedTextBackground(base,layer:layer,layers:layers)
        }
        // Legacy manual extractions/repair records retain their previous conservative policy.
        return flatTextBackground(base,box:box)
    }
    static func originalGlyphMask(_ base:CGImage, box:ShelfEditRect, foreground:String, background:String, expandedForRepair:Bool = true) -> CGImage? {
        let r=CGRect(x:box.x*Double(base.width),y:box.y*Double(base.height),width:box.width*Double(base.width),height:box.height*Double(base.height))
        let scale=min(1,2048/max(1,max(r.width,r.height)))
        let w=max(1,Int(r.width*scale)),h=max(1,Int(r.height*scale))
        guard let pixels=sample(base,r,width:w,height:h),let fg=color(foreground).components,let bg=color(background).components,fg.count>=3,bg.count>=3 else { return nil }
        let foreground=ShelfGlyphAnalysis.RGB(Double(fg[0])*255,Double(fg[1])*255,Double(fg[2])*255)
        let background=ShelfGlyphAnalysis.RGB(Double(bg[0])*255,Double(bg[1])*255,Double(bg[2])*255)
        guard let result=ShelfGlyphAnalysis.mask(pixels,width:w,height:h,foreground:foreground,background:background,repair:expandedForRepair) else{return nil}
        let expanded=result.coverage
        guard let provider=CGDataProvider(data:Data(expanded) as CFData) else{return nil}
        return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    /// Pixel-aligned local text repair. The copied crop uses the original
    /// resolution for ordinary text; large/ambiguous regions fall back to the
    /// existing bounded renderer, rather than allocating an unbounded buffer.
    static func repairGlyphs(_ base:CGImage,box:ShelfEditRect,foreground:String,background:String,context:CGContext)->Bool {
        let sourceRect=CGRect(x:box.x*Double(base.width),y:box.y*Double(base.height),width:box.width*Double(base.width),height:box.height*Double(base.height)).integral.intersection(CGRect(x:0,y:0,width:base.width,height:base.height))
        guard !sourceRect.isNull,sourceRect.width>=1,sourceRect.height>=1 else{return false}
        let w=Int(sourceRect.width),h=Int(sourceRect.height)
        guard w<=2048,h<=2048,w*h<=1_200_000,let bytes=sample(base,sourceRect,width:w,height:h),
              let fg=color(foreground).components,let bg=color(background).components,fg.count>=3,bg.count>=3 else{return false}
        let f=ShelfGlyphAnalysis.RGB(Double(fg[0])*255,Double(fg[1])*255,Double(fg[2])*255)
        let b=ShelfGlyphAnalysis.RGB(Double(bg[0])*255,Double(bg[1])*255,Double(bg[2])*255)
        guard let mask=ShelfGlyphAnalysis.mask(bytes,width:w,height:h,foreground:f,background:b,repair:true),
              let filled=ShelfGlyphAnalysis.repairedRGBA(bytes,width:w,height:h,mask:mask.coverage,fallback:b),
              let provider=CGDataProvider(data:Data(filled) as CFData),let maskProvider=CGDataProvider(data:Data(mask.coverage) as CFData),
              let patch=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent),
              let clip=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:maskProvider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else{return false}
        let target=CGRect(x:sourceRect.minX,y:CGFloat(base.height)-sourceRect.maxY,width:sourceRect.width,height:sourceRect.height)
        context.saveGState();context.interpolationQuality = .none;context.clip(to:target,mask:clip);context.draw(patch,in:target);context.restoreGState()
        return true
    }
    private final class CachedBitmap:NSObject {
        let image:CGImage
        init(_ image:CGImage){self.image=image}
    }
    private static let decodedCutouts:NSCache<NSData,CachedBitmap> = {
        let cache=NSCache<NSData,CachedBitmap>();cache.countLimit=32;cache.totalCostLimit=16*1024*1024;return cache
    }()
    private static let decodedMasks:NSCache<NSData,CachedBitmap> = {
        let cache=NSCache<NSData,CachedBitmap>();cache.countLimit=40;cache.totalCostLimit=8*1024*1024;return cache
    }()
    // Derived bitmap caches only; source documents, undo data and exports are untouched.
    static func releaseDecodedBitmaps() {
        decodedCutouts.removeAllObjects(); decodedMasks.removeAllObjects()
    }
    static func cutoutImage(_ data: Data) -> CGImage? {
        guard data.count<=8*1024*1024 else{return nil}
        let key=data as NSData
        if let found=decodedCutouts.object(forKey:key){return found.image}
        guard data.count <= 8*1024*1024, let source = CGImageSourceCreateWithData(data as CFData,nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0,height > 0,width <= 2000,height <= 2000 else {return nil}
        guard let image=CGImageSourceCreateImageAtIndex(source,0,nil) else{return nil}
        let cost=data.count+image.bytesPerRow*image.height
        if cost<=8*1024*1024{decodedCutouts.setObject(CachedBitmap(image),forKey:key,cost:cost)}
        return image
    }
    private static func encodedCoverageMask(_ image:CGImage,data:Data)->CGImage? {
        let key=data as NSData
        if let found=decodedMasks.object(forKey:key){return found.image}
        guard let mask=coverageMask(image) else{return nil}
        let cost=data.count+mask.bytesPerRow*mask.height
        if cost<=4*1024*1024{decodedMasks.setObject(CachedBitmap(mask),forKey:key,cost:cost)}
        return mask
    }
    // Convert cutout alpha to a DeviceGray coverage image: CGContext's mask
    // API requires a grayscale image without alpha, rather than an RGBA PNG.
    static func coverageMask(_ cutout:CGImage)->CGImage? {
        let scale=min(1,1600.0/Double(max(cutout.width,cutout.height)))
        let w=max(1,Int(Double(cutout.width)*scale)),h=max(1,Int(Double(cutout.height)*scale))
        guard let rgba=sample(cutout,CGRect(x:0,y:0,width:cutout.width,height:cutout.height),width:w,height:h) else{return nil}
        let alpha=Data(stride(from:3,to:rgba.count,by:4).map {rgba[$0]})
        guard let provider=CGDataProvider(data:alpha as CFData) else{return nil}
        return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.none.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    static func sourceCrop(_ base: CGImage, _ box: ShelfEditRect) -> CGImage? {
        let r = CGRect(x:box.x*Double(base.width),y:box.y*Double(base.height),width:box.width*Double(base.width),height:box.height*Double(base.height)).integral.intersection(CGRect(x:0,y:0,width:base.width,height:base.height))
        guard !r.isNull,r.width>=1,r.height>=1 else {return nil}
        return base.cropping(to:r)
    }
    @available(macOS 14.0, *)
    static func foregroundLayers(_ base:CGImage) throws -> [ShelfEditorLayer] {
        let request=VNGenerateForegroundInstanceMaskRequest()
        let handler=VNImageRequestHandler(cgImage:base,options:[:])
        try handler.perform([request])
        guard let observation=request.results?.first else {return []}
        let context=CIContext(options:[.cacheIntermediates:false])
        var layers:[ShelfEditorLayer]=[];var totalBytes=0
        for instance in observation.allInstances.prefix(6) {
            let buffer=try observation.generateMaskedImage(ofInstances:IndexSet(integer:instance),from:handler,croppedToInstancesExtent:false)
            let image=CIImage(cvPixelBuffer:buffer)
            guard let cg=context.createCGImage(image,from:image.extent),cg.width == base.width,cg.height == base.height,
                  let pixels=sample(cg,CGRect(x:0,y:0,width:cg.width,height:cg.height),width:256,height:256) else {continue}
            var l=256,t=256,r=0,b=0
            for y in 0..<256 { for x in 0..<256 where pixels[(y*256+x)*4+3]>16 {
                l=min(l,x);t=min(t,y);r=max(r,x+1);b=max(b,y+1)
            }}
            guard r>l,b>t else {continue}
            l=max(0,l-2);t=max(0,t-2);r=min(256,r+2);b=min(256,b+2)
            let crop=CGRect(x:Double(l)*Double(cg.width)/256,y:Double(t)*Double(cg.height)/256,width:Double(r-l)*Double(cg.width)/256,height:Double(b-t)*Double(cg.height)/256).integral.intersection(CGRect(x:0,y:0,width:cg.width,height:cg.height))
            guard let cut=cg.cropping(to:crop),let data=png(cut),data.count<=8*1024*1024,totalBytes+data.count<=24*1024*1024 else {continue}
            let box=ShelfEditRect(x:Double(crop.minX)/Double(cg.width),y:Double(crop.minY)/Double(cg.height),width:Double(crop.width)/Double(cg.width),height:Double(crop.height)/Double(cg.height))
            var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=box;layer.imageSource=box;layer.cover=box;layer.smartRepair=true;layer.cutoutPNG=data;layer.layerName="Subject \(layers.count+1)"
            if layer.valid {layers.append(layer);totalBytes += data.count}
        }
        return layers
    }
    // Detect solid-color connected regions in a downsampled screenshot. Bounded
    // to ~200k pixels, useful for rounded buttons that Vision rectangles miss.
    static func flatScreenshotRegions(_ base:CGImage) -> [ShelfEditRect] {
        let scale=min(1,600.0/Double(max(base.width,base.height)))
        let w=max(1,Int(Double(base.width)*scale)),h=max(1,Int(Double(base.height)*scale))
        guard let px=sample(base,CGRect(x:0,y:0,width:base.width,height:base.height),width:w,height:h) else{return []}
        return ShelfFlatRegionDetector.detect(px,width:w,height:h).map(\.rect)
    }
    static func regionMatte(_ base:CGImage,box:ShelfEditRect,background:String)->Data? {
        guard let source=sourceCrop(base,box),let c=color(background).components,c.count>=3 else{return nil}
        let scale=min(1,1600.0/Double(max(source.width,source.height)))
        let w=max(1,Int(Double(source.width)*scale)),h=max(1,Int(Double(source.height)*scale))
        guard var pixels=sample(source,CGRect(x:0,y:0,width:source.width,height:source.height),width:w,height:h),
              let matte=ShelfRegionMatte.alpha(pixels,width:w,height:h,background:.init(Double(c[0])*255,Double(c[1])*255,Double(c[2])*255)) else{return nil}
        for i in matte.indices {
            let a=Int(matte[i]);for channel in 0..<3 {pixels[i*4+channel]=UInt8(Int(pixels[i*4+channel])*a/255)}
            pixels[i*4+3]=UInt8(Int(pixels[i*4+3])*a/255)
        }
        guard let provider=CGDataProvider(data:Data(pixels) as CFData),
              let cg=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent),let data=png(cg),data.count<=8*1024*1024 else{return nil}
        return data
    }
    // Bounded connected-component analysis for flat designs. Handles thin lines,
    // non-rectangular graphics and objects touching the image edge, unlike rectangle OCR.
    struct GraphicBox {let x:Int;let y:Int;let width:Int;let height:Int;let count:Int}
    static func flatGraphicBoxes(_ pixels:[UInt8],width:Int,height:Int,background:[Double])->[GraphicBox] {
        guard width>0,height>0,width<=640,height<=640,pixels.count==width*height*4 else{return []}
        let n=width*height
        var labels=[Int32](repeating:0,count:n);var backgroundCount=0
        for i in 0..<n {
            if nearBackground(pixels,i*4,background,tolerance:22){labels[i] = -1;backgroundCount+=1}
            else if pixels[i*4+3]<250 {return []}
        }
        guard Double(backgroundCount)/Double(n)>=0.58 else{return []}
        var candidates:[(Int32,GraphicBox)]=[];var id:Int32=0
        var queue=[Int]();queue.reserveCapacity(min(n,65536))
        for start in 0..<n where labels[start]==0 {
            id+=1;queue.removeAll(keepingCapacity:true);queue.append(start);labels[start]=id
            var head=0;var x0=start%width,x1=x0,y0=start/width,y1=y0
            while head<queue.count {
                let i=queue[head];head+=1;let x=i%width,y=i/width
                x0=min(x0,x);x1=max(x1,x);y0=min(y0,y);y1=max(y1,y)
                for yy in max(0,y-1)...min(height-1,y+1) {
                    for xx in max(0,x-1)...min(width-1,x+1) {
                        let j=yy*width+xx
                        if labels[j]==0 {labels[j]=id;queue.append(j)}
                    }
                }
            }
            let bw=x1-x0+1,bh=y1-y0+1
            // Small letters/noise are not object candidates. Long thin lines remain eligible.
            guard queue.count>=max(9,n/16000),bw>=2 || bh>=2,
                  max(bw,bh)>=max(8,min(width,height)/35),bw*bh<=n else{continue}
            let thin=min(bw,bh)<=max(3,max(bw,bh)/12)
            let corner=(x0<=2 || x1>=width-3) && (y0<=2 || y1>=height-3)
            // Sparse perimeter strokes (frames) are different from filled rectangles.
            let rim=max(2,min(5,min(bw,bh)/8))
            let perimeter=queue.reduce(0){n,i in
                let x=i%width,y=i/width
                return n + ((x-x0<rim || x1-x<rim || y-y0<rim || y1-y<rim) ? 1:0)
            }
            let frame=bw>=20 && bh>=20 && Double(perimeter)/Double(queue.count)>0.88
            let stroke=ShelfSceneRegions.isLongStroke(queue,width:width,height:height)
            guard (bw*bh<=n/3 || frame || stroke),thin || corner || frame || stroke || Double(queue.count)/Double(bw*bh)>=0.18 else{continue}
            let x=max(0,x0-4),y=max(0,y0-4),right=min(width,x1+5),bottom=min(height,y1+5)
            candidates.append((id,GraphicBox(x:x,y:y,width:right-x,height:bottom-y,count:queue.count)))
        }
        // A candidate must not include another component in its padded box.
        return candidates.sorted{$0.1.count>$1.1.count}.prefix(100).compactMap{entry in
            let (label,box)=entry
            let corner=(box.x==0 || box.x+box.width==width) && (box.y==0 || box.y+box.height==height)
            for y in box.y..<(box.y+box.height) {for x in box.x..<(box.x+box.width) {
                let value=labels[y*width+x]
                if value>0 && value != label && !corner{return nil}
            }}
            // A corner can contain accents, but no foreign component may cross its boundary.
            if corner {
                let right=box.x+box.width,bottom=box.y+box.height
                for y in box.y..<bottom {
                    if box.x>0 && labels[y*width+box.x]>0 && labels[y*width+box.x-1]==labels[y*width+box.x]{return nil}
                    if right<width && labels[y*width+right-1]>0 && labels[y*width+right]==labels[y*width+right-1]{return nil}
                }
                for x in box.x..<right {
                    if box.y>0 && labels[box.y*width+x]>0 && labels[(box.y-1)*width+x]==labels[box.y*width+x]{return nil}
                    if bottom<height && labels[(bottom-1)*width+x]>0 && labels[bottom*width+x]==labels[(bottom-1)*width+x]{return nil}
                }
            }
            return box
        }
    }
    // Derive premultiplied RGBA from foreground over the measured flat background.
    // Original appearance is retained when composited onto that background; transparency
    // away from it is an estimate, not a recovered original vector path.
    static func flatGraphicRGBA(_ pixels:[UInt8],background:[Double])->[UInt8] {
        var result=[UInt8](repeating:0,count:pixels.count)
        for i in stride(from:0,to:pixels.count,by:4) {
            if nearBackground(pixels,i,background,tolerance:8){continue}
            var a=0.0
            for c in 0..<3 {
                let b=background[c],v=Double(pixels[i+c])
                a=max(a,v>=b ? (v-b)/max(1,255-b):(b-v)/max(1,b))
            }
            let alpha=min(255,max(1,Int(ceil(a*255))));let t=Double(alpha)/255
            result[i+3]=UInt8(alpha)
            for c in 0..<3 {
                let value=Double(pixels[i+c])-(1-t)*background[c]
                result[i+c]=UInt8(min(alpha,max(0,Int(value.rounded()))))
            }
        }
        return result
    }
    // A colored corner accent may touch the image edge or have a disconnected
    // inset gold stroke. Search each bounded corner separately; ignore neutral JPEG fringes.
    static func flatCornerBoxes(_ pixels:[UInt8],width:Int,height:Int,background:[Double])->[GraphicBox] {
        guard width>=24,height>=24,width<=640,height<=640,pixels.count==width*height*4 else{return []}
        let pw=Int(Double(width)*0.42),ph=Int(Double(height)*0.42)
        var result=[GraphicBox]()
        for right in [false,true] {for bottom in [false,true] {
            let ox=right ? width-pw:0,oy=bottom ? height-ph:0
            let cx=right ? pw-1:0,cy=bottom ? ph-1:0
            func colored(_ x:Int,_ y:Int)->Bool {
                let i=((oy+y)*width+ox+x)*4
                let a=Int(pixels[i]),b=Int(pixels[i+1]),c=Int(pixels[i+2])
                return pixels[i+3]>=250 && max(a,max(b,c))-min(a,min(b,c))>=42 && !nearBackground(pixels,i,background,tolerance:26)
            }
            var seen=[Bool](repeating:false,count:pw*ph),queue=[Int]()
            // Seed the corner only, not arbitrary interior text or objects.
            for y in max(0,cy-4)...min(ph-1,cy+4) {for x in max(0,cx-4)...min(pw-1,cx+4) where colored(x,y) {
                let k=y*pw+x;if !seen[k]{seen[k]=true;queue.append(k)}
            }}
            guard !queue.isEmpty else{continue}
            var head=0,x0=pw,x1=0,y0=ph,y1=0
            while head<queue.count {
                let k=queue[head];head+=1;let x=k%pw,y=k/pw
                x0=min(x0,x);x1=max(x1,x);y0=min(y0,y);y1=max(y1,y)
                for yy in max(0,y-1)...min(ph-1,y+1) {for xx in max(0,x-1)...min(pw-1,x+1) {
                    let j=yy*pw+xx;if !seen[j] && colored(xx,yy){seen[j]=true;queue.append(j)}
                }}
            }
            let bw=x1-x0+1,bh=y1-y0+1
            guard bw>=8,bh>=8,queue.count>=32,Double(queue.count)/Double(bw*bh)>=0.25,
                  (right ? x0>3:x1<pw-4),(bottom ? y0>3:y1<ph-4) else{continue}
            let padding=max(6,min(18,Int(ceil(Double(max(bw,bh))*0.12))))
            let x=right ? max(0,ox+x0-padding):0,y=bottom ? max(0,oy+y0-padding):0
            let r=right ? width:min(width,ox+x1+padding+1),b=bottom ? height:min(height,oy+y1+padding+1)
            result.append(GraphicBox(x:x,y:y,width:r-x,height:b-y,count:queue.count))
        }}
        return result
    }
    static func isCornerGraphic(_ layer:ShelfEditorLayer)->Bool {
        isolatedGraphic(layer) && (layer.layerName ?? "").hasPrefix("Border · Corner")
    }
    static func cornerPatch(_ base:CGImage,box:ShelfEditRect,background:[Double])->SourcePatch? {
        let r=pixelBox(base,box);guard !r.isNull,!r.isEmpty else{return nil}
        let w=Int(r.width),h=Int(r.height)
        let left=r.minX<=0,right=r.maxX>=CGFloat(base.width),top=r.minY<=0,bottom=r.maxY>=CGFloat(base.height)
        guard (left || right),(top || bottom),w>=4,h>=4,w<=1600,h<=1600,w*h<=1_200_000,
              let px=sample(base,r,width:w,height:h),background.count==3 else{return nil}
        guard let mask=ShelfFlatGraphicMatte.completeCrop(px,width:w,height:h,background:background,openLeft:left,openRight:right,openTop:top,openBottom:bottom) else{return nil}
        let fill=CGColor(red:CGFloat(background[0]/255),green:CGFloat(background[1]/255),blue:CGFloat(background[2]/255),alpha:1)
        return SourcePatch(rect:r,width:w,height:h,coverage:mask,background:fill)
    }
    static func cornerPatch(_ base:CGImage,layer:ShelfEditorLayer)->SourcePatch? {
        guard isCornerGraphic(layer),let box=layer.cover,let c=color(layer.coverColor).components,c.count>=3 else{return nil}
        return cornerPatch(base,box:box,background:c.prefix(3).map{Double($0)*255})
    }
    static func isSegmentGraphic(_ layer:ShelfEditorLayer)->Bool {isolatedGraphic(layer) && layer.layerName=="Border · Segment"}
    static func graphicSourcePatch(_ base:CGImage,layer:ShelfEditorLayer)->SourcePatch? {
        guard isolatedGraphic(layer),let box=layer.cover,let data=layer.cutoutPNG,let cutout=cutoutImage(data) else{return nil}
        let r=pixelBox(base,box);guard !r.isNull,!r.isEmpty else{return nil}
        let w=Int(r.width),h=Int(r.height)
        guard w>0,h>0,w<=4096,h<=4096,w*h<=4_000_000,let alpha=sample(cutout,CGRect(x:0,y:0,width:cutout.width,height:cutout.height),width:w,height:h) else{return nil}
        let mask=(0..<(w*h)).map{alpha[$0*4+3]>0 ? UInt8(255):UInt8(0)}
        guard mask.contains(255) else{return nil}
        return SourcePatch(rect:r,width:w,height:h,coverage:mask,background:color(layer.coverColor))
    }
    static func patchesConflict(_ a:SourcePatch,_ b:SourcePatch)->Bool {
        let r=a.rect.intersection(b.rect);guard !r.isNull,!r.isEmpty else{return false}
        for y in Int(r.minY)..<Int(r.maxY) {for x in Int(r.minX)..<Int(r.maxX) {
            if a.coverage[(y-Int(a.rect.minY))*a.width+x-Int(a.rect.minX)]>0 && b.coverage[(y-Int(b.rect.minY))*b.width+x-Int(b.rect.minX)]>0{return true}
        }}
        return false
    }
    static func sourceConflict(_ base:CGImage,_ a:ShelfEditorLayer,_ b:ShelfEditorLayer)->Bool {
        // The full-image background adjustment never owns foreground pixels.
        if isBackground(a)||isBackground(b){return false}
        let ar=a.originalTextStyle?.rect ?? a.imageSource ?? a.cover ?? a.rect
        let br=b.originalTextStyle?.rect ?? b.imageSource ?? b.cover ?? b.rect
        guard sourceOverlap(ar,br)>0.00000001 else{return false}
        if let patch=graphicSourcePatch(base,layer:a){if let other=graphicSourcePatch(base,layer:b){return patchesConflict(patch,other)};return patch.intersects(pixelBox(base,br))}
        if let patch=graphicSourcePatch(base,layer:b){return patch.intersects(pixelBox(base,ar))}
        return true
    }
    static func isOpeningQuote(_ base:CGImage,box:ShelfEditRect,background:String,ink:String)->Bool {
        let r=pixelBox(base,box)
        guard !r.isNull,!r.isEmpty else{return false}
        let scale=min(1,96/max(1,max(r.width,r.height)))
        let w=max(1,Int(r.width*scale)),h=max(1,Int(r.height*scale))
        guard let bytes=sample(base,r,width:w,height:h),let bg=color(background).components,let fg=color(ink).components,bg.count>=3,fg.count>=3 else{return false}
        let delta=(0..<3).map{Double(fg[$0]-bg[$0])*255},norm=delta.reduce(0.0){$0+$1*$1}
        guard norm>4000 else{return false}
        let mask=(0..<(w*h)).map{ i -> Bool in
            let a=(0..<3).reduce(0.0){$0+(Double(bytes[i*4+$1])-Double(bg[$1])*255)*delta[$1]}/norm
            return a>0.42
        }
        return ShelfQuoteGeometry.openingPair(mask,width:w,height:h)
    }
    static func quotationLayer(_ base:CGImage,box:ShelfEditRect,background:String,ink:String)->ShelfEditorLayer? {
        guard isOpeningQuote(base,box:box,background:background,ink:ink) else{return nil}
        let expanded=box.expanded(dx:2/Double(base.width),dy:2/Double(base.height))
        let r=pixelBox(base,expanded);guard !r.isNull,!r.isEmpty else{return nil}
        let w=Int(r.width),h=Int(r.height)
        guard w>0,h>0,w<=512,h<=512,let bytes=sample(base,r,width:w,height:h),let c=color(background).components,c.count>=3 else{return nil}
        let bg=c.prefix(3).map{Double($0)*255}
        guard backgroundEdges(base,r,bg,minimum:0.88) else{return nil}
        let coverage=ShelfFlatGraphicMatte.completeCrop(bytes,width:w,height:h,background:bg,openLeft:r.minX==0,openRight:r.maxX==CGFloat(base.width),openTop:r.minY==0,openBottom:r.maxY==CGFloat(base.height))
        let rgba=coverage.map{ShelfFlatGraphicMatte.rgba(bytes,coverage:$0,background:bg)} ?? flatGraphicRGBA(bytes,background:bg)
        guard let provider=CGDataProvider(data:Data(rgba) as CFData),let image=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent),let data=png(image),data.count<=512*1024 else{return nil}
        let bounds=ShelfEditRect(x:Double(r.minX)/Double(base.width),y:Double(r.minY)/Double(base.height),width:Double(w)/Double(base.width),height:Double(h)/Double(base.height))
        var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=bounds;layer.cover=bounds;layer.imageSource=bounds;layer.coverColor=background;layer.color="Original";layer.smartRepair=true;layer.cutoutPNG=data;layer.useCutoutPixels=true;layer.opacity=1;layer.layerName="Graphic · Quotation"
        return layer.valid ? layer:nil
    }
    static func flatDesignGraphics(_ base:CGImage,excluding:[ShelfEditorLayer])->[ShelfEditorLayer] {
        let scale=min(1,640.0/Double(max(base.width,base.height)))
        let w=max(1,Int(Double(base.width)*scale)),h=max(1,Int(Double(base.height)*scale))
        guard let pixels=sample(base,CGRect(x:0,y:0,width:base.width,height:base.height),width:w,height:h) else{return []}
        let regions=ShelfSceneRegions.analyze(pixels,width:w,height:h)
        let surfaces=ShelfSceneRegions.surfaces(regions,width:w,height:h)
        let global=surfaces.first{ShelfSceneRegions.isOuter($0,width:w,height:h)}?.rgb ?? dominantBackground(pixels)
        let cornerBoxes=global.map{flatCornerBoxes(pixels,width:w,height:h,background:$0)} ?? []
        let boxes=cornerBoxes+(global.map{flatGraphicBoxes(pixels,width:w,height:h,background:$0)} ?? [])
        var result=[ShelfEditorLayer]();var budget=12*1024*1024
        for candidate in boxes {
            if result.count>=32{break}
            let left=max(0,Int(floor(Double(candidate.x)*Double(base.width)/Double(w))))
            let top=max(0,Int(floor(Double(candidate.y)*Double(base.height)/Double(h))))
            let right=min(base.width,Int(ceil(Double(candidate.x+candidate.width)*Double(base.width)/Double(w))))
            let bottom=min(base.height,Int(ceil(Double(candidate.y+candidate.height)*Double(base.height)/Double(h))))
            let cw=right-left,ch=bottom-top
            guard cw>0,ch>0,cw<=1600,ch<=1600,cw*ch<=1_200_000 else{continue}
            let box=ShelfEditRect(x:Double(left)/Double(base.width),y:Double(top)/Double(base.height),width:Double(cw)/Double(base.width),height:Double(ch)/Double(base.height))
            let localSurface=surfaces.filter{r in candidate.x>=r.x && candidate.y>=r.y && candidate.x+candidate.width<=r.x+r.width && candidate.y+candidate.height<=r.y+r.height}.min{$0.area<$1.area}
            guard let localBG=localSurface?.rgb ?? global else{continue}
            let localColor=String(format:"#%02X%02X%02X",Int(localBG[0].rounded()),Int(localBG[1].rounded()),Int(localBG[2].rounded()))
            let touchesCorner=(left==0 || right==base.width) && (top==0 || bottom==base.height)
            let sourceRect=CGRect(x:left,y:top,width:cw,height:ch)
            guard let bytes=sample(base,sourceRect,width:cw,height:ch),
                  let coverage=ShelfFlatGraphicMatte.completeCrop(bytes,width:cw,height:ch,background:localBG,openLeft:left==0,openRight:right==base.width,openTop:top==0,openBottom:bottom==base.height) else{continue}
            let patch=SourcePatch(rect:sourceRect,width:cw,height:ch,coverage:coverage,background:color(localColor))
            let occupied=excluding+result
            let conflicts=occupied.contains{layer in
                if isBackground(layer){return false}
                let other=layer.originalTextStyle?.rect ?? layer.imageSource ?? layer.cover ?? layer.rect
                guard sourceOverlap(box,other)>0.00000001 else{return false}
                if let otherPatch=graphicSourcePatch(base,layer:layer){return patchesConflict(patch,otherPatch)}
                return patch.intersects(pixelBox(base,other))
            }
            guard !conflicts,backgroundEdges(base,sourceRect,localBG,minimum:0.88) else{continue}
            let rgba=ShelfFlatGraphicMatte.rgba(bytes,coverage:coverage,background:localBG)
            guard let provider=CGDataProvider(data:Data(rgba) as CFData),
                  let bitmap=CGImage(width:cw,height:ch,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:cw*4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent),
                  let data=png(bitmap),data.count<=8*1024*1024,data.count<=budget else{continue}
            var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=box;layer.imageSource=box;layer.cover=box
            layer.coverColor=localColor;layer.smartRepair=true;layer.cutoutPNG=data;layer.useCutoutPixels=true;layer.opacity=1
            let isLine=Double(max(cw,ch))/Double(min(cw,ch))>=6 || ShelfSceneRegions.containsLongStroke(coverage,width:cw,height:ch) && Double(coverage.filter{$0>0}.count)/Double(cw*ch)<0.18
            layer.layerName=touchesCorner ? "Border · Corner" : (isLine ? "Border · Line":"Graphic · Object")
            layer.color="Original"
            guard layer.valid else{continue}
            budget-=data.count;result.append(layer)
        }
        for region in regions {
            if result.count>=24{break}
            // Large geometric components or extended thin strokes only; tiny marks
            // in logos or text are deliberately not separated by palette analysis.
            let span=max(region.width,region.height),thin=Double(span)/Double(max(1,min(region.width,region.height)))>=5
            guard region.area<=w*h/3,region.count>=max(10,w*h/(thin ? 24000:1500)),span>=min(w,h)/(thin ? 22:11),
                  !surfaces.contains(where:{$0.x==region.x && $0.y==region.y && $0.width==region.width && $0.height==region.height}) else{continue}
            let padding=max(4,min(18,Int(ceil(Double(span)*0.12))))
            let left=max(0,Int(floor(Double(region.x-padding)*Double(base.width)/Double(w)))),top=max(0,Int(floor(Double(region.y-padding)*Double(base.height)/Double(h))))
            let right=min(base.width,Int(ceil(Double(region.x+region.width+padding)*Double(base.width)/Double(w)))),bottom=min(base.height,Int(ceil(Double(region.y+region.height+padding)*Double(base.height)/Double(h))))
            let cw=right-left,ch=bottom-top
            guard cw>0,ch>0,cw<=1600,ch<=1600,cw*ch<=1_200_000 else{continue}
            let box=ShelfEditRect(x:Double(left)/Double(base.width),y:Double(top)/Double(base.height),width:Double(cw)/Double(base.width),height:Double(ch)/Double(base.height))
            let local=surfaces.filter{!ShelfSceneRegions.isOuter($0,width:w,height:h) && region.x>=$0.x && region.y>=$0.y && region.x+region.width<=$0.x+$0.width && region.y+region.height<=$0.y+$0.height}.min{$0.area<$1.area}
            guard let localBG=local?.rgb ?? global else{continue}
            guard let bytes=sample(base,CGRect(x:left,y:top,width:cw,height:ch),width:cw,height:ch),let mask=ShelfSceneRegions.segmentMask(bytes,width:cw,height:ch,foreground:region.rgb,background:localBG,openLeft:left==0,openRight:right==base.width,openTop:top==0,openBottom:bottom==base.height) else{continue}
            let patch=SourcePatch(rect:CGRect(x:left,y:top,width:cw,height:ch),width:cw,height:ch,coverage:mask,background:CGColor(red:CGFloat(localBG[0]/255),green:CGFloat(localBG[1]/255),blue:CGFloat(localBG[2]/255),alpha:1))
            if (excluding+result).contains(where:{other in
                if isBackground(other){return false}
                let bounds=other.originalTextStyle?.rect ?? other.imageSource ?? other.cover ?? other.rect
                guard patch.intersects(pixelBox(base,bounds)) else{return false}
                if let otherPatch=graphicSourcePatch(base,layer:other){return patchesConflict(patch,otherPatch)}
                return true
            }){continue}
            let rgba=ShelfSceneRegions.segmentRGBA(bytes,mask:mask,foreground:region.rgb,background:localBG)
            guard let provider=CGDataProvider(data:Data(rgba) as CFData),let bitmap=CGImage(width:cw,height:ch,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:cw*4,space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent),let data=png(bitmap),data.count<=budget else{continue}
            var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=box;layer.cover=box;layer.imageSource=box;layer.smartRepair=true;layer.cutoutPNG=data;layer.useCutoutPixels=true;layer.opacity=1;layer.color="Original"
            layer.coverColor=String(format:"#%02X%02X%02X",Int(localBG[0].rounded()),Int(localBG[1].rounded()),Int(localBG[2].rounded()))
            layer.layerName="Border · Segment";guard layer.valid else{continue}
            budget-=data.count;result.append(layer)
        }
        return result
    }
    static func screenshotLayers(_ base:CGImage) throws -> [ShelfEditorLayer] {
        let request=VNDetectRectanglesRequest()
        request.maximumObservations=24;request.minimumSize=0.025;request.minimumConfidence=0.50
        request.minimumAspectRatio=0.12;request.maximumAspectRatio=1.0;request.quadratureTolerance=20
        try? VNImageRequestHandler(cgImage:base,orientation:.up,options:[:]).perform([request])
        let rectangles=(request.results ?? []).map { item -> ShelfEditRect in
            let b=item.boundingBox
            return ShelfEditRect(x:Double(b.minX),y:Double(1-b.maxY),width:Double(b.width),height:Double(b.height)).bounded()
        }
        var layers:[ShelfEditorLayer]=[];var bytes=0
        // Prefer the smaller discrete UI controls over a broad surrounding panel.
        let candidates=(flatScreenshotRegions(base)+rectangles).sorted{$0.width*$0.height>$1.width*$1.height}
        for box in candidates {
            let area=box.width*box.height
            guard area>=0.001,area<=0.82,box.width>=0.025,box.height>=0.015 else{continue}
            guard !layers.contains(where:{ existing in
                let r=existing.rect, w=max(0,min(r.x+r.width,box.x+box.width)-max(r.x,box.x)),h=max(0,min(r.y+r.height,box.y+box.height)-max(r.y,box.y))
                return w*h > 0.70*min(area,r.width*r.height)
            }) else{continue}
            var layer=ShelfEditorLayer();layer.kind = .image;layer.rect=box;layer.imageSource=box;layer.cover=box;layer.smartRepair=true;layer.layerName="Screenshot region \(layers.count+1)"
            layer.coverColor=sampledColor(base,at:box).0
            guard let matte=regionMatte(base,box:box,background:layer.coverColor),bytes+matte.count<=24*1024*1024 else{continue}
            layer.cutoutPNG=matte;bytes+=matte.count;layer.layerName="Graphic \(layers.count+1)"
            layers.append(layer) // Keep original pixels until reliable semantic reconstruction is available.
            if layers.count>=24{break}
        }
        return layers
    }
    static func traceControl(_ image:CIImage,region:ShelfEditorLayer) throws -> [ShelfEditorLayer] {
        guard let source=region.imageSource,source.isValid else{throw CocoaError(.fileReadCorruptFile)}
        let extent=image.extent
        let bounds=CGRect(x:extent.minX+CGFloat(source.x)*extent.width,y:extent.maxY-CGFloat(source.y+source.height)*extent.height,width:CGFloat(source.width)*extent.width,height:CGFloat(source.height)*extent.height).integral.intersection(extent)
        guard bounds.width>=8,bounds.height>=8,bounds.width<=1600,bounds.height<=1600,bounds.width*bounds.height<=1_500_000 else{throw NSError(domain:"DropShelf.Trace",code:1,userInfo:[NSLocalizedDescriptionKey:"Trace a smaller flat UI element (up to 1600 pixels per side)."])}
        let context=CIContext(options:[.cacheIntermediates:false])
        guard let crop=context.createCGImage(image,from:bounds,format:.RGBA8,colorSpace:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),let px=sample(crop,CGRect(x:0,y:0,width:crop.width,height:crop.height),width:crop.width,height:crop.height) else{throw CocoaError(.fileReadCorruptFile)}
        let colorParts=color(region.coverColor).components ?? [0,0,0,1]
        guard colorParts.count>=3 else{throw CocoaError(.fileReadCorruptFile)}
        let matte=ShelfRegionMatte.alpha(px,width:crop.width,height:crop.height,background:.init(Double(colorParts[0])*255,Double(colorParts[1])*255,Double(colorParts[2])*255))
        guard let trace=ShelfFlatShapeTrace.analyze(px,width:crop.width,height:crop.height,silhouette:matte) else{throw NSError(domain:"DropShelf.Trace",code:2,userInfo:[NSLocalizedDescriptionKey:"This region is not a reliably flat shape. Keep it as a raster layer."])}
        var fill=ShelfEditorLayer();fill.kind = .roundedRectangle;fill.rect=region.rect;fill.cover=region.cover;fill.coverColor=region.coverColor;fill.smartRepair=true;fill.imageSource=source;fill.cutoutPNG=region.cutoutPNG;fill.layerName="Traced shape";fill.color=String(format:"#%02X%02X%02X",Int(trace.fill[0]),Int(trace.fill[1]),Int(trace.fill[2]));fill.cornerRadius=trace.cornerRatio;fill.opacity=1
        guard trace.contentCount>0 else{return [fill]}
        guard let provider=CGDataProvider(data:Data(trace.content) as CFData),let cg=CGImage(width:crop.width,height:crop.height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:crop.width*4,space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent),let png=png(cg),png.count<=8*1024*1024 else{throw CocoaError(.fileWriteOutOfSpace)}
        var contents=ShelfEditorLayer();contents.kind = .image;contents.rect=region.rect;contents.imageSource=source;contents.cutoutPNG=png;contents.useCutoutPixels=true;contents.layerName="Control contents";contents.opacity=1
        return [fill,contents]
    }
    static func isBackground(_ layer:ShelfEditorLayer)->Bool {
        layer.kind == .rectangle && (layer.layerName == "Background color" || layer.layerName == "Background · Panel") && layer.cover == nil
    }
    static func isColorGraphic(_ layer:ShelfEditorLayer)->Bool {
        layer.kind == .image && layer.useCutoutPixels == true && layer.cutoutPNG != nil && ((layer.layerName ?? "").hasPrefix("Border ·") || (layer.layerName ?? "").hasPrefix("Graphic ·"))
    }
    static func isTintedGraphic(_ layer:ShelfEditorLayer)->Bool {isColorGraphic(layer) && layer.color != "Original"}
    static func category(_ layer:ShelfEditorLayer)->String {
        if isBackground(layer){return "Background"}
        if layer.kind == .text{return "Text"}
        let name=(layer.layerName ?? "").lowercased()
        if layer.kind == .outline || name.contains("border") || name.contains("corner") || name.contains("decorative line"){return "Border"}
        return "Other"
    }
    static func sceneSurfaces(_ base:CGImage)->[ShelfEditorLayer] {
        guard base.width*base.height<=4_000_000 else{return []}
        let scale=min(1,480.0/Double(max(base.width,base.height)))
        let w=max(1,Int(Double(base.width)*scale)),h=max(1,Int(Double(base.height)*scale))
        guard let bytes=sample(base,CGRect(x:0,y:0,width:base.width,height:base.height),width:w,height:h),stride(from:3,to:bytes.count,by:4).allSatisfy({bytes[$0]>=250}) else{return []}
        return ShelfSceneRegions.surfaces(ShelfSceneRegions.analyze(bytes,width:w,height:h),width:w,height:h).compactMap{r in
            let outer=ShelfSceneRegions.isOuter(r,width:w,height:h)
            let hex=String(format:"#%02X%02X%02X",Int(r.rgb[0].rounded()),Int(r.rgb[1].rounded()),Int(r.rgb[2].rounded()))
            var layer=ShelfEditorLayer();layer.kind = .rectangle;layer.layerName=outer ? "Background color":"Background · Panel"
            layer.rect=outer ? ShelfEditRect(x:0,y:0,width:1,height:1):ShelfEditRect(x:Double(r.x)/Double(w),y:Double(r.y)/Double(h),width:Double(r.width)/Double(w),height:Double(r.height)/Double(h))
            layer.color=hex;layer.coverColor=hex
            return layer.valid ? layer:nil
        }
    }
    static func backgroundLayer(_ base:CGImage)->ShelfEditorLayer? {sceneSurfaces(base).first{$0.layerName=="Background color"}}
    static func surfaceMatches(_ a:ShelfEditorLayer,_ b:ShelfEditorLayer)->Bool {
        a.layerName==b.layerName && a.coverColor==b.coverColor && sourceOverlap(a.rect,b.rect)>0.85*max(a.rect.width*a.rect.height,b.rect.width*b.rect.height)
    }
    // Protect small OCR fragments embedded inside compact artwork. Examine the
    // surrounding ink, not a particular brand, string, or expected position.
    static func embeddedGraphicText(_ base:CGImage,box:ShelfEditRect,background:String)->Bool {
        guard box.height<0.035,box.width<0.15,box.width/max(0.0001,box.height)<6 else{return false}
        let r=pixelBox(base,box),h=r.height,w=r.width
        guard h>=2,w>=3 else{return false}
        let bg=color(background).components ?? []
        guard bg.count>=3 else{return false}
        let c=bg.prefix(3).map{Double($0)*255}
        let below=CGRect(x:r.minX-w*0.15,y:r.maxY+h*0.35,width:w*1.3,height:h*2.4)
        let above=CGRect(x:r.minX-w*0.15,y:r.minY-h*2.75,width:w*1.3,height:h*2.4)
        for region in [below,above] {
            guard region.minX>=0,region.minY>=0,region.maxX<=CGFloat(base.width),region.maxY<=CGFloat(base.height),let px=sample(base,region,width:48,height:48) else{continue}
            var rows=0,columns=Set<Int>(),count=0
            for y in 0..<48 {var row=0;for x in 0..<48 where !nearBackground(px,(y*48+x)*4,c,tolerance:45){row+=1;count+=1;columns.insert(x)};if row>=8{rows+=1}}
            if rows>=23,columns.count>=24,count>=400{return true}
        }
        return false
    }
    // Conservative color replacement: only pixels near the measured flat background.
    // Blend the tolerance boundary rather than changing saturated or dark objects.
    static func recolorFlatPixels(_ bytes:inout [UInt8],from:[Double],to:[Double]) {
        guard from.count==3,to.count==3,bytes.count%4==0 else{return}
        for i in stride(from:0,to:bytes.count,by:4) where bytes[i+3]>=250 {
            let distance=max(abs(Double(bytes[i])-from[0]),max(abs(Double(bytes[i+1])-from[1]),abs(Double(bytes[i+2])-from[2])))
            let amount=max(0,min(1,(36-distance)/24))
            if amount<=0{continue}
            for c in 0..<3{bytes[i+c]=UInt8(max(0,min(255,Int((Double(bytes[i+c])+amount*(to[c]-from[c])).rounded()))))}
        }
    }
    static func recoloredBackgrounds(_ base:CGImage,layers:[ShelfEditorLayer],inkLayers:[ShelfEditorLayer]=[])->CGImage? {
        guard base.width*base.height<=4_000_000,var bytes=sample(base,CGRect(x:0,y:0,width:base.width,height:base.height),width:base.width,height:base.height) else{return nil}
        var surfaces=[ShelfSceneOwnership.Surface]()
        for layer in layers {
            guard let a=color(layer.coverColor).components,let b=color(layer.color).components,a.count>=3,b.count>=3 else{return nil}
            let r=pixelBox(base,layer.rect);guard !r.isNull,!r.isEmpty else{return nil}
            let from=a.prefix(3).map{Int(max(0,min(255,($0*255).rounded())))}
            // Even hidden/unmodified surfaces reserve their original pixels.
            let to=layer.visible ? b.prefix(3).map{Int(max(0,min(255,($0*255).rounded())))}:from
            surfaces.append(.init(x:Int(r.minX),y:Int(r.minY),width:Int(r.width),height:Int(r.height),source:from,target:to))
        }
        let original=bytes
        guard ShelfSceneOwnership.recolor(&bytes,width:base.width,height:base.height,surfaces:surfaces) else{return nil}
        for panel in surfaces {
            let parent=surfaces.filter{$0.width*$0.height>panel.width*panel.height && $0.x<=panel.x && $0.y<=panel.y && $0.x+$0.width>=panel.x+panel.width && $0.y+$0.height>=panel.y+panel.height}.min{$0.width*$0.height<$1.width*$1.height}
            if let parent {ShelfSceneOwnership.rematteBoundary(&bytes,original:original,width:base.width,height:base.height,panel:panel,parent:parent)}
        }
        for layer in inkLayers {
            guard let style=layer.originalTextStyle,let ink=color(style.color).components,ink.count>=3,let bg=color(style.coverColor).components,bg.count>=3 else{continue}
            let r=pixelBox(base,style.rect);guard !r.isNull,!r.isEmpty else{continue}
            let rgb=bg.prefix(3).map{Int(max(0,min(255,($0*255).rounded())))}
            let candidates=surfaces.filter{surface in
                r.minX>=CGFloat(surface.x) && r.maxX<=CGFloat(surface.x+surface.width) && r.minY>=CGFloat(surface.y) && r.maxY<=CGFloat(surface.y+surface.height) && (0..<3).allSatisfy{abs(surface.source[$0]-rgb[$0])<=12}
            }
            guard let surface=candidates.min(by:{$0.width*$0.height<$1.width*$1.height}),surface.source != surface.target else{continue}
            ShelfSceneOwnership.rematteInk(&bytes,original:original,width:base.width,height:base.height,surface:surface,ink:ink.prefix(3).map{Int(max(0,min(255,($0*255).rounded())))},x:Int(r.minX),y:Int(r.minY),boxWidth:Int(r.width),boxHeight:Int(r.height))
        }
        guard let provider=CGDataProvider(data:Data(bytes) as CFData) else{return nil}
        return CGImage(width:base.width,height:base.height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:base.width*4,space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
    }
    // All dependencies of source repair are derived from immutable source
    // geometry, not from the object's current position, tint or opacity.
    private struct RepairSignature:Equatable {
        let id:UUID;let kind:ShelfEditorLayer.Kind;let cover:ShelfEditRect?
        let source:ShelfEditRect?;let originalRect:ShelfEditRect?;let originalInk:String?
        let background:String;let name:String?;let usesCutout:Bool;let data:Data?
        init(_ l:ShelfEditorLayer){id=l.id;kind=l.kind;cover=l.cover;source=l.imageSource
            originalRect=l.originalTextStyle?.rect;originalInk=l.originalTextStyle?.color
            background=l.coverColor;name=l.layerName;usesCutout=l.useCutoutPixels == true;data=l.cutoutPNG}
    }
    private struct InkSignature:Equatable {
        let rect:ShelfEditRect;let ink:String;let background:String
    }
    private struct BackgroundSignature:Equatable {
        let surfaces:[ShelfEditorLayer];let ink:[InkSignature]
    }
    fileprivate struct RepairResult {
        let patch:SourcePatch?;let fill:CGColor;let mask:CGImage?
    }
    // A per-editor cache, used exclusively on the serial preview worker. Full
    // resolution export and synchronous edit validation still run uncached.
    final class PreviewCache: @unchecked Sendable {
        private var base:CGImage?
        private var backgroundMemo=ShelfRenderMemo<BackgroundSignature,Int,CGImage>(budget:16*1024*1024,limit:1)
        private var repairMemo=ShelfRenderMemo<[RepairSignature],UUID,RepairResult>(budget:12*1024*1024,limit:40)
        fileprivate func prepare(_ image:CGImage,layers:[ShelfEditorLayer]) {
            if base !== image {base=image;backgroundMemo.clear();repairMemo.clear()}
            let bg=layers.filter{ShelfEditRenderer.isBackground($0)}
            let ink=layers.compactMap{layer -> InkSignature? in
                guard layer.kind == .text,let style=layer.originalTextStyle else{return nil}
                return InkSignature(rect:style.rect,ink:style.color,background:style.coverColor)
            }
            backgroundMemo.prepare(BackgroundSignature(surfaces:bg,ink:ink))
            repairMemo.prepare(layers.filter{$0.cover != nil || ($0.kind == .text && $0.originalTextStyle != nil)}.map{RepairSignature($0)})
        }
        fileprivate func background(_ image:CGImage,layers:[ShelfEditorLayer])->CGImage? {
            if let found=backgroundMemo.value(for:0){return found}
            guard let result=ShelfEditRenderer.recoloredBackgrounds(image,layers:layers.filter{ShelfEditRenderer.isBackground($0)},inkLayers:layers.filter{$0.kind == .text}) else{return nil}
            backgroundMemo.store(result,for:0,cost:result.bytesPerRow*result.height);return result
        }
        private func cachedRepair(_ layer:ShelfEditorLayer)->RepairResult?{repairMemo.value(for:layer.id)}
        private func rememberRepair(_ result:RepairResult,layer:ShelfEditorLayer){repairMemo.store(result,for:layer.id,cost:(result.patch?.coverage.count ?? 0)*2+256)}
        // Keep the actual repair policy identical to the uncached path.
        fileprivate func repair(_ image:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->RepairResult? {
            if let found=cachedRepair(layer){return found}
            guard let result=ShelfEditRenderer.sourceRepair(image,layer:layer,layers:layers) else{return nil}
            rememberRepair(result,layer:layer);return result
        }
    }
    private static func sourceRepair(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->RepairResult? {
        let special=isolatedGraphic(layer)
        if special && !isCornerGraphic(layer) && !isSegmentGraphic(layer) {
            guard validatedGraphicBackground(base,layer:layer,layers:layers) != nil else{return nil}
        }
        let patch=special ? graphicSourcePatch(base,layer:layer):localTextPatch(base,layer:layer,layers:layers)
        if special && patch==nil{return nil}
        if special,layers.contains(where:{$0.id != layer.id && $0.cover != nil && sourceConflict(base,layer,$0)}){return nil}
        guard let fill=patch?.background ?? safeSourceBackground(base,layer:layer,layers:layers) else{return nil}
        let mask=patch?.image()
        if patch != nil && mask==nil{return nil}
        return RepairResult(patch:patch,fill:fill,mask:mask)
    }
    static func canRepairSource(_ base:CGImage,layer:ShelfEditorLayer,layers:[ShelfEditorLayer])->Bool {
        sourceRepair(base,layer:layer,layers:layers) != nil
    }
    static func composite(_ base: CGImage, layers: [ShelfEditorLayer]) -> CGImage? {
        compositeImpl(base,layers:layers,previewCache:nil)
    }
    static func compositePreview(_ base:CGImage,layers:[ShelfEditorLayer],cache:PreviewCache)->CGImage? {
        compositeImpl(base,layers:layers,previewCache:cache)
    }
    private static func compositeImpl(_ base: CGImage, layers: [ShelfEditorLayer],previewCache:PreviewCache?) -> CGImage? {
        previewCache?.prepare(base,layers:layers)
        let bgLayers=layers.filter{isBackground($0) && $0.visible && $0.color != $0.coverColor}
        let source:CGImage
        if !bgLayers.isEmpty {
            let changed:CGImage?
            if let previewCache{changed=previewCache.background(base,layers:layers)}else{changed=recoloredBackgrounds(base,layers:layers.filter{isBackground($0)},inkLayers:layers.filter{$0.kind == .text})}
            guard let changed else{return nil};source=changed
        }else{source=base}
        let validLayers=layers.filter { layer in
            guard layer.valid,!isBackground(layer) else{return false}
            if layer.visible && layer.preservesOriginalTextPixels{return false}
            if layer.kind == .image && layer.visible && layer.cover != nil && layer.rect == layer.imageSource && (layer.opacity ?? 1) == 1 && !isTintedGraphic(layer){return false}
            return true
        }
        let active=validLayers.filter(\.visible)
        if active.isEmpty && !validLayers.contains(where:{($0.kind == .image || $0.originalTextStyle != nil || $0.imageSource != nil) && $0.cover != nil}) { return source }
        guard let ctx=CGContext(data:nil,width:base.width,height:base.height,bitsPerComponent:8,bytesPerRow:0,space:(base.colorSpace.flatMap{$0.model == .rgb ? $0:nil} ?? CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let w=CGFloat(base.width),h=CGFloat(base.height)
        func rect(_ r:ShelfEditRect)->CGRect { CGRect(x:CGFloat(r.x)*w,y:(1-CGFloat(r.y+r.height))*h,width:CGFloat(r.width)*w,height:CGFloat(r.height)*h) }
        ctx.draw(source,in:CGRect(x:0,y:0,width:w,height:h))
        for layer in validLayers where layer.visible || layer.kind == .image || layer.originalTextStyle != nil || layer.imageSource != nil {
            if ShelfNativeTextLayout.renderableAppend(layer,width:w,height:h) != nil {continue}
            if let cover=layer.cover {
                // In-place extracted pixels are unchanged until the layer moves or hides.
                if layer.kind == .image && layer.visible && layer.rect == layer.imageSource && (layer.opacity ?? 1) == 1 && !isTintedGraphic(layer) {continue}
                ctx.saveGState()
                if !isolatedGraphic(layer),(layer.kind == .image || layer.imageSource != nil),let data=layer.cutoutPNG {
                    guard let cutout=cutoutImage(data),let mask=encodedCoverageMask(cutout,data:data) else {ctx.restoreGState();return nil}
                    ctx.clip(to:rect(cover),mask:mask)
                }
                // Source repair is conservative: no guessed opaque fill on uncertain backgrounds.
                let repair:RepairResult?
                if let previewCache{repair=previewCache.repair(base,layer:layer,layers:layers)}else{repair=sourceRepair(base,layer:layer,layers:layers)}
                guard let repair else{ctx.restoreGState();return nil}
                let patch=repair.patch,fill=repair.fill
                let repairColor:CGColor
                let local=layers.filter{isBackground($0) && sourceOverlap($0.rect,cover)>0.85*cover.width*cover.height}.compactMap{bg -> (ShelfEditorLayer,Double)? in
                    guard let a=fill.components,let b=color(bg.coverColor).components,a.count>=3,b.count>=3 else{return nil}
                    let d=(0..<3).map{Double(abs(a[$0]-b[$0]))}.max() ?? 1
                    return d<=12.0/255 ? (bg,d):nil
                }.min{a,b in
                    if abs(a.1-b.1)>0.00001{return a.1<b.1}
                    return a.0.rect.width*a.0.rect.height<b.0.rect.width*b.0.rect.height
                }
                repairColor=local.flatMap{$0.0.visible && $0.0.color != $0.0.coverColor ? color($0.0.color):nil} ?? fill
                ctx.setFillColor(repairColor)
                if let patch {
                    guard let mask=repair.mask else{ctx.restoreGState();return nil}
                    let target=CGRect(x:patch.rect.minX,y:h-patch.rect.maxY,width:patch.rect.width,height:patch.rect.height)
                    ctx.interpolationQuality = .none;ctx.clip(to:target,mask:mask);ctx.fill(target)
                }else{ctx.fill(rect(cover))}
                ctx.restoreGState()
            }
        }
        var effectContext:CIContext?
        for layer in active {
            let r=rect(layer.rect), c=color(layer.color)
            ctx.saveGState();ctx.clip(to:r)
            ctx.setFillColor(c);ctx.setStrokeColor(c)
            switch layer.kind {
            case .image:
                // Raster layers use an immutable original region or a transparent subject cutout.
                if layer.cover != nil && layer.rect == layer.imageSource && (layer.opacity ?? 1) == 1 && !isTintedGraphic(layer) {break}
                let bitmap:CGImage?
                if layer.useCutoutPixels == true,let data=layer.cutoutPNG {bitmap=cutoutImage(data)}
                else if let data=layer.cutoutPNG,let cut=cutoutImage(data),let mask=encodedCoverageMask(cut,data:data),let source=layer.imageSource,let original=sourceCrop(base,source) {
                    ctx.clip(to:r,mask:mask);bitmap=original
                } else if let data=layer.cutoutPNG {bitmap=cutoutImage(data)}
                else if let source=layer.imageSource {bitmap=sourceCrop(base,source)}
                else {bitmap=nil}
                guard let bitmap else {ctx.restoreGState();return nil}
                ctx.setAlpha(CGFloat(layer.opacity ?? 1));ctx.interpolationQuality = .high
                if isTintedGraphic(layer),let mask=coverageMask(bitmap){ctx.clip(to:r,mask:mask);ctx.setFillColor(c);ctx.fill(r)}else{ctx.draw(bitmap,in:r)}
            case .rectangle: ctx.fill(r)
            case .roundedRectangle:
                let radius=min(r.width,r.height)*CGFloat(layer.cornerRadius ?? 0.22)
                ctx.setAlpha(CGFloat(layer.opacity ?? 1));ctx.addPath(CGPath(roundedRect:r,cornerWidth:radius,cornerHeight:radius,transform:nil));ctx.fillPath()
            case .ellipse: ctx.setAlpha(CGFloat(layer.opacity ?? 1));ctx.fillEllipse(in:r)
            case .highlight: ctx.setAlpha(0.36);ctx.fill(r)
            case .outline:
                let line=max(1,min(w,h)*0.004);ctx.setLineWidth(line);ctx.stroke(r.insetBy(dx:line/2,dy:line/2))
            case .arrow:
                let line=max(1,min(w,h)*0.004), inset=max(line, min(r.width,r.height)*0.1)
                let a=CGPoint(x:r.minX+inset,y:r.minY+inset), b=CGPoint(x:r.maxX-inset,y:r.maxY-inset)
                let angle=atan2(b.y-a.y,b.x-a.x), tip=max(line*2,min(r.width,r.height)*0.23)
                ctx.setLineWidth(line);ctx.setLineCap(.round);ctx.move(to:a);ctx.addLine(to:b)
                ctx.move(to:CGPoint(x:b.x-tip*cos(angle-0.55),y:b.y-tip*sin(angle-0.55)));ctx.addLine(to:b);ctx.addLine(to:CGPoint(x:b.x-tip*cos(angle+0.55),y:b.y-tip*sin(angle+0.55)));ctx.strokePath()
            case .repair:
                guard let fill=flatTextBackground(base,box:layer.rect) else{ctx.restoreGState();return nil}
                ctx.setFillColor(fill);ctx.fill(r)
            case .blur, .pixelate:
                // Render the cropped visible composition, not the untouched source.
                // Strong redaction should use an opaque rectangle instead.
                if let composed=ctx.makeImage() {
                    let ci=CIImage(cgImage:composed)
                    let strength=CGFloat(layer.effectStrength ?? 0.65)
                    let amount=max(4,min(160,min(w,h)*0.04*strength))
                    let roi=r.insetBy(dx:-amount*3,dy:-amount*3).intersection(ci.extent).integral
                    let input=ci.cropped(to:roi).clampedToExtent()
                    let output:CIImage
                    if layer.kind == .blur {output=input.applyingFilter("CIGaussianBlur",parameters:[kCIInputRadiusKey:amount])}
                    else {output=input.applyingFilter("CIPixellate",parameters:[kCIInputScaleKey:amount])}
                    if effectContext == nil {effectContext=CIContext(options:[.cacheIntermediates:false])}
                    if let filtered=effectContext?.createCGImage(output,from:r.integral) {ctx.draw(filtered,in:r.integral)}
                    else {ctx.restoreGState();return nil}
                } else {ctx.restoreGState();return nil}
            case .text:
                if let original=layer.originalTextStyle, layer.text == original.text,layer.font == original.font,layer.bold == original.bold,
                   layer.fontSize == original.fontSize,layer.tracking == original.tracking,
                   let mask=originalGlyphMask(base,box:original.rect,foreground:original.color,background:original.coverColor,expandedForRepair:false) {
                    ctx.clip(to:r,mask:mask);ctx.setFillColor(c);ctx.fill(r);break
                }
                if layer.flowAlignment != nil {
                    guard ShelfNativeTextLayout.drawFlow(layer,in:r,width:w,height:h,context:ctx) else {ctx.restoreGState();return nil}
                    ctx.restoreGState();continue
                }
                if ShelfNativeTextLayout.draw(layer,in:r,width:w,height:h,context:ctx){ctx.restoreGState();continue}
                let size=max(2,CGFloat(layer.fontSize)*min(w,h))
                let font=nativeFont(layer.font,bold:layer.bold,size:size)
                let attrs:[NSAttributedString.Key:Any]=[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):c,NSAttributedString.Key(kCTKernAttributeName as String):CGFloat(layer.tracking ?? 0)*size]
                let text=NSAttributedString(string:layer.text,attributes:attrs)
                let setter=CTFramesetterCreateWithAttributedString(text as CFAttributedString)
                let frame=CTFramesetterCreateFrame(setter,CFRange(location:0,length:0),CGPath(rect:r,transform:nil),nil)
                ctx.textMatrix = .identity; CTFrameDraw(frame,ctx)
            }
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
    static func png(_ image:CGImage)->Data? {
        let data=NSMutableData()
        guard let dest=CGImageDestinationCreateWithData(data as CFMutableData,UTType.png.identifier as CFString,1,nil) else { return nil }
        CGImageDestinationAddImage(dest,image,nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
    static func sampledColor(_ cg:CGImage, at rect:ShelfEditRect)->(String,String) {
        // Estimate flat background from the narrow strips outside the recognized line.
        let w=Double(cg.width),h=Double(cg.height), padding=max(1.0,min(h*0.002,rect.height*h*0.18))
        let px=rect.x*w,py=rect.y*h,pw=rect.width*w,ph=rect.height*h
        let strips=[CGRect(x:px,y:py-padding,width:pw,height:padding),CGRect(x:px,y:py+ph,width:pw,height:padding),CGRect(x:px-padding,y:py,width:padding,height:ph),CGRect(x:px+pw,y:py,width:padding,height:ph)]
        var values:[[UInt8]]=[]
        for strip in strips {
            let clipped=strip.integral.intersection(CGRect(x:0,y:0,width:cg.width,height:cg.height))
            guard !clipped.isNull,clipped.width>=1,clipped.height>=1,let crop=cg.cropping(to:clipped) else {continue}
            var pixel=[UInt8](repeating:0,count:4)
            let ok=pixel.withUnsafeMutableBytes { bytes -> Bool in
                guard let ctx=CGContext(data:bytes.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:(CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return false}
                ctx.interpolationQuality = .medium;ctx.draw(crop,in:CGRect(x:0,y:0,width:1,height:1));return true
            }
            if ok,pixel[3]>200 { values.append(pixel) }
        }
        guard !values.isEmpty else {return("White","Black")}
        let rgb=(0..<3).map { channel -> Int in let sorted=values.map{Int($0[channel])}.sorted();return sorted[sorted.count/2] }
        let roi=CGRect(x:px,y:py,width:pw,height:ph)
        let sampleW=max(1,min(256,Int(pw))),sampleH=max(1,min(96,Int(ph)))
        let local=sample(cg,roi,width:sampleW,height:sampleH).flatMap{dominantBackground($0)}
        let resolved=local.flatMap{candidate -> [Int]? in
            guard (0..<3).allSatisfy({abs(candidate[$0]-Double(rgb[$0]))<=55}) else{return nil}
            return candidate.map{Int($0.rounded())}
        } ?? rgb
        let bg=String(format:"#%02X%02X%02X",resolved[0],resolved[1],resolved[2])
        let luminance=0.299*Double(rgb[0])+0.587*Double(rgb[1])+0.114*Double(rgb[2])
        return(bg,luminance>145 ? "Black":"White")
    }
}

@MainActor final class ShelfBasicImageEditor: ObservableObject {
    @Published private(set) var preview:NSImage
    @Published private(set) var canUndo=false
    @Published private(set) var canRedo=false
    @Published private(set) var layers:[ShelfEditorLayer]=[]
    @Published var selectedLayer:UUID? { didSet { if oldValue != selectedLayer { selection = Set(selectedLayer.map { [$0] } ?? []) } } }
    @Published private(set) var selection=Set<UUID>()
    @Published var canvasZoom:Double=1
    @Published private(set) var inlineReady=false
    @Published private(set) var previewIsCurrent=false
    let originalPreview:NSImage
    private var keyMonitor:Any?
    private var copiedLayers:[ShelfEditorLayer]=[]
    private var resizingLayer:UUID?
    private var lastDragPublish:TimeInterval=0
    private var gestureStart:State?
    private var gestureFuture:[State]=[]
    var workspaceFileName:String { source.lastPathComponent }
    func setWorkspaceAppearance(_ choice:String){
        switch choice {case "Light":window?.appearance=NSAppearance(named:.aqua);case "Dark":window?.appearance=NSAppearance(named:.darkAqua);default:window?.appearance=nil}
    }
    var imageDimensions:String { "\(Int(current.extent.width)) × \(Int(current.extent.height)) px" }
    var imageShortSide:Double { max(1,Double(min(current.extent.width,current.extent.height))) }
    var primaryLayer:ShelfEditorLayer? { layers.first(where:{$0.id==selectedLayer}) }
    func focusCanvas(){ if let window,window.isKeyWindow,window.attachedSheet == nil {window.makeFirstResponder(nil)} }
    func updateSelected(_ id:UUID,_ update:(inout ShelfEditorLayer)->Void){
        guard selectedLayer==id else{return};guard finishInline() else{return};guard var layer=primaryLayer,layer.id==id else{return};update(&layer);editLayer(layer);focusCanvas()
    }
    func editSelectedText(){if let id=selectedLayer{beginInline(id)}}
    func toggleVisibility(_ id:UUID){guard finishInline() else{return};guard var l=layers.first(where:{$0.id==id}) else{return};l.visible.toggle();editLayer(l);if !l.visible && layers.first(where:{$0.id==id})?.visible == false && selection.contains(id){clearSelection()}}
    func cutSelection(){guard finishInline(),!busy,!selection.isEmpty,canModifySelection(),!layers.contains(where:{selection.contains($0.id) && $0.kind == .repair}) else{return};copySelection();if !copiedLayers.isEmpty{removeSelection()}}
    func beginResize(_ id:UUID)->Bool {
        guard finishInline(),!busy,let l=layers.first(where:{$0.id==id}),!ShelfEditRenderer.isBackground(l),canModifySource(l) else{return false}
        if resizingLayer != id {beginGesture();resizingLayer=id};return true
    }
    func endResize(){resizingLayer=nil;lastLiveEdit=nil;finishGesture()}
    private func schedulePreview(){
        if previewIsCurrent{previewIsCurrent=false}
        // Coalesce input while allowing intermediate frames from this live epoch.
        livePreview=true;previewRevision=UUID();pendingPreview=nil
        let undoAvailable = !history.isEmpty,redoAvailable = !future.isEmpty
        if canUndo != undoAvailable{canUndo=undoAvailable};if canRedo != redoAvailable{canRedo=redoAvailable}
        guard renderTask == nil else{return}
        renderTask=Task { [weak self] in
            do {try await Task.sleep(nanoseconds:33_000_000)} catch {return}
            guard let self,!self.closed,!Task.isCancelled else{return};self.refresh(live:true)
        }
    }
    var canvasGestureActive:Bool {gestureStart != nil}
    func endCanvasDrag(){finishGesture()}
    private func beginGesture(){
        gestureStart=State(image:current,layers:layers,selection:selection,primary:selectedLayer)
        gestureFuture=future
        lastLiveEdit=nil
    }
    private func cancelCanvasGesture(){
        guard let before=gestureStart else{return}
        gestureStart=nil;resizingLayer=nil;lastLiveEdit=nil
        layers=before.layers;future=gestureFuture;gestureFuture=[]
        status="Movement cancelled.";refresh()
    }
    private func finishGesture(){
        guard let before=gestureStart else{refresh();return}
        gestureStart=nil
        let redoBefore=gestureFuture;gestureFuture=[]
        if before.layers == layers {
            future=redoBefore;refresh();return
        }
        // A failed composite must not leave selection handles at a position
        // that was never rendered. Validate on the serial preview worker.
        guard let base=basePreview else{layers=before.layers;future=redoBefore;refresh();return}
        let candidate=layers
        renderTask?.cancel();renderTask=nil;pendingPreview=nil;previewEpoch=UUID();previewRevision=UUID();livePreview=false
        let epoch=previewEpoch
        busy=true;status="Applying movement…"
        let cache=previewCache
        Self.previewWorker.async { [weak self] in
            let rendered=autoreleasepool {ShelfEditRenderer.compositePreview(base,layers:candidate,cache:cache)}
            Task { @MainActor in
                guard let self,!self.closed,self.previewEpoch==epoch else{return}
                self.busy=false
                if let rendered {
                    self.preview=NSImage(cgImage:rendered,size:NSSize(width:CGFloat(rendered.width),height:CGFloat(rendered.height)))
                    self.previewIsCurrent=true;self.history.append(before);if self.history.count>20{self.history.removeFirst()};self.future.removeAll();self.status="Ready to edit."
                }else{
                    self.layers=before.layers;self.future=redoBefore
                    self.status="Move could not be applied safely. Previous position restored."
                    self.refresh()
                }
                self.canUndo = !self.history.isEmpty;self.canRedo = !self.future.isEmpty
            }
        }
    }

    func select(_ id:UUID,extend:Bool=false){
        guard finishInline() else{return};focusCanvas();textSelectionMode=false
        var ids=selection
        if extend {if ids.contains(id){ids.remove(id)}else{ids.insert(id)}}else{ids=[id]}
        let primary=ids.contains(id) ? id : layers.last(where:{ids.contains($0.id)})?.id
        if selectedLayer != primary{selectedLayer=primary}
        if selection != ids{selection=ids}
    }
    func clearSelection(){guard finishInline() else{return};selectedLayer=nil;selection=[];focusCanvas()}
    func selectAll(){guard finishInline() else{return};let ids=layers.filter{$0.visible && !ShelfEditRenderer.isBackground($0)}.map(\.id);selectedLayer=ids.last;selection=Set(ids);textSelectionMode=false}
    func selectRegion(_ box:ShelfEditRect){guard finishInline() else{return};focusCanvas();let ids=layers.filter{$0.visible && !ShelfEditRenderer.isBackground($0) && Self.overlap($0.rect,box)>0}.map(\.id);selectedLayer=ids.last;selection=Set(ids)}
    nonisolated private static func overlap(_ a:ShelfEditRect,_ b:ShelfEditRect)->Double {max(0,min(a.x+a.width,b.x+b.width)-max(a.x,b.x))*max(0,min(a.y+a.height,b.y+b.height)-max(a.y,b.y))}
    func removeSelection(){guard finishInline() else{return};guard !busy,!selection.isEmpty,canModifySelection() else{return};checkpoint();let ids=selection
        // Source-backed layers retain an invisible repair record so deletion does not reveal the original object.
        layers=layers.compactMap { layer in
            guard ids.contains(layer.id) else{return layer};guard layer.cover != nil else{return nil}
            var hidden=layer;hidden.visible=false;return hidden
        };selectedLayer=nil;selection=[];refresh()
    }
    func copySelection(){guard !busy else{return};copiedLayers=layers.filter{selection.contains($0.id) && $0.visible && $0.kind != .repair && !ShelfEditRenderer.isBackground($0)};status="Copied \(copiedLayers.count) layer(s) within DropShelf."}
    func pasteSelection(){guard finishInline(),!busy else{return};var additions:[ShelfEditorLayer]=[];var bytes=layers.reduce(0){$0+($1.cutoutPNG?.count ?? 0)}
        for source in copiedLayers where layers.count+additions.count<120 {
            var l=source;l.id=UUID();l.cover=nil;l.originalTextStyle=nil;l.visible=true;l.rect=l.rect.moved(dx:0.02,dy:0.02)
            let n=l.cutoutPNG?.count ?? 0;guard l.valid,bytes+n<=24*1024*1024 else{continue};bytes+=n;additions.append(l)
        }
        guard !additions.isEmpty else{return};checkpoint();layers.append(contentsOf:additions);selectedLayer=additions.last?.id;selection=Set(additions.map(\.id));textSelectionMode=false;refresh()
    }
    func duplicateSelection(){copySelection();pasteSelection()}
    func nudge(_ x:Double,_ y:Double){guard finishInline(),!busy,!selection.isEmpty,!layers.contains(where:{selection.contains($0.id) && ShelfEditRenderer.isBackground($0)}),canModifySelection() else{return};let w=Double(current.extent.width),h=Double(current.extent.height);guard w>0,h>0 else{return};checkpoint();for i in layers.indices where selection.contains(layers[i].id){layers[i].rect=layers[i].rect.moved(dx:x/w,dy:y/h)};refresh()}
    func arrangeSelection(front:Bool){guard finishInline(),!busy,!selection.isEmpty else{return};checkpoint();let a=layers.filter{selection.contains($0.id)},b=layers.filter{!selection.contains($0.id)};layers=front ? b+a:a+b;refresh()}
    func beginCanvasDrag(_ id:UUID)->[UUID:ShelfEditRect]{guard finishInline() else{return [:]};if !selection.contains(id){select(id)};focusCanvas();guard !busy,!layers.contains(where:{selection.contains($0.id) && ShelfEditRenderer.isBackground($0)}),canModifySelection() else{return [:]};beginGesture();lastDragPublish=0;return Dictionary(uniqueKeysWithValues:layers.filter{selection.contains($0.id)}.map{($0.id,$0.rect)})}
    func dragSelection(_ origins:[UUID:ShelfEditRect],dx:Double,dy:Double,force:Bool=false){
        guard !busy,gestureStart != nil,!origins.isEmpty else{return}
        let now=ProcessInfo.processInfo.systemUptime
        guard force || now-lastDragPublish>=1.0/60.0 else{return}
        let positions=ShelfEditRect.translatedGroup(origins,dx:dx,dy:dy)
        var next=layers
        for i in next.indices {if let rect=positions[next[i].id]{next[i].rect=rect}}
        guard next != layers else{return}
        lastDragPublish=now;layers=next;schedulePreview()
    }
    func cancelDetection(){guard busy,detectionInProgress else{return};operation=UUID();busy=false;detectionInProgress=false;detectAfterText=false;status="Detection cancelled. Existing layers preserved."}
    @Published private(set) var detectionInProgress=false
    private func handleKey(_ event:NSEvent)->Bool {
        guard let window,event.window === window,window.attachedSheet == nil,window.isKeyWindow else{return false}
        let mods=event.modifierFlags.intersection([.command,.shift,.option,.control]);let cmd=mods.contains(.command),shift=mods.contains(.shift)
        if gestureStart != nil {
            if event.keyCode==53 {cancelCanvasGesture();return true}
            return true
        }
        if inlineLayer != nil {
            if event.keyCode==53 {finishInline(cancel:true);focusCanvas();return true}
            if cmd && (event.keyCode==36 || event.keyCode==76) {if finishInline(){focusCanvas()};return true}
            return false
        }
        if window.firstResponder is NSTextView || window.firstResponder is NSTextField {return false}
        if busy {if event.keyCode==53 && detectionInProgress{cancelDetection();return true};return false}
        if cmd && !mods.contains(.option) && !mods.contains(.control){switch event.charactersIgnoringModifiers?.lowercased(){
        case "z":if shift{redo()}else{undo()};return true
        case "c":copySelection();return true
        case "x":cutSelection();return true
        case "v":pasteSelection();return true
        case "d":duplicateSelection();return true
        case "a":selectAll();return true
        case "s":saveProject();return true
        case "0":canvasZoom=1;return true
        case "+","=":canvasZoom=min(4,canvasZoom*1.25);return true
        case "-":canvasZoom=max(0.25,canvasZoom/1.25);return true
        default:return false}}
        guard !cmd,!mods.contains(.option),!mods.contains(.control) else{return false}
        let step=shift ? 10.0:1.0
        switch event.keyCode{case 51,117:removeSelection();return true
        case 36,76:if let id=selectedLayer{beginInline(id)};return true
        case 53:clearSelection();return true
        case 123:nudge(-step,0);return true
        case 124:nudge(step,0);return true
        case 125:nudge(0,step);return true
        case 126:nudge(0,-step);return true
        default:return false}
    }
    @Published var textSelectionMode=true
    @Published private(set) var inlineLayer:UUID?
    @Published var inlineDraft=""
    var inlineTextAlignment:String {
        guard let id=inlineLayer,let layer=layers.first(where:{$0.id==id}),let base=basePreview else{return "leading"}
        return layer.flowAlignment ?? ShelfEditRenderer.paragraphAlignment(layer,base:base,containers:layers).rawValue
    }
    // Geometry only: no background repair or image composition while typing.
    var inlineResolvedLayer: ShelfEditorLayer? {
        guard let id=inlineLayer,let layer=layers.first(where:{$0.id==id}),let base=basePreview else{return nil}
        return ShelfEditRenderer.resolvedTextEdit(layer,text:String(inlineDraft.prefix(4000)),base:base,containers:layers)
    }
    func beginInline(_ id:UUID){
        if inlineLayer==id {return}
        guard finishInline(),!busy,let l=layers.first(where:{$0.id==id && $0.kind == .text && $0.visible}) else{return}
        selectedLayer=id;textSelectionMode=false
        // A draft is a temporary UI overlay, not a change to the composition.
        inlineDraft=l.text;inlineLayer=id;inlineReady=true
        status="Type on the image. Apply or click outside to save; Escape cancels."
    }
    private func reportInlineFailure(id:UUID,draft:String,message:String,offerFit:Bool=false) {
        status=message
        guard let window,window.attachedSheet==nil else{return}
        let alert=NSAlert();alert.messageText="Text could not be applied";alert.informativeText=message+" Keep editing, or copy the draft and return to the image. The original is unchanged."
        if offerFit {
            alert.addButton(withTitle:"Fit Text (Smaller Size)");alert.addButton(withTitle:"Keep Editing");alert.addButton(withTitle:"Copy Draft & Close")
        }else{alert.addButton(withTitle:"Keep Editing");alert.addButton(withTitle:"Copy Draft & Close");alert.addButton(withTitle:"Discard Draft")}
        alert.beginSheetModal(for:window){[weak self] response in
            guard let self,self.inlineLayer==id else{return}
            if offerFit && response == .alertFirstButtonReturn { if self.finishInline(allowShrink:true){self.focusCanvas()};return }
            if (offerFit && response == .alertThirdButtonReturn) || (!offerFit && response == .alertSecondButtonReturn) {
                NSPasteboard.general.clearContents();NSPasteboard.general.setString(draft,forType:.string)
                self.finishInline(cancel:true);self.status="Draft copied. Original unchanged.";self.focusCanvas()
            }else if !offerFit && response == .alertThirdButtonReturn {self.finishInline(cancel:true);self.focusCanvas()}
        }
    }
    @discardableResult func finishInline(cancel:Bool=false,allowShrink:Bool=false)->Bool {
        guard let id=inlineLayer else{return true}
        let draft=String(inlineDraft.prefix(4000))
        if !cancel,let index=layers.firstIndex(where:{$0.id==id}),layers[index].text != draft {
            let previous=layers[index]
            guard let base=basePreview else{return false}
            guard let changed=ShelfEditRenderer.resolvedTextEdit(previous,text:draft,base:base,containers:layers,allowShrink:allowShrink) else {
                reportInlineFailure(id:id,draft:draft,message:"The text is larger than the available canvas at this font size. Shorten the text or choose a smaller size.",offerFit:!allowShrink)
                return false
            }
            var candidate=layers;candidate[index]=changed
            // Validate the same composition that preview/export use. Retain the draft on failure.
            guard changed.valid,let rendered=ShelfEditRenderer.composite(base,layers:candidate) else {
                reportInlineFailure(id:id,draft:draft,message:"The background or text bounds could not be reconstructed safely.")
                return false
            }
            checkpoint();layers=candidate
            // Commit the exact validated preview rather than asking the worker
            // to repeat the same composition. Invalidate any in-flight old job.
            renderTask?.cancel();renderTask=nil;pendingPreview=nil;previewRevision=UUID();previewEpoch=UUID();livePreview=false
            preview=NSImage(cgImage:rendered,size:NSSize(width:CGFloat(rendered.width),height:CGFloat(rendered.height)))
            previewIsCurrent=true;canUndo = !history.isEmpty;canRedo = !future.isEmpty
            status="Text updated. Double-click to edit again."
        } else {status=cancel ? "Text editing cancelled.":"Ready to edit."}
        inlineLayer=nil;inlineReady=false;return true
    }
    @Published var cropPercent=80.0
    @Published private(set) var detected:[ShelfDetectedText]=[]
    @Published private(set) var busy=false
    @Published private(set) var status=""
    private struct State { let image:CIImage;let layers:[ShelfEditorLayer];let selection:Set<UUID>;let primary:UUID? }
    private let original:CIImage
    private let originalLayers:[ShelfEditorLayer]
    private var current:CIImage
    private var history:[State]=[],future:[State]=[]
    private let context=CIContext(options:[.cacheIntermediates:false])
    private var basePreview:CGImage?
    private let source:URL
    private let completion:(URL)->Void
    private var operation=UUID()
    private var closed=false
    private weak var window:NSWindow?
    private static let worker=DispatchQueue(label:"com.boski.dropshelf.image-edit",qos:.userInitiated)
    private static var windows:[NSWindow]=[]
    private var closeObserver:NSObjectProtocol?
    private init(source:URL,image:CIImage,preview:NSImage,layers:[ShelfEditorLayer],completion:@escaping(URL)->Void) {
        self.source=source;original=image;originalLayers=layers;current=image;self.preview=preview;self.originalPreview=preview;self.layers=layers;self.completion=completion
    }
    static func chooseImage() {
        guard ShelfImageEditorPreferences.enabled() else { return }
        let panel=NSOpenPanel();panel.canChooseDirectories=false;panel.allowsMultipleSelection=false
        panel.allowedContentTypes=[.image, UTType(filenameExtension:"dropshelfimage") ?? .data]
        panel.begin { response in
            guard response == .OK, let url=panel.url else { return }
            Task { @MainActor in Self.open(url) { result in NSWorkspace.shared.activateFileViewerSelecting([result]) } }
        }
    }
    static func open(_ url:URL,completion:@escaping(URL)->Void) {
        guard ShelfImageEditorPreferences.enabled() else { return }
        if url.pathExtension.lowercased()=="dropshelfimage" {
            do {
                let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
                guard size<=ShelfImageEditProject.maxFileBytes+1_000_000 else {throw CocoaError(.fileReadCorruptFile)}
                let p=try PropertyListDecoder().decode(ShelfImageEditProject.self,from:Data(contentsOf:url,options:.mappedIfSafe))
                guard p.valid,let image=CIImage(data:p.basePNG),image.extent.width>0,image.extent.height>0,image.extent.width<=20000,image.extent.height<=20000,image.extent.width*image.extent.height<=40_000_000 else {throw CocoaError(.fileReadCorruptFile)}
                openImage(url,layers:p.layers,image:image,completion:completion)
            } catch {ShelfDataLocation.alert("Cannot open project",error.localizedDescription)}
        } else {openImage(url,layers:[],completion:completion)}
    }
    private static func openImage(_ url:URL,layers:[ShelfEditorLayer],image supplied:CIImage?=nil,completion:@escaping(URL)->Void) {
        guard let image=supplied ?? CIImage(contentsOf:url,options:[.applyOrientationProperty:true]),!image.extent.isEmpty,
              let thumb=ShelfEditRenderer.base(image,context:CIContext(options:[.cacheIntermediates:false]),maxDimension:2200) else {ShelfDataLocation.alert("Cannot edit image","This image format could not be decoded.");return}
        let preview=NSImage(cgImage:thumb,size:NSSize(width:CGFloat(thumb.width),height:CGFloat(thumb.height)))
        let editor=ShelfBasicImageEditor(source:url,image:image,preview:preview,layers:layers,completion:completion)
        let safe=NSScreen.main?.visibleFrame ?? NSRect(x:0,y:0,width:1050,height:680)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:min(1050,safe.width-32),height:min(680,safe.height-54)),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
        window.title="DropShelf — Smart Image Editor";window.isReleasedWhenClosed=false;window.minSize=NSSize(width:860,height:520)
        editor.window=window;editor.basePreview=thumb;editor.refresh()
        editor.keyMonitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown){[weak editor] event in
            let handled=MainActor.assumeIsolated { editor?.handleKey(event) == true };return handled ? nil:event
        }
        window.contentView=NSHostingView(rootView:ShelfBasicImageEditorView(editor:editor))
        windows.append(window)
        editor.closeObserver=NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:window,queue:.main) { [weak editor,weak window] _ in
            Task { @MainActor in
                guard let editor else {return};if let monitor=editor.keyMonitor{NSEvent.removeMonitor(monitor);editor.keyMonitor=nil};editor.closed=true;editor.renderTask?.cancel();editor.renderTask=nil;editor.operation=UUID();editor.busy=false;editor.pendingPreview=nil;editor.basePreview=nil;editor.context.clearCaches()
                if let token=editor.closeObserver {NotificationCenter.default.removeObserver(token);editor.closeObserver=nil}
                if let window {
                    Self.windows.removeAll{$0===window}
                    window.contentViewController=nil; window.contentView=nil
                }
                // Drain already-enqueued renderer work before evicting shared caches.
                // Reopening another editor protects its hot cache from a stale close.
                if Self.windows.isEmpty { Self.releaseIdleRendererCaches() }
            }
        }
        window.center();window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
        if layers.isEmpty && UserDefaults.standard.bool(forKey:ShelfImageEditorPreferences.detectKey) {editor.detectComposition()}
    }
    private static func releaseIdleRendererCaches() {
        let group = DispatchGroup()
        group.enter(); worker.async { group.leave() }
        group.enter(); previewWorker.async { group.leave() }
        group.notify(queue: .main) {
            Task { @MainActor in
                guard Self.windows.isEmpty else { return }
                ShelfEditRenderer.releaseDecodedBitmaps()
                ShelfGraphicHitCache.shared.releaseAll()
            }
        }
    }
    func openProject() {
        let panel=NSOpenPanel();panel.canChooseDirectories=false;panel.allowsMultipleSelection=false;panel.allowedContentTypes=[UTType(filenameExtension:"dropshelfimage") ?? .data]
        guard let window else {return}
        panel.beginSheetModal(for:window) { [weak self] response in
            guard response == .OK,let url=panel.url,let self else {return}
            Self.open(url,completion:self.completion)
        }
    }
    private var renderTask:Task<Void,Never>?
    private var lastLiveEdit: (UUID, TimeInterval)?
    private struct PreviewJob {let base:CGImage;let layers:[ShelfEditorLayer];let id:UUID;let epoch:UUID}
    private var previewEpoch=UUID()
    private var livePreview=false
    private var pendingPreview:PreviewJob?
    private var previewRendering=false
    private var previewRevision=UUID()
    private let previewCache=ShelfEditRenderer.PreviewCache()
    private static let previewWorker=DispatchQueue(label:"com.boski.dropshelf.image-preview",qos:.userInitiated)
    private func renderPendingPreview() {
        guard !closed,!previewRendering,let job=pendingPreview else{return}
        pendingPreview=nil;previewRendering=true
        let cache=previewCache
        Self.previewWorker.async{[weak self] in
            let image=autoreleasepool { ShelfEditRenderer.compositePreview(job.base,layers:job.layers,cache:cache) }
            Task { @MainActor in
                guard let self,!self.closed else{return}
                self.previewRendering=false
                if job.epoch == self.previewEpoch && (job.id == self.previewRevision || self.livePreview) {
                    if let image {self.preview=NSImage(cgImage:image,size:NSSize(width:CGFloat(image.width),height:CGFloat(image.height)));self.previewIsCurrent=job.id == self.previewRevision && self.renderTask == nil;if self.previewIsCurrent{self.livePreview=false}}
                    else {
                        if self.inlineLayer == nil && !self.livePreview {self.status="Composition could not be safely rendered. Undo the last edit; original image is unchanged."}
                    }
                }
                self.renderPendingPreview()
            }
        }
    }
    private func refresh(baseChanged:Bool=false,live:Bool=false) {
        if !live || baseChanged {previewEpoch=UUID();livePreview=false}
        if previewIsCurrent{previewIsCurrent=false}
        renderTask?.cancel();renderTask=nil
        if baseChanged || basePreview==nil {basePreview=ShelfEditRenderer.base(current,context:context,maxDimension:2200)}
        if let base=basePreview {
            let shown=layers
            previewRevision=UUID();pendingPreview=PreviewJob(base:base,layers:shown,id:previewRevision,epoch:previewEpoch);renderPendingPreview()
        }
        let undoAvailable = !history.isEmpty,redoAvailable = !future.isEmpty
        if canUndo != undoAvailable{canUndo=undoAvailable};if canRedo != redoAvailable{canRedo=redoAvailable}
    }
    // Phase 1 repair policy. The source remains immutable; uncertain regions are not removed.
    private func canModifySource(_ layer:ShelfEditorLayer)->Bool {
        guard layer.cover != nil else{return true}
        let safe=basePreview.map{ShelfEditRenderer.canRepairSource($0,layer:layer,layers:layers)} ?? false
        if !safe {status="This background cannot be repaired reliably. Your original image is unchanged."}
        return safe
    }
    private func canModifySelection()->Bool {
        for layer in layers where selection.contains(layer.id) {
            if !canModifySource(layer){return false}
        }
        return true
    }
    private func checkpoint(){lastLiveEdit=nil;history.append(State(image:current,layers:layers,selection:selection,primary:selectedLayer));if history.count>20{history.removeFirst()};future.removeAll()}
    private func apply(_ image:CIImage, transform:(ShelfEditRect)->ShelfEditRect?) {
        guard finishInline(),!busy,!image.extent.isEmpty,image.extent.width.isFinite,image.extent.height.isFinite else{return}
        guard !layers.contains(where:{$0.kind == .image || (ShelfEditRenderer.isBackground($0) && $0.color != $0.coverColor)}) else {status="Rotate, flip or crop before extracting image layers, or export a flattened copy first.";return}
        checkpoint();current=image;detected=[];selectedLayer=nil
        layers=layers.compactMap{ old in
            if ShelfEditRenderer.isBackground(old){return nil}
            var l=old
            let next=transform(old.rect), cover=old.cover.flatMap(transform)
            guard next != nil || cover != nil else{return nil}
            if let next {l.rect=next}else if let cover {l.rect=cover;l.text=""}
            l.cover=cover; if old.preservesOriginalTextPixels {l.originalTextStyle=ShelfOriginalTextStyle(l)} else {l.originalTextStyle=nil};return l
        };refresh(baseChanged:true)
    }
    func rotate(_ clockwise:Bool){apply(current.transformed(by:CGAffineTransform(rotationAngle:clockwise ? -.pi/2:.pi/2))){$0.rotated(clockwise:clockwise)}}
    func flip(){apply(current.transformed(by:CGAffineTransform(scaleX:-1,y:1))){$0.flipped()}}
    func cropRegion(_ box:ShelfEditRect){
        guard box.isValid else{return}
        let r=current.extent
        let area=CGRect(x:r.minX+CGFloat(box.x)*r.width,y:r.maxY-CGFloat(box.y+box.height)*r.height,width:CGFloat(box.width)*r.width,height:CGFloat(box.height)*r.height).integral.intersection(r)
        guard area.width>=2,area.height>=2 else{return}
        let exact=ShelfEditRect(x:Double((area.minX-r.minX)/r.width),y:Double((r.maxY-area.maxY)/r.height),width:Double(area.width/r.width),height:Double(area.height/r.height))
        apply(current.cropped(to:area)){$0.cropped(to:exact)}
    }
    func crop(){let r=current.extent,f=CGFloat(cropPercent/100), cropped=r.insetBy(dx:r.width*(1-f)/2,dy:r.height*(1-f)/2).integral.intersection(r);let box=ShelfEditRect(x:Double((cropped.minX-r.minX)/r.width),y:Double((r.maxY-cropped.maxY)/r.height),width:Double(cropped.width/r.width),height:Double(cropped.height/r.height));apply(current.cropped(to:cropped)){$0.cropped(to:box)}}
    func addLayer(_ kind:ShelfEditorLayer.Kind){guard finishInline() else{return};guard !busy,layers.count<120 else{return};textSelectionMode=false;if kind == .image {status="Use the Extract region tool or Detect Objects to create an image layer.";return};checkpoint();var l=ShelfEditorLayer();l.kind=kind;if kind != .text{l.color=kind == .highlight ? "Yellow":"Red"};if kind == .rectangle || kind == .repair {l.color="Black"};layers.append(l);selectedLayer=l.id;refresh();if kind == .text{beginInline(l.id)}}
    func addRegion(_ kind:ShelfEditorLayer.Kind,rect:ShelfEditRect) {
        guard finishInline(),!busy,layers.count<120,rect.isValid else{return};textSelectionMode=false
        if kind == .repair {guard let base=basePreview,ShelfEditRenderer.flatTextBackground(base,box:rect) != nil else{status="Background repair is uncertain; no repair applied.";return}}
        checkpoint();var layer=ShelfEditorLayer();layer.kind=kind;layer.rect=rect;layer.color="Black";layer.effectStrength=0.65
        if kind == .image {
            layer.imageSource=rect;layer.cover=rect;layer.smartRepair=true;layer.layerName="Image region"
            if let base=basePreview {
                layer.coverColor=ShelfEditRenderer.sampledColor(base,at:rect).0
                // Manual extraction copies the complete source crop. Automatic
                // foreground extraction remains the transparent-mask tool.
            }
            status="Image region extracted. Move, resize or remove it; source repair is approximate."
        }
        layers.append(layer);selectedLayer=layer.id;refresh()
    }
    func editLayer(_ incoming:ShelfEditorLayer){
        guard inlineLayer == nil,!busy,let index=layers.firstIndex(where:{$0.id==incoming.id}) else{return}
        let value=layout(incoming,previous:layers[index]);guard value.valid,layers[index] != value else{return}
        if value.cover != nil && !canModifySource(value){return}
        // Surface metadata was validated at detection; immutable source is retained.
        if ShelfEditRenderer.isBackground(value),basePreview == nil {return}
        checkpoint();layers[index]=value;refresh()
    }
    private func layout(_ incoming:ShelfEditorLayer,previous:ShelfEditorLayer)->ShelfEditorLayer {
        var clean=incoming;clean.text=String(clean.text.prefix(4000));clean.color=String(clean.color.prefix(32));clean.coverColor=String(clean.coverColor.prefix(32));clean.rect=clean.rect.bounded()
        if ShelfEditRenderer.isBackground(previous){clean.rect=previous.rect;clean.layerName=previous.layerName;clean.coverColor=previous.coverColor;return clean}
        if clean.kind == .text,clean.font.hasPrefix("PS:"),clean.font==previous.font,clean.bold != previous.bold {
            let face=ShelfEditRenderer.nativeFont(previous.font,bold:previous.bold,size:16)
            let target:CTFontSymbolicTraits=clean.bold ? .boldTrait:[]
            if let updated=CTFontCreateCopyWithSymbolicTraits(face,16,nil,target,.boldTrait) {
                clean.font="PS:"+(CTFontCopyPostScriptName(updated) as String)
                clean.bold=CTFontGetSymbolicTraits(updated).contains(.boldTrait)
            }else{clean.bold=previous.bold}
        }
        guard let base=basePreview else{return clean}
        return ShelfNativeTextLayout.expanded(clean,previous:previous,width:CGFloat(base.width),height:CGFloat(base.height))
    }
    func editLayerLive(_ incoming:ShelfEditorLayer) {
        guard inlineLayer == nil,!busy,let index=layers.firstIndex(where:{$0.id==incoming.id}) else{return}
        let value=layout(incoming,previous:layers[index]);guard value.valid,layers[index] != value else{return}
        if value.cover != nil && resizingLayer != value.id && !canModifySource(value){return}
        let now=ProcessInfo.processInfo.systemUptime
        if resizingLayer != value.id && (lastLiveEdit?.0 != value.id || now-(lastLiveEdit?.1 ?? 0)>0.65) { checkpoint() }
        lastLiveEdit=(value.id,now);layers[index]=value
        schedulePreview()
    }
    func commitLiveLayer(_ value:ShelfEditorLayer){editLayerLive(value);lastLiveEdit=nil;refresh()}
    func moveLayer(_ id:UUID,dx:Double,dy:Double){guard var layer=layers.first(where:{$0.id==id}) else{return};layer.rect=layer.rect.moved(dx:dx,dy:dy);editLayer(layer)}
    func detectComposition(){guard !busy,!closed else{return};guard finishInline() else{return};focusCanvas();detectAfterText=true;detectText(autoEdit:true)}
    private var detectAfterText=false
    func detectObjects(screenshotOnly:Bool=false) {
        guard finishInline() else{return};guard !busy,!closed else {return};textSelectionMode=false
        guard let base=ShelfEditRenderer.base(current,context:context,maxDimension:1800) else {status="Image cannot be analyzed.";return}
        busy=true;detectionInProgress=true;status=screenshotOnly ? "Detecting screenshot regions…":"Detecting editable graphics…";let token=UUID();operation=token
        let sourceLayers=layers
        let canOfferBackground=current.extent.width*current.extent.height<=4_000_000
        Self.worker.async{[weak self] in
            let result:Result<[ShelfEditorLayer],Error>=Result {
                let graphics=ShelfEditRenderer.flatDesignGraphics(base,excluding:sourceLayers)
                let surfaces=canOfferBackground ? ShelfEditRenderer.sceneSurfaces(base):[]
                let flat = (try? ShelfEditRenderer.screenshotLayers(base)) ?? []
                if !screenshotOnly, #available(macOS 14.0,*) {
                    let objects=(try? ShelfEditRenderer.foregroundLayers(base)) ?? []
                    return graphics + flat + objects + surfaces
                }
                return graphics + flat + surfaces
            }
            Task { @MainActor in
                guard let self,!self.closed,self.operation==token else{return};self.busy=false;self.detectionInProgress=false
                switch result {
                case .success(let found):
                    var budget=24*1024*1024-self.layers.reduce(0){$0+($1.cutoutPNG?.count ?? 0)}
                    let existing=self.layers.filter{!ShelfEditRenderer.isCornerGraphic($0)}.compactMap(\.cover)
                    var accepted = existing
                    var protectedGraphics=self.layers.filter{ShelfEditRenderer.isolatedGraphic($0)}
                    let unique=found.filter { candidate in
                        if ShelfEditRenderer.isBackground(candidate){return false}
                        // Avoid extracting text-containing regions twice until hierarchical reconstruction is available.
                        guard !self.layers.contains(where:{other in
                            guard other.kind == .text else{return false}
                            if ShelfEditRenderer.isCornerGraphic(candidate) || ShelfEditRenderer.isSegmentGraphic(candidate){return ShelfEditRenderer.sourceConflict(base,candidate,other)}
                            return Self.overlap(other.rect,candidate.rect)>0.15*other.rect.width*other.rect.height
                        }) else{return false}
                        guard !protectedGraphics.contains(where:{ShelfEditRenderer.sourceConflict(base,$0,candidate)}) else{return false}
                        let duplicate = !ShelfEditRenderer.isCornerGraphic(candidate) && !ShelfEditRenderer.isSegmentGraphic(candidate) && accepted.contains { previous in
                            let r=candidate.rect, w=max(0,min(r.x+r.width,previous.x+previous.width)-max(r.x,previous.x)), h=max(0,min(r.y+r.height,previous.y+previous.height)-max(r.y,previous.y))
                            return w*h > 0.70*min(r.width*r.height,previous.width*previous.height)
                        }
                        if !duplicate { if !ShelfEditRenderer.isCornerGraphic(candidate){accepted.append(candidate.rect)};if ShelfEditRenderer.isolatedGraphic(candidate){protectedGraphics.append(candidate)} }; return !duplicate
                    }.filter { layer in let bytes=layer.cutoutPNG?.count ?? 0; guard bytes<=budget else{return false};budget-=bytes;return true }
                    var available=Array(unique.prefix(max(0,120-self.layers.count)))
                    let surfaces=found.filter{candidate in ShelfEditRenderer.isBackground(candidate) && !self.layers.contains(where:{ShelfEditRenderer.isBackground($0) && ShelfEditRenderer.surfaceMatches($0,candidate)})}
                    available.insert(contentsOf:surfaces.prefix(max(0,120-self.layers.count-available.count)),at:0)
                    guard !available.isEmpty else {self.status=self.layers.isEmpty ? "No reliably editable elements found." : "Ready to edit. Double-click text or drag a detected element.";return}
                    self.checkpoint();self.layers.insert(contentsOf:available,at:0);if self.selectedLayer == nil {self.selectedLayer=available.first?.id}
                    self.status="Ready to edit. \(available.count) additional graphics found. Double-click text or drag an object.";self.refresh()
                case .failure(let error):self.status="Object detection failed: \(error.localizedDescription)"
                }
            }
        }
    }
    func traceSelectedControl(){
        guard finishInline(),!busy,let id=selectedLayer,let region=layers.first(where:{$0.id==id}),region.kind == .image,region.visible,region.cover != nil,region.rect==region.imageSource else{status="Select an original, unmoved image region to trace.";return}
        let box=region.rect
        let overlap=layers.contains{other in
            guard other.id != id,let cover=other.cover else{return false}
            let w=max(0,min(box.x+box.width,cover.x+cover.width)-max(box.x,cover.x)),h=max(0,min(box.y+box.height,cover.y+cover.height)-max(box.y,cover.y))
            return w*h>0.05*min(box.width*box.height,cover.width*cover.height)
        }
        guard !overlap else{status="Trace before editing overlapping text or other regions. Restore those layers first.";return}
        let image=current,token=UUID();operation=token;busy=true;status="Tracing native shape and separating contents…"
        Self.worker.async{[weak self] in
            let result=Result{try ShelfEditRenderer.traceControl(image,region:region)}
            Task{@MainActor in
                guard let self,!self.closed,self.operation==token else{return};self.busy=false
                switch result{
                case .success(let traced):
                    guard let i=self.layers.firstIndex(where:{$0.id==id}),self.layers.count-1+traced.count<=120,traced.allSatisfy(\.valid),self.layers.filter({$0.id != id}).reduce(0,{$0+($1.cutoutPNG?.count ?? 0)})+traced.reduce(0,{$0+($1.cutoutPNG?.count ?? 0)})<=24*1024*1024 else{self.status="Layer storage limit reached.";return}
                    self.checkpoint();self.layers.replaceSubrange(i...i,with:traced);self.selectedLayer=traced.first?.id;self.textSelectionMode=false;self.refresh();self.status="Editable shape and separate contents created. Undo restores the original raster layer."
                case .failure(let error):self.status=error.localizedDescription
                }
            }
        }
    }
    func reorder(_ delta:Int){guard finishInline(),!busy,let selectedLayer,let i=layers.firstIndex(where:{$0.id==selectedLayer}),layers.indices.contains(i+delta) else{return};checkpoint();layers.swapAt(i,i+delta);refresh()}
    func deleteLayer(){guard finishInline(),!busy,let selectedLayer else{return};if selection != Set([selectedLayer]){select(selectedLayer)};removeSelection()}
    func eraseSelectedSource(){
        guard finishInline(),!busy,let id=selectedLayer,var layer=layers.first(where:{$0.id==id}),layer.cover != nil else{return}
        layer.visible=false;editLayer(layer);status="Original region removed from the composition. Toggle visibility or Undo to restore."
    }
    func undo(){guard finishInline() else{return};guard !busy,let state=history.popLast() else{return};lastLiveEdit=nil;let changed=current !== state.image;future.append(State(image:current,layers:layers,selection:selection,primary:selectedLayer));current=state.image;layers=state.layers;selectedLayer=state.primary;selection=state.selection;detected=[];refresh(baseChanged:changed)}
    func redo(){guard finishInline() else{return};guard !busy,let state=future.popLast() else{return};lastLiveEdit=nil;let changed=current !== state.image;history.append(State(image:current,layers:layers,selection:selection,primary:selectedLayer));current=state.image;layers=state.layers;selectedLayer=state.primary;selection=state.selection;detected=[];refresh(baseChanged:changed)}
    func reset(){guard finishInline() else{return};guard !busy else{return};checkpoint();current=original;layers=originalLayers;selectedLayer=nil;detected=[];refresh(baseChanged:true)}
    func detectText(autoEdit:Bool=false){
        guard finishInline() else{return};guard !busy else{return};textSelectionMode=true;busy=true;detectionInProgress=true;status="Recognizing text locally…";detected=[];let token=UUID();operation=token;let image=current
        Self.worker.async { [weak self] in
            let result:Result<[ShelfDetectedText],Error>=Result {
                guard let cg=ShelfEditRenderer.base(image,context:CIContext(options:[.cacheIntermediates:false]),maxDimension:3000) else{throw CocoaError(.fileReadCorruptFile)}
                let request=VNRecognizeTextRequest();request.recognitionLevel = .accurate;request.usesLanguageCorrection=false;request.minimumTextHeight=0.005
                try VNImageRequestHandler(cgImage:cg,orientation:.up,options:[:]).perform([request])
                let observations=(request.results ?? []).prefix(120)
                guard !observations.isEmpty else{return []}
                let catalog=ShelfEditRenderer.installedFontCatalog()
                let rows:[ShelfEditRenderer.TypographyObservation]=observations.compactMap{ observation in
                    guard let recognized=observation.topCandidates(1).first?.string,!recognized.isEmpty else{return nil}
                    let b=observation.boundingBox, r=ShelfEditRect(x:Double(b.minX),y:Double(1-b.maxY),width:Double(b.width),height:Double(b.height)).bounded()
                    let colors=ShelfEditRenderer.sampledColor(cg,at:r)
                    if ShelfEditRenderer.embeddedGraphicText(cg,box:r,background:colors.0){return nil}
                    let ink=ShelfEditRenderer.sampledInk(cg,r,background:colors.0)
                    let text=(recognized.trimmingCharacters(in:.whitespacesAndNewlines)=="66" && ShelfEditRenderer.isOpeningQuote(cg,box:r,background:colors.0,ink:ink)) ? "“":recognized
                    let ratio=r.width*Double(cg.width)/max(1,r.height*Double(cg.height))
                    let candidates = text.count < 2 ? [ShelfEditRenderer.FontCandidate(family:"System",bold:false,loss:1)] : ShelfEditRenderer.fontCandidates(String(text.prefix(4000)),ratio:ratio,image:cg,box:r,ink:ink,background:colors.0,catalog:catalog)
                    return ShelfEditRenderer.TypographyObservation(text:String(text.prefix(4000)),rect:r,background:colors.0,foreground:ink,candidates:candidates)
                }
                return ShelfEditRenderer.sharedTypography(rows,image:cg)
            }
            Task { @MainActor in guard let self,!self.closed,self.operation==token else{return};self.busy=false;self.detectionInProgress=false
                switch result {case .success(let lines):self.detected=lines;self.textSelectionMode = !autoEdit;self.status=lines.isEmpty ? "No readable text found.":"Select a detected line to edit.";if autoEdit && !lines.isEmpty {self.makeAllTextEditable()}else if self.detectAfterText{self.detectAfterText=false;self.detectObjects(screenshotOnly:false)};case .failure(let error):self.detectAfterText=false;self.status=error.localizedDescription}
            }
        }
    }
    // Build the same non-destructive text layer for single and batch conversion.
    nonisolated private static func editableText(_ item:ShelfDetectedText,base:CGImage,fit:Bool,repair:Bool)->ShelfEditorLayer {
        if item.text=="“",let graphic=ShelfEditRenderer.quotationLayer(base,box:item.rect,background:item.background,ink:item.foreground){return graphic}
        let box=ShelfEditRenderer.measuredInkBox(base,item.rect,foreground:item.foreground,background:item.background)
        let padding=min(3,max(1,ceil(box.height*Double(base.height)*0.045)))
        let cover=item.rect.expanded(dx:padding/Double(base.width),dy:padding/Double(base.height))
        let metrics=ShelfEditRenderer.textMetrics(item.text,family:item.suggestedFont,bold:item.suggestedBold,box:box,image:base)
        var l=ShelfEditorLayer();l.text=item.text;l.rect=box;l.fontSize=metrics.0;l.tracking=metrics.1;l.bold=item.suggestedBold;l.font=item.suggestedFont;l.color=item.foreground;l.cover=cover;l.coverColor=item.background;l.fitText=false;l.smartRepair=repair;l.originalTextStyle=ShelfOriginalTextStyle(l)
        return l
    }
    nonisolated private static func matchingText(_ candidate:ShelfEditorLayer,in layers:[ShelfEditorLayer])->UUID? {
        let box=candidate.rect
        return layers.first(where:{layer in
            if candidate.kind == .image,layer.kind == .image,layer.layerName==candidate.layerName,let original=layer.imageSource,let source=candidate.imageSource {
                return ShelfEditRenderer.sourceOverlap(original,source)>0.8*max(original.width*original.height,source.width*source.height)
            }
            guard layer.kind == .text,let original=layer.originalTextStyle?.rect else{return false}
            let dx=max(0,min(original.x+original.width,box.x+box.width)-max(original.x,box.x)),dy=max(0,min(original.y+original.height,box.y+box.height)-max(original.y,box.y))
            return dx*dy > 0.80*max(original.width*original.height,box.width*box.height)
        })?.id
    }
    func replaceText(_ item:ShelfDetectedText){
        guard finishInline(),!busy,!closed,let base=basePreview else{return};textSelectionMode=true
        let l=Self.editableText(item,base:base,fit:ShelfImageEditorPreferences.fit(),repair:ShelfImageEditorPreferences.repair())
        if let existing=Self.matchingText(l,in:layers) {selectedLayer=existing;detected.removeAll{$0.id==item.id};status="Existing editable layer selected.";beginInline(existing);return}
        guard layers.count<120,l.valid else{status="Layer limit reached or invalid text region.";return}
        checkpoint();layers.append(l);selectedLayer=l.id;detected.removeAll{$0.id==item.id};status="Original lettering preserved until edited. Replacement font is a local visual match.";beginInline(l.id)
    }
    func makeAllTextEditable(){
        guard !busy,!closed,!detected.isEmpty,let base=basePreview else{detectAfterText=false;return}
        guard layers.count<120 else{detectAfterText=false;status="Layer limit reached (120).";return}
        busy=true;detectionInProgress=true;textSelectionMode=true;status="Preparing editable text layers…"
        let token=UUID();operation=token
        let items=detected,existing=layers,fit=ShelfImageEditorPreferences.fit(),repair=ShelfImageEditorPreferences.repair()
        Self.worker.async{[weak self] in
            var additions:[ShelfEditorLayer]=[],handled=Set<UUID>()
            for item in items {
                let l=autoreleasepool { Self.editableText(item,base:base,fit:fit,repair:repair) }
                if Self.matchingText(l,in:existing+additions) != nil {handled.insert(item.id);continue}
                guard existing.count+additions.count<120,l.valid else{continue}
                additions.append(l);handled.insert(item.id)
            }
            let result=additions,consumed=handled
            Task { @MainActor in
                guard let self,!self.closed,self.operation==token else{return};self.busy=false;self.detectionInProgress=false;self.textSelectionMode=false
                if !result.isEmpty {self.checkpoint();self.layers.append(contentsOf:result);self.selectedLayer=result.first?.id;self.refresh()}
                self.detected.removeAll{consumed.contains($0.id)}
                self.status="Created \(result.count) editable text layer(s). \(self.detected.count) remaining. Original pixels stay unchanged until edited.";if self.detectAfterText{self.detectAfterText=false;self.detectObjects(screenshotOnly:false)}
            }
        }
    }
    func duplicateSelectedLayer(){
        guard finishInline(),!busy,!closed,layers.count<120,let id=selectedLayer,var copy=layers.first(where:{$0.id==id}) else{return}
        let bytes=layers.reduce(0){$0+($1.cutoutPNG?.count ?? 0)}+(copy.cutoutPNG?.count ?? 0)
        guard bytes<=24*1024*1024 else{status="Layer image memory limit reached.";return}
        // A duplicate is an overlay; it must never repair or erase the original source.
        // Effects that depend on source repair cannot safely be duplicated this way.
        guard copy.kind != .repair,!ShelfEditRenderer.isBackground(copy) else{status="Create a new repair region instead.";return}
        copy.id=UUID();copy.cover=nil;copy.originalTextStyle=nil
        copy.layerName=String(((copy.layerName ?? copy.kind.rawValue)+" copy").prefix(100))
        let x=copy.rect.x+copy.rect.width+0.025<=1 ? 0.025 : -0.025
        let y=copy.rect.y+copy.rect.height+0.025<=1 ? 0.025 : -0.025
        copy.rect=copy.rect.moved(dx:x,dy:y)
        guard copy.valid else{return}
        checkpoint();layers.append(copy);selectedLayer=copy.id;textSelectionMode=copy.kind == .text;status="Layer duplicated without changing its original source.";refresh()
    }
    func saveCopy(){save(project:false)}
    func saveProject(){save(project:true)}
    private func save(project:Bool){
        guard finishInline() else{return};guard !busy,let window else{return};let panel=NSSavePanel();panel.allowedContentTypes=[project ? (UTType(filenameExtension:"dropshelfimage") ?? .data):.png];panel.allowsOtherFileTypes=project;panel.nameFieldStringValue=source.deletingPathExtension().lastPathComponent+(project ? "-Project.dropshelfimage":"-Edited.png")
        panel.beginSheetModal(for:window){[weak self] response in guard response == .OK,let url=panel.url,let self else{return};let target=project && url.pathExtension.lowercased() != "dropshelfimage" ? url.appendingPathExtension("dropshelfimage"):url;self.write(target,project:project)}
    }
    private func write(_ url:URL,project:Bool){
        guard !busy,!FileManager.default.fileExists(atPath:url.path),url.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL else{ShelfDataLocation.alert("Choose a new filename","Existing files are protected.");return}
        busy=true;status=project ? "Saving editable project…":"Rendering full-resolution image…";let image=current, layers=layers, name=source.lastPathComponent, token=UUID();operation=token
        Self.worker.async{[weak self] in
            let result:Result<Void,Error>=Result {
                guard let base=ShelfEditRenderer.base(image,context:CIContext(options:[.cacheIntermediates:false])) else{throw CocoaError(.fileWriteUnknown)}
                guard let cg=project ? base:ShelfEditRenderer.composite(base,layers:layers),let png=ShelfEditRenderer.png(cg) else{throw CocoaError(.fileWriteUnknown)}
                if project {
                    let p=ShelfImageEditProject(sourceName:name,basePNG:png,layers:layers);guard p.valid else{throw CocoaError(.fileWriteOutOfSpace)}
                    let encoder=PropertyListEncoder();encoder.outputFormat = .binary;let data=try encoder.encode(p);guard data.count<=ShelfImageEditProject.maxFileBytes+1_000_000 else{throw CocoaError(.fileWriteOutOfSpace)}
                    try data.write(to:url,options:[.withoutOverwriting])
                }else{try png.write(to:url,options:[.withoutOverwriting])}
            }
            Task { @MainActor in guard let self,!self.closed,self.operation==token else{return};self.busy=false
                switch result{case .success:self.status=project ? "Editable project saved.":"Image exported.";self.completion(url);if !project {NotchIsland.shared.notifyWorkflow("Image exported",detail:url.lastPathComponent)};case .failure(let error):self.status=error.localizedDescription;ShelfDataLocation.alert("Save failed", "\(error.localizedDescription) Full-resolution rendering supports up to 40 megapixels; projects are limited to 64 MB.")}
            }
        }
    }
}

// Canvas-first workspace. The original project model and full-resolution export remain shared.
@MainActor private struct ShelfImageComparison:View {
    let before:NSImage
    let after:NSImage
    @Environment(\.dismiss) private var dismiss
    @State private var fraction:Double=0.5
    var body:some View {
        VStack(spacing:14){
            HStack{Text("Before & After").font(.title2.weight(.semibold));Spacer();Button("Done"){dismiss()}.keyboardShortcut(.defaultAction)}
            GeometryReader{geo in
                if abs(before.size.width/max(1,before.size.height)-after.size.width/max(1,after.size.height))>0.01 {
                    HStack(spacing:12){
                        VStack{Text("Before").font(.caption.weight(.medium));Image(nsImage:before).resizable().scaledToFit()}
                        VStack{Text("After").font(.caption.weight(.medium));Image(nsImage:after).resizable().scaledToFit()}
                    }.frame(width:geo.size.width,height:geo.size.height)
                } else {
                ZStack(alignment:.leading){
                    Image(nsImage:after).resizable().scaledToFit().frame(width:geo.size.width,height:geo.size.height)
                    Image(nsImage:before).resizable().scaledToFit().frame(width:geo.size.width,height:geo.size.height)
                        .mask(alignment:.leading){Rectangle().frame(width:geo.size.width*CGFloat(fraction))}
                    Rectangle().fill(Color.white).frame(width:2,height:geo.size.height).position(x:geo.size.width*CGFloat(fraction),y:geo.size.height/2)
                    Image(systemName:"arrow.left.and.right").font(.system(size:14,weight:.semibold)).padding(10).background(.regularMaterial,in:Circle()).position(x:geo.size.width*CGFloat(fraction),y:geo.size.height/2)
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged{value in fraction=min(1,max(0,Double(value.location.x/max(1,geo.size.width))))})
                }
            }.frame(minHeight:280).background(Color.secondary.opacity(0.10),in:RoundedRectangle(cornerRadius:12)).clipShape(RoundedRectangle(cornerRadius:12))
            if abs(before.size.width/max(1,before.size.height)-after.size.width/max(1,after.size.height))<=0.01 {
                HStack{Text("Before");Slider(value:$fraction,in:0...1);Text("After")}.font(.caption)
            }
            Text("Drag the divider to compare. Text style matching and background repair are approximate.").font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(width:560,height:460)
    }
}

private enum ShelfWorkspaceStyle {
    static let accent = Color(red:0.46,green:0.25,blue:0.91)
    static let accentTop = Color(red:0.62,green:0.38,blue:0.99)
    static func window(_ scheme:ColorScheme)->Color {scheme == .dark ? Color(red:0.15,green:0.15,blue:0.18) : Color(red:0.95,green:0.95,blue:0.97)}
    static func surface(_ scheme:ColorScheme)->Color {scheme == .dark ? Color(red:0.19,green:0.19,blue:0.22) : Color(red:0.975,green:0.975,blue:0.988)}
    static func canvas(_ scheme:ColorScheme)->Color {scheme == .dark ? Color(red:0.115,green:0.115,blue:0.14) : Color(red:0.86,green:0.87,blue:0.91)}
    static func border(_ scheme:ColorScheme)->Color {Color.primary.opacity(scheme == .dark ? 0.13:0.09)}
}
private struct ShelfWorkspaceButton:ButtonStyle {
    var prominent=false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {
        configuration.label
            .font(.system(size:13,weight:.medium))
            .foregroundStyle(prominent ? Color.white:Color.primary)
            .padding(.horizontal,ShelfPopupMetrics.horizontalPadding).padding(.vertical,4).frame(minHeight:ShelfPopupMetrics.buttonHeight)
            .background {
                if prominent {RoundedRectangle(cornerRadius:11).fill(LinearGradient(colors:[ShelfWorkspaceStyle.accentTop,ShelfWorkspaceStyle.accent],startPoint:.top,endPoint:.bottom))}
                else {RoundedRectangle(cornerRadius:11).fill(ShelfWorkspaceStyle.surface(scheme))}
            }
            .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(ShelfWorkspaceStyle.border(scheme),lineWidth:1))
            .opacity(enabled ? (configuration.isPressed ? 0.75:1):0.38)
            .shadow(color:prominent && enabled ? ShelfWorkspaceStyle.accent.opacity(0.20):.clear,radius:3,y:2)
            .contentShape(RoundedRectangle(cornerRadius:11))
    }
}
@MainActor private struct ShelfWorkspaceZoom:View {
    @ObservedObject var editor:ShelfBasicImageEditor
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        HStack(spacing:0){
            Button{editor.canvasZoom=max(0.25,editor.canvasZoom/1.25)}label:{Image(systemName:"minus").frame(width:30,height:32)}.buttonStyle(.plain).help("Zoom out")
            Divider().frame(height:18)
            Menu("\(Int(editor.canvasZoom*100))%"){
                Button("Fit to window"){editor.canvasZoom=1}
                ForEach([0.5,1.0,1.5,2.0,3.0,4.0],id:\.self){zoom in Button("\(Int(zoom*100))% of fit"){editor.canvasZoom=zoom}}
            }.menuStyle(.borderlessButton).fixedSize().padding(.horizontal,7).help("Zoom relative to fit")
            Divider().frame(height:18)
            Button{editor.canvasZoom=min(4,editor.canvasZoom*1.25)}label:{Image(systemName:"plus").frame(width:30,height:32)}.buttonStyle(.plain).help("Zoom in")
        }.font(.system(size:12,weight:.medium)).monospacedDigit()
            .background(ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:10))
            .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(ShelfWorkspaceStyle.border(scheme),lineWidth:1))
    }
}
@MainActor private struct ShelfBasicImageEditorView:View {
    @ObservedObject var editor:ShelfBasicImageEditor
    @Environment(\.colorScheme) private var scheme
    @AppStorage("DropShelf.SmartImageEditor.WorkspaceAppearance") private var appearance="Light"
    @State private var advancedProperties=false
    @State private var showSidebar=true
    @State private var showProperties=true
    @State private var showComparison=false
    @State private var layerCategory="All"
    @State private var layerSearch=""
    var body:some View {
        VStack(spacing:0){
            toolbar
            Divider()
            HStack(spacing:8){
                ShelfImageCanvas(editor:editor)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                if showSidebar { sidebar.frame(width:280) }
            }.padding(.horizontal,10).padding(.vertical,6)
            Divider()
            statusBar
        }.background(ShelfWorkspaceStyle.window(scheme))
            .tint(ShelfWorkspaceStyle.accent)
            .onAppear{editor.setWorkspaceAppearance(appearance)}
            .onChange(of:appearance){editor.setWorkspaceAppearance($0)}
            .sheet(isPresented:$showComparison){ShelfImageComparison(before:editor.originalPreview,after:editor.preview)}
    }
    private var toolbar:some View {
        HStack(spacing:9){
            Button {editor.detectComposition()} label:{Label("Smart Edit",systemImage:"wand.and.stars")}
                .buttonStyle(ShelfWorkspaceButton(prominent:true)).help("Automatically detect editable text and graphics")
            addMenu
            HStack(spacing:0){
                Button{editor.undo();editor.focusCanvas()}label:{Label("Undo",systemImage:"arrow.uturn.backward").padding(.horizontal,10).frame(height:36)}
                    .buttonStyle(.plain).disabled(!editor.canUndo).help("Undo (⌘Z)")
                Divider().frame(height:20)
                Button{editor.redo();editor.focusCanvas()}label:{Label("Redo",systemImage:"arrow.uturn.forward").padding(.horizontal,10).frame(height:36)}
                    .buttonStyle(.plain).disabled(!editor.canRedo).help("Redo (⇧⌘Z)")
            }.font(.system(size:12,weight:.medium))
                .background(ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:11))
                .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(ShelfWorkspaceStyle.border(scheme),lineWidth:1))
            Spacer(minLength:6)
            ShelfWorkspaceZoom(editor:editor)
            Button{showComparison=true}label:{Image(systemName:"rectangle.split.2x1")}.buttonStyle(ShelfWorkspaceButton()).disabled(!editor.previewIsCurrent || editor.inlineLayer != nil).help("Compare original and edited image")
            Button{editor.saveProject()}label:{Label("Save",systemImage:"square.and.arrow.down")}.buttonStyle(ShelfWorkspaceButton()).help("Save an editable project (⌘S)")
            Button{editor.saveCopy()}label:{Label("Export",systemImage:"square.and.arrow.up")}.buttonStyle(ShelfWorkspaceButton(prominent:true)).help("Export full-resolution PNG")
            moreMenu
        }.padding(.horizontal,14).padding(.vertical,10).disabled(editor.busy)
    }
    private var addMenu:some View {
        Menu {
            Button{editor.addLayer(.text)}label:{Label("Text",systemImage:"textformat")}
            ForEach([ShelfEditorLayer.Kind.rectangle,.roundedRectangle,.ellipse,.outline,.arrow,.highlight],id:\.self){kind in Button(kind.rawValue){editor.addLayer(kind)}}
        } label:{Label("Add",systemImage:"plus.square").font(.system(size:13,weight:.medium))}
            .menuStyle(.borderlessButton).fixedSize().padding(.horizontal,10).frame(height:36)
            .background(ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:11))
            .overlay(RoundedRectangle(cornerRadius:11).strokeBorder(ShelfWorkspaceStyle.border(scheme),lineWidth:1))
    }
    private var moreMenu:some View {
        Menu {
            Button(showSidebar ? "Hide Layers":"Show Layers"){showSidebar.toggle()}
            Menu("Appearance"){
                Picker("Appearance",selection:$appearance){Text("Light").tag("Light");Text("Dark").tag("Dark");Text("System").tag("System")}
            }
            Divider()
            Button("Detect Text Only"){editor.detectText(autoEdit:true)}
            Button("Detect Graphics Only"){editor.detectObjects()}
            Button("Detect Screenshot Regions"){editor.detectObjects(screenshotOnly:true)}
            Divider()
            Button("Open Project…"){editor.openProject()}
            Button("Rotate Image Left"){editor.rotate(false)}
            Button("Rotate Image Right"){editor.rotate(true)}
            Button("Flip Image"){editor.flip()}
            Divider()
            Button("Reset Image",role:.destructive){editor.reset()}
        } label:{Image(systemName:"ellipsis.circle")}.menuStyle(.borderlessButton).fixedSize().help("Workspace and additional actions")
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:0){
            HStack{
                Text("Layers").font(.system(size:17,weight:.semibold))
                Spacer()
                Menu {
                    Button("Bring to Front"){editor.arrangeSelection(front:true)}.disabled(editor.selection.isEmpty)
                    Button("Send to Back"){editor.arrangeSelection(front:false)}.disabled(editor.selection.isEmpty)
                    Button("Advanced Properties"){advancedProperties=true;showProperties=true}.disabled(editor.selection.isEmpty)
                    Button("Hide Sidebar"){showSidebar=false}
                } label:{Image(systemName:"ellipsis")}.menuStyle(.borderlessButton).fixedSize()
                Button{showSidebar=false}label:{Image(systemName:"chevron.right.2").font(.system(size:11,weight:.semibold)).frame(width:28,height:28)}
                    .buttonStyle(.plain).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:9)).help("Hide layers")
            }.padding(12)
            Divider()
            HStack(spacing:4){
                ForEach(["All","Text","Border","Background","Other"],id:\.self){category in
                    Button{layerCategory=category}label:{
                        Text(category).font(.system(size:10,weight:.medium)).padding(.horizontal,6).padding(.vertical,6)
                            .background(layerCategory==category ? ShelfWorkspaceStyle.accent.opacity(0.16):Color.clear,in:RoundedRectangle(cornerRadius:6))
                    }.buttonStyle(.plain).help(category=="Background" ? "Background color":category+" layers")
                }
            }.padding(.horizontal,7).padding(.vertical,6)
            Divider()
            TextField("Find layers",text:$layerSearch).textFieldStyle(.roundedBorder).padding(.horizontal,9).padding(.vertical,5)
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:2){
                    ForEach(editor.layers.reversed().filter{matchesLayerFilter($0)}){layer in layerRow(layer).id(layer.id)}
                    if layerCategory != "All" && !editor.layers.contains(where:{ShelfEditRenderer.category($0)==layerCategory}) {Text("No detected \(layerCategory.lowercased()) layers.").font(.caption).foregroundStyle(.secondary).padding(10)}
                    if editor.layers.isEmpty {
                        VStack(alignment:.leading,spacing:6){
                            Text("Ready when you are").font(.subheadline.weight(.medium))
                            Text("Click Smart Edit to make supported elements selectable.").font(.caption).foregroundStyle(.secondary)
                        }.padding(10)
                    }
                    Divider().padding(.vertical,4)
                    HStack(spacing:9){
                        Image(systemName:"lock.shield").foregroundStyle(.secondary).frame(width:18)
                        Image(systemName:"photo").frame(width:27,height:27).background(Color.primary.opacity(0.06),in:RoundedRectangle(cornerRadius:6))
                        VStack(alignment:.leading,spacing:2){Text("Original").font(.system(size:12,weight:.medium));Text("Protected source").font(.caption2).foregroundStyle(.secondary)}
                        Spacer();Image(systemName:"lock.fill").font(.caption).foregroundStyle(.secondary)
                    }.padding(8).help("Protected source image; never overwritten")
                    if !editor.detected.isEmpty {
                        Divider()
                        Text("Remaining detected text").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Button("Make editable"){editor.makeAllTextEditable()}.disabled(editor.layers.count>=120)
                        ForEach(editor.detected){item in Button{editor.replaceText(item)}label:{Text(item.text).lineLimit(2)}.buttonStyle(.plain)}
                    }
                }.padding(7)
            }.frame(minHeight:84,maxHeight:.infinity)
                .clipped()
                .onChange(of:editor.selectedLayer){id in if let id {if let layer=editor.primaryLayer,layerCategory != "All",ShelfEditRenderer.category(layer) != layerCategory{layerCategory="All"};if let layer=editor.primaryLayer,matchesLayerFilter(layer){proxy.scrollTo(id,anchor:.center)}}}
            }
            HStack(spacing:8){
                addMenu
                Spacer(minLength:0)
                Button{editor.duplicateSelection()}label:{Image(systemName:"plus.square.on.square")}.buttonStyle(ShelfWorkspaceButton()).help("Duplicate (⌘D)").disabled(editor.selection.isEmpty || editor.layers.count>=120)
                Button{editor.removeSelection()}label:{Image(systemName:"trash")}.buttonStyle(ShelfWorkspaceButton()).help("Remove selected elements").disabled(editor.selection.isEmpty)
            }.padding(.horizontal,10).padding(.vertical,8)
                .background(ShelfWorkspaceStyle.surface(scheme))
            Divider()
            if let layer=editor.primaryLayer {
                Button{showProperties.toggle()}label:{HStack{Image(systemName:layer.kind == .text ? "textformat":"slider.horizontal.3");Text(layer.kind == .text ? "Text":(layer.layerName ?? layer.kind.rawValue)).fontWeight(.semibold);Spacer();Image(systemName:showProperties ? "chevron.down":"chevron.right").font(.caption)}}.buttonStyle(.plain).padding(12)
                if showProperties {
                    ScrollView {
                        VStack(alignment:.leading,spacing:10){
                            if layer.kind == .text && editor.inlineLayer == nil {
                                Button{editor.beginInline(layer.id)}label:{Label("Edit Text",systemImage:"pencil").frame(maxWidth:.infinity)}.buttonStyle(ShelfWorkspaceButton(prominent:true))
                            }
                            ShelfQuickFormatBar(editor:editor,layer:layer,inInspector:true).id(layer.id).disabled(editor.inlineLayer != nil)
                            if !ShelfEditRenderer.isBackground(layer){Button{advancedProperties.toggle()}label:{Label(advancedProperties ? "Hide advanced properties":"Advanced properties",systemImage:"slider.horizontal.3").font(.caption)}.buttonStyle(.borderless)}
                            if advancedProperties && !ShelfEditRenderer.isBackground(layer) {
                                ShelfLayerInspector(layer:Binding(get:{editor.layers.first(where:{$0.id==layer.id}) ?? layer},set:{editor.editLayerLive($0)}),remove:editor.deleteLayer,eraseSource:editor.eraseSelectedSource,trace:editor.traceSelectedControl).id(layer.id)
                            }
                        }.padding(.horizontal,11).padding(.bottom,10)
                    }.frame(maxHeight:advancedProperties ? 260:210)
                }
            } else {
                VStack(alignment:.leading,spacing:6){Text("Properties").font(.headline);Text("Select an element to edit its appearance.").font(.caption).foregroundStyle(.secondary)}.padding(12).frame(maxWidth:.infinity,alignment:.leading)
            }
        }.background(ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:15))
            .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(ShelfWorkspaceStyle.border(scheme),lineWidth:1))
            .disabled(editor.busy)
    }
    private func matchesLayerFilter(_ layer:ShelfEditorLayer)->Bool {
        let categoryMatches=layerCategory=="All" || ShelfEditRenderer.category(layer)==layerCategory
        let query=layerSearch.trimmingCharacters(in:.whitespacesAndNewlines)
        let title=(layer.layerName ?? layer.kind.rawValue)+" "+layer.text
        return categoryMatches && (query.isEmpty || title.localizedCaseInsensitiveContains(query))
    }
    private func layerRow(_ layer:ShelfEditorLayer)->some View {
        let selected=editor.selection.contains(layer.id)
        let rawTitle=layer.layerName ?? layer.kind.rawValue
        let title:String = {
            if ShelfEditRenderer.isCornerGraphic(layer),let source=layer.imageSource {return (source.y<0.5 ? "Top":"Bottom") + (source.x<0.5 ? " left":" right") + " corner"}
            if rawTitle=="Graphic · Quotation"{return "Quotation"}
            if rawTitle=="Border · Line"{return "Decorative line"}
            if rawTitle=="Border · Segment"{return "Border / graphic"}
            if ShelfEditRenderer.isBackground(layer){return rawTitle=="Background · Panel" ? "Panel fill":"Background"}
            if layer.kind == .text{return layer.layerName.flatMap{$0=="Text" ? nil:$0} ?? (layer.text.isEmpty ? "Text":String(layer.text.prefix(34)))}
            return rawTitle
        }()
        let preview=layer.kind == .text && !layer.text.hasPrefix(title) ? layer.text:""
        return HStack(spacing:9){
            Button{editor.toggleVisibility(layer.id)}label:{Image(systemName:layer.visible ? "eye":"eye.slash").frame(width:18)}.buttonStyle(.plain).help(layer.visible ? "Hide element":"Show element")
            Button {
                let flags=NSEvent.modifierFlags
                editor.select(layer.id,extend:flags.contains(.shift)||flags.contains(.command))
            } label:{
                HStack(spacing:9){
                    Group {
                        if ShelfEditRenderer.isBackground(layer){RoundedRectangle(cornerRadius:5).fill(Color(cgColor:ShelfEditRenderer.color(layer.color))).overlay(RoundedRectangle(cornerRadius:5).strokeBorder(ShelfWorkspaceStyle.border(scheme)))}
                        else {Image(systemName:rawTitle=="Graphic · Quotation" ? "quote.bubble" : (ShelfEditRenderer.isCornerGraphic(layer) ? "triangle.fill" : (rawTitle=="Border · Line" ? "minus" : (layer.kind == .text ? "textformat" : (layer.kind == .image ? "photo":"square"))))).font(.system(size:15))}
                    }.frame(width:28,height:28).background(Color.primary.opacity(0.065),in:RoundedRectangle(cornerRadius:7))
                    VStack(alignment:.leading,spacing:3){Text(title).font(.system(size:13,weight:.medium)).lineLimit(1);if !preview.isEmpty {Text(preview).font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)}}
                    Spacer(minLength:0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(preview.isEmpty ? title:preview)
            Menu {
                Button("Select"){editor.select(layer.id)}
                if layer.kind == .text {Button("Edit Text"){editor.beginInline(layer.id)}}
                Button("Move Forward"){editor.select(layer.id);editor.reorder(1)}
                Button("Move Backward"){editor.select(layer.id);editor.reorder(-1)}
                Button("Duplicate"){editor.select(layer.id);editor.duplicateSelection()}
                Button("Delete",role:.destructive){editor.select(layer.id);editor.removeSelection()}
            }label:{Image(systemName:"ellipsis").font(.caption)}.menuStyle(.borderlessButton).fixedSize().help("Layer actions")
        }.padding(.horizontal,8).padding(.vertical,5)
            .background(selected ? ShelfWorkspaceStyle.accent.opacity(scheme == .dark ? 0.28:0.15):Color.clear,in:RoundedRectangle(cornerRadius:9))
            .opacity(layer.visible ? 1:0.6)
    }
    private var statusBar:some View {
        HStack(spacing:10){
            Image(systemName:"photo").font(.system(size:14))
            Text(editor.workspaceFileName).font(.system(size:12,weight:.medium)).lineLimit(1).truncationMode(.middle).frame(maxWidth:175,alignment:.leading)
            Text(editor.imageDimensions).monospacedDigit().font(.caption).foregroundStyle(.secondary)
            if editor.busy {ProgressView().controlSize(.small);if editor.detectionInProgress {Button("Cancel",action:editor.cancelDetection).buttonStyle(.borderless)}}
            else {Image(systemName:"lock.shield").foregroundStyle(.secondary)}
            Text(editor.status.isEmpty ? "Original protected":editor.status).lineLimit(1).font(.caption).foregroundStyle(.secondary).help(editor.status)
            Spacer(minLength:4)
            if !showSidebar {Button{showSidebar=true}label:{Image(systemName:"sidebar.right")}.buttonStyle(ShelfWorkspaceButton()).help("Show layers")}
            Button("Fit"){editor.canvasZoom=1}.buttonStyle(ShelfWorkspaceButton()).help("Fit canvas (⌘0)")
            ShelfWorkspaceZoom(editor:editor)
        }.padding(.horizontal,13).padding(.vertical,7)
    }
}

// The toolbar operates on the same model as the inspector and the export
// renderer. No preview-only formatting state or fake controls.
@MainActor private struct ShelfQuickFormatBar:View {
    @ObservedObject var editor:ShelfBasicImageEditor
    let layer:ShelfEditorLayer
    var inInspector=false
    @Environment(\.colorScheme) private var scheme
    private var fontLabel:String {layer.font.hasPrefix("PS:") ? String(layer.font.dropFirst(3)):layer.font}
    private var pixelSize:Int {max(1,Int((layer.fontSize*editor.imageShortSide).rounded()))}
    private func setSize(_ size:Int){editor.updateSelected(layer.id){l in l.fitText=false;l.fontSize=min(0.5,max(0.002,Double(size)/editor.imageShortSide))}}
    @State private var originalInk:String?=nil
    private var displayedColor:String {layer.color == "Original" ? (originalInk ?? layer.coverColor):layer.color}
    private func loadOriginalInk(){
        guard ShelfEditRenderer.isColorGraphic(layer),let data=layer.cutoutPNG,let image=ShelfEditRenderer.cutoutImage(data) else{originalInk=nil;return}
        let scale=min(1,64.0/Double(max(image.width,image.height)))
        let w=max(1,Int(Double(image.width)*scale)),h=max(1,Int(Double(image.height)*scale))
        guard let pixels=ShelfEditRenderer.sample(image,CGRect(x:0,y:0,width:image.width,height:image.height),width:w,height:h) else{originalInk=nil;return}
        var sums=[Double](repeating:0,count:3),weight=0.0
        for i in stride(from:0,to:pixels.count,by:4) where pixels[i+3]>=160 {
            let a=Double(pixels[i+3])/255;weight+=a
            for c in 0..<3{sums[c]+=Double(pixels[i+c])}
        }
        guard weight>0 else{originalInk=nil;return}
        originalInk=String(format:"#%02X%02X%02X",Int(min(255,sums[0]/weight).rounded()),Int(min(255,sums[1]/weight).rounded()),Int(min(255,sums[2]/weight).rounded()))
    }
    private var ink:Binding<Color> {
        Binding(get:{Color(cgColor:ShelfEditRenderer.color(displayedColor))},set:{value in
            guard let rgb=NSColor(value).usingColorSpace(.sRGB) else{return}
            func channel(_ x:CGFloat)->Int {Int((min(1,max(0,x))*255).rounded())}
            let hex=String(format:"#%02X%02X%02X",channel(rgb.redComponent),channel(rgb.greenComponent),channel(rgb.blueComponent))
            guard editor.selectedLayer==layer.id,var value=editor.primaryLayer else{return}
            value.color=hex;editor.editLayerLive(value)
        })
    }
    private var italic:Bool {
        CTFontGetSymbolicTraits(ShelfEditRenderer.nativeFont(layer.font,bold:layer.bold,size:16)).contains(.italicTrait)
    }
    private func toggleBold(){
        if layer.font.hasPrefix("PS:") {
            let font=ShelfEditRenderer.nativeFont(layer.font,bold:layer.bold,size:16)
            let target:CTFontSymbolicTraits=layer.bold ? []:.boldTrait
            guard let changed=CTFontCreateCopyWithSymbolicTraits(font,16,nil,target,.boldTrait) else{return}
            let name="PS:"+(CTFontCopyPostScriptName(changed) as String)
            editor.updateSelected(layer.id){$0.font=String(name.prefix(100));$0.bold=CTFontGetSymbolicTraits(changed).contains(.boldTrait)}
        }else{editor.updateSelected(layer.id){$0.bold.toggle()}}
    }
    private func toggleItalic(){
        let font=ShelfEditRenderer.nativeFont(layer.font,bold:layer.bold,size:16)
        let target:CTFontSymbolicTraits=italic ? []:.italicTrait
        if let changed=CTFontCreateCopyWithSymbolicTraits(font,16,nil,target,.italicTrait){
            let name="PS:"+(CTFontCopyPostScriptName(changed) as String)
            editor.updateSelected(layer.id){$0.font=String(name.prefix(100));$0.bold=CTFontGetSymbolicTraits(changed).contains(.boldTrait)}
        }
    }
    private var fontControl:some View {
        Menu {
                    ForEach(ShelfEditRenderer.fontChoices,id:\.self){font in Button(font){editor.updateSelected(layer.id){$0.font=font}}}
                    Divider()
                    Menu("Installed Fonts"){
                        ForEach(NSFontManager.shared.availableFontFamilies.sorted(),id:\.self){family in
                            Button(family){if let face=NSFontManager.shared.font(withFamily:family,traits:[],weight:5,size:16){editor.updateSelected(layer.id){$0.font=String(("PS:"+face.fontName).prefix(100));$0.bold=false}}}
                        }
                    }
                }label:{Text(fontLabel).lineLimit(1).frame(maxWidth:92)}.menuStyle(.borderlessButton)
    }
    private var sizeControl:some View {
        Menu("\(pixelSize) px"){
                    Button("Smaller"){setSize(max(1,Int(Double(pixelSize)*0.9)))}
                    Button("Larger"){setSize(max(pixelSize+1,Int(Double(pixelSize)*1.1)))}
                    Divider()
                    ForEach([12,14,16,18,24,32,48,64,96,128],id:\.self){size in Button("\(size) px"){setSize(size)}}
                }.menuStyle(.borderlessButton).fixedSize().help("Font size in source-image pixels")
    }
    private var styleControls:some View {
        HStack(spacing:8){
            Button(action:toggleBold){Image(systemName:"bold").padding(5).background(layer.bold ? Color.accentColor.opacity(0.16):Color.clear,in:RoundedRectangle(cornerRadius:5))}.buttonStyle(.plain).help("Bold")
                Button(action:toggleItalic){Image(systemName:"italic").padding(5).background(italic ? Color.accentColor.opacity(0.16):Color.clear,in:RoundedRectangle(cornerRadius:5))}.buttonStyle(.plain).help("Italic, when supported by the selected font")
                ColorPicker("Text color",selection:ink,supportsOpacity:false).labelsHidden().help("Text color")
                Button{editor.editSelectedText()}label:{Image(systemName:"pencil")}.buttonStyle(.borderless).help("Edit text (Return)")
        }
    }
    @ViewBuilder private var objectControls:some View {
        HStack(spacing:8){
                Text(layer.layerName ?? layer.kind.rawValue).lineLimit(1).font(.caption.weight(.medium))
                if (layer.kind != .image && layer.kind != .repair && layer.kind != .blur && layer.kind != .pixelate) || ShelfEditRenderer.isColorGraphic(layer) {ColorPicker("Color",selection:ink,supportsOpacity:false).labelsHidden()}
                if ShelfEditRenderer.isColorGraphic(layer) && layer.color != "Original" {Button("Original"){editor.updateSelected(layer.id){$0.color="Original"}}.buttonStyle(.borderless)}
                if [.image,.roundedRectangle,.ellipse].contains(layer.kind) {
                    Menu("Opacity") {ForEach([0.25,0.5,0.75,1.0],id:\.self){value in Button("\(Int(value*100))%") {editor.updateSelected(layer.id){$0.opacity=value}}}}.menuStyle(.borderlessButton).fixedSize()
                }
                Spacer(minLength:0)
                Button{editor.duplicateSelection()}label:{Image(systemName:"plus.square.on.square")}.buttonStyle(.borderless).help("Duplicate")
                Button{editor.removeSelection()}label:{Image(systemName:"trash")}.buttonStyle(.borderless).help("Delete")

        }
    }
    private var opacityBinding:Binding<Double> {
        Binding(get:{layer.opacity ?? 1},set:{amount in
            guard editor.selectedLayer==layer.id,var value=editor.primaryLayer else{return}
            value.opacity=amount;editor.editLayerLive(value)
        })
    }
    private var inspectorObjectControls:some View {
        VStack(alignment:.leading,spacing:11){
            if (layer.kind != .image && layer.kind != .repair && layer.kind != .blur && layer.kind != .pixelate) || ShelfEditRenderer.isColorGraphic(layer) {
                HStack{Text(ShelfEditRenderer.isBackground(layer) ? "Background color":"Color");Spacer();ColorPicker("Color",selection:ink,supportsOpacity:false).labelsHidden()}
            }
            if [.image,.roundedRectangle,.ellipse].contains(layer.kind) {
                HStack{Text("Opacity");Spacer();Text("\(Int((layer.opacity ?? 1)*100))%").monospacedDigit().foregroundStyle(.secondary)}
                Slider(value:opacityBinding,in:0...1).accessibilityLabel("Opacity")
            }
            if ShelfEditRenderer.isTintedGraphic(layer){Button("Restore original color"){editor.updateSelected(layer.id){$0.color="Original"}}.buttonStyle(.borderless)}
        }.font(.system(size:12)).padding(10).background(Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:9))
    }
    var body:some View {
        Group {
            if layer.kind == .text {
                if inInspector {
                    VStack(alignment:.leading,spacing:10){
                        HStack(spacing:6){
                            fontControl.frame(maxWidth:.infinity).padding(6).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
                            sizeControl.padding(6).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
                        }
                        styleControls.frame(maxWidth:.infinity,alignment:.leading).padding(6).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
                    }
                } else {
                    HStack(spacing:8){fontControl;Divider().frame(height:20);sizeControl;styleControls}
                }
            } else if inInspector {inspectorObjectControls} else {objectControls}
        }.font(.callout).disabled(editor.busy)
            .padding(.horizontal,inInspector ? 0:10).padding(.vertical,inInspector ? 0:8)
            .background(inInspector ? Color.clear:ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(inInspector ? Color.clear:ShelfWorkspaceStyle.border(scheme),lineWidth:1))
            .shadow(color:inInspector ? .clear:.black.opacity(0.17),radius:8,y:4)
            .onAppear{loadOriginalInk()}
            .onChange(of:layer.id){_ in loadOriginalInk()}
    }
}

// Native AppKit text responder. Keep the draft alive through focus changes;
// only Done, Escape, or another explicit canvas action ends the edit.
@MainActor private final class ShelfCanvasTextScroll:NSScrollView {
    private var didFocus=false
    override func viewDidMoveToWindow(){
        super.viewDidMoveToWindow()
        guard window != nil,!didFocus else{return}
        DispatchQueue.main.async { [weak self] in
            guard let self,!self.didFocus,let window=self.window,let text=self.documentView as? NSTextView else{return}
            self.didFocus=window.makeFirstResponder(text)
            if self.didFocus {text.setSelectedRange(NSRange(location:(text.string as NSString).length,length:0))}
        }
    }
}
@MainActor private struct ShelfCanvasTextInput:NSViewRepresentable {
    @Binding var text:String
    let font:NSFont
    let ink:NSColor
    let kern:CGFloat
    let alignment:NSTextAlignment
    private var typography:[NSAttributedString.Key:Any] {
        let style=NSMutableParagraphStyle();style.alignment=alignment;style.lineBreakMode = .byWordWrapping
        return [.font:font,.foregroundColor:ink,.kern:kern,.paragraphStyle:style]
    }
    @MainActor final class Coordinator:NSObject,NSTextViewDelegate {
        var parent:ShelfCanvasTextInput
        init(_ parent:ShelfCanvasTextInput){self.parent=parent}
        func textDidChange(_ notification:Notification){
            guard let field=notification.object as? NSTextView else{return}
            parent.text=field.string
        }
        func textView(_ textView:NSTextView,shouldChangeTextIn affectedCharRange:NSRange,replacementString:String?)->Bool {
            guard let replacementString else{return true}
            return (textView.string as NSString).length-affectedCharRange.length+(replacementString as NSString).length<=4000
        }
    }
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeNSView(context:Context)->ShelfCanvasTextScroll {
        let scroll=ShelfCanvasTextScroll(frame:.zero)
        scroll.drawsBackground=false;scroll.borderType = .noBorder;scroll.hasVerticalScroller=true;scroll.scrollerStyle = .overlay;scroll.autohidesScrollers=true
        let field=NSTextView(frame:NSRect(x:0,y:0,width:200,height:60))
        field.isEditable=true;field.isSelectable=true;field.isRichText=false;field.allowsUndo=true
        field.isAutomaticQuoteSubstitutionEnabled=false;field.isAutomaticDashSubstitutionEnabled=false
        field.isAutomaticTextReplacementEnabled=false;field.isAutomaticSpellingCorrectionEnabled=false
        field.drawsBackground=false;field.textContainerInset = .zero
        field.textContainer?.lineFragmentPadding=0;field.textContainer?.widthTracksTextView=true;field.textContainer?.heightTracksTextView=false;field.textContainer?.containerSize=NSSize(width:200,height:100000)
        field.isHorizontallyResizable=false;field.isVerticallyResizable=true
        field.autoresizingMask=[.width];field.minSize=NSSize(width:0,height:60);field.maxSize=NSSize(width:100000,height:100000)
        field.textColor=ink;field.font=font;field.insertionPointColor=ink
        field.textStorage?.setAttributedString(NSAttributedString(string:text,attributes:typography));field.typingAttributes=typography
        field.delegate=context.coordinator
        scroll.documentView=field
        return scroll
    }
    func updateNSView(_ view:ShelfCanvasTextScroll,context:Context){
        context.coordinator.parent=self
        guard let field=view.documentView as? NSTextView else{return}
        if field.hasMarkedText(){return}
        let visibleWidth=max(1,view.contentSize.width)
        if visibleWidth>1, abs(field.frame.width-visibleWidth)>0.5 {
            field.setFrameSize(NSSize(width:visibleWidth,height:max(view.contentSize.height,field.frame.height)))
        }
        if field.string != text {field.textStorage?.setAttributedString(NSAttributedString(string:text,attributes:typography))}
        if field.font != font {field.font=font}
        if field.textColor != ink {field.textColor=ink;field.insertionPointColor=ink}
        field.typingAttributes=typography
        if let layout=field.layoutManager,let container=field.textContainer {
            layout.ensureLayout(for:container)
            let height=max(view.contentSize.height,ceil(layout.usedRect(for:container).maxY)+4)
            if abs(field.frame.height-height)>0.5 {field.setFrameSize(NSSize(width:field.frame.width,height:height))}
        }
    }
}

// Use a bounded alpha silhouette rather than the entire crop rectangle for
// graphic hit testing. Keep decoding out of repeated SwiftUI view updates.
@MainActor private final class ShelfGraphicHitCache {
    static let shared=ShelfGraphicHitCache()
    private final class Entry:NSObject {let runs:[ShelfSceneOwnership.Run];init(_ runs:[ShelfSceneOwnership.Run]){self.runs=runs}}
    private let cache=NSCache<NSData,Entry>()
    private init(){cache.countLimit=80;cache.totalCostLimit=12*1024*1024}
    func releaseAll() { cache.removeAllObjects() }
    func runs(_ data:Data)->[ShelfSceneOwnership.Run]? {
        let key=data as NSData
        if let value=cache.object(forKey:key){return value.runs}
        guard let image=ShelfEditRenderer.cutoutImage(data),let pixels=ShelfEditRenderer.sample(image,CGRect(x:0,y:0,width:image.width,height:image.height),width:48,height:48) else{return nil}
        let runs=ShelfSceneOwnership.runs(pixels,width:48,height:48)
        cache.setObject(Entry(runs),forKey:key,cost:data.count+runs.count*24)
        return runs
    }
}
private enum ShelfCanvasHitGeometry {
    static func distance(_ p:CGPoint,_ r:CGRect)->CGFloat {
        let dx=max(0,max(r.minX-p.x,p.x-r.maxX)),dy=max(0,max(r.minY-p.y,p.y-r.maxY))
        return hypot(dx,dy)
    }
    static func maskDistance(_ point:CGPoint,rect:CGRect,runs:[ShelfSceneOwnership.Run]?)->CGFloat {
        guard let runs else{return distance(point,rect)}
        guard !runs.isEmpty else{return .infinity}
        let dx=rect.width/48,dy=rect.height/48
        var best=CGFloat.infinity
        for run in runs {
            let r=CGRect(x:rect.minX+CGFloat(run.x)*dx,y:rect.minY+CGFloat(run.y)*dy,width:CGFloat(run.width)*dx,height:dy)
            best=min(best,distance(point,r));if best==0{break}
        }
        return best
    }
}

// A single stable pointer surface owns mouse capture for the entire canvas.
// It is never moved/recreated when a layer moves, unlike a gesture per layer.
@MainActor private final class ShelfCanvasPointerView:NSView {
    var press:((CGPoint,Int,NSEvent.ModifierFlags)->Void)?
    var drag:((CGPoint,CGPoint)->Void)?
    var release:((CGPoint,CGPoint,Bool)->Void)?
    private var origin:CGPoint?
    private var moved=false
    override var isFlipped:Bool {true}
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
    override func mouseDown(with event:NSEvent){
        let p=convert(event.locationInWindow,from:nil);origin=p;moved=false
        press?(p,event.clickCount,event.modifierFlags)
    }
    override func mouseDragged(with event:NSEvent){
        guard let origin else{return};let p=convert(event.locationInWindow,from:nil)
        if !moved {moved=hypot(p.x-origin.x,p.y-origin.y)>=3}
        if moved {drag?(origin,p)}
    }
    override func mouseUp(with event:NSEvent){
        if let origin {release?(origin,convert(event.locationInWindow,from:nil),moved)}
        origin=nil;moved=false
    }
}
@MainActor private struct ShelfCanvasPointerInput:NSViewRepresentable {
    let press:(CGPoint,Int,NSEvent.ModifierFlags)->Void
    let drag:(CGPoint,CGPoint)->Void
    let release:(CGPoint,CGPoint,Bool)->Void
    func makeNSView(context:Context)->ShelfCanvasPointerView {ShelfCanvasPointerView(frame:.zero)}
    func updateNSView(_ view:ShelfCanvasPointerView,context:Context){view.press=press;view.drag=drag;view.release=release}
}

@MainActor private struct ShelfImageCanvas:View {
    @ObservedObject var editor:ShelfBasicImageEditor
    @State private var dragOrigins:[UUID:ShelfEditRect]? = nil
    @State private var marquee:CGRect?=nil
    @State private var pointerTarget:UUID?=nil
    @State private var pointerBlocked=false
    @State private var resizeAnchor:Int?=nil
    @State private var resizeOrigin:ShelfEditRect? = nil
    @State private var resizeFont:Double? = nil
    @State private var regionTool:ShelfEditorLayer.Kind? = nil
    @State private var region:CGRect? = nil
    @State private var actualPixels=false
    @State private var advancedTools=false
    @State private var showShapes=false
    @State private var showElements=false
    @State private var cropping=false
    @State private var cropBox:ShelfEditRect?=nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        HStack(spacing:6){
            toolRail.frame(width:74)
            VStack(spacing:6) {
        if advancedTools || cropping || regionTool != nil {
            advancedBar
        }
        GeometryReader{geo in
            let imageSize=editor.preview.size
            let fit=max(0.01,min(max(1,geo.size.width-42)/max(1,imageSize.width),max(1,geo.size.height-42)/max(1,imageSize.height)))
            let factor=(actualPixels ? min(1/max(1,displayScale),fit):fit)*CGFloat(editor.canvasZoom)
            let w=max(1,imageSize.width*factor),h=max(1,imageSize.height*factor)
            ScrollView([.horizontal,.vertical]) { ZStack(alignment:.topLeading){
                Image(nsImage:editor.preview).resizable().interpolation(.high).frame(width:w,height:h).shadow(color:.black.opacity(0.15),radius:8,y:3).allowsHitTesting(false)
                ForEach(editor.layers.filter { $0.visible && editor.selection.contains($0.id) && $0.id != editor.inlineLayer && $0.layerName != "Background color" }) { layer in
                    Rectangle().stroke(ShelfWorkspaceStyle.accent,lineWidth:1.5)
                        .frame(width:CGFloat(layer.rect.width)*w,height:CGFloat(layer.rect.height)*h)
                        .offset(x:CGFloat(layer.rect.x)*w,y:CGFloat(layer.rect.y)*h).allowsHitTesting(false)
                }
                ForEach(editor.detected){item in
                    Rectangle().fill(Color.accentColor.opacity(0.08)).overlay(Rectangle().stroke(Color.accentColor,lineWidth:1))
                        .frame(width:CGFloat(item.rect.width)*w,height:CGFloat(item.rect.height)*h)
                        .offset(x:CGFloat(item.rect.x)*w,y:CGFloat(item.rect.y)*h)
                        .allowsHitTesting(false)
                }
                pointerSurface(width:w,height:h)
                if let m=marquee{Rectangle().stroke(Color.accentColor,style:StrokeStyle(lineWidth:1,dash:[3,2])).background(Color.accentColor.opacity(0.08)).frame(width:m.width,height:m.height).offset(x:m.minX,y:m.minY).allowsHitTesting(false)}
                if editor.selection.count == 1,editor.inlineLayer == nil,regionTool == nil,!cropping,let selected=editor.layers.first(where:{$0.id==editor.selectedLayer && $0.visible && !ShelfEditRenderer.isBackground($0) && (!editor.textSelectionMode || $0.kind == .text)}) {
                    ForEach((0..<8).filter{index in (index != 1 && index != 5 || CGFloat(selected.rect.width)*w>=36) && (index != 3 && index != 7 || CGFloat(selected.rect.height)*h>=36)},id:\.self){index in
                        let anchors:[(Double,Double)]=[(0,0),(0.5,0),(1,0),(1,0.5),(1,1),(0.5,1),(0,1),(0,0.5)]
                        let anchor=anchors[index]
                        RoundedRectangle(cornerRadius:1).fill(Color.white).overlay(RoundedRectangle(cornerRadius:2).stroke(ShelfWorkspaceStyle.accent,lineWidth:1.5))
                            .frame(width:10,height:10).position(x:CGFloat(selected.rect.x+selected.rect.width*anchor.0)*w,y:CGFloat(selected.rect.y+selected.rect.height*anchor.1)*h)
                            .allowsHitTesting(false)
                    }
                }
                if cropping {
                    Rectangle().fill(Color.clear).frame(width:w,height:h).contentShape(Rectangle()).gesture(DragGesture(minimumDistance:2).onChanged{v in
                        let x=max(0,min(w,min(v.startLocation.x,v.location.x))),y=max(0,min(h,min(v.startLocation.y,v.location.y)))
                        let x2=max(0,min(w,max(v.startLocation.x,v.location.x))),y2=max(0,min(h,max(v.startLocation.y,v.location.y)))
                        if x2-x>2,y2-y>2 {cropBox=ShelfEditRect(x:Double(x/w),y:Double(y/h),width:Double((x2-x)/w),height:Double((y2-y)/h))}
                    })
                    if let b=cropBox {Rectangle().stroke(Color.accentColor,style:StrokeStyle(lineWidth:2,dash:[5,3])).frame(width:CGFloat(b.width)*w,height:CGFloat(b.height)*h).offset(x:CGFloat(b.x)*w,y:CGFloat(b.y)*h).allowsHitTesting(false)}
                } else if let kind=regionTool {
                    Rectangle().fill(Color.clear).frame(width:w,height:h).contentShape(Rectangle()).gesture(DragGesture(minimumDistance:3).onChanged{v in
                        let x=max(0,min(w,min(v.startLocation.x,v.location.x))),y=max(0,min(h,min(v.startLocation.y,v.location.y)))
                        let x2=max(0,min(w,max(v.startLocation.x,v.location.x))),y2=max(0,min(h,max(v.startLocation.y,v.location.y)))
                        region=CGRect(x:x,y:y,width:x2-x,height:y2-y)
                    }.onEnded{_ in
                        if let r=region,r.width>3,r.height>3 {editor.addRegion(kind,rect:ShelfEditRect(x:Double(r.minX/w),y:Double(r.minY/h),width:Double(r.width/w),height:Double(r.height/h)).bounded())};region=nil;regionTool=nil
                    })
                    if let r=region {Rectangle().stroke(Color.accentColor,style:StrokeStyle(lineWidth:2,dash:[4,3])).frame(width:r.width,height:r.height).offset(x:r.minX,y:r.minY).allowsHitTesting(false)}
                }
                if editor.inlineReady,let id=editor.inlineLayer,let layer=editor.layers.first(where:{$0.id==id}),layer.kind == .text {
                    inlineTextOverlay(layer:layer,id:id,imageSize:imageSize,factor:factor,width:w,height:h)
                }
            }.frame(width:w,height:h).coordinateSpace(name:"imageCanvas").clipped().frame(minWidth:geo.size.width,minHeight:geo.size.height)
                .background(Color.clear.contentShape(Rectangle()).onTapGesture{if editor.inlineLayer != nil,editor.finishInline(){editor.focusCanvas()}})
                .disabled(editor.busy) }
        }.background(ShelfWorkspaceStyle.canvas(scheme),in:RoundedRectangle(cornerRadius:14))
        ZStack {
            if editor.inlineLayer != nil, let layer=editor.primaryLayer {
                HStack(spacing:8) {
                    Image(systemName:"textformat").foregroundStyle(ShelfWorkspaceStyle.accent)
                    VStack(alignment:.leading,spacing:2) {
                        Text("Editing text").font(.system(size:12,weight:.semibold))
                        Text(layer.font == "System" ? "System font · Size preserved" : layer.font + " · Size preserved")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(layer.font)
                    }
                    Spacer(minLength:4)
                    Button("Cancel"){editor.finishInline(cancel:true);editor.focusCanvas()}.buttonStyle(ShelfWorkspaceButton()).help("Discard draft (Escape)")
                    Button{if editor.finishInline(){editor.focusCanvas()}}label:{Label("Apply",systemImage:"checkmark")}
                        .buttonStyle(ShelfWorkspaceButton(prominent:true)).disabled(!editor.inlineReady).help("Apply text (⌘Return)")
                }.padding(.horizontal,8).frame(maxWidth:520)
            } else if editor.selection.count==1,let selected=editor.primaryLayer,selected.visible,editor.inlineLayer==nil,dragOrigins==nil,resizeOrigin==nil,!cropping,regionTool==nil {
                ShelfQuickFormatBar(editor:editor,layer:selected).frame(maxWidth:382)
            }
        }.frame(height:44)
        HStack(spacing:10){
            Spacer()
            if editor.inlineLayer != nil {
                Text("Enter adds a line · Click outside or ⌘Return to apply").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            else if !editor.selection.isEmpty {Text("Drag to move · Delete to remove").font(.caption).foregroundStyle(.secondary)}
            else {Text("Click an element · Double-click text to edit").font(.caption).foregroundStyle(.secondary)}
            Spacer()
        }.padding(.horizontal,8).frame(height:24)
            }
        }
    }
    private var resizeAnchors:[(Double,Double)] {[(0,0),(0.5,0),(1,0),(1,0.5),(1,1),(0.5,1),(0,1),(0,0.5)]}
    private func handleIndex(at point:CGPoint,layer:ShelfEditorLayer,w:CGFloat,h:CGFloat)->Int? {
        let rw=CGFloat(layer.rect.width)*w,rh=CGFloat(layer.rect.height)*h
        var best:Int?,distance:CGFloat=7
        for (index,anchor) in resizeAnchors.enumerated() {
            if ((index==1 || index==5) && rw<36) || ((index==3 || index==7) && rh<36){continue}
            let x=CGFloat(layer.rect.x+layer.rect.width*anchor.0)*w,y=CGFloat(layer.rect.y+layer.rect.height*anchor.1)*h
            let d=hypot(point.x-x,point.y-y)
            if d<distance{best=index;distance=d}
        }
        return best
    }
    private func applyResize(id:UUID,anchor index:Int,start:CGPoint,point:CGPoint,w:CGFloat,h:CGFloat) {
        guard editor.canvasGestureActive,let origin=resizeOrigin,var layer=editor.layers.first(where:{$0.id==id}) else{return}
        let anchor=resizeAnchors[index]
        layer.rect=origin.resizedHandle(x:anchor.0,y:anchor.1,dx:Double((point.x-start.x)/w),dy:Double((point.y-start.y)/h))
        if layer.kind == .text,let initial=resizeFont {layer.fontSize=min(0.5,max(0.002,initial*layer.rect.height/origin.height))}
        editor.editLayerLive(layer)
    }
    private func hitLayer(at point:CGPoint,width w:CGFloat,height h:CGFloat)->ShelfEditorLayer? {
        var nearby:(layer:ShelfEditorLayer,distance:CGFloat)?
        var selectedBounds:ShelfEditorLayer?
        for layer in editor.layers.reversed() where layer.visible && !ShelfEditRenderer.isBackground(layer) && layer.id != editor.inlineLayer {
            let box=CGRect(x:CGFloat(layer.rect.x)*w,y:CGFloat(layer.rect.y)*h,width:CGFloat(layer.rect.width)*w,height:CGFloat(layer.rect.height)*h)
            let boundsDistance=ShelfCanvasHitGeometry.distance(point,box)
            guard boundsDistance<=9 else{continue}
            let runs=layer.kind == .image ? layer.cutoutPNG.flatMap{ShelfGraphicHitCache.shared.runs($0)}:nil
            let distance=ShelfCanvasHitGeometry.maskDistance(point,rect:box,runs:runs)
            if distance<=0.5{return layer}
            if editor.selection.contains(layer.id),boundsDistance<=6,selectedBounds==nil{selectedBounds=layer}
            if distance<=8,(nearby == nil || distance < nearby!.distance){nearby=(layer,distance)}
        }
        return selectedBounds ?? nearby?.layer
    }
    private func inlineTextOverlay(layer:ShelfEditorLayer,id:UUID,imageSize:NSSize,factor:CGFloat,width w:CGFloat,height h:CGFloat)->some View {
        let nativeSize=ShelfNativeTextLayout.calibratedSize(layer,width:imageSize.width,height:imageSize.height)
        let font=ShelfEditRenderer.nativeFont(layer.font,bold:layer.bold,size:max(2,nativeSize*factor))
        let nsFont=NSFont(name:CTFontCopyPostScriptName(font) as String,size:CTFontGetSize(font)) ?? NSFont.systemFont(ofSize:CTFontGetSize(font))
        let kern=CGFloat(layer.tracking ?? 0)*nsFont.pointSize
        let resolved=editor.inlineResolvedLayer
        let mode=resolved?.flowAlignment ?? editor.inlineTextAlignment
        let alignment:NSTextAlignment=mode == "center" ? .center : mode == "trailing" ? .right : .left
        let attrs:[NSAttributedString.Key:Any]=[.font:nsFont,.kern:kern]
        let natural=(editor.inlineDraft as NSString).size(withAttributes:attrs).width+8
        let box=resolved?.rect ?? layer.rect
        let origin=CGFloat(box.x)*w
        let boxWidth=max(1,CGFloat(box.width)*w)
        // For wrapped text, use the committed box width, not the unwrapped
        // string advance. Keep a small editing margin only on single lines.
        let editWidth:CGFloat
        if resolved?.flowAlignment != nil {
            editWidth=min(w,boxWidth)
        } else {
            editWidth=min(w,max(boxWidth+8,min(max(90,natural),max(1,w-origin))))
        }
        let desiredCenter:CGFloat
        switch alignment {case .center:desiredCenter=origin+boxWidth/2;case .right:desiredCenter=origin+boxWidth-editWidth/2;default:desiredCenter=origin+editWidth/2}
        let editX=min(w-editWidth/2,max(editWidth/2,desiredCenter))
        let draftSize=(editor.inlineDraft as NSString).boundingRect(with:NSSize(width:editWidth,height:100000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:attrs).height
        let editHeight=min(h,max(44,CGFloat(box.height)*h+12,ceil(draftSize)+16))
        let editY=min(h-editHeight/2,max(editHeight/2,CGFloat(box.y)*h+editHeight/2))
        return ShelfCanvasTextInput(text:$editor.inlineDraft,font:nsFont,ink:NSColor(cgColor:ShelfEditRenderer.color(layer.color)) ?? .labelColor,kern:kern,alignment:alignment)
            .frame(width:editWidth,height:editHeight)
            .background(Color(cgColor:ShelfEditRenderer.color(ShelfEditRenderer.containingPanel(layer,in:editor.layers)?.color ?? layer.coverColor)),in:RoundedRectangle(cornerRadius:5))
            .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(ShelfWorkspaceStyle.accent,lineWidth:1.5).allowsHitTesting(false))
            .position(x:editX,y:editY).id(id).zIndex(100)
    }
    private func pointerSurface(width w:CGFloat,height h:CGFloat)->some View {
        ShelfCanvasPointerInput(press:{point,count,flags in pointerPress(point,count:count,flags:flags,w:w,h:h)},drag:{start,point in pointerDrag(start,point:point,w:w,h:h)},release:{start,point,moved in pointerRelease(start,point:point,moved:moved,w:w,h:h)})
            .frame(width:w,height:h)
                    .contextMenu {
                        if let selected=editor.primaryLayer {
                            if selected.kind == .text {Button("Edit Text"){editor.beginInline(selected.id)}}
                            Button("Copy",action:editor.copySelection)
                            Button("Cut",action:editor.cutSelection)
                            Button("Duplicate",action:editor.duplicateSelection)
                            Button("Bring to Front"){editor.arrangeSelection(front:true)}
                            Button("Send to Back"){editor.arrangeSelection(front:false)}
                            Button("Delete",role:.destructive,action:editor.removeSelection)
                        }
                        Button("Paste",action:editor.pasteSelection)
                    }.allowsHitTesting(regionTool==nil && !cropping)
    }
    private func pointerPress(_ point:CGPoint,count:Int,flags:NSEvent.ModifierFlags,w:CGFloat,h:CGFloat){
                    pointerTarget=nil;pointerBlocked=false;resizeAnchor=nil
                    guard !editor.busy else{pointerBlocked=true;return}
                    if editor.inlineLayer != nil {
                        guard editor.finishInline() else{pointerBlocked=true;return}
                        editor.focusCanvas()
                    }
                    if count==1,editor.selection.count==1,let layer=editor.primaryLayer,layer.visible,!ShelfEditRenderer.isBackground(layer),let index=handleIndex(at:point,layer:layer,w:w,h:h) {
                        pointerTarget=layer.id;resizeAnchor=index;return
                    }
                    if editor.textSelectionMode,let pending=editor.detected.first(where:{item in
                        let r=CGRect(x:CGFloat(item.rect.x)*w,y:CGFloat(item.rect.y)*h,width:CGFloat(item.rect.width)*w,height:CGFloat(item.rect.height)*h)
                        return r.insetBy(dx:-3,dy:-3).contains(point)
                    }) {
                        pointerBlocked=true;editor.replaceText(pending);return
                    }
                    if let hit=hitLayer(at:point,width:w,height:h) {
                        pointerTarget=hit.id
                        if count>=2 {editor.select(hit.id);pointerBlocked=true;if hit.kind == .text{editor.beginInline(hit.id)}}
                        else if flags.contains(.shift)||flags.contains(.command){editor.select(hit.id,extend:true);pointerBlocked=true}
                        else if !editor.selection.contains(hit.id){editor.select(hit.id)}else{editor.focusCanvas()}
                    }else if count>=2 {
                        pointerBlocked=true
                        let x=Double(point.x/w),y=Double(point.y/h)
                        let bg=editor.layers.filter{l in l.visible && ShelfEditRenderer.isBackground(l) && x>=l.rect.x && x<=l.rect.x+l.rect.width && y>=l.rect.y && y<=l.rect.y+l.rect.height}.min{$0.rect.width*$0.rect.height<$1.rect.width*$1.rect.height}
                        if let bg{editor.select(bg.id)}else{editor.clearSelection()}
                    }else{editor.clearSelection()}
    }
    private func pointerDrag(_ start:CGPoint,point:CGPoint,w:CGFloat,h:CGFloat){
                    guard !pointerBlocked,!editor.busy else{return}
                    if let id=pointerTarget,let anchor=resizeAnchor {
                        if resizeOrigin==nil {
                            guard let layer=editor.layers.first(where:{$0.id==id}),editor.beginResize(id) else{pointerBlocked=true;return}
                            resizeOrigin=layer.rect;resizeFont=layer.fontSize
                        }
                        applyResize(id:id,anchor:anchor,start:start,point:point,w:w,h:h)
                    }else if let id=pointerTarget {
                        if dragOrigins==nil {dragOrigins=editor.beginCanvasDrag(id)}
                        if let origins=dragOrigins,!origins.isEmpty {editor.dragSelection(origins,dx:Double((point.x-start.x)/w),dy:Double((point.y-start.y)/h))}
                    }else{marquee=CGRect(x:min(start.x,point.x),y:min(start.y,point.y),width:abs(point.x-start.x),height:abs(point.y-start.y))}
    }
    private func pointerRelease(_ start:CGPoint,point:CGPoint,moved:Bool,w:CGFloat,h:CGFloat){
                    if let id=pointerTarget,let anchor=resizeAnchor,resizeOrigin != nil {
                        if moved {applyResize(id:id,anchor:anchor,start:start,point:point,w:w,h:h)}
                        editor.endResize()
                    }else if let origins=dragOrigins,!origins.isEmpty {
                        if moved {editor.dragSelection(origins,dx:Double((point.x-start.x)/w),dy:Double((point.y-start.y)/h),force:true)};editor.endCanvasDrag()
                    }else if moved,let r=marquee,r.width>2,r.height>2 {editor.selectRegion(ShelfEditRect(x:Double(r.minX/w),y:Double(r.minY/h),width:Double(r.width/w),height:Double(r.height/h)).bounded())}
                    dragOrigins=nil;marquee=nil;pointerTarget=nil;pointerBlocked=false;resizeOrigin=nil;resizeFont=nil;resizeAnchor=nil
    }
    private func railLabel(_ name:String,_ symbol:String,active:Bool=false)->some View {
        VStack(spacing:6){Image(systemName:symbol).font(.system(size:21,weight:.regular));Text(name).font(.system(size:11,weight:.medium))}
            .foregroundStyle(active ? ShelfWorkspaceStyle.accent:Color.primary)
            .frame(width:62,height:58)
            .background(active ? ShelfWorkspaceStyle.accent.opacity(0.14):Color.clear,in:RoundedRectangle(cornerRadius:12))
            .contentShape(RoundedRectangle(cornerRadius:12))
    }
    private var toolRail:some View {
        VStack(spacing:5){
            Button{regionTool=nil;cropping=false;cropBox=nil;guard editor.finishInline() else{return};editor.textSelectionMode=false}label:{railLabel("Select","cursorarrow",active:!editor.textSelectionMode && regionTool==nil && !cropping)}.buttonStyle(.plain).help("Select and move elements")
            Button{regionTool=nil;cropping=false;cropBox=nil;guard editor.finishInline() else{return};editor.textSelectionMode=true}label:{railLabel("Text","textformat",active:editor.textSelectionMode && regionTool==nil && !cropping)}.buttonStyle(.plain).help("Select detected text; double-click to edit")
            Button{showShapes.toggle()}label:{railLabel("Shape","square",active:showShapes)}.buttonStyle(.plain).help("Add an editable shape")
                .popover(isPresented:$showShapes,arrowEdge:.trailing){
                    VStack(alignment:.leading,spacing:8){
                        Text("Shapes").font(.headline)
                        ForEach([ShelfEditorLayer.Kind.rectangle,.roundedRectangle,.ellipse,.outline,.arrow,.highlight],id:\.self){kind in Button(kind.rawValue){showShapes=false;regionTool=nil;cropping=false;editor.addLayer(kind)}.buttonStyle(.plain).frame(maxWidth:.infinity,alignment:.leading)}
                    }.padding(14).frame(width:170)
                }
            Button{guard editor.finishInline() else{return};regionTool = .image;cropping=false;editor.textSelectionMode=false}label:{railLabel("Image","photo",active:regionTool == .image)}.buttonStyle(.plain).help("Extract an existing image region")
            Button{showElements.toggle()}label:{railLabel("Elements","square.grid.2x2",active:showElements || cropping || (regionTool != nil && regionTool != .image))}.buttonStyle(.plain).help("Additional editing tools")
                .popover(isPresented:$showElements,arrowEdge:.trailing){
                    VStack(alignment:.leading,spacing:10){
                        Text("Elements & Tools").font(.headline)
                        Button("Detect Graphics"){showElements=false;editor.detectObjects()}
                        Button("Repair Background"){showElements=false;guard editor.finishInline() else{return};regionTool = .repair;cropping=false}
                        Button("Blur"){showElements=false;guard editor.finishInline() else{return};regionTool = .blur;cropping=false}
                        Button("Pixelate"){showElements=false;guard editor.finishInline() else{return};regionTool = .pixelate;cropping=false}
                        Button("Crop"){showElements=false;guard editor.finishInline() else{return};regionTool=nil;cropping=true;cropBox=nil}
                        Divider()
                        Button(advancedTools ? "Hide Advanced Tools":"Show Advanced Tools"){showElements=false;advancedTools.toggle()}
                    }.buttonStyle(.plain).padding(14).frame(width:190,alignment:.leading)
                }
            Spacer(minLength:0)
        }.padding(.vertical,8).frame(maxHeight:.infinity)
            .background(ShelfWorkspaceStyle.surface(scheme),in:RoundedRectangle(cornerRadius:13))
            .disabled(editor.busy)
    }
    private var advancedBar:some View {
        HStack(spacing:8){
            Button("Select"){regionTool=nil;cropping=false;cropBox=nil;guard editor.finishInline() else{return};editor.textSelectionMode=false}
            Button("Text"){regionTool=nil;cropping=false;cropBox=nil;guard editor.finishInline() else{return};editor.textSelectionMode=true}
            Menu("Advanced"){
                Button("Repair background"){guard editor.finishInline() else{return};regionTool = .repair;cropping=false}
                Button("Blur"){guard editor.finishInline() else{return};regionTool = .blur;cropping=false}
                Button("Pixelate"){guard editor.finishInline() else{return};regionTool = .pixelate;cropping=false}
                Button("Extract region"){guard editor.finishInline() else{return};regionTool = .image;cropping=false;editor.textSelectionMode=false}
                Button("Crop"){guard editor.finishInline() else{return};regionTool=nil;cropping=true;cropBox=nil}
            }.fixedSize()
            if cropping {Button("Apply"){if let box=cropBox{editor.cropRegion(box)};cropping=false;cropBox=nil}.disabled(cropBox==nil)}
            if cropping || regionTool != nil {Button("Cancel"){cropping=false;cropBox=nil;regionTool=nil;region=nil}}
            Spacer()
            Button(actualPixels ? "Fit" : "Actual size"){actualPixels.toggle();editor.canvasZoom=1}
            Button{advancedTools=false;cropping=false;cropBox=nil;regionTool=nil;region=nil}label:{Image(systemName:"xmark")}.help("Hide tools")
        }.buttonStyle(.bordered).disabled(editor.busy)
    }
}

@MainActor private struct ShelfLayerInspector:View {
    @Binding var layer:ShelfEditorLayer
    let remove:()->Void
    let eraseSource:()->Void
    let trace:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:8){
            if layer.kind == .text {
                TextEditor(text:$layer.text).frame(height:65).overlay(RoundedRectangle(cornerRadius:4).stroke(Color.secondary.opacity(0.3)))
                Picker("Font",selection:$layer.font){
                    ForEach(ShelfEditRenderer.fontChoices,id:\.self){Text($0).tag($0)}
                    if layer.font.hasPrefix("PS:"){Text(String(layer.font.dropFirst(3))).tag(layer.font)}
                }.fixedSize(horizontal:false,vertical:true)
                Menu("Installed fonts") {
                    ForEach(NSFontManager.shared.availableFontFamilies.sorted(),id:\.self){family in
                        Button(family) {
                            if let face=NSFontManager.shared.font(withFamily:family,traits:[],weight:5,size:16) {
                                var updated=layer;updated.font=String(("PS:"+face.fontName).prefix(100));updated.bold=false;layer=updated
                            }
                        }
                    }
                }.fixedSize()
                Toggle("Bold",isOn:$layer.bold)
                if let original=layer.originalTextStyle {Button("Restore detected style") {var updated=layer;updated.font=original.font;updated.bold=original.bold;updated.fontSize=original.fontSize;updated.tracking=original.tracking;updated.color=original.color;updated.fitText=original.fitText;layer=updated}.help("Keep edited text but restore the detected original styling") }
                Toggle("Fit text to selected bounds",isOn:Binding(get:{layer.fitText ?? false},set:{layer.fitText=$0})).help("Off keeps detected font size; the text box expands when possible.")
                HStack{Text("Font size").frame(width:75,alignment:.leading);Slider(value:Binding(get:{layer.fontSize},set:{var updated=layer;updated.fitText=false;updated.fontSize=$0;layer=updated}),in:0.002...0.5).help("Manual font size disables automatic fitting") }
            }
            if layer.kind != .image {
                HStack{Text("Color");TextField("Color or #RRGGBB",text:$layer.color).textFieldStyle(.roundedBorder)}
                HStack{ForEach(["White","Black","Red","Blue","Yellow","Green"],id:\.self){color in Button{layer.color=color}label:{Circle().fill(Color(cgColor:ShelfEditRenderer.color(color))).frame(width:18,height:18)}.buttonStyle(.plain).help(color)}}
            } else {
                TextField("Layer name",text:Binding(get:{layer.layerName ?? "Image layer"},set:{layer.layerName=String($0.prefix(100))})).textFieldStyle(.roundedBorder)
                Text(layer.cover != nil ? "Move, resize, reorder or hide this region. Restore original removes the extraction." : "Move, resize, rename or change opacity.").font(.caption).foregroundStyle(.secondary)
                if layer.cover != nil && layer.rect == layer.imageSource {Button("Trace flat shape + contents",action:trace).help("Reconstruct a flat UI fill as a native shape and separate embedded content into its own raster layer. Approximate; Undo restores the source.")}
            }
            if layer.kind != .image && layer.imageSource != nil {TextField("Layer name",text:Binding(get:{layer.layerName ?? layer.kind.rawValue},set:{layer.layerName=String($0.prefix(100))})).textFieldStyle(.roundedBorder)}
            if [.image,.roundedRectangle,.ellipse].contains(layer.kind) {
                HStack{Text("Opacity");Slider(value:Binding(get:{layer.opacity ?? 1},set:{layer.opacity=$0}),in:0...1)}
                if layer.kind == .roundedRectangle {HStack{Text("Corners");Slider(value:Binding(get:{layer.cornerRadius ?? 0.22},set:{layer.cornerRadius=$0}),in:0...0.5)}}
            }
            if layer.kind == .blur || layer.kind == .pixelate {
                Text("Effect strength");Slider(value:Binding(get:{layer.effectStrength ?? 0.65},set:{layer.effectStrength=$0}),in:0.05...1)
                Text("For confidential data, use an opaque solid cover and export a flattened image.").font(.caption).foregroundStyle(.secondary)
            }
            if layer.cover != nil {
                Toggle("Smart background repair",isOn:Binding(get:{layer.smartRepair ?? false},set:{layer.smartRepair=$0}))
                Button(layer.kind == .image || layer.imageSource != nil ? "Restore source pixels" : "Remove original-text cover") {layer.cover=nil}.help("Restore the original pixels. Undo restores the cover.")
                TextField("Cover color",text:$layer.coverColor).disabled(layer.smartRepair == true)
            }
            DisclosureGroup("Position & size") {
                HStack{Text("X");TextField("X",value:$layer.rect.x,format:.number.precision(.fractionLength(3)));Text("Y");TextField("Y",value:$layer.rect.y,format:.number.precision(.fractionLength(3)))}
                HStack{Text("W");TextField("Width",value:$layer.rect.width,format:.number.precision(.fractionLength(3)));Text("H");TextField("Height",value:$layer.rect.height,format:.number.precision(.fractionLength(3)))}
                Text("Normalized image coordinates (0–1)").font(.caption).foregroundStyle(.secondary)
            }.textFieldStyle(.roundedBorder)
            HStack{Button(layer.cover == nil ? "Delete" : "Restore original",role:.destructive,action:remove);Spacer();Text("Live preview").font(.caption).foregroundStyle(.secondary)}
            if layer.cover != nil {Button("Remove from image",role:.destructive,action:eraseSource).disabled(!layer.visible).help("Remove the source pixels and keep an undoable layer.")}
        }
    }
}
