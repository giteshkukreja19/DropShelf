import AppKit
import CoreText

/// The same text layout is used for both the live preview and original-size export.
/// No upscaling of shorter replacements, and no forced shrink unless Fit is enabled.
enum ShelfNativeTextLayout {
    struct Run {let line:CTLine;let ink:CGRect;let advance:CGFloat}
    struct Append {let suffix:Run;let x:CGFloat;let baseline:CGFloat;let scale:CGFloat}
    static func run(_ text:String,layer:ShelfEditorLayer,pointSize:CGFloat)->Run {
        let font=ShelfEditRenderer.nativeFont(layer.font,bold:layer.bold,size:max(2,pointSize))
        let attrs:[NSAttributedString.Key:Any]=[NSAttributedString.Key(kCTFontAttributeName as String):font,NSAttributedString.Key(kCTForegroundColorAttributeName as String):ShelfEditRenderer.color(layer.color),NSAttributedString.Key(kCTKernAttributeName as String):CGFloat(layer.tracking ?? 0)*pointSize]
        let line=CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attrs) as CFAttributedString)
        return .init(line:line,ink:CTLineGetBoundsWithOptions(line,[.useGlyphPathBounds]),advance:CGFloat(CTLineGetTypographicBounds(line,nil,nil,nil)))
    }
    static func rect(_ r:ShelfEditRect,width w:CGFloat,height h:CGFloat)->CGRect {CGRect(x:CGFloat(r.x)*w,y:(1-CGFloat(r.y+r.height))*h,width:CGFloat(r.width)*w,height:CGFloat(r.height)*h)}
    static func matchesStyle(_ l:ShelfEditorLayer,_ o:ShelfOriginalTextStyle)->Bool {
        l.font==o.font && l.bold==o.bold && l.fontSize==o.fontSize && l.tracking==o.tracking && l.color==o.color
    }
    /// Common editing case in the supplied recording: append letters to an OCR
    /// line. Preserve the source pixels for the entire existing prefix. Restrict
    /// to printable ASCII to avoid breaking ligatures, joining scripts or bidi.
    static func append(_ l:ShelfEditorLayer,width w:CGFloat,height h:CGFloat)->Append? {
        guard l.flowAlignment == nil,let o=l.originalTextStyle,l.visible,l.cover != nil,l.fitText != true,matchesStyle(l,o),
              abs(l.rect.x-o.rect.x)<0.000001,abs(l.rect.y-o.rect.y)<0.000001,
              l.text.hasPrefix(o.text),l.text != o.text,!o.text.isEmpty,l.text.utf8.allSatisfy({$0>=32 && $0<=126}),
              !o.text.hasSuffix(" ") else{return nil}
        let suffixText=String(l.text.dropFirst(o.text.count)),size=CGFloat(o.fontSize)*min(w,h)
        let prefix=run(o.text,layer:l,pointSize:size),full=run(l.text,layer:l,pointSize:size),suffix=run(suffixText,layer:l,pointSize:size)
        guard prefix.ink.height>0,prefix.ink.width>0,suffix.ink.width>0,suffix.ink.height>0 else{return nil}
        let original=rect(o.rect,width:w,height:h),scale=original.height/prefix.ink.height
        // The actual prefix width is preserved even if a font is only an approximation.
        let offset=CTLineGetOffsetForStringIndex(full.line,o.text.utf16.count,nil)
        let start=original.maxX+max(0,(offset-prefix.ink.maxX+suffix.ink.minX)*scale)-suffix.ink.minX*scale
        let baseline=original.minY-prefix.ink.minY*scale
        let right=start+suffix.ink.maxX*scale,top=baseline+suffix.ink.maxY*scale,bottom=baseline+suffix.ink.minY*scale
        guard right<=w+0.01,top<=original.maxY+0.5,bottom>=0 else{return nil}
        return .init(suffix:suffix,x:start,baseline:baseline,scale:scale)
    }
    static func renderableAppend(_ layer:ShelfEditorLayer,width w:CGFloat,height h:CGFloat)->Append? {
        guard let plan=append(layer,width:w,height:h) else{return nil}
        let destination=rect(layer.rect,width:w,height:h)
        guard plan.x+plan.suffix.ink.maxX*plan.scale<=destination.maxX+0.01,
              plan.baseline+plan.suffix.ink.minY*plan.scale>=destination.minY-0.01,
              plan.baseline+plan.suffix.ink.maxY*plan.scale<=destination.maxY+0.01 else{return nil}
        return plan
    }
    /// Measure the actual glyphs that draw() will render, not unscaled
    /// typographic advance. Detected lines may have an original ink-height
    /// calibration; measuring without it can wrongly reject short edits.
    static func requiredInk(_ layer:ShelfEditorLayer,width w:CGFloat,height h:CGFloat)->CGSize? {
        guard w>0,h>0,!layer.text.contains("\n"),!layer.text.contains("\r") else{return nil}
        let destination=rect(layer.rect,width:w,height:h)
        if layer.text.trimmingCharacters(in:.whitespaces).isEmpty {return destination.size}
        if let plan=append(layer,width:w,height:h) {
            let right=plan.x+plan.suffix.ink.maxX*plan.scale
            let bottom=plan.baseline+plan.suffix.ink.minY*plan.scale
            return CGSize(width:max(destination.width,right-destination.minX),height:max(destination.height,destination.maxY-bottom))
        }
        let size=max(2,CGFloat(layer.fontSize)*min(w,h))
        let glyph=run(layer.text,layer:layer,pointSize:size)
        guard glyph.ink.width>0,glyph.ink.height>0 else{return nil}
        var scale:CGFloat=1
        var top=glyph.ink.maxY
        if let original=layer.originalTextStyle,matchesStyle(layer,original) {
            let reference=run(original.text,layer:layer,pointSize:size)
            if reference.ink.height>0 {
                scale=CGFloat(original.rect.height)*h/reference.ink.height
                top=max(reference.ink.maxY,glyph.ink.maxY)
            }
        }
        return CGSize(width:ceil(glyph.ink.width*scale),height:ceil(max(glyph.ink.height,top-glyph.ink.minY)*scale))
    }
    static func expanded(_ layer:ShelfEditorLayer,previous:ShelfEditorLayer,width w:CGFloat,height h:CGFloat)->ShelfEditorLayer {
        if layer.kind == .text, layer.flowAlignment != nil, w > 0, h > 0 {
            var l = layer
            if let plan = flow(l, width: w, height: h, boxWidth: CGFloat(l.rect.width)*w) {
                l.rect.height = min(1-l.rect.y,max(l.rect.height,Double(ceil(plan.height)/h)))
            }
            return l
        }
        guard layer.kind == .text,layer.fitText != true,w>0,h>0,!layer.text.contains("\n"),layer.rect==previous.rect else{return layer}
        let changed=layer.text != previous.text || layer.font != previous.font || layer.bold != previous.bold || layer.fontSize != previous.fontSize || layer.tracking != previous.tracking || layer.fitText != previous.fitText
        guard changed,!layer.text.isEmpty else{return layer}
        var l=layer
        let run=run(l.text,layer:l,pointSize:CGFloat(l.fontSize)*min(w,h))
        guard run.ink.width>0,run.ink.height>0 else{return layer}
        let current=rect(l.rect,width:w,height:h)
        var desiredWidth=run.ink.width+1,desiredHeight=max(run.ink.height+1,current.height)
        if let o=l.originalTextStyle,matchesStyle(l,o),abs(l.rect.x-o.rect.x)<0.000001,abs(l.rect.y-o.rect.y)<0.000001 {
            let original=rect(o.rect,width:w,height:h)
            let originalRun=Self.run(o.text,layer:l,pointSize:CGFloat(l.fontSize)*min(w,h))
            if originalRun.ink.height>0 {
                let scale=original.height/originalRun.ink.height
                desiredWidth=max(original.width,run.ink.width*scale+1)
                desiredHeight=max(original.height,(originalRun.ink.maxY-run.ink.minY)*scale+1,run.ink.height*scale+1)
                if l.text==o.text {l.rect=o.rect;return l}
            }
            if let plan=append(l,width:w,height:h) {
                desiredWidth=max(desiredWidth,plan.x+plan.suffix.ink.maxX*plan.scale-current.minX+1)
                desiredHeight=max(desiredHeight,current.maxY-(plan.baseline+plan.suffix.ink.minY*plan.scale)+1)
            }
        }
        l.rect.width=min(1-l.rect.x,max(0.0001,Double(desiredWidth/w)))
        l.rect.height=min(1-l.rect.y,max(0.0001,Double(desiredHeight/h)))
        return l
    }
    static func draw(_ layer:ShelfEditorLayer,in r:CGRect,width w:CGFloat,height h:CGFloat,context ctx:CGContext)->Bool {
        guard !layer.text.contains("\n"),!layer.text.isEmpty else{return false}
        if let a=renderableAppend(layer,width:w,height:h){
            ctx.translateBy(x:a.x,y:a.baseline);ctx.scaleBy(x:a.scale,y:a.scale);ctx.textMatrix = .identity;ctx.textPosition = .zero;CTLineDraw(a.suffix.line,ctx);return true
        }
        let size=max(2,CGFloat(layer.fontSize)*min(w,h))
        let run=run(layer.text,layer:layer,pointSize:size)
        guard run.ink.width>0,run.ink.height>0 else{return true}
        var scale:CGFloat=1
        var baseline=r.maxY-run.ink.maxY
        if let o=layer.originalTextStyle,matchesStyle(layer,o) {
            let originalRun=Self.run(o.text,layer:layer,pointSize:size)
            if originalRun.ink.height>0 {
                let originalHeight=CGFloat(o.rect.height)*h
                scale=originalHeight/originalRun.ink.height
                if layer.fitText == true {scale *= r.height/max(0.001,originalHeight)}
                baseline=r.maxY-max(originalRun.ink.maxY,run.ink.maxY)*scale
            }
        }
        if layer.fitText == true {
            let cap=layer.originalTextStyle==nil ? CGFloat(8):scale
            scale=min(cap,min(r.width/run.ink.width,r.height/run.ink.height))
            baseline=r.midY-run.ink.midY*scale
        }
        // Fit off deliberately does not silently rescale. The editable rectangle
        // grows on text changes; at image edges excess text is clipped.
        ctx.translateBy(x:r.minX-run.ink.minX*scale,y:baseline);ctx.scaleBy(x:scale,y:scale)
        ctx.textMatrix = .identity;ctx.textPosition = .zero;CTLineDraw(run.line,ctx);return true
    }
}

/*
Adapted line-layout approach from ItsPaint, PaintKit/Codec/TextRenderer.swift.
MIT License

Copyright (c) 2026 Josh Lin

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

*/

/// Retained text layout. Measurement and committed drawing share the exact
/// same CTLine objects and baseline calculations, independent of canvas zoom.
extension ShelfNativeTextLayout {
    struct FlowLine {
        let line: CTLine
        let baseline: CGFloat
        let x: CGFloat
    }
    struct FlowPlan {
        let lines: [FlowLine]
        let height: CGFloat
        let consumedUTF16: Int
    }
    static func calibratedSize(_ layer: ShelfEditorLayer, width w: CGFloat, height h: CGFloat) -> CGFloat {
        let size = max(2, CGFloat(layer.fontSize) * min(w,h))
        guard let original = layer.originalTextStyle, matchesStyle(layer, original) else { return size }
        let reference = run(original.text, layer: layer, pointSize: size)
        guard reference.ink.height > 0 else { return size }
        return max(2, size * CGFloat(original.rect.height) * h / reference.ink.height)
    }
    static func flow(_ layer: ShelfEditorLayer, width w: CGFloat, height h: CGFloat, boxWidth: CGFloat) -> FlowPlan? {
        guard w > 0, h > 0, boxWidth >= 1, boxWidth.isFinite, layer.text.utf16.count <= 8000 else { return nil }
        let size = calibratedSize(layer, width: w, height: h)
        let font = ShelfEditRenderer.nativeFont(layer.font, bold: layer.bold, size: size)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ShelfEditRenderer.color(layer.color),
            NSAttributedString.Key(kCTKernAttributeName as String): CGFloat(layer.tracking ?? 0) * size
        ]
        let text = layer.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.isEmpty { return FlowPlan(lines: [], height: 0, consumedUTF16: 0) }
        let paragraphs = text.components(separatedBy: "\n")
        let defaultAscent = CTFontGetAscent(font), defaultDescent = CTFontGetDescent(font), defaultLeading = max(0, CTFontGetLeading(font))
        var lines: [FlowLine] = []
        var top: CGFloat = 0
        var consumed = 0
        for paragraph in paragraphs {
            if paragraph.isEmpty {
                top += max(1, ceil(defaultAscent + defaultDescent + defaultLeading))
                continue
            }
            let attributed = NSAttributedString(string: paragraph, attributes: attrs)
            let typesetter = CTTypesetterCreateWithAttributedString(attributed as CFAttributedString)
            var start = 0
            while start < attributed.length {
                let count = CTTypesetterSuggestLineBreak(typesetter, start, max(1, boxWidth - 2))
                guard count > 0, start + count <= attributed.length, lines.count < 1000 else { return nil }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                let ink = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
                let left = ink.isNull ? 0 : min(0, ink.minX)
                let right = ink.isNull ? advance : max(advance - CGFloat(CTLineGetTrailingWhitespaceWidth(line)), ink.maxX)
                let used = max(0, right - left)
                guard used <= boxWidth + 0.01 else { return nil }
                let above = max(defaultAscent, ascent, ink.isNull ? 0 : ink.maxY)
                let below = max(defaultDescent, descent, ink.isNull ? 0 : -ink.minY)
                let firstInkTop = layer.originalTextStyle != nil && lines.isEmpty && top == 0 && !ink.isEmpty && !ink.isNull
                let baseline = top + ceil(firstInkTop ? max(0,ink.maxY) : above)
                let slack = max(0, boxWidth - used)
                let offset: CGFloat = layer.flowAlignment == "center" ? slack / 2 : layer.flowAlignment == "trailing" ? slack : 0
                lines.append(FlowLine(line: line, baseline: baseline, x: offset - left))
                top = baseline + ceil(below + max(defaultLeading, leading, 0))
                start += count; consumed += count
            }
        }
        consumed += max(0, paragraphs.count - 1)
        guard consumed == text.utf16.count, top.isFinite else { return nil }
        return FlowPlan(lines: lines, height: top, consumedUTF16: consumed)
    }
    static func drawFlow(_ layer: ShelfEditorLayer, in rect: CGRect, width w: CGFloat, height h: CGFloat, context: CGContext) -> Bool {
        guard let plan = flow(layer, width: w, height: h, boxWidth: rect.width), plan.height <= rect.height + 0.01 else { return false }
        context.textMatrix = .identity
        for line in plan.lines {
            context.textPosition = CGPoint(x: rect.minX + line.x, y: rect.maxY - line.baseline)
            CTLineDraw(line.line, context)
        }
        return true
    }
}
