//
//  AvatarCropView.swift
//  XMPPChatUI
//
//  Square crop before a room avatar upload (web 65fdafd8): drag and pinch inside a circular
//  guide, save as `avatar.png` at the source pixel size of the selection.
//

import SwiftUI
import UIKit
import XMPPChatCore

enum AvatarCrop {
    /// The selected square in image pixels. The image is drawn filling a `side` x `side` box,
    /// zoomed by `zoom` (>= 1) and moved by `offset` (view points, clamped so it always covers the box).
    static func cropRect(imageSize: CGSize, side: CGFloat, zoom: CGFloat, offset: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, side > 0 else { return .zero }
        let scale = max(side / imageSize.width, side / imageSize.height) * max(1, zoom)
        let shown = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let maxX = (shown.width - side) / 2, maxY = (shown.height - side) / 2
        let dx = min(max(offset.width, -maxX), maxX), dy = min(max(offset.height, -maxY), maxY)
        let left = side / 2 + dx - shown.width / 2
        let top = side / 2 + dy - shown.height / 2
        return CGRect(x: -left / scale, y: -top / scale, width: side / scale, height: side / scale).integral
    }

    /// PNG of `rect` from `image` (orientation applied first).
    static func png(_ image: UIImage, rect: CGRect) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        guard let cg = upright.cgImage?.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cg).pngData()
    }
}

struct AvatarCropView: View {
    let image: UIImage
    let onSave: (Data) async -> Void
    let onCancel: () -> Void

    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var saving = false
    @State private var failed = false
    private let side: CGFloat = 280

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(zoom)
                    .offset(offset)
                    .frame(width: side, height: side)
                    .clipped()
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                    .gesture(
                        DragGesture()
                            .onChanged { offset = CGSize(width: lastOffset.width + $0.translation.width, height: lastOffset.height + $0.translation.height) }
                            .onEnded { _ in lastOffset = offset }
                            .simultaneously(with: MagnificationGesture()
                                .onChanged { zoom = max(1, lastZoom * $0) }
                                .onEnded { _ in lastZoom = zoom })
                    )
                if failed {
                    Text(UIStrings.t("avatar.cropError")).font(.footnote).foregroundColor(.red)
                }
                Spacer()
            }
            .padding(.top, 24)
            .navigationTitle(UIStrings.t("avatar.cropTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(UIStrings.t("action.cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(UIStrings.t("action.save")) {
                        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
                        let rect = AvatarCrop.cropRect(imageSize: image.size, side: side, zoom: zoom, offset: offset)
                        let pixelRect = CGRect(x: rect.minX * image.scale, y: rect.minY * image.scale,
                                               width: rect.width * image.scale, height: rect.height * image.scale)
                            .intersection(CGRect(origin: .zero, size: pixelSize))
                        guard let png = AvatarCrop.png(image, rect: pixelRect) else {
                            failed = true
                            return
                        }
                        saving = true
                        Task {
                            await onSave(png)
                            saving = false
                        }
                    }
                    .disabled(saving)
                }
            }
        }
    }
}
