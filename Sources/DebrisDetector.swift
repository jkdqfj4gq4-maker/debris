import Accelerate
import CoreGraphics
import CoreVideo
import Foundation

/// One speck found in a camera frame. Coordinates are normalized to the camera image
/// (0...1, origin top-left, landscape sensor orientation).
struct Detection {
    var center: CGPoint
    var radius: CGFloat      // normalized by image width
    var strength: Float      // mean brightness difference vs. the floor around it
}

struct DetectorSettings {
    var threshold: Int = 20  // how different from the floor (0-255 brightness) a pixel must be
    var maxSize: Int = 28    // biggest speck, in working pixels (half the camera resolution)
    var minArea: Int = 4     // smallest blob (in working pixels) that counts
    var polarity: Int = 0    // -1 = only darker than the floor, 0 = both, 1 = only lighter
    var exclude: CGRect? = nil   // normalized camera-image area to ignore completely (the vacuum)
}

struct DetectionResult {
    var detections: [Detection] = []
    var tooNoisy = false
    var milliseconds = 0.0
    var blobs = 0            // blobs of the right size
    var rejectedBusy = 0     // ...thrown out because the floor around them was also busy
    var rejectedCrowded = 0  // ...thrown out because tons of other blobs were right next to them
}

/// Finds small spots that differ from the local floor: brightness (Y plane) at half resolution,
/// minus a box-blurred copy, thresholded, then grouped into blobs. CPU + Accelerate only.
final class DebrisDetector {
    private var small: [UInt8] = []
    private var smooth: [UInt8] = []
    private var blurred: [UInt8] = []
    private var mask: [UInt8] = []
    private var stack: [Int] = []
    var crowdRadius = 60.0   // working pixels
    var crowdLimit = 6       // more neighbors than this = texture or an object, not trash
    var busyLimit = 0.10   // max share of the ring around a speck that may also be flagged

    func detect(_ pb: CVPixelBuffer, settings s: DetectorSettings) -> DetectionResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var result = DetectionResult()

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) > 0,
              let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return result }

        let srcW = CVPixelBufferGetWidthOfPlane(pb, 0)
        let srcH = CVPixelBufferGetHeightOfPlane(pb, 0)
        let srcRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = srcW / 2, h = srcH / 2, n = w * h
        guard n > 0 else { return result }
        if small.count != n {
            small = [UInt8](repeating: 0, count: n)
            smooth = [UInt8](repeating: 0, count: n)
            blurred = [UInt8](repeating: 0, count: n)
            mask = [UInt8](repeating: 0, count: n)
        }
        var kernel = min(max(s.maxSize * 2 + 1, 15), 81)
        if kernel % 2 == 0 { kernel += 1 }

        // 1) half-resolution brightness + blurred copy of it
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base),
                                height: vImagePixelCount(srcH), width: vImagePixelCount(srcW), rowBytes: srcRow)
        var ok = true
        small.withUnsafeMutableBytes { sp in
            smooth.withUnsafeMutableBytes { tp in
                blurred.withUnsafeMutableBytes { bp in
                    var a = vImage_Buffer(data: sp.baseAddress, height: vImagePixelCount(h),
                                          width: vImagePixelCount(w), rowBytes: w)
                    var t = vImage_Buffer(data: tp.baseAddress, height: vImagePixelCount(h),
                                          width: vImagePixelCount(w), rowBytes: w)
                    var b = vImage_Buffer(data: bp.baseAddress, height: vImagePixelCount(h),
                                          width: vImagePixelCount(w), rowBytes: w)
                    let none = vImage_Error(kvImageNoError)
                    if vImageScale_Planar8(&src, &a, nil, vImage_Flags(kvImageNoFlags)) != none { ok = false; return }
                    // 3x3 blur takes out single-pixel camera noise
                    if vImageBoxConvolve_Planar8(&a, &t, nil, 0, 0, 3, 3, 0, vImage_Flags(kvImageEdgeExtend)) != none { ok = false; return }
                    // big blur = what the floor "should" look like here
                    if vImageBoxConvolve_Planar8(&a, &b, nil, 0, 0, UInt32(kernel), UInt32(kernel), 0,
                                                 vImage_Flags(kvImageEdgeExtend)) != none { ok = false }
                }
            }
        }
        guard ok else { return result }

        // 2) threshold the difference, 3) group into blobs
        let t = s.threshold
        let margin = 6
        var flagged = 0
        var found: [Detection] = []

        smooth.withUnsafeBufferPointer { sp in
            blurred.withUnsafeBufferPointer { bp in
                mask.withUnsafeMutableBufferPointer { mp in
                    for i in 0..<n {
                        let d = Int(sp[i]) - Int(bp[i])
                        let hit: Bool
                        switch s.polarity {
                        case -1: hit = d < -t
                        case 1: hit = d > t
                        default: hit = d > t || d < -t
                        }
                        if hit { mp[i] = 1; flagged += 1 } else { mp[i] = 0 }
                    }
                    if let ex = s.exclude {          // the masked-out area (vacuum) never counts
                        let ex0 = max(0, Int(ex.minX * CGFloat(w))), ex1 = min(w - 1, Int(ex.maxX * CGFloat(w)))
                        let ey0 = max(0, Int(ex.minY * CGFloat(h))), ey1 = min(h - 1, Int(ex.maxY * CGFloat(h)))
                        if ex0 <= ex1 && ey0 <= ey1 {
                            for yy in ey0...ey1 {
                                for xx in ex0...ex1 where mp[yy * w + xx] != 0 {
                                    mp[yy * w + xx] = 0
                                    flagged -= 1
                                }
                            }
                        }
                    }
                    if flagged > n / 12 { return }   // way too much: carpet pattern or lighting change

                    // clear the border, where the blur is unreliable
                    for y in 0..<h {
                        let edgeRow = y < margin || y >= h - margin
                        for x in 0..<w where edgeRow || x < margin || x >= w - margin {
                            mp[y * w + x] = 0
                        }
                    }

                    var comps = 0
                    scan: for y in margin..<(h - margin) {
                        for x in margin..<(w - margin) {
                            let start = y * w + x
                            if mp[start] != 1 { continue }
                            comps += 1
                            if comps > 1500 { break scan }
                            stack.removeAll(keepingCapacity: true)
                            stack.append(start)
                            mp[start] = 2
                            var minX = x, maxX = x, minY = y, maxY = y
                            var area = 0, sum = 0
                            while let cur = stack.popLast() {
                                let cx = cur % w, cy = cur / w
                                area += 1
                                sum += abs(Int(sp[cur]) - Int(bp[cur]))
                                if cx < minX { minX = cx }
                                if cx > maxX { maxX = cx }
                                if cy < minY { minY = cy }
                                if cy > maxY { maxY = cy }
                                for dy in -1...1 {
                                    let ny = cy + dy
                                    if ny < 0 || ny >= h { continue }
                                    for dx in -1...1 {
                                        let nx = cx + dx
                                        if nx < 0 || nx >= w { continue }
                                        let ni = ny * w + nx
                                        if mp[ni] == 1 { mp[ni] = 2; stack.append(ni) }
                                    }
                                }
                            }
                            let bw = maxX - minX + 1, bh = maxY - minY + 1
                            if area >= s.minArea && max(bw, bh) <= s.maxSize {
                                result.blobs += 1
                                // a real speck sits on quiet floor: look at the ring around it
                                let pad = max(5, max(bw, bh))
                                let x0 = max(0, minX - pad), x1 = min(w - 1, maxX + pad)
                                let y0 = max(0, minY - pad), y1 = min(h - 1, maxY + pad)
                                var near = 0
                                for yy in y0...y1 {
                                    let row = yy * w
                                    for xx in x0...x1 where mp[row + xx] != 0 { near += 1 }
                                }
                                near -= area
                                let rectArea = (x1 - x0 + 1) * (y1 - y0 + 1)
                                if Double(near) / Double(rectArea) > busyLimit {
                                    result.rejectedBusy += 1
                                } else {
                                    found.append(Detection(
                                        center: CGPoint(x: (CGFloat(minX) + CGFloat(bw) / 2) / CGFloat(w),
                                                        y: (CGFloat(minY) + CGFloat(bh) / 2) / CGFloat(h)),
                                        radius: CGFloat(max(bw, bh)) / 2 / CGFloat(w),
                                        strength: Float(sum) / Float(area)))
                                }
                            }
                        }
                    }
                }
            }
        }

        if flagged > n / 12 {
            result.tooNoisy = true
        } else {
            // lots of "specks" packed together = carpet texture or an object, not loose trash
            var kept: [Detection] = []
            let r2 = crowdRadius * crowdRadius
            let fw = Double(w), fh = Double(h)
            for (i, d) in found.enumerated() {
                var neighbors = 0
                for (j, e) in found.enumerated() where j != i {
                    let dx = Double(d.center.x - e.center.x) * fw
                    let dy = Double(d.center.y - e.center.y) * fh
                    if dx * dx + dy * dy < r2 { neighbors += 1 }
                }
                if neighbors > crowdLimit { result.rejectedCrowded += 1 } else { kept.append(d) }
            }
            result.detections = Array(kept.sorted { $0.strength > $1.strength }.prefix(80))
        }
        result.milliseconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        return result
    }
}

/// Only shows a speck once it has been seen in a few frames in a row, so flickers don't count.
final class SpeckTracker {
    private struct Track { var det: Detection; var hits: Int; var misses: Int }
    private var tracks: [Track] = []
    var matchDistance: CGFloat = 0.015   // fraction of image width
    var confirmHits = 4

    func update(_ dets: [Detection], aspect: CGFloat) -> [Detection] {
        var used = Set<Int>()
        for ti in tracks.indices {
            var best = -1
            var bestDist = matchDistance
            for (di, d) in dets.enumerated() where !used.contains(di) {
                let dx = d.center.x - tracks[ti].det.center.x
                let dy = (d.center.y - tracks[ti].det.center.y) * aspect
                let dist = (dx * dx + dy * dy).squareRoot()
                if dist < bestDist { bestDist = dist; best = di }
            }
            if best >= 0 {
                used.insert(best)
                tracks[ti].det = dets[best]
                tracks[ti].hits += 1
                tracks[ti].misses = 0
            } else {
                tracks[ti].misses += 1
            }
        }
        for (di, d) in dets.enumerated() where !used.contains(di) {
            tracks.append(Track(det: d, hits: 1, misses: 0))
        }
        let need = confirmHits
        tracks.removeAll { ($0.hits < need && $0.misses > 1) || $0.misses > 4 }
        if tracks.count > 300 { tracks.removeFirst(tracks.count - 300) }
        return tracks.filter { $0.hits >= need && $0.misses <= 1 }.map { $0.det }
    }

    func reset() { tracks.removeAll() }
}
