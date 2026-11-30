// Writes tiny real samples of the iPhone image formats ImageIO can encode, plus a two-page PDF.
// Usage: swift Tests/make-iphone-fixtures.swift Tests/fixtures/iphone
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func image(_ hue: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: hue, green: 0.4, blue: 1 - hue, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 4, y: 4, width: 10, height: 8))
    return ctx.makeImage()!
}
func write(_ name: String, _ type: String, frames: Int = 1) {
    let url = dir.appendingPathComponent(name)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, frames, nil) else {
        print("cannot encode \(name)"); return
    }
    for i in 0..<frames { CGImageDestinationAddImage(dest, image(CGFloat(i) / CGFloat(max(1, frames))), nil) }
    print(name, CGImageDestinationFinalize(dest) ? "ok" : "FAILED")
}
write("sample.heic", "public.heic")
write("sample.heif", "public.heif")
write("sample.heics", "public.heics", frames: 3)
write("sample.jpeg", "public.jpeg")
write("sample.png", "public.png")
write("sample.tiff", "public.tiff")
write("sample.gif", "com.compuserve.gif", frames: 2)
write("sample.avif", "public.avif")
write("sample.dng", "com.adobe.raw-image")
// A scanned document: two pages, like VisionKit's scanner hands over.
var box = CGRect(x: 0, y: 0, width: 200, height: 260)
let pdf = CGContext(dir.appendingPathComponent("sample.pdf") as CFURL, mediaBox: &box, nil)!
for page in 0..<2 {
    pdf.beginPDFPage(nil)
    pdf.draw(image(CGFloat(page)), in: CGRect(x: 20, y: 20, width: 160, height: 120))
    pdf.endPDFPage()
}
pdf.closePDF()
print("sample.pdf ok")
// A Portrait photo: HEIC with a disparity map and a portrait effects matte, as the iPhone camera stores them.
do {
    let url = dir.appendingPathComponent("sample-portrait.heic")
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.heic" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image(0.3), nil)
    let w = 16, h = 12
    var disparity = Data(count: w * h * 2)
    disparity.withUnsafeMutableBytes { p in
        for i in 0..<(w * h) { p.storeBytes(of: Float16(Float(i % w) / Float(w)), toByteOffset: i * 2, as: Float16.self) }
    }
    let depthInfo: [CFString: Any] = [
        kCGImageAuxiliaryDataInfoData: disparity,
        kCGImageAuxiliaryDataInfoDataDescription: ["Width": w, "Height": h, "BytesPerRow": w * 2, "PixelFormat": 0x68646973]]  // 'hdis'
    CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeDisparity, depthInfo as CFDictionary)
    let matte = Data((0..<(w * h)).map { UInt8($0 % w > w / 2 ? 255 : 0) })
    let matteInfo: [CFString: Any] = [
        kCGImageAuxiliaryDataInfoData: matte,
        kCGImageAuxiliaryDataInfoDataDescription: ["Width": w, "Height": h, "BytesPerRow": w, "PixelFormat": 0x4C303038]]  // 'L008'
    CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypePortraitEffectsMatte, matteInfo as CFDictionary)
    print("sample-portrait.heic", CGImageDestinationFinalize(dest) ? "ok" : "FAILED")
}
