import CoreGraphics
import ImageIO
import Foundation
import UniformTypeIdentifiers

@main
struct IconTool {
    static func main() throws {
        let types = ["icp4","ic11","icp5","ic12","ic07","ic13","ic08","ic14","ic09","ic10"]
        func block(_ type: String, _ data: Data) -> Data {
            var length = UInt32(data.count + 8).bigEndian
            return Data(type.utf8) + withUnsafeBytes(of: &length) { Data($0) } + data
        }
        var chunks = Data()
        var index = 0
        let rgb = CGColorSpaceCreateDeviceRGB()
        for size in [16,32,128,256,512] {
            for scale in [1,2] {
                let n = size * scale
                let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n*4,
                                    space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.scaleBy(x: CGFloat(n)/1024, y: CGFloat(n)/1024)
                let base = CGPath(roundedRect: CGRect(x: 92, y: 92, width: 840,height: 840),
                                  cornerWidth: 190, cornerHeight: 190, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width:0,height:-14), blur:36, color:CGColor(gray:0.12,alpha:0.28))
                ctx.addPath(base)
                ctx.setFillColor(CGColor(red:0.12,green:0.35,blue:0.8,alpha:1))
                ctx.fillPath()
                ctx.restoreGState()
                ctx.addPath(base)
                ctx.clip()
                let grad = CGGradient(colorsSpace: rgb, colors: [CGColor(red:0.32,green:0.61,blue:1,alpha:1),
                    CGColor(red:0.04,green:0.25,blue:0.81,alpha:1)] as CFArray, locations: [0,1])!
                ctx.drawLinearGradient(grad,start:CGPoint(x:300,y:930),end:CGPoint(x:770,y:92),options:[])
                for i in 0...2 {
                    let card = CGPath(roundedRect: CGRect(x:215+68*i,y:423-82*i,width:452,height:318),
                                      cornerWidth:58,cornerHeight:58,transform:nil)
                    ctx.addPath(card)
                    ctx.setFillColor(CGColor(gray:1,alpha:[0.4,0.64,1][i]))
                    ctx.fillPath()
                }
                ctx.setFillColor(CGColor(red:0.18,green:0.43,blue:0.95,alpha:1))
                for i in 0...2 {ctx.fillEllipse(in:CGRect(x:394+i*48,y:505,width:28,height:28))}
                let out = "work/AppIcon.iconset/icon_\(size)x\(size)" + (scale==2 ? "@2x":"") + ".png"
                let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath:out) as CFURL,UTType.png.identifier as CFString,1,nil)!
                CGImageDestinationAddImage(dst,ctx.makeImage()!,nil)
                precondition(CGImageDestinationFinalize(dst))
                chunks.append(block(types[index], try Data(contentsOf: URL(fileURLWithPath: out))))
                index += 1
            }
        }
        let result = block("icns",chunks)
        try result.write(to: URL(fileURLWithPath:"work/AppIcon.icns"))
        guard let src = CGImageSourceCreateWithData(result as CFData,nil), CGImageSourceGetCount(src) >= 5,
              CGImageSourceCreateImageAtIndex(src,0,nil) != nil else { exit(1) }
    }
}
