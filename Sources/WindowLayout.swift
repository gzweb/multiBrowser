import AppKit

/// Chrome window coordinates use points measured from the top of the primary
/// screen. Secondary screens may legitimately have negative origins.
struct WindowBox: Codable, Equatable {
    var left, top, width, height: Int
    var right: Int { left + width }
    var bottom: Int { top + height }
    var valid: Bool {
        (-1_000_000...1_000_000).contains(left) && (-1_000_000...1_000_000).contains(top) &&
            (1...100_000).contains(width) && (1...100_000).contains(height)
    }
    var bounds: [String:Int] { ["left":left,"top":top,"width":width,"height":height] }
    func intersection(_ other: Self) -> Int {
        max(0,min(right,other.right)-max(left,other.left)) * max(0,min(bottom,other.bottom)-max(top,other.top))
    }
    func fitted(in area: Self) -> Self {
        let w = min(area.width,width), h = min(area.height,height)
        return Self(left:min(max(left,area.left),area.right-w),top:min(max(top,area.top),area.bottom-h),width:w,height:h)
    }
    func recovered(_ areas: [Self]) -> Self {
        guard let first = areas.first else { return self }
        let best = areas.dropFirst().reduce(first) { intersection($1) > intersection($0) ? $1 : $0 }
        if intersection(best) == 0 {
            return Self(left:best.left+max(0,(best.width-width)/2),top:best.top+max(0,(best.height-height)/2),
                        width:width,height:height).fitted(in:best)
        }
        return fitted(in:best)
    }
    func near(_ other: Self) -> Bool {
        abs(left-other.left) <= 3 && abs(top-other.top) <= 3 &&
        abs(width-other.width) <= 3 && abs(height-other.height) <= 3
    }
}

struct WindowScreens {
    let areas: [WindowBox]
    let current: Int
    @MainActor static func desktop() -> WindowScreens {
        let screens = NSScreen.screens
        let ceiling = screens.first?.frame.maxY ?? 0
        let rects = screens.map { display -> WindowBox in
            let f = display.visibleFrame
            return WindowBox(left:Int(ceil(f.minX)),top:Int(ceil(ceiling-f.maxY)),
                             width:Int(floor(f.width)),height:Int(floor(f.height)))
        }
        let current = screens.firstIndex(where: { $0 == NSScreen.main }) ?? 0
        return WindowScreens(areas:rects,current:current)
    }
}

enum TileStyle: String, Codable {
    case smart, two, four, six, nine, cascade, main, custom
}

struct TilePlan: Codable, Equatable {
    var style: TileStyle = .smart
    var columns = 2
    var rows = 2
    var gap = 8
    // -2 distributes across screens, -1 follows the active screen.
    var display = -1

    func validate() throws {
        guard (1...10).contains(columns), (1...10).contains(rows), (0...40).contains(gap),
              (-2...127).contains(display) else { throw Notice("布局参数无效，请检查行数、列数和间距。") }
    }
    func frames(count: Int, on desktop: WindowScreens) throws -> [WindowBox] {
        try validate()
        guard count > 0 else { return [] }
        guard !desktop.areas.isEmpty, desktop.areas.allSatisfy(\.valid) else { throw Notice("没有可用的显示区域。") }
        let target = display == -1 ? desktop.current : display
        let screens = display == -2 ? desktop.areas : [desktop.areas[desktop.areas.indices.contains(target) ? target : 0]]
        var frames: [WindowBox] = []
        for (index,area) in screens.enumerated() {
            let n = count / screens.count + (index < count % screens.count ? 1 : 0)
            guard n > 0 else { continue }
            let g = min(gap,min(area.width,area.height)/24)
            let box = WindowBox(left:area.left+g,top:area.top+g,width:area.width-2*g,height:area.height-2*g)
            switch style {
            case .cascade:
                let step = min(34, min(box.width,box.height)/max(2*n,1))
                let w = max(1,box.width-step*(n-1)), h = max(1,box.height-step*(n-1))
                for i in 0..<n { frames.append(WindowBox(left:box.left+i*step,top:box.top+i*step,width:w,height:h)) }
            case .main where n > 1:
                let sideCols = (n+2)/4
                let w = (box.width-g) * (sideCols == 1 ? 60 : 48) / 100
                frames.append(WindowBox(left:box.left,top:box.top,width:w,height:box.height))
                let side = WindowBox(left:box.left+w+g,top:box.top,width:box.width-w-g,height:box.height)
                frames += grid(n-1, in:side, columns:sideCols,rows:(n+sideCols-2)/sideCols,gap:g)
            default:
                var c: Int, r: Int
                switch style {
                case .two: (c,r) = (2,1)
                case .four: (c,r) = (2,2)
                case .six: (c,r) = (3,2)
                case .nine: (c,r) = (3,3)
                case .custom: (c,r) = (columns,rows)
                default:
                    c = Int(ceil(sqrt(Double(n))))
                    r = (n+c-1)/c
                }
                if style != .custom && area.height > area.width { swap(&c,&r) }
                // Extra windows get additional rows rather than overlapping.
                r = max(r,(n+c-1)/c)
                frames += grid(n,in:box,columns:c,rows:r,gap:g)
            }
        }
        guard frames.allSatisfy(\.valid) else { throw Notice("布局空间不足，请减小间距或减少行列数。") }
        return frames
    }
    private func grid(_ count: Int, in box: WindowBox, columns: Int, rows: Int, gap: Int) -> [WindowBox] {
        let w = box.width-(columns-1)*gap, h = box.height-(rows-1)*gap
        return (0..<count).map { i in
            let x = i % columns, y = i / columns
            return WindowBox(left:box.left+x*w/columns+x*gap,top:box.top+y*h/rows+y*gap,
                             width:(x+1)*w/columns-x*w/columns,height:(y+1)*h/rows-y*h/rows)
        }
    }
}

struct WindowOptions: Codable, Equatable {
    var plan = TilePlan()
    var remember = true
    var autoArrange = false
    var floatingBar = true
    var pinned = true
    var collapsed = false
    var badges = true
    var dock = true
    var shortcuts = true
    var modifier = "option"
    // Nine running slots, manager, arrange, minimize, restore.
    var keys = Array("1234567890GMR").map(String.init)
    func validate() throws {
        try plan.validate()
        let enabled = keys.filter { !$0.isEmpty }
        guard ["option","controlOption","optionCommand","controlShift","controlCommand"].contains(modifier),
              keys.count == 13, enabled.allSatisfy({ $0.count == 1 && "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".contains($0) }),
              Set(enabled).count == enabled.count else { throw Notice("快捷键不能重复，请选择其他按键或停用冲突项。") }
    }
}

struct SavedWindow: Codable, Equatable {
    let frame: WindowBox
    let baseWidth, baseHeight: Int
    func restored(for fp: BrowserFingerprint, screens: [WindowBox]) -> WindowBox {
        var result = frame
        if baseWidth != fp.width || baseHeight != fp.height {
            result.width = fp.width
            result.height = fp.height
        }
        return result.recovered(screens)
    }
}

struct WindowSnapshot: Equatable {
    let id: Int
    let frame: WindowBox
    let state: String
}

enum WindowCommand: String, Decodable {
    case arrange, minimize, restore, undo, remember, reset
}
