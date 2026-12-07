import Foundation

struct ShelfEditRect: Codable, Equatable {
    var x: Double, y: Double, width: Double, height: Double
    var isValid: Bool { [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1.000001 && y + height <= 1.000001 }
    func bounded() -> Self {
        let w = min(1, max(0.0001, width)), h = min(1, max(0.0001, height))
        return Self(x: min(1-w,max(0,x)), y: min(1-h,max(0,y)), width: w, height: h)
    }
    func moved(dx: Double, dy: Double) -> Self { Self(x:x+dx,y:y+dy,width:width,height:height).bounded() }
    /// Preserve spacing when a group reaches an image boundary. All selected
    /// elements receive the same clamped translation, including at the edges.
    static func translatedGroup(_ origins:[UUID:Self],dx:Double,dy:Double)->[UUID:Self] {
        guard dx.isFinite,dy.isFinite,!origins.isEmpty,origins.values.allSatisfy(\.isValid) else{return origins}
        let left=origins.values.map(\.x).min() ?? 0
        let top=origins.values.map(\.y).min() ?? 0
        let right=origins.values.map{$0.x+$0.width}.max() ?? 1
        let bottom=origins.values.map{$0.y+$0.height}.max() ?? 1
        let x=min(max(dx,-left),max(-left,1-right))
        let y=min(max(dy,-top),max(-top,1-bottom))
        return origins.mapValues{$0.moved(dx:x,dy:y)}
    }
    func resized(dx:Double,dy:Double) -> Self {
        Self(x:x,y:y,width:min(1-x,max(0.005,width+dx)),height:min(1-y,max(0.005,height+dy))).bounded()
    }
    func resizedProportionally(dx:Double,dy:Double)->Self {
        guard isValid,dx.isFinite,dy.isFinite else{return self}
        let relativeX=dx/width,relativeY=dy/height
        let change=abs(relativeX)>abs(relativeY) ? relativeX:relativeY
        let maxScale=min((1-x)/width,(1-y)/height)
        let minScale=min(maxScale,max(0.0001/width,0.0001/height))
        let scale=min(maxScale,max(minScale,1+change))
        return Self(x:x,y:y,width:width*scale,height:height*scale)
    }
    func resizedHandle(x ax:Double,y ay:Double,dx:Double,dy:Double)->Self {
        guard isValid,dx.isFinite,dy.isFinite else{return self}
        let minimum=0.0001
        let l=ax==0 ? max(0,min(x+width-minimum,x+dx)):x
        let r=ax==1 ? min(1,max(x+minimum,x+width+dx)):x+width
        let top=ay==0 ? max(0,min(y+height-minimum,y+dy)):y
        let bottom=ay==1 ? min(1,max(y+minimum,y+height+dy)):y+height
        return Self(x:l,y:top,width:r-l,height:bottom-top).bounded()
    }
    func expanded(dx: Double, dy: Double) -> Self {
        let l=max(0,x-dx), t=max(0,y-dy), r=min(1,x+width+dx), b=min(1,y+height+dy)
        return Self(x:l,y:t,width:r-l,height:b-t)
    }
    func rotated(clockwise: Bool) -> Self {
        clockwise ? Self(x:1-y-height,y:x,width:height,height:width).bounded() : Self(x:y,y:1-x-width,width:height,height:width).bounded()
    }
    func flipped() -> Self { Self(x:1-x-width,y:y,width:width,height:height).bounded() }
    func cropped(to rect: Self) -> Self? {
        let l=max(x,rect.x),t=max(y,rect.y),r=min(x+width,rect.x+rect.width),b=min(y+height,rect.y+rect.height)
        guard r>l,b>t else { return nil }
        return Self(x:(l-rect.x)/rect.width,y:(t-rect.y)/rect.height,width:(r-l)/rect.width,height:(b-t)/rect.height).bounded()
    }
}

// A detected line stays as the original raster until its visual properties change.
// Only small metadata is saved; legacy projects decode the optional field as nil.
struct ShelfOriginalTextStyle: Codable, Equatable {
    var text:String
    var rect:ShelfEditRect
    var fontSize:Double
    var font:String
    var bold:Bool
    var color:String
    var cover:ShelfEditRect?
    var coverColor:String
    var smartRepair:Bool?
    var fitText:Bool?
    var tracking:Double?
    init(_ l:ShelfEditorLayer) {
        text=l.text;rect=l.rect;fontSize=l.fontSize;font=l.font;bold=l.bold;color=l.color
        cover=l.cover;coverColor=l.coverColor;smartRepair=l.smartRepair;fitText=l.fitText;tracking=l.tracking
    }
    var valid:Bool { rect.isValid && (tracking.map { $0.isFinite && $0 >= -0.10 && $0 <= 0.16 } ?? true) && (cover?.isValid ?? true) && fontSize.isFinite && fontSize>=0.002 && fontSize<=0.5 && text.count<=4000 && font.count<=100 && color.count<=32 && coverColor.count<=32 }
}

struct ShelfEditorLayer: Identifiable, Codable, Equatable {
    enum Kind: String, CaseIterable, Codable { case image = "Image layer", text = "Text", rectangle = "Solid rectangle", roundedRectangle = "Rounded rectangle", ellipse = "Ellipse", outline = "Outline", arrow = "Arrow", highlight = "Highlight", blur = "Blur", pixelate = "Pixelate", repair = "Repair background" }
    var id = UUID()
    var kind: Kind = .text
    var text = "New text"
    var rect = ShelfEditRect(x:0.1,y:0.1,width:0.6,height:0.15)
    var fontSize = 0.05
    var font = "System"
    var bold = true
    var color = "White"
    var visible = true
    // The original text region stays fixed when the replacement text is moved.
    var cover: ShelfEditRect? = nil
    var coverColor = "White"
    // Optional fields preserve compatibility with older editable projects.
    var smartRepair: Bool? = nil
    var fitText: Bool? = nil
    var effectStrength: Double? = nil
    // Raster source stays in original normalized coordinates; moving the layer changes only rect.
    var imageSource: ShelfEditRect? = nil
    // A native foreground cutout is stored as a bounded transparent PNG.
    var cutoutPNG: Data? = nil
    // Traced control contents use the stored transparent pixels, not an alpha mask over the original crop.
    var useCutoutPixels: Bool? = nil
    var layerName: String? = nil
    var cornerRadius: Double? = nil
    var opacity: Double? = nil
    var tracking: Double? = nil
    var originalTextStyle: ShelfOriginalTextStyle? = nil
    var flowAlignment: String? = nil // retained wrapped text; absent in legacy documents
    var preservesOriginalTextPixels: Bool {
        guard kind == .text,let original=originalTextStyle else{return false}
        var candidate=ShelfOriginalTextStyle(self);candidate.fitText=original.fitText
        return candidate == original
    }
    var valid: Bool { rect.isValid && (flowAlignment.map { ["leading", "center", "trailing"].contains($0) && kind == .text } ?? true) && (cornerRadius.map { $0.isFinite && $0>=0 && $0<=0.5 } ?? true) && (opacity.map { $0.isFinite && $0>=0 && $0<=1 } ?? true) && (tracking.map { $0.isFinite && $0 >= -0.10 && $0 <= 0.16 } ?? true) && (originalTextStyle?.valid ?? true) && (kind != .image || imageSource?.isValid == true) && (cutoutPNG.map { !$0.isEmpty && $0.count <= 8 * 1024 * 1024 } ?? true) && (layerName?.count ?? 0) <= 100 && (effectStrength.map { $0.isFinite && $0 >= 0.05 && $0 <= 1 } ?? true) && (cover?.isValid ?? true) && fontSize.isFinite && fontSize >= 0.002 && fontSize <= 0.5 && text.count <= 4000 && font.count <= 100 && color.count <= 32 && coverColor.count <= 32 }
}

struct ShelfImageEditProject: Codable {
    var version = 1
    var sourceName: String
    var basePNG: Data
    var layers: [ShelfEditorLayer]
    static let maxFileBytes = 64 * 1024 * 1024
    var valid: Bool {
        version == 1 && !basePNG.isEmpty && basePNG.count <= Self.maxFileBytes && sourceName.count <= 1024 && layers.count <= 120 && layers.reduce(0, { $0 + ($1.cutoutPNG?.count ?? 0) }) <= 24 * 1024 * 1024 && layers.allSatisfy(\.valid) && Set(layers.map(\.id)).count == layers.count
    }
}

struct ShelfDetectedText: Identifiable, Equatable {
    var id = UUID()
    var text: String
    var rect: ShelfEditRect
    var background: String
    var foreground: String
    var suggestedFont: String = "System"
    var suggestedBold: Bool = false
}

// A missing preference means enabled, including users upgrading from older builds.
enum ShelfImageEditorPreferences {
    static let enabledKey = "shelf.imageEditor.enabled"
    static let detectKey = "shelf.imageEditor.autoDetect"
    static let repairKey = "shelf.imageEditor.smartRepair"
    static let fitKey = "shelf.imageEditor.fitText"
    static func enabled(_ defaults: UserDefaults = .standard) -> Bool { ShelfReleasePolicy.imageEditor && (defaults.object(forKey: enabledKey) as? Bool ?? true) }
    static func repair(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: repairKey) as? Bool ?? true }
    static func fit(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: fitKey) as? Bool ?? false }
}

/// Geometry for retained text boxes: stable left/center/right anchors and
/// monotonic width candidates, independent of UI or rendering frameworks.
enum ShelfRetainedTextGeometry {
    static func widths(_ rect: ShelfEditRect, alignment: String, left: Double, right: Double, preferred: Double?) -> [Double] {
        guard rect.isValid, left.isFinite, right.isFinite, left >= 0, right <= 1, right > left else { return [] }
        let center=rect.x+rect.width/2, end=rect.x+rect.width
        let capacity: Double
        switch alignment {
        case "center": capacity=2*min(center-left,right-center)
        case "trailing": capacity=end-left
        default: capacity=right-rect.x
        }
        guard capacity>0 else{return []}
        var candidates=[rect.width]
        if let preferred, preferred.isFinite, preferred>0 {candidates.insert(max(rect.width,preferred),at:0)}
        candidates += [rect.width*1.35,capacity]
        var output:[Double]=[]
        for candidate in candidates {
            let width=min(capacity,candidate)
            if width>0, !output.contains(where:{abs($0-width)<0.000001}) {output.append(width)}
        }
        return output
    }
    static func box(_ rect: ShelfEditRect, width: Double, height: Double, alignment: String) -> ShelfEditRect? {
        guard rect.isValid, width.isFinite, height.isFinite,width>0,height>0 else{return nil}
        let x:Double
        switch alignment {
        case "center":x=rect.x+(rect.width-width)/2
        case "trailing":x=rect.x+rect.width-width
        default:x=rect.x
        }
        guard x >= -0.000001 else{return nil}
        let result=ShelfEditRect(x:max(0,x),y:rect.y,width:width,height:max(rect.height,height))
        return result.isValid ? result:nil
    }
}
