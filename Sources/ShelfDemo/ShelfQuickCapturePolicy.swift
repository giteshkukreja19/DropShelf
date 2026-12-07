import Foundation

// Keep native still-image interaction separate from recording confirmation.
enum ShelfQuickCapturePolicy {
    static func legacyKeyCode(_ key: String) -> UInt32? {
        let keys: [String: UInt32] = ["a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"9":25,"7":26,"8":28,"0":29,"o":31,"u":32,"i":34,"p":35,"l":37,"j":38,"k":40,"n":45,"m":46]
        return keys[key.lowercased()]
    }
    static func arguments(mode: String, format: String, noShadow: Bool) -> [String] {
        var args = ["-x", "-t", ["png", "jpg", "tiff"].contains(format) ? format : "png"]
        switch mode {
        case "area": args += ["-i", "-s"]
        case "window":
            args += ["-i", "-w", "-W"]
            if noShadow { args.append("-o") }
        default: args += ["-D", "1", "-T", "0"]
        }
        return args
    }
}

// Stored preference values stay compatible with existing installs.
enum ShelfNotchHighlightPolicy {
    static let always = "Always Highlight While Dragging"
    static let hover = "Highlight When Hovering Over Notch"
    static let none = "No Highlighting"

    static func showsTarget(mode: String, near: Bool) -> Bool {
        near || mode == always
    }
    static func highlights(mode: String, near: Bool) -> Bool {
        mode != none && (mode == always || near)
    }
}
