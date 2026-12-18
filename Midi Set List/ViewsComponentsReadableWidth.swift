//
//  ReadableWidth.swift
//  Midi Set List
//
//  Keeps forms and lists to a comfortable width on a wide iPad screen, so a label and
//  its value don't end up a whole screen apart. Narrower screens are unaffected.
//

import SwiftUI

private struct ReadableListWidth: ViewModifier {
    var maxWidth: CGFloat
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, max(0, (width - maxWidth) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

extension View {
    /// Centers a List or Form's rows in at most `maxWidth` points.
    func readableListWidth(_ maxWidth: CGFloat = 860) -> some View {
        modifier(ReadableListWidth(maxWidth: maxWidth))
    }
}
