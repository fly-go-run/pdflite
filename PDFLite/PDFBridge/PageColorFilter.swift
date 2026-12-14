import AppKit
import CoreImage.CIFilterBuiltins

/// AppKit composites the viewport in linear RGB. Only change the on-screen colors,
/// leaving PDF content, saved thumbnails and annotation data intact.
/// https://developer.apple.com/documentation/appkit/nsview/contentfilters
@MainActor
final class PageColorFilter {
    private weak var target: NSView?
    private var applied: PageAppearance?

    func update(_ appearance: PageAppearance, on view: NSView?) {
        guard view !== target || applied != appearance else { return }
        if target !== view, applied?.theme != .original, let target {
            target.contentFilters = []
        }
        guard let view else {
            target = nil
            applied = nil
            return
        }
        if appearance.theme != .original {
            if view.layer == nil { view.wantsLayer = true }
            view.contentFilters = Self.filters(for: appearance)
        } else if view === target {
            view.contentFilters = []
        }
        target = view
        applied = appearance
    }

    static func filters(for appearance: PageAppearance) -> [CIFilter] {
        let theme = appearance.theme
        guard theme != .original else { return [] }
        let gain = pow(1 - Double(appearance.dim) / 100, 2.2)
        var filters: [CIFilter] = []
        if theme == .ink {
            let cube = CIFilter.colorCube()
            cube.cubeDimension = Float(dimension)
            cube.cubeData = nightColors
            filters.append(cube)
            if appearance.dim == 0 { return filters }
        }

        // Use the alpha column for the offset so clear pixels remain clear.
        let base: ReadingTheme = theme == .ink ? .original : theme
        let paper = linearRGB(base.paper) * gain
        let text = linearRGB(base.text) * gain
        let scale = paper - text
        let matrix = CIFilter.colorMatrix()
        matrix.rVector = CIVector(x: scale.x, y: 0, z: 0, w: text.x)
        matrix.gVector = CIVector(x: 0, y: scale.y, z: 0, w: text.y)
        matrix.bVector = CIVector(x: 0, y: 0, z: scale.z, w: text.z)
        filters.append(matrix)
        return filters
    }

    private static func components(_ rgb: NSColor) -> SIMD3<Double> {
        return SIMD3(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
    }

    private static func linear(_ value: Double) -> Double {
        let v = min(1, max(0, value))
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private static func linearRGB(_ color: NSColor) -> SIMD3<Double> {
        let c = components(color)
        return SIMD3(linear(c.x), linear(c.y), linear(c.z))
    }

    // A shared 512 KiB lookup table. Reverse the neutral axis in perceptual space, then
    // add back chroma so a red link stays red and a yellow highlight stays warm. This is
    // pixel-based: photographs also change luminance. Figure previews bypass the filter.
    private static let dimension = 32
    private static let nightColors: Data = {
        let paper = components(ReadingTheme.ink.paper)
        let ink = components(ReadingTheme.ink.text)
        let samples = (0..<dimension).map { index in
            let v = Double(index) / Double(dimension - 1)
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
        var table: [SIMD4<Float>] = []
        table.reserveCapacity(dimension * dimension * dimension)
        for b in samples {
            for g in samples {
                for r in samples {
                    let y = 0.25 * r + 0.60 * g + 0.15 * b
                    // Keep bright saturated plot strokes (notably yellow) off the dark floor.
                    let chroma = max(r, g, b) - min(r, g, b)
                    let neutral = ink + (paper - ink) * (y * (1 - 0.34 * chroma))
                    let color = neutral + (SIMD3(r, g, b) - y) * 0.72
                    table.append(SIMD4(Float(linear(color.x)), Float(linear(color.y)), Float(linear(color.z)), 1))
                }
            }
        }
        return table.withUnsafeBytes { Data($0) }
    }()
}
