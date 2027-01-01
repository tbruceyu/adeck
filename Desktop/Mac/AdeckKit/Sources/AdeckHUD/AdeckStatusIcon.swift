import AppKit
import SwiftUI

/// The application icon, tuned to remain legible on dark status surfaces.
struct AdeckStatusIcon: View {
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                .fill(Color(red: 0.2, green: 0.68, blue: 1).opacity(0.32))
                .frame(width: size * 0.84, height: size * 0.84)
                .blur(radius: size * 0.16)

            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .shadow(color: Color(red: 0.2, green: 0.68, blue: 1).opacity(0.5), radius: size * 0.12)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
