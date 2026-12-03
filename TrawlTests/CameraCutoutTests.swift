//
//  CameraCutoutTests.swift
//  TrawlTests
//
//  The folded iPhone Duo has no Dynamic Island: its outer screen has a round
//  camera in the top-right corner, and a short safe area, so the old "safe area
//  >= 59" rule gave it plain banners. Unfolded, it has no cutout to grow from.
//

import CoreGraphics
import Testing
@testable import Trawl

@MainActor
@Suite("Camera cutout detection")
struct CameraCutoutTests {

    @Test("The folded Duo's outer screen grows banners from its corner camera")
    func foldedDuoIsAPunchHole() {
        let cutout = CameraCutout.detect(screenSize: CGSize(width: 466, height: 678), safeAreaTop: 20)
        #expect(cutout == .punchHole(CameraCutout.duoPunchHole))
        #expect(cutout?.top == CameraCutout.duoPunchHole.minY)
        #expect(cutout?.collapsedSize == CameraCutout.duoPunchHole.size)
    }

    @Test("The unfolded Duo has no cutout, so it keeps the plain banner")
    func unfoldedDuoHasNone() {
        #expect(CameraCutout.detect(screenSize: CGSize(width: 951, height: 669), safeAreaTop: 24) == nil)
    }

    @Test("A Dynamic Island phone still gets the centred pill")
    func islandPhone() {
        let cutout = CameraCutout.detect(screenSize: CGSize(width: 402, height: 874), safeAreaTop: 62)
        #expect(cutout == .island(topOffset: 14))
        #expect(cutout?.centreX(progress: 0, in: 402) == 201)
        #expect(cutout?.centreX(progress: 1, in: 402) == 201)
    }

    @Test("A corner camera's banner starts on the camera and ends centred")
    func punchHoleSlidesToTheMiddle() {
        let cutout = CameraCutout.punchHole(CameraCutout.duoPunchHole)
        #expect(cutout.centreX(progress: 0, in: 466) == CameraCutout.duoPunchHole.midX)
        #expect(cutout.centreX(progress: 1, in: 466) == 233)
    }

    @Test("The corner camera stays inside the banner on every frame", arguments: [90.0, 140.0, 190.0])
    func cameraNeverPeeksOut(expandedHeight: CGFloat) {
        let screen: CGFloat = 466
        let camera = CameraCutout.duoPunchHole
        let cutout = CameraCutout.punchHole(camera)
        for step in 0...100 {
            let progress = CGFloat(step) / 100
            // The toast's own interpolation, with the expanded width it uses.
            let width = camera.width + (screen - 20 - camera.width) * progress
            let height = camera.height + (expandedHeight - camera.height) * progress
            let centreX = cutout.centreX(progress: progress, in: screen)
            let top = cutout.top(width: width, height: height, centreX: centreX)
            #expect(top >= 0)
            #expect(top <= camera.minY)

            // A capsule is every point within `radius` of its core segment.
            let radius = min(width, height) / 2
            let coreHalf = max(width, height) / 2 - radius
            let coreY = top + height / 2
            let nearestX = min(max(camera.midX, centreX - coreHalf), centreX + coreHalf)
            let distance = hypot(camera.midX - nearestX, camera.midY - coreY)
            #expect(distance + camera.width / 2 <= radius + 0.01, "Camera peeks out at progress \(progress)")
        }
    }

    @Test("A notched or home-button phone gets no cutout")
    func noIsland() {
        #expect(CameraCutout.detect(screenSize: CGSize(width: 375, height: 667), safeAreaTop: 20) == nil)
        #expect(CameraCutout.detect(screenSize: CGSize(width: 390, height: 844), safeAreaTop: 47) == nil)
    }
}
