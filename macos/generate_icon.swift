#!/usr/bin/env swift
// Generates a high-craft 1024x1024 macOS Sequoia/Sonoma squircle icon expressing
// Antigravity (Master levitating apex) -> Codex (Worker hexagonal dot-matrix engine)
// in the Frosted Graphite x Tailscale minimalist developer-tool aesthetic.

import AppKit
import CoreGraphics
import Foundation

func makeSquirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let x = rect.minX, y = rect.minY, w = rect.width, h = rect.height
    let r = min(radius, min(w, h) * 0.5)
    let k: CGFloat = r * 1.28

    path.move(to: CGPoint(x: x + k, y: y))
    path.addLine(to: CGPoint(x: x + w - k, y: y))
    path.addCurve(to: CGPoint(x: x + w, y: y + k),
                  control1: CGPoint(x: x + w - r * 0.35, y: y),
                  control2: CGPoint(x: x + w, y: y + r * 0.35))
    path.addLine(to: CGPoint(x: x + w, y: y + h - k))
    path.addCurve(to: CGPoint(x: x + w - k, y: y + h),
                  control1: CGPoint(x: x + w, y: y + h - r * 0.35),
                  control2: CGPoint(x: x + w - r * 0.35, y: y + h))
    path.addLine(to: CGPoint(x: x + k, y: y + h))
    path.addCurve(to: CGPoint(x: x, y: y + h - k),
                  control1: CGPoint(x: x + r * 0.35, y: y + h),
                  control2: CGPoint(x: x, y: y + h - r * 0.35))
    path.addLine(to: CGPoint(x: x, y: y + k))
    path.addCurve(to: CGPoint(x: x + k, y: y),
                  control1: CGPoint(x: x, y: y + r * 0.35),
                  control2: CGPoint(x: x + r * 0.35, y: y))
    path.closeSubpath()
    return path
}

struct HexNode {
    let pt: CGPoint
    let r: CGFloat
    let color: (CGFloat, CGFloat, CGFloat, CGFloat)
    let glow: Bool
}

func renderMasterWorkerIcon(outputPath: String) throws {
    let size = 1024
    let fSize = CGFloat(size)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil, width: size, height: size,
        bitsPerComponent: 8, bytesPerRow: size * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fatalError("CGContext failed") }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: fSize, height: fSize))

    // Apple HIG optical grid: 824x824 centered inside 1024x1024
    let inset: CGFloat = 100
    let card = CGRect(x: inset, y: inset, width: fSize - inset * 2, height: fSize - inset * 2)
    let squircle = makeSquirclePath(in: card, radius: 186)

    // 1. Studio ambient drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -20), blur: 40,
                  color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(red: 0.051, green: 0.067, blue: 0.094, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip inside Frosted Graphite squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Metallic obsidian-slate vertical gradient (CG y=0 is bottom, y=1024 is top)
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.043, green: 0.055, blue: 0.082, alpha: 1.0), // bottom #0b0e15
            CGColor(red: 0.071, green: 0.090, blue: 0.129, alpha: 1.0), // mid    #121721
            CGColor(red: 0.114, green: 0.141, blue: 0.196, alpha: 1.0), // top    #1d2432
        ] as CFArray,
        locations: [0.0, 0.56, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad,
                           start: CGPoint(x: 512, y: card.minY),
                           end: CGPoint(x: 512, y: card.maxY),
                           options: [])

    // Subtle top Antigravity electric-blue aura
    let upperAura = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.231, green: 0.510, blue: 0.965, alpha: 0.28),
            CGColor(red: 0.231, green: 0.510, blue: 0.965, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(upperAura,
                           startCenter: CGPoint(x: 512, y: 740), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 710), endRadius: 360, options: [])

    // Subtle lower-right Codex cyan/emerald telemetry aura
    let lowerAura = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.063, green: 0.725, blue: 0.506, alpha: 0.16),
            CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.08),
            CGColor(red: 0.063, green: 0.725, blue: 0.506, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 0.45, 1.0]
    )!
    ctx.drawRadialGradient(lowerAura,
                           startCenter: CGPoint(x: 580, y: 310), startRadius: 0,
                           endCenter: CGPoint(x: 540, y: 340), endRadius: 340, options: [])

    // 3. Architectural orbital framing rings uniting Master (top) and Worker (bottom)
    let workerCenter = CGPoint(x: 512, y: 374)
    for (rad, alpha, dash) in [
        (CGFloat(226), CGFloat(0.11), nil as [CGFloat]?),
        (CGFloat(176), CGFloat(0.14), [8, 10] as [CGFloat]?),
    ] {
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.75, green: 0.85, blue: 0.98, alpha: alpha))
        ctx.setLineWidth(2.4)
        if let d = dash { ctx.setLineDash(phase: 0, lengths: d) }
        ctx.addEllipse(in: CGRect(x: workerCenter.x - rad, y: workerCenter.y - rad, width: rad * 2, height: rad * 2))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // 4. Master -> Worker Orchestration Conduit (downward telemetry command beam)
    ctx.saveGState()
    let beamGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.85), // bottom at worker
            CGColor(red: 0.376, green: 0.647, blue: 0.980, alpha: 0.95), // mid
            CGColor(red: 0.930, green: 0.965, blue: 1.000, alpha: 0.95), // top at apex
        ] as CFArray,
        locations: [0.0, 0.5, 1.0]
    )!
    let beamRect = CGRect(x: 509.5, y: 458, width: 5.0, height: 196)
    ctx.addRect(beamRect)
    ctx.clip()
    ctx.drawLinearGradient(beamGrad,
                           start: CGPoint(x: 512, y: 458),
                           end: CGPoint(x: 512, y: 654), options: [])
    ctx.restoreGState()

    // Fine directional telemetry chevron ticks along the conduit (Master -> Worker flow)
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 0.56, green: 0.82, blue: 1.0, alpha: 0.55))
    ctx.setLineWidth(3.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for ty in [CGFloat(598), CGFloat(556)] {
        ctx.move(to: CGPoint(x: 496, y: ty + 10))
        ctx.addLine(to: CGPoint(x: 512, y: ty - 4))
        ctx.addLine(to: CGPoint(x: 528, y: ty + 10))
        ctx.strokePath()
    }
    ctx.restoreGState()

    // 5. LOWER WORKER ELEMENT: Codex Precision Hexagonal Dot-Matrix Core (Tailscale-inspired)
    // Axial hex coordinates (radius 2 -> 19 nodes)
    let spacing: CGFloat = 78.0
    var nodes: [HexNode] = []
    let hexOffsets: [(Int, Int)] = [
        (0, 0),
        (1, 0), (0, 1), (-1, 1), (-1, 0), (0, -1), (1, -1),
        (2, 0), (1, 1), (0, 2), (-1, 2), (-2, 2), (-2, 1),
        (-2, 0), (-1, -1), (0, -2), (1, -2), (2, -2), (2, -1),
    ]
    for (q, r) in hexOffsets {
        let px = workerCenter.x + spacing * (CGFloat(q) * sqrt(3.0) / 2.0)
        let py = workerCenter.y + spacing * (CGFloat(r) + CGFloat(q) * 0.5)
        let ring = max(abs(q), abs(r), abs(q + r))

        // Color hierarchy: left muted slate-silver (Tailscale contrast), center electric blue, right ice-cyan, bottom-right emerald heartbeat!
        let col: (CGFloat, CGFloat, CGFloat, CGFloat)
        let glow: Bool
        let nodeR: CGFloat
        if q == 1 && r == -2 {
            // Signature emerald live heartbeat node (#10b981)
            col = (0.098, 0.855, 0.610, 1.0)
            glow = true
            nodeR = 19.5
        } else if q == 0 && r == 0 {
            // Core worker anchor (bright electric blue)
            col = (0.290, 0.620, 0.995, 1.0)
            glow = true
            nodeR = 20.5
        } else if q > 0 {
            // Active execution right wing (ice cyan #38bdf8)
            col = (0.310, 0.830, 0.995, ring == 1 ? 0.98 : 0.90)
            glow = (ring == 1 || (q == 2 && r == -1))
            nodeR = ring == 1 ? 18.0 : 16.5
        } else if q == 0 {
            // Central axis (electric blue #3b82f6)
            col = (0.250, 0.575, 0.990, ring == 1 ? 0.98 : 0.88)
            glow = (ring == 1)
            nodeR = ring == 1 ? 18.0 : 16.5
        } else {
            // Left structural balance (Tailscale muted cool slate-silver #64748b)
            col = (0.430, 0.505, 0.615, ring == 1 ? 0.82 : 0.62)
            glow = false
            nodeR = ring == 1 ? 16.5 : 15.0
        }
        nodes.append(HexNode(pt: CGPoint(x: px, y: py), r: nodeR, color: col, glow: glow))
    }

    // Draw crisp geometric mesh lines connecting adjacent hex nodes
    ctx.setLineCap(.round)
    for i in 0..<nodes.count {
        for j in (i + 1)..<nodes.count {
            let a = nodes[i], b = nodes[j]
            let d = hypot(a.pt.x - b.pt.x, a.pt.y - b.pt.y)
            if d < spacing * 1.12 {
                let bothActive = a.color.2 > 0.75 && b.color.2 > 0.75
                if bothActive {
                    ctx.setStrokeColor(CGColor(red: 0.30, green: 0.72, blue: 0.99, alpha: 0.44))
                    ctx.setLineWidth(3.2)
                } else {
                    ctx.setStrokeColor(CGColor(red: 0.52, green: 0.62, blue: 0.76, alpha: 0.22))
                    ctx.setLineWidth(2.4)
                }
                ctx.move(to: a.pt)
                ctx.addLine(to: b.pt)
                ctx.strokePath()
            }
        }
    }

    // Draw hex nodes
    for n in nodes {
        if n.glow {
            let halo = CGGradient(
                colorsSpace: cs,
                colors: [
                    CGColor(red: n.color.0, green: n.color.1, blue: n.color.2, alpha: 0.44),
                    CGColor(red: n.color.0, green: n.color.1, blue: n.color.2, alpha: 0.0),
                ] as CFArray,
                locations: [0.0, 1.0]
            )!
            ctx.drawRadialGradient(halo, startCenter: n.pt, startRadius: 0,
                                   endCenter: n.pt, endRadius: n.r * 2.8, options: [])
        }
        ctx.setFillColor(CGColor(red: n.color.0, green: n.color.1, blue: n.color.2, alpha: n.color.3))
        ctx.fillEllipse(in: CGRect(x: n.pt.x - n.r, y: n.pt.y - n.r, width: n.r * 2, height: n.r * 2))
    }

    // 6. UPPER MASTER ELEMENT: Antigravity Levitating Delta Apex (Commanding & Weightless)
    // Elevated orbital halo arc above the apex
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 0.72, green: 0.87, blue: 1.0, alpha: 0.40))
    ctx.setLineWidth(5.5)
    ctx.setLineCap(.round)
    ctx.addArc(center: CGPoint(x: 512, y: 696), radius: 138,
               startAngle: CGFloat(38) * .pi / 180.0,
               endAngle: CGFloat(142) * .pi / 180.0,
               clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // Soft bloom behind Antigravity apex
    let apexBloom = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 0.42),
            CGColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(apexBloom,
                           startCenter: CGPoint(x: 512, y: 716), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 716), endRadius: 185, options: [])

    // Sleek rounded-cap architectural Antigravity chevron stroke (Apple hardware craft)
    let strokePath = CGMutablePath()
    strokePath.move(to: CGPoint(x: 394, y: 632))
    strokePath.addLine(to: CGPoint(x: 512, y: 774))
    strokePath.addLine(to: CGPoint(x: 630, y: 632))
    let chevron = strokePath.copy(strokingWithWidth: 42.0, lineCap: .round, lineJoin: .round, miterLimit: 4)

    ctx.saveGState()
    ctx.addPath(chevron)
    ctx.clip()
    let apexGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 0.220, green: 0.560, blue: 0.990, alpha: 1.0), // lower wings electric blue
            CGColor(red: 0.640, green: 0.855, blue: 1.000, alpha: 1.0), // mid ice sky
            CGColor(red: 0.960, green: 0.985, blue: 1.000, alpha: 1.0), // peak luminous ice-white
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(apexGrad,
                           start: CGPoint(x: 512, y: 618),
                           end: CGPoint(x: 512, y: 794), options: [])
    ctx.restoreGState()

    // Levitating master core diamond/dot nestled inside the Antigravity apex
    let masterDot = CGPoint(x: 512, y: 656)
    ctx.setFillColor(CGColor(red: 0.95, green: 0.98, blue: 1.0, alpha: 0.98))
    ctx.fillEllipse(in: CGRect(x: masterDot.x - 15, y: masterDot.y - 15, width: 30, height: 30))

    // 7. Top specular glass sheen
    let sheen = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.085),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(sheen,
                           start: CGPoint(x: 512, y: card.maxY),
                           end: CGPoint(x: 512, y: card.maxY - 210), options: [])
    ctx.restoreGState()

    // Outer ultra-fine glass rim
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(red: 0.78, green: 0.88, blue: 1.0, alpha: 0.22))
    ctx.setLineWidth(3.0)
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImg = ctx.makeImage(),
          let pngData = NSBitmapImageRep(cgImage: cgImg).representation(using: .png, properties: [:]) else {
        fatalError("Failed to write PNG")
    }
    let outURL = URL(fileURLWithPath: outputPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try pngData.write(to: outURL)
    print("Generated Master-Worker Icon: \(outputPath) (\(pngData.count) bytes)")
}

let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "macos/assets/AppIcon-1024.png"
try renderMasterWorkerIcon(outputPath: outPath)
